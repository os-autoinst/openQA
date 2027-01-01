# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use Test::Warnings ':report_warnings';
use Test::Output qw(combined_like combined_unlike stderr_like);
use Test::MockModule;
use Test::MockObject;
use Mojolicious;
use Mojo::Base -signatures;
use Mojo::Log;
use OpenQA::App;
use OpenQA::Config;
use OpenQA::Constants qw(DEFAULT_WORKER_TIMEOUT MAX_TIMER);
use OpenQA::CustomTest qw(config_settings);
use OpenQA::Test::TimeLimit '4';
use OpenQA::Setup;
use OpenQA::JobImpact qw(resolve_factors);
use OpenQA::JobGroupDefaults;
use OpenQA::Task::Job::Limit;
use Mojo::File qw(path tempdir);
use Time::Seconds;
use Storable 'dclone';

my $quiet_log = Mojo::Log->new(level => 'warn');

sub read_config ($app, $msg) {
    $msg //= 'reading config from default';
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    combined_like sub { OpenQA::Setup::read_config($app) }, qr/fallback to default/, $msg;
    return $app->config;
}

subtest 'Test configuration default modes' => sub {
    # test with a completely empty config file to check defaults
    # note: We cannot use no config file at all because then the lookup would fallback to a system configuration.
    my $t_dir = tempdir;
    $t_dir->child('openqa.ini')->touch;
    local $ENV{OPENQA_CONFIG} = $t_dir;

    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));
    $app->mode('test');
    my $config = read_config($app, 'reading config from default with mode test');
    is length($config->{_openid_secret}), 16, 'config has openid_secret';
    is $config->{uploads}->{chunk_write_threshold}, 0, 'chunk upload pacing is disabled by default';
    is $config->{uploads}->{chunk_pause_max}, 5, 'chunk upload pause is capped by default';
    is $config->{uploads}->{chunk_write_max_age}, 300, 'chunk write samples age out by default';
    my $test_config = dclone(OpenQA::Setup::default_config());
    my $scheduler_config = $test_config->{scheduler};
    # apply transformations done in read_config
    $test_config->{global}->{recognized_referers} = [];
    $test_config->{global}->{parallel_children_collapsable_results_sel}
      = ' .status:not(.result_passed):not(.result_softfailed)';
    $test_config->{auth}->{method} = 'Fake';
    $test_config->{minion_task_triggers}->{on_job_done} = [];
    $scheduler_config->{results_min_free_storage_space_percentage} = 0;
    $scheduler_config->{assets_min_free_storage_space_percentage} = 0;
    $scheduler_config->{archive_min_free_storage_space_percentage} = 0;
    for my $l ($test_config->{default_group_limits}, $test_config->{no_group_limits}) {
        $l->{result_storage_duration} = OpenQA::JobGroupDefaults::KEEP_RESULTS_IN_DAYS;
        $l->{important_result_storage_duration} = OpenQA::JobGroupDefaults::KEEP_IMPORTANT_RESULTS_IN_DAYS;
        $l->{job_storage_duration} = OpenQA::JobGroupDefaults::KEEP_JOBS_IN_DAYS;
        $l->{important_job_storage_duration} = OpenQA::JobGroupDefaults::KEEP_IMPORTANT_JOBS_IN_DAYS;
    }
    delete $test_config->{'test_preset example'};
    delete $test_config->{global}->{auto_clone_regex};
    delete $test_config->{global}->{parallel_children_collapsable_results};
    for my $k (keys %$test_config) {
        my $section = $test_config->{$k};
        next unless ref $section eq 'HASH';
        delete $section->{$_} for grep { !defined $section->{$_} } keys %$section;
        delete $test_config->{$k} unless %$section;
    }

    # Test configuration generation with "test" mode
    $test_config->{_openid_secret} = $config->{_openid_secret};
    $test_config->{logging}->{level} = 'debug';
    $test_config->{global}->{service_port_delta} = 2;
    $test_config->{misc_limits}->{prio_throttling_data} = {
        MAX_JOB_TIME => [{scale => '0.007', reference => 0}],
        CASEDIR => [
            {adjustment => 15, operator => '!~', regex => qr/^https?:/, regex_str => '^https?:'},
            {adjustment => 15, operator => '=~', regex => qr/^$/, regex_str => '^$'},
        ]};
    $test_config->{misc_limits}->{prio_group_data}
      = [{property => 'full_name', regex => qr/Development/, increment => 50}];
    $test_config->{misc_limits}->{job_settings_lifecycle_rules} = [];
    $test_config->{job_impact_by_class} = {};
    is ref delete $config->{global}->{auto_clone_regex}, 'Regexp', 'auto_clone_regex parsed as regex';
    ok delete $config->{'test_preset example'}, 'default values for example tests assigned';
    is_deeply $config, $test_config, '"test" configuration';

    # Test configuration generation with "development" mode
    $app = Mojolicious->new(mode => 'development');
    $config = read_config($app, 'reading config from default with mode development');
    $test_config->{_openid_secret} = $config->{_openid_secret};
    $test_config->{global}->{service_port_delta} = 2;
    delete $config->{global}->{auto_clone_regex};
    delete $config->{'test_preset example'};
    is_deeply $config, $test_config, 'right "development" configuration';

    # Test configuration generation with an unknown mode (should fallback to default)
    $app = Mojolicious->new(mode => 'foo_bar');
    $config = read_config($app, 'reading config from default with mode foo_bar');
    $test_config->{_openid_secret} = $config->{_openid_secret};
    $test_config->{auth}->{method} = 'Local';
    $test_config->{global}->{service_port_delta} = 2;
    $scheduler_config->{results_min_free_storage_space_percentage} = 5;
    $scheduler_config->{assets_min_free_storage_space_percentage} = 5;
    $scheduler_config->{archive_min_free_storage_space_percentage} = 5;
    delete $config->{global}->{auto_clone_regex};
    delete $config->{'test_preset example'};
    delete $test_config->{logging};
    is_deeply $config, $test_config, 'right default configuration';
};

subtest 'Custom test section keys' => sub {
    my $t_dir = tempdir;
    $t_dir->child('openqa.ini')->spew(join '', <<~'EOF');
        [custom_test]
        hdd = image.qcow2
        needles_dir = https://example.org/needles.git
        module = tests/console/custom_test
        console = root-console
        qemucpu = host
        schedule = tests/boot/boot_to_desktop
        DESKTOP = textmode
        TEST = ignored
        HDD_2 = /var/lib/openqa/share/factory/hdd/second.qcow2
        EMPTY_SETTING =
        GROUP_ID = 5
        ASSET_1 = ignored.qcow2
        unknown_key = ignored

        [scheduler]
        HOST = ignored
        EOF
    local $ENV{OPENQA_CONFIG} = $t_dir;
    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));
    my $config = OpenQA::Setup::read_config($app);
    my $custom_test = $config->{custom_test};
    is $custom_test->{hdd}, 'image.qcow2', 'hdd read from the section';
    is $custom_test->{needles_dir}, 'https://example.org/needles.git', 'needles_dir read from the section';
    is $custom_test->{module}, 'tests/console/custom_test', 'module read from the section';
    is $custom_test->{console}, 'root-console', 'console read from the section';
    is $custom_test->{qemucpu}, 'host', 'qemucpu read from the section';
    is $custom_test->{DESKTOP}, 'textmode', 'job setting in upper case passed through';
    is $custom_test->{unknown_key}, undef, 'unknown lower case key ignored';
    is $config->{scheduler}->{HOST}, undef, 'job settings outside [custom_test] ignored';
    my $settings = config_settings($custom_test);
    is $settings->{HDD_1}, 'image.qcow2', 'hdd mapped to the asset name';
    is $settings->{HDD_2}, 'second.qcow2', 'upper case asset setting reduced to the name';
    is $settings->{DESKTOP}, 'textmode', 'job setting reaches the job settings';
    is $settings->{CUSTOM_TEST_CONSOLE}, 'root-console', 'console mapped for the module';
    is $settings->{QEMUCPU}, 'host', 'CPU model mapped';
    is $settings->{TEST}, 'custom_test', 'reserved test name not overridden';
    is $settings->{SCHEDULE}, undef, 'reserved schedule not set by config settings';
    is $settings->{EMPTY_SETTING}, undef, 'empty value not passed';
    is $settings->{GROUP_ID}, undef, 'group setting not inherited';
    is $settings->{ASSET_1}, undef, 'module asset not set from config';
};

subtest 'Test configuration override from file' => sub {
    my $t_dir = tempdir;
    local $ENV{OPENQA_CONFIG} = $t_dir;
    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));
    my @data = (
        "[global]\n",
        "suse_mirror=http://blah/\n",
        "recognized_referers = bugzilla.suse.com bugzilla.opensuse.org progress.opensuse.org github.com\n",
        "[audit]\n",
        "blacklist = job_grab job_done\n",
        "[assets/storage_duration]\n",
        "-CURRENT = 40\n",
        "[minion_task_triggers]\n",
        "on_job_done = spam eggs\n",
        "[default_group_limits]\n",
        "result_storage_duration = 0\n",
        "[no_group_limits]\n",
        "result_storage_duration = 731\n",
        "[influxdb]\n",
        "ignored_failed_minion_jobs = foo boo\n"

    );
    $t_dir->child('openqa.ini')->spew(join '', @data);
    combined_like sub { OpenQA::Setup::read_config($app) }, qr/Deprecated.*blacklist/, 'notice about deprecated key';

    ok -e $t_dir->child('openqa.ini');
    ok $app->config->{global}->{suse_mirror} eq 'http://blah/', 'suse mirror';
    ok $app->config->{audit}->{blocklist} eq 'job_grab job_done', 'audit blocklist migrated from deprecated key name';
    is $app->config->{'assets/storage_duration'}->{'-CURRENT'}, 40, 'assets/storage_duration';

    is_deeply
      $app->config->{global}->{recognized_referers},
      [qw(bugzilla.suse.com bugzilla.opensuse.org progress.opensuse.org github.com)],
      'referers parsed correctly';

    is_deeply $app->config->{minion_task_triggers}->{on_job_done},
      [qw(spam eggs)], 'parse minion task triggers correctly';
    is_deeply $app->config->{influxdb}->{ignored_failed_minion_jobs},
      [qw(foo boo)], 'parse ignored_failed_minion_jobs correctly';

    is $app->config->{default_group_limits}->{job_storage_duration}, 0,
      'default job_storage_duration extended to result_storage_duration';
    is $app->config->{no_group_limits}->{job_storage_duration}, 731,
      'default job_storage_duration extended to result_storage_duration (no group)';
};

subtest 'Test deprecated cleanup config keys' => sub {
    my $t_dir = tempdir;
    local $ENV{OPENQA_CONFIG} = $t_dir;
    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));

    my @data = (
        "[misc_limits]\n",
        "results_min_free_disk_space_percentage = 15\n",
        "archive_min_free_disk_space_percentage = 25\n",
        "dry_min_free_disk_space_cleanup = 1\n",
    );
    $t_dir->child('openqa.ini')->spew(join '', @data);

    combined_like sub { OpenQA::Setup::read_config($app) },
qr/Deprecated use of config key '\[misc_limits\]: results_min_free_disk_space_percentage'.*Deprecated use of config key '\[misc_limits\]: archive_min_free_disk_space_percentage'.*Deprecated use of config key '\[misc_limits\]: dry_min_free_disk_space_cleanup'/s,
      'warns for deprecated keys';

    is $app->config->{misc_limits}->{result_cleanup_min_free_percentage}, 15,
      'results_min_free_disk_space_percentage mapped correctly';
    is $app->config->{misc_limits}->{archive_cleanup_min_free_percentage}, 25,
      'archive_min_free_disk_space_percentage mapped correctly';
    is $app->config->{misc_limits}->{cleanup_min_free_dry_run}, 1, 'dry_min_free_disk_space_cleanup mapped correctly';

    # Conflict test
    my $t_dir2 = tempdir;
    local $ENV{OPENQA_CONFIG} = $t_dir2;
    my $app2 = Mojolicious->new(log => $quiet_log);
    my @data2 = (
        "[misc_limits]\n",
        "results_min_free_disk_space_percentage = 15\n",
        "result_cleanup_min_free_percentage = 33\n",
    );
    $t_dir2->child('openqa.ini')->spew(join '', @data2);
    combined_like sub { OpenQA::Setup::read_config($app2) },
qr/Conflict: both 'results_min_free_disk_space_percentage' \(deprecated\) and 'result_cleanup_min_free_percentage' are set/,
      'warns on conflict';
    is $app2->config->{misc_limits}->{result_cleanup_min_free_percentage}, 33, 'preferred the new key value';
};

subtest 'openqa.ini documentation check' => sub {
    my $defaults = OpenQA::Setup::default_config();
    my $ini_path = path($FindBin::Bin)->child('..', 'etc', 'openqa', 'openqa.ini');
    ok -r $ini_path, "can read $ini_path";
    my $content = $ini_path->slurp;

    my %documented;
    my $current_section;
    for (split /\n/, $content) {
        if (/^#?\[([^\]]+)\]/) {
            $current_section = $1;
        }
        elsif ($current_section && /^#?\s*([a-z0-9_]+)\s*=/) {
            $documented{$current_section}->{$1} = 1;
        }
    }

    for my $section (sort keys %$defaults) {
        # skip internal/dynamic sections
        next if $section =~ /^(plugin_links|hooks|test_preset example|assets\/storage_duration|carry_over)$/;
        for my $key (sort keys %{$defaults->{$section}}) {
            # skip deprecated/internal/currently undocumented keys
            next
              if $section eq 'global'
              && $key
              =~ /^(scm|parallel_children_collapsable_results_sel|file_domain|prio_throttling_data|access_control_allow_origin_header|changelog_file|file_subdomain|search_results_limit)$/;
            next if $section eq 'hypnotoad';
            next if $section eq 'job_settings_ui' && $key eq 'default_data_dir';
            next
              if $section eq 'misc_limits'
              && $key
              =~ /^(prio_throttling_data|prio_group_data|mcp_max_result_size|job_settings_lifecycle_rules|results_min_free_disk_space_percentage|archive_min_free_disk_space_percentage|dry_min_free_disk_space_cleanup)$/;
            next if $section eq 'rate_limits' && $key eq 'search';
            next if $section eq 'secrets';
            next if $section eq 'audit' && $key eq 'blacklist';
            ok $documented{$section}->{$key}, "key '$key' in section '[$section]' is documented in openqa.ini";
        }
    }
};

subtest 'trim whitespace characters from both ends of openqa.ini value' => sub {
    my $t_dir = tempdir;
    local $ENV{OPENQA_CONFIG} = $t_dir;
    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));
    my $data = '
        [global]
        appname =  openQA  
        hide_asset_types = repo iso  
        recognized_referers =   bugzilla.suse.com   progress.opensuse.org github.com
    ';
    $t_dir->child('openqa.ini')->spew($data);
    my $global_config = OpenQA::Setup::read_config($app)->{global};
    is $global_config->{appname}, 'openQA', 'appname';
    is $global_config->{hide_asset_types}, 'repo iso', 'hide_asset_types';
    is_deeply $global_config->{recognized_referers},
      [qw(bugzilla.suse.com progress.opensuse.org github.com)],
      'recognized_referers';
};

subtest 'Validation of worker timeout' => sub {
    my $app = Mojolicious->new(config => {global => {worker_timeout => undef}}, log => $quiet_log);
    my $configured_timeout = \$app->config->{global}->{worker_timeout};
    OpenQA::App->set_singleton($app);
    subtest 'too low worker_timeout' => sub {
        $$configured_timeout = MAX_TIMER - 1;
        combined_like { OpenQA::Setup::_validate_worker_timeout($app) } qr/worker_timeout.*invalid/, 'warning logged';
        is $$configured_timeout, DEFAULT_WORKER_TIMEOUT, 'rejected';
    };
    subtest 'minimum worker_timeout' => sub {
        $$configured_timeout = MAX_TIMER;
        OpenQA::Setup::_validate_worker_timeout($app);
        is $$configured_timeout, MAX_TIMER, 'accepted';
    };
    subtest 'invalid worker_timeout' => sub {
        $$configured_timeout = 'invalid';
        combined_like { OpenQA::Setup::_validate_worker_timeout($app) } qr/worker_timeout.*invalid/, 'warning logged';
        is $$configured_timeout, DEFAULT_WORKER_TIMEOUT, 'rejected';
    };
};

subtest 'Validation of immediate_job_priority' => sub {
    my %config = (misc_limits => {immediate_job_priority => undef});
    my $app = Mojolicious->new(config => \%config, log => $quiet_log);
    my $prio = \$app->config->{misc_limits}->{immediate_job_priority};
    OpenQA::Setup::_validate_immediate_job_priority($app);
    is $$prio, undef, 'undefined value remains disabled';
    $$prio = '';
    OpenQA::Setup::_validate_immediate_job_priority($app);
    is $$prio, undef, 'empty string disables immediate priority action';
    $$prio = '5';
    OpenQA::Setup::_validate_immediate_job_priority($app);
    is $$prio, 5, 'numeric value is parsed as integer';
    $$prio = 'invalid';
    combined_like { OpenQA::Setup::_validate_immediate_job_priority($app) } qr/Invalid immediate_job_priority/,
      'warning logged for invalid value';
    is $$prio, undef, 'invalid value disables immediate priority action';
};

subtest 'Validation of worker reservation config' => sub {
    my $defaults = OpenQA::Setup::WORKER_RESERVATION_DURATION_DEFAULTS;
    my %config = (worker_reservation => {%$defaults, comment_required => 1});
    my $app = Mojolicious->new(config => \%config, log => $quiet_log);
    my $reservation = $config{worker_reservation};

    OpenQA::Setup::_validate_worker_reservation_config($app);
    is_deeply $reservation, {%$defaults, comment_required => 1}, 'valid config is left untouched';

    $reservation->{default_duration} = '30m';
    $reservation->{comment_required} = 0;
    OpenQA::Setup::_validate_worker_reservation_config($app);
    is $reservation->{default_duration}, ONE_MINUTE * 30, 'duration with unit suffix is converted to seconds';
    is $reservation->{comment_required}, 0, 'disabled comment requirement is accepted';

    for my $key (sort keys %$defaults) {
        $reservation->{$key} = 'invalid';
        combined_like { OpenQA::Setup::_validate_worker_reservation_config($app) } qr/Invalid.*$key/,
          "warning logged for invalid $key";
        is $reservation->{$key}, $defaults->{$key}, "invalid $key falls back to the default";
    }
    $reservation->{comment_required} = 'yes';
    combined_like { OpenQA::Setup::_validate_worker_reservation_config($app) } qr/Invalid.*comment_required/,
      'warning logged for invalid comment_required';
    is $reservation->{comment_required}, 1, 'invalid comment_required falls back to being required';
};

subtest 'Validation of file_security_policy' => sub {
    my %config;
    my $app = Mojolicious->new(config => \%config, log => $quiet_log);
    for my $value (qw(insecure-browsing download-prompt)) {
        $config{file_security_policy} = $value;
        OpenQA::Setup::_validate_security_policy($app, \%config);
        is $config{file_security_policy}, $value, "$value is valid";
    }
    $config{file_security_policy} = 'wrong';
    combined_like { OpenQA::Setup::_validate_security_policy($app, \%config) } qr/Invalid.*security/, 'warning logged';
    is $config{file_security_policy}, 'download-prompt', 'default to "download-prompt" on invalid value';
    is $config{file_domain}, undef, 'file_domain not populated yet';
    $config{file_security_policy} = 'domain:openqa-foo';
    OpenQA::Setup::_validate_security_policy($app, \%config);
    is $config{file_domain}, 'openqa-foo', 'file_domain populated via "domain:"';
};

subtest 'Validation and parsing of job impact config' => sub {
    my $defaults = OpenQA::Setup::default_config()->{job_impact};
    my %config = (
        job_impact => {%$defaults, slot_power_w => 150},
        job_impact_by_class => {
            qemu_ppc64le => {slot_base_w => 40, cpu_w => 15, slot_power_w => 200},
        },
    );
    my $app = Mojolicious->new(config => \%config, log => $quiet_log);

    OpenQA::Setup::_validate_job_impact_config($app);
    is $config{job_impact}->{slot_power_w}, 150, 'valid numeric slot_power_w is retained';
    is_deeply $config{job_impact_by_class}{qemu_ppc64le},
      {slot_base_w => 40, cpu_w => 15, slot_power_w => 200},
      'valid class job impact config is left untouched';

    my @invalid_cases = (
        {desc => 'non-numeric cpu_w on base', key => 'cpu_w', val => 'invalid', default => 10, target => 'base'},
        {desc => 'negative cpu_w on base', key => 'cpu_w', val => -5, default => 10, target => 'base'},
        {desc => 'non-numeric mem_w on base', key => 'mem_w', val => 'abc', default => 0.392, target => 'base'},
        {desc => 'negative slot_base_w on base', key => 'slot_base_w', val => -1, default => 20, target => 'base'},
        {desc => 'negative pue on base', key => 'pue', val => -2, default => 1.5, target => 'base'},
        {
            desc => 'non-numeric grid_g_per_kwh on base',
            key => 'grid_g_per_kwh',
            val => 'xyz',
            default => 300,
            target => 'base'
        },
        {desc => 'negative eur_per_kwh on base', key => 'eur_per_kwh', val => -0.5, default => 0.20, target => 'base'},
        {
            desc => 'non-numeric hw_eur_per_slot_hour on base',
            key => 'hw_eur_per_slot_hour',
            val => 'foo',
            default => 0.01,
            target => 'base'
        },
        {
            desc => 'negative embodied_g_per_slot_hour on base',
            key => 'embodied_g_per_slot_hour',
            val => -10,
            default => 1,
            target => 'base'
        },
        {
            desc => 'non-numeric default_vcpus on base',
            key => 'default_vcpus',
            val => 'none',
            default => 1,
            target => 'base'
        },
        {
            desc => 'negative default_ram_mb on base',
            key => 'default_ram_mb',
            val => -512,
            default => 1024,
            target => 'base'
        },
        {
            desc => 'non-numeric pue on base',
            key => 'pue',
            val => 'high',
            default => 1.5,
            target => 'base'
        },
        {desc => 'negative model_version on base', key => 'model_version', val => -1, default => 1, target => 'base'},
        {
            desc => 'non-numeric slot_power_w on base',
            key => 'slot_power_w',
            val => 'invalid',
            default => '',
            target => 'base'
        },
        {desc => 'negative slot_power_w on base', key => 'slot_power_w', val => -100, default => '', target => 'base'},
        {desc => 'non-boolean enabled on base', key => 'enabled', val => 'maybe', default => 1, target => 'base'},
        {
            desc => 'out-of-range allow_job_setting_overrides on base',
            key => 'allow_job_setting_overrides',
            val => 2,
            default => 0,
            target => 'base'
        },
        {
            desc => 'non-numeric slot_base_w on class',
            key => 'slot_base_w',
            val => 'bad',
            target => 'class',
            class => 'qemu_ppc64le'
        },
        {
            desc => 'negative slot_power_w on class',
            key => 'slot_power_w',
            val => -1,
            target => 'class',
            class => 'qemu_ppc64le'
        },
        {
            desc => 'non-boolean enabled on class',
            key => 'enabled',
            val => 'invalid',
            target => 'class',
            class => 'qemu_ppc64le'
        },
    );

    for my $case (@invalid_cases) {
        my $target_hash
          = $case->{target} eq 'class'
          ? $config{job_impact_by_class}{$case->{class}}
          : $config{job_impact};
        my $target_label
          = $case->{target} eq 'class'
          ? "job_impact:$case->{class}"
          : 'job_impact';

        $target_hash->{$case->{key}} = $case->{val};
        if ($case->{target} eq 'class') {
            combined_like sub { OpenQA::Setup::_validate_job_impact_config($app) },
              qr/Invalid $target_label $case->{key} specified, ignoring/,
              "warning logged for $case->{desc}";
            ok !exists $target_hash->{$case->{key}}, "invalid class value is dropped for $case->{desc}";
        }
        else {
            combined_like sub { OpenQA::Setup::_validate_job_impact_config($app) },
              qr/Invalid $target_label $case->{key} specified, defaulting to \Q$case->{default}\E/,
              "warning logged for $case->{desc}";
            is $target_hash->{$case->{key}}, $case->{default}, "default value restored for $case->{desc}";
        }
    }

    subtest 'invalid class section value falls back to the global factor' => sub {
        my $t_dir = tempdir;
        local $ENV{OPENQA_CONFIG} = $t_dir;
        my $ini_data = join "\n", '[job_impact]', 'cpu_w = 20', '[job_impact:qemu_ppc64le]', 'cpu_w = abc';
        $t_dir->child('openqa.ini')->spew($ini_data);
        my $test_app = Mojolicious->new(log => $quiet_log);
        my $parsed_cfg;
        combined_like sub { $parsed_cfg = OpenQA::Setup::read_config($test_app) },
          qr/Invalid job_impact:qemu_ppc64le cpu_w specified, ignoring/,
          'warning logged for the invalid class value';
        my $factors = resolve_factors(
            config => $parsed_cfg->{job_impact},
            by_class => $parsed_cfg->{job_impact_by_class},
            worker_class => 'qemu_ppc64le',
        );
        is $factors->{cpu_w}, 20, 'dropped class value does not override the global cpu_w';
        is $factors->{sources}->{cpu_w}, 'ini', 'cpu_w stays sourced from the global section';
    };

    subtest 'parsing job impact class section from ini file' => sub {
        my $t_dir = tempdir;
        local $ENV{OPENQA_CONFIG} = $t_dir;
        my $ini_data = join "\n",
          '[job_impact]',
          'currency = USD',
          'cpu_w = 12',
          '[job_impact:qemu_ppc64le]',
          'slot_base_w = 40',
          'cpu_w = 15',
          'slot_power_w = 200';
        $t_dir->child('openqa.ini')->spew($ini_data);
        my $test_app = Mojolicious->new(log => $quiet_log);
        my $parsed_cfg = OpenQA::Setup::read_config($test_app);
        is $parsed_cfg->{job_impact}->{currency}, 'USD', 'base currency parsed from ini';
        ok !exists $parsed_cfg->{job_impact}->{currency_symbol}, 'currency_symbol is no job_impact key';
        is $parsed_cfg->{job_impact}->{cpu_w}, 12, 'base cpu_w parsed from ini';
        is_deeply $parsed_cfg->{job_impact_by_class}->{qemu_ppc64le},
          {slot_base_w => 40, cpu_w => 15, slot_power_w => 200},
          'class section parsed from ini into job_impact_by_class';
    };
};

subtest 'Multiple config files' => sub {
    my $t_dir = tempdir;
    my $openqa_d = $t_dir->child('openqa.ini.d')->make_path;
    local $ENV{OPENQA_CONFIG} = $t_dir;
    OpenQA::App->set_singleton(my $app = Mojolicious->new(log => $quiet_log));
    my $data_main = "[global]\nappname =  openQA main config\nhide_asset_types = repo iso\n";
    my $data_01 = "[global]\nappname =  openQA override 1\nbranding = fedora";
    my $data_02 = "[global]\nappname =  openQA override 2";
    $t_dir->child('openqa.ini')->spew($data_main);
    $openqa_d->child('01-appname-and-scm.ini')->spew($data_01);
    $openqa_d->child('02-appname.ini')->spew($data_02);
    my $global_config = OpenQA::Setup::read_config($app)->{global};
    is $global_config->{appname}, 'openQA override 2', 'appname overridden by config from openqa.ini.d, last one wins';
    is $global_config->{branding}, 'fedora', 'scm set by config from openqa.ini.d, not overriden';
    is $global_config->{hide_asset_types}, 'repo iso', 'types set from main config, not overriden';
};

subtest 'Lookup precedence/hiding' => sub {
    my $t_dir = tempdir;
    my @args = (undef, 'openqa.ini');
    my $config_mock = Test::MockModule->new('OpenQA::Config');
    $config_mock->redefine(_config_dirs => [["$t_dir/override"], ["$t_dir/home"], ["$t_dir/admin", "$t_dir/package"]]);

    my @expected;
    is_deeply lookup_config_files(@args), \@expected, 'no config files found';

    @expected = ("$t_dir/package/openqa.ini", "$t_dir/package/openqa.ini.d/packager-drop-in.ini");
    $t_dir->child('package')->make_path->child('openqa.ini')->touch->sibling('openqa.ini.d')
      ->make_path->child('packager-drop-in.ini')->touch;
    is_deeply lookup_config_files(@args), \@expected, 'found config from package';

    splice @expected, 0, 0, "$t_dir/admin/openqa.ini.d/admin-drop-in.ini";
    $t_dir->child('admin')->make_path->child('openqa.ini.d')->make_path->child('admin-drop-in.ini')->touch;
    is_deeply lookup_config_files(@args), \@expected, 'additional config from admin does not hide config from packager';

    @expected = ("$t_dir/admin/openqa.ini", "$t_dir/admin/openqa.ini.d/admin-drop-in.ini");
    $t_dir->child('admin')->child('openqa.ini')->touch;
    is_deeply lookup_config_files(@args), \@expected, 'main config from admin hides config from packager';

    @expected = ("$t_dir/home/openqa.ini.d/home-drop-in.ini");
    $t_dir->child('home')->child('openqa.ini.d')->make_path->child('home-drop-in.ini')->touch;
    is_deeply lookup_config_files(@args), \@expected, 'drop-in in home hides all other config';

    @expected = ("$t_dir/override/openqa.ini.d/override-drop-in.ini");
    $t_dir->child('override')->child('openqa.ini.d')->make_path->child('override-drop-in.ini')->touch;
    is_deeply lookup_config_files(@args), \@expected, 'drop-in in overridden dir hides all other config';
};

subtest 'Inaccessible config dir' => sub {
    my $t_dir = tempdir;
    my $config_mock = Test::MockModule->new('OpenQA::Config');
    $config_mock->redefine(_config_dirs => [["$t_dir/inaccessible", "$t_dir/valid"]]);

    my $file_mock = Test::MockModule->new('Mojo::File');
    my $orig_list = $file_mock->original('list');
    $file_mock->redefine(
        list => sub ($self, @args) {
            die "fake permission denied\n" if $self =~ m{/inaccessible};
            return $orig_list->($self, @args);
        });

    my @expected = ("$t_dir/valid/openqa.ini");
    $t_dir->child('valid')->make_path->child('openqa.ini')->touch;

    combined_like {
        is_deeply lookup_config_files(undef, 'openqa.ini'), \@expected, 'found config despite inaccessible directory';
    }
    qr/Unable to add config files under ".*inaccessible": fake permission denied/, 'warning logged when not silent';

    combined_unlike {
        is_deeply lookup_config_files(undef, 'openqa.ini', 1), \@expected, 'found config silently';
    }
    qr/Unable to add config files/, 'no warning logged when silent';
};

subtest 'check throttling configuration validation and application' => sub {
    my $app = OpenQA::App->singleton();
    my $config = $app->config;
    my $limits = $config->{misc_limits};
    my $setup_throttling = sub ($params = '', $patterns = '') {
        $limits->{prio_throttling_parameters} = $params;
        $limits->{prio_throttling_patterns} = $patterns;
        $limits->{prio_throttling_data} = OpenQA::Setup::_load_prio_throttling($app, $config);
    };

    subtest 'invalid prio_throttling_parameters' => sub {
        stderr_like { $setup_throttling->('invalid') } qr/Wrong format/, 'warn expected';
        is_deeply $limits->{prio_throttling_data}, {}, 'prio_throttling_data is empty hash for invalid parameters';
    };
    subtest 'no prio_throttling_parameters' => sub {
        $setup_throttling->(undef, undef);
        is_deeply $limits->{prio_throttling_data}, {}, 'prio_throttling_data is empty when no parameters';
    };
    subtest 'empty string' => sub {
        $setup_throttling->();
        is_deeply $limits->{prio_throttling_data}, {}, 'prio_throttling_data is empty for empty string';
    };
    subtest 'valid prio_throttling_parameter with space separators' => sub {
        $setup_throttling->('KEY1ONE:  1.5');
        is_deeply $limits->{prio_throttling_data}, {KEY1ONE => [{scale => 1.5, reference => 0}]},
          'prio_throttling_data parsed correctly';
    };
    subtest 'valid multiple prio_throttling_parameters keys' => sub {
        $setup_throttling->('A:1.04,B:2:3,C:0.04:5');
        is_deeply $limits->{prio_throttling_data},
          {
            A => [{scale => 1.04, reference => 0}],
            B => [{scale => 2, reference => 3}],
            C => [{scale => 0.04, reference => 5}],
          },
          'prio_throttling_data parses multiple correctly';
    };

    subtest 'invalid prio_throttling_patterns' => sub {
        stderr_like { $setup_throttling->('', 'CASEDIR:invalid') }
        qr/Wrong format in openqa.ini 'prio_throttling_patterns'/, 'warn expected';
        is_deeply $limits->{prio_throttling_data}, {}, 'prio_throttling_data is empty for invalid patterns';
    };
    subtest 'valid prio_throttling_patterns' => sub {
        $setup_throttling->('', 'CASEDIR:15:!~^https?:');
        is_deeply $limits->{prio_throttling_data},
          {CASEDIR => [{adjustment => 15, operator => '!~', regex => qr/^https?:/, regex_str => '^https?:'}]},
          'prio_throttling_data parses patterns correctly';
    };
    subtest 'valid multiple prio_throttling_patterns keys with spaces' => sub {
        $setup_throttling->('', 'CASEDIR:15:!~^https?:,  FOO:-10:=~^bar$');
        is_deeply $limits->{prio_throttling_data},
          {
            CASEDIR => [{adjustment => 15, operator => '!~', regex => qr/^https?:/, regex_str => '^https?:'}],
            FOO => [{adjustment => -10, operator => '=~', regex => qr/^bar$/, regex_str => '^bar$'}],
          },
          'prio_throttling_data parses multiple patterns with spaces correctly';
    };
    subtest 'multiple prio_throttling_patterns for one variable; pattern for matching empty variable' => sub {
        $setup_throttling->('', 'CASEDIR:15:!~^https?:,CASEDIR:10:=~^$');
        is_deeply $limits->{prio_throttling_data},
          {
            CASEDIR => [
                {adjustment => 15, operator => '!~', regex => qr/^https?:/, regex_str => '^https?:'},
                {adjustment => 10, operator => '=~', regex => qr/^$/, regex_str => '^$'},
            ],
          },
          'prio_throttling_data parses multiple patterns with spaces correctly';
    };
    subtest 'combining parameters and patterns' => sub {
        $setup_throttling->('MAX_JOB_TIME:0.007', 'CASEDIR:15:!~^https?:');
        is_deeply $limits->{prio_throttling_data},
          {
            MAX_JOB_TIME => [{scale => 0.007, reference => 0}],
            CASEDIR => [{adjustment => 15, operator => '!~', regex => qr/^https?:/, regex_str => '^https?:'}],
          },
          'prio_throttling_data combines parameters and patterns correctly';
    };

    subtest 'prio_group_parameters' => sub {
        subtest 'valid multiple rules' => sub {
            $limits->{prio_group_parameters} = 'name:open:10,name:suse:5';
            is_deeply OpenQA::Setup::_load_prio_group_throttling($app, $config),
              [
                {property => 'name', regex => qr/open/, increment => 10},
                {property => 'name', regex => qr/suse/, increment => 5}
              ],
              'prio_group_data parsed correctly';
        };

        subtest 'invalid rule format' => sub {
            $limits->{prio_group_parameters} = 'invalid';
            stderr_like {
                my $rules = OpenQA::Setup::_load_prio_group_throttling($app, $config);
                is $rules, undef, 'returns undef for invalid';
            }
            qr/Wrong format/, 'warning logged';
        };
    };

    subtest 'parse_worker_class_auto_assignment' => sub {
        my $config = {
            worker_class_auto_assignment => {
                add_worker_class_if_missing =>
                  ['size-.* -> size-large', 'gpu-.* -> gpu-none', 'invalid line', 'bad regex ( -> size-error',]}};

        my $mock_config = Test::MockModule->new('OpenQA::Config');
        my @warnings;
        $mock_config->redefine(log_warning => sub { push @warnings, $_[0] });

        my $rules = OpenQA::Config::parse_worker_class_auto_assignment($config);

        is scalar @$rules, 2, 'parsed 2 valid rules';
        is $rules->[0]{class}, 'size-large', 'first rule class';
        ok 'size-small' =~ $rules->[0]{pattern}, 'first rule pattern matches';

        is $rules->[1]{class}, 'gpu-none', 'second rule class';
        ok 'gpu-anything' =~ $rules->[1]{pattern}, 'second rule pattern matches';

        is scalar @warnings, 2, 'got 2 warnings for invalid lines';
        like $warnings[0], qr/Missing delimiter/, 'warning for missing delimiter';
        like $warnings[1], qr/Invalid regex pattern/, 'warning for invalid regex';

        subtest 'single value' => sub {
            my $config = {worker_class_auto_assignment => {add_worker_class_if_missing => 'size-.* -> size-large'}};
            my $rules = OpenQA::Config::parse_worker_class_auto_assignment($config);
            is scalar @$rules, 1, 'parsed 1 rule from single value';
        };

        subtest 'empty' => sub {
            is_deeply OpenQA::Config::parse_worker_class_auto_assignment({}), [], 'empty config returns empty array';
            is_deeply OpenQA::Config::parse_worker_class_auto_assignment({worker_class_auto_assignment => {}}), [],
              'empty section returns empty array';
        };
    };
};

done_testing();
