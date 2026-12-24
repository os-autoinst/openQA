#!/usr/bin/env perl    ## no critic (Modules::ProhibitExcessMainComplexity)
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Utils;
use OpenQA::Jobs::Constants;
use OpenQA::JobDependencies::Constants;
use OpenQA::JobGroupDefaults;
use OpenQA::Schema::Result::Jobs;
use OpenQA::Needles;
use File::Copy;
require OpenQA::Test::Database;
use OpenQA::Test::Utils qw(run_gru_job perform_minion_jobs);
use OpenQA::Test::TimeLimit '160';
use Test::MockModule;
use Test::Mojo;
use Test::Warnings qw(:report_warnings warning);
use Test::Output qw(combined_like combined_unlike);
use OpenQA::Test::Case;
use File::Which 'which';
use File::Path ();
use Mojo::Util qw(dumper scope_guard);
use Date::Format 'time2str';
use Fcntl ':mode';
use Mojo::File qw(path tempdir);
use Mojo::Log;
use Mojo::Message::Response;
use Storable qw(store retrieve);
use Mojo::IOLoop;
use Cwd qw(getcwd);
use File::Copy::Recursive qw(dircopy);
use utf8;
use Time::Seconds;

package Test::CandidateQueryCounter;
use Mojo::Base 'DBIx::Class::Storage::Statistics', -signatures;

sub print ($self, $msg) { }

sub query_start ($self, $sql, @params) {
    $self->{candidate_queries}++ if $sql =~ /FROM jobs me/ && $sql =~ /ORDER BY id ASC LIMIT/;
}

package main;

plan skip_all => 'set HEAVY=1 to execute (takes longer)' unless $ENV{HEAVY};

BEGIN {
    # Check for status updates of Minion jobs in enqueue_and_keep_track immediately
    $ENV{OPENQA_GRU_TASK_TRACK_INTERVAL} = 0;

    # Avoid using tester's ~/.gitconfig
    delete $ENV{HOME};
}

# Avoid tampering with git checkout
my $workdir = tempdir("$FindBin::Script-XXXX", TMPDIR => 1);
my $guard = scope_guard sub { chdir $FindBin::Bin };
chdir $workdir;
mkdir 't';
dircopy "$FindBin::Bin/$_", "$workdir/t/$_" or BAIL_OUT($!) for qw(data testresults fixtures);

# mock asset deletion
# * prevent removing assets from database and file system
# * keep track of calls to OpenQA::Schema::Result::Assets::delete and OpenQA::Schema::Result::Assets::remove_from_disk
my $tempdir = tempdir('assets-XXXX', TMPDIR => 1);
my $deleted = $tempdir->child('deleted');
my $removed = $tempdir->child('removed');
sub mock_deleted () { -e $deleted ? retrieve($deleted) : [] }
sub mock_removed () { -e $removed ? retrieve($removed) : [] }
sub reset_mocked_asset_deletions () { unlink $tempdir->child($_) for qw(removed deleted) }
my $assets_result_mock = Test::MockModule->new('OpenQA::Schema::Result::Assets');
$assets_result_mock->redefine(
    delete => sub ($self) {
        $self->remove_from_disk;
        store([], $deleted) unless -e $deleted;
        my $array = retrieve($deleted);
        push @$array, $self->name;
        store($array, $deleted);
    });
$assets_result_mock->redefine(
    remove_from_disk => sub ($self) {
        store([], $removed) unless -e $removed;
        my $array = retrieve($removed);
        push @$array, $self->name;
        store($array, $removed);
    });
$assets_result_mock->redefine(refresh_size => sub { });

# setup test config and database
my $test_case = OpenQA::Test::Case->new(config_directory => "$FindBin::Bin/data/41-audit-log");
my $schema = $test_case->init_data(fixtures_glob => '01-jobs.pl 04-products.pl');
my $jobs = $schema->resultset('Jobs');
my $job_groups = $schema->resultset('JobGroups');
my $job_dependencies = $schema->resultset('JobDependencies');
my $parent_groups = $schema->resultset('JobGroupParents');
my $assets = $schema->resultset('Assets');
my $job_assets = $schema->resultset('JobsAssets');

# prevent creating archiving tasks for job 99947
$jobs->find(99947)->update({archived => 1});

# move group 1002 into a parent group
# note: This shouldn't change much because 1002 will be the only child and the same limit applies.
#       However, the size of exclusively kept assets is moved to the parent-level.
$parent_groups->create({id => 1, name => 'parent of "opensuse test"', size_limit_gb => 100});
$job_groups->search({id => 1002})->update({parent_id => 1});

# refresh assets only once and prevent adding untracked assets
my $assets_mock = Test::MockModule->new('OpenQA::Schema::ResultSet::Assets');
$schema->resultset('Assets')->refresh_assets();
$assets_mock->redefine(scan_for_untracked_assets => sub { });
$assets_mock->redefine(refresh_assets => sub { });

my $t = Test::Mojo->new('OpenQA::WebAPI');

# launch an additional app to serve some file for testing blocking downloads
my $mojo_port = OpenQA::Utils::reserve_ports(['webui'])->sockport;
my $webapi = OpenQA::Test::Utils::create_webapi($mojo_port, sub { });

# define a fix asset_size_limit configuration for this test to be independent of the default value
# we possibly want to adjust without going into the details of this test
my $app = $t->app;
my $minion = $app->minion;
my $cfg = $app->config;
my $limits = $cfg->{misc_limits};
$cfg->{default_group_limits}->{asset_size_limit} = 100;
$limits->{prio_throttling_patterns} = '';
$limits->{prio_throttling_data} = {};

# Non-Gru task
# uncoverable statement
$minion->add_task(
    # uncoverable statement count:2
    # uncoverable statement count:3
    # uncoverable statement count:4
    # uncoverable statement count:5
    some_random_task => sub ($job, @args) { $job->finish({pid => $$, args => \@args}) });

# Gru retry task
# uncoverable statement
$minion->add_task(
    # uncoverable statement
    # uncoverable statement count:2
    # uncoverable statement count:3
    gru_retry_task => sub ($job, @args) {
        # uncoverable statement
        return $job->retry({delay => 30})
          unless my $guard = $job->minion->guard('limit_gru_retry_task', ONE_HOUR);
    });
$minion->add_task(wait_for_grutask => sub (@) { undef });

# Gru task that reached failed/finished manually
# uncoverable statement
$minion->add_task(
    # uncoverable statement
    # uncoverable statement count:2
    # uncoverable statement count:3
    gru_manual_task => sub ($job, $todo) {
        return $job->note(user_error => 'user error') && $job->finish('Manual user error')    # uncoverable statement
          if $todo eq 'user_error';    # uncoverable statement
        return $job->fail('Manual fail') if $todo eq 'fail';    # uncoverable statement
        $job->finish('Manual finish') if $todo eq 'finish';    # uncoverable statement
        return undef unless $todo eq 'die';    # uncoverable statement
        warn 'About to throw';    # uncoverable statement
        die 'Thrown fail';    # uncoverable statement
    });

subtest 'enqueue and keep track of gru task' => sub {
    my $backend = $minion->backend;
    my $gru_mock = Test::MockModule->new('OpenQA::Shared::Plugin::Gru');
    $gru_mock->redefine(has_workers => 1);

    my %job_count;
    my $enqueue_and_keep_track = sub ($task_name, $args, $handler) {
        my ($id, @results);
        my $p = $app->gru->enqueue_and_keep_track(
            task_name => $task_name,
            task_description => 'test task',
            task_args => $args
        );
        my $handle = sub (@res) { push @results, @res };
        $p->then($handle)->catch($handle)->finally(sub () { Mojo::IOLoop->stop });
        $job_count{$task_name}++;
        $id = Mojo::IOLoop->recurring(
            0 => sub ($loop) {
                my $jobs = $backend->list_jobs(0, undef, {tasks => [$task_name]})->{jobs};
                return unless @$jobs;
                $loop->remove($id);
                is @$jobs, $job_count{$task_name}, 'one job has been created';
                $handler->($jobs->[0]);
            });
        Mojo::IOLoop->start;
        return @results;
    };

    subtest 'job is removed' => sub {
        my ($result, $error_code) = $enqueue_and_keep_track->(
            some_random_task => [],
            sub ($job) { $backend->remove_job($job->{id}) });
        like $result->{error}, qr/Minion job \d+.*removed/, 'specific error message present';
        is $error_code, 500, 'the minion job vanishing is considered a server error';
    };

    subtest 'job fails' => sub {
        my ($result, $error_code) = $enqueue_and_keep_track->(
            gru_manual_task => ['fail'],
            sub ($job) { perform_minion_jobs($minion) });
        like $result->{error}, qr/task failed.*Manual fail/, 'specific error message present';
        is $error_code, 500, 'the minion job failing is considered a server error';
    };

    subtest 'job succeeds' => sub {
        my ($result, $error_code) = $enqueue_and_keep_track->(
            gru_manual_task => ['user_error'],
            sub ($job) { perform_minion_jobs($minion) });
        is $result, 'Manual user error', 'result returned';
        is $error_code, undef, 'no error returned';
    };

    subtest 'enqueue with delay and run_at' => sub {
        my $delayed_job = $app->gru->enqueue('wait_for_grutask', {}, {delay => 60});
        my $minion_job = $minion->job($delayed_job->{minion_id});
        is $minion_job->info->{state}, 'inactive', 'job with delay is inactive';
        cmp_ok $minion_job->info->{delayed}, '>=', time + 50, 'job delayed in minion';
        my $now_mock = Test::MockModule->new('OpenQA::Shared::Plugin::Gru', no_auto => 1);
        $now_mock->redefine(now => sub { DateTime->from_epoch(epoch => 1_000_000_000, time_zone => 'UTC') });
        my $mocked_job = $app->gru->enqueue('wait_for_grutask', {}, {delay => 60});
        my $mocked_gru = $schema->resultset('GruTasks')->find($mocked_job->{gru_id});
        is $mocked_gru->run_at->strftime('%F %T'), '2001-09-09 01:47:40',
          'gru task run_at of a delayed task is the UTC instant of the delay';
        undef $now_mock;

        my $run_at_dt = DateTime->now->add(seconds => 120);
        my $run_at_job = $app->gru->enqueue('wait_for_grutask', {}, {run_at => $run_at_dt});
        my $minion_run_at = $minion->job($run_at_job->{minion_id});
        cmp_ok $minion_run_at->info->{delayed}, '>=', time + 100, 'job with run_at DateTime delayed in minion';

        my $run_at_epoch_job = $app->gru->enqueue('wait_for_grutask', {}, {run_at => time + 180});
        my $minion_epoch = $minion->job($run_at_epoch_job->{minion_id});
        cmp_ok $minion_epoch->info->{delayed}, '>=', time + 160, 'job with run_at epoch delayed in minion';
    };
};

# list initially existing assets
my $dbh = $schema->storage->dbh;
my $initial_aessets = $dbh->selectall_arrayref('select * from assets order by id;');
note 'initially existing assets:';
note dumper($initial_aessets);

sub find_kept_assets_with_last_jobs () {
    my $last_used_jobs = $assets->search(
        {
            -not => {
                -or => {
                    name => {-in => mock_removed()},
                    last_use_job_id => undef
                },
            }
        },
        {
            order_by => {-asc => 'last_use_job_id'}});
    return [map { {asset => $_->name, job => $_->last_use_job_id} } $last_used_jobs->all];
}
is_deeply find_kept_assets_with_last_jobs, [], 'initially, none of the assets has the job of its last use assigned';
is $job_groups->find(1001)->exclusively_kept_asset_size,
  undef, 'initially no size for exclusively kept assets accumulated';

# understanding / revising these tests requires understanding the
# assets in the test database. As I write this, there are 6 assets
# in the Assets schema. assets 1, 2, 3, 4 and 5 are in job group 1001.
# assets 2 and 6 are in job group 1002. asset 5 is fixed, meaning
# limit_assets will see it but ignore it quite early on: it will
# never be deleted, nor will it ever be explicitly 'kept' and seen
# by the find_kept_assets_with_last_jobs query above (as it won't
# have a last_use_job_id).
#
# So essentially on each run through of limit_assets, it will first
# run through group 1001 and consider assets 3, 2, 1 and 4 in that
# order (as the most recent job associated with 4 is older than the
# most recent job associated with 1, and so on). Then it will run
# through group 1002 and consider assets 2 and 6 in that order. If
# group 1001 selects 2 for deletion, 1002 may cause it to be 'kept',
# but that is the only likely interaction between the groups.
#
# asset 2 is also associated with a running job, so even if it is
# scheduled for deletion after both groups 1001 and 1002 are checked,
# it should never actually get deleted.
#
# For this test we update the size of all assets to be 18 GiB
# so both groups should be under the size limit, and no deletion
# should occur.
my $gib = 1024 * 1024 * 1024;
$assets->update({size => 18 * $gib});
run_gru_job($t->app, 'limit_assets');

is_deeply mock_removed(), [], "nothing should have been 'removed' at size 18GiB";
is_deeply mock_deleted(), [], "nothing should have been 'deleted' at size 18GiB";

my @expected_last_jobs_no_removal = (
    {asset => 'openSUSE-Factory-staging_e-x86_64-Build87.5011-Media.iso', job => 99926},
    {asset => 'openSUSE-13.1-x86_64.hda', job => 99946},
    {asset => 'openSUSE-13.1-DVD-i586-Build0091-Media.iso', job => 99947},
    {asset => 'testrepo', job => 99961},
    {asset => 'openSUSE-13.1-DVD-x86_64-Build0091-Media.iso', job => 99963},
    {asset => 'openSUSE-13.1-GNOME-Live-i686-Build0091-Media.iso', job => 99981},
);

is_deeply find_kept_assets_with_last_jobs, \@expected_last_jobs_no_removal, 'last jobs correctly assigned';

# job group 1001 should exclusively keep 3, 1, 5 and 4
is $job_groups->find(1001)->exclusively_kept_asset_size,
  72 * $gib, 'kept assets for group 1001 accumulated (18 GiB per asset)';
# parent group 1 should exclusively keep 2 and 6 belonging to its job group 1002
is $parent_groups->find(1)->exclusively_kept_asset_size,
  36 * $gib, 'kept assets for group 1 accumulated (18 GiB per asset)';
# 1002 should exclusively keep 2 and 6
is $job_groups->find(1002)->exclusively_kept_asset_size,
  0, 'nothing accumulated for individual job group within parent';


# at size 24GiB, group 1001 is over the 80% threshold but under the 100GiB
# limit - still no removal should occur.
$assets->update({size => 24 * $gib});
run_gru_job($t->app, 'limit_assets');

is_deeply mock_removed(), [], "nothing should have been 'removed' at size 24GiB";
is_deeply mock_deleted(), [], "nothing should have been 'deleted' at size 24GiB";

is_deeply find_kept_assets_with_last_jobs, \@expected_last_jobs_no_removal, 'last jobs have not been altered';

# job group 1001 should exclusively keep the same as above
is $job_groups->find(1001)->exclusively_kept_asset_size, 4 * 24 * $gib,
  'kept assets for group 1001 accumulated, job over threshold not taken into account (24 GiB per asset)';
# parent group 1 should exclusively keep the same as above
is $parent_groups->find(1)->exclusively_kept_asset_size, 2 * 24 * $gib,
  'kept assets for group 1002 accumulated (24 GiB per asset)';

# at size 26GiB, 1001 is over the limit, so removal should occur. Removing
# just one asset - #4 - will get under the 80GiB threshold.
$assets->update({size => 26 * $gib});
run_gru_job($t->app, 'limit_assets');

is scalar @{mock_removed()}, 1, "asset is 'removed' at size 26GiB";
is scalar @{mock_deleted()}, 1, "asset is 'deleted' at size 26GiB";

is_deeply
  find_kept_assets_with_last_jobs,
  [
    {asset => 'openSUSE-13.1-x86_64.hda', job => 99946},
    {asset => 'openSUSE-13.1-DVD-i586-Build0091-Media.iso', job => 99947},
    {asset => 'testrepo', job => 99961},
    {asset => 'openSUSE-13.1-DVD-x86_64-Build0091-Media.iso', job => 99963},
    {asset => 'openSUSE-13.1-GNOME-Live-i686-Build0091-Media.iso', job => 99981}
  ],
  'last jobs still present but first one deleted';

# job group 1001 should exclusively keep 3, 5 and 1
is $job_groups->find(1001)->exclusively_kept_asset_size, 3 * 26 * $gib,
  'kept assets for group 1001 accumulated and deleted asset not taken into account (26 GiB per asset)';
# parent group 1 should exclusively keep 2 and 6 belonging to its job group 1002
is $parent_groups->find(1)->exclusively_kept_asset_size, 2 * 26 * $gib,
  'kept assets for group 1002 accumulated (26 GiB per asset)';

reset_mocked_asset_deletions;

# at size 34GiB, 1001 is over the limit, so removal should occur.
$assets->update({size => 34 * $gib});
run_gru_job($t->app, 'limit_assets');

is scalar @{mock_removed()}, 1, "asset is 'removed' at size 34GiB";
is scalar @{mock_deleted()}, 1, "asset is 'deleted' at size 34GiB";

is_deeply
  find_kept_assets_with_last_jobs,
  [
    {asset => 'openSUSE-13.1-x86_64.hda', job => 99946},
    {asset => 'openSUSE-13.1-DVD-i586-Build0091-Media.iso', job => 99947},
    {asset => 'testrepo', job => 99961},
    {asset => 'openSUSE-13.1-DVD-x86_64-Build0091-Media.iso', job => 99963},
    {asset => 'openSUSE-13.1-GNOME-Live-i686-Build0091-Media.iso', job => 99981}
  ],
  'last jobs still present but first two deleted';

# 1001 should exclusively keep 1, 3 and 5
is $job_groups->find(1001)->exclusively_kept_asset_size, 2 * 34 * $gib,
  'kept assets for group 1001 accumulated and deleted asset not taken into account (34 GiB per asset)';
# parent group 1 should exclusively keep 2 and 6 belonging to its job group 1002
is $parent_groups->find(1)->exclusively_kept_asset_size, 2 * 34 * $gib,
  'kept assets for group 1002 accumulated (34 GiB per asset)';

reset_mocked_asset_deletions;

subtest 'assets associated with pending jobs are preserved' => sub {
    # set the most recent job for asset 1 (which is supposed to be 99947) to PENDING to test protection of
    # assets for PENDING jobs which would otherwise be removed
    my $pending_asset = $assets->find(1);
    my $pending_asset_name = $pending_asset->name;
    my $other_asset_name = 'openSUSE-Factory-staging_e-x86_64-Build87.5011-Media.iso';
    my $most_reject_job_for_asset_1 = $job_assets->find({asset_id => 1}, {order_by => {-desc => 'job_id'}, rows => 1});
    $most_reject_job_for_asset_1 = $most_reject_job_for_asset_1->job if $most_reject_job_for_asset_1;
    is $most_reject_job_for_asset_1->id,
      99947, "job 99947 is actually the most recent job of asset $pending_asset_name";
    my $pending_job = $jobs->find(99947);
    $pending_job->update({state => RUNNING, result => NONE, t_created => '1970-01-01 00:00:00'});

    # ensure that the asset will actually be removed
    # note: The big size is not completely arbitrarily chosen. It must be bigger than the size of the relevant
    #       group (which is group 1001) so it would *never* survive the cleanup regardless of the order the assets
    #       are considered.
    $pending_asset->update({size => 2e11, fixed => 0});

    subtest 'pending asset preserved' => sub {
        run_gru_job($t->app, 'limit_assets');
        my ($removed_assets, $deleted_assets) = (mock_removed, mock_deleted);
        is_deeply $removed_assets, [$other_asset_name],
          "only other asset $other_asset_name has been removed with 99947 pending"
          or always_explain $removed_assets;
        is_deeply $deleted_assets, [$other_asset_name],
          "only other asset $other_asset_name has been deleted with 99947 pending"
          or always_explain $deleted_assets;
    };

    reset_mocked_asset_deletions;

    subtest 'pending asset preserved even though the most recent job associated with the asset is not pending' => sub {
        # add another job associated with the asset which is *not* pending
        my $another_associated_job
          = $jobs->create({id => 199947, TEST => 'job-with-asset-1', state => DONE, result => PASSED});
        $job_assets->create({asset_id => 1, job_id => $another_associated_job->id});

        run_gru_job($t->app, 'limit_assets');
        my ($removed_assets, $deleted_assets) = (mock_removed, mock_deleted);
        is_deeply $removed_assets, [$other_asset_name],
          "only other asset $other_asset_name has been removed with 99947 pending"
          or always_explain $removed_assets;
        is_deeply $deleted_assets, [$other_asset_name],
          "only other asset $other_asset_name has been deleted with 99947 pending"
          or always_explain $deleted_assets;
        $another_associated_job->discard_changes;
        $another_associated_job->delete;
    };

    reset_mocked_asset_deletions;

    subtest 'asset will be removed when the job is no longer pending' => sub {
        $pending_job->update({state => DONE, result => PASSED});
        run_gru_job($t->app, 'limit_assets');
        my ($removed_assets, $deleted_assets) = (mock_removed, mock_deleted);
        is_deeply
          [sort @$removed_assets],
          [$pending_asset_name, $other_asset_name],
          "asset $pending_asset_name has been removed with 99947 no longer pending"
          or always_explain $removed_assets;
        is_deeply
          [sort @$deleted_assets],
          [$pending_asset_name, $other_asset_name],
          "asset $pending_asset_name has been deleted with 99947 no longer pending"
          or always_explain $deleted_assets;
    # note: The main purpose of this subtest is to cross-check whether this test is actually working. If the asset would
      #       still not be cleaned up here that would mean the pending state makes no difference for this test and it is
        #       therefore meaningless.
    };
};

sub create_temp_job_log_file ($resultdir) { path($resultdir)->make_path->child('autoinst-log.txt')->touch }

subtest 'limit_results_and_logs gru task cleans up logs' => sub {
    # create an expired groupless job
    my $c = $t->app->config->{default_group_limits};
    my $expired = time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * ($c->{log_storage_duration} + 1), 'UTC');
    my $jobs = $t->app->schema->resultset('Jobs');
    my $groupless_job = $jobs->create({TEST => 'groupless-job', t_created => $expired});
    $groupless_job->update({result_dir => "$tempdir/groupless-job", logs_present => 1});

    # make job 99937 from group 1001 expired
    my $job = $jobs->find(99937);
    $job->update({t_created => $expired});

    # create a log file for both jobs and run the cleanup
    my $log_file_for_job = create_temp_job_log_file($job->result_dir);
    my $log_file_for_groupless_job = create_temp_job_log_file($groupless_job->result_dir);
    my $no_group = $schema->resultset('JobGroups')->new({});
    my %expired_jobs = map { $_->id => 1 } @{$no_group->find_jobs_with_expired_logs};
    is $expired_jobs{$groupless_job->id}, 1, 'groupless job considered expired' or always_explain \%expired_jobs;
    run_gru_job $t->app, 'limit_results_and_logs';
    ok !-e $log_file_for_job, 'log file for job in group got cleaned';
    ok !-e $log_file_for_groupless_job, 'log file for groupless job got cleaned';
};

subtest 'limit_temp_needle_refs task cleans up temp needle refs exceeding retention' => sub {
    my $temp_dir = path(OpenQA::Needles::temp_dir);
    is $temp_dir, 't/data/openqa/webui/cache/needle-refs', 'needle temp dir determined as expected';
    $temp_dir->child($_)->make_path for qw(ref1 ref2);
    my @old_needle_files = ("$temp_dir/ref1/needle_old.png", "$temp_dir/ref1/needle_old.json");
    my @new_needle_files = ("$temp_dir/ref2/needle_new.png", "$temp_dir/ref2/needle_new.json");
    my $now = time;
    my $old_timestamp = $now - (2 * ONE_HOUR + 1);
    my $new_timestamp = $now - ONE_MINUTE + 1;
    foreach my $file (@old_needle_files) {
        path($file)->touch;
        utime $old_timestamp, $old_timestamp, $file;
    }
    foreach my $file (@new_needle_files) {
        path($file)->touch;
        utime $new_timestamp, $new_timestamp, $file;
    }

    # enqueue and run cleanup
    my $minion = $minion;
    my $id = $minion->enqueue('limit_temp_needle_refs');
    ok defined $id, 'job enqueued';
    perform_minion_jobs $minion;
    my $job_info = $minion->job($id)->info;
    subtest 'cleanup result' => sub {
        is $job_info->{state}, 'finished', 'job finished';
        ok !-e, "old file '$_' cleaned up" for @old_needle_files;
        ok !-e "$temp_dir/ref1", 'empty directory removed';
        ok -e, "new file '$_' preserved" for @new_needle_files;
    } or diag explain $job_info;
};

subtest 'limit audit events' => sub {
    my $app = $t->app;
    my $audit_events = $app->schema->resultset('AuditEvents');
    my $startup_events = $audit_events->search({event => 'startup'});
    is $startup_events->count, 2, 'two startup events present';

    $startup_events->first->update({t_created => '2019-01-01'});
    run_gru_job($t->app, 'limit_audit_events');
    is $audit_events->search({event => 'startup'})->count, 1, 'old startup event deleted';
};

subtest 'archiving and labeling jobs to be considered important' => sub {
    is $minion->jobs({tasks => ['archive_job_results']})->total, 0, 'no archiving jobs enqueued so far';

    # create important job which was finished 12 days ago
    # note: Setting `logs_present => 0` to show that jobs without logs are also subject to archiving.
    my $job = $jobs->find(99938);
    $job->update({t_created => time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * 12, 'UTC'), logs_present => 0});
    $job->group->update({keep_logs_in_days => 5, keep_important_logs_in_days => 20});
    my $filename = create_temp_job_log_file($job->result_dir);
    my $user = $app->schema->resultset('Users')->find({username => 'system'});
    $job->comments->create({text => 'label:linked from test.domain', user_id => $user->id});

    run_gru_job($app, 'limit_results_and_logs');
    ok -e $filename, 'results of important job preserved if only exceeding normal retention period';
    $job->discard_changes;
    is $job->archived, 0, 'job not archived yet';

    # assume archiving is enabled
    $app->config->{archiving}->{archive_preserved_important_jobs} = 1;
    subtest 'run limit/archiving jobs' => sub {
        my ($mock, @retry) = Test::MockModule->new('OpenQA::Task::SignalGuard');
        $mock->redefine(retry => sub ($job, @args) { push @retry, [@args]; $mock->original('retry')->($job, @args) });
        run_gru_job($app, 'limit_results_and_logs');
        is_deeply \@retry, [[0]], 'retry disabled by limit task' or always_explain \@retry;
        @retry = ();
        perform_minion_jobs($minion);
        is_deeply \@retry, [[0]], 'retry disabled by archiving task' or always_explain \@retry;
    };
    my $minion_jobs = $minion->jobs({tasks => ['archive_job_results']});
    if (is $minion_jobs->total, 1, 'archiving job enqueued') {
        my $archiving_job = $minion_jobs->next;
        my $expected_archive_path
          = 't/data/openqa/archive/testresults/00099/00099938-opensuse-Factory-DVD-x86_64-Build0048-doc';
        is_deeply $archiving_job->{args}, [99938], 'archiving job is for right openQA job'
          or always_explain $archiving_job->{args};
        is $archiving_job->{state}, 'finished', 'archiving job succeeded';
        is $archiving_job->{notes}->{archived_path}, $expected_archive_path, 'archive path noted';
        $job->discard_changes;
        is $job->archived, 1, 'job flagged as archived';
        my $new_result_dir = $job->result_dir;
        is $new_result_dir, $expected_archive_path, 'archive path considered new result dir';
        $filename = path($new_result_dir, path($filename)->basename);
        ok -e $filename, 'results exist under archive path';
    }

    # assume job was finished 22 days ago and logs are present to test cleanup of archived job
    $job->update({t_created => time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * 22, 'UTC'), logs_present => 1});

    # verify cleanup of archived job is skipped when marker is missing
    {
        local $app->config->{archiving}->{archive_marker} = '.test-archive-marker';
        my $limit_job = run_gru_job($app, 'limit_results_and_logs');
        ok -e $filename, 'results of archived job preserved when marker is missing';
        $job->discard_changes;
        is $job->logs_present, 1, 'logs_present preserved on archived job when marker is missing';
        like $limit_job->{notes}->{archive_cleanup_skipped}, qr/The archive is not available/,
          'notes archive cleanup skipped';

        # verify note is not set when archiving is not configured
        local $app->config->{archiving}->{archive_preserved_important_jobs} = 0;
        my $limit_job_unconfigured = run_gru_job($app, 'limit_results_and_logs');
        ok !exists $limit_job_unconfigured->{notes}->{archive_cleanup_skipped},
          'archive_cleanup_skipped note not set when archiving is not configured';
    }

    run_gru_job($app, 'limit_results_and_logs');
    ok !-e $filename, 'results of important job cleaned up if exceeding retention period for important jobs';

    subtest 'archiving via job result retentions, important retention might be infinity' => sub {
        my $job = $jobs->find(99937);
        $job->update({t_created => time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * 55, 'UTC'), logs_present => 0});
        $job->group->update({keep_results_in_days => 50, keep_important_results_in_days => 0});
        $job->comments->create({text => 'label:linked from test.domain', user_id => $user->id});

        # verify no archiving job is enqueued while marker is missing
        {
            local $app->config->{archiving}->{archive_marker} = '.test-archive-marker';
            run_gru_job($app, 'limit_results_and_logs');
            is $minion->jobs({tasks => ['archive_job_results']})->total, 1,
              'no archiving job enqueued while archive marker is missing';
        }

        run_gru_job($app, 'limit_results_and_logs');
        perform_minion_jobs($minion);
        my $minion_jobs = $minion->jobs({tasks => ['archive_job_results']});
        if (is $minion_jobs->total, 2, 'another archiving job enqueued') {
            my $archiving_job = $minion_jobs->next;
            is_deeply $archiving_job->{args}, [99937], 'archiving job is for right openQA job'
              or always_explain $archiving_job->{args};
        }
    };

    subtest 'archiving conditions' => sub {
        my @to_archive;
        $jobs->find(99937)->group->find_jobs_with_expired_results(\@to_archive);
        is_deeply \@to_archive, [], 'already archived job not considered for archiving again';

        subtest 'archiving job without results dir' => sub {
            my $job = $jobs->find(99936);
            ok !$job->archived, 'job not initially archived';
            ok !$job->result_dir, 'job has no result dir';
            is $job->archive, undef, 'no archive path returned for a job without results';
            $job->discard_changes;
            ok $job->archived, 'job archived';
        };

        subtest 'archiving postponed when archive marker is missing' => sub {
            local $app->config->{archiving}->{archive_marker} = '.test-archive-marker';
            local $app->config->{archiving}->{archive_retries} = 2;
            my $job = $jobs->find(99936);
            $job->update({archived => 0});
            throws_ok { $job->archive } qr/Cannot archive job 99936: The archive is not available/,
              'archive method dies when marker is missing';

            my $id = $minion->enqueue(archive_job_results => [99936]);
            perform_minion_jobs($minion);
            my $minion_job = $minion->job($id);
            is $minion_job->info->{state}, 'inactive', 'minion archiving task postponed';
            like $minion_job->info->{notes}->{archiving_postponed},
              qr/The archive is not available/,
              'minion archiving task notes reason';

            # Force run the delayed job: retry with delay 0 increments retries to 2 (reaching archive_retries)
            $minion_job->retry({delay => 0});
            is $minion_job->info->{retries}, 2, 'retry counter incremented to 2';
            perform_minion_jobs($minion);
            is $minion_job->info->{state}, 'failed', 'task fails when max retries reached';
            like $minion_job->info->{result}, qr/Cannot archive job 99936: The archive is not available/,
              'task reports marker error on final failure';
        };

        subtest 'archiving not postponed for jobs that need no archiving' => sub {
            local $app->config->{archiving}->{archive_marker} = '.test-archive-marker';
            local $app->config->{archiving}->{archive_retries} = 2;

            my $archived_job = $jobs->find(99937);
            $archived_job->update({archived => 1});
            my $not_final_job = $jobs->find(99961);
            ok !$not_final_job->is_final, 'job is not final';

            for my $case ([$archived_job, 'already archived'], [$not_final_job, 'not final']) {
                my ($job, $description) = @$case;
                my $id = $minion->enqueue(archive_job_results => [$job->id]);
                perform_minion_jobs($minion);
                my $minion_job = $minion->job($id);
                is $minion_job->info->{state}, 'finished', "archiving task finishes for $description job";
                ok !exists $minion_job->info->{notes}->{archiving_postponed},
                  "no postponement note for $description job";
            }
        };

        subtest 'important jobs are archived upfront while results storage is low' => sub {
            my $g_mock = Test::MockModule->new('OpenQA::Schema::Result::JobGroups');
            $g_mock->redefine(important_builds => sub { [[], ['imp']] });

            my $parent_job = $jobs->find(99938);
            my $job = $jobs->create(
                {
                    id => 199935,
                    TEST => 'test-upfront-archiving',
                    BUILD => 'imp',
                    result_dir => '00199935-test-upfront-archiving',
                    group_id => $parent_job->group_id,
                    state => DONE,
                    result => PASSED,
                    t_created => time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * 3, 'UTC'),
                    logs_present => 1,
                    result_size => 4096,
                    archived => 0,
                });
            $job->discard_changes;
            $job->group->update({keep_results_in_days => 10, keep_important_results_in_days => 20});
            my $filename = create_temp_job_log_file($job->result_dir);
            $job->comments->create({text => 'label:linked from test.domain', user_id => $user->id});

            my $archiving = $app->config->{archiving};
            local $archiving->{archive_preserved_important_jobs} = 1;
            local $archiving->{archive_important_jobs_min_free_percentage} = 20;
            local $archiving->{archive_keep_free_percentage} = 5;
            local $archiving->{archive_max_duration} = 300;

            my $device_mock = Test::MockModule->new('OpenQA::Task::Job::Limit');
            $device_mock->redefine(_dirs_on_same_device => 0);

            my $df_mock = Test::MockModule->new('Filesys::Df', no_auto => 1);
            my $df_call_count = 0;
            $df_mock->redefine(
                df => sub ($dir, @) {
                    return {bavail => 10, blocks => 100} if $dir !~ /testresults/;
                    return {bavail => ($df_call_count++ == 0 ? 15 : 25), blocks => 100};
                });

            my $cleanup_job = run_gru_job($app, 'limit_results_and_logs');
            $job->discard_changes;
            is $job->archived, 1, 'job was archived upfront because results storage was full';
            ok -e path($job->result_dir, path($filename)->basename), 'results exist under archive path';
            my $notes = $cleanup_job->{notes};
            is $notes->{candidates_examined}, 1, 'one candidate examined';
            is $notes->{candidates_without_results}, 0, 'candidate had results';
            is $notes->{archived_result_size}, 4096, 'result sizes of the archived jobs noted';
        };

        subtest 'archiving candidates are examined in batches' => sub {
            my $g_mock = Test::MockModule->new('OpenQA::Schema::Result::JobGroups');
            $g_mock->redefine(important_builds => sub { [[], ['imp']] });
            my $device_mock = Test::MockModule->new('OpenQA::Task::Job::Limit');
            $device_mock->redefine(_dirs_on_same_device => 0);
            my $df_mock = Test::MockModule->new('Filesys::Df', no_auto => 1);
            $df_mock->redefine(
                df => sub ($dir, @) { return {bavail => ($dir =~ /testresults/ ? 15 : 10), blocks => 100} });

            my $archiving = $app->config->{archiving};
            local $archiving->{archive_preserved_important_jobs} = 1;
            local $archiving->{archive_important_jobs_min_free_percentage} = 20;
            local $archiving->{archive_keep_free_percentage} = 5;
            local $archiving->{archive_max_duration} = 300;

            my $group_id = $jobs->find(99938)->group_id;
            my @ids = (199000 .. 199204);
            my %result_sizes = (199004 => 1000, 199199 => 2000, 199203 => 3000);
            for my $id (@ids) {
                my $job = $jobs->create(
                    {
                        id => $id,
                        TEST => 'test-batch-archiving',
                        BUILD => 'imp',
                        group_id => $group_id,
                        result_dir => sprintf('%08d-test-batch-archiving', $id),
                        state => DONE,
                        result => PASSED,
                        result_size => $result_sizes{$id} // 0,
                        t_created => time2str('%Y-%m-%d %H:%M:%S', time - ONE_DAY * 3, 'UTC'),
                        archived => 0,
                    });
                if ($result_sizes{$id}) {
                    $job->discard_changes;
                    create_temp_job_log_file($job->result_dir);
                }
            }

            my $storage = $app->schema->storage;
            my $counter = Test::CandidateQueryCounter->new;
            $storage->debugobj($counter);
            $storage->debug(1);
            my $cleanup_job = run_gru_job($app, 'limit_results_and_logs');
            $storage->debug(0);

            my @with_results = sort { $a <=> $b } keys %result_sizes;
            my $notes = $cleanup_job->{notes};
            is $notes->{candidates_examined}, scalar @ids, 'all candidates examined';
            is $notes->{candidates_without_results}, scalar(@ids) - @with_results, 'candidates without results counted';
            is $notes->{archived_jobs}, scalar @with_results, 'jobs with results archived across the batch boundary';
            is $notes->{archived_result_size}, 6000, 'result sizes of the archived jobs summed';
            is $notes->{archiving_stopped}, 'no candidates left', 'archiving stops only once all batches are exhausted';
            is $counter->{candidate_queries} // 0, 3,
              '205 candidates and the final empty refill fetched with three queries';
            for my $id (@with_results) {
                my $job = $jobs->find($id);
                $job->discard_changes;
                ok $job->archived, "job $id archived";
                ok -e path($job->result_dir, 'autoinst-log.txt'), "results of job $id exist under archive path";
            }
        };
    };
};

subtest 'Non-Gru task' => sub {
    my $id = $minion->enqueue(some_random_task => [23]);
    ok defined $id, 'Job enqueued';
    perform_minion_jobs($minion);
    is $minion->job($id)->info->{state}, 'finished', 'job is finished';
    is_deeply $minion->job($id)->info->{result}{args}, [23], 'arguments have been passed along';

    my $id2 = $minion->enqueue(some_random_task => [24, 25]);
    my $id3 = $minion->enqueue(some_random_task => [26]);
    ok defined $id2, 'Job enqueued';
    ok defined $id3, 'Job enqueued';
    perform_minion_jobs($minion);
    is $minion->job($id2)->info->{state}, 'finished', 'job is finished';
    is $minion->job($id3)->info->{state}, 'finished', 'job is finished';
    is_deeply $minion->job($id2)->info->{result}{args}, [24, 25], 'arguments have been passed along';
    is_deeply $minion->job($id3)->info->{result}{args}, [26], 'arguments have been passed along';
};

subtest 'Gru tasks limit' => sub {
    my $id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 1});
    my $res = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 1});
    ok defined $id, 'First task is scheduled';
    is $res, undef, 'No new job scheduled';
    $id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 2});
    ok defined $id, 'Second task is scheduled';
    $res = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 2});
    is $res, undef, 'Second task is not scheduled anymore';

    is $minion->backend->list_jobs(0, undef, {tasks => ['limit_assets'], states => ['inactive']})->{total}, 2;

    perform_minion_jobs($minion);
    $id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 2});
    ok defined $id, 'task is scheduled';
    $id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 2});
    ok defined $id, 'task is scheduled';
    $res = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, limit => 2});
    is $res, undef, 'Other tasks is not scheduled anymore';
    perform_minion_jobs($minion);
};

subtest 'Gru tasks TTL' => sub {
    $minion->reset;
    my $job_id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, ttl => 0})->{minion_id};
    perform_minion_jobs($minion);
    ok !$minion->job($job_id), 'job has expired';

    $job_id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10})->{minion_id};
    ok !$minion->job($job_id)->info->{expires}, 'job will not expire at all';
    perform_minion_jobs($minion);
    my $result = $minion->job($job_id)->info->{result};

    $job_id = $t->app->gru->enqueue(limit_assets => [] => {priority => 10, ttl => 30})->{minion_id};
    ok $minion->job($job_id)->info->{expires}, 'job will expire soon';
    perform_minion_jobs($minion);
    $result = $minion->job($job_id)->info->{result};

    # Depending on logging options, gru task output can differ
    like $result, qr/Removing asset|Job successfully executed/i, 'job has not expired'
      or always_explain $result;

    my @ids;
    push @ids, $t->app->gru->enqueue(limit_assets => [] => {priority => 10, ttl => 0})->{minion_id};
    perform_minion_jobs($minion);
    ok !$minion->job($_), 'job has expired' for @ids;

    $result = $t->app->gru->enqueue_limit_assets;
    ok exists $result->{minion_id};
    ok exists $result->{gru_id};
    isnt $result->{gru_id}, $result->{minion_id};

    # clear the task queue: otherwise, if the next test is skipped,
    # limit_assets may run in a later test and wipe stuff
    $minion->reset;
};

subtest 'Gru tasks retry' => sub {
    my $ids = $t->app->gru->enqueue('gru_retry_task');
    my $guard = $minion->guard('limit_gru_retry_task', ONE_HOUR);
    ok $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is inactive';
    perform_minion_jobs($minion);

    ok $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task still exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is still inactive';
    $minion->job($ids->{minion_id})->retry({delay => 0});
    undef $guard;
    perform_minion_jobs($minion);

    ok !$schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task no longer exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'finished', 'minion job is finished';
};

subtest 'waiting gru job' => sub {
    $t->app->config->{misc_limits}->{wait_for_grutask_retries} = 4;
    my $enq = $app->gru->enqueue(wait_for_grutask => {});
    my $id = $enq->{minion_id};
    # Simulate that the gru task is not yet visible for the minion server
    $schema->resultset('GruTasks')->find($enq->{gru_id})->delete;
    my $worker = $app->minion->worker->register;
    perform_minion_jobs($minion);
    my $job = $minion->job($id);
    is $job->info->{retries}, 1, 'job retried because there is no GruTasks entry';
    is $job->info->{state}, 'inactive', 'state inactive because there is no GruTasks entry';
    is $job->info->{finished}, undef, 'finished is not defined';

    subtest 'Giving up on missing GruTask' => sub {
        # Calling retry() with delay 0 explicitly again to run the next job immediately
        $minion->job($id)->retry({delay => 0});    # retries=2
        combined_like { perform_minion_jobs($minion) } qr{Could not find GruTask.*after 2 retries, delaying 8s};
        is $job->info->{retries}, 3, 'job retried because there is no GruTasks entry';

        $minion->job($id)->retry({delay => 0});    # retries=4
        combined_like { perform_minion_jobs($minion) }
        qr{Could not find GruTask.*after 4 retries, delaying 32s};
        is $job->info->{retries}, 5, 'job retried because there is no GruTasks entry';

        $minion->job($id)->retry({delay => 0});    # retries=6
        perform_minion_jobs($minion);
        is $job->info->{state}, 'finished', 'job finished successfully';
        like $job->info->{notes}->{stop_reason}, qr{Could not find GruTask '\d+' after 6 retries.*},
          'Message is logged as job result';
        is $job->info->{retries}, 6, 'job retried because there is no GruTasks entry';
    };
};

# prevent writing to a log file to enable use of combined_like in the following tests
$t->app->log(Mojo::Log->new(level => 'debug'));

subtest 'cleanup waits for the process lock with the cleanup lock held' => sub {
    my $first_cleanup = $minion->guard('limit_results_and_logs_task', ONE_DAY);
    ok $first_cleanup, 'first cleanup holds the cleanup lock';
    my $archiving = $minion->guard('process_job_results_task', ONE_DAY, {limit => 5});
    ok $archiving, 'archiving job holds the process lock';
    my $info = run_gru_job $app, 'limit_results_and_logs';
    is $info->{state}, 'finished', 'second cleanup finished instead of waiting for the process lock';
    is $info->{result}, 'Previous limit_results_and_logs job is still active', 'finish reason names the active cleanup';
    is $info->{retries}, 0, 'second cleanup did not retry';
    undef $first_cleanup;
    undef $archiving;

    $archiving = $minion->guard('process_job_results_task', ONE_DAY, {limit => 5});
    ok $archiving, 'archiving job holds the process lock';
    my $sleep_mock = Test::MockModule->new('Time::HiRes');
    my ($cleanup_lock_held_while_waiting, $sleep_calls) = (0, 0);
    $sleep_mock->redefine(
        sleep => sub {
            $cleanup_lock_held_while_waiting = $app->minion->is_locked('limit_results_and_logs_task');
            undef $archiving;
            BAIL_OUT 'cleanup did not acquire the released process lock' if ++$sleep_calls > 2;
            return 1;
        });
    combined_like { $info = run_gru_job $app, 'limit_results_and_logs' }
      qr/Waiting for archiving jobs to release the process lock/, 'cleanup logged the wait for the process lock';
    $sleep_mock->unmock('sleep');
    is $info->{state}, 'finished', 'cleanup finished once the archiving job released the process lock';
    is $info->{retries}, 0, 'cleanup waited in the same run instead of retrying and releasing the cleanup lock';
    ok $cleanup_lock_held_while_waiting, 'cleanup lock held while waiting for the process lock';

    $archiving = $minion->guard('process_job_results_task', ONE_DAY, {limit => 5});
    ok $archiving, 'archiving job holds the process lock';
    my $stuck_mock = Test::MockModule->new('Time::HiRes');
    my $stuck_sleeps = 0;
    $stuck_mock->redefine(sleep => sub { ++$stuck_sleeps });
    combined_like { $info = run_gru_job $app, 'limit_results_and_logs' }
      qr/Gave up after \d+ seconds waiting for running archiving jobs/,
      'cleanup logged that it gave up waiting for the process lock';
    $stuck_mock->unmock('sleep');
    is $info->{state}, 'inactive', 'cleanup retried instead of waiting for a holder that never releases';
    is $info->{retries}, 1, 'giving up is recorded as a retry';
    ok !$minion->is_locked('limit_results_and_logs_task'), 'giving up released the cleanup lock';
    is $stuck_sleeps, OpenQA::Task::Job::Limit::PROCESS_LOCK_WAIT_ATTEMPTS - 1,
      'the wait stopped after the attempt bound';
    is $info->{notes}->{archiving_wait_seconds},
      $stuck_sleeps * OpenQA::Task::Job::Limit::PROCESS_LOCK_WAIT_INTERVAL_SECONDS,
      'note records the seconds the cleanup waited';
    undef $archiving;
    $schema->resultset('GruTasks')->search({taskname => 'limit_results_and_logs'})->delete;
    ok $minion->job($info->{id})->remove, 'retried cleanup removed to keep later subtests unaffected';

    $archiving = $minion->guard('process_job_results_task', ONE_DAY, {limit => 5});
    ok $archiving, 'archiving job holds the process lock';
    my $df_mock = Test::MockModule->new('Filesys::Df', no_auto => 1);
    $df_mock->redefine(df => sub { {bavail => 99, blocks => 100} });
    local $limits->{result_cleanup_max_free_percentage} = 50;
    my $wait_mock = Test::MockModule->new('Time::HiRes');
    $wait_mock->redefine(sleep => sub { BAIL_OUT 'a cleanup that is going to skip waited for the process lock' });
    combined_like { $info = run_gru_job $app, 'limit_results_and_logs' } qr/Skipping, free storage space on/,
      'cleanup logged that it skips';
    $wait_mock->unmock('sleep');
    is $info->{state}, 'finished', 'cleanup that is going to skip finished without waiting';
    like $info->{result}, qr/Skipping, free storage space on/, 'finish reason names the free storage space';
};

subtest 'archiving job hands the process lock back to a cleanup' => sub {
    my @process_lock_requests;
    my $guard_mock = Test::MockModule->new('Minion', no_auto => 1);
    $guard_mock->redefine(
        guard => sub ($self, $name, @args) {
            push @process_lock_requests, $name if $name eq 'process_job_results_task';
            return $guard_mock->original('guard')->($self, $name, @args);
        });

    subtest 'cleanup lock held before the archiving job starts' => sub {
        my $cleanup = $minion->guard('limit_results_and_logs_task', ONE_DAY);
        ok $cleanup, 'cleanup holds the cleanup lock';
        my $lock_queries = 0;
        my $lock_mock = Test::MockModule->new('Minion', no_auto => 1);
        $lock_mock->redefine(
            is_locked => sub ($self, $name) {
                ++$lock_queries if $name eq 'limit_results_and_logs_task';
                return $lock_mock->original('is_locked')->($self, $name);
            });
        my $id = $minion->enqueue(archive_job_results => [98765]);
        perform_minion_jobs($minion);
        $lock_mock->unmock('is_locked');
        undef $cleanup;
        my $info = $minion->job($id)->info;
        is $info->{state}, 'inactive', 'archiving job retried instead of archiving during the cleanup';
        is $info->{retries}, 1, 'the retry is recorded';
        is $lock_queries, 1, 'archiving job stopped at the cleanup lock check';
        is_deeply \@process_lock_requests, [], 'archiving job did not request a process slot';
        ok $minion->job($id)->remove, 'retried archiving job removed to keep later subtests unaffected';
    };

    subtest 'cleanup lock appears after the archiving job took the process slot' => sub {
        my $process_lock_requests_before = scalar @process_lock_requests;
        my $cleanup_lock_checks = 0;
        my $lock_mock = Test::MockModule->new('Minion', no_auto => 1);
        $lock_mock->redefine(
            is_locked => sub ($self, $name) {
                return $lock_mock->original('is_locked')->($self, $name) unless $name eq 'limit_results_and_logs_task';
                return ++$cleanup_lock_checks > 1;
            });
        my $id = $minion->enqueue(archive_job_results => [98765]);
        perform_minion_jobs($minion);
        $lock_mock->unmock('is_locked');
        my $info = $minion->job($id)->info;
        is $info->{state}, 'inactive', 'archiving job retried once the cleanup lock appeared';
        is $cleanup_lock_checks, 2, 'cleanup lock checked before and after taking the process slot';
        is scalar @process_lock_requests, $process_lock_requests_before + 1,
          'archiving job requested one additional process slot';
        ok !$minion->is_locked('process_job_results_task'), 'archiving job released the process slot';
        ok $minion->job($id)->remove, 'retried archiving job removed to keep later subtests unaffected';
    };

    $guard_mock->unmock('guard');
};

subtest 'handling failing GRU task' => sub {
    my $ids = $t->app->gru->enqueue('gru_manual_task', ['fail'], undef, [99927]);
    ok my $gru_task = $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task exists';
    ok my $associated_job = $gru_task->jobs->first->job, 'job associated';
    is $associated_job->result, NONE, 'associated job has no result yet';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is inactive';
    combined_like { perform_minion_jobs($minion) } qr/Gru job error: Manual fail/, 'manual fail';
    ok !$schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task no longer exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'failed', 'minion job is failed';
    is $minion->job($ids->{minion_id})->info->{result}, 'Manual fail', 'minion job has the right result';
    $associated_job->discard_changes;
    is $associated_job->result, INCOMPLETE, 'associated job is incomplete';
    is $associated_job->reason, 'preparation failed: Manual fail', 'reason of associated job set';
};

subtest 'handling user error occurring in GRU task' => sub {
    my $ids = $t->app->gru->enqueue('gru_manual_task', ['user_error'], undef, [99928]);
    ok my $gru_task = $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task exists';
    ok my $associated_job = $gru_task->jobs->first->job, 'job associated';
    is $associated_job->result, NONE, 'associated job has no result yet';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is inactive';
    combined_unlike { perform_minion_jobs($minion) } qr/Gru job error/, 'no error logged';
    ok !$schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task no longer exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'finished',
      'minion job is still considered finished (and not failed)';
    is $minion->job($ids->{minion_id})->info->{result}, 'Manual user error', 'minion job has the right result';
    $associated_job->discard_changes;
    is $associated_job->result, INCOMPLETE, 'associated job is incomplete';
    is $associated_job->reason, 'preparation failed: user error', 'reason of associated job set';
};

subtest 'handling normally finishing GRU task' => sub {
    $jobs->find(99928)->update({state => SCHEDULED, result => NONE, reason => undef});
    my $ids = $t->app->gru->enqueue('gru_manual_task', ['finish'], undef, [99928]);
    ok my $gru_task = $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task exists';
    ok my $associated_job = $gru_task->jobs->first->job, 'job associated';
    is $associated_job->result, NONE, 'associated job has no result yet';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is inactive';
    perform_minion_jobs($minion);
    ok !$schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task no longer exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'finished', 'minion job is finished';
    is $minion->job($ids->{minion_id})->info->{result}, 'Manual finish', 'minion job has the right result';
    $associated_job->discard_changes;
    is $associated_job->result, NONE, 'associated job result not altered';
    is $associated_job->reason, undef, 'associated job reason not altered';
};

subtest 'handling dying GRU task' => sub {
    $jobs->find(99928)->update({state => SCHEDULED, result => NONE, reason => undef});
    my $ids = $t->app->gru->enqueue('gru_manual_task', ['die'], undef, [99928]);
    ok my $gru_task = $schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task exists';
    ok my $associated_job = $gru_task->jobs->first->job, 'job associated';
    is $associated_job->result, NONE, 'associated job has no result yet';
    is $minion->job($ids->{minion_id})->info->{state}, 'inactive', 'minion job is inactive';
    combined_like {
        like warning { perform_minion_jobs($minion) }, qr/About to throw/, 'minion job has the right output'
    }
    qr/Gru job error: Thrown fail/, 'exception logged';
    ok !$schema->resultset('GruTasks')->find($ids->{gru_id}), 'gru task no longer exists';
    is $minion->job($ids->{minion_id})->info->{state}, 'failed', 'minion job is finished';
    like $minion->job($ids->{minion_id})->info->{result}, qr/Thrown fail/, 'minion job has the right error message';
    $associated_job->discard_changes;
    is $associated_job->result, INCOMPLETE, 'associated job is incomplete';
    like $associated_job->reason, qr/^preparation failed: Thrown fail at/, 'reason of associated job set';
};

subtest 'download assets with correct permissions' => sub {
    my $local_domain = '127.0.0.1';
    my $assetsource = "http://$local_domain:$mojo_port/tests/99926/file/autoinst-log.txt";
    my $assetpath = 't/data/openqa/share/factory/iso/Core-7.2.iso';

    # be sure the asset does not exist from a previous test run
    unlink $assetpath;

    my $info;
    my $expected_error = qr/Host "$local_domain" .* is not on the passlist \(which is empty\)/;
    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, $assetpath, 0]) }
    $expected_error, 'download refused if passlist empty';
    is $info->{state}, 'finished', 'job still considered finished if download refused (1)';
    like $info->{notes}->{user_error}, $expected_error, 'error passed to user (1)';

    $t->app->config->{global}->{download_domains} = 'foo';
    $expected_error = qr/Host "$local_domain" .* is not on the passlist$/;
    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, $assetpath, 0]) }
    $expected_error, 'download refused if host not on passlist';
    is $info->{state}, 'finished', 'job still considered finished if download refused (2)';
    like $info->{notes}->{user_error}, $expected_error, 'error passed to user (2)';

    $t->app->config->{global}->{download_domains} .= " $local_domain";
    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource . '.foo', $assetpath, 0]) }
    qr/failed: 404 Not Found/, 'error code logged';
    is $info->{state}, 'finished', 'job still considered finished, likely user just provided wrong URL (1)';
    like $info->{notes}->{user_error}, qr/failed: 404 Not Found/, 'error passed to user (3)';

    my $does_not_exist = $assetsource . '.does_not_exist';
    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$does_not_exist, $assetpath, 0]) }
    qr/.*Downloading "$does_not_exist".*failed: 404 Not Found/s, 'everything logged';
    is $info->{state}, 'finished', 'job still considered finished, likely user just provided wrong URL (2)';
    like $info->{result}, qr/Downloading "$does_not_exist" failed with: /, 'reason provided';
    like $info->{notes}->{user_error}, qr/Downloading "$does_not_exist" failed with: /, 'error passed to user (4)';

    my $good_res = Mojo::Message::Response->new->code(200);    # fake a response where $res->is_success returns true
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(
        download => sub ($self, $url, $assetpath, $options) { $self->res($good_res); return 'fake error' });
    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, $assetpath, 0]) }
    qr/.*Downloading.*failed with: fake error/s, 'error from download function logged';
    is $info->{state}, 'finished', 'job considered finished, errors from download function are likely external problem';
    like $info->{result}, qr/Downloading.*failed with: fake error/, 'result contains error';
    like $info->{notes}->{user_error}, qr/Downloading.*failed with: fake error/, 'error passed to user (5)';
    undef $downloader_mock;

    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, $assetpath, 0]) }
    qr/Download of "$assetpath" successful/, 'download logged';
    ok -f $assetpath, 'asset downloaded';
    is S_IMODE((stat $assetpath)[2]), 0644, 'asset downloaded with correct permissions';
    is $info->{state}, 'finished', 'job considered finished (successful download)';
    is $info->{user_error}, undef, 'no error passed to user (successful download)';

    combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, $assetpath, 0]) }
    qr/Skipping download of "$assetsource" because file "$assetpath" already exists/, 'everything logged';
    ok -f $assetpath, 'asset downloaded';
    is $info->{state}, 'finished', 'job considered finished (download skipped)';
    is $info->{user_error}, undef, 'no error passed to user (download skipped)';

    my $cwd = getcwd;
    my @destinations = map { "$cwd/t/data/openqa/share/factory/iso/test$_.iso" } (1, 2, 3);
    subtest 'successful download with multiple destinations and no existing files' => sub {
        combined_like { run_gru_job($t->app, 'download_asset' => [$assetsource, \@destinations, 0]) }
        qr /Download of "$destinations[0]" successful/, 'download task successed';
        ok -f $destinations[0], 'asset download successful';
        for my $dest (@destinations) {
            next if \$dest == \$destinations[0];
            ok -f $dest, "$dest symlink created";
            is readlink($dest), $destinations[0], "$dest points to expected destination";
        }
    };
    subtest 'download skipped if only one destination missing' => sub {
        path($destinations[2])->remove;
        combined_like { run_gru_job($t->app, 'download_asset' => [$assetsource, \@destinations, 0]) }
        qr/Skipping download.*/, 'download skipped';
        is readlink($destinations[2]), $destinations[0], 'symlink restored';
    };
    subtest 'symlink creation fails' => sub {
        path($destinations[$_])->remove for (0, 2);
        combined_like { $info = run_gru_job($t->app, 'download_asset' => [$assetsource, \@destinations, 0]) }
        qr/Cannot create symlink from $destinations[0] to .*: File exists/, 'cannot create symlink';
        is $info->{state}, 'failed', 'job failed due to symlinking problem';
    };
    path($_)->remove for @destinations;
};

subtest 'finalize job results' => sub {
    # prepare test job
    my %settings = (
        DISTRI => 'Unicorn',
        FLAVOR => 'pink',
        VERSION => '42',
        BUILD => '666',
        ISO => 'whatever.iso',
        MACHINE => 'RainbowPC',
        ARCH => 'x86_64',
        TEST => 'minion',
    );
    my $job = $jobs->create_from_settings(\%settings);
    my $child_job = $jobs->create_from_settings(\%settings);
    my @chained = (dependency => OpenQA::JobDependencies::Constants::CHAINED);
    $job_dependencies->create({child_job_id => $child_job->id, parent_job_id => $job->id, @chained});
    $job->discard_changes;
    $job->insert_module({name => 'a', category => 'a', script => 'a', flags => {}});
    $job->update_module('a', {result => 'ok', details => [{title => 'wait_serial', text => 'a-0.txt'}]});
    $job->insert_module({name => 'b', category => 'b', script => 'b', flags => {}});
    $job->update_module('b', {result => 'fail', details => [{title => 'wait_serial', text => 'b-0.txt'}]});
    $job->update;
    $job->discard_changes;
    my $a_details = path($job->result_dir, 'details-a.json');

    # clear any previous finalize_job_results jobs
    my $app = $t->app;
    my $minion = $app->minion;
    $minion->reset({all => 1});

    subtest 'successful run triggered via $job->done' => sub {
        my $a_txt = path($job->result_dir, 'a-0.txt')->spew('Foo');
        my $b_txt = path('t/data/14-module-b.txt')->copy_to($job->result_dir . '/b-0.txt');
        combined_like { $job->done; } qr/_carry_over_candidate/, 'no unexpected log output from resultset';
        $_->discard_changes for ($job, $child_job);
        is $job->result, FAILED, 'job result is failed';
        is $child_job->state, CANCELLED, 'child job cancelled';
        is $child_job->result, SKIPPED, 'child job skipped';
        perform_minion_jobs($minion);
        my $minion_jobs = $minion->jobs({tasks => ['finalize_job_results']});
        is $minion_jobs->total, 1, 'one minion job created; no minion job for skipped child job created'
          and is $minion_jobs->next->{state}, 'finished', 'the minion job succeeded';
        ok !-e $a_txt, 'extra txt file for module a actually gone';
        ok !-e $b_txt, 'extra txt file for module b actually gone';
        my @modlist = $job->modules;
        is $modlist[0]->results->{details}->[0]->{text_data}, 'Foo', 'text data for module a still present';
        is $modlist[1]->results->{details}->[0]->{text_data}, "正解\n", 'text data for module b still present';
        is $a_details->stat->mode & 0644, 0644, 'details JSON globally readable';
    };

    subtest 'enqueue finalize_job_results without job or job which (no longer) exists' => sub {
        my $job;
        combined_like { $job = run_gru_job($app, finalize_job_results => [undef]) } qr/error: No job ID/,
          'no job id handled';
        is $job->{state}, 'failed', 'no job id treated as failure';
        $job = run_gru_job($app, finalize_job_results => [98765]);
        is $job->{state}, 'finished', 'non-existing job id treated as success';
        like $job->{result}, qr/Job .* does not exist/, 'result set';
    };

    subtest 'unsuccessful run where not all modules can be finalized' => sub {
        $minion->reset({all => 1});
        $a_details->spew('Not {} valid [] JSON');
        combined_like { run_gru_job($app, finalize_job_results => [$job->id]) }
        qr/error: Finalizing.*failed/, 'error in finalizing handled';
        my $minion_jobs = $minion->jobs({tasks => ['finalize_job_results']});
        if (is $minion_jobs->total, 1, 'one minion job executed') {
            my $info = $minion_jobs->next;
            is $info->{state}, 'failed', 'the minion job failed';
            like $info->{notes}->{failed_modules}->{a}, qr/malformed JSON string/, 'the minion job failed'
              or always_explain $info->{notes};
        }
    };
};

subtest 'marking Minion jobs as obsolete' => sub {
    my $job_id = $app->minion->jobs->next->{id};
    $app->gru->obsolete_minion_jobs([$job_id]);
    ok $app->minion->job($job_id)->info->{notes}->{obsolete}, "job $job_id marked as obsolete";
};

done_testing();

# clear gru task queue at end of execution so no 'dangling' tasks
# break subsequent tests; can happen if a subtest creates a task but
# does not execute it, or we crash partway through a subtest...
END {
    $webapi and $webapi->signal('TERM');
    $webapi and $webapi->finish;
    $t && $t->app->minion->reset;
}
