#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';
use Test::MockModule 'strict';
use Test::Output qw(combined_like);
use Mojo::File qw(path tempdir);
use Mojo::JSON 'decode_json';
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Mojo::Base -signatures;
use autodie ':all';
use OpenQA::App;
use OpenQA::Jobs::Constants;
use OpenQA::Utils qw(resultdir archivedir);
use OpenQA::Test::Case;
use OpenQA::Task::SignalGuard;
use OpenQA::Test::TimeLimit '30';
use OpenQA::WebAPI;

my $schema = OpenQA::Test::Case->new->init_data;
my $jobs = $schema->resultset('Jobs');
OpenQA::App->set_singleton(OpenQA::WebAPI->new);

my %settings = (
    DISTRI => 'Unicorn',
    FLAVOR => 'pink',
    VERSION => '42',
    ARCH => 'x86_64',
);

sub _job_create (@args) {
    my $job = $jobs->create_from_settings(@args);
    # reload all values from database so we can check against default values
    $job->discard_changes;
    return $job;
}

subtest 'Create custom job module' => sub {
    my %_settings = %settings;
    $_settings{TEST} = 'TEST1';
    my $job = _job_create(\%_settings);
    my $result = OpenQA::Parser::Result::OpenQA->new(
        details => [{text => 'Test-CUSTOM.txt', title => 'CUSTOM'}],
        name => 'random',
        result => 'fail',
        test => OpenQA::Parser::Result::Test->new(name => 'CUSTOM', category => 'w00t!'));
    my $content = Encode::encode('UTF-8', 'Whatäver!');
    my $output = OpenQA::Parser::Result::Output->new(file => 'Test-CUSTOM.txt', content => $content);

    is $job->failed_module_count, 0, 'no failed modules before';
    $job->custom_module($result => $output);
    $job->update;
    $job->discard_changes;
    is $job->passed_module_count, 0, 'number of passed modules not incremented';
    is $job->softfailed_module_count, 0, 'number of softfailed modules not incremented';
    is $job->failed_module_count, 1, 'number of failed modules incremented';
    is $job->skipped_module_count, 0, 'number of skipped modules not incremented';
    is $job->result, OpenQA::Jobs::Constants::NONE, 'result is not yet set';
    $job->done;
    $job->discard_changes;
    is $job->result, OpenQA::Jobs::Constants::FAILED, 'job result is failed';
    is $job->result_size, length $content, 'size of custom module taken into account';

    is +($job->failed_modules)->[0], 'CUSTOM', 'modules can have custom result';
};

subtest 'create result dir, delete results' => sub {
    $ENV{OPENQA_BASEDIR} = my $base_dir = tempdir;
    path(resultdir)->make_path;

    # create job
    my $initially_assumed_result_size = 1000;
    my $job = $jobs->create({TEST => 'delete-logs', logs_present => 1, result_size => $initially_assumed_result_size});
    $job->discard_changes;
    my $result_dir = path($job->create_result_dir);
    ok -d $result_dir, 'result directory created';

    # create fake results
    my $ulogs_dir = path($result_dir, 'ulogs')->make_path;
    my $file_content = Encode::encode('UTF-8', 'this text is 26 bytes long');
    my @fake_results = qw(autoinst-log.txt video.ogv video.webm video_time.vtt serial0.txt serial_terminal.txt);
    path($result_dir, $_)->spew($file_content) for @fake_results;
    my @ulogs = qw(bar.log foo.log);
    path($ulogs_dir, $_)->spew($file_content) for @ulogs;
    is_deeply $job->test_uploadlog_list, \@ulogs, 'logs linked to job as uploaded';
    is_deeply $job->video_file_paths->map('basename')->to_array, [qw(video.ogv video.webm)], 'all videos considered';
    ok my $initially_present_files = $result_dir->list_tree({hidden => 1})->size, 'result dir populated';

    subtest 'dry-run flag' => sub {
        combined_like {
            ok + ($job->delete_results(1))[0], 'size of results that would be deleted returned';
            ok $job->delete_logs(1), 'size of logs that would be deleted returned';
            ok $job->delete_videos(1), 'size of vidos that would be deleted returned';
        }
        qr/would delete.*autoinst-log\.txt/, 'deletions logged';
        $job->discard_changes;
        is $job->result_size, $initially_assumed_result_size, 'result size has not changed';
        is $result_dir->list_tree({hidden => 1})->size, $initially_present_files, 'no files have been deleted';
    };
    subtest 'delete logs' => sub {
        $job->delete_logs;
        $job->discard_changes;
        is $job->logs_present, 0, 'logs not present anymore';
        is $job->result_size, $initially_assumed_result_size - length($file_content) * (@fake_results + @ulogs),
          'deleted size subtracted from result size';
        is $result_dir->list_tree({hidden => 1})->size, 0, 'no more files left';
        is_deeply $job->video_file_paths->to_array, [], 'no more videos found'
          or always_explain $job->video_file_paths->to_array;
    };
    subtest 'delete only videos' => sub {
        $job = $jobs->create({TEST => 'delete-logs', logs_present => 1, result_size => $initially_assumed_result_size});
        $job->discard_changes;
        ok -d ($result_dir = path($job->create_result_dir)), 'result directory created';
        path($result_dir, $_)->spew($file_content) for @fake_results;
        symlink path($result_dir, 'video.webm'), my $symlink = path($result_dir, 'video.mkv')
          or die "Unable to create symlink: $!";
        my $symlink_size = $symlink->lstat->size;
        $job->delete_videos;
        $job->discard_changes;
        is $job->logs_present, 1, 'logs still considered present';
        is $job->result_size, $initially_assumed_result_size - length($file_content) * 3 - $symlink_size,
          'deleted size subtracted from result size';
        is_deeply $job->video_file_paths->to_array, [], 'no more videos found'
          or always_explain $job->video_file_paths->to_array;
        ok -e path($result_dir, $_), "$_ still present" for qw(autoinst-log.txt serial0.txt serial_terminal.txt);
    };
    subtest 'result_size does not become negative' => sub {
        my $job_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs', no_auto => 1);
        $job_mock->redefine(_delete_returning_size_from_array => 5000);
        $job->delete_logs;
        $job->delete_videos;
        $job->discard_changes;
        is $job->result_size, 0, 'result_size just 0, not negative';
    };

    # note: Deleting results is tested in 42-screenshots.t because the screenshots are the interesting part here.

    subtest 'delete results of jobs already cleaned up or without screenshots' => sub {
        my $job_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs', no_auto => 1);
        my $orig_update = OpenQA::Schema::Result::Jobs->can('update');
        my ($update_calls, $exclusive_calls) = (0, 0);
        $job_mock->redefine(update => sub ($self, @args) { $update_calls++; $self->$orig_update(@args) });
        $job_mock->redefine(exclusively_used_screenshot_ids => sub ($self) { $exclusive_calls++; [] });

        my @cases = (
            {desc => 'results already deleted', logs_present => 0, result_size => 0, updates => 0},
            {
                desc => 'results already deleted but logs flagged present',
                logs_present => 1,
                result_size => 0,
                updates => 1
            },
        );
        for my $case (@cases) {
            subtest $case->{desc} => sub {
                my $job = $jobs->create(
                    {
                        TEST => 'already-cleaned',
                        logs_present => $case->{logs_present},
                        result_size => $case->{result_size}});
                $job->discard_changes;
                ($update_calls, $exclusive_calls) = (0, 0);
                is_deeply [$job->delete_results], [0, 0], 'nothing deleted';
                is $exclusive_calls, 0, 'screenshot lookup skipped without screenshot links';
                is $update_calls, $case->{updates}, 'job only updated if its state changes';
            };
        }

        subtest 'results on disk deleted without screenshots' => sub {
            my $job = $jobs->create({TEST => 'no-screenshots', logs_present => 1, result_size => 1000});
            $job->discard_changes;
            my $result_dir = path($job->create_result_dir);
            $result_dir->child('autoinst-log.txt')->spew('12345');
            ($update_calls, $exclusive_calls) = (0, 0);
            is_deeply [$job->delete_results], [5, 0], 'size of deleted results returned, no screenshots deleted';
            ok !-e $result_dir, 'result directory removed';
            is $exclusive_calls, 0, 'screenshot lookup skipped without screenshot links';
            is $update_calls, 1, 'job updated once';
            $job->discard_changes;
            is $job->result_size, 0, 'result size cleared';
            is $job->logs_present, 0, 'logs not considered present anymore';
        };

        subtest 'delete logs does not update job when logs are not flagged present and none on disk' => sub {
            my $job = $jobs->create({TEST => 'logs-not-present', logs_present => 0, result_size => 0});
            $job->discard_changes;
            $job->create_result_dir;
            ($update_calls, $exclusive_calls) = (0, 0);
            is $job->delete_logs, 0, 'nothing deleted';
            is $update_calls, 0, 'job not updated';
        };

        subtest 'delete logs accounts size when logs not flagged present but on disk' => sub {
            my $job = $jobs->create({TEST => 'logs-not-flagged', logs_present => 0, result_size => 1000});
            $job->discard_changes;
            path($job->create_result_dir)->child('autoinst-log.txt')->spew('12345');
            ($update_calls, $exclusive_calls) = (0, 0);
            is $job->delete_logs, 5, 'size of deleted logs returned';
            is $update_calls, 1, 'job updated once';
            $job->discard_changes;
            is $job->result_size, 995, 'deleted size subtracted from result size';
        };

        subtest 'delete results of job without result size, dir or logs' => sub {
            my $job = $jobs->create({TEST => 'unknown-size', logs_present => 0, result_size => undef});
            $job->discard_changes;
            ($update_calls, $exclusive_calls) = (0, 0);
            is_deeply [$job->delete_results], [0, 0], 'nothing deleted';
            $job->discard_changes;
            is $job->result_size, 0, 'result size set to 0';
            is $update_calls, 1, 'job updated once';
        };

        subtest 'delete results of job with zero result size but files on disk' => sub {
            my $job = $jobs->create({TEST => 'zero-size-files', logs_present => 0, result_size => 0});
            $job->discard_changes;
            my $result_dir = path($job->create_result_dir);
            $result_dir->child('autoinst-log.txt')->spew('12345');
            is_deeply [$job->delete_results], [5, 0], 'size of files on disk returned';
            ok !-e $result_dir, 'result directory removed';
        };
    };

    subtest 'archiving job' => sub {
        path(archivedir)->make_path->child('.openqa-archive')->touch;

        my $job = $jobs->create({TEST => 'to-be-archived'});
        $job->discard_changes;
        $job->create_result_dir;
        is $job->archived, 0, 'job not archived by default';
        is $job->archive, undef, 'early return if job has not been concluded yet';

        my $result_dir = path($job->result_dir);
        like $result_dir, qr|$base_dir/openqa/testresults/\d{5}/\d{8}-to-be-archived|,
          'normal result directory returned by default';
        $result_dir->child('subdir')->make_path->child('some-file')->spew('test');
        $job->update({state => DONE});
        $job->discard_changes;

        my $archive_dir = $job->add_result_dir_prefix($job->remove_result_dir_prefix($result_dir), 1);
        my $partial_dir = "$archive_dir.partial.$$";

        my $copy_mock = Test::MockModule->new('File::Copy::Recursive', no_auto => 1);
        my $copy_target;
        $copy_mock->redefine(dircopy => sub { $copy_target = $_[1]; $! = 4; return 0 });
        throws_ok { $job->archive } qr/Unable to copy '.+' to '.+': .+/, 'error when copying archive handled';
        is $copy_target, $partial_dir, 'results copied into a partial directory';
        ok -d $result_dir, 'normal result directory still exists';
        ok !-e $partial_dir, 'partial copy removed when copying fails';
        ok !-e $archive_dir, 'no archive result directory published when copying fails';
        undef $copy_mock;

        path($archive_dir)->child('subdir')->make_path->child('some-file')->spew('test');
        path($archive_dir, '.archive_complete')->touch;
        $result_dir->child('subdir', 'some-file')->remove;
        $result_dir->child('other-file')->spew('remaining');

        my $removal_mock = Test::MockModule->new('File::Path', no_auto => 1);
        $removal_mock->redefine(
            remove_tree => sub ($dir, $opts) { $opts->{error}->$* = [{$dir => 'Permission denied'}]; return 0 });
        throws_ok { $job->archive } qr/Unable to remove '.+to-be-archived': .+Permission denied/,
          'error when removing source results handled';
        is $job->archived, 0, 'job not flagged as archived when removing its results fails';
        ok -d $result_dir, 'normal result directory kept when removing it fails';
        is path($archive_dir, 'subdir', 'some-file')->slurp, 'test',
          'pre-existing complete archive preserved and not replaced with partial source';
        undef $removal_mock;

        my $signal_guard = OpenQA::Task::SignalGuard->new(undef);
        is $job->archive($signal_guard), $archive_dir, 'archive result directory returned';
        ok $job->archived, 'job flagged as archived once its results are gone';
        ok -d $archive_dir, 'archive result directory published';
        ok !-e $partial_dir, 'no partial copy left behind after publishing';
        ok !-d $result_dir, 'normal result directory removed';
        is path($archive_dir, 'subdir', 'some-file')->slurp, 'test', 'archived files intact';
        ok -e path($archive_dir, '.archive_complete'), 'completion marker kept';
        ok !$signal_guard->retry, 'signal guard retry disabled in the end';
        undef $signal_guard;

        $result_dir = path($job->result_dir);
        like $result_dir, qr|$base_dir/openqa/archive/testresults/\d{5}/\d{8}-to-be-archived|,
          'archive result directory returned if archived';
        is $result_dir->child('subdir')->make_path->child('some-file')->slurp, 'test', 'nested file moved';

        is $job->archive, undef, 'early return if job has already been archived';
    };

    subtest 'archive directory without completion marker is redone from the source' => sub {
        my $job = $jobs->create({TEST => 'legacy-half-copy'});
        $job->discard_changes;
        my $result_dir = path($job->create_result_dir);
        $result_dir->child('subdir')->make_path->child('some-file')->spew('complete');
        $job->update({state => DONE});
        $job->discard_changes;
        my $archive_dir = $job->add_result_dir_prefix($job->remove_result_dir_prefix($result_dir), 1);
        path($archive_dir)->child('subdir')->make_path->child('half-copied')->spew('partial');

        $job->archive;

        ok $job->archived, 'job flagged as archived';
        is path($archive_dir, 'subdir', 'some-file')->slurp, 'complete',
          'intact source copied over the half-written archive';
        ok !-e path($archive_dir, 'subdir', 'half-copied'), 'half-written archive replaced';
        ok -e path($archive_dir, '.archive_complete'), 'completion marker published with the copy';
        ok !-d $result_dir, 'source results removed';
    };

    subtest 'incomplete archive kept when its removal fails' => sub {
        my $job = $jobs->create({TEST => 'legacy-unremovable'});
        $job->discard_changes;
        my $result_dir = path($job->create_result_dir);
        $result_dir->child('some-file')->spew('complete');
        $job->update({state => DONE});
        $job->discard_changes;
        my $archive_dir = $job->add_result_dir_prefix($job->remove_result_dir_prefix($result_dir), 1);
        path($archive_dir)->make_path->child('half-copied')->spew('partial');

        my $removal_mock = Test::MockModule->new('File::Path', no_auto => 1);
        $removal_mock->redefine(
            remove_tree => sub ($dir, $opts) { $opts->{error}->$* = [{$dir => 'Permission denied'}]; return 0 });
        throws_ok { $job->archive } qr/Unable to remove incomplete archive '.+': .+Permission denied/,
          'error when removing an incomplete archive handled';
        ok -d $archive_dir, 'incomplete archive kept when its removal fails';
        ok -d $result_dir, 'intact source results kept when the incomplete archive cannot be removed';
        $job->discard_changes;
        is $job->archived, 0, 'job not flagged as archived';
        undef $removal_mock;
    };
};

# continue testing with the usual base dir for test fixtures
$ENV{OPENQA_BASEDIR} = 't/data';

subtest 'modules are unique per job' => sub {
    my %_settings = %settings;
    $_settings{TEST} = 'X';
    my $job = _job_create(\%_settings);
    $job->insert_module({name => 'some_name', category => 'some_category', script => 'foo/bar.pm', flags => {}});
    $job->insert_module({name => 'some_name', category => 'some_category', script => 'foo/bar.pm', flags => {}});
    my @modules = $job->modules->all;
    is $modules[0]->name, 'some_name', 'right name';
    is $modules[0]->script, 'foo/bar.pm', 'right script';
    is $modules[1], undef, 'no second result';
};

subtest 'saving results' => sub {
    my %some_test_results = (results => [], spare => 'me the details');
    my $arbitrary_job_module = $schema->resultset('JobModules')->first;
    $arbitrary_job_module->save_results(\%some_test_results);
    my $details_file = path($arbitrary_job_module->job->result_dir, 'details-' . $arbitrary_job_module->name . '.json');
    is_deeply decode_json($details_file->slurp), \%some_test_results, 'overall structure of test results preserved';
    $some_test_results{details} = [{needles => [{json => 'foo'}]}];
    combined_like { $arbitrary_job_module->save_results(\%some_test_results) } qr/foo not found/,
      'updated for needles in "details" attempted';
};

subtest 'loading results with missing file in details' => sub {
    my $some_test_results = {
        results => [
            {
                test_fqn => 'random:test',
                status => 'pass',
                environment => {},
                test => {
                    log => "\nabort01     1  TPASS  :  abort raised SIGIOT\n### TEST abort01 COMPLETE >>> 0",
                    duration => 0.233695723931305,
                    result => 'PASS'
                }}
        ],
        details => [
            {
                result => 'ok',
                text => 'before_test-1.txt',
                title => 'wait_serial'
            }]};

    my $arbitrary_job_module = $schema->resultset('JobModules')->first;
    $arbitrary_job_module->save_results($some_test_results);
    ok -f path($arbitrary_job_module->job->result_dir, 'details-' . $arbitrary_job_module->name . '.json'),
      'details file exists';
    $some_test_results->{details}[0]{text_data} = 'Unable to read before_test-1.txt.';
    is_deeply $arbitrary_job_module->results, $some_test_results;
};

done_testing();
