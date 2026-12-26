# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Resource::Jobs;

use Mojo::Base -strict, -signatures;

use OpenQA::App;
use OpenQA::JobSettings::Lifecycle qw(add_warnings apply_test_suffix format_matches lifecycle_matches);
use OpenQA::Jobs::Constants;
use OpenQA::Schema;
use Exporter 'import';

our @EXPORT_OK = qw(job_restart);

my @DUPLICATION_ARG_KEYS = qw(clone prio skip_parents skip_children skip_ok_result_children);
push @DUPLICATION_ARG_KEYS, qw(preserve_higher_prio settings comment comment_user_id);

=head2 job_restart

=over

=item Arguments: SCALAR or ARRAYREF of Job IDs

=item Return value: ARRAY of new job ids

=back

Handle job restart by user (using API or WebUI). Job is only restarted when either running
or done. Scheduled jobs can't be restarted.

=cut

sub job_restart ($jobids, %args) {
    my (@duplicates, @comments, @processed, @errors, @warnings);
    my %res = (
        duplicates => \@duplicates,
        comments => \@comments,
        errors => \@errors,
        warnings => \@warnings,
        enforceable => 0
    );
    unless (ref $jobids eq 'ARRAY' && @$jobids) {
        push @errors, 'No job IDs specified';
        return \%res;
    }

    # duplicate all jobs that are either running or done
    my $force = $args{force};
    my %duplication_args = map { ($_ => $args{$_}) } @DUPLICATION_ARG_KEYS;
    my $schema = OpenQA::Schema->singleton;
    my $jobs_rs = $schema->resultset('Jobs');
    my $config = OpenQA::App->singleton->config;
    my $settings_override = $args{settings} // {};
    my $jobs = $jobs_rs->search({id => $jobids, state => {'not in' => [PRISTINE_STATES]}});
    $duplication_args{no_directly_chained_parent} = 1 unless $force;
    while (my $job = $jobs->next) {
        my $job_id = $job->id;
        my %base_settings = %{$job->settings_hash};
        delete @base_settings{qw(NAME JOBTOKEN)};
        my $settings = {%base_settings, %$settings_override};
        apply_test_suffix($settings, delete $settings->{'TEST+'});
        my @matches = lifecycle_matches($config, $settings);
        if (my @matched_errors = grep { $_->{level} eq 'error' } @matches) {
            my $error_msg = join "\n", format_matches(\@matched_errors);
            push @errors, "Job $job_id: $error_msg";
            next;
        }
        my $missing_assets = $job->missing_assets;
        if (@$missing_assets) {
            my $message = "Job $job_id misses the following mandatory assets: " . (join ', ', @$missing_assets);
            my @parent_ids = @{$job->parent_job_ids};
            if (@parent_ids) {
                my $parent_text
                  = @parent_ids == 1 ? "parent job $parent_ids[0]" : ('parent jobs ' . join ', ', @parent_ids);
                $message
                  .= "\nYou may try to retrigger the $parent_text that should create the assets and will implicitly retrigger this job as well.";
            }
            else {
                $message .= "\nEnsure to provide mandatory assets and/or force retriggering if necessary.";
            }
            if ($force) {
                push @warnings, $message;
            }
            else {
                push @errors, $message;
                $res{enforceable} = 1;
                next;
            }
        }

        my $cloned_job_or_error = $job->auto_duplicate(\%duplication_args);
        if (ref $cloned_job_or_error) {
            push @duplicates, $cloned_job_or_error->{cluster_cloned};
            push @comments, @{$cloned_job_or_error->{comments_created}};
            add_warnings(\@matches, \@warnings);
        }
        else {
            $res{enforceable} = 1 if index($cloned_job_or_error, 'Direct parent ') == 0;
            push @errors, ($cloned_job_or_error // "An internal error occurred when duplicating $job_id");
        }
        push @processed, $job_id;
    }

    # abort running jobs
    return \%res if $args{skip_aborting_jobs};
    my $running_jobs = $jobs_rs->search({id => \@processed, state => [EXECUTION_STATES]});
    $running_jobs->search({result => NONE})->update({result => USER_RESTARTED});
    while (my $j = $running_jobs->next) {
        $j->calculate_blocked_by;
        $j->abort;
    }
    return \%res;
}

1;
