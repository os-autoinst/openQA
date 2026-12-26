# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::CLI::monitor;
use Mojo::Base 'OpenQA::Command', -signatures;

use OpenQA::Jobs::Constants;
use List::Util qw(all max min);
use Mojo::Util qw(encode);

has description => 'Monitors a set of jobs';
has usage => sub { OpenQA::CLI->_help('monitor') };

sub _error_from_json ($self, $json) {
    return $json->{error} if defined $json->{error};
    my $failed = $json->{failed} // $json->{failed_job_info} // [];
    return join "\n", grep { length } map { $_->{error_message} // join ' ', @{$_->{error_messages} // []} } @$failed;
}

sub _populate_job_ids ($self, $results, $job_ids) {
    $self->report_error('No results present') unless ref $results eq 'HASH';
    my $ids = $results->{successful_job_ids};
    $self->report_error('No successful job IDs present') unless ref $ids eq 'ARRAY';
    push @$job_ids, @$ids;
}

sub _timeout_deadline ($self, $timeout = undef) {
    return undef unless defined $timeout;
    return time + $self->parse_duration_or_die($timeout);
}

sub _wait_for_jobs ($self, $client, $poll_interval, $scheduled_product_id, $job_ids, $deadline = undef) {
    return undef unless $scheduled_product_id;
    my %pending_statuses = (added => 1, scheduling => 1);
    my $status = 'added';
    my $polls = 0;
    while (exists $pending_statuses{$status}) {
        $self->report_error("Timed out waiting for scheduled product $scheduled_product_id")
          if defined $deadline && $polls++ && time >= $deadline;
        my $tx = $client->build_tx(GET => $self->url_for("isos/$scheduled_product_id"));
        my $res = $self->retry_tx($client, $tx);
        $self->report_error('') if $res;
        my $json = $tx->res->json;
        $status = $json->{status} // '?';
        my $results = $json->{results};
        my $error = $self->_error_from_json($results // $json);
        $self->report_error($error) if $error;
        return $self->_populate_job_ids($results, $job_ids) if $status eq 'scheduled';
        $self->report_error("Timed out waiting for scheduled product $scheduled_product_id")
          if defined $deadline && time >= $deadline;
        my $sleep = defined $deadline ? max(0, min($poll_interval, $deadline - time)) : $poll_interval;
        sleep $sleep;
    }
    $self->report_error("Scheduled product $scheduled_product_id ended up $status");
}

sub _monitor_jobs ($self, $client, $follow, $poll_interval, $job_ids, $job_results, $deadline = undef) {
    my $start = time;
    for my $job_id (@$job_ids) {
        my $polls = 0;
        while (1) {
            $self->report_error('Timed out waiting for jobs')
              if defined $deadline && $polls++ && time >= $deadline;
            my $url = $self->url_for("experimental/jobs/$job_id/status");
            $url->query(follow => 1) if $follow;
            my $tx = $client->build_tx(GET => $url);
            my $res = $self->retry_tx($client, $tx);
            $self->report_error('') if $res;
            my $job = $tx->res->json;
            my $job_state = $job->{state} // NONE;
            if (OpenQA::Jobs::Constants::meta_state($job_state) eq OpenQA::Jobs::Constants::FINAL) {
                push @$job_results, $job->{result} // NONE;
                last;
            }
            my $waited = time - $start;
            print encode('UTF-8',
                "Job state of job ID $job_id: $job_state, waiting … (delay: $poll_interval; waited ${waited}s)\n");
            $self->report_error('Timed out waiting for jobs') if defined $deadline && time >= $deadline;
            my $sleep = defined $deadline ? max(0, min($poll_interval, $deadline - time)) : $poll_interval;
            sleep $sleep;
        }
    }
}

sub _monitor_and_return ($self, $client, $follow, $poll_interval, $job_ids, $deadline = undef) {
    $self->_monitor_jobs($client, $follow, $poll_interval, $job_ids, \my @job_results, $deadline);
    $self->report_error('', 2)
      unless all { OpenQA::Jobs::Constants::is_ok_result($_) } @job_results;
}

sub command ($self, @args) {
    die $self->usage unless OpenQA::CLI::get_opt(monitor => \@args, [], \my %options);

    @args = $self->decode_args(@args);
    die $self->usage if $options{'require-jobs'} && !$options{'scheduled-product-id'};
    my $deadline = $self->_timeout_deadline($options{timeout});
    my $client = $self->client($self->url_for('tests'));
    my $poll_interval = $options{'poll-interval'} // 10;
    my @job_ids = @args;

    if (my $sp_id = $options{'scheduled-product-id'}) {
        my $initial_job_count = @job_ids;
        $self->_wait_for_jobs($client, $poll_interval, $sp_id, \@job_ids, $deadline);
        $self->report_error("Scheduled product $sp_id scheduled no jobs")
          if $options{'require-jobs'} && @job_ids == $initial_job_count;
        unless (@job_ids) {
            say "Scheduled product $sp_id scheduled no jobs";
            return 0;
        }
    }

    die $self->usage unless @job_ids;
    $self->_monitor_and_return($client, $options{follow}, $poll_interval, \@job_ids, $deadline);
    return 0;
}

1;
