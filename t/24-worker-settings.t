#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Mojo::Base -signatures;
use OpenQA::Test::TimeLimit '8';
use OpenQA::Constants qw(DEFAULT_WORKER_RETRY_TIME DEFAULT_WORKER_TIMEOUT);
use OpenQA::Worker::Settings;
use OpenQA::Worker::App;
use Test::MockModule;
use Test::Output qw(stderr_like);
use Mojo::Util 'scope_guard';
use Mojo::File qw(path tempdir);

$ENV{OPENQA_CONFIG} = "$FindBin::Bin/data/24-worker-settings";
$ENV{OPENQA_WORKER_TERMINATE_AFTER_JOBS_DONE} = 1;

my $workdir = tempdir("$FindBin::Script-XXXX", TMPDIR => 1);
chdir $workdir;
my $guard = scope_guard sub { chdir $FindBin::Bin };

my $settings = OpenQA::Worker::Settings->new;
my @common_settings = (
    CRITICAL_LOAD_AVG_THRESHOLD => 40,
    GLOBAL => 'setting',
    WORKER_HOSTNAME => '127.0.0.1',
    LOG_LEVEL => 'test',
    LOG_DIR => 'log/dir',
    RETRY_DELAY => 5,
    RETRY_DELAY_IF_WEBUI_BUSY => 60,
    RETRY_MAX_TIME => DEFAULT_WORKER_RETRY_TIME,
    ACCEPT_TIMEOUT => DEFAULT_WORKER_RETRY_TIME,
    WORKER_LOAD_LOW_LIMIT => 4,
    WORKER_LOAD_FACTOR => 0,
    WORKER_LOAD_JITTER => 0,
);

cmp_ok DEFAULT_WORKER_RETRY_TIME, '<', DEFAULT_WORKER_TIMEOUT,
  'default worker retry/acceptance time keeps a margin below the worker timeout';

is_deeply $settings->global_settings, {@common_settings, TERMINATE_AFTER_JOBS_DONE => 1},
  'global settings, spaces trimmed'
  or always_explain $settings->global_settings;

is $settings->file_path, "$FindBin::Bin/data/24-worker-settings/workers.ini", 'file path set';
is_deeply $settings->parse_errors, [], 'no parse errors occurred';

is_deeply $settings->webui_hosts, ['http://localhost:9527', 'https://remotehost'], 'web UI hosts, spaces trimmed'
  or always_explain $settings->webui_hosts;

is_deeply
  $settings->webui_host_specific_settings,
  {
    'http://localhost:9527' => {HOST_SPECIFIC => 'setting (localhost)'},
    'https://remotehost' => {HOST_SPECIFIC => 'specific setting (remotehost)'},
  },
  'web UI host specific settings'
  or always_explain $settings->webui_host_specific_settings;

delete $ENV{OPENQA_WORKER_TERMINATE_AFTER_JOBS_DONE};

subtest 'check for local worker' => sub {
    ok !$settings->is_local_worker, 'not considered local worker due to remotehost and despite localhost:9527';

    $settings->{_local} = undef;
    $settings->webui_hosts->[1] = 'https://[::1]';    # test whether an IPv6 address works
    $settings->webui_hosts->[2] = 'localhost';    # test whether a "URL" without host/authority and only a path works
    ok $settings->is_local_worker, 'considered local with localhost:9527 and remotehost being changed to ::1';
};

subtest 'apply settings to app' => sub {
    my ($setup_log_called, $setup_log_app);
    my $mock = Test::MockModule->new('OpenQA::Worker::Settings');
    $mock->redefine(setup_log => sub ($app, @) { $setup_log_app = $app; $setup_log_called = 1 });
    my $app = OpenQA::Worker::App->new;
    $settings->apply_to_app($app);
    is $app->level, 'test', 'log level applied';
    is $app->log_dir, 'log/dir', 'log dir applied';
    is $setup_log_called, 1, 'setup_log called';
    is $setup_log_app, $app, 'setup_log called with the right application';
};

subtest 'instance-specific and WORKER_CLASS-specific settings' => sub {
    my @expected_settings = (
        {
            @common_settings,
            WORKER_CLASS => 'qemu_i386,qemu_x86_64',
            LIST_KEY => 'set-via-list',    # via section using list specifier
            RANGE_AND_LIST_KEY => 'set-via-range-and-list',    # via combined specifier
        },
        {
            @common_settings,
            WORKER_CLASS => 'special-hardware,qemu_aarch64,worker-class-via-range',
            FOO => 'setting from slot has precedence',
            BAR => 'aarch64-specific-setting',
            RETRY_DELAY => 10,
            RETRY_DELAY_IF_WEBUI_BUSY => 120,
            LIST_KEY => 'set-via-list',    # via section using range specifier
            RANGE_KEY => 'set-via-range',    # via section using range specifier
        },
        {
            @common_settings,
            WORKER_CLASS => 'yet-another-class,worker-class-via-range',
            RANGE_KEY => 'set-via-range',    # via section using range specifier
            RANGE_AND_LIST_KEY => 'set-via-range-and-list',    # via combined specifier
        },
        {
            @common_settings,
            WORKER_CLASS => 'worker-class-via-range',
            RANGE_KEY => 'set-via-range',
            RANGE_AND_LIST_KEY => 'set-via-range-and-list',
        },
        {@common_settings, RANGE_AND_LIST_KEY => 'set-via-range-and-list'},
        {@common_settings, RANGE_AND_LIST_KEY => 'set-via-range-and-list'},
        {@common_settings});
    for my $i (1 .. 7) {
        my $settings = OpenQA::Worker::Settings->new($i);
        is_deeply $settings->global_settings, $expected_settings[$i - 1], "global settings (instance $i)"
          or always_explain $settings->global_settings;
    }
};

subtest 'invalid load settings' => sub {
    $ENV{OPENQA_WORKER_WORKER_LOAD_LOW_LIMIT} = ' ';
    $ENV{OPENQA_WORKER_WORKER_LOAD_FACTOR} = 'high';
    $ENV{OPENQA_WORKER_WORKER_LOAD_JITTER} = -1;
    my $settings;
    stderr_like { $settings = OpenQA::Worker::Settings->new }
    qr/Ignoring invalid value "high" for WORKER_LOAD_FACTOR, using 0.*" " for WORKER_LOAD_LOW_LIMIT, using 4/s,
      'every invalid load setting reported';
    my $global = $settings->global_settings;
    is $global->{WORKER_LOAD_LOW_LIMIT}, 4, 'blank low limit falls back to the default';
    is $global->{WORKER_LOAD_FACTOR}, 0, 'unparsable factor falls back to the default';
    is $global->{WORKER_LOAD_JITTER}, 0, 'negative jitter falls back to the default';
    delete @ENV{
        qw(OPENQA_WORKER_WORKER_LOAD_LOW_LIMIT OPENQA_WORKER_WORKER_LOAD_FACTOR OPENQA_WORKER_WORKER_LOAD_JITTER)};
};

subtest 'settings file with errors' => sub {
    $ENV{OPENQA_CONFIG} = "$FindBin::Bin/data/24-worker-settings-error";
    my $settings = OpenQA::Worker::Settings->new(1);
    is_deeply $settings->parse_errors, ['3: parameter found outside a section'], 'error logged'
      or always_explain $settings->parse_errors;
};

subtest 'settings file not found' => sub {
    my $config_mock = Test::MockModule->new('OpenQA::Config');
    $config_mock->redefine(_config_dirs => [['does not exist']]);
    my $settings = OpenQA::Worker::Settings->new(1);
    ok !$settings->file_path, 'no file path present';
    is_deeply $settings->parse_errors, [], 'no parse errors if file is missing'
      or always_explain $settings->parse_errors;
};

done_testing();
