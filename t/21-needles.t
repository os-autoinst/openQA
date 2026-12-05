#!/usr/bin/env perl

# Copyright 2016 Red Hat
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Cwd qw(abs_path);
use OpenQA::Schema;
require OpenQA::Test::Database;
use OpenQA::Jobs::Constants;
use OpenQA::Test::TimeLimit '10';
use OpenQA::Task::Needle::Save;
use OpenQA::Task::Needle::Scan;
use OpenQA::Needles qw(_locate_needle_for_ref);
use OpenQA::Test::Utils qw(perform_minion_jobs);
use File::Find;
use File::Temp qw(tempdir);
use Mojo::File qw(path);
use Mojo::JSON qw(encode_json);
use Time::Seconds;
use Test::Output qw(combined_like combined_unlike);
use Test::Mojo;
use Test::MockObject;
use Test::MockModule;
use OpenQA::Utils qw(ensure_timestamp_appended find_bug_number needledir testcasedir
  run_cmd_with_log run_cmd_with_log_return_error);
use OpenQA::Test::Utils 'setup_fullstack_temp_dir';
use Test::Warnings ':report_warnings';
use Date::Format 'time2str';
use POSIX ':errno_h';

# Avoid using tester's ~/.gitconfig
delete $ENV{HOME};

my %settings = (
    TEST => 'test',
    DISTRI => 'fedora',
    FLAVOR => 'DVD',
    VERSION => '25',
    BUILD => '20160916',
    ISO => 'whatever.iso',
    MACHINE => 'alpha',
    ARCH => 'x86_64',
);

my $mock_utils = Test::MockModule->new('OpenQA::Utils');
$mock_utils->redefine('run_cmd_with_log', 1);
$mock_utils->redefine('run_cmd_with_log_return_error', 1);
my $mock_jobs = Test::MockModule->new('OpenQA::Schema::Result::Jobs');

my $schema = OpenQA::Test::Database->new->create;
my $needledir_archlinux = 't/data/openqa/share/tests/archlinux/needles';
my $needledir_fedora = 't/data/openqa/share/tests/fedora/needles';
# create dummy job
my $job = $schema->resultset('Jobs')->create_from_settings(\%settings);
# create dummy module
$job->insert_module({name => 'a', category => 'a', script => 'a', flags => {}});
my $module = $job->modules->find({name => 'a'});
my $t = Test::Mojo->new('OpenQA::WebAPI');

sub process () {
    return unless m/\.json$/;
    OpenQA::Schema::Result::Needles::update_needle($_, $module, 0);
}

# read needles from primary needledir
find({wanted => \&process, follow => 1, no_chdir => 1}, $needledir_fedora);
# read needles from another needledir
find({wanted => \&process, follow => 1, no_chdir => 1}, $needledir_archlinux);

my $needles = $schema->resultset('Needles');
my $needle_dirs = $schema->resultset('NeedleDirs');

subtest 'handling of last update' => sub {
    is $needles->count({last_updated => undef}), 0, 'all needles should have last_updated set';

    my $needle = $needles->find(
        {
            filename => 'test-rootneedle.json',
            'directory.path' => {-like => '%' . $needledir_archlinux},
        },
        {prefetch => 'directory'});
    my $diff = $needle->last_updated->subtract_datetime_absolute($needle->t_updated)->seconds;
    cmp_ok $diff, '<=', 2, 'last_updated initialized on creation';

    # fake timestamps to be in the past to observe a difference if the test runs inside the same wall-clock second
    my $t_created = time2str('%Y-%m-%dT%H:%M:%S', time - (ONE_DAY * 5));
    my $t_updated = time2str('%Y-%m-%dT%H:%M:%S', time - (ONE_DAY * 2.5));
    $needle->update({t_created => $t_created, last_updated => $t_created, t_updated => $t_updated});
    $needle->discard_changes;

    my $last_actual_update = $needle->last_updated;
    my $new_last_match = time2str('%Y-%m-%dT%H:%M:%S', time);
    $needle->update({last_matched_time => $new_last_match});
    $needle->discard_changes;
    is $needle->last_updated, $t_created, 'last_updated not altered';
    ok $t_updated lt $needle->t_updated, 't_updated still updated';
    is $needle->last_matched_time, $new_last_match, 'last match updated';

    my $other_needle
      = $needles->update_needle_from_editor($needle->directory->path, 'test-rootneedle', {tags => [qw(foo bar)]},);
    is $other_needle->dir_id, $needle->dir_id, 'directory has not changed';
    is $other_needle->filename, $needle->filename, 'filename has not changed';
    is $other_needle->id, $needle->id, 'updated the same needle';

    $needle->discard_changes;
    my $last_actual_update2 = $needle->last_updated;
    ok $last_actual_update lt $last_actual_update2,
      "last_updated changed after updating needle from editor ($last_actual_update < $last_actual_update2)",
      ;
};

sub needle_count ($filename, $path = '%fedora/needles') {
    $needles->search({filename => $filename})->search_related('directory', {path => {like => $path}})->count;
}

subtest 'querying needles' => sub {
    is $needles->count({filename => 'test-rootneedle.json'}), 2,
      'two files called test-rootneedle (should not be a problem as needledir differes)';
    is needle_count('test-rootneedle.json'), 1, 'one test-rootneedle needle in fedora/needles needledir';
    is needle_count('gnome/browser/test-nestedneedle-2.json'), 1,
      'one needle that has fedora/needles needledir and relative path in its filename';
    is needle_count('test-duplicate-needle.json'), 1,
      'there can be two needles with the same names in different directories (1)';
    is needle_count('installer/test-duplicate-needle.json'), 1,
      'there can be two needles with the same names in different directories (2)';
    is needle_count('test-kdeneedle.json', '%archlinux/needles/kde'), 1,
      'needledir for nested needles placed under non-project needledir';
    is $_->file_present, 1, 'file_present set to 1 (' . $_->path . ')' for $needles->all;
};

subtest 'needle scan' => sub {
    # create record in DB about non-existent needle
    $needles->create(
        {
            dir_id => $needle_dirs->find({path => {like => '%fedora/needles'}})->id,
            filename => 'test-nonexistent.json',
            last_seen_module_id => $module->id,
            last_matched_module_id => $module->id,
            file_present => 1
        });
    # check that it was created
    is $needles->count({filename => 'test-nonexistent.json'}), 1, 'needle created';
    is $needles->find({filename => 'test-nonexistent.json'})->file_present, 1,
      'needle assumed to be present by default';
    # update info about whether needles are present
    OpenQA::Task::Needle::Scan::_needles($t->app, undef);
    is $needles->find({filename => 'test-nonexistent.json'})->file_present, 0,
      'file_present set to 0 when scanning as it does not actually exist';
    is $needles->find({filename => 'installer/test-nestedneedle-1.json'})->file_present, 1,
      'existing needle still flagged as present';
};

subtest 'handling relative paths in update_needle' => sub {
    is $module->job->needle_dir,
      $needledir_fedora, 'needle dir of job deduced from settings (prerequisite for handling relative paths)';

    subtest 'handle needle path relative to share dir (legacy os-autoinst)' => sub {
        my $needle
          = OpenQA::Schema::Result::Needles::update_needle('tests/fedora/needles/test-rootneedle.json', $module, 0);
        is
          $needle->path,
          abs_path('t/data/openqa/share/tests/fedora/needles/test-rootneedle.json'),
          'needle path correct';
    };
    subtest 'handle needle path relative to needle dir' => sub {
        my $needle = OpenQA::Schema::Result::Needles::update_needle('test-rootneedle.json', $module, 0);
        is
          $needle->path,
          abs_path('t/data/openqa/share/tests/fedora/needles/test-rootneedle.json'),
          'needle path correct';
    };
    subtest 'handle needle path to non existent needle' => sub {
        my $needle;
        combined_like {
            $needle = OpenQA::Schema::Result::Needles::update_needle('test-does-not-exist.json', $module, 0);
        }
        qr/Needle file test-does-not-exist\.json not found within $needledir_fedora/, 'error logged';
        is $needle, undef, 'no needle created';
    };
    subtest 'ignore needle result without file path' => sub {
        my $mock_needles = Test::MockModule->new('OpenQA::Schema::Result::Needles');
        my $log = '';
        $mock_needles->redefine(log_debug => sub { $log .= "$_[0]\n" });
        for my $file (undef, '') {
            my $needle;
            combined_unlike {
                $needle = OpenQA::Schema::Result::Needles::update_needle($file, $module, 0);
            }
            qr/Needle file/, 'no missing-needle error logged';
            is $needle, undef, 'no needle created';
        }
        my $count = () = $log =~ /\n/g;
        is $count, 2, 'debug message logged once per ignored needle result';
        like $log,
          qr/Ignoring needle result without file path for job ${\$job->id}, module ${\$module->name}/,
          'debug message names job and module';
    };
};

my %needle = (area => [{xpos => 0, ypos => 0, width => 1, height => 1, type => ''}], tags => ['tag']);
my $needle_json = encode_json(\%needle);
my $needle_dir = "$FindBin::Bin/testresults/00099/00099926-opensuse-Factory-staging_e-x86_64-Build87.5011-minimalx";
my $real_needledir = "$FindBin::Bin/testresults/00099/00099961-opensuse-13.1-DVD-x86_64-Build0091-kde";
my $image_dir = "$FindBin::Bin/images/347/da6";
my $openqa_job = $schema->resultset('Jobs')->create({TEST => 'foo'});
my %save_needle_args = (
    job_id => $openqa_job->id,
    user_id => 1,
    needledir => $needle_dir,
    needle_json => $needle_json,
    imagedir => $image_dir,
    imagename => '61d0c3faf37d49d33b6fc308f2.png'
);

subtest 'handling symlinks when saving needles' => sub {
    my $git_mock = Test::MockModule->new('OpenQA::Git');
    my $used_needle_dir;
    $git_mock->redefine(new => sub ($class, $args) { $used_needle_dir = $args->{dir}; die 'do not actually save' });
    throws_ok { OpenQA::Task::Needle::Save::_save_needle($t->app, undef, \%save_needle_args) } qr/do not actually save/,
      'save needle runs as far as needed';
    is $used_needle_dir, $real_needledir, 'the real path of the needles dir is used';
};

subtest 'error cases when saving needles' => sub {
    my $fake_job = Test::MockObject->new();
    $fake_job->set_true(qw(finish fail));

    $save_needle_args{needlename} = 'foo';
    $save_needle_args{needle_json} = '}';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(1))[1])->{error}, qr/failed to validate foo.*malformed json/i,
      'error about malformed JSON returned';

    $save_needle_args{needle_json} = '{}';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(2))[1])->{error}, qr/no area defined/i, 'error about missing area';

    $save_needle_args{needle_json} = '{"area": [{}]}';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(3))[1])->{error}, qr/no tag defined/i, 'error about missing tag';

    $save_needle_args{needle_json} = '{"area": [{}], "tags":["foo"]}';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(4))[1])->{error}, qr/area without xpos/i, 'error about invalid area';

    $save_needle_args{needle_json} = '[]';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(5))[1])->{error}, qr/needle JSON is no object/i, 'error about wrong type';

    $save_needle_args{needle_json} = $needle_json;
    $save_needle_args{imagedir} = '';
    $save_needle_args{imagedistri} = 'imagedistri';
    $save_needle_args{imageversion} = 'imageversion';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(6))[1])->{error}, qr/image.*could not be found!/i, 'error about missing imaage';

    $save_needle_args{imagedir} = $image_dir;
    $save_needle_args{needledir} = 'does/not/exist';
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(7))[1])->{error}, qr/no needle directory/i, 'error about missing needle dir';

    my $copy_mock = Test::MockModule->new('OpenQA::Task::Needle::Save');
    $copy_mock->redefine(copy => sub ($from, $to) { $! = EACCES; 0; });    # fake copy failing with "Permission denied"
    $save_needle_args{needledir} = $needle_dir;
    $save_needle_args{overwrite} = 1;
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(8))[1])->{error}, qr/Error.*Permission denied/i, 'error about failing copy';

    my $file_mock = Test::MockModule->new('Mojo::File');
    $file_mock->redefine(spew => sub ($file, $data) { die "unable to write $file" });
    undef $copy_mock;
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    like +(($fake_job->call_args(9))[1])->{error}, qr/unable to write.*foo\.json/i, 'error when writing JSON handled';
};

subtest 'handling developer session when saving needles' => sub {
    my $fake_job = Test::MockObject->new();
    $fake_job->set_true(qw(finish));
    $openqa_job->update({state => RUNNING});
    $schema->resultset('DeveloperSessions')->create({job_id => $openqa_job->id, user_id => 1});
    OpenQA::Task::Needle::Save::_save_needle($t->app, $fake_job, \%save_needle_args);
    is +(($fake_job->call_args(1))[1])->{developer_session_job_id}, $save_needle_args{job_id}, 'job ID assigned';
};

subtest 'controller->_determine_needles_dir_for_job' => sub {
    my $controller = OpenQA::WebAPI::Controller::Step->new;
    $controller->app($t->app);
    local $settings{CASEDIR} = 'https://something#fragment';
    my $job = $schema->resultset('Jobs')->create_from_settings(\%settings);
    $job->create_result_dir;

    subtest 'checkout_needles_sha = no' => sub {
        $controller->app->config->{'scm git'} = {checkout_needles_sha => 'no'};
        my ($needles_ref, $needles_url) = $controller->_get_needles_ref_and_url($job);
        is $needles_ref, undef, 'needles ref is not set';
        is $needles_url, undef, 'needles ref is not set';
    };

    subtest 'checkout_needles_sha = yes with "normal" job' => sub {
        $controller->app->config->{'scm git'} = {checkout_needles_sha => 'yes'};
        my ($needles_ref, $needles_url) = $controller->_get_needles_ref_and_url($job);
        is $needles_ref, undef, 'needles ref is not set';
        is $needles_url, undef, 'needles ref is not set';
    };
};

setup_fullstack_temp_dir('21-needles');

subtest 'controller->_get_needles_ref_and_url' => sub {
    my $controller = OpenQA::WebAPI::Controller::Step->new;
    $controller->app($t->app);
    $controller->app->config->{'scm git'} = {checkout_needles_sha => 'yes'};

    subtest 'without fragment and needles_git_hash in vars' => sub {
        local $settings{CASEDIR} = 'https://something';
        my $job = $schema->resultset('Jobs')->create_from_settings(\%settings);
        path($job->needle_dir)->make_path;
        $job->create_result_dir;
        is $controller->_get_needles_ref_and_url($job), undef, 'needles refs cannot be defined without vars.json';
    };

    subtest 'with vars' => sub {
        local $settings{CASEDIR} = 'https://something';
        my $job = $schema->resultset('Jobs')->create_from_settings(\%settings);
        path($job->needle_dir)->make_path;
        my $testresult_dir = $job->create_result_dir;
        my $vars_json = path($testresult_dir, 'vars.json');
        my $vars_json_content
          = '{"NEEDLES_GIT_HASH": "0123456789abcdef0123456789abcdef01234567", "NEEDLES_GIT_URL": "ssh://git@codeberg.org/foo/bar.git"}';
        $vars_json->spew($vars_json_content);
        my ($needles_ref, $needles_url) = $controller->_get_needles_ref_and_url($job);
        is $needles_ref, '0123456789abcdef0123456789abcdef01234567', 'needles ref is defined with vars.json';
        is $needles_url, 'ssh://git@codeberg.org/foo/bar.git', 'needles url is defined with vars.json';
    };
};

subtest 'needledir set by jsonfile_in_temp_dir' => sub {
    my $temp_dir = path(OpenQA::Needles::temp_dir);
    my $needles_dir = path($temp_dir, "$settings{DISTRI}/0123456789abcdef0123456789abcdef01234567/needles/")->make_path;
    my $pngfile = path($needles_dir . '/needle.png');
    my $jsonfile = path($needles_dir . '/needle.json');
    $jsonfile->spew('{"area": [{"x" : 123, "y" : 456}]}');
    $pngfile->spew('This is obviously a png file');
    $t->get_ok('/needles/' . $settings{DISTRI} . '/needle.png?jsonfile=' . $jsonfile)->status_is(200)
      ->content_like(qr/This is obviously a png file/);
};

subtest '_locate_needle_for_ref' => sub {
    my $needles_dir = tempdir;
    my $git_remote_dir = tempdir;
    my $temp_dir = path(OpenQA::Needles::temp_dir);
    note qx{git -C "$needles_dir" init -q};
    note qx{git -C "$git_remote_dir" init -q};
    path($git_remote_dir, 'foo.png')->spew('this is a png');
    path($git_remote_dir, 'foo.json')->spew('this is json');
    note qx{git -C "$git_remote_dir" config user.email foo\@bar};
    note qx{git -C "$git_remote_dir" config user.name foo};
    note qx{git -C "$git_remote_dir" add foo.png foo.json};
    note qx{git -C "$git_remote_dir" commit -m cmsg};
    my $ref = qx{git -C "$git_remote_dir" rev-parse HEAD};
    chomp $ref;
    $t->app->config->{'scm git'} = {checkout_needles_sha => 'yes', allow_arbitrary_url_fetch => 'yes'};
    $mock_utils->unmock('run_cmd_with_log');
    $mock_utils->unmock('run_cmd_with_log_return_error');
    my $json_path = OpenQA::Needles::_locate_needle_for_ref('foo.json', $needles_dir, $ref, "file://$git_remote_dir");
    is $json_path, "t/data/openqa/webui/cache/needle-refs/tmp/$ref/needles/foo.json", 'get needle json';
    is path($json_path)->slurp, 'this is json';
    is path("t/data/openqa/webui/cache/needle-refs/tmp/$ref/needles/foo.png")->slurp, 'this is a png';
};

subtest 'needle dirs under symlinked locations are discarded during needle scan' => sub {
    my $needle_dir_count = $needle_dirs->count;
    my $needle_count = $needles->count;
    my $symlinked_path = "$FindBin::Bin/data/openqa/share/tests/test_symlink_dir/needles";
    my $dir_id = $needle_dirs->create({name => 'test_symlink_dir', path => $symlinked_path})->id;
    my $needle_id = $needles->create({dir_id => $dir_id, filename => 'test-rootneedle.json'})->id;
    my $minion = $t->app->minion;
    $minion->enqueue('scan_needles');
    perform_minion_jobs($minion);
    is $needle_dirs->find($dir_id), undef, 'symlinked needle dir removed';
    is $needles->find($needle_id), undef, 'needle within symlinked needle dir removed';
    is $needle_dirs->count, $needle_dir_count, "no other needle dirs affected (still $needle_dir_count dirs present)";
    is $needles->count, $needle_count, "no other needles affected (still $needle_count needles present)";
    ok -f "$symlinked_path/test-rootneedle.json", 'needle only removed in database (needle still exists on disk)';
};

END { path($real_needledir, $_)->remove for qw(foo.json foo.png) }

done_testing;
