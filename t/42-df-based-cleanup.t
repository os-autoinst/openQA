#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Log qw(log_error);
use OpenQA::Test::TimeLimit '10';
require OpenQA::Test::Database;
use OpenQA::Task::Job::Limit;
use OpenQA::Task::Utils qw(finish_job_if_storage_usage_below_percentage);
use OpenQA::Test::Utils qw(perform_minion_jobs run_gru_job);
use OpenQA::Utils qw(prjdir assetdir resultdir archivedir);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File qw(path tempdir);
use Mojo::Log;
use Test::Output qw(combined_like combined_from);
use Test::MockModule;
use Test::Mojo;
use Test::Warnings ':report_warnings';
use Time::Seconds;

my $schema = OpenQA::Test::Database->new->create(fixtures_glob => '03-users.pl');
my $t = Test::Mojo->new('OpenQA::WebAPI');
my $app = $t->app;
my $job_groups = $schema->resultset('JobGroups');
my $jobs = $schema->resultset('Jobs');
my $user = $schema->resultset('Users')->system;

$app->log(Mojo::Log->new(level => 'debug'));

sub job_log_like ($regex, $test_name) {
    my $job;
    combined_like { $job = run_gru_job($app, ensure_results_below_threshold => []) } $regex, $test_name;
    return $job;
}

subtest 'no minimum free storage space percentage for results configured' => sub {
    my $job = run_gru_job($app, ensure_results_below_threshold => []);
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'No minimum free storage space percentage configured', 'noop if no minimum configured';
};

subtest 'abort early in case of misconfiguration' => sub {
    $app->config->{misc_limits}->{result_cleanup_min_free_percentage} = 'foo';
    my $job = job_log_like qr|result_cleanup_.*_percentage.*foo.*not.*number|, 'error logged';
    is $job->{state}, 'failed', 'result cleanup still considered successful';
    like $job->{result}, qr|.*result_cleanup_min_free_percentage.*foo.*not.*|, 'result cleanup skipped early';
};

subtest 'abort limit results and logs task early in case of misconfigured upfront archiving' => sub {
    my %invalid_settings = (
        archive_important_jobs_min_free_percentage => 'foo',
        archive_keep_free_percentage => 101,
        archive_max_duration => 'unlimited',
    );
    for my $setting (sort keys %invalid_settings) {
        my $value = $invalid_settings{$setting};
        local $app->config->{archiving}->{$setting} = $value;
        my $job;
        combined_like { $job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Gru job error: Configured \Q$setting\E .* is not/, "error about invalid $setting is logged";
        is $job->{state}, 'failed', "limit results and logs task fails for invalid $setting";
        like $job->{result}, qr/\Q$setting\E \(\Q$value\E\) is not/, "failure names $setting and its invalid value";
    }
};

subtest 'unknown free space of a nonexistent directory does not die' => sub {
    my $missing = path(resultdir(), 'nonexistent');
    my $percentage;
    combined_like { $percentage = OpenQA::Task::Job::Limit::_free_percentage("$missing") }
    qr/Upfront archiving skipped: Unable to determine storage usage of '\Q$missing\E'/, 'logs the missing directory';
    ok !defined $percentage, 'reports unknown free space instead of dying';
};

# provide fake data for df
my $df_mock = Test::MockModule->new('Filesys::Df', no_auto => 1);
my %df_main_storage = (bavail => 11, blocks => 100);
my %df_archivedir = (bavail => 30, blocks => 100);
my %df_fake_data = (resultdir() => \%df_main_storage, archivedir() => \%df_archivedir);
my $mock_df = sub () {
    $df_mock->redefine(df => sub ($dir, @) { $df_fake_data{$dir} // \%df_main_storage });
};
$mock_df->();

subtest 'abort early if there is enough free disk space' => sub {

    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;
    my $job;
    combined_like { $job = run_gru_job($app, limit_results_and_logs => []) }
    qr/Skipping, free storage space on '.*' exceeds configured percentage 10 % \(free percentage: 11 %\)/,
      'result cleanup early abort logged';
    is $job->{state}, 'finished', 'result cleanup still considered successful';
    like $job->{result},
      qr|Skipping.*/openqa/testresults.*exceeds configured percentage 10 % \(free percentage: 11 %\)|,
      'result cleanup aborted early';

    $app->config->{misc_limits}->{asset_cleanup_max_free_percentage} = 9;
    combined_like { $job = run_gru_job($app, limit_assets => []) }
    qr/Skipping, free storage space on '.*' exceeds configured percentage 9 % \(free percentage: 11 %\)/,
      'asset cleanup early abort logged';
    is $job->{state}, 'finished', 'asset cleanup still considered successful';
    like $job->{result},
      qr|Skipping.*/openqa/share/factory.*exceeds configured percentage 9 % \(free percentage: 11 %\)|,
      'asset cleanup aborted early';

    my @check_args = (job => $app->minion->job($job->{id}), setting => 'result_cleanup_max_free_percentage', dir => '');
    $job->{state} = undef;
    combined_like { ok !finish_job_if_storage_usage_below_percentage(@check_args, setting => 'foo'),
        'invalid setting ignored' } qr/Specified value.*will be ignored/, 'warning about invalid setting logged';

    $df_mock->redefine(df => sub { die 'df failed' });
    combined_like { ok !finish_job_if_storage_usage_below_percentage(@check_args), 'invalid df ignored' }
      qr/df failed.*Proceeding with cleanup/s, 'warning about invalid df logged';

    %df_main_storage = (bavail => 10, blocks => 100);
    $mock_df->();
    ok !finish_job_if_storage_usage_below_percentage(@check_args),
      'cleanup done if not enough free disk space available';
    is $job->{state}, undef, 'job not finished when proceeding with cleanup';
};

subtest 'job details archive cache is cleaned up although the result cleanup is skipped' => sub {
    my $archive_cache_root = tempdir();
    my $cache_dir = path($archive_cache_root, 'archive_cache')->make_path;
    local $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $cache_dir->to_string;
    local $app->config->{job_details_archive} = {
        job_details_archive_cache_limit_gb => 0.0000005,
        job_details_archive_cache_min_free_percentage => 1,
        job_details_archive_cache_watermark_percentage => 1,
    };
    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;
    my %previous_df = %df_main_storage;
    %df_main_storage = (bavail => 11, blocks => 100);
    $mock_df->();
    my $now = time;
    my $old_archive = $cache_dir->child('job_1.zip')->spew('x' x 1000);
    utime $now - 200, $now - 200, $old_archive->to_string;

    my $job;
    combined_like { $job = run_gru_job($app, limit_results_and_logs => []) }
    qr/Removing old archive .*job_1\.zip/, 'archive cache cleanup logged although the result cleanup is skipped';

    is $job->{state}, 'finished', 'result cleanup still considered successful';
    like $job->{result}, qr/Skipping.*exceeds configured percentage 10 %/, 'result cleanup was skipped';
    ok !-e $old_archive, 'archive cache is rotated although the result cleanup was skipped';
    %df_main_storage = %previous_df;
    $mock_df->();
};

subtest 'leftover cleanup is scheduled although the result cleanup is skipped' => sub {
    my $pending = sub {
        $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->total;
    };
    $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})
      ->each(sub { $app->minion->job($_->{id})->remove });
    is $pending->(), 0, 'no cleanup job pending';
    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;
    my %previous_df = %df_main_storage;
    %df_main_storage = (bavail => 11, blocks => 100);
    $mock_df->();

    my $job;
    combined_like { $job = run_gru_job($app, limit_results_and_logs => []) }
    qr/Skipping.*exceeds configured percentage 10 %/s, 'result cleanup skipped';
    is $job->{state}, 'finished', 'limit task considered successful';
    like $job->{result}, qr/Skipping.*exceeds configured percentage 10 %/s, 'limit task finished early';
    is $pending->(), 1, 'leftover cleanup scheduled although the limit task returned early';

    %df_main_storage = %previous_df;
    $mock_df->();
};

subtest 'job details archive cache is left untouched during a dry run' => sub {
    my $archive_cache_root = tempdir();
    my $cache_dir = path($archive_cache_root, 'archive_cache')->make_path;
    local $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $cache_dir->to_string;
    local $app->config->{job_details_archive} = {
        job_details_archive_cache_limit_gb => 0.0000005,
        job_details_archive_cache_min_free_percentage => 1,
        job_details_archive_cache_watermark_percentage => 1,
    };
    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;
    my %previous_df = %df_main_storage;
    %df_main_storage = (bavail => 11, blocks => 100);
    $mock_df->();
    my $now = time;
    my $old_archive = $cache_dir->child('job_1.zip')->spew('x' x 1000);
    utime $now - 200, $now - 200, $old_archive->to_string;

    my $dry_job;
    combined_like { $dry_job = run_gru_job($app, limit_results_and_logs => [{dry_run => 1}]) }
    qr/Starting cleanup for \d+ job groups/, 'dry run processes the job groups';

    is $dry_job->{state}, 'finished', 'dry run considered successful';
    ok -e $old_archive, 'archive cache is not rotated during a dry run';
    %df_main_storage = %previous_df;
    $mock_df->();
};

subtest 'abort early during the loop' => sub {
    # We will simulate `df` returning low space on the first call, and high space on the second call.
    my $df_call_count = 0;
    my @bavail = (5);
    $df_mock->redefine(df => sub ($dir, @) { {bavail => $bavail[$df_call_count++] // 20, blocks => 100} });
    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;

    my $group_bar = $app->schema->resultset('JobGroups')->create({name => 'bar'});
    my $loop_job;
    combined_like { $loop_job = run_gru_job($app, limit_results_and_logs => []) }
qr/Early abort during job groups loop \(halted before processing group 'bar'\): Skipping, free storage space on '.*' exceeds configured percentage 10 % \(free percentage: 20 %\)/,
      'early abort during loop logged';
    is $loop_job->{state}, 'finished', 'result cleanup still considered successful';
    like $loop_job->{notes}->{early_abort_results},
      qr|Skipping.*/openqa/testresults.*exceeds configured percentage 10 % \(free percentage: 20 %\)|,
      'result cleanup aborted early inside the loop';
    $group_bar->delete;

    $mock_df->();    # restore
};

$app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 100;
$app->config->{misc_limits}->{asset_cleanup_max_free_percentage} = 100;
$app->config->{misc_limits}->{cleanup_min_free_dry_run} = 1;

# mock the actual deletion of videos and results; it it tested elsewhere
my $job_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
my %gained_disk_space_by_deleting_video_of_job;
my %gained_disk_space_by_deleting_results_of_job;
my %gained_disk_space_by_deleting_screenshots_of_job;
my $available_bytes_mock = 0;
my $dry_run_expected = 1;
my $delete_video_hook;
$job_mock->redefine(
    delete_videos => sub ($self, $dry) {
        my $job_id = $self->id;
        $delete_video_hook->($job_id) if $delete_video_hook;
        is $dry, $dry_run_expected, "dry run flag passed correctly when deleting videos of $job_id";
        note "delete_videos called for job $job_id (bavail: $available_bytes_mock)";
        return $gained_disk_space_by_deleting_video_of_job{$job_id} // 0;
    });
$job_mock->redefine(
    delete_results => sub ($self, $dry) {
        my $job_id = $self->id;
        is $dry, $dry_run_expected, "dry run flag passed correctly when results videos of $job_id";
        note "delete_results called for job $job_id (bavail: $available_bytes_mock)";
        return (
            $gained_disk_space_by_deleting_results_of_job{$job_id} // 0,
            $gained_disk_space_by_deleting_screenshots_of_job{$job_id} // 0
        );
    });
# note: Not adjusting $available_bytes_mock in these functions because the code does not rely on df except for the initial check.

# turn on the cleanup
$app->config->{misc_limits}->{result_cleanup_min_free_percentage} = 20;

subtest 'df returns bad data' => sub {
    %df_main_storage = (bavail => 10, blocks => 5);
    my $expected_log = qr{Unable to determine storage usage of \'.*/data/openqa/testresults\'};
    my $job = job_log_like $expected_log, 'error logged';
    is $job->{state}, 'failed', 'job considered failed';
    like $job->{result}, $expected_log, 'error if df returns bad results';
};

subtest 'nothing to do' => sub {
    # setup: There is just enough disk space to not trigger the cleanup.
    %df_main_storage = (bavail => 40, blocks => 200);

    my $job = run_gru_job($app, ensure_results_below_threshold => []);
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done, nothing to do', 'nothing to do';
};

subtest 'no jobs present' => sub {
    # setup: There is just not enough disk space but we have not created any jobs so there's still nothing
    #        to cleanup.
    %df_main_storage = (bavail => 39, blocks => 200);

    my $job = run_gru_job($app, ensure_results_below_threshold => []);
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done, no jobs present', 'nothing to do';
};

# create a group with a comment so build 1234 is considered important
my $group_foo
  = $job_groups->create({name => 'foo', comments => [{user_id => $user->id, text => 'tag:1234:important'}]});
$group_foo->discard_changes;

# create one job belonging to the important build and one job which does not belong to it
my $group_id = $group_foo->id;
my $important_job = $jobs->create({TEST => 'important-job', BUILD => '1234', group_id => $group_id});
my $unimportant_job = $jobs->create({TEST => 'unimportant-job', BUILD => '0815', group_id => $group_id});
$important_job->discard_changes;
$unimportant_job->discard_changes;

my $important_job_id = $important_job->id;
my $unimportant_job_id = $unimportant_job->id;

subtest 'unable to make enough room; important job scheduled during the cleanup not touched' => sub {
    # setup: df and delete_videos are still mocked to be always stuck with not enough disk space except for
    #        an important job being scheduled while first video deletion happens. This new job must not be
    #        treated as an unimportant job just because it has only been added during the cleanup. To keep
    #        things simple it is instead supposed to be excluded from the cleanup.
    $delete_video_hook = sub {
        my $new_job = $jobs->create({TEST => 'another-important-job', BUILD => '1234', group_id => $group_id});
        $new_job->discard_changes;
        %gained_disk_space_by_deleting_video_of_job = ($new_job->id => 1);
        $delete_video_hook = undef;
    };

    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$important_job_id.*Deleting\sresults\sof\simportant\sjob\s$important_job_id
    /xs, 'cleanup steps in right order';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, 'Unable to cleanup enough results from results dir', 'unable to make enough room';
};

my $new_job_id = $jobs->search({}, {rows => 1, order_by => {-desc => 'id'}})->first->id;
$delete_video_hook = undef;

subtest 'deleting videos from non-important jobs sufficient' => sub {
    # setup: delete_videos is now mocked to make it look like deleting the video of the unimportant job cleaned
    #        up enough free disk space.
    %gained_disk_space_by_deleting_video_of_job = ($unimportant_job_id => 1);

    my $job = job_log_like qr/Deleting\svideo\sof\sjob\s$unimportant_job_id/s, 'cleanup steps in right order';
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done with results dir after deleting videos from non-important jobs',
      'finished within expected step';
};

subtest 'job done triggers cleanup' => sub {
    my $old = $t->app->log->level;
    $t->app->log->level('error');
    $app->config->{minion_task_triggers}->{on_job_done} = ['limit_results_and_logs'];
    $important_job->done;
    perform_minion_jobs($t->app->minion);
    $important_job->discard_changes;
    my $cleanup_jobs = sub { $t->app->minion->jobs({tasks => ['limit_results_and_logs']})->total };
    my $minion_job = $t->app->minion->jobs({tasks => ['limit_results_and_logs']})->next;
    is $minion_job->{task}, 'limit_results_and_logs', 'cleanup triggered';

    my $cleanup_jobs_before = $cleanup_jobs->();
    $app->config->{minion_task_triggers}->{on_job_done} = [];
    $important_job->done;
    perform_minion_jobs($t->app->minion);
    $important_job->discard_changes;
    is $cleanup_jobs->(), $cleanup_jobs_before, 'no cleanup when not enabled';
    $t->app->log->level($old);
};

subtest 'deleting videos from important jobs sufficient' => sub {
    # setup: delete_videos is now mocked to make it look like deleting the video of the important job cleaned
    #        up enough free disk space.
    %gained_disk_space_by_deleting_video_of_job = ($important_job_id => 1);

    my $job;
    my $output = combined_from { $job = run_gru_job($app, ensure_results_below_threshold => []) };
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done with results dir after deleting videos from important jobs',
      'finished within expected step';
    like $output, qr/Deleting video of important job $important_job_id/, 'video of "old" important job deleted';
    unlike $output, qr/Deleting video.*$new_job_id/, 'video of job more recent important job not considered';
};

# assume video deletion does not do anything for us anymore to let the cleanup algorithm resort to cleaning up all results
%gained_disk_space_by_deleting_video_of_job = ();

# mock df for the subsequent tests so we would actually gain additional disk space over time
%df_main_storage = (bavail => 19, blocks => 100);

subtest 'deleting results from non-important jobs sufficient' => sub {
    # setup: delete_results is now mocked to make it look like deleting the results of the unimportant job cleaned
    #        up enough free disk space.
    %gained_disk_space_by_deleting_results_of_job = ($unimportant_job_id => 1);

    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id
    /xs, 'cleanup steps in right order';
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done with results dir after deleting results from non-important jobs',
      'finished within expected step';
};

subtest 'deleting results from important jobs sufficient' => sub {
    # setup: delete_results is now mocked to make it look like deleting the results of the important job cleaned
    #        up enough free disk space.
    %gained_disk_space_by_deleting_results_of_job = ($important_job_id => 1);

    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$important_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$new_job_id.*
        Deleting\sresults\sof\simportant\sjob\s$important_job_id
    /xs, 'cleanup steps in right order';
    is $job->{state}, 'finished', 'job considered successful';
    is $job->{result}, 'Done with results dir after deleting results from important jobs',
      'finished within expected step';
};

subtest 'jobs in archive not considered by default' => sub {
    # setup: as in the previous subtest but this time the important job is flagged as archived and is therefore
    #        not supposed to be considered
    %gained_disk_space_by_deleting_results_of_job = ($important_job_id => 1);
    $jobs->find($important_job_id)->update({archived => 1});

    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$new_job_id.*
    /xs, 'cleanup steps in right order without archived job mentioned';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, 'Unable to cleanup enough results from results dir',
      'not finished as job that could gain disk space is in the archive';
};

subtest 'jobs in archive considered via archive_cleanup_min_free_percentage' => sub {
    # setup: as in the previous subtest but this time the job is supposed to be deleted from the archive
    $app->config->{misc_limits}->{archive_cleanup_min_free_percentage} = 31;

    my @expected_messages = (
        'Unable to cleanup enough results from results dir',
        'Done with archive after deleting results from important jobs',
    );

    my $job = job_log_like qr/
        Deleting\svideo\sof\simportant\sjob\s$important_job_id.*
        Deleting\sresults\sof\simportant\sjob\s$important_job_id.*
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$new_job_id.*
    /xs, 'cleanup steps in right order';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, join("\n", @expected_messages),
      'not finished as job that could gain disk space is in the archive';
};

subtest 'archive cleanup skipped if archive not full; result dir cleanup still attempted' => sub {
    # setup: as in the previous subtest but this time the archive is not full
    $app->config->{misc_limits}->{archive_cleanup_min_free_percentage} = 30;

    my @expected_messages = ('Unable to cleanup enough results from results dir', 'Nothing to do for archive');
    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$new_job_id.*
    /xs, 'cleanup steps in right order; important and archived job not considered as archive not full';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, join("\n", @expected_messages),
      'not finished as job that could gain disk space is in the archive';
};

subtest 'archive cleanup skipped if archive marker is missing' => sub {
    my $marker_dir = tempdir(CLEANUP => 1);
    my $marker_path = path($marker_dir, '.test-archive-marker');
    local $app->config->{archiving}->{archive_marker} = $marker_path->to_string;
    local $app->config->{misc_limits}->{archive_cleanup_min_free_percentage} = 31;

    my @expected_messages = (
        'Unable to cleanup enough results from results dir',
        "Archive cleanup skipped: The archive is not available (marker '$marker_path' does not exist)."
          . ' Try again later.',
    );
    my $job = job_log_like qr/
        Deleting\svideo\sof\sjob\s$unimportant_job_id.*
        Deleting\sresults\sof\sjob\s$unimportant_job_id.*
        Deleting\svideo\sof\simportant\sjob\s$new_job_id.*
    /xs, 'cleanup steps in right order; archived job not deleted when archive marker is missing';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, join("\n", @expected_messages), 'archive cleanup skipped due to missing marker';
    like $job->{notes}->{archive_cleanup_skipped},
      qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)/,
      'notes archive cleanup skipped';
};

subtest 'deleted screenshots always accounted to main storage' => sub {
    # setup: assume that only the deletion of screenshots has freed the disk space when deleting archived job
    $app->config->{misc_limits}->{cleanup_min_free_dry_run} = 0;
    $app->config->{misc_limits}->{archive_cleanup_min_free_percentage} = 31;
    %gained_disk_space_by_deleting_results_of_job = ();
    %gained_disk_space_by_deleting_screenshots_of_job = ($important_job_id => 1);
    $dry_run_expected = 0;

    my @expected_messages = ('Nothing to do for results dir', 'Unable to cleanup enough results from archive');
    my $job = job_log_like qr/
        Deleting\svideo\sof\simportant\sjob\s$important_job_id.*
        Deleting\sresults\sof\simportant\sjob\s$important_job_id.*
    /xs, 'cleanup steps in right order; important and archived job not considered as archive not full';
    is $job->{state}, 'failed', 'job considered failed';
    is $job->{result}, join("\n", @expected_messages),
      'not finished as job that gained disk space only did so by deleting screenshots on main storage';
};

subtest 'job groups are processed in stateful round-robin order' => sub {
    $schema->txn_begin;

    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 100;

    my $cache_file_path = prjdir() . '/webui/cache/cleanup-status.json';
    unlink $cache_file_path;

    my $g1 = $job_groups->create({name => 'g_one'});
    my $g2 = $job_groups->create({name => 'g_two'});
    my $g3 = $job_groups->create({name => 'g_three'});

    my $job_group_mock = Test::MockModule->new('OpenQA::Schema::Result::JobGroups');
    my @processed;
    $job_group_mock->redefine(
        limit_results_and_logs => sub ($self, @args) {
            push @processed, $self->name if $self->name;
            return {};
        });

    subtest 'processing default ascending ID order when no state cache exists' => sub {
        my $output = combined_from { run_gru_job($app, limit_results_and_logs => []) };
        for my $group ($g1->id .. $g3->id) {
            like $output, qr/Saved cleanup status: last processed group ID is $group$/m,
              "saved cleanup status logged for group $group";
        }

        my %our_groups = (g_one => 1, g_two => 1, g_three => 1);
        my @processed_filtered = grep { $our_groups{$_} } @processed;

        is_deeply \@processed_filtered, ['g_one', 'g_two', 'g_three'],
          'job groups are processed in default order g_one -> g_two -> g_three';

        ok -f $cache_file_path, 'state cache file is automatically created upon processing groups';
        my $content = Mojo::File->new($cache_file_path)->slurp;
        my $data = decode_json($content);
        is $data->{last_processed_job_group_id}, $g3->id, 'state cache records g_three ID as the last processed group';
    };

    subtest 'resuming iteration from the group following last_processed_job_group_id with wrap-around' => sub {
        Mojo::File->new($cache_file_path)->spew(encode_json({last_processed_job_group_id => $g1->id}));

        @processed = ();
        combined_like { run_gru_job($app, limit_results_and_logs => []) }
qr/Resuming job group cleanup after group ID @{[$g1->id]}.*Saved cleanup status: last processed group ID is @{[$g1->id]}/s,
          'resuming job group cleanup and saving status logged';
        my %our_groups = (g_one => 1, g_two => 1, g_three => 1);
        my @processed_filtered = grep { $our_groups{$_} } @processed;

        is_deeply \@processed_filtered, ['g_two', 'g_three', 'g_one'],
          'groups are processed starting with g_two and wrapping back to g_one';
    };

    subtest 'invalid JSON in state cache triggers read warning' => sub {
        Mojo::File->new($cache_file_path)->spew('{"invalid JSON');

        combined_like { run_gru_job($app, limit_results_and_logs => []) }
        qr/Unable to read cleanup status from \Q$cache_file_path\E:/, 'warning logged on read failure';
    };

    subtest 'unable to write state cache triggers write warning' => sub {
        unlink $cache_file_path;
        my $new_cache_file = "$cache_file_path.new";
        mkdir $new_cache_file;

        combined_like { run_gru_job($app, limit_results_and_logs => []) }
        qr/Unable to write cleanup status to \Q$cache_file_path\E:/, 'warning logged on write failure';

        rmdir $new_cache_file;
    };

    unlink $cache_file_path;
    $schema->txn_rollback;
};

subtest 'upfront archiving in limit_results_and_logs' => sub {
    $schema->txn_begin;
    $schema->resultset('Jobs')->delete;

    my $g_foo = $job_groups->create({name => 'foo'});
    my $job_unimportant = $jobs->create(
        {TEST => 'unimportant-job', BUILD => 'unimp', group_id => $g_foo->id, state => 'done', result => 'passed'});
    my $job_important = $jobs->create(
        {TEST => 'important-job', BUILD => 'imp', group_id => $g_foo->id, state => 'done', result => 'passed'});
    my $job_important_2 = $jobs->create(
        {TEST => 'important-job-2', BUILD => 'imp', group_id => $g_foo->id, state => 'done', result => 'passed'});

    my $job_groups_mock = Test::MockModule->new('OpenQA::Schema::Result::JobGroups');
    $job_groups_mock->redefine(important_builds => sub { [['none_tag'], ['imp']] });

    my @archived_ids;
    my $archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
    $archive_mock->redefine(
        archive => sub ($self, @) {
            push @archived_ids, $self->id;
            $self->update({archived => 1});
            return '/path/to/archive/' . $self->id;
        });

    my %storage_data = (
        resultdir() => {bavail => 15, blocks => 100},
        archivedir() => {bavail => 10, blocks => 100});
    my $df_mock = Test::MockModule->new('Filesys::Df', no_auto => 1);
    $df_mock->redefine(
        df => sub ($dir, @) {
            my $data = $storage_data{$dir} // {bavail => 100, blocks => 100};
            return ref $data eq 'CODE' ? $data->() : $data;
        });

    my $archiving = $app->config->{archiving};
    local $archiving->{archive_preserved_important_jobs} = 1;
    local $archiving->{archive_important_jobs_min_free_percentage} = 20;
    local $archiving->{archive_keep_free_percentage} = 5;
    local $archiving->{archive_max_duration} = 300;

    subtest 'does not archive if results and archive are on the same device' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        path(resultdir())->make_path;
        path(archivedir())->make_path;

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Resuming|Starting/s, 'runs cleanup job';

        is_deeply \@archived_ids, [], 'nothing archived when results and archive share a device';
        is $minion_job->{notes}->{archived_jobs}, 0, 'notes 0 archived jobs';
        is $minion_job->{notes}->{archived_result_size}, 0, 'notes 0 archived result size';
        is $minion_job->{notes}->{candidates_examined}, 0, 'notes 0 candidates examined';
        is $minion_job->{notes}->{candidates_without_results}, 0, 'notes 0 candidates without results';
        is $minion_job->{notes}->{archiving_stopped}, 'resultdir and archivedir are on the same device',
          'notes correct stopping reason';
    };

    my $device_mock = Test::MockModule->new('OpenQA::Task::Job::Limit');
    $device_mock->redefine(_dirs_on_same_device => 0);

    subtest 'archives the oldest important job until the results threshold is reached' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        my $df_call_count = 0;
        $storage_data{resultdir()} = sub { {bavail => $df_call_count++ == 0 ? 15 : 25, blocks => 100} };

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Archiving important job @{[$job_important->id]}/, 'logs archiving of first job';

        is_deeply \@archived_ids, [$job_important->id],
          'only the first important job was archived before threshold was reached';
        ok !$jobs->find($job_unimportant->id)->archived, 'unimportant job was not archived';
        is $minion_job->{notes}->{archived_jobs}, 1, 'notes exact count of archived jobs';
        is $minion_job->{notes}->{archiving_stopped}, 'results threshold reached', 'notes correct stopping reason';
    };

    subtest 'stops when the archive floor is reached' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 4, blocks => 100};

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Resuming|Starting/s, 'runs cleanup job';
        is_deeply \@archived_ids, [], 'no jobs archived as archive space is too low';
        is $minion_job->{notes}->{archived_jobs}, 0, 'notes 0 archived jobs';
        is $minion_job->{notes}->{archiving_stopped}, 'archive floor reached', 'stops due to archive floor';
    };

    subtest 'stops when the time budget is exceeded' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};
        local $app->config->{archiving}->{archive_max_duration} = 1;

        my $slow_archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
        $slow_archive_mock->redefine(
            archive => sub ($self, @) {
                sleep 1;
                push @archived_ids, $self->id;
                $self->update({archived => 1});
                return '/path/to/archive/' . $self->id;
            });

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Archiving/s, 'runs cleanup job';
        is_deeply \@archived_ids, [$job_important->id], 'only one job archived as second check exceeded budget';
        is $minion_job->{notes}->{archived_jobs}, 1, 'notes 1 archived job';
        is $minion_job->{notes}->{archiving_stopped}, 'time budget exceeded', 'stops due to time budget';
    };

    subtest 'continues and skips on archive exception' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};

        my $throw_once = 1;
        my $failing_archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
        $failing_archive_mock->redefine(
            archive => sub ($self, @) {
                if ($throw_once && $self->id == $job_important->id) {
                    $throw_once = 0;
                    die 'mocked archive failure';
                }
                push @archived_ids, $self->id;
                $self->update({archived => 1});
                return '/path/to/archive/' . $self->id;
            });

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Failed to archive job @{[$job_important->id]}/, 'logs copy exception and continues';

        is_deeply \@archived_ids, [$job_important_2->id],
          'first job failed and skipped, second job archived successfully';
        is $minion_job->{notes}->{archived_jobs}, 1, 'notes 1 archived job';
        is $minion_job->{notes}->{archiving_stopped}, 'no candidates left', 'notes finished candidates';
    };

    subtest 'does not count jobs whose results were not moved' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};

        my $skip_once = 1;
        my $no_path_archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
        $no_path_archive_mock->redefine(
            archive => sub ($self, @) {
                push @archived_ids, $self->id;
                if ($skip_once && $self->id == $job_important->id) {
                    $skip_once = 0;
                    return undef;
                }
                $self->update({archived => 1});
                return '/path/to/archive/' . $self->id;
            });

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) } qr/Archiving/s,
          'runs cleanup job';

        is_deeply \@archived_ids, [$job_important->id, $job_important_2->id],
          'job without archive path skipped and not retried, next candidate archived';
        is $minion_job->{notes}->{archived_jobs}, 1, 'notes only the job whose results were moved';
    };

    subtest 'skips jobs which are currently processed by another task' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};
        my $guard = $app->minion->guard('process_job_results_for_' . $job_important->id, ONE_DAY);

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Archiving important job @{[$job_important_2->id]}/, 'archives the next candidate';

        is_deeply \@archived_ids, [$job_important_2->id], 'skipped the job which is currently processed';
        is $minion_job->{notes}->{archived_jobs}, 1, 'notes 1 archived job';
        is $minion_job->{notes}->{archiving_stopped}, 'no candidates left', 'notes no further candidates';
    };

    subtest 'continues cleanup when storage usage cannot be determined' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {};

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Upfront archiving skipped: Unable to determine storage usage/, 'logs unknown results storage usage';
        is_deeply \@archived_ids, [], 'no jobs archived when results storage usage is unknown';
        is $minion_job->{state}, 'finished', 'cleanup task still finishes';
        is $minion_job->{notes}->{archiving_stopped}, 'unable to determine results storage usage',
          'notes unknown results storage usage';

        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {};

        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Upfront archiving skipped: Unable to determine storage usage/, 'logs unknown archive storage usage';
        is_deeply \@archived_ids, [], 'no jobs archived when archive storage usage is unknown';
        is $minion_job->{state}, 'finished', 'cleanup task still finishes';
        is $minion_job->{notes}->{archiving_stopped}, 'unable to determine archive storage usage',
          'notes unknown archive storage usage';
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};
    };

    subtest 'continues cleanup when upfront archiving fails unexpectedly' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};

        my $limit_mock = Test::MockModule->new('OpenQA::Task::Job::Limit');
        $limit_mock->redefine(_build_important_conditions => sub { die "mocked condition failure\n" });

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Unable to archive important jobs upfront: mocked condition failure/, 'logs unexpected error and continues';
        is_deeply \@archived_ids, [], 'no jobs archived after the error';
        is $minion_job->{state}, 'finished', 'cleanup task still finishes';
        like $minion_job->{notes}->{archiving_stopped}, qr/error: mocked condition failure/, 'notes the error';
        $limit_mock->unmock('_build_important_conditions');
    };

    subtest 'skips upfront archiving when archive marker is missing' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};
        my $marker_dir = tempdir(CLEANUP => 1);
        my $marker_path = path($marker_dir, '.test-archive-marker');
        local $archiving->{archive_marker} = $marker_path->to_string;

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Upfront archiving skipped: The archive is not available/, 'logs missing archive marker';
        is_deeply \@archived_ids, [], 'no jobs archived when archive marker is missing';
        is $minion_job->{notes}->{archived_jobs}, 0, 'notes 0 archived jobs';
        is $minion_job->{notes}->{archived_result_size}, 0, 'notes 0 archived result size';
        is $minion_job->{notes}->{candidates_examined}, 0, 'notes 0 candidates examined';
        is $minion_job->{notes}->{candidates_without_results}, 0, 'notes 0 candidates without results';
        like $minion_job->{notes}->{archiving_stopped},
          qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)/,
          'notes missing archive marker';

        $marker_path->spurt('ok');
        my $cleanup_marker = Mojo::Util::scope_guard(sub { unlink $marker_path if -e $marker_path });

        my $df_call_count = 0;
        $storage_data{resultdir()} = sub { {bavail => $df_call_count++ == 0 ? 15 : 25, blocks => 100} };
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Archiving important job @{[$job_important->id]}/, 'proceeds with archiving when marker exists';
        is_deeply \@archived_ids, [$job_important->id], 'job archived when marker is present';
    };

    subtest 'stops upfront archiving if marker disappears during archiving' => sub {
        @archived_ids = ();
        $jobs->search({id => [$job_important->id, $job_important_2->id]})->update({archived => 0});
        $storage_data{resultdir()} = {bavail => 15, blocks => 100};
        $storage_data{archivedir()} = {bavail => 10, blocks => 100};
        my $marker_dir = tempdir(CLEANUP => 1);
        my $marker_path = path($marker_dir, '.test-archive-marker-disappear');
        local $archiving->{archive_marker} = $marker_path->to_string;

        $marker_path->spurt('ok');
        my $cleanup_marker = Mojo::Util::scope_guard(sub { unlink $marker_path if -e $marker_path });

        my $transient_archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
        $transient_archive_mock->redefine(
            archive => sub ($self, @) {
                push @archived_ids, $self->id;
                $self->update({archived => 1});
                unlink $marker_path;
                return '/path/to/archive/' . $self->id;
            });

        my $minion_job;
        combined_like { $minion_job = run_gru_job($app, limit_results_and_logs => []) }
        qr/Archiving important job @{[$job_important->id]}/, 'archives first job before marker disappears';
        is_deeply \@archived_ids, [$job_important->id], 'only first job archived before marker disappeared';
        like $minion_job->{notes}->{archiving_stopped}, qr/The archive is not available/,
          'stopped because marker disappeared';
    };

    $schema->txn_rollback;
};

subtest 'dry run of the periodic cleanup' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    path(resultdir)->make_path;
    $job_mock->unmock('delete_results');
    my $cleanup_jobs_before = $app->minion->jobs({tasks => ['ensure_results_below_threshold']})->total;
    my $cache_file_path = prjdir() . '/webui/cache/cleanup-status.json';
    unlink $cache_file_path;

    my $group = $job_groups->create(
        {name => 'dry-run', keep_jobs_in_days => 0, keep_results_in_days => 1, keep_logs_in_days => 1});
    $group->discard_changes;
    my $job = $jobs->create(
        {
            TEST => 'dry-run-expired',
            BUILD => 'dry',
            group_id => $group->id,
            t_created => '2000-01-01 00:00:00',
            result_size => 5,
            logs_present => 1,
        });
    $job->discard_changes;
    my $result_dir = path($job->create_result_dir);
    my $log_file = $result_dir->child('autoinst-log.txt');
    $log_file->spew('12345');
    my $logs_only_job = $jobs->create(
        {
            TEST => 'dry-run-expired-logs-only',
            BUILD => 'dry',
            group_id => $group->id,
            t_created => '2000-01-01 00:00:00',
            result_size => 0,
            logs_present => 1,
        });
    $logs_only_job->discard_changes;
    path($logs_only_job->create_result_dir)->child('autoinst-log.txt')->spew('123');

    $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 10;
    %df_main_storage = (bavail => 11, blocks => 100);
    my $dry_job;
    my $leftover_jobs_before
      = $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->total;
    combined_like { $dry_job = run_gru_job($app, limit_results_and_logs => [{dry_run => 1}]) }
    qr/Ignoring storage usage threshold during dry run.*would delete.*autoinst-log\.txt/s,
      'deletion of results and logs only logged and skip threshold ignored';

    is $dry_job->{state}, 'finished', 'dry run considered successful';
    my $stats = $dry_job->{notes}->{dry_run_stats};
    is $stats->{results_bytes}, 5, 'results bytes of the job covered by the results pass reported';
    is $stats->{logs_bytes}, 3, 'logs bytes reported once for the job only the logs pass covers';
    is $stats->{screenshots_bytes}, 0, 'no screenshots would be deleted';
    is $stats->{jobs_deleted}, 0, 'no jobs would be deleted';
    cmp_ok $stats->{groups}, '>', 0, 'number of processed groups reported';
    is $dry_job->{notes}->{screenshot_cleanup}, 'skipped, dry run', 'screenshot cleanup skipped';
    is $app->minion->jobs({tasks => ['limit_screenshots']})->total, 0, 'no screenshot cleanup jobs enqueued';
    is $app->minion->jobs({tasks => ['ensure_results_below_threshold']})->total, $cleanup_jobs_before,
      'no results cleanup jobs enqueued';
    is $app->minion->jobs({tasks => ['archive_job_results']})->total, 0, 'no archiving jobs enqueued';
    is $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->total,
      $leftover_jobs_before, 'no leftover cleanup job scheduled during dry run';
    ok !-e $cache_file_path, 'cleanup status cache not written';
    $job->discard_changes;
    is $job->result_size, 5, 'result size unchanged';
    is $job->logs_present, 1, 'logs still considered present';
    ok -e $log_file, 'log file still present';

    subtest 'dry run does not archive important jobs' => sub {
        my $archiving = $app->config->{archiving};
        local $archiving->{archive_preserved_important_jobs} = 1;
        local $archiving->{archive_important_jobs_min_free_percentage} = 20;
        local $archiving->{archive_keep_free_percentage} = 5;
        local $archiving->{archive_max_duration} = 300;
        local $df_fake_data{resultdir()} = {bavail => 15, blocks => 100};
        local $df_fake_data{archivedir()} = {bavail => 10, blocks => 100};
        path(archivedir())->make_path;
        my $device_mock = Test::MockModule->new('OpenQA::Task::Job::Limit');
        $device_mock->redefine(_dirs_on_same_device => 0);
        my $archive_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
        my @archived_ids;
        $archive_mock->redefine(archive => sub ($self, @) { push @archived_ids, $self->id });
        my $archiving_group = $job_groups->create(
            {
                name => 'dry-run-archiving',
                comments => [{user_id => $user->id, text => 'tag:dry-archive:important'}]});
        $jobs->create(
            {
                TEST => 'dry-run-important',
                BUILD => 'dry-archive',
                group_id => $archiving_group->id,
                state => 'done',
                result => 'passed'
            });

        my $dry_job;
        combined_like { $dry_job = run_gru_job($app, limit_results_and_logs => [{dry_run => 1}]) }
        qr/Ignoring storage usage threshold during dry run/, 'dry run processes the job groups';
        is_deeply \@archived_ids, [], 'no jobs archived during dry run';
        is $dry_job->{notes}->{archiving_stopped}, 'skipped, dry run', 'notes that archiving was skipped';
    };

    subtest 'subsequent normal run still cleans everything' => sub {
        $app->config->{misc_limits}->{result_cleanup_max_free_percentage} = 100;
        combined_from { run_gru_job($app, limit_results_and_logs => []) };
        $job->discard_changes;
        is $job->result_size, 0, 'result size cleared';
        is $job->logs_present, 0, 'logs not considered present anymore';
        ok !-e $result_dir, 'result dir deleted';
        ok -f $cache_file_path, 'cleanup status cache written';
    };
};

subtest 'dry run reports a job deleted in the first pass only there' => sub {
    $schema->txn_begin;
    local $ENV{OPENQA_BASEDIR} = tempdir;
    path(resultdir)->make_path;
    my $group = $job_groups->create(
        {name => 'dry-run-first-pass', keep_jobs_in_days => 1, keep_results_in_days => 1, keep_logs_in_days => 1});
    $group->discard_changes;
    my $job = $jobs->create(
        {
            TEST => 'expired-in-all-passes',
            BUILD => 'dry',
            group_id => $group->id,
            t_created => '2000-01-01 00:00:00',
            result_size => 5,
            logs_present => 1,
        });
    path($job->create_result_dir)->child('autoinst-log.txt')->spew('12345');

    my $stats = $group->limit_results_and_logs(undef, 1);
    is_deeply $stats, {jobs_deleted => 1, results_bytes => 0, logs_bytes => 0, screenshots_bytes => 0},
      'job reported as deleted only, its results and logs not counted again'
      or always_explain $stats;
    $schema->txn_rollback;
};

subtest 'expired results only searched for jobs still holding results' => sub {
    $schema->txn_begin;
    my $group = $job_groups->create(
        {name => 'expired-results', keep_results_in_days => 1, keep_important_results_in_days => 0});
    $group->discard_changes;
    my @common_args = (BUILD => 'expired', t_created => '2000-01-01 00:00:00', group_id => $group->id);
    my %job_id_by_desc
      = map { $_->{desc} => $jobs->create({TEST => $_->{desc}, result_size => $_->{result_size}, @common_args})->id } (
        {desc => 'results present', result_size => 42},
        {desc => 'result size unknown', result_size => undef},
        {desc => 'results already deleted', result_size => 0},
      );
    my @expired = sort { $a <=> $b } map { $_->id } @{$group->find_jobs_with_expired_results};
    my @expected = sort { $a <=> $b } @job_id_by_desc{'results present', 'result size unknown'};
    is_deeply \@expired, \@expected, 'only jobs with results or unknown result size returned'
      or always_explain \@expired;
    $schema->txn_rollback;
};

subtest 'df-based results cleanup skips jobs whose results are already gone' => sub {
    my $group = $job_groups->create({name => 'df-skip-cleaned'});
    my $with_results
      = $jobs->create({TEST => 'with-results', BUILD => 'df', group_id => $group->id, result_size => 42});
    my $cleaned = $jobs->create({TEST => 'cleaned', BUILD => 'df', group_id => $group->id, result_size => 0});
    my @visited_for_results;
    my $mocked_delete_results = OpenQA::Schema::Result::Jobs->can('delete_results');
    $job_mock->redefine(
        delete_results => sub ($self, $dry) {
            push @visited_for_results, $self->id;
            $self->$mocked_delete_results($dry);
        });
    my ($margin_bytes, $margin_bytes_main_storage) = (-1, -1);
    combined_from {
        OpenQA::Task::Job::Limit::_delete_results($dry_run_expected, $jobs, $cleaned->id, [], [], \$margin_bytes,
            \$margin_bytes_main_storage, 0);
    };
    $job_mock->redefine(delete_results => $mocked_delete_results);
    my %visited = map { $_ => 1 } @visited_for_results;
    ok $visited{$with_results->id}, 'job with results visited' or always_explain \@visited_for_results;
    ok !$visited{$cleaned->id}, 'job without results not visited' or always_explain \@visited_for_results;
};

subtest 'deleting leftover archived results' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    my $archived_job = $jobs->create(
        {TEST => 'archived-leftover', BUILD => 'leftover', state => 'done', result => 'passed', archived => 1});
    my $kept_job
      = $jobs->create(
        {TEST => 'kept-leftover', BUILD => 'leftover', state => 'done', result => 'passed', archived => 0});
    my $archived_high_job = $jobs->create(
        {
            id => 500001,
            TEST => 'archived-high-prefix',
            BUILD => 'leftover',
            state => 'done',
            result => 'passed',
            archived => 1
        });
    my $dir_of = sub ($job) {
        path(resultdir(), path($job->num_prefix_dir)->basename, sprintf '%08d-leftover', $job->id);
    };
    my $leftover_dir = $dir_of->($archived_job);
    my $kept_dir = $dir_of->($kept_job);
    my $high_leftover_dir = $dir_of->($archived_high_job);
    $leftover_dir->make_path->child('some-file')->spew('leftover');
    $kept_dir->make_path;
    $high_leftover_dir->make_path->child('some-file')->spew('high-leftover');

    my $old_copy = path(archivedir(), 'testresults', '00000', '00001234-old.partial.4711')->make_path;
    my $fresh_copy = path(archivedir(), 'testresults', '00000', '00001234-fresh.partial.4711')->make_path;
    my $old_time = time - 2 * ONE_DAY;
    utime $old_time, $old_time, "$old_copy";

    my $minion_job;
    combined_like { $minion_job = run_gru_job($app, delete_leftover_results => []) }
    qr/Removed \d+ of \d+ leftover result directories/s, 'runs leftover cleanup job';

    ok !-e $leftover_dir, 'results of archived job removed';
    ok -e $kept_dir, 'results of job which is not archived kept';
    ok !-e $high_leftover_dir, 'results of archived job in a higher prefix directory removed';
    ok !-e $old_copy, 'old aborted copy removed';
    ok -e $fresh_copy, 'recent aborted copy kept';
    is $minion_job->{notes}->{removed_result_dirs}, 2, 'notes removed result directories';
    is $minion_job->{notes}->{removed_aborted_copies}, 1, 'notes removed aborted copies';
    cmp_ok $minion_job->{notes}->{checked_result_dirs}, '>=', 3, 'notes checked result directories';
};

subtest 'leftover cleanup tolerates missing directories' => sub {
    my $module_mock = Test::MockModule->new('OpenQA::Task::Job::LeftoverResults', no_auto => 1);
    $module_mock->redefine(
        resultdir => sub ($archived = 0) { $archived ? '/nonexistent/archive/testresults' : '/nonexistent/results' });
    my $minion_job;
    combined_like { $minion_job = run_gru_job($app, delete_leftover_results => []) }
    qr/Removed 0 of 0 leftover result directories/, 'runs cleanup job without directories';
    is $minion_job->{notes}->{checked_result_dirs}, 0, 'nothing checked without a results directory';
    is $minion_job->{notes}->{removed_aborted_copies}, 0, 'nothing removed without an archive directory';
    undef $module_mock;
};

subtest 'leftover cleanup counts only removed directories' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    my $archived_job = $jobs->create(
        {TEST => 'archived-unremovable', BUILD => 'leftover', state => 'done', result => 'passed', archived => 1});
    my $leftover_dir
      = path(resultdir(), path($archived_job->num_prefix_dir)->basename, sprintf '%08d-unremovable', $archived_job->id)
      ->make_path;
    my $copy = path(archivedir(), 'testresults', '00000', '00001234-unremovable.partial.4711')->make_path;
    my $old_time = time - 2 * ONE_DAY;
    utime $old_time, $old_time, "$copy";

    my $module_mock = Test::MockModule->new('OpenQA::Task::Job::LeftoverResults', no_auto => 1);
    $module_mock->redefine(remove_tree_collecting_errors => sub ($dir) { "$dir: Permission denied" });

    my $minion_job;
    combined_like { $minion_job = run_gru_job($app, delete_leftover_results => []) }
    qr{Unable to remove leftover results '.*unremovable': .*Permission denied.*Unable to remove aborted archive copy}s,
      'logs failed removals';

    is $minion_job->{state}, 'finished', 'cleanup job not failed by failed removals';
    is $minion_job->{notes}->{removed_result_dirs}, 0, 'failed removal not counted as removed result directory';
    is $minion_job->{notes}->{removed_aborted_copies}, 0, 'failed removal not counted as removed aborted copy';
    ok -e $leftover_dir, 'unremovable result directory kept';
    ok -e $copy, 'unremovable aborted copy kept';
    undef $module_mock;
    $leftover_dir->remove_tree;
    $copy->remove_tree;
};

subtest 'leftover cleanup tolerates copies vanishing during the walk' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    my $vanishing = path(archivedir(), 'testresults', '00000', '00001234-vanishing.partial.4711')->make_path;
    my $old_time = time - 2 * ONE_DAY;
    utime $old_time, $old_time, "$vanishing";
    my $file_stat = \&Mojo::File::stat;
    my $stat_mock = Test::MockModule->new('Mojo::File', no_auto => 1);
    $stat_mock->redefine(stat => sub ($self) { "$self" =~ /vanishing/ ? undef : $file_stat->($self) });

    my $minion_job;
    combined_like { $minion_job = run_gru_job($app, delete_leftover_results => []) } qr/Removed \d+ of \d+/s,
      'runs cleanup job while a copy disappears';

    is $minion_job->{state}, 'finished', 'cleanup job not failed by a disappearing copy';
    ok -e $vanishing, 'copy which disappeared before its age could be checked kept';
    undef $stat_mock;
    $vanishing->remove_tree;
};

subtest 'leftover cleanup is enqueued once' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    my $pending = sub {
        $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->total;
    };
    is $pending->(), 1, 'cleanup job pending before the next run';
    $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})
      ->each(sub { $app->minion->job($_->{id})->remove });
    is $pending->(), 0, 'pending cleanup jobs removed';
    combined_like { run_gru_job($app, limit_results_and_logs => []) } qr/Resuming|Starting/s, 'runs cleanup job';
    is $pending->(), 1, 'cleanup job enqueued by the limit task';
    my $job_info = $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->next;
    cmp_ok $job_info->{delayed}, '>=', time + ONE_DAY - 10, 'cleanup job delayed by one day';
    combined_like { run_gru_job($app, limit_results_and_logs => []) } qr/Resuming|Starting/s, 'runs cleanup job';
    is $pending->(), 1, 'no further cleanup job enqueued while one is pending';
};

done_testing();
