#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '10';
require OpenQA::Test::Database;
use OpenQA::Task::Job::Crosscheck;
use OpenQA::Setup;
use OpenQA::Test::Utils qw(run_gru_job perform_minion_jobs setup_fullstack_temp_dir);
use OpenQA::Utils qw(prjdir resultdir archivedir);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File qw(path);
use Mojo::Log;
use DateTime;
use Time::Seconds;
use Test::Output qw(combined_like);
use Test::MockModule;
use Test::Mojo;
use Test::Warnings ':report_warnings';

setup_fullstack_temp_dir('crosscheck');
path(prjdir(), 'db')->make_path->child('db.lock')->spew('');
path(archivedir())->make_path->child('.openqa-archive')->touch;
my $cache_file_path = path(prjdir(), 'webui', 'cache', 'crosscheck-status.json');
my $new_cache_file_path = "$cache_file_path.new.$$";

my $schema = OpenQA::Test::Database->new->create();
my $t = Test::Mojo->new('OpenQA::WebAPI');
my $app = $t->app;
$app->log(Mojo::Log->new(level => 'warn'));
$app->config->{misc_limits}->{crosscheck_groups_per_batch} = 2;
$app->config->{misc_limits}->{crosscheck_prefixes_per_batch} = 1;

my $jobs = $schema->resultset('Jobs');
my $groups = $schema->resultset('JobGroups');

sub create_group ($name, $days) {
    $groups->create({name => $name, keep_results_in_days => $days, keep_important_results_in_days => $days});
}

# $dir_state: none (no directory), old (directory older than 24 h), young (directory just created),
# removed (result_dir recorded, directory deleted again)
sub create_job ($group, $size, $state, $dir_state) {
    my $job = $jobs->create(
        {
            TEST => 'crosscheck',
            group_id => $group ? $group->id : undef,
            state => $state,
            result => 'passed',
            result_size => $size
        });
    $job->update({t_created => DateTime->new(year => 2020, month => 1, day => 1)});
    my $dir;
    $dir = $job->create_result_dir unless $dir_state eq 'none';
    path($dir)->remove_tree if $dir_state eq 'removed';
    my $mtime = $dir_state eq 'young' ? time : time - 10 * ONE_DAY;
    utime $mtime, $mtime, $dir if $dir;
    return {job => $job, dir => $dir};
}

sub create_job_row ($id, $size, $archived, $dir) {
    my $job = $jobs->create(
        {
            id => $id,
            TEST => 'crosscheck',
            state => 'done',
            result => 'passed',
            result_size => $size,
            archived => $archived
        });
    $job->update({result_dir => $dir->basename});
    $dir->make_path;
    utime time - 10 * ONE_DAY, time - 10 * ONE_DAY, $dir;
}

sub create_prefix_job ($dir, $size) {
    my ($id) = $dir->basename =~ /^(\d+)/;
    my $job
      = $jobs->create({id => 0 + $id, TEST => 'crosscheck', state => 'done', result => 'passed', result_size => $size});
    $job->create_result_dir;
    utime time - 10 * ONE_DAY, time - 10 * ONE_DAY, $dir;
}

sub create_prefix_dir ($dir, $mtime = time - 10 * ONE_DAY) {
    $dir->make_path;
    utime $mtime, $mtime, $dir;
}

sub run_parent () { run_gru_job($app, crosscheck_results_consistency => []) }

sub minion_jobs ($task, $states) {
    sort { $a->{id} <=> $b->{id} }
      @{$app->minion->backend->list_jobs(0, 100, {tasks => [$task], states => $states})->{jobs}};
}

my $alpha = create_group('alpha', 1);
my $beta = create_group('beta', 1);
my $gamma = create_group('gamma', 0);    # unlimited retention

my $cleaned_with_dir = create_job($alpha, 0, 'done', 'old');
my $results_without_dir = create_job($alpha, 100, 'done', 'removed');
my $healthy_cleaned = create_job($alpha, 0, 'done', 'none');
my $healthy_present = create_job($alpha, 100, 'done', 'old');
my $young_dir = create_job($alpha, 0, 'done', 'young');
my $non_final_job = create_job($alpha, 0, 'running', 'old');
my $beta_cleaned = create_job($beta, 0, 'done', 'none');
my $beta_present = create_job($beta, 100, 'done', 'old');
my $beta_without_result_dir = create_job($beta, 100, 'done', 'none');
my $unlimited_retention = create_job($gamma, 0, 'done', 'old');
my $homeless_cleaned = create_job(undef, 0, 'done', 'old');

my $prefix_cleaned_dir = path(resultdir(), '00001', '00001000-crosscheck');
my $prefix_orphan_dir = path(resultdir(), '00001', '00001001-crosscheck');
my $prefix_healthy_dir = path(resultdir(), '00001', '00001003-crosscheck');
my $prefix_young_orphan_dir = path(resultdir(), '00001', '00001002-crosscheck');
create_prefix_job($prefix_cleaned_dir, 0);
create_prefix_job($prefix_healthy_dir, 100);
create_prefix_dir($prefix_orphan_dir);
create_prefix_dir($prefix_young_orphan_dir, time);

my $archived_prefix = path(resultdir(1), '00001');
my $archived_in_archive = $archived_prefix->child('00001010-crosscheck');
my $archived_orphan = $archived_prefix->child('00001011-crosscheck');
my $archived_young = $archived_prefix->child('00001012-crosscheck');
my $archived_copy = $archived_prefix->child('00001013-crosscheck');
my $archived_in_results = path(resultdir(), '00001', '00001004-crosscheck');
my $copy_row_dir = path(resultdir(), '00001', '00001013-crosscheck');
create_job_row(1004, 100, 1, $archived_in_results);
create_job_row(1010, 100, 1, $archived_in_archive);
create_job_row(1013, 100, 0, $copy_row_dir);
create_prefix_dir($archived_orphan);
create_prefix_dir($archived_young, time);
create_prefix_dir($archived_copy);

my $parent = run_parent;
my $parent_id = $parent->{id};

subtest 'parent job chunking and scheduling' => sub {
    is $parent->{state}, 'finished', 'parent job finished';
    is $parent->{result}{groups_checked}, 4, 'all groups and the group of the jobs without a group scheduled';
    is $parent->{result}{batches}, 2, 'groups chunked into batches of 2';
    is $parent->{notes}{crosscheck}{batches}, 2, 'batch count noted';
    ok defined $parent->{result}{summary_job_id}, 'summary job enqueued';

    my @scheduled = minion_jobs('crosscheck_results_consistency', ['inactive']);
    is scalar @scheduled, 6, 'two group batches, three prefix batches and one summary job enqueued';
    is $parent->{result}{prefixes_checked}, 3, 'prefixes of the results and the archives scheduled';
    is $parent->{result}{prefix_batches}, 3, 'prefixes chunked into batches of one prefix';
    is $parent->{notes}{crosscheck}{prefix_batches}, 3, 'prefix batch count noted';
    is $scheduled[0]{priority}, -100, 'group batch runs below the daily cleanup priority';
    is $scheduled[1]{priority}, -100, 'second group batch runs below the daily cleanup priority';
    is_deeply [map { [@{$_->{args}[0]{group_ids}}] } @scheduled[0, 1]],
      [[OpenQA::Task::Job::Crosscheck::NO_GROUP_ID, $alpha->id], [$beta->id, $gamma->id]],
      'jobs without a group first, then the groups chunked in ascending ID order';
    is $scheduled[2]{args}[0]{phase}, 'prefixes', 'prefix batch phase';
    is_deeply [map { "$_->{base}/$_->{prefix}" } map { @{$_->{args}[0]{prefixes}} } @scheduled[2 .. 4]],
      [resultdir(1) . '/00001', resultdir() . '/00000', resultdir() . '/00001'],
      'prefixes of both trees chunked in ascending order';
    is $scheduled[2]{priority}, -100, 'prefix batch runs below the daily cleanup priority';
    is $scheduled[5]{args}[0]{phase}, 'summary', 'summary job phase';
    ok $scheduled[5]{lax}, 'summary job runs although a batch failed, so a failed run is still reported';
    is_deeply [sort { $a <=> $b } @{$scheduled[5]{parents}}],
      [sort { $a <=> $b } ((map { $_->{id} } @scheduled[0 .. 4]), $parent_id)],
      'summary job waits for all group and prefix batches and for the parent it notes into';
    is $scheduled[5]{priority}, -100, 'summary job runs below the daily cleanup priority';
    is $scheduled[5]{args}[0]{parent_job_id}, $parent_id, 'summary job refers to the parent job';
};

perform_minion_jobs($app->minion);

subtest 'tier A counts reported per batch and aggregated into the parent note' => sub {
    my @finished = minion_jobs('crosscheck_results_consistency', ['finished']);
    my @batches = grep { ($_->{args}[0]{phase} // '') eq 'groups' } @finished;
    my $summary_job = (grep { ($_->{args}[0]{phase} // '') eq 'summary' } @finished)[0];
    is_deeply $batches[0]{notes}{crosscheck},
      {
        checked_jobs => 6,
        cleaned_with_dir => 2,
        results_without_dir => 1,
        groups_checked => 2,
        samples => [$homeless_cleaned->{dir}, $cleaned_with_dir->{dir}, $results_without_dir->{dir}]
      },
      'batch over the jobs without a group and alpha reports the mismatching jobs only';
    is_deeply $batches[1]{notes}{crosscheck},
      {
        checked_jobs => 3,
        cleaned_with_dir => 0,
        results_without_dir => 1,
        groups_checked => 2,
        samples => ['job ' . $beta_without_result_dir->{job}->id]
      },
      'batch over beta and gamma reports the mismatching jobs of beta only';
    is $summary_job->{state}, 'finished', 'summary job finished';

    my $summary = $app->minion->job($parent_id)->info->{notes}{crosscheck_summary};
    my %counts = %$summary;
    my @samples = @{delete $counts{samples}};
    is_deeply \%counts,
      {
        checked_jobs => 9,
        cleaned_with_dir => 2,
        results_without_dir => 2,
        groups_checked => 4,
        entries_scanned => 17,
        prefixes_checked => 3,
        orphan_dirs => 2,
        prefix_cleaned_with_dir => 4,
        archived_with_dir => 1,
        archived_copy => 1
      },
      'parent note aggregates the counts of all group and prefix batches without counting a directory twice';
    is_deeply [sort map { "$_" } @samples],
      [
        sort map { "$_" } (
            $cleaned_with_dir->{dir}, $results_without_dir->{dir}, 'job 9',
            $unlimited_retention->{dir}, $homeless_cleaned->{dir}, $prefix_cleaned_dir,
            $prefix_orphan_dir, $archived_in_results, $archived_orphan,
            $archived_copy
        )
      ],
      'parent note samples cover the leftovers of the group and prefix batches';
    is $summary_job->{notes}{crosscheck_summary}{checked_jobs}, 9, 'summary job notes the same counts';
};

subtest 'cursor records the last processed group and prefix' => sub {
    my $cursor = decode_json($cache_file_path->slurp);
    ok $cursor->{last_run}, 'cursor file records the start of the last run';
    delete $cursor->{last_run};
    is_deeply $cursor, {last_group_id => $gamma->id, last_prefix => resultdir() . '/00001'},
      'cursor file records both cursors after the batches';
};

subtest 'jobs without a job group are checked like the daily cleanup does' => sub {
    my $batch = run_gru_job($app,
        crosscheck_results_consistency =>
          [{phase => 'groups', group_ids => [OpenQA::Task::Job::Crosscheck::NO_GROUP_ID]}]);
    is $batch->{notes}{crosscheck}{groups_checked}, 1, 'the in-memory group is checked';
    is $batch->{notes}{crosscheck}{cleaned_with_dir}, 1, 'the homeless job with a leftover directory is reported';
    is_deeply $batch->{notes}{crosscheck}{samples}, [$homeless_cleaned->{dir}], 'sample path of the homeless job';
};

subtest 'a group batch defers while the results cleanup is running' => sub {
    $app->minion->lock('limit_results_and_logs_task', ONE_DAY);
    ok $app->minion->is_locked('limit_results_and_logs_task'), 'the cleanup lock is held';
    my $deferred
      = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [$alpha->id]}]);
    is $deferred->{state}, 'inactive', 'the group batch is deferred while the cleanup runs';
    ok $deferred->{delayed} > time, 'the deferred batch comes back later';
    $app->minion->job($deferred->{id})->remove;
    $app->minion->unlock('limit_results_and_logs_task');
    ok !$app->minion->is_locked('limit_results_and_logs_task'), 'the cleanup lock is released';
    my $ran = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [$alpha->id]}]);
    is $ran->{state}, 'finished', 'the group batch runs once the cleanup is gone';
};

subtest 'a prefix batch defers while the results cleanup is running' => sub {
    $app->minion->lock('limit_results_and_logs_task', ONE_DAY);
    my $prefixes = [{base => resultdir(1), prefix => '00001'}];
    my $deferred = run_gru_job($app, crosscheck_results_consistency => [{phase => 'prefixes', prefixes => $prefixes}]);
    is $deferred->{state}, 'inactive', 'the prefix batch is deferred while the cleanup removes directories';
    ok $deferred->{delayed} > time, 'the deferred prefix batch comes back later';
    $app->minion->job($deferred->{id})->remove;
    $app->minion->unlock('limit_results_and_logs_task');
    my $ran = run_gru_job($app, crosscheck_results_consistency => [{phase => 'prefixes', prefixes => $prefixes}]);
    is $ran->{state}, 'finished', 'the prefix batch runs once the cleanup is gone';
    is $ran->{notes}{crosscheck}{archived_copy}, 1, 'the same leftovers are reported as without a running cleanup';
    $app->minion->job($ran->{id})->remove;
};

subtest 'a group batch defers while the space-aware cleanup is running' => sub {
    $app->minion->lock('limit_tasks', ONE_DAY);
    my $deferred
      = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [$alpha->id]}]);
    is $deferred->{state}, 'inactive', 'the group batch is deferred while the space-aware cleanup runs';
    $app->minion->job($deferred->{id})->remove;
    $app->minion->unlock('limit_tasks');
    my $ran = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [$alpha->id]}]);
    is $ran->{state}, 'finished', 'the group batch runs once the space-aware cleanup is gone';
    $app->minion->job($ran->{id})->remove;
};

subtest 'a prefix batch defers while the archive volume is unavailable' => sub {
    my $marker = path(archivedir(), '.openqa-archive');
    $marker->remove;
    my $prefixes = [{base => resultdir(1), prefix => '00001'}];
    my $deferred = run_gru_job($app, crosscheck_results_consistency => [{phase => 'prefixes', prefixes => $prefixes}]);
    is $deferred->{state}, 'inactive', 'the prefix batch is deferred while the archive is not mounted';
    $app->minion->job($deferred->{id})->remove;
    $marker->touch;
    my $ran = run_gru_job($app, crosscheck_results_consistency => [{phase => 'prefixes', prefixes => $prefixes}]);
    is $ran->{state}, 'finished', 'the prefix batch runs once the archive is mounted again';
    $app->minion->job($ran->{id})->remove;
};

subtest 'a cleanup that starts between two pages defers the group batch' => sub {
    my $group = create_group('zeta', 1);
    create_job($group, 0, 'done', 'old') for 1 .. 4;
    my $is_locked = \&Minion::is_locked;
    my $checks = 0;
    my $mock = Test::MockModule->new(ref $app->minion);
    # the batch checks the guard when it starts and before every page, so the third check follows the first page
    $mock->redefine(is_locked => sub ($self, $name) { ++$checks > 2 ? 1 : $is_locked->($self, $name) });
    my $deferred = run_gru_job($app,
        crosscheck_results_consistency => [{phase => 'groups', group_ids => [$group->id], jobs_page_size => 2}]);
    $mock->unmock('is_locked');
    is $deferred->{state}, 'inactive', 'the batch is deferred instead of counting a page read before the cleanup';
    ok $deferred->{delayed} > time, 'the deferred batch comes back later';
    is $deferred->{notes}{crosscheck}, undef, 'the pages read before the cleanup are not noted as a result';
    $app->minion->job($deferred->{id})->remove;
    my $ran = run_gru_job($app,
        crosscheck_results_consistency => [{phase => 'groups', group_ids => [$group->id], jobs_page_size => 2}]);
    is $ran->{notes}{crosscheck}{checked_jobs}, 4, 'the retried batch reads every page instead of doubling a count';
    is $ran->{notes}{crosscheck}{cleaned_with_dir}, 4, 'the retried batch counts every leftover';
    $app->minion->job($ran->{id})->remove;
    $group->delete;
};

subtest 'tier B prefix scan reports dirs without a job row and dirs in the wrong tree' => sub {
    my @finished = minion_jobs('crosscheck_results_consistency', ['finished']);
    my @prefix_batches = grep { ($_->{args}[0]{phase} // '') eq 'prefixes' } @finished;
    is scalar @prefix_batches, 3, 'all prefix batches finished';

    my %archived_counts = %{$prefix_batches[0]{notes}{crosscheck}};
    my @archived_samples = @{delete $archived_counts{samples}};
    is_deeply \%archived_counts,
      {
        entries_scanned => 4,
        prefixes_checked => 1,
        orphan_dirs => 1,
        prefix_cleaned_with_dir => 0,
        archived_with_dir => 0,
        archived_copy => 1
      },
      'archive prefix reports the directory without a job row and the copy of a job with results in the results tree';
    is_deeply [sort map { "$_" } @archived_samples], [sort "$archived_orphan", "$archived_copy"],
      'archive prefix sample paths';

    my %results_0_counts = %{$prefix_batches[1]{notes}{crosscheck}};
    my @results_0_samples = @{delete $results_0_counts{samples}};
    is_deeply \%results_0_counts,
      {
        entries_scanned => 7,
        prefixes_checked => 1,
        orphan_dirs => 0,
        prefix_cleaned_with_dir => 3,
        archived_with_dir => 0,
        archived_copy => 0
      },
      'prefix 00000 counts the jobs recorded as cleaned and skips young dirs and non-final jobs';
    is_deeply [sort map { "$_" } @results_0_samples],
      [sort $cleaned_with_dir->{dir}, $unlimited_retention->{dir}, $homeless_cleaned->{dir}],
      'prefix 00000 sample paths';

    my %results_1_counts = %{$prefix_batches[2]{notes}{crosscheck}};
    my @results_1_samples = @{delete $results_1_counts{samples}};
    is_deeply \%results_1_counts,
      {
        entries_scanned => 6,
        prefixes_checked => 1,
        orphan_dirs => 1,
        prefix_cleaned_with_dir => 1,
        archived_with_dir => 1,
        archived_copy => 0
      },
      'prefix 00001 counts the cleaned job, the orphan dir and the archived job left in the results tree';
    is_deeply [sort map { "$_" } @results_1_samples],
      [sort "$prefix_cleaned_dir", "$prefix_orphan_dir", "$archived_in_results"],
      'prefix 00001 sample paths';
};

subtest 'jobs with an archive job in flight are in transition, not mismatching' => sub {
    my @archive_jobs = map { $app->minion->enqueue(archive_job_results => [$_]) } (1004, 1013);
    my $archived = run_gru_job($app,
        crosscheck_results_consistency =>
          [{phase => 'prefixes', prefixes => [{base => resultdir(1), prefix => '00001'}], jobs_page_size => 1}]);
    is $archived->{notes}{crosscheck}{archived_copy}, 0,
      'archive copy of a job with an in-flight archive job is not reported when the queue spans pages';
    my $results = run_gru_job($app,
        crosscheck_results_consistency =>
          [{phase => 'prefixes', prefixes => [{base => resultdir(), prefix => '00001'}]}]);
    is $results->{notes}{crosscheck}{archived_with_dir}, 0,
      'archived job with an in-flight archive job is not reported';
    $app->minion->job($_)->remove for @archive_jobs;
    my $again = run_gru_job($app,
        crosscheck_results_consistency =>
          [{phase => 'prefixes', prefixes => [{base => resultdir(1), prefix => '00001'}]}]);
    is $again->{notes}{crosscheck}{archived_copy}, 1, 'the same copy is reported once the archive job is gone';
};

subtest 'the reported reason names the tree the directory is in' => sub {
    $app->log->level('debug');
    combined_like {
        run_gru_job($app,
            crosscheck_results_consistency =>
              [{phase => 'prefixes', prefixes => [{base => resultdir(1), prefix => '00001'}]}]);
    }
    qr/job 1013 is not archived, but the directory is in the archive tree/,
      'the reason of an unarchived copy matches the row and the tree it was found in';
    $app->log->level('warn');
};

subtest 'job rows are read page by page' => sub {
    $cache_file_path->spew(encode_json({last_group_id => $gamma->id}));
    my $group = create_group('epsilon', 1);
    create_job($group, 0, 'done', 'old') for 1 .. 5;
    my $batch = run_gru_job($app,
        crosscheck_results_consistency => [{phase => 'groups', group_ids => [$group->id], jobs_page_size => 2}]);
    is $batch->{notes}{crosscheck}{checked_jobs}, 5, 'all pages are read';
    is $batch->{notes}{crosscheck}{cleaned_with_dir}, 5, 'mismatches of every page are counted';
    $group->delete;
};

subtest 'a directory that vanished is not stale' => sub {
    ok !OpenQA::Task::Job::Crosscheck::_is_stale(path(resultdir(), 'vanished')->to_string),
      'missing directory is not stale';
};

subtest 'summary counts batches without counts and survives a missing parent' => sub {
    my $batch;
    combined_like {
        $batch = run_gru_job($app,
            crosscheck_results_consistency =>
              [{phase => 'summary', child_ids => [999999, 999998], parent_job_id => 999999}]);
    }
    qr/Unable to note the crosscheck summary, parent job 999999 is gone/, 'missing parent is reported';
    is $batch->{state}, 'finished', 'summary job finished';
    is $batch->{notes}{crosscheck_summary}{batches_without_counts}, 2, 'batches that noted no counts are counted';
    is $batch->{notes}{crosscheck_summary}{checked_jobs}, undef, 'no counts are invented for the missing batches';
};

subtest 'the summary runs after a failed batch and counts it' => sub {
    my $failed = $app->minion->enqueue(crosscheck_results_consistency => [{phase => 'nonsense'}]);
    my $worker = $app->minion->worker->register;
    $worker->dequeue(0, {id => $failed})->execute;
    $worker->unregister;
    is $app->minion->job($failed)->info->{state}, 'failed', 'the batch failed';
    my $summary = $app->minion->enqueue(
        crosscheck_results_consistency => [{phase => 'summary', child_ids => [$failed], parent_job_id => $failed}],
        {priority => -100, parents => [$failed], lax => 1});
    perform_minion_jobs($app->minion);
    is $app->minion->job($summary)->info->{state}, 'finished',
      'the summary runs although its batch failed, so the run is still reported';
    is $app->minion->job($summary)->info->{notes}{crosscheck_summary}{batches_without_counts}, 1,
      'the failed batch is counted as a batch without counts';
    $app->minion->job($_)->remove for $failed, $summary;
};

subtest 'batch sizes are declared in the default config so openqa.ini values take effect' => sub {
    my $misc_limits = OpenQA::Setup::default_config()->{misc_limits};
    is $misc_limits->{crosscheck_groups_per_batch}, 20, 'group batch size declared';
    is $misc_limits->{crosscheck_prefixes_per_batch}, 20, 'prefix batch size declared';
    is $misc_limits->{crosscheck_jobs_page_size}, 1000, 'job page size declared';
};

subtest 'round-robin resumes after the last processed group and prefix' => sub {
    $cache_file_path->spew(encode_json({last_group_id => $alpha->id, last_prefix => resultdir(1) . '/00001'}));
    my $resumed = run_parent;
    is $resumed->{result}{batches}, 2, 'same number of group batches on the resumed run';
    is $resumed->{result}{prefix_batches}, 3, 'same number of prefix batches on the resumed run';
    my @scheduled = minion_jobs('crosscheck_results_consistency', ['inactive']);
    is_deeply [map { [@{$_->{args}[0]{group_ids}}] } @scheduled[0, 1]],
      [[$beta->id, $gamma->id], [OpenQA::Task::Job::Crosscheck::NO_GROUP_ID, $alpha->id]],
      'groups rotated to continue after the last processed group';
    is_deeply [map { "$_->{base}/$_->{prefix}" } map { @{$_->{args}[0]{prefixes}} } @scheduled[2 .. 4]],
      [resultdir() . '/00000', resultdir() . '/00001', resultdir(1) . '/00001'],
      'prefixes rotated to continue after the last processed prefix';
    perform_minion_jobs($app->minion);
    is decode_json($cache_file_path->slurp)->{last_group_id}, $alpha->id, 'cursor advanced to the last group processed';
    is decode_json($cache_file_path->slurp)->{last_prefix}, resultdir(1) . '/00001',
      'cursor advanced to the last prefix processed';
};

subtest 'prefix appearing between runs is covered by the next run' => sub {
    my $dir = path(resultdir(), '00002', '00002000-crosscheck')->make_path;
    utime time - 10 * ONE_DAY, time - 10 * ONE_DAY, $dir;
    my $resumed = run_parent;
    is $resumed->{result}{prefixes_checked}, 4, 'new prefix scheduled';
    my @scheduled = minion_jobs('crosscheck_results_consistency', ['inactive']);
    is_deeply [map { "$_->{base}/$_->{prefix}" } map { @{$_->{args}[0]{prefixes}} } @scheduled[2 .. 5]],
      [resultdir() . '/00000', resultdir() . '/00001', resultdir() . '/00002', resultdir(1) . '/00001'],
      'prefix batches continue after the last processed prefix';
    perform_minion_jobs($app->minion);
    is decode_json($cache_file_path->slurp)->{last_prefix}, resultdir(1) . '/00001',
      'cursor advanced past the new prefix to the last batch';
    path(resultdir(), '00002')->remove_tree;
};

subtest 'group deleted between the parent job and its batch is skipped' => sub {
    my $batch = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [999999]}]);
    is $batch->{state}, 'finished', 'batch job finished';
    is $batch->{notes}{crosscheck}{groups_checked}, 0, 'missing group not counted';
    is $batch->{notes}{crosscheck}{checked_jobs}, 0, 'no jobs checked for the missing group';
    $cache_file_path->spew(encode_json({last_group_id => $gamma->id}));
};

subtest 'invalid phase fails the job' => sub {
    my $job;
    combined_like { $job = run_gru_job($app, crosscheck_results_consistency => [{phase => 'nonsense'}]) }
    qr/The specified crosscheck phase is invalid/, 'job error logged';
    is $job->{state}, 'failed', 'job fails';
    is $job->{result}{error}, 'The specified crosscheck phase is invalid.', 'error reported';
};

subtest 'crosscheck defers while the daily cleanup is running' => sub {
    my $cleanup_id = $app->minion->enqueue(limit_results_and_logs => []);
    my $job = run_parent;
    is $job->{state}, 'inactive', 'crosscheck job deferred instead of finishing without work';
    ok $job->{delayed} > time, 'the deferred job comes back later the same day';
    $app->minion->job($cleanup_id)->remove;
    $app->minion->job($job->{id})->remove;
};

subtest 'crosscheck defers while the space-aware cleanup is pending' => sub {
    my $cleanup_id = $app->minion->enqueue(ensure_results_below_threshold => []);
    my $job = run_parent;
    is $job->{state}, 'inactive', 'crosscheck job deferred instead of reporting what a pending cleanup removes';
    ok $job->{delayed} > time, 'the deferred job comes back later the same day';
    $app->minion->job($cleanup_id)->remove;
    $app->minion->job($job->{id})->remove;
};

subtest 'crosscheck defers while the archive volume is unavailable' => sub {
    my $marker = path(archivedir(), '.openqa-archive');
    $marker->remove;
    my $job = run_parent;
    is $job->{state}, 'inactive', 'crosscheck job deferred instead of reporting every archived job as missing';
    is decode_json($cache_file_path->slurp)->{last_run}, undef, 'the deferred run records no run time';
    $marker->touch;
    $app->minion->job($job->{id})->remove;
};

subtest 'no job groups and no results present still checks the jobs without a group' => sub {
    $schema->txn_begin;
    $schema->resultset('JobGroups')->delete;
    my $hidden = path(resultdir(), 'hidden_prefixes');
    my %trees = (results => resultdir(), archives => resultdir(1));
    for my $tree (sort keys %trees) {
        $hidden->child($tree)->make_path;
        $_->move_to($hidden->child($tree, $_->basename))
          for grep { $_->basename =~ /^\d{5}$/ } @{path($trees{$tree})->list({dir => 1})};
    }
    my $job = run_parent;
    is $job->{result}{groups_checked}, 1, 'only the in-memory group of the jobs without a group is left';
    is $job->{result}{batches}, 1, 'one group batch carries the remaining scope';
    is $job->{result}{prefixes_checked}, 0, 'no prefix directory left';
    $app->minion->job($_->{id})->remove for minion_jobs('crosscheck_results_consistency', ['inactive']);
    for my $tree (sort keys %trees) {
        $_->move_to(path($trees{$tree}, $_->basename)) for @{path($hidden, $tree)->list({dir => 1})};
    }
    $hidden->remove_tree;
    $schema->txn_rollback;
};

subtest 'unreadable cursor is ignored with a warning' => sub {
    $cache_file_path->spew('{"invalid JSON');
    combined_like { run_parent } qr/Unable to read crosscheck status from \Q$cache_file_path\E:/s,
      'warning logged on read failure';
};

subtest 'unwritable cursor is reported with a warning' => sub {
    path($new_cache_file_path)->make_path;
    combined_like { run_parent; perform_minion_jobs($app->minion) }
    qr/Unable to write crosscheck status to \Q$cache_file_path\E:/s, 'warning logged on write failure';
    path($new_cache_file_path)->remove_tree;
};

subtest 'a parent that fails before enqueuing the batches does not start the interval' => sub {
    perform_minion_jobs($app->minion);
    $cache_file_path->spew(encode_json({}));
    my $enqueue = \&OpenQA::Shared::Plugin::Gru::enqueue;
    my $calls = 0;
    my $gru = Test::MockModule->new('OpenQA::Shared::Plugin::Gru');
    $gru->redefine(
        enqueue => sub ($self, @args) {
            die "the batches cannot be enqueued\n" if ++$calls > 1;
            return $enqueue->($self, @args);
        });
    my $job;
    combined_like { $job = run_parent } qr/the batches cannot be enqueued/, 'the enqueue failure is logged';
    is $job->{state}, 'failed', 'the parent fails when a batch cannot be enqueued';
    is decode_json($cache_file_path->slurp)->{last_run}, undef, 'the failed run records no run time';
    $app->minion->job($job->{id})->remove;
};

subtest 'sample paths are capped' => sub {
    $cache_file_path->spew(encode_json({last_group_id => $gamma->id}));
    my $group = create_group('delta', 1);
    create_job($group, 0, 'done', 'old') for 1 .. 25;
    my $batch = run_gru_job($app, crosscheck_results_consistency => [{phase => 'groups', group_ids => [$group->id]}]);
    is scalar @{$batch->{notes}{crosscheck}{samples}}, 20, 'sample list capped at 20 paths';
    is $batch->{notes}{crosscheck}{cleaned_with_dir}, 25, 'all mismatching jobs counted';
    $group->delete;
};

subtest 'enqueue_if_due only enqueues an enabled run that is due' => sub {
    perform_minion_jobs($app->minion);
    my $enqueue_if_due = \&OpenQA::Task::Job::Crosscheck::enqueue_if_due;
    $app->config->{cleanup}{crosscheck_interval_days} = 30;

    $app->config->{cleanup}{crosscheck} = 0;
    is $enqueue_if_due->($app), undef, 'disabled crosscheck not enqueued';

    $app->config->{cleanup}{crosscheck} = 1;
    $cache_file_path->spew(encode_json({last_run => time}));
    is $enqueue_if_due->($app), undef, 'a run recorded minutes ago suppresses the enqueue within the interval';

    $app->config->{cleanup}{crosscheck_interval_days} = 0;
    my $first = $enqueue_if_due->($app);
    ok $first, 'zero interval enqueues on every tick';
    my $enqueued = $app->minion->job($first)->info;
    is $enqueued->{priority}, -100, 'enqueued run uses the lowest priority';
    is_deeply $enqueued->{args}, [], 'enqueued run takes no arguments';

    my $worker = $app->minion->worker->register;
    $worker->dequeue(0, {id => $first})->execute;
    $worker->unregister;
    is $app->minion->job($first)->info->{state}, 'finished', 'enqueued run performs the crosscheck';

    $app->config->{cleanup}{crosscheck_interval_days} = 30;
    is $enqueue_if_due->($app), undef, 'the run that just finished suppresses the next enqueue';

    my $pending = $app->gru->enqueue(crosscheck_results_consistency => [], {priority => -100});
    is $enqueue_if_due->($app), undef, 'an unfinished run of the task suppresses the enqueue without dying';
    $app->minion->job($pending->{minion_id})->remove;
};

subtest 'a run that defers because of the daily cleanup does not start the interval' => sub {
    perform_minion_jobs($app->minion);
    $app->config->{cleanup}{crosscheck} = 1;
    $app->config->{cleanup}{crosscheck_interval_days} = 30;
    $cache_file_path->spew(encode_json({}));

    my $cleanup_id = $app->minion->enqueue(limit_results_and_logs => []);
    my $job = run_parent;
    is $job->{state}, 'inactive', 'the run does not finish while the cleanup is running';
    is decode_json($cache_file_path->slurp)->{last_run}, undef, 'the deferred run records no run time';
    $app->minion->job($cleanup_id)->remove;
    $app->minion->job($job->{id})->remove;

    ok my $next = OpenQA::Task::Job::Crosscheck::enqueue_if_due($app),
      'only the deferred run is left, so the interval does not suppress the next enqueue';
    $app->minion->job($next)->remove;
};

subtest 'the interval is read from the status file, not from the finished jobs' => sub {
    perform_minion_jobs($app->minion);
    my $enqueue_if_due = \&OpenQA::Task::Job::Crosscheck::enqueue_if_due;
    $app->config->{cleanup}{crosscheck} = 1;
    $app->config->{cleanup}{crosscheck_interval_days} = 30;
    my $finished
      = $app->minion->backend->list_jobs(0, 100, {tasks => ['crosscheck_results_consistency'], states => ['finished']})
      ->{jobs};
    $app->minion->job($_->{id})->remove for @$finished;

    $cache_file_path->spew(encode_json({last_run => time - 5 * ONE_DAY}));
    is $enqueue_if_due->($app), undef,
      'a run of five days ago suppresses the enqueue although Minion removed every finished job';
    $cache_file_path->spew(encode_json({last_run => time - 40 * ONE_DAY}));
    ok my $due = $enqueue_if_due->($app), 'a run older than the interval does not suppress the enqueue';
    $app->minion->job($due)->remove;
};

subtest 'a non-positive batch size falls back to the default' => sub {
    perform_minion_jobs($app->minion);
    $cache_file_path->spew(encode_json({}));
    my $job = run_gru_job($app, crosscheck_results_consistency => [{groups_per_batch => 0, prefixes_per_batch => 0}]);
    is $job->{state}, 'finished', 'the parent job makes progress instead of looping without advancing';
    is $job->{result}{batches}, 1, 'a group batch size of zero falls back to the default, so all groups fit one batch';
    is $job->{result}{prefix_batches}, 1, 'a prefix batch size of zero falls back to the default as well';
    my @scheduled = minion_jobs('crosscheck_results_consistency', ['inactive']);
    is scalar @{$scheduled[0]{args}[0]{group_ids}}, 4, 'the single group batch carries all groups';
};

done_testing();
