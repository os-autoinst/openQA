# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::CLI::monitor;
use Mojo::Base 'OpenQA::Command', -signatures;

use OpenQA::Jobs::Constants;
use List::Util qw(all max min);
use Mojo::JSON qw(encode_json);
use Mojo::Util qw(encode);
use Term::ANSIColor qw(colored);

has description => 'Monitors a set of jobs';
has usage => sub { OpenQA::CLI->_help('monitor') };

sub _error_from_json ($self, $json) {
    return $json->{error} if defined $json->{error};
    my $failed = $json->{failed} // $json->{failed_job_info} // [];
    return join "\n", grep { length } map { $_->{error_message} // join ' ', @{$_->{error_messages} // []} } @$failed;
}

sub _report_error ($self, $error) {
    print STDERR colored(['red'], $error, "\n");
    return 1;
}

sub _print_json ($self, $data) {
    say encode_json($data);
    return 0;
}

sub _populate_job_ids ($self, $results, $job_ids) {
    return $self->_report_error('No results present') unless ref $results eq 'HASH';
    my $ids = $results->{successful_job_ids};
    return $self->_report_error('No successful job IDs present') unless ref $ids eq 'ARRAY';
    push @$job_ids, @$ids;
    return 0;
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
        return $self->_report_error("Timed out waiting for scheduled product $scheduled_product_id")
          if defined $deadline && $polls++ && time >= $deadline;
        my $tx = $client->build_tx(GET => $self->url_for("isos/$scheduled_product_id"));
        my $res = $self->retry_tx($client, $tx);
        return $res if $res != 0;
        my $json = $tx->res->json;
        $status = $json->{status} // '?';
        my $results = $json->{results};
        my $error = $self->_error_from_json($results // $json);
        return $self->_report_error($error) if $error;
        return $self->_populate_job_ids($results, $job_ids) if $status eq 'scheduled';
        return $self->_report_error("Timed out waiting for scheduled product $scheduled_product_id")
          if defined $deadline && time >= $deadline;
        my $sleep = defined $deadline ? max(0, min($poll_interval, $deadline - time)) : $poll_interval;
        sleep $sleep;
    }
    return $self->_report_error("Scheduled product $scheduled_product_id ended up $status");
}

sub _monitor_jobs ($self, $client, $follow, $poll_interval, $job_ids, $job_results, $deadline = undef) {
    my $start = time;
    for my $job_id (@$job_ids) {
        my $polls = 0;
        while (!exists $job_results->{$job_id}) {
            return $self->_report_error('Timed out waiting for jobs')
              if defined $deadline && $polls++ && time >= $deadline;
            my $url = $self->url_for("experimental/jobs/$job_id/status");
            $url->query(follow => 1) if $follow;
            my $tx = $client->build_tx(GET => $url);
            my $res = $self->retry_tx($client, $tx);
            return $res if $res != 0;
            my $job = $tx->res->json;
            my $job_state = $job->{state} // NONE;
            if (OpenQA::Jobs::Constants::meta_state($job_state) eq OpenQA::Jobs::Constants::FINAL) {
                $job_results->{$job_id} = $job->{result} // NONE;
                last;
            }
            my $waited = time - $start;
            print encode('UTF-8',
                "Job state of job ID $job_id: $job_state, waiting … (delay: $poll_interval; waited ${waited}s)\n")
              unless $self->suppress_output;
            return $self->_report_error('Timed out waiting for jobs') if defined $deadline && time >= $deadline;
            my $sleep = defined $deadline ? max(0, min($poll_interval, $deadline - time)) : $poll_interval;
            sleep $sleep;
        }
    }
    return 0;
}

sub _compute_return_code ($self, $job_results) {
    (all { OpenQA::Jobs::Constants::is_ok_result($_) } values %$job_results) ? 0 : 2;
}

sub _monitor_and_return ($self, $client, $follow, $poll_interval, $job_ids, $deadline, $job_results) {
    my $monitor_res = $self->_monitor_jobs($client, $follow, $poll_interval, $job_ids, $job_results, $deadline);
    return $monitor_res if $monitor_res != 0;
    return $self->_compute_return_code($job_results);
}

sub command ($self, @args) {
    die $self->usage unless OpenQA::CLI::get_opt(monitor => \@args, [], \my %options);

    @args = $self->decode_args(@args);
    die $self->usage if $options{'require-jobs'} && !$options{'scheduled-product-id'};
    my $deadline = $self->_timeout_deadline($options{timeout});
    my $json = $options{json};
    $self->suppress_output($json ? 1 : 0);
    my $client = $self->client($self->url_for('tests'));
    my $poll_interval = $options{'poll-interval'} // 10;
    my @job_ids = @args;
    my $scheduled_product_id;

    if (my $sp_id = $options{'scheduled-product-id'}) {
        $scheduled_product_id = 0 + $sp_id;
        my $initial_job_count = @job_ids;
        my $wait_res = $self->_wait_for_jobs($client, $poll_interval, $sp_id, \@job_ids, $deadline);
        return $wait_res if $wait_res;
        return $self->_report_error("Scheduled product $sp_id scheduled no jobs")
          if $options{'require-jobs'} && @job_ids == $initial_job_count;
        unless (@job_ids) {
            return $self->_print_json({scheduled_product_id => $scheduled_product_id, job_ids => [], results => {}})
              if $json;
            say "Scheduled product $sp_id scheduled no jobs";
            return 0;
        }
    }

    die $self->usage unless @job_ids;
    my %results;
    my $res = $self->_monitor_and_return($client, $options{follow}, $poll_interval, \@job_ids, $deadline, \%results);
    return $res if $res == 1 || !$json;
    my %data = (job_ids => [map { 0 + $_ } @job_ids], results => \%results);
    $data{scheduled_product_id} = $scheduled_product_id if defined $scheduled_product_id;
    $self->_print_json(\%data);
    return $res;
}

1;
