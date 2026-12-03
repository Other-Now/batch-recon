#!/usr/bin/env perl
# Summarize recon batch logs (key=value lines) into one row per log file.
#   perl scripts/summarize_logs.pl logs/*.log
use strict;
use warnings;

sub kv { my %h; while ($_[0] =~ /(\w+)=("[^"]*"|\S+)/g) { $h{$1} = $2 } return \%h }
sub pct {
    my ($p, @v) = @_;
    return 0 unless @v;
    @v = sort { $a <=> $b } @v;
    return $v[ int($p / 100 * $#v + 0.5) ];
}

printf "%-40s %-7s %4s %8s %8s %8s %5s %5s %5s %7s %7s\n",
    qw(log status att match_ms post_ms total_ms chnk dlock ltmo p50_ms max_ms);
for my $file (@ARGV) {
    open my $fh, '<', $file or do { warn "$file: $!\n"; next };
    my (%s, @chunk_ms);
    $s{status} = '?';
    while (my $line = <$fh>) {
        my $h = kv($line);
        my $ev = $h->{event} // next;
        if    ($ev eq 'phase_done')  { $s{"$h->{phase}_ms"} += $h->{ms} }
        elsif ($ev eq 'chunk_done')  { push @chunk_ms, $h->{ms}; $s{chunks}++ }
        elsif ($ev eq 'deadlock')    { $s{deadlocks}++ }
        elsif ($ev eq 'lock_timeout'){ $s{lock_timeouts}++ }
        elsif ($ev eq 'attempt_end') { $s{attempts} = $h->{attempt} }
        elsif ($ev eq 'driver_end')  { $s{status} = $h->{status}; $s{total_ms} = $h->{ms} }
        elsif ($ev eq 'run_end' && !defined $s{total_ms_run}) { $s{total_ms_run} = $h->{ms} }
        elsif ($ev eq 'run_already_done') { $s{status} = 'NOOP' }
    }
    (my $name = $file) =~ s{.*/}{};
    printf "%-40s %-7s %4d %8d %8d %8d %5d %5d %5d %7d %7d\n",
        $name, $s{status}, $s{attempts} // 1, $s{match_ms} // 0, $s{post_ms} // 0,
        $s{total_ms} // $s{total_ms_run} // 0, $s{chunks} // 0, $s{deadlocks} // 0,
        $s{lock_timeouts} // 0, pct(50, @chunk_ms), pct(100, @chunk_ms);
}
