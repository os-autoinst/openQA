#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base -signatures;
use Test::Most;
use Test::Warnings ':report_warnings';
use Test::Mojo;
use Mojo::File qw(path tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::MockObject;
use Test::MockModule;

use OpenQA::Test::Case;
use OpenQA::App;
use OpenQA::WebAPI;
use OpenQA::Utils qw(resultdir assetdir);
use OpenQA::Task::Job::CreateZipArchive;
use OpenQA::Test::Utils qw(perform_minion_jobs);
use OpenQA::Archive;
use Archive::Zip qw(:ERROR_CODES :CONSTANTS);
use Fcntl qw(:flock);

my $tmp = tempdir();
$ENV{OPENQA_BASEDIR} = $tmp->to_string;
$tmp->child('openqa', 'db')->make_path;

my $case = OpenQA::Test::Case->new;
my $schema = $case->init_data;
my $app = OpenQA::WebAPI->new;
OpenQA::App->set_singleton($app);
my $t = Test::Mojo->new($app);

$ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $tmp->child('cache')->to_string;
my $cache_dir = path($ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR});
$cache_dir->make_path;

subtest 'ZIP archive download and categorization' => sub {
    my $job = $schema->resultset('Jobs')->create(
        {
            DISTRI => 'archtest',
            VERSION => '1.0',
            FLAVOR => 'test',
            ARCH => 'x86_64',
            TEST => 'testjob',
            state => 'done',
            result => 'passed',
        });
    my $res_dir = path($job->create_result_dir);
    $res_dir->child('vars.json')->spew('{"test": "data"}');
    $res_dir->child('ulogs')->make_path->child('test.log')->spew('log data');
    my $asset = $schema->resultset('Assets')->create({type => 'iso', name => 'test.iso'});
    $schema->resultset('JobsAssets')->create({job_id => $job->id, asset_id => $asset->id});
    path(assetdir(), 'iso', 'test.iso')->dirname->make_path->child('test.iso')->spew('iso data');

    $t->get_ok('/tests/' . $job->id . '/archive')->status_is(302)
      ->header_is('Location' => '/login?return_page=%2Ftests%2F' . $job->id . '%2Farchive');
    $t->get_ok('/');
    ok $case->login($t, 'admin'), 'Admin login succeeds';

    my @test_cases = (
        {
            category => 'all',
            expected => [qw(testresults/vars.json testresults/ulogs/test.log iso/test.iso)],
        },
        {
            category => 'resultfiles',
            expected => ['testresults/vars.json'],
            unexpected => [qw(testresults/ulogs/test.log iso/test.iso)],
        },
        {
            category => 'ulogs',
            expected => ['testresults/ulogs/test.log'],
            unexpected => [qw(testresults/vars.json iso/test.iso)],
        },
        {
            category => 'assets',
            expected => ['iso/test.iso'],
            unexpected => [qw(testresults/vars.json testresults/ulogs/test.log)],
        },
    );

    for my $tc (@test_cases) {
        my $cat = $tc->{category};
        my $url = '/tests/' . $job->id . '/archive' . ($cat eq 'all' ? '' : "?category=$cat");
        my $suffix = $cat eq 'all' ? '' : "_$cat";

        $t->get_ok($url)->status_is(200)->text_like('p.lead', qr/Please wait while the ZIP/, "waiting for $url");
        perform_minion_jobs($app->minion);
        $t->get_ok($url)->status_is(302);
        $t->header_like('Location' => qr|/archives/job_@{[ $job->id ]}${suffix}\.zip|, "redirect for $url");
        $t->get_ok($t->tx->res->headers->location)->status_is(200)->content_type_is('application/zip');

        my $zip = Archive::Zip->new();
        my $content = $t->tx->res->body;
        open my $fh, '<', \$content;
        is $zip->read($fh), AZ_OK, "ZIP archive for category '$cat' is structurally valid";

        ok $zip->memberNamed($_), "Category '$cat' archive correctly includes: $_" for @{$tc->{expected}};
        ok !$zip->memberNamed($_), "Category '$cat' archive correctly excludes: $_" for @{$tc->{unexpected} // []};
    }
};

subtest 'Archive with large files' => sub {
    my $job = $schema->resultset('Jobs')->create(
        {
            DISTRI => 'archtest',
            VERSION => '1.0',
            FLAVOR => 'test',
            ARCH => 'x86_64',
            TEST => 'large_job',
            state => 'done',
            result => 'passed',
        });
    my $res_dir = path($job->create_result_dir);
    my $large_file = $res_dir->child('large.bin');
    my $fh = $large_file->open('>');
    print $fh 'A' x 1024 for 1 .. 50 * 1024;
    $fh->close;

    my $archive_path = OpenQA::Archive::create_job_archive($job);
    ok -e $archive_path, 'Archive with 50MB file created successfully';
    my $zip = Archive::Zip->new();
    is $zip->read($archive_path->to_string), AZ_OK, 'Large ZIP archive is readable';
    my $member = $zip->memberNamed('testresults/large.bin');
    ok $member, 'ZIP archive contains the large file';
    is $member->uncompressedSize, 50 * 1024 * 1024, 'Archived file size matches expected 50MB';
};

subtest 'Archive caching' => sub {
    my $job_id = $schema->resultset('Jobs')->first->id;
    my $cache_file = path($ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR})->child("job_$job_id.zip");
    ok -e $cache_file, 'Initial archive exists in cache';
    my $mtime = $cache_file->stat->mtime;
    utime $mtime - 10, $mtime - 10, $cache_file->to_string;
    $mtime = $cache_file->stat->mtime;
    $t->get_ok('/tests/' . $job_id . '/archive')->status_is(302);
    $t->get_ok($t->tx->res->headers->location)->status_is(200);
    is $cache_file->stat->mtime, $mtime, 'Archive request reuses existing cached file without regeneration';
};

subtest 'Hide "Download All" button when no content' => sub {
    my $job = $schema->resultset('Jobs')->create(
        {
            DISTRI => 'archtest',
            VERSION => '1.0',
            FLAVOR => 'test',
            ARCH => 'x86_64',
            TEST => 'empty_job',
            state => 'done',
            result => 'passed',
        });
    $t->get_ok('/tests/' . $job->id . '/downloads_ajax')->status_is(200)
      ->element_exists_not('a[title="Download all test results and assets as a ZIP archive"]');
};

subtest 'Cache limit calculation' => sub {
    my $orig_config = $app->config->{job_details_archive};
    $app->config->{job_details_archive} = {
        job_details_archive_cache_limit_gb => 1,
        job_details_archive_cache_min_free_percentage => 20,
        job_details_archive_cache_watermark_percentage => 50,
        job_details_archive_cache_dir => $tmp->child('cache_config')->to_string,
    };
    my $orig_env = $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR};
    delete $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR};
    is OpenQA::Archive::archive_cache_dir(), $app->config->{job_details_archive}->{job_details_archive_cache_dir},
      'Archive cache directory follows application config';
    is OpenQA::Archive::get_cache_limit(), 1024 * 1024 * 1024, 'Cache size limit is correctly converted to bytes';
    is OpenQA::Archive::get_min_free_percentage(), 20, 'Minimum free space percentage follows config';
    is OpenQA::Archive::get_watermark_percentage(), 50, 'Cleanup watermark percentage follows config';
    ok OpenQA::Archive::is_cache_limit_exceeded(2 * 1024 * 1024 * 1024, 100, 1000),
      'Cache limit is exceeded when current size is over threshold';
    ok OpenQA::Archive::is_cache_limit_exceeded(100, 10, 100),
      'Cache limit is exceeded when free disk space is below minimum';
    ok !OpenQA::Archive::is_cache_limit_exceeded(100, 30, 100),
      'Cache limit is not exceeded when within safety thresholds';
    delete $app->config->{job_details_archive}->{job_details_archive_cache_dir};
    like OpenQA::Archive::archive_cache_dir(), qr|/webui/cache/archives$|, 'Fallback to default cache directory works';
    delete $app->config->{job_details_archive};
    is OpenQA::Archive::get_cache_limit(), 5 * 1024 * 1024 * 1024, 'Default cache limit is 5GB';
    $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $orig_env;
    $app->config->{job_details_archive} = $orig_config;
};

subtest 'Cache cleanup execution' => sub {
    my $mock_utils = Test::MockModule->new('OpenQA::Utils');
    $mock_utils->mock(check_df => sub { (50, 1000) });
    my $orig_config = $app->config->{job_details_archive};
    $app->config->{job_details_archive} = {
        job_details_archive_cache_limit_gb => 0.000000001,
        job_details_archive_cache_min_free_percentage => 20,
        job_details_archive_cache_watermark_percentage => 1,
    };
    my $now = time;
    for my $i (100 .. 105) {
        my $f = $cache_dir->child("job_$i.zip");
        $f->spew("data $i" . ('x' x 100000));
        utime $now - (200 - $i), $now - (200 - $i), $f->to_string;
    }
    my @initial = $cache_dir->list->grep(sub { $_->basename =~ /^job_\d+\.zip$/ })->each;
    OpenQA::Archive::cleanup_cache();
    my @remaining = $cache_dir->list->grep(sub { $_->basename =~ /^job_\d+\.zip$/ })->each;
    ok scalar(@remaining) < scalar(@initial), 'Archive cache is rotated after exceeding limit';
    $app->config->{job_details_archive} = $orig_config;
};

subtest 'Cleanup of stale cache files' => sub {
    my $dir = $tmp->child('stale_cache')->make_path;
    local $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $dir->to_string;
    local $app->config->{job_details_archive} = {job_details_archive_cache_limit_gb => 5};
    my $now = time;
    my $stale = $now - 2 * 24 * 60 * 60;
    my $stale_tmp = $dir->child('job_1.zip.tmp.ABCD1234')->spew('x' x 1000);
    my $stale_orphan_lock = $dir->child('job_2.zip.lock')->spew('');
    my $fresh_tmp = $dir->child('job_3.zip.tmp.ABCD1234')->spew('x' x 1000);
    my $fresh_lock = $dir->child('job_4.zip.lock')->spew('');
    my $archive = $dir->child('job_5.zip')->spew('x' x 1000);
    my $archive_lock = $dir->child('job_5.zip.lock')->spew('');
    my $locked_tmp = $dir->child('job_6.zip.tmp.ABCD1234')->spew('x' x 1000);
    my $locked_lock = $dir->child('job_6.zip.lock')->spew('');
    my $lock_fh = $locked_lock->open('>');
    flock $lock_fh, LOCK_EX or die "cannot lock $locked_lock: $!";
    utime $stale, $stale, map { $_->to_string } $stale_tmp, $stale_orphan_lock, $archive, $archive_lock, $locked_tmp,
      $locked_lock;

    OpenQA::Archive::cleanup_cache();

    ok !-e $stale_tmp, 'stale temporary file of an interrupted creation is removed';
    ok !-e $stale_orphan_lock, 'stale lock file without an archive is removed';
    ok -e $fresh_tmp, 'recent temporary file is kept';
    ok -e $fresh_lock, 'recent lock file is kept';
    ok -e $archive, 'archive is kept while the cache is within its limit';
    ok -e $archive_lock, 'lock file is kept while its archive exists';
    ok -e $locked_tmp, 'temporary file of an ongoing creation is kept';
    ok -e $locked_lock, 'lock file of an ongoing creation is kept';

    close $lock_fh;
    OpenQA::Archive::cleanup_cache();

    ok !-e $locked_tmp, 'temporary file is removed once its lock is released';
    ok !-e $locked_lock, 'lock file is removed once its temporary file is gone';
};

subtest 'Temporary files count towards the cache limit' => sub {
    my $dir = $tmp->child('limit_cache')->make_path;
    local $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} = $dir->to_string;
    local $app->config->{job_details_archive} = {
        job_details_archive_cache_limit_gb => 0.00001,
        job_details_archive_cache_min_free_percentage => 1,
        job_details_archive_cache_watermark_percentage => 1,
    };
    my $now = time;
    my $archive = $dir->child('job_7.zip')->spew('x' x 1000);
    utime $now - 200, $now - 200, $archive->to_string;
    my $tmp_file = $dir->child('job_8.zip.tmp.ABCD1234')->spew('x' x 2_000_000);

    OpenQA::Archive::cleanup_cache();

    ok !-e $archive, 'old archive is rotated away because the temporary file counts towards the limit';
    ok -e $tmp_file, 'the temporary file itself is not rotated as an archive';
};

subtest 'Create archive details' => sub {
    my $mock_job = Test::MockObject->new;
    $mock_job->set_always(id => 789);
    $mock_job->set_always(result_dir => $tmp->child('results_dir_789')->to_string);
    $tmp->child('results_dir_789')->make_path;
    my $mock_asset = Test::MockObject->new;
    $mock_asset->set_always(disk_file => $tmp->child('asset_dir_789')->to_string);
    $mock_asset->set_always(name => 'my_asset_dir');
    $mock_asset->set_always(type => 'other');
    $tmp->child('asset_dir_789')->make_path;
    $tmp->child('asset_dir_789')->child('file.txt')->spew('content');
    my $mock_ja = Test::MockObject->new;
    $mock_ja->set_always(asset => $mock_asset);
    my $mock_assets_rs = Test::MockObject->new;
    my @assets = ($mock_ja);
    $mock_assets_rs->mock(next => sub { shift @assets });
    $mock_job->set_always(jobs_assets => $mock_assets_rs);
    my $archive_path = OpenQA::Archive::create_job_archive($mock_job);
    ok -e $archive_path, 'Archive is created correctly when an asset is a directory';

    my $mock_asset_missing = Test::MockObject->new;
    $mock_asset_missing->set_always(disk_file => $tmp->child('nonexistent_asset')->to_string);
    $mock_asset_missing->set_always(name => 'missing_asset');
    $mock_asset_missing->set_always(type => 'other');
    my $mock_ja_missing = Test::MockObject->new;
    $mock_ja_missing->set_always(asset => $mock_asset_missing);
    my @assets_missing = ($mock_ja_missing);
    $mock_assets_rs->mock(next => sub { shift @assets_missing });
    $mock_job->set_always(id => 7890);
    my $archive_path_missing = OpenQA::Archive::create_job_archive($mock_job);
    ok -e $archive_path_missing, 'Archive creation succeeds even if an asset file is missing from disk';
    my $archive_path2 = OpenQA::Archive::create_job_archive($mock_job);
    is $archive_path2->to_string, $archive_path_missing->to_string,
      'Archive request returns existing file if already present in cache';
    ok !-e $cache_dir->child('job_7890.zip.lock'), 'lock file is removed when the archive already exists';
    $mock_job->set_always(id => 7891);
    my $archive_path3 = OpenQA::Archive::create_job_archive($mock_job);
    ok -e $archive_path3, 'Archive is created for a job that has not been archived yet';
    ok !-e $cache_dir->child('job_7891.zip.lock'), 'lock file is removed after the archive has been created';
};

subtest 'Create archive failure' => sub {
    my $mock_job = Test::MockObject->new;
    $mock_job->set_always(id => 444);
    $mock_job->set_always(result_dir => undef);
    $mock_job->set_always(jobs_assets => Test::MockObject->new->set_always(next => undef));
    my $mock_zip_module = Test::MockModule->new('Archive::Zip::Archive');
    $mock_zip_module->mock(
        writeToFileNamed => sub {
            my ($self, $file) = @_;
            path($file)->spew('dummy');
            return AZ_IO_ERROR;
        });
    throws_ok { OpenQA::Archive::create_job_archive($mock_job) } qr/Failed to create archive/,
      'Archive creation throws error on ZIP library failure';
    is_deeply [$cache_dir->list->grep(sub { $_->basename =~ /\.tmp\./ })->each], [],
      'no temporary file is left behind when the ZIP library reports an error';
    $mock_zip_module->mock(
        writeToFileNamed => sub {
            my ($self, $file) = @_;
            path($file)->spew('dummy');
            die "No space left on device\n";
        });
    throws_ok { OpenQA::Archive::create_job_archive($mock_job) } qr/No space left on device/,
      'Archive creation propagates an exception raised while writing';
    is_deeply [$cache_dir->list->grep(sub { $_->basename =~ /\.tmp\./ })->each], [],
      'no temporary file is left behind when writing raises an exception';
    ok !-e $cache_dir->child('job_444.zip'), 'no archive is published for the failed creation';
};

subtest 'CreateZipArchive Minion task' => sub {
    my $mock_minion_job = Test::MockObject->new->set_always(app => $app)->set_true('finish')->set_true('fail');
    my $mock_schema_obj = Test::MockObject->new;
    my $mock_rs = Test::MockObject->new;
    $mock_schema_obj->set_always(resultset => $mock_rs);
    $mock_rs->set_always(find => undef);

    my $mock_app_module = Test::MockModule->new('OpenQA::WebAPI');
    $mock_app_module->mock(schema => sub { $mock_schema_obj });
    OpenQA::Task::Job::CreateZipArchive::_create_zip_archive($mock_minion_job, 4567);
    $mock_minion_job->called_ok('finish', 'Task finishes gracefully if job is not found in database');

    my $mock_job = Test::MockObject->new->set_always(id => 4567);
    $mock_rs->set_always(find => $mock_job);
    my $mock_archive_module = Test::MockModule->new('OpenQA::Archive');
    $mock_archive_module->mock(create_job_archive => sub { path('/tmp/dummy.zip') });
    OpenQA::Task::Job::CreateZipArchive::_create_zip_archive($mock_minion_job, 4567);
    $mock_minion_job->called_ok('finish', 'Task completes successfully after archive generation');

    $mock_archive_module->mock(create_job_archive => sub { die 'creation error' });
    OpenQA::Task::Job::CreateZipArchive::_create_zip_archive($mock_minion_job, 4567);
    $mock_minion_job->called_ok('fail', 'Task fails correctly when archive generation logic throws an exception');

    # Verify create_zip_archive_limit config is respected
    my $mock_minion = Test::MockModule->new('Minion');
    my @guard_calls;
    $mock_minion->mock(
        guard => sub ($self, $name, $duration, $options) {
            push @guard_calls, {name => $name, duration => $duration, options => $options};
            return 'mock_guard';
        });

    subtest 'default limit (2)' => sub {
        delete local $app->config->{misc_limits}->{create_zip_archive_limit};
        $mock_archive_module->mock(create_job_archive => sub { path('/tmp/dummy.zip') });
        @guard_calls = ();
        OpenQA::Task::Job::CreateZipArchive::_create_zip_archive($mock_minion_job, 4567);
        is_deeply \@guard_calls, [{name => 'create_zip_archive_task', duration => 86400, options => {limit => 2}}],
          'called guard with default limit';
    };
    subtest 'custom configured limit (5)' => sub {
        local $app->config->{misc_limits}->{create_zip_archive_limit} = 5;
        @guard_calls = ();
        OpenQA::Task::Job::CreateZipArchive::_create_zip_archive($mock_minion_job, 4567);
        is_deeply \@guard_calls, [{name => 'create_zip_archive_task', duration => 86400, options => {limit => 5}}],
          'called guard with custom configured limit';
    };
    $mock_archive_module->unmock('create_job_archive');
};

subtest 'Accessing archived job files with archive_marker' => sub {
    my $job = $schema->resultset('Jobs')->create(
        {
            DISTRI => 'archtest',
            VERSION => '1.0',
            FLAVOR => 'test',
            ARCH => 'x86_64',
            TEST => 'archived_job_marker',
            state => 'done',
            result => 'passed',
            archived => 1,
        });
    my $res_dir = path($job->create_result_dir);
    $res_dir->child('test.txt')->spew('archived content');
    $res_dir->child('.thumbs')->make_path->child('thumb.png')->spew('thumb');

    local $app->config->{archiving}->{archive_marker} = '.test-archive-marker';

    # when marker is missing
    $t->get_ok('/tests/' . $job->id . '/file/test.txt')->status_is(424)
      ->content_like(
        qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./);
    $t->get_ok('/tests/' . $job->id . '/images/thumb/thumb.png')->status_is(424)
      ->content_like(
        qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./);
    $t->get_ok('/tests/' . $job->id . '/archive')->status_is(424)
      ->content_like(
        qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./);
    $t->get_ok('/api/v1/jobs/' . $job->id . '/details')->status_is(424)
      ->json_like('/error' =>
          qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./);
    $t->get_ok('/tests/' . $job->id . '/downloads_ajax')->status_is(200)
      ->text_like('div.alert',
        qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./);

    my $expected_error
      = qr/Failed to create archive: The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\./;
    throws_ok { OpenQA::Archive::create_job_archive($job) } $expected_error,
      'create_job_archive dies when marker missing for archived job';

    my $modules = OpenQA::Utils::read_test_modules($job);
    is_deeply $modules->{modules}, [], 'no modules returned when marker missing';
    like $modules->{errors}->[0],
      qr/The archive is not available \(marker '.*\.test-archive-marker' does not exist\)\. Try again later\./,
      'returns error in modules hash when marker missing';

    # when marker is present
    my $marker_path = path(OpenQA::Utils::archivedir(), '.test-archive-marker');
    $marker_path->spew('marker');
    my $cleanup_marker = Mojo::Util::scope_guard(sub { unlink $marker_path if -e $marker_path });

    $t->get_ok('/tests/' . $job->id . '/file/test.txt')->status_is(200)->content_is('archived content');
    $t->get_ok('/tests/' . $job->id . '/images/thumb/thumb.png')->status_is(200);
    $t->get_ok('/tests/999999/file/test.txt')->status_is(404);
    $t->get_ok('/tests/999999/images/thumb/thumb.png')->status_is(404);
    $t->get_ok('/api/v1/jobs/' . $job->id . '/details')->status_is(200);
};

done_testing;
