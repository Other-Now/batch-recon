// recon_batch: nightly reconciliation batch over ODBC (SQL Server / T-SQL).
//
//   recon_batch --date 2026-12-01 [--workers 4] [--chunk-accounts 20]
//               [--post-order ordered|unordered] [--post-mode proc|naive]
//               [--max-retries 5] [--lock-timeout-ms 0] [--phase all|match|post]
//
// Connection string comes from $RECON_CONN. One line of key=value log per event on stdout.
// Exit codes: 0 ok / already done, 2 a chunk failed after retries, 3 connect/setup error.
#ifdef _WIN32
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#endif
#include <sql.h>
#include <sqlext.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

using Clock = std::chrono::steady_clock;

struct Options {
    std::string date;
    int workers = 4;
    int chunk_accounts = 20;
    bool ordered = true;
    bool naive = false;
    int max_retries = 5;
    int lock_timeout_ms = 0;       // 0 = SQL Server default (wait forever)
    std::string phase = "all";
};

std::mutex g_log_mu;

void log_line(const char* level, const std::string& kv) {
    char ts[32];
    std::time_t t = std::time(nullptr);
    std::tm tm{};
#ifdef _WIN32
    gmtime_s(&tm, &t);
#else
    gmtime_r(&t, &tm);
#endif
    std::strftime(ts, sizeof ts, "%Y-%m-%dT%H:%M:%SZ", &tm);
    std::lock_guard<std::mutex> lk(g_log_mu);
    std::printf("ts=%s level=%s %s\n", ts, level, kv.c_str());
    std::fflush(stdout);
}

long long ms_since(Clock::time_point t0) {
    return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
}

// An ODBC failure, carrying SQL Server's native error number (1205 deadlock, 1222 lock timeout).
struct DbError : std::runtime_error {
    int native;
    std::string state;
    DbError(const std::string& m, int n, std::string s)
        : std::runtime_error(m), native(n), state(std::move(s)) {}
};

DbError diag(SQLSMALLINT type, SQLHANDLE h, const char* what) {
    SQLCHAR state[6] = {0}, msg[1024] = {0};
    SQLINTEGER native = 0;
    SQLSMALLINT len = 0;
    std::string all;
    int first_native = 0;
    std::string first_state;
    for (SQLSMALLINT i = 1;
         SQLGetDiagRecA(type, h, i, state, &native, msg, sizeof msg, &len) == SQL_SUCCESS; ++i) {
        if (i == 1) { first_native = native; first_state = reinterpret_cast<char*>(state); }
        // A deadlock can be reported after an informational record; prefer it.
        if (native == 1205 || native == 1222) { first_native = native; first_state = reinterpret_cast<char*>(state); }
        all += std::string(reinterpret_cast<char*>(state)) + ":" + std::to_string(native) + ":" +
               reinterpret_cast<char*>(msg) + " | ";
    }
    return DbError(std::string(what) + ": " + all, first_native, first_state);
}

class Conn {
public:
    explicit Conn(const std::string& cs) {
        SQLAllocHandle(SQL_HANDLE_ENV, SQL_NULL_HANDLE, &env_);
        SQLSetEnvAttr(env_, SQL_ATTR_ODBC_VERSION, reinterpret_cast<SQLPOINTER>(SQL_OV_ODBC3), 0);
        SQLAllocHandle(SQL_HANDLE_DBC, env_, &dbc_);
        SQLRETURN rc = SQLDriverConnectA(dbc_, nullptr, (SQLCHAR*)cs.c_str(), SQL_NTS, nullptr, 0,
                                         nullptr, SQL_DRIVER_NOPROMPT);
        if (!SQL_SUCCEEDED(rc)) throw diag(SQL_HANDLE_DBC, dbc_, "connect");
    }
    ~Conn() {
        SQLDisconnect(dbc_);
        SQLFreeHandle(SQL_HANDLE_DBC, dbc_);
        SQLFreeHandle(SQL_HANDLE_ENV, env_);
    }
    Conn(const Conn&) = delete;
    Conn& operator=(const Conn&) = delete;

    // Execute a batch, draining every result set so errors raised late are seen.
    void exec(const std::string& sql) {
        SQLHSTMT st;
        SQLAllocHandle(SQL_HANDLE_STMT, dbc_, &st);
        SQLRETURN rc = SQLExecDirectA(st, (SQLCHAR*)sql.c_str(), SQL_NTS);
        if (!SQL_SUCCEEDED(rc) && rc != SQL_NO_DATA) {
            DbError e = diag(SQL_HANDLE_STMT, st, "exec");
            SQLFreeHandle(SQL_HANDLE_STMT, st);
            throw e;
        }
        for (;;) {
            rc = SQLMoreResults(st);
            if (rc == SQL_NO_DATA) break;
            if (!SQL_SUCCEEDED(rc)) {
                DbError e = diag(SQL_HANDLE_STMT, st, "exec(more)");
                SQLFreeHandle(SQL_HANDLE_STMT, st);
                throw e;
            }
        }
        SQLFreeHandle(SQL_HANDLE_STMT, st);
    }

    // Run a query and return all rows as strings.
    std::vector<std::vector<std::string>> query(const std::string& sql) {
        SQLHSTMT st;
        SQLAllocHandle(SQL_HANDLE_STMT, dbc_, &st);
        SQLRETURN rc = SQLExecDirectA(st, (SQLCHAR*)sql.c_str(), SQL_NTS);
        if (!SQL_SUCCEEDED(rc)) {
            DbError e = diag(SQL_HANDLE_STMT, st, "query");
            SQLFreeHandle(SQL_HANDLE_STMT, st);
            throw e;
        }
        std::vector<std::vector<std::string>> rows;
        SQLSMALLINT ncol = 0;
        SQLNumResultCols(st, &ncol);
        while (SQL_SUCCEEDED(SQLFetch(st))) {
            std::vector<std::string> row;
            for (SQLSMALLINT c = 1; c <= ncol; ++c) {
                char buf[256];
                SQLLEN ind = 0;
                SQLGetData(st, c, SQL_C_CHAR, buf, sizeof buf, &ind);
                row.emplace_back(ind == SQL_NULL_DATA ? "" : buf);
            }
            rows.push_back(std::move(row));
        }
        SQLFreeHandle(SQL_HANDLE_STMT, st);
        return rows;
    }

private:
    SQLHENV env_ = SQL_NULL_HANDLE;
    SQLHDBC dbc_ = SQL_NULL_HANDLE;
};

struct Stats {
    std::atomic<int> deadlocks{0}, lock_timeouts{0}, failed{0}, done{0};
};

bool retryable(const DbError& e) { return e.native == 1205 || e.native == 1222; }

// Do one unit of work with retry on deadlock (1205) / lock timeout (1222).
// Each attempt is a whole transaction, so retrying is safe.
template <class F>
bool with_retry(const Options& o, Stats& s, const char* phase, int chunk, int worker, F&& fn) {
    for (int attempt = 1;; ++attempt) {
        auto t0 = Clock::now();
        try {
            fn();
            log_line("INFO", std::string("event=chunk_done phase=") + phase +
                                 " chunk=" + std::to_string(chunk) +
                                 " worker=" + std::to_string(worker) +
                                 " attempt=" + std::to_string(attempt) +
                                 " ms=" + std::to_string(ms_since(t0)));
            return true;
        } catch (const DbError& e) {
            if (e.native == 1205) ++s.deadlocks;
            if (e.native == 1222) ++s.lock_timeouts;
            const bool again = retryable(e) && attempt <= o.max_retries;
            log_line(again ? "WARN" : "ERROR",
                     std::string("event=") + (e.native == 1205 ? "deadlock" :
                                              e.native == 1222 ? "lock_timeout" : "db_error") +
                         " phase=" + phase + " chunk=" + std::to_string(chunk) +
                         " worker=" + std::to_string(worker) +
                         " attempt=" + std::to_string(attempt) +
                         " native=" + std::to_string(e.native) +
                         (again ? "" : std::string(" msg=\"") + e.what() + "\""));
            if (!again) return false;
            // jittered exponential backoff: 20, 40, 80 ... ms
            int backoff = (20 << (attempt - 1)) + (std::rand() % 20);
            std::this_thread::sleep_for(std::chrono::milliseconds(backoff));
        }
    }
}

void run_phase(const Options& o, const std::string& cs, int run_id, const char* phase,
               const std::vector<int>& chunks, Stats& s) {
    std::atomic<size_t> next{0};
    auto worker = [&](int wid) {
        std::unique_ptr<Conn> c;
        try {
            c = std::make_unique<Conn>(cs);
            c->exec("SET NOCOUNT ON; SET XACT_ABORT ON;");
            if (o.lock_timeout_ms > 0)
                c->exec("SET LOCK_TIMEOUT " + std::to_string(o.lock_timeout_ms) + ";");
        } catch (const DbError& e) {
            log_line("ERROR", std::string("event=connect_failed worker=") + std::to_string(wid) +
                                  " msg=\"" + e.what() + "\"");
            ++s.failed;
            return;
        }
        for (;;) {
            size_t i = next.fetch_add(1);
            if (i >= chunks.size()) break;
            int chunk = chunks[i];
            const std::string id = std::to_string(run_id) + ", " + std::to_string(chunk);
            bool ok;
            if (std::strcmp(phase, "match") == 0) {
                ok = with_retry(o, s, phase, chunk, wid,
                                [&] { c->exec("EXEC dbo.usp_match_chunk " + id + ";"); });
            } else if (!o.naive) {
                ok = with_retry(o, s, phase, chunk, wid, [&] {
                    c->exec("EXEC dbo.usp_post_chunk " + id + ", " + (o.ordered ? "1" : "0") + ";");
                });
            } else {
                // Naive control: one autocommitted call per break, then mark the chunk.
                // A kill between those calls leaves postings committed and the chunk MATCHED.
                ok = with_retry(o, s, phase, chunk, wid, [&] {
                    auto st = c->query("SELECT status FROM dbo.recon_chunk WHERE run_id = " +
                                       std::to_string(run_id) + " AND chunk_id = " +
                                       std::to_string(chunk));
                    if (!st.empty() && st[0][0] == "POSTED") return;
                    auto rows = c->query("SELECT account_id, ext_ref FROM dbo.recon_break "
                                         "WHERE run_id = " + std::to_string(run_id) +
                                         " AND chunk_id = " + std::to_string(chunk) +
                                         " ORDER BY ext_ref");
                    for (auto& r : rows)
                        c->exec("EXEC dbo.usp_post_break_naive " + std::to_string(run_id) + ", " +
                                r[0] + ", '" + r[1] + "';");
                    c->exec("EXEC dbo.usp_mark_posted_naive " + id + ";");
                });
            }
            if (ok) ++s.done; else ++s.failed;
        }
    };
    std::vector<std::thread> ts;
    for (int w = 0; w < o.workers; ++w) ts.emplace_back(worker, w + 1);
    for (auto& t : ts) t.join();
}

Options parse(int argc, char** argv) {
    Options o;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        auto val = [&]() -> std::string {
            if (i + 1 >= argc) throw std::runtime_error("missing value for " + a);
            return argv[++i];
        };
        if (a == "--date") o.date = val();
        else if (a == "--workers") o.workers = std::stoi(val());
        else if (a == "--chunk-accounts") o.chunk_accounts = std::stoi(val());
        else if (a == "--post-order") o.ordered = (val() != "unordered");
        else if (a == "--post-mode") o.naive = (val() == "naive");
        else if (a == "--max-retries") o.max_retries = std::stoi(val());
        else if (a == "--lock-timeout-ms") o.lock_timeout_ms = std::stoi(val());
        else if (a == "--phase") o.phase = val();
        else throw std::runtime_error("unknown option " + a);
    }
    if (o.date.empty()) throw std::runtime_error("--date is required");
    return o;
}

}  // namespace

int main(int argc, char** argv) {
    Options o;
    try {
        o = parse(argc, argv);
    } catch (const std::exception& e) {
        std::fprintf(stderr, "usage error: %s\n", e.what());
        return 64;
    }
    const char* cs_env = std::getenv("RECON_CONN");
    if (!cs_env) { std::fprintf(stderr, "RECON_CONN is not set\n"); return 64; }
    const std::string cs = cs_env;
    std::srand(static_cast<unsigned>(std::time(nullptr)));

    const auto t_start = Clock::now();
    int run_id = 0;
    std::vector<int> match_chunks, post_chunks;
    try {
        Conn c(cs);
        c.exec("SET NOCOUNT ON;");
        auto r = c.query(
            "SET NOCOUNT ON; DECLARE @id int, @st varchar(10); "
            "EXEC dbo.usp_begin_run @d = '" + o.date + "', @chunk_accounts = " +
            std::to_string(o.chunk_accounts) + ", @run_id = @id OUTPUT, @status = @st OUTPUT; "
            "SELECT @id, @st;");
        run_id = std::stoi(r.at(0).at(0));
        if (r[0][1] == "DONE") {
            log_line("INFO", "event=run_already_done run=" + std::to_string(run_id) + " date=" + o.date);
            return 0;
        }
        for (auto& row : c.query("SELECT chunk_id, status FROM dbo.recon_chunk WHERE run_id = " +
                                 std::to_string(run_id) + " ORDER BY chunk_id")) {
            int id = std::stoi(row[0]);
            if (row[1] == "PENDING") match_chunks.push_back(id);
            if (row[1] != "POSTED") post_chunks.push_back(id);
        }
    } catch (const std::exception& e) {
        log_line("ERROR", std::string("event=setup_failed msg=\"") + e.what() + "\"");
        return 3;
    }

    log_line("INFO", "event=run_start run=" + std::to_string(run_id) + " date=" + o.date +
                         " workers=" + std::to_string(o.workers) +
                         " post_order=" + (o.ordered ? "ordered" : "unordered") +
                         " post_mode=" + (o.naive ? "naive" : "proc") +
                         " to_match=" + std::to_string(match_chunks.size()) +
                         " to_post=" + std::to_string(post_chunks.size()));
    Stats s;
    if (o.phase == "all" || o.phase == "match") {
        auto t0 = Clock::now();
        run_phase(o, cs, run_id, "match", match_chunks, s);
        log_line("INFO", "event=phase_done phase=match chunks=" + std::to_string(match_chunks.size()) +
                             " ms=" + std::to_string(ms_since(t0)));
    }
    if (s.failed == 0 && (o.phase == "all" || o.phase == "post")) {
        auto t0 = Clock::now();
        run_phase(o, cs, run_id, "post", post_chunks, s);
        log_line("INFO", "event=phase_done phase=post chunks=" + std::to_string(post_chunks.size()) +
                             " ms=" + std::to_string(ms_since(t0)));
    }
    if (s.failed == 0 && o.phase == "all") {
        try {
            Conn c(cs);
            c.exec("EXEC dbo.usp_end_run " + std::to_string(run_id) + ";");
        } catch (const std::exception& e) {
            log_line("ERROR", std::string("event=end_failed msg=\"") + e.what() + "\"");
            ++s.failed;
        }
    }
    log_line(s.failed ? "ERROR" : "INFO",
             "event=run_end run=" + std::to_string(run_id) + " status=" + (s.failed ? "FAILED" : "OK") +
                 " chunks_done=" + std::to_string(s.done.load()) +
                 " failed=" + std::to_string(s.failed.load()) +
                 " deadlocks=" + std::to_string(s.deadlocks.load()) +
                 " lock_timeouts=" + std::to_string(s.lock_timeouts.load()) +
                 " ms=" + std::to_string(ms_since(t_start)));
    return s.failed ? 2 : 0;
}
