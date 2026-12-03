# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Backpressure;
use Mojo::Base -strict, -signatures;

use Exporter 'import';
use Mojo::Util qw(steady_time);
use OpenQA::Log qw(log_debug);

our @EXPORT_OK = qw(
  record_chunk_write chunk_write_average chunk_write_samples reset_chunk_write_stats chunk_pause);

# weight of the newest sample: five consecutive slow chunks move the average
use constant ALPHA => 0.2;

my ($ewma, $samples, $newest_at) = (undef, 0, undef);

=pod

=head1 NAME

OpenQA::Backpressure - per-process measurement of artefact chunk write durations

=head1 SYNOPSIS

  use OpenQA::Backpressure qw(record_chunk_write chunk_write_average chunk_pause);

  my (undef, undef, undef, undef, $write_seconds) = $job->create_asset($file, 'public');
  record_chunk_write($write_seconds) if defined $write_seconds;

  say chunk_pause(chunk_write_average(5), 0.5, 5);

=head1 DESCRIPTION

Keeps an exponentially weighted moving average of how long this process spent
writing received artefact chunks. The measurement excludes the request body,
which the web proxy buffers before the handler runs, and the digest over the
assembled file plus its move that only the last chunk triggers, so what is
measured is the work openQA itself does per chunk.

Same-host uploads, where the worker hands over a path instead of a chunk, are not
recorded: they copy the file rather than writing a chunk.

The state is per process on purpose: uploads are handled by ordinary requests in
the one prefork pool that also serves page views, so no per-job or per-worker
state is available here. Consecutive chunks of the same upload are answered by
different prefork children, so one upload sees a varying hint.

The average has no meaning once the process has been idle long enough for a
previous upload to be unrelated, so a reader that passes a maximum age gets
undef and forgets the samples instead of pacing on stale load. A caller that
records right after reading must read first, or the new sample hides the age.

Recording is always on and cheap; the value is only consumed once a threshold is
configured, so this measures first and paces later.

=head1 METHODS

=over 4

=item record_chunk_write

  my $average = record_chunk_write($seconds);

Adds a chunk write duration in seconds and returns the updated average. The first
sample initialises the average instead of being weighted against a guess.

=item chunk_write_average

  my $average = chunk_write_average($max_age);

Returns the current average in seconds, or undef before the first sample or once
the newest sample is older than C<max_age> seconds. Passing a maximum age also
forgets the samples, so the next sample starts from scratch. Without an argument
the average is returned regardless of its age.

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
    $newest_at = steady_time;
    log_debug(sprintf 'Chunk write took %.3fs, average %.3fs over %d samples', $seconds, $ewma, $samples);
    return $ewma;
}

sub chunk_write_average ($max_age = undef) {
    return undef unless defined $ewma;
    if (defined $max_age && $max_age > 0 && steady_time - $newest_at > $max_age) {
        log_debug(sprintf 'Forgetting the chunk write average, the newest sample is older than %.1fs', $max_age);
        reset_chunk_write_stats();
        return undef;
    }
    return $ewma;
}

sub chunk_write_samples () { $samples }

sub reset_chunk_write_stats () { ($ewma, $samples, $newest_at) = (undef, 0, undef) }

sub chunk_pause ($average, $threshold, $max_pause) {
    return 0 if !$threshold || !defined $average;
    return 0 if $average <= $threshold;
    my $pause = $average - $threshold;
    $pause = $max_pause if $pause > $max_pause;
    return 0 + sprintf '%.2f', $pause;
}

1;
