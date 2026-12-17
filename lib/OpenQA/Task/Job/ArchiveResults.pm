# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Task::Job::ArchiveResults;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Time::Seconds;
use List::Util 'min';
use OpenQA::Log 'log_info';
use OpenQA::Utils 'archive_marker_error';

sub register ($self, $app, @args) {
    $app->minion->add_task(archive_job_results => \&_archive_results);
}

sub _archive_results ($minion_job, @args) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($minion_job);
    my ($openqa_job_id) = @args;
    my $app = $minion_job->app;
    return $minion_job->fail('No job ID specified.') unless defined $openqa_job_id;

    # avoid archiving during result cleanup, avoid running too many cleanup/archiving jobs in parallel
    # note: The cleanup lock is checked before the slot so a cleanup waiting for the slot does not queue behind
    #       archiving jobs that will retry anyway, and again after the slot because a cleanup can take its lock in
    #       between; retrying at either check hands a held slot back
    return $minion_job->retry({delay => ONE_MINUTE})
      if $app->minion->is_locked('limit_results_and_logs_task');
    return $minion_job->retry({delay => ONE_MINUTE})
      unless my $process_job_results_guard = $app->minion->guard('process_job_results_task', ONE_DAY, {limit => 5});
    return $minion_job->retry({delay => ONE_MINUTE})
      if $app->minion->is_locked('limit_results_and_logs_task');

    # avoid running any kind of result post processing task for a particular openQA job in parallel
    return $minion_job->retry({delay => 30})
      unless my $guard = $app->minion->guard("process_job_results_for_$openqa_job_id", ONE_DAY);

    my $openqa_job = $app->schema->resultset('Jobs')->find($openqa_job_id);
    return $minion_job->finish("Job $openqa_job_id does not exist.") unless $openqa_job;

    # only jobs that are final and not yet archived access the archive directory
    if (!$openqa_job->archived && $openqa_job->is_final) {
        if (my $marker_error = archive_marker_error($app)) {
            my $max_retries = $app->config->{archiving}->{archive_retries};
            my $retries = $minion_job->retries;
            return $minion_job->fail("Cannot archive job $openqa_job_id: $marker_error")
              if $retries >= $max_retries;
            my $delay = min(ONE_MINUTE * (2**$retries), ONE_HOUR);
            my $at = $retries + 1;
            log_info "Postponing archiving of job $openqa_job_id "
              . "(attempt $at of $max_retries, delay $delay s): $marker_error";
            $minion_job->note(archiving_postponed => $marker_error);
            return $minion_job->retry({delay => $delay});
        }
    }
    return $minion_job->note(archived_path => $openqa_job->archive($ensure_task_retry_on_termination_signal_guard));
}

1;
