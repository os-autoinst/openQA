# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Backpressure;
use Mojo::Base -strict, -signatures;

use Exporter 'import';
use OpenQA::Log qw(log_debug);

our @EXPORT_OK = qw(
  record_chunk_write chunk_write_average chunk_write_samples reset_chunk_write_stats chunk_pause);

# weight of the newest sample: five consecutive slow chunks move the average
use constant ALPHA => 0.2;

my ($ewma, $samples) = (undef, 0);

=pod

=head1 NAME

OpenQA::Backpressure - per-process measurement of artefact chunk write durations

=head1 SYNOPSIS

  use OpenQA::Backpressure qw(record_chunk_write chunk_write_average);

  my $start = steady_time;
  $job->create_asset($file, 'public');
  record_chunk_write(steady_time - $start);

  say chunk_write_average;

=head1 DESCRIPTION

Keeps an exponentially weighted moving average of how long this process spent
writing received artefact chunks. The measurement excludes the request body,
which the web proxy buffers before the handler runs, so what is measured is the
work openQA itself does per chunk.

Same-host uploads, where the worker hands over a path instead of a chunk, are not
recorded: they copy the file rather than writing a chunk.

The state is per process on purpose: uploads are handled by ordinary requests in
the one prefork pool that also serves page views, so no per-job or per-worker
state is available here. Consecutive chunks of the same upload are answered by
different prefork children, so one upload sees a varying hint.

Recording is always on and cheap; the value is only consumed once a threshold is
configured, so this measures first and paces later.

=head1 METHODS

=over 4

=item record_chunk_write

  my $average = record_chunk_write($seconds);

Adds a chunk write duration in seconds and returns the updated average. The first
sample initialises the average instead of being weighted against a guess.

=item chunk_write_average

Returns the current average in seconds, or undef before the first sample.

=item chunk_write_samples

Returns how many durations this process has recorded, for tests and debugging.

=item reset_chunk_write_stats

Forgets all samples of this process, for tests.

=item chunk_pause

  my $seconds = chunk_pause($average, $threshold, $max_pause);

Returns how long an uploading worker should pause before its next chunk: the
amount by which the average exceeds the threshold, capped at C<max_pause>, or 0
when pacing is disabled (threshold 0 or C<max_pause> 0) or the average is within
the threshold. The result is rounded to hundredths of a second, so an excess
below 5 ms becomes 0.

=back

=cut

sub record_chunk_write ($seconds) {
    $ewma = defined $ewma ? ALPHA * $seconds + (1 - ALPHA) * $ewma : $seconds;
    $samples++;
    log_debug(sprintf 'Chunk write took %.3fs, average %.3fs over %d samples', $seconds, $ewma, $samples);
    return $ewma;
}

sub chunk_write_average () { $ewma }

sub chunk_write_samples () { $samples }

sub reset_chunk_write_stats () { ($ewma, $samples) = (undef, 0) }

sub chunk_pause ($average, $threshold, $max_pause) {
    return 0 if !$threshold || !defined $average;
    return 0 if $average <= $threshold;
    my $pause = $average - $threshold;
    $pause = $max_pause if $pause > $max_pause;
    return 0 + sprintf '%.2f', $pause;
}

1;
