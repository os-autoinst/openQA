#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '20';
use OpenQA::Utils qw(resultdir imagesdir);
require OpenQA::Test::Database;
use OpenQA::Schema::Result::ScreenshotLinks;
use OpenQA::Task::Job::Limit;
use OpenQA::Test::Utils qw(run_gru_job);
use OpenQA::ScreenshotDeletion;
use Mojo::File qw(path tempdir);
use Mojo::Log;
use Test::Output qw(combined_like combined_unlike combined_from);
use Test::Mojo;
use Test::Warnings ':report_warnings';
use DateTime;

my $schema = OpenQA::Test::Database->new->create(fixtures_glob => '01-jobs.pl');
my $t = Test::Mojo->new('OpenQA::WebAPI');
my $app = $t->app;
my $screenshots = $schema->resultset('Screenshots');
my $screenshot_links = $schema->resultset('ScreenshotLinks');
my $jobs = $schema->resultset('Jobs');

$app->log(Mojo::Log->new(level => 'debug'));

# add two screenshots to a job
$screenshots->populate_images_to_job([qw(foo bar)], 99926);
my @screenshot_links = $screenshot_links->search({job_id => 99926}, {order_by => 'screenshot_id'})->all;
my @screenshot_ids = map { $_->screenshot_id } @screenshot_links;
my @screenshots = $screenshots->search({id => {-in => \@screenshot_ids}})->search({}, {order_by => 'id'});
my @screenshot_data = map { {filename => $_->filename} } @screenshots;
is scalar @screenshot_links, 2, '2 screenshot links for job 99926 created';
is_deeply \@screenshot_data, [{filename => 'foo'}, {filename => 'bar'}], 'two screenshots created'
  or always_explain \@screenshot_data;
my $exclusive_screenshot_ids = $jobs->find(99926)->exclusively_used_screenshot_ids;
is_deeply [sort @$exclusive_screenshot_ids], \@screenshot_ids, 'screenshots are considered exclusively used'
  or always_explain $exclusive_screenshot_ids;

# add one of the screenshots to another job
$screenshots->populate_images_to_job([qw(foo)], 99927);
@screenshot_links = $screenshot_links->search({job_id => 99927})->all;
is scalar @screenshot_links, 1, 'screenshot link for job 99927 created';
is_deeply
  $jobs->find(99926)->exclusively_used_screenshot_ids,
  [$screenshots->find({filename => 'bar'})->id], 'only bar is considered exclusively used by 99926 anymore'
  or always_explain $exclusive_screenshot_ids;

# delete the first job
$jobs->find(99926)->delete;
@screenshot_links = $screenshot_links->search({job_id => 99926})->all;
@screenshots = $screenshots->search({id => {-in => \@screenshot_ids}})->search({}, {order_by => 'id'});
@screenshot_data = map { {filename => $_->filename} } @screenshots;
is $jobs->find(99926), undef, 'job deleted';
is scalar @screenshot_links, 0, 'screenshot links for job 99926 deleted';
is_deeply
  \@screenshot_data,
  [{filename => 'foo'}, {filename => 'bar'}], 'screenshot not directly cleaned up after deleting job'
  or always_explain \@screenshot_data;

# limit screenshots
my %args = (
    min_screenshot_id => $screenshots->search(undef, {rows => 1, order_by => {-asc => 'id'}})->first->id,
    max_screenshot_id => $screenshots->search(undef, {rows => 1, order_by => {-desc => 'id'}})->first->id,
    screenshots_per_batch => OpenQA::Task::Job::Limit::DEFAULT_SCREENSHOTS_PER_BATCH,
);
combined_like { run_gru_job($app, limit_screenshots => \%args) }
qr/Removing screenshot batch 1/, 'removing screenshot logged';
@screenshots = $screenshots->search({id => {-in => \@screenshot_ids}})->search({}, {order_by => 'id'});
@screenshot_data = map { {filename => $_->filename} } @screenshots;
is_deeply \@screenshot_data, [{filename => 'foo'}], 'foo still present (used in 99927), bar removed (no longer used)'
  or always_explain \@screenshot_data;

subtest 'screenshots are unique' => sub {
    $screenshots->populate_images_to_job(['whatever'], 99927);
    $screenshots->populate_images_to_job(['whatever'], 99927);
    my @whatever = $screenshots->search({filename => 'whatever'})->all;
    is $whatever[0]->filename, 'whatever', 'right filename';
    is $whatever[1], undef, 'no second result';
};

sub get_enqueued_minion_jobs ($minion, $job_query_args) {

    my $enqueued_jobs = $minion->jobs($job_query_args);
    my (@enqueued_job_ids, @enqueued_job_args);
    while (my $info = $enqueued_jobs->next) {
        push @enqueued_job_ids, $info->{id};
        push @enqueued_job_args, $info->{args};
    }
    @enqueued_job_args = sort { $a->[0]->{min_screenshot_id} <=> $b->[0]->{min_screenshot_id} } @enqueued_job_args;
    return {
        enqueued_job_args => \@enqueued_job_args,
        enqueued_job_ids => \@enqueued_job_ids,
    };
}

subtest 'limiting screenshots split into multiple Minion jobs' => sub {
    subtest 'test setup' => sub {
        # create additional screenshots to get an ID range of [1; 206]
        $screenshots->create({filename => 'test-' . $_, t_created => DateTime->now(time_zone => 'UTC')}) for (0 .. 200);
        my ($min_id, $max_id) = $schema->storage->dbh->selectrow_array('select min(id), max(id) from screenshots');
        is $min_id, 1, 'min ID';
        is $max_id, 206, 'max ID';
    };

    # run a limit_results_and_logs job with customized batch parameters
    combined_from {
        run_gru_job($app, limit_results_and_logs => [{screenshots_per_batch => 20, batches_per_minion_job => 5}])
    };

    # check whether "limit_results_and_logs" enqueues further "limit_screenshots" and "ensure_results_below_threshold"
    # jobs
    my $minion = $app->minion;
    my $enqueued_minion_jobs
      = get_enqueued_minion_jobs($minion, {states => ['inactive'], tasks => ['limit_screenshots']});
    my $enququed_minion_job_ids = $enqueued_minion_jobs->{enqueued_job_ids};
    my $enququed_minion_job_args = $enqueued_minion_jobs->{enqueued_job_args};
    is_deeply
      $enququed_minion_job_args,
      [
        [{min_screenshot_id => 1, max_screenshot_id => 100, screenshots_per_batch => 20}],
        [{min_screenshot_id => 101, max_screenshot_id => 200, screenshots_per_batch => 20}],
        [{min_screenshot_id => 201, max_screenshot_id => 206, screenshots_per_batch => 20}],
      ],
      'limit_screenshots tasks enqueued'
      or always_explain $enququed_minion_job_args;
    $enqueued_minion_jobs
      = get_enqueued_minion_jobs($minion, {states => ['inactive'], tasks => ['ensure_results_below_threshold']});
    is_deeply $enqueued_minion_jobs->{enqueued_job_args}, [], 'ensure_results_below_threshold not enqueued by default'
      or always_explain $enqueued_minion_jobs;

    # perform the job for the 2nd screenshot range first to check whether it really only removes screenshots in
    # the expected range
    my $worker = $minion->worker->register;
    my $args = $enququed_minion_job_args->[1]->[0];
    combined_like { $worker->dequeue(0, {id => $enququed_minion_job_ids->[1]})->perform }
    qr/Removing screenshot batch 1/, 'screenshots being removed';
    is $screenshots->search({id => {-between => [$args->{min_screenshot_id}, $args->{max_screenshot_id}]}})->count,
      0, 'all screenshots in the range deleted';
    is $screenshots->search({filename => {-like => 'test-%'}})->count,
      101, 'screenshots of other ranges not deleted yet';

    # perform remaining enqueued jobs
    combined_like {
        $worker->dequeue(0, {id => $_})->perform for ($enququed_minion_job_ids->[0], $enququed_minion_job_ids->[2])
    }
    qr/Removing screenshot batch 1/, 'screenshots being removed';
    $worker->unregister;

    my @remaining_screenshots = map { $_->filename } $screenshots->search(undef, {order_by => 'filename'});
    is_deeply \@remaining_screenshots, [qw(foo whatever)], 'all screenshots removed except foo and whatever'
      or always_explain \@remaining_screenshots;

    subtest 'run a limit_results_and_logs job with batch parameters from config' => sub {
        combined_from { run_gru_job($app, limit_results_and_logs => [{}]) };
        my $enqueued_minion_jobs
          = get_enqueued_minion_jobs($minion, {states => ['inactive'], tasks => ['limit_screenshots']});
        my $enququed_minion_job_args = $enqueued_minion_jobs->{enqueued_job_args};
        is_deeply
          $enququed_minion_job_args,
          [[{min_screenshot_id => 1, max_screenshot_id => 4, screenshots_per_batch => 200000}]],
          'limit_screenshots task with default batch size from config enqueued'
          or always_explain $enququed_minion_job_args;

        my $job_info;
        combined_from { $job_info = run_gru_job($app, limit_results_and_logs => [{}]) };
        like $job_info->{notes}->{screenshot_cleanup}, qr/skipping.*still 1.*job/i,
          'screenshot limit tasks not enqueued again'
          or always_explain $job_info;
    };

};

subtest 'deleting screenshots of a single job' => sub {
    $ENV{OPENQA_BASEDIR} = my $base_dir = tempdir;
    path(resultdir)->make_path;

    my @fake_screenshots = (qw(a-screenshot another-screenshot foo));
    my $imagesdir = path(imagesdir);
    my $thumsdir = path($imagesdir, '.thumbs');
    my $job = $jobs->create({TEST => 'delete-results', logs_present => 1, result_size => 1000});
    $job->discard_changes;
    $screenshots->populate_images_to_job(\@fake_screenshots, $job->id);
    $thumsdir->make_path;
    for my $screenshot (@fake_screenshots) {
        path($imagesdir, $screenshot)->spew('--');
        path($thumsdir, $screenshot)->spew('---');
    }

    ok -d (my $result_dir = path($job->create_result_dir)), 'result directory created';
    $result_dir->child('foo')->spew('-----');

    subtest 'dry run keeps results and screenshot links' => sub {
        my ($dry_deleted_results, $dry_deleted_screenshots);
        combined_like {
            ($dry_deleted_results, $dry_deleted_screenshots) = $job->delete_results(1);
        }
        qr/would delete .*\/00099982-delete-results\/foo/, 'deletion would have happened';
        is $dry_deleted_results, 5, 'size of results a dry run would delete returned';
        is $dry_deleted_screenshots, 2 * (2 + 3), 'size of screenshots a dry run would delete returned';
        is $screenshot_links->search({job_id => $job->id})->count, 3, 'screenshot links kept';
        ok -e path($imagesdir, $_), "screenshot $_ kept" for @fake_screenshots;
        ok -e path($thumsdir, $_), "screenshot thumbnail $_ kept" for @fake_screenshots;
        ok -e $result_dir, 'result dir kept';
        $job->discard_changes;
        is $job->logs_present, 1, 'logs still considered present';
        is $job->result_size, 1000, 'result size unchanged';
    };

    my ($deleted_results, $deleted_screenshots) = $job->delete_results;
    is $deleted_results, 5, 'size of deleted results returned';
    is $deleted_screenshots, 2 * (2 + 3), 'size of deleted screenshots returned';
    $job->discard_changes;
    is $job->logs_present, 0, 'logs not considered present anymore';
    is $job->result_size, 0, 'result size cleared';
    ok !-e $result_dir, 'result dir deleted';
    is_deeply [map { $_->filename } $screenshots->search({filename => {-in => \@fake_screenshots}})->all], ['foo'],
      'all screenshots deleted, except "foo" which is still used by another job';
    ok -e path($imagesdir, 'foo'), 'shared screenshot foo still present';
    ok -e path($thumsdir, 'foo'), 'shared screenshot thumbnail foo still present';
    for my $screenshot (qw(a-screenshot another-screenshot)) {
        ok !-e path($imagesdir, $screenshot), "exclusive screenshot $screenshot deleted";
        ok !-e path($thumsdir, $screenshot), "exclusive screenshot thumbnail $screenshot deleted";
    }
};

subtest 'dry run keeps results, screenshot links and screenshots' => sub {
    $ENV{OPENQA_BASEDIR} = my $base_dir = tempdir;
    path(resultdir)->make_path;
    my $imagesdir = path(imagesdir);
    my $thumsdir = path($imagesdir, '.thumbs');
    my $job = $jobs->create({TEST => 'dry-run-results', logs_present => 1, result_size => 1000});
    $job->discard_changes;
    my @fake_screenshots = qw(dry-a dry-b);
    $screenshots->populate_images_to_job(\@fake_screenshots, $job->id);
    $thumsdir->make_path;
    for my $screenshot (@fake_screenshots) {
        path($imagesdir, $screenshot)->spew('--');
        path($thumsdir, $screenshot)->spew('---');
    }
    my $result_dir = path($job->create_result_dir);
    $result_dir->child('foo')->spew('-----');

    my @deleted_sizes;
    combined_like { @deleted_sizes = $job->delete_results(1) } qr/would delete/, 'deletion of results only logged';

    is_deeply \@deleted_sizes, [5, 2 * (2 + 3)], 'sizes of results and screenshots that would be deleted returned';
    $job->discard_changes;
    is $job->logs_present, 1, 'logs still considered present';
    is $job->result_size, 1000, 'result size unchanged';
    ok -d $result_dir, 'result dir preserved';
    is $screenshot_links->search({job_id => $job->id})->count, 2, 'screenshot links preserved';
    is $screenshots->search({filename => {-in => \@fake_screenshots}})->count, 2, 'screenshots preserved';
    ok -e path($imagesdir, $_), "screenshot $_ preserved" for @fake_screenshots;
    ok -e path($thumsdir, $_), "thumbnail of $_ preserved" for @fake_screenshots;
    $job->delete;
};

subtest 'dry run accounts screenshots shared by several candidates once' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    path(resultdir)->make_path;
    my $imagesdir = path(imagesdir);
    my $thumbsdir = path($imagesdir, '.thumbs')->make_path;
    my $group = $schema->resultset('JobGroups')
      ->create({name => 'dry-run-shared', keep_jobs_in_days => 0, keep_results_in_days => 1});
    $group->discard_changes;
    my @job_ids = map {
        $jobs->create(
            {
                TEST => "dry-run-shared-$_",
                BUILD => 'dry',
                group_id => $group->id,
                t_created => '2000-01-01 00:00:00',
                result_size => 42,
            })->id;
    } (1, 2);
    $screenshots->populate_images_to_job([qw(shared-by-both exclusive-to-first)], $job_ids[0]);
    $screenshots->populate_images_to_job([qw(shared-by-both exclusive-to-second)], $job_ids[1]);
    for my $filename (qw(shared-by-both exclusive-to-first exclusive-to-second)) {
        path($imagesdir, $filename)->spew('--');
        path($thumbsdir, $filename)->spew('---');
    }
    my $links_before = $screenshot_links->search({job_id => {-in => \@job_ids}})->count;

    my $dry_stats = $group->limit_results_and_logs(undef, 1);
    is $dry_stats->{screenshots_bytes}, 3 * 5,
      'all three screenshots counted although one is shared by both candidates'
      or always_explain $dry_stats;
    is $screenshot_links->search({job_id => {-in => \@job_ids}})->count, $links_before,
      'screenshot links preserved by the dry run';

    my $stats = $group->limit_results_and_logs(undef, 0);
    is $stats->{screenshots_bytes}, $dry_stats->{screenshots_bytes},
      'regular run deletes the screenshots the dry run reported';
};

subtest 'dry run accounts screenshots shared with a job deleted in the first pass' => sub {
    local $ENV{OPENQA_BASEDIR} = tempdir;
    path(resultdir)->make_path;
    my $imagesdir = path(imagesdir);
    my $thumbsdir = path($imagesdir, '.thumbs')->make_path;
    my $group = $schema->resultset('JobGroups')
      ->create({name => 'dry-run-first-pass-shared', keep_jobs_in_days => 14, keep_results_in_days => 1});
    $group->discard_changes;
    my $first_pass_job_id = $jobs->create(
        {
            TEST => 'dry-run-first-pass-expired',
            BUILD => 'dry',
            group_id => $group->id,
            t_created => '2000-01-01 00:00:00',
            result_size => 42,
        })->id;
    my $results_job_id = $jobs->create(
        {
            TEST => 'dry-run-results-expired',
            BUILD => 'dry',
            group_id => $group->id,
            t_created => DateTime->now->subtract(days => 3)->strftime('%Y-%m-%d %H:%M:%S'),
            result_size => 42,
        })->id;
    $screenshots->populate_images_to_job([qw(shared-with-first-pass)], $first_pass_job_id);
    $screenshots->populate_images_to_job([qw(shared-with-first-pass exclusive-to-results)], $results_job_id);
    for my $filename (qw(shared-with-first-pass exclusive-to-results)) {
        path($imagesdir, $filename)->spew('--');
        path($thumbsdir, $filename)->spew('---');
    }

    my $dry_stats = $group->limit_results_and_logs(undef, 1);
    is $dry_stats->{jobs_deleted}, 1, 'only the first-pass job counted as deleted' or always_explain $dry_stats;
    is $dry_stats->{screenshots_bytes}, 2 * 5,
      'both screenshots counted although one is also linked by the first-pass job'
      or always_explain $dry_stats;

    my $stats = $group->limit_results_and_logs(undef, 0);
    is $stats->{screenshots_bytes}, $dry_stats->{screenshots_bytes},
      'regular run deletes the screenshots the dry run reported';
};

subtest 'unable to delete screenshot' => sub {
    # create a new screenshot and simply put a directory in its place (dirs can not be deleted via unlink)
    my $tempdir = tempdir;
    my $subdir = $tempdir->child('not-deletable');
    my $deleted_size = 100;
    my $screenshot_deletion = OpenQA::ScreenshotDeletion->new(
        dbh => $schema->storage->dbh,
        imagesdir => $tempdir,
        deleted_size => \$deleted_size
    );
    my $screenshot = $screenshots->create({filename => 'not-deletable/screenshot', t_created => '2021-01-26 08:06:54'});
    $screenshot->discard_changes;
    $subdir->make_path;
    $subdir->child($_)->make_path for (qw(screenshot .thumbs/screenshot));
    combined_like { $screenshot_deletion->delete_screenshot($screenshot->id, $screenshot->filename) }
    qr{Can't remove screenshot .*not-deletable/screenshot.*Can't remove thumbnail .*not-deletable/.thumbs/screenshot}s,
      'errors logged';
    is $deleted_size, 100, 'deleted size not incremented';

    # cover case when only the screenshot or when only the thumbnail can be deleted
    my $only_screenshot = $screenshots->create({filename => 'only-screenshot', t_created => '2021-01-26 08:06:54'});
    my $only_thumb = $screenshots->create({filename => 'only-thumb', t_created => '2021-01-26 08:06:54'});
    $only_screenshot->discard_changes;
    $only_thumb->discard_changes;
    $tempdir->child('only-screenshot')->spew('---');
    $tempdir->child('.thumbs')->make_path->child('only-thumb')->spew('-----');
    $screenshot_deletion->delete_screenshot($only_screenshot->id, $only_screenshot->filename);
    is $deleted_size, 103, 'size of screenshot tracked';
    $screenshot_deletion->delete_screenshot($only_screenshot->id, $only_thumb->filename);
    is $deleted_size, 108, 'size of thumbnail tracked';
};

subtest 'no errors in database log' => sub {
    my $prep = $schema->storage->dbh->prepare('select pg_current_logfile()');
    return plan skip_all => 'TEST_PG not set' unless $ENV{TEST_PG};
    $prep->execute;
    my $db_log_file = path($ENV{TEST_PG} =~ s/^.*host=//r, $prep->fetchrow_arrayref->[0]);
    my $log = Mojo::File->new($db_log_file)->slurp;
    unlike $log, qr/duplicate.*violates unique constraint "screenshots_filename"/, 'no unique constraint error';
};

subtest 'deleting untracked screenshots' => sub {
    my $tempdir = tempdir;
    my $subdir = $tempdir->child('0a4/a66')->make_path;
    my $image = $subdir->child('0647f51a4bef105e96ad0fad32.png')->touch;
    my $screenshot_path = '0a4/a66/0647f51a4bef105e96ad0fad32.png';
    my $screenshot = $screenshots->create({filename => $screenshot_path, t_created => '2025-01-01'});
    my $error_count;
    combined_unlike { $error_count = $screenshots->scan_untracked_screenshots($tempdir, 1) }
    qr/0647f51a4bef105e96ad0fad32/, 'filename of screenshot not logged';
    ok -e $image, 'image that is still present in the database has been preserved';

    is $error_count, 0, 'deletion happened without errors (0)';
    $screenshot->delete;
    combined_like { $error_count = $screenshots->scan_untracked_screenshots($tempdir, 1) }
    qr/0647f51a4bef105e96ad0fad32/, 'filename of screenshot logged';
    ok !-e $image, 'image that was deleted from the database has been deleted on disk as well';
    is $error_count, 0, 'deletion happened without errors (1)';
};

subtest 'populate_images_to_job handling of deleted/non-existent jobs' => sub {
    use Test::MockModule;
    my $mock_screenshots = Test::MockModule->new('OpenQA::Schema::ResultSet::Screenshots');
    $mock_screenshots->redefine(log_debug => sub { });

    my $mock_rs = Test::MockModule->new('DBIx::Class::ResultSet');
    $mock_rs->redefine(
        create => sub {
            my ($self, @args) = @_;
            if ($self->result_source->source_name eq 'ScreenshotLinks') {
                my $job_id = $args[0]->{job_id};
                if ($job_id == 123456 || $job_id == 99927) {
                    die 'DBIx::Class::Storage::DBI::_dbh_execute_for_fetch(): '
                      . 'execute_for_fetch() aborted with \'ERROR:  insert or update on table "screenshot_links" '
                      . 'violates foreign key constraint "screenshot_links_fk_job_id"\'';
                }
                if ($job_id == 88888) {
                    die 'DBIx::Class::Storage::DBI::_dbh_execute_for_fetch(): '
                      . 'execute_for_fetch() aborted with \'ERROR:  insert or update on table "screenshot_links" '
                      . 'violates foreign key constraint "screenshot_links_fk_screenshot_id"\'';
                }
                if ($job_id == 77777) {
                    die 'DBIx::Class::Storage::DBI::_dbh_execute_for_fetch(): some other error';
                }
            }
            return $mock_rs->original('create')->($self, @args);
        });

    lives_ok { $screenshots->populate_images_to_job(['foo'], 123456) }
    'does not crash when job does not exist';

    lives_ok { $screenshots->populate_images_to_job(['foo'], 99927) }
    'handles race condition and does not crash when job is deleted during populate';

    lives_ok { $screenshots->populate_images_to_job(['foo'], 88888) }
    'handles race condition and does not crash when screenshot is deleted during populate';

    dies_ok { $screenshots->populate_images_to_job(['foo'], 77777) }
    're-throws unexpected exceptions';

    my $job = $jobs->create({TEST => 'dummy_for_cov'});
    lives_ok { $screenshots->populate_images_to_job(['foo'], $job->id) }
    'can successfully create screenshot link';
    $job->delete;

    $mock_rs->unmock_all;
    $mock_screenshots->unmock_all;
};

done_testing();
