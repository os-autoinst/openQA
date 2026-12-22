#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';
use Mojo::Base -signatures;
use utf8;
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use OpenQA::Constants qw(DEFAULT_DOWNLOAD_REPO_TIMEOUT);
use OpenQA::Downloader;
use Mojo::Server::Daemon;
use Mojo::Log;
use POSIX '_exit';
use Fcntl ':mode';
use Mojo::IOLoop::ReadWriteProcess 'process';
use Mojo::IOLoop::ReadWriteProcess::Session 'session';
use OpenQA::Utils qw(make_listen_url make_access_url to_plain_service_port);
use OpenQA::Test::Utils qw(fake_asset_server wait_for_or_bail_out);
use OpenQA::Test::TimeLimit '10';
use Mojo::File qw(path tempdir);
use Test::MockModule;

# Capture logs
my $log = Mojo::Log->new;
$log->unsubscribe('message');
my $cache_log = '';
$log->on(
    message => sub {
        my ($log, $level, @lines) = @_;
        $cache_log .= "[$level] " . join "\n", @lines, '';
    });

$SIG{INT} = sub { session->clean };

END { session->clean }


my $mojo_tmpdir = tempdir;
my $downloader = OpenQA::Downloader->new(log => $log, sleep_time => 0.05, attempts => 3, tmpdir => $mojo_tmpdir);
my $ua = $downloader->ua;
my $tempdir = tempdir;
my $to = $tempdir->child('test.qcow');
$ua->connect_timeout(0.25)->inactivity_timeout(0.25);

subtest 'Unable to create temporary directory' => sub {
    my $file_mock = Test::MockModule->new('Mojo::File');
    $file_mock->redefine(make_path => sub ($self) { die 'fake error' });
    like $downloader->download('from', 'to'), qr/temp.*dir.*fake error/, 'error returned';
};

subtest 'Connection refused' => sub {
    my $from = 'http://127.0.0.1:0/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-textmode@64bit.qcow2';
    like $downloader->download($from, $to), qr/Download of "$to" failed: Connection refused/, 'Failed';

    ok !-e $to, 'File not downloaded';

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    like $cache_log, qr/Download of "$to" failed: Connection refused/, 'Real error is logged';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(2 remaining\)/, '2 tries remaining';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(1 remaining\)/, '1 tries remaining';
    unlike $cache_log, qr/Download error, waiting .* seconds for next try \(3 remaining\)/, 'only 3 attempts';
    $cache_log = '';
};

my $port = OpenQA::Utils::reserve_ports(['test'])->sockport;
my $host = make_access_url($port);
my $server_instance = process sub {
    # uncoverable statement
    Mojo::Server::Daemon->new(
        app => fake_asset_server,
        listen => [make_listen_url($port)],
        silent => $ENV{HARNESS_IS_VERBOSE} ? 0 : 1
    )->run;
    Devel::Cover::report() if Devel::Cover->can('report');
    _exit(0);    # uncoverable statement to ensure proper exit code of complete test at cleanup
  },
  max_kill_attempts => 0,
  blocking_stop => 1,
  _default_blocking_signal => POSIX::SIGTERM,
  kill_sleeptime => 0;
$server_instance->set_pipes(0)->start;
wait_for_or_bail_out { defined $ua->get($host)->res->code } 'worker';
sub stop_server () { $server_instance->stop() }

subtest 'Not found' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-404\@64bit.qcow2};
    my $failed = 0;
    like $downloader->download($from, $to, {on_failed => sub { $failed = 1 }}),
      qr/Download of "$to" failed: 404 Not Found/, 'Failed';

    ok !-e $to, 'File not downloaded';
    ok !$failed, 'no failure callback for a client error';

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    like $cache_log, qr/Download of "$to" failed: 404 Not Found/, 'Real error is logged';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'No retries';
    $cache_log = '';
};

subtest 'Success' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    is $downloader->download($from, $to), undef, 'Success';

    ok -e $to, 'File downloaded';
    is -s $to, 1024, 'File size is 1024 bytes';
    unlink $to;

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'No retries';
    $cache_log = '';
};

subtest 'Enough space for the download' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    my @checked;
    $mock->redefine(
        check_df => sub ($dir) {
            push @checked, $dir;
            (1024, 1024);
        });
    is $downloader->download($from, $to), undef, 'Success with the space check right at the boundary';

    is -s $to, 1024, 'File size is 1024 bytes';
    is scalar @checked, 1, 'one space check for a spool and target on the same filesystem';
    unlink $to;
    $cache_log = '';
};

subtest 'No space check for an unchanged asset' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    is $downloader->download($from, $to), undef, 'Success';

    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(check_df => sub { (0, 1024) });
    my $unchanged = 0;
    is $downloader->download($from, $to, {etag => 'andi $a3, $t1, 41399', on_unchanged => sub { $unchanged = 1 }}),
      undef, 'Unchanged asset succeeds although its size does not fit';

    ok $unchanged, 'unchanged callback invoked';
    like $cache_log, qr/Skipping space check for .*: asset unchanged/, 'skip reason names the unchanged asset';
    unlike $cache_log, qr/Not enough space/, 'space check skipped';
    unlink $to;
    $cache_log = '';
};

subtest 'Space check skipped when storage usage cannot be determined' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(check_df => sub { die "Unable to determine storage usage of '$_[0]'\n" });
    is $downloader->download($from, $to), undef, 'Download proceeds when the storage usage is unknown';

    is -s $to, 1024, 'File size is 1024 bytes';
    like $cache_log, qr/Skipping space check for .*: Unable to determine storage usage/, 'reason logged';
    unlink $to;
    $cache_log = '';
};

subtest 'No space check when the size is unknown' => sub {
    for my $quirk (qw(no_head no_content_length)) {
        my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200_$quirk\@64bit.qcow2};
        my $mock = Test::MockModule->new('OpenQA::Downloader');
        $mock->redefine(check_df => sub { (0, 1024) });
        is $downloader->download($from, $to), undef, "Download succeeds without a usable HEAD ($quirk)";

        is -s $to, 1024, 'File size is 1024 bytes';
        like $cache_log, $quirk eq 'no_head'
          ? qr/Skipping space check for .*: HEAD request failed with status 405/
          : qr/Skipping space check for .*: no Content-Length announced/, 'reason logged';
        unlike $cache_log, qr/Not enough space/, 'no space check';
        unlink $to;
        $cache_log = '';
        undef $mock;
    }
};

subtest 'Reclaiming space before refusing' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    my $available = 512;
    $mock->redefine(check_df => sub { ($available, 2048) });
    my $requested;
    is $downloader->download($from, $to,
        {on_insufficient_space => sub ($size) { $requested = $size; $available = 1024 }}),
      undef, 'Download succeeds once the caller reclaimed the space';

    is $requested, 1024, 'callback received the announced size';
    is -s $to, 1024, 'File size is 1024 bytes';
    unlike $cache_log, qr/Not enough space/, 'no refusal after reclaiming';
    unlink $to;
    $cache_log = '';
};

subtest 'Insufficient storage from the server is retried' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-507\@64bit.qcow2};
    my $failed = 0;
    like $downloader->download($from, $to, {on_failed => sub { $failed = 1 }}),
      qr/Download of "$to" failed: 507 Insufficient Storage/, 'Failed';

    like $cache_log, qr/Download error 507, waiting .* for next try \(2 remaining\)/,
      'a server shortage is retried like any other server error';
    like $cache_log, qr/Download error 507, waiting .* for next try \(1 remaining\)/, '1 tries remaining';
    unlike $cache_log, qr/Not enough space/, 'no local space refusal';
    ok $failed, 'failure callback invoked after the retries';
    $cache_log = '';
};

subtest 'A retry releases the response of the previous attempt' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-589\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    my @res_held;
    $mock->redefine(
        check_df => sub {
            push @res_held, defined $downloader->res ? 1 : 0;
            (8192, 8192);
        });
    like $downloader->download($from, $to), qr/differs, expected 10 Byte but downloaded 6 Byte/, 'Failed';

    is_deeply \@res_held, [0, 0, 0], 'no response of a failed attempt is held during the next check';
    $cache_log = '';
};

subtest 'Not enough space in the spool directory' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(check_df => sub ($dir) { $dir eq $mojo_tmpdir->to_string ? (512, 1024) : (1024, 1024) });
    like $downloader->download($from, $to), qr{Not enough space in "$mojo_tmpdir"}, 'Spool directory is checked';

    ok !-e $to, 'File not downloaded';
    $cache_log = '';
};

subtest 'Not enough space in the target directory' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(_device => sub ($self, $dir) { $dir });
    $mock->redefine(check_df => sub ($dir) { $dir eq $mojo_tmpdir->to_string ? (8192, 8192) : (512, 1024) });
    $to->spew('x' x 1024);
    like $downloader->download($from, $to), qr{Not enough space in "\Q$tempdir\E" for "test.qcow"},
      'Target directory is checked on a different filesystem';

    is -s $to, 1024, 'cached copy kept';
    unlink $to;
    $cache_log = '';
};

subtest 'Not enough space for the download' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(check_df => sub { (512, 1024) });
    my $failed = 0;
    like $downloader->download($from, $to, {on_failed => sub { $failed = 1 }}),
      qr/Not enough space in .* for .*: .* available/, 'Failed';

    ok !-e $to, 'File not downloaded';
    ok $failed, 'failure callback invoked';
    like $cache_log, qr/Not enough space in/, 'reason logged';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'No retries';
    $cache_log = '';
};

subtest 'Connection closed early' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200_close\@64bit.qcow2};
    like $downloader->download($from, $to), qr/Download of "$to" failed: Premature connection close/, 'Failed';

    ok !-e $to, 'File not downloaded';

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    like $cache_log, qr/Download of "$to" failed: Premature connection close/, 'Real error is logged';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(2 remaining\)/, '2 tries remaining';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(1 remaining\)/, '1 tries remaining';
    $cache_log = '';
};

subtest 'Server error' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200_server_error\@64bit.qcow2};
    like $downloader->download($from, $to), qr/Download of "$to" failed: 500 Internal Server Error/, 'Failed';

    ok !-e $to, 'File not downloaded';

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    like $cache_log, qr/Download of "$to" failed: 500 Internal Server Error/, 'Real error is logged';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(2 remaining\)/, '2 tries remaining';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(1 remaining\)/, '1 tries remaining';
    $cache_log = '';
};

subtest 'Size differs' => sub {
    my $from = qq{$host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-589\@64bit.qcow2};
    like $downloader->download($from, $to), qr/Size of .* differs, expected \d+ Byte but downloaded \d+ Byte/, 'Failed';

    ok !-e $to, 'File not downloaded';

    like $cache_log, qr/Downloading "test.qcow" from "$from"/, 'Download attempt';
    like $cache_log, qr/Size of .+ differs, expected 10 Byte but downloaded 6 Byte/, 'Incomplete download logged';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(2 remaining\)/, '2 tries remaining';
    like $cache_log, qr/Download error, waiting .* seconds for next try \(1 remaining\)/, '1 tries remaining';
    $cache_log = '';
};

subtest 'Non-compressed files kept as-is - no complaint about unknown archive format' => sub {
    $to = $tempdir->child('test.txt');
    my $from = "$host/test";
    # don't check the error message as it is not interesting
    # (it's a generic error message that the archive is invalid)
    is $downloader->download($from, $to, {extract => 1}), undef, 'Success';
    ok -e $to, 'File downloaded';
    like $cache_log, qr/Downloading "test.txt" from "$from"/, 'Download attempt';
    like $cache_log, qr/Extracting ".*test" to ".*test.txt"/, 'Extracting download';
    is $to->slurp, 'This file was not compressed!', 'Contents extracted even though file was not compressed';
    $cache_log = '';
};

subtest 'Decompressing file' => sub {
    $to = $tempdir->child('test');
    my $from = "$host/test.gz";
    is $downloader->download($from, $to, {extract => 1}), undef, 'Success';
    ok -e $to, 'File downloaded and decompressed';
    is $to->slurp, 'This file was compressed!', 'File was decompressed';
    like $cache_log, qr/Downloading "test" from "$from"/, 'Download attempt';
    like $cache_log, qr/Extracting ".*test.gz" to ".*test"/, 'Extracting download';
    unlike $cache_log, qr/Extracting ".*test.*" failed:/, 'Extracting did not fail';
    $cache_log = '';
};

subtest 'Decompressing archive' => sub {
    $to = $tempdir->child('test');
    my $from = "$host/test.tar.xz";
    is $downloader->download($from, $to, {extract => 1}), undef, 'Success';
    ok -d $to, 'File downloaded, uncompressed and extracted';
    is $to->child('test-file')->slurp, "Archived file!\n", 'File was extracted';
    like $cache_log, qr/Downloading "test" from "$from"/, 'Download attempt';
    like $cache_log, qr/Extracting ".*test\.tar\.xz" to ".*test"/, 'Extracting download';
    unlike $cache_log, qr/Extracting ".*test.*" failed:/, 'Extracting did not fail';
    $cache_log = '';
};

subtest 'Error when decompressing archive' => sub {
    $to = $tempdir->child('fake-archive');
    my $from = "$host/fake-archive.tar.xz";
    like $downloader->download($from, $to, {extract => 1}), qr/Unrecognized archive format/, 'Failed';
    ok !-e $to, 'Target not created';
    like $cache_log, qr/Downloading "fake-archive" from "$from"/, 'Download attempt';
    like $cache_log, qr/Extracting ".*fake-archive\.tar\.xz" to ".*fake-archive"/, 'Extracting download';
    like $cache_log, qr/Extracting ".*fake-archive\.tar\.xz" failed:.*Unrecognized archive format.*/,
      'Extracting failed';
    $cache_log = '';
};

subtest 'Repository download with unsupported scheme' => sub {
    my $repo_dir = $tempdir->child('repo', 'myrepo');
    my $from = 'unsupported://example.com/myrepo';
    like $downloader->download($from, $repo_dir, {is_repo => 1}),
      qr/Unsupported URL scheme "unsupported" for repository download/, 'Unsupported scheme fails';
    ok !-e $repo_dir, 'Target repo not created';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'Configuration error is not retried';
    $cache_log = '';
};

subtest 'Repository download with rsync command execution' => sub {
    my $repo_dir = $tempdir->child('repo', 'rsyncrepo');
    my $from = 'rsync://example.com/repos/standard';
    my $called_cmd;
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            $called_cmd = $cmd;
            my $tmp_dest = $cmd->[-1];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {exclude => '*.src.rpm,*-debuginfo*', timeout => 1800}), undef,
      'rsync download succeeds';
    ok -d $repo_dir, 'Repository directory created';
    ok -e $repo_dir->child('repodata', 'repomd.xml'), 'Repomd file exists in repo directory';
    is_deeply $called_cmd,
      [
        qw(rsync -avH --delete --timeout=1800 --exclude *.src.rpm --exclude *-debuginfo*), '--chmod=D755,F644',
        $from . '/', $called_cmd->[-1]
      ],
      'rsync command passes the timeout and the excludes and normalises the modes of the downloaded tree';
    $cache_log = '';
};

subtest 'Repository download with rsync link-dest deduplication' => sub {
    my $baseline = $tempdir->child('repo', 'fixed', 'standard-CURRENT');
    $baseline->make_path;
    my $repo_dir = $tempdir->child('repo', 'standard-Build1234');
    my $from = 'rsync://example.com/repos/standard';
    my $called_cmd;
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            $called_cmd = $cmd;
            my $tmp_dest = $cmd->[-1];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir), undef, 'rsync download succeeds with auto link-dest';
    ok -d $repo_dir, 'Repository directory created';
    ok +(grep { $_ eq "--link-dest=$baseline" } @$called_cmd), 'auto link-dest passed to rsync';

    is $downloader->download($from, $repo_dir, {link_dest => 'standard-CURRENT'}), undef,
      'rsync download succeeds with explicit link-dest';
    ok +(grep { $_ eq "--link-dest=$baseline" } @$called_cmd), 'explicit link-dest passed to rsync';

    is $downloader->download($from, $repo_dir, {link_dest => '../../etc'}), undef,
      'rsync download succeeds with a link-dest escaping the asset directory';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [], 'link-dest escaping the asset directory is ignored';
    like $cache_log, qr{Ignoring repository link destination "\.\./\.\./etc" absolute or containing "\.\."},
      'link-dest escaping the asset directory is logged';
    $cache_log = '';

    is $downloader->download($from, $repo_dir, {link_dest => '../fixed/standard-CURRENT'}), undef,
      'rsync download succeeds with a leading .. component inside the asset directory';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [],
      'link-dest with a leading .. component inside the asset directory is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "\.\./fixed/standard-CURRENT" absolute or containing "\.\."},
      'link-dest with a leading .. component inside the asset directory is logged';
    $cache_log = '';

    $tempdir->child('repo', 'fixed', 'subdir')->make_path;
    is $downloader->download($from, $repo_dir, {link_dest => 'subdir/../standard-CURRENT'}), undef,
      'rsync download succeeds with a non-leading .. component inside the asset directory';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [],
      'link-dest with a non-leading .. component inside the asset directory is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "subdir/\.\./standard-CURRENT" absolute or containing "\.\."},
      'link-dest with a non-leading .. component inside the asset directory is logged';
    $cache_log = '';

    my $relative_baseline = $tempdir->child('repo', 'custom-baseline')->make_path;
    is $downloader->download($from, $repo_dir, {link_dest => 'custom-baseline'}), undef,
      'rsync download succeeds with a link-dest below the asset directory';
    ok +(grep { $_ eq "--link-dest=$relative_baseline" } @$called_cmd),
      'link-dest below the asset directory is passed to rsync';

    my $outside_baseline = $tempdir->child('outside-baseline')->make_path->to_string;
    is $downloader->download($from, $repo_dir, {link_dest => $outside_baseline}), undef,
      'rsync download succeeds with an absolute link-dest';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [], 'absolute link-dest is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "\Q$outside_baseline\E" absolute or containing "\.\."},
      'absolute link-dest is logged';
    $cache_log = '';

    my $vanishing_baseline = $tempdir->child('repo', 'fixed', 'vanishing-baseline')->make_path;
    my $real_realpath = \&OpenQA::Downloader::realpath;
    my $realpath_mock = Test::MockModule->new('OpenQA::Downloader');
    $realpath_mock->redefine(
        realpath => sub ($path) {
            $vanishing_baseline->remove_tree if $path eq $vanishing_baseline->to_string;
            return $real_realpath->($path);
        });
    is $downloader->download($from, $repo_dir, {link_dest => 'vanishing-baseline'}), undef,
      'rsync download succeeds when a link-dest vanishes before resolution';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [], 'link-dest that vanishes before resolution is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "vanishing-baseline" not a usable directory below "[^"]+"},
      'link-dest that vanishes before resolution is logged';
    $cache_log = '';
    $realpath_mock->redefine(
        realpath => sub ($path) {
            return undef if $path eq $tempdir->child('repo')->to_string;
            return $real_realpath->($path);
        });
    is $downloader->download($from, $repo_dir, {link_dest => 'standard-CURRENT'}), undef,
      'rsync download succeeds when the repository directory cannot be resolved';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [],
      'link-dest is ignored when the repository directory cannot be resolved';
    like $cache_log,
      qr{Ignoring repository link destination "standard-CURRENT" not a usable directory below "[^"]+"},
      'rejected link-dest is logged when the repository directory cannot be resolved';
    $realpath_mock->unmock('realpath');
    $cache_log = '';

    my $symlinked_baseline = $tempdir->child('repo', 'fixed', 'escaped-baseline');
    symlink $outside_baseline, $symlinked_baseline or die "Unable to create symlink: $!";
    is $downloader->download($from, $repo_dir, {link_dest => 'escaped-baseline'}), undef,
      'rsync download succeeds with a symlinked link-dest escaping the asset directory';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [],
      'symlinked link-dest escaping the asset directory is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "escaped-baseline" not a usable directory below "[^"]+"},
      'symlinked link-dest escaping the asset directory is logged';
    $cache_log = '';

    is $downloader->download($from, $repo_dir, {link_dest => 'missing-baseline'}), undef,
      'rsync download succeeds with a missing link-dest';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [], 'missing link-dest is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "missing-baseline" not a usable directory below "[^"]+"},
      'missing link-dest is logged';
    $cache_log = '';

    $tempdir->child('repo', 'file-baseline')->spurt('not a directory');
    is $downloader->download($from, $repo_dir, {link_dest => 'file-baseline'}), undef,
      'rsync download succeeds with a non-directory link-dest';
    is_deeply [grep { m{^--link-dest=} } @$called_cmd], [], 'non-directory link-dest is ignored';
    like $cache_log,
      qr{Ignoring repository link destination "file-baseline" not a usable directory below "[^"]+"},
      'non-directory link-dest is logged';
    $cache_log = '';
};

subtest 'Repository download with rsync password file' => sub {
    my $pwd_file = $tempdir->child('rsync.secret');
    $pwd_file->spurt("secret\n");
    my $repo_dir = $tempdir->child('repo', 'authrepo');
    my $from = 'rsync://example.com/repos/standard';
    my $called_cmd;
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            $called_cmd = $cmd;
            my $tmp_dest = $cmd->[-1];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    my $auth_downloader = OpenQA::Downloader->new(
        log => $log,
        tmpdir => $mojo_tmpdir,
        rsync_password_file => $pwd_file->to_string,
    );
    is $auth_downloader->download($from, $repo_dir), undef, 'rsync download succeeds with password file';
    ok -d $repo_dir, 'Repository directory created';
    ok +(grep { $_ eq "--password-file=$pwd_file" } @$called_cmd), 'password-file passed to rsync';
    $cache_log = '';
};

subtest 'Repository download with wget command execution' => sub {
    my $repo_dir = $tempdir->child('repo', 'httprepo');
    my $from = 'http://example.com/repos/openSUSE/standard/';
    my $called_cmd;
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            $called_cmd = $cmd;
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1, exclude => '*.src.rpm,subdir/'}), undef,
      'wget download succeeds';
    ok -d $repo_dir, 'Repository directory created';
    ok -e $repo_dir->child('repodata', 'repomd.xml'), 'Repomd file exists in repo directory';
    is_deeply $called_cmd,
      [
        qw(wget --mirror --no-parent --no-host-directories),
        '--cut-dirs=3',
        '--timeout=' . DEFAULT_DOWNLOAD_REPO_TIMEOUT,
        qw(--reject index.html* --reject *.src.rpm --exclude-directories subdir --directory-prefix),
        $called_cmd->[-2],
        $from
      ],
      'wget command holds only supported options and passes the default timeout and the excludes';
    $cache_log = '';
};

subtest 'Repository download keeps credentials out of the command line and the log' => sub {
    my $repo_dir = $tempdir->child('repo', 'credentialrepo');
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my ($called_cmd, $credentials_dir, $credentials_path, $credentials_content);
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            $called_cmd = [@$cmd];
            if ($cmd->[0] ne 'rsync') {
                $credentials_dir = $ENV{HOME};
                $credentials_path = path($credentials_dir, '.netrc')->to_string;
                is S_IMODE((stat $credentials_dir)[2]), 0700, 'credentials directory is readable by its owner only';
                is S_IMODE((stat $credentials_path)[2]), 0600, 'credentials file is readable by its owner only';
                $credentials_content = path($credentials_path)->slurp;
            }
            elsif (my ($option) = grep { m{^--password-file=} } @$cmd) {
                $credentials_path = $option =~ s/^--[a-z-]+=//r;
                is S_IMODE((stat $credentials_path)[2]), 0600, 'credentials file is readable by its owner only';
                $credentials_content = path($credentials_path)->slurp;
            }
            my $tmp_dest = $cmd->[0] eq 'rsync' ? $cmd->[-1] : $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });

    $cache_log = '';
    is $downloader->download('https://user:s3cret@example.com/repos/standard/', $repo_dir, {is_repo => 1}), undef,
      'wget download with credentials succeeds';
    is_deeply [grep { /s3cret/ } @$called_cmd], [], 'password is not part of the wget command line';
    like $cache_log, qr{Downloading repository "credentialrepo" from "https://user:\*\*\*\@example\.com},
      'password redacted in the log';
    unlike $cache_log, qr/s3cret/, 'password not logged';
    like $credentials_content, qr/machine example\.com login user password s3cret/,
      'credentials passed via the netrc file in the temporary home directory';
    ok !-e $credentials_dir, 'credentials directory removed after the wget download';
    undef $called_cmd;

    is $downloader->download('rsync://user:s3cret@example.com/repos/standard', $repo_dir), undef,
      'rsync download with credentials succeeds';
    ok +(grep { m{^--password-file=} } @$called_cmd), 'rsync reads the password from a file';
    is_deeply [grep { m{^rsync://} } @$called_cmd], ['rsync://user@example.com/repos/standard/'],
      'rsync URL keeps the user but not the password';
    is $credentials_content, 's3cret', 'rsync password file contains the password only';
    ok !-e $credentials_path, 'credentials file removed after the rsync download';
    $cache_log = '';
};

subtest 'Repository download removes credentials when the command runner dies' => sub {
    my $repo_dir = $tempdir->child('repo', 'credieldrepo');
    my $from = 'https://user:s3cret@example.com/repos/die/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(run_cmd_with_log_return_error => sub ($cmd, %args) { die 'fake runner failure' });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/Repository download failed: fake runner failure/,
      'Exception reported';
    is $mojo_tmpdir->list({dir => 1, hidden => 1})->grep(qr/^\.credentials_/)->size, 0,
      'No credentials directory left behind';
    $cache_log = '';
};

subtest 'Repository download sweeps credentials directories left behind by dead worker processes' => sub {
    my $repo_dir = $tempdir->child('repo', 'stalecredrepo');
    my $own_start_time = $downloader->_process_start_time($$);
    my $stale_dir = $mojo_tmpdir->child('.credentials_999999999_1_1');
    $stale_dir->make_path({mode => 0700})->child('.netrc')->spurt("machine example.com login user password stale\n");
    my $live_dir = $mojo_tmpdir->child(".credentials_${$}_${own_start_time}_1");
    $live_dir->make_path({mode => 0700})->child('.netrc')->spurt("machine example.com login user password live\n");
    my $reused_pid_dir = $mojo_tmpdir->child(".credentials_${$}_0_1");
    $reused_pid_dir->make_path({mode => 0700})->child('.netrc')
      ->spurt("machine example.com login user password reused\n");
    my $unparsed_dir = $mojo_tmpdir->child('.credentials_notapid');
    $unparsed_dir->make_path;
    my $from = 'http://example.com/repos/stale/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Download succeeds';
    ok !-e $stale_dir, 'Credentials directory of a dead worker process removed';
    ok !-e $reused_pid_dir, 'Credentials directory of a reused PID removed';
    ok -e $live_dir, 'Credentials directory of a living process kept';
    ok -e $unparsed_dir, 'Directory not matching the credentials pattern kept';
    $live_dir->remove_tree;
    $unparsed_dir->remove_tree;
    $cache_log = '';
};

subtest 'Repository download with path traversal' => sub {
    my $repo_dir = $tempdir->child('repo', 'path/../traversal');
    my $from = 'http://example.com/repos/standard/';
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/Path traversal attempt detected/,
      'Blocked path traversal';
};

subtest 'Repository download when wget is missing' => sub {
    my $repo_dir = $tempdir->child('repo', 'missingwget');
    my $from = 'http://example.com/repos/standard/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { return $cmd eq 'wget' ? undef : '/usr/bin/' . $cmd });

    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/External command "wget" is not available/,
      'Reported missing wget error gracefully';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'Missing wget is not retried';
    $cache_log = '';
};

subtest 'Repository download when rsync is missing' => sub {
    my $repo_dir = $tempdir->child('repo', 'missingrsync');
    my $from = 'rsync://example.com/repos/standard';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { return $cmd eq 'rsync' ? undef : '/usr/bin/' . $cmd });

    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/External command "rsync" is not available/,
      'Reported missing rsync error gracefully';
    unlike $cache_log, qr/waiting .* seconds for next try/, 'Missing rsync is not retried';
    $cache_log = '';
};

subtest 'Repository download re-syncs existing repo directory' => sub {
    my $repo_dir = $tempdir->child('repo', 'resyncrepo');
    $repo_dir->make_path->child('stale-file')->spurt('outdated');
    my $from = 'http://example.com/repos/resync/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Re-download of existing repo succeeds';
    ok !-e $repo_dir->child('stale-file'), 'Stale content removed from re-synced repo';
    ok -e $repo_dir->child('repodata', 'repomd.xml'), 'Fresh content present in re-synced repo';
    $cache_log = '';
};

subtest 'Repository download leaves no staging or backup directories behind' => sub {
    my $repo_base = $tempdir->child('cleanrepo');
    my $repo_dir = $repo_base->child('current');
    $repo_dir->make_path->child('stale-file')->spurt('outdated');
    my $from = 'http://example.com/repos/clean/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Re-sync succeeds';
    is_deeply $repo_base->list({dir => 1, hidden => 1})->map('basename')->sort->to_array, ['current'],
      'Only the repository itself is left behind';
    $cache_log = '';
};

subtest 'Repository download restores the previous repository when the swap fails' => sub {
    my $repo_base = $tempdir->child('swapfail');
    my $repo_dir = $repo_base->child('current');
    $repo_dir->make_path->child('stale-file')->spurt('outdated');
    my $from = 'http://example.com/repos/swapfail/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest, 'repodata')->make_path->child('repomd.xml')->spurt('<repomd/>');
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    my $move_to = \&Mojo::File::move_to;
    my $file_mock = Test::MockModule->new('Mojo::File');
    $file_mock->redefine(
        move_to => sub ($self, $to) {
            die 'fake swap failure' if $self->basename =~ /^\.tmp_/ && $to eq $repo_dir->to_string;
            return $move_to->($self, $to);
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/Failed to move repository to destination/,
      'Swap failure reported';
    ok -e $repo_dir->child('stale-file'), 'Previous repository restored';
    is_deeply $repo_base->list({dir => 1, hidden => 1})->map('basename')->sort->to_array, ['current'],
      'No staging or backup directory left behind';
    $cache_log = '';
};

subtest 'Repository download keeps existing repo when remote is empty' => sub {
    my $repo_dir = $tempdir->child('repo', 'clearedrepo');
    $repo_dir->make_path->child('stale-file')->spurt('outdated');
    my $from = 'http://example.com/repos/cleared/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Empty remote keeps existing repo';
    ok -e $repo_dir->child('stale-file'), 'Previously downloaded content kept';
    like $cache_log, qr/empty remotely; keeping previously downloaded copy/, 'Keep-existing logged';
    $cache_log = '';
};

subtest 'Repository download sweeps staging and backup left by dead or reused workers' => sub {
    my $repo_dir = $tempdir->child('repo', 'reusedpidrepo');
    $repo_dir->make_path->child('previous')->spurt('previous');
    my $own_start_time = $downloader->_process_start_time($$);
    my $stale_staging = $tempdir->child('repo', ".tmp_reusedpidrepo_${$}_0");
    $stale_staging->make_path->child('leftover')->spurt('stale');
    my $stale_backup = $tempdir->child('repo', ".old_reusedpidrepo_${$}_0");
    $stale_backup->make_path->child('leftover')->spurt('stale');
    my $dead_staging = $tempdir->child('repo', '.tmp_otherrepo_999999999_1');
    $dead_staging->make_path->child('leftover')->spurt('stale');
    my $dead_backup = $tempdir->child('repo', '.old_otherrepo_999999999_1');
    $dead_backup->make_path->child('leftover')->spurt('stale');
    my $live_staging = $tempdir->child('repo', ".tmp_liverepo_${$}_${own_start_time}");
    $live_staging->make_path->child('leftover')->spurt('live');
    my $live_backup = $tempdir->child('repo', ".old_liverepo_${$}_${own_start_time}");
    $live_backup->make_path->child('leftover')->spurt('live');
    my $live_repo = $tempdir->child('repo', 'liverepo')->make_path;
    my $unparsed = $tempdir->child('repo', '.tmp_otherrepo_notapid');
    $unparsed->make_path;
    my $from = 'http://example.com/repos/reusedpid/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Empty remote keeps the previous copy';
    ok -e $repo_dir->child('previous'), 'Previous repository kept instead of the stale staging directory';
    ok !-e $stale_staging, 'Staging directory of a reused PID removed';
    ok !-e $stale_backup, 'Backup directory of a reused PID removed';
    ok !-e $dead_staging, 'Staging directory of a dead worker removed';
    ok -e $dead_backup, 'Backup of another repository with a missing target kept';
    ok -e $live_staging, 'Staging directory of a live worker kept';
    ok -e $live_backup, 'Backup directory of a live worker kept';
    ok -e $unparsed, 'Staging directory not matching the ownership pattern kept';
    unlike $cache_log, qr{Unable to restore}, 'No restore attempted while the repository exists';
    $dead_backup->remove_tree;
    $live_staging->remove_tree;
    $live_backup->remove_tree;
    $live_repo->remove_tree;
    $unparsed->remove_tree;
    $cache_log = '';
};

subtest 'Repository download restores a backup left by a dead worker when the target is missing' => sub {
    my $repo_dir = $tempdir->child('repo', 'restorerepo');
    my $low_pid_backup = $tempdir->child('repo', '.old_restorerepo_999999997_1');
    $low_pid_backup->make_path->child('lower')->spurt('lower');
    utime time - 150, time - 150, $low_pid_backup->to_string;
    my $newest_backup = $tempdir->child('repo', '.old_restorerepo_999999998_1');
    $newest_backup->make_path->child('previous')->spurt('previous');
    utime time - 50, time - 50, $newest_backup->to_string;
    my $high_pid_backup = $tempdir->child('repo', '.old_restorerepo_999999999_1');
    $high_pid_backup->make_path->child('higher')->spurt('higher');
    utime time - 100, time - 100, $high_pid_backup->to_string;
    my $live_pid = getppid;
    my $live_start_time = $downloader->_process_start_time($live_pid);
    my $live_backup = $tempdir->child('repo', ".old_restorerepo_${live_pid}_${live_start_time}");
    $live_backup->make_path->child('live')->spurt('live');
    utime time, time, $live_backup->to_string;
    my $other_backup = $tempdir->child('repo', '.old_crossrepo_999999999_1');
    $other_backup->make_path->child('other')->spurt('other');
    my $from = 'http://example.com/repos/restorerepo/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/produced an empty result/,
      'Live backup blocks restoring an older dead backup';
    ok !-e $repo_dir->child('previous'), 'No backup restored while a live worker holds one';
    ok -e $newest_backup, 'Dead backup kept while a live worker holds one';
    $cache_log = '';
    $live_backup->remove_tree;
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Empty remote keeps the restored backup copy';
    is $repo_dir->child('previous')->slurp, 'previous', 'Newest backup of a dead worker restored as the repository';
    ok !-e $newest_backup, 'Backup moved back into place is no longer left behind';
    ok !-e $low_pid_backup, 'Older backup with the lowest PID swept after the restore';
    ok !-e $high_pid_backup, 'Older backup with the highest PID swept after the restore';
    ok -e $other_backup, 'Backup of another repository with a missing target kept';
    $other_backup->remove_tree;
    $cache_log = '';
};

subtest 'Repository download restores its own backup when the target is missing' => sub {
    my $repo_dir = $tempdir->child('repo', 'ownbackuprepo');
    my $own_start_time = $downloader->_process_start_time($$);
    my $own_backup = $tempdir->child('repo', ".old_ownbackuprepo_${$}_${own_start_time}");
    $own_backup->make_path->child('previous')->spurt('own');
    my $from = 'http://example.com/repos/ownbackuprepo/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Empty remote keeps own restored backup';
    is $repo_dir->child('previous')->slurp, 'own', 'Own backup restored as the repository';
    ok !-e $own_backup, 'Own backup no longer left behind';
    $own_backup->make_path->child('leftover')->spurt('stale');
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef,
      'Empty remote keeps the repository when its own backup is left behind';
    ok !-e $own_backup, 'Own backup removed once the target exists';
    $cache_log = '';
};

subtest 'Repository download keeps its own backup while a live backup blocks restore' => sub {
    my $repo_dir = $tempdir->child('repo', 'blockedownrepo');
    my $own_start_time = $downloader->_process_start_time($$);
    my $own_backup = $tempdir->child('repo', ".old_blockedownrepo_${$}_${own_start_time}");
    $own_backup->make_path->child('previous')->spurt('own');
    my $live_pid = getppid;
    my $live_start_time = $downloader->_process_start_time($live_pid);
    my $live_backup = $tempdir->child('repo', ".old_blockedownrepo_${live_pid}_${live_start_time}");
    $live_backup->make_path->child('live')->spurt('live');
    my $from = 'http://example.com/repos/blockedown/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/produced an empty result/,
      'Live backup blocks restoring the own backup';
    ok -e $own_backup, 'Own backup kept while the target is missing';
    $cache_log = '';
    $live_backup->remove_tree;
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef,
      'Empty remote keeps own backup after live backup is gone';
    is $repo_dir->child('previous')->slurp, 'own', 'Own backup restored once no live backup blocks it';
    ok !-e $own_backup, 'Own backup discarded once the target exists';
    $cache_log = '';
};

subtest 'Repository download skips a backup entry that vanishes before sorting' => sub {
    my $repo_base = $tempdir->child('repo');
    my $repo_dir = $repo_base->child('vanishrepo');
    $repo_base->child('.old_vanishrepo_999999999_1')->make_path;
    my $survivor = $repo_base->child('.old_vanishrepo_999999998_1');
    $survivor->make_path->child('previous')->spurt('previous');
    my $stat_mock = Test::MockModule->new('Mojo::File');
    my $real_stat = Mojo::File->can('stat');
    $stat_mock->redefine(
        stat => sub ($file) {
            return undef if $file->basename eq '.old_vanishrepo_999999999_1';
            return $real_stat->($file);
        });
    my $from = 'http://example.com/repos/vanishrepo/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef,
      'Download succeeds when another backup entry vanished before sorting';
    $stat_mock->unmock('stat');
    is $repo_dir->child('previous')->slurp, 'previous', 'Surviving backup restored after sorting';
    $cache_log = '';
};

subtest 'Repository download fails when remote is empty and no local copy exists' => sub {
    my $repo_dir = $tempdir->child('repo', 'emptyrepo');
    my $from = 'http://example.com/repos/empty/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/produced an empty result/,
      'Empty remote with no local copy fails';
    ok !-e $repo_dir, 'Target not created';
    $cache_log = '';
};

subtest 'Repository download failure and cleanup' => sub {
    my $repo_dir = $tempdir->child('repo', 'failedrepo');
    my $from = 'http://example.com/repos/failed/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 8,
                exit_status => 8,
                stdout => '',
                stderr => 'ERROR 404: File not found.'
            };
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/ERROR 404: File not found/,
      'Failed repo download reported';
    ok !-e $repo_dir, 'Failed repo target not created';
    $cache_log = '';
};

subtest 'Repository download failure error detail is bounded' => sub {
    my $repo_dir = $tempdir->child('repo', 'verbosefail');
    my $from = 'http://example.com/repos/verbose/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 8,
                exit_status => 8,
                stdout => '',
                stderr => join "\n",
                map { "ERROR 404: File not found: file$_.rpm" } 1 .. 500
            };
        });
    my $error = $downloader->download($from, $repo_dir, {is_repo => 1});
    like $error, qr/\[error output truncated, showing only the last 2000 characters\]/, 'Truncation noted';
    like $error, qr/file500\.rpm$/, 'Tail of the output kept';
    ok length $error < 2500, 'Error detail bounded';
    $cache_log = '';
};

subtest 'Repository download server error 500 and retries' => sub {
    my $repo_dir = $tempdir->child('repo', 'retryrepo');
    my $from = 'http://example.com/repos/retry/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 8,
                exit_status => 8,
                stdout => '',
                stderr => 'ERROR 500: Internal Server Error'
            };
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/ERROR 500: Internal Server Error/,
      'Failed repo download reported';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(2 remaining\)/, '2 tries remaining';
    $cache_log = '';
};

subtest 'Repository download retries network-level failures' => sub {
    my $repo_dir = $tempdir->child('repo', 'networkfailrepo');
    my $from = 'http://example.com/repos/networkfail/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 4,
                exit_status => 4,
                stdout => '',
                stderr => 'wget: unable to resolve host address "example.com"'
            };
        });
    like $downloader->download($from, $repo_dir, {is_repo => 1}), qr/unable to resolve host address/,
      'Network failure reported';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(2 remaining\)/,
      'Network failure retried as a server error';
    $cache_log = '';
};

subtest 'Repository download retries a transient rsync failure' => sub {
    my $repo_dir = $tempdir->child('repo', 'timeoutrepo');
    my $from = 'rsync://example.com/repos/timeout';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 35,
                exit_status => 35,
                stdout => '',
                stderr => 'rsync: [Receiver] io timeout after 60 seconds -- exiting'
            };
        });
    like $downloader->download($from, $repo_dir), qr/io timeout/, 'Rsync timeout reported';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(2 remaining\)/,
      'A transient rsync failure is retried';
    $cache_log = '';
};

subtest 'Repository download retries an rsync killed by a signal' => sub {
    my $repo_dir = $tempdir->child('repo', 'signalrepo');
    my $from = 'rsync://example.com/repos/signal';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {status => 0, return_code => undef, exit_status => 15, stdout => '', stderr => 'Terminated'};
        });
    like $downloader->download($from, $repo_dir), qr/Terminated/, 'Signal failure reported';
    like $cache_log, qr/Download error 500, waiting .* seconds for next try \(2 remaining\)/,
      'A failure without an exit code is retried';
    $cache_log = '';
};

subtest 'Repository download does not retry a permanent rsync failure' => sub {
    my $repo_dir = $tempdir->child('repo', 'pathnumberrepo');
    my $from = 'rsync://example.com/repos/pathnumber';
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            return {
                status => 0,
                return_code => 23,
                exit_status => 23,
                stdout => '',
                stderr => 'rsync: [sender] change_dir "/srv/404/repos" failed: No such file or directory (2)'
            };
        });
    like $downloader->download($from, $repo_dir), qr/No such file or directory/, 'Rsync failure reported';
    unlike $cache_log, qr/waiting .* seconds for next try/,
      'A permanent rsync failure is neither read as a status code nor retried';
    $cache_log = '';
};

subtest 'Repository download keeps dotfiles like .treeinfo' => sub {
    my $repo_dir = $tempdir->child('repo', 'dotfilesrepo');
    my $from = 'http://example.com/repos/dotfiles/';
    my $downloader_mock = Test::MockModule->new('OpenQA::Downloader');
    $downloader_mock->redefine(which => sub ($cmd) { '/usr/bin/' . $cmd });
    my $utils_mock = Test::MockModule->new('OpenQA::Utils');
    $utils_mock->redefine(
        run_cmd_with_log_return_error => sub ($cmd, %args) {
            my $tmp_dest = $cmd->[-2];
            path($tmp_dest)->make_path->child('.treeinfo')->spurt("[general]\nname=Repo\n");
            return {status => 1, return_code => 0, exit_status => 0, stdout => '', stderr => ''};
        });
    is $downloader->download($from, $repo_dir, {is_repo => 1}), undef, 'Download with only dotfiles succeeds';
    ok -e $repo_dir->child('.treeinfo'), 'Dotfile preserved in repo directory';
    $cache_log = '';
};

subtest 'Download log has URL credentials redacted' => sub {
    my $target = $tempdir->child('credentials.qcow');
    my $from = 'https://user:s3cret@127.0.0.1:0/asset/credentials.rpm';
    like $downloader->download($from, $target), qr/Connection refused/, 'download fails as expected';
    like $cache_log,
      qr{Downloading "credentials.qcow" from "https://user:\*\*\*\@127\.0\.0\.1:0/asset/credentials\.rpm"},
      'the download is logged with the password redacted';
    unlike $cache_log, qr/s3cret/, 'the password is not logged';
    $cache_log = '';
};

subtest 'Space check logs have URL credentials redacted' => sub {
    my $credential_host = $host =~ s{://}{://user:s3cret\@}r;
    my $redacted_host = $host =~ s{://}{://user:***\@}r;
    my $asset_url = qq{$credential_host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200\@64bit.qcow2};
    is $downloader->download($asset_url, $to), undef, 'Download with credentials succeeds';
    unlike $cache_log, qr/s3cret/, 'download log redacts the URL password';
    $cache_log = '';
    is $downloader->download($asset_url, $to, {etag => 'andi $a3, $t1, 41399'}), undef, 'Unchanged asset succeeds';
    like $cache_log, qr{Skipping space check for "\Q$redacted_host\E[^"]*": asset unchanged},
      'unchanged space check logs the redacted URL';
    unlike $cache_log, qr/s3cret/, 'unchanged space check log redacts the URL password';
    $cache_log = '';

    my $no_head_url = qq{$credential_host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200_no_head\@64bit.qcow2};
    is $downloader->download($no_head_url, $to), undef, 'Download without HEAD succeeds';
    like $cache_log, qr{Skipping space check for "\Q$redacted_host\E[^"]*": HEAD request failed},
      'failed HEAD space check logs the redacted URL';
    unlike $cache_log, qr/s3cret/, 'failed HEAD space check log redacts the URL password';
    $cache_log = '';

    my $no_length_url
      = qq{$credential_host/tests/922756/asset/hdd/sle-12-SP3-x86_64-0368-200_no_content_length\@64bit.qcow2};
    is $downloader->download($no_length_url, $to), undef, 'Download without Content-Length succeeds';
    like $cache_log, qr{Skipping space check for "\Q$redacted_host\E[^"]*": no Content-Length announced},
      'missing Content-Length space check logs the redacted URL';
    unlike $cache_log, qr/s3cret/, 'missing Content-Length space check log redacts the URL password';
    $cache_log = '';
    unlink $to;

    my $mock = Test::MockModule->new('OpenQA::Downloader');
    $mock->redefine(check_df => sub { die "Unable to determine storage usage of '$_[0]'\n" });
    is $downloader->download($asset_url, $to), undef, 'Download proceeds when storage usage is unknown';
    like $cache_log,
      qr{Skipping space check for "\Q$redacted_host\E[^"]*": Unable to determine storage usage},
      'storage usage space check logs the redacted URL';
    unlike $cache_log, qr/s3cret/, 'storage usage space check log redacts the URL password';
    unlink $to;
};

stop_server;

done_testing();
