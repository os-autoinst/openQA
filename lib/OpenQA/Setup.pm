# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Setup;
use Mojo::Base -strict, -signatures;

use Mojo::File 'path';
use Mojo::Util 'trim';
use Mojo::Loader 'load_class';
use OpenQA::App;
use OpenQA::Config;
use OpenQA::Log 'log_format_callback';
use OpenQA::Utils qw(:DEFAULT assetdir random_string);
use File::Path 'make_path';
use POSIX 'strftime';
use Time::HiRes 'gettimeofday';
use Time::Seconds;
use Scalar::Util 'looks_like_number';
use List::Util qw(any max);
use OpenQA::Constants qw(DEFAULT_WORKER_TIMEOUT MAX_TIMER TIME_LIMIT_DAYS_MAX);
use OpenQA::JobGroupDefaults;
use OpenQA::Jobs::Constants qw(OK_RESULTS);
use OpenQA::Scheduler::DynamicLimit;
use OpenQA::Task::Job::Limit;
use OpenQA::JobSettings::Lifecycle qw(parse_lifecycle_rules);
use Feature::Compat::Try;

my %CARRY_OVER_DEFAULTS = (lookup_depth => 10, state_changes_limit => 3);
sub carry_over_defaults () { \%CARRY_OVER_DEFAULTS }

# durations in seconds, admin_max_duration 0 means unlimited
use constant WORKER_RESERVATION_DURATION_DEFAULTS =>
  {default_duration => 5 * ONE_HOUR, max_duration => 5 * ONE_DAY, admin_max_duration => 0};

sub _read_config_file ($config, $config_file, $defaults, $mode_defaults) {
    for my $section (sort keys %$defaults) {
        my $section_defaults = $defaults->{$section};
        my @known_keys = sort keys %$section_defaults;
        # if no known_keys defined - just assign every key from the section
        if (!@known_keys && $config_file) {
            for my $k ($config_file->Parameters($section)) {
                $config->{$section}->{$k} //= $config_file->val($section, $k);
            }
        }
        for my $k (@known_keys) {
            my $v
              = $config_file
              ? ($config_file->val($section, $k))
              : ($mode_defaults->{$section}->{$k} // $section_defaults->{$k});
            $config->{$section}->{$k} //= trim $v if defined $v;
        }
        # pass through job settings in upper case, e.g. DESKTOP in [custom_test]
        next unless $config_file && $section eq 'custom_test';
        for my $k (grep { /^[A-Z][A-Z0-9_]*$/ } $config_file->Parameters($section)) {
            $config->{$section}->{$k} //= trim $config_file->val($section, $k);
        }
    }
}

sub _load_config ($app, $defaults, $mode_specific_defaults) {
    my $config_file = parse_config_files(lookup_config_files(config_dir_within_app_home($app->home), 'openqa.ini'));
    my $mode_defaults = $mode_specific_defaults->{$app->mode} // {};
    my $config = $app->config;
    if ($config_file) {
        _read_config_file($config, $config_file, $defaults, $mode_defaults);
        $config->{ini_config} = $config_file;
    }
    # ensure default values are assigned; warn if config files were supplied at all
    _read_config_file($config, undef, $defaults, $mode_defaults);
    $app->log->warn('No configuration files supplied, will fallback to default configuration') unless $config_file;
    return $config;
}

my $N = qr/[+-]?(?:\d+\.?\d*|\.\d+)/;    # floating point number
my $U = qr/([A-Z_][A-Z0-9_]*):($N)(?::($N))?/i;    # Unit format = Param.name: scale: reference(optional)

sub _load_throttling_parameters ($app, $res, $throttling) {
    return undef unless $throttling;
    $throttling =~ s/\s+//g;
    return $app->log->warn("Wrong format in openqa.ini 'prio_throttling_parameters': $throttling")
      unless ($throttling =~ qr/^$U(?:,$U)*$/i);
    for my $item (split /,/, $throttling) {
        next unless $item;
        my ($k, $s, $r) = $item =~ /$U/;
        push @{$res->{$k} //= []}, {scale => $s, reference => $r // 0};
    }
}

sub _load_throttling_patterns ($app, $res, $throttling_patterns) {
    return undef unless $throttling_patterns;
    $throttling_patterns =~ s/^\s+|\s+$//g;
    my $pattern_def = qr/([A-Z_][A-Z0-9_]*):($N):(([=!])~)(.+)/i;
    return $app->log->warn("Wrong format in openqa.ini 'prio_throttling_patterns': $throttling_patterns")
      unless $throttling_patterns =~ qr/^$pattern_def(?:\s*,\s*$pattern_def)*$/i;
    for my $item (split /\s*,\s*/, $throttling_patterns) {
        next unless $item;
        my ($k, $adj, $op, $ignored, $regex_str) = $item =~ qr/^$pattern_def$/i;
        push @{$res->{$k} //= []},
          {adjustment => $adj, operator => $op, regex => qr/$regex_str/, regex_str => $regex_str};
    }
}

sub _load_prio_throttling ($app, $config) {
    my $misc_limits = $config->{misc_limits};
    my %res;
    _load_throttling_parameters($app, \%res, $misc_limits->{prio_throttling_parameters} // '');
    _load_throttling_patterns($app, \%res, $misc_limits->{prio_throttling_patterns} // '');
    return \%res;
}

sub _load_prio_group_throttling ($app, $config) {
    my $throttling = $config->{misc_limits}->{prio_group_parameters} // return undef;
    # format: property:regex:priority_increment
    my $rule_qr = qr/([^:]+):([^:]+):([+-]?\d+)/;
    unless ($throttling =~ /^$rule_qr(?:,$rule_qr)*$/) {
        $app->log->warn("Wrong format in openqa.ini 'prio_group_parameters': $throttling");
        return undef;
    }
    my @rules = map {
        my ($prop, $regex, $inc) = $_ =~ $rule_qr;
        {property => $prop, regex => qr/$regex/, increment => $inc}
    } split /,/, $throttling;
    return \@rules;
}

sub default_config () {
    return {
        global => {
            appname => 'openQA',
            base_url => undef,
            branding => 'openSUSE',
            privacy_policy_url => 'https://github.com/os-autoinst/openQA/blob/master/docs/PrivacyPolicy.md',
            download_domains => undef,
            suse_mirror => undef,
            # deprecated alternate for git_auto_commit below
            scm => undef,
            hsts => 365,
            file_subdomain => undef,
            audit_enabled => 1,
            max_rss_limit => 0,
            profiling_enabled => 0,
            monitoring_enabled => 0,
            mcp_enabled => 'no',
            plugins => undef,
            hide_asset_types => 'repo',
            file_security_policy => 'download-prompt',
            recognized_referers => '',
            changelog_file => '/usr/share/openqa/public/Changelog',
            job_investigate_ignore => '"(JOBTOKEN|NAME)"',
            job_investigate_git_log_limit => 200,
            job_investigate_git_timeout => 20,
            worker_timeout => DEFAULT_WORKER_TIMEOUT,
            auto_duplicate_stale_jobs => 1,
            search_results_limit => 50000,
            auto_clone_regex =>
'^(cache failure: |terminated prematurely: |api failure: Failed to register .* 503|backend died: .*VNC.*(timeout|timed out|refused)|QEMU terminated: Failed to allocate KVM HPT of order 25.* Cannot allocate memory|api failure: 403 response: timestamp mismatch|backend died: Open vSwitch command .* failed:|died: Not enough storage for requested HDDSIZEGB.*)',
            auto_clone_limit => 20,
            force_result_regex => '',
            parallel_children_collapsable_results => join(' ', OK_RESULTS),
            service_port_delta => $ENV{OPENQA_SERVICE_PORT_DELTA} // 2,
            access_control_allow_origin_header => undef,
            api_hmac_time_tolerance => 300,
            frontpage_builds => 3,
            frontpage_time_limit_days => 14,
            scenario_definitions_allowed_hosts => 'github.com raw.githubusercontent.com',
            ignored_job_groups => 'Investigations',
        },
        rate_limits => {
            search => 5,
        },
        auth => {
            method => 'Local',
            require_for_assets => 0,
        },
        'scm git' => {
            git_auto_commit => '',
            update_remote => '',
            update_branch => '',
            do_push => 'no',
            do_cleanup => 'no',
            git_auto_clone => 'yes',
            git_auto_update => 'no',
            git_auto_update_method => 'best-effort',
            checkout_needles_sha => 'no',
            allow_arbitrary_url_fetch => 'no',
            temp_needle_refs_retention => 120,
        },
        scheduler => {
            max_job_scheduled_time => 7,
            dynamic_job_limit_enabled => 0,
            %{OpenQA::Scheduler::DynamicLimit->DEFAULTS},
            results_min_free_storage_space_percentage => 5,
            archive_min_free_storage_space_percentage => 5,
            assets_min_free_storage_space_percentage => 5,
        },
        uploads => {
            chunk_write_threshold => 0,
            chunk_pause_max => 5,
            chunk_write_max_age => 300,
        },
        logging => {
            level => undef,
            file => undef,
            sql_debug => undef,
        },
        openid => {
            provider => 'https://www.opensuse.org/openid/user/',
            httpsonly => 1,
        },
        oauth2 => {
            provider => '',
            key => '',
            secret => '',
            authorize_url => '',
            token_url => '',
            user_url => '',
            token_scope => '',
            token_label => '',
            fullname_from => 'name',
            nickname_from => '',
            email_from => 'email',
            unique_name => '',
            id_from => 'id',
        },
        webui => {
            render_batch_size => 50,
        },
        hypnotoad => {
            listen => ['http://localhost:9526/'],
            proxy => 1,
        },
        audit => {
            # backward-compatible name definition
            blacklist => '',
            blocklist => '',
        },
        'audit/storage_duration' => {
            startup => undef,
            jobgroup => undef,
            jobtemplate => undef,
            table => undef,
            iso => undef,
            user => undef,
            asset => undef,
            needle => undef,
            other => undef,
        },
        plugin_links => {
            operator => {},
            admin => {}
        },
        amqp => {
            reconnect_timeout => 5,
            publish_attempts => 16,
            publish_retry_delay => 1,
            publish_retry_delay_factor => 1.75,
            url => 'amqp://guest:guest@localhost:5672/',
            exchange => 'pubsub',
            topic_prefix => 'suse',
            cacertfile => '',
            certfile => '',
            keyfile => ''
        },
        obs_rsync => {
            home => '',
            retry_interval => 60,
            retry_max_count => 1400,
            queue_limit => 200,
            concurrency => 2,
            project_status_url => '',
            username => '',
            ssh_key_file => ''
        },
        cleanup => {
            concurrent => 0,
        },
        default_group_limits => {
            asset_size_limit => OpenQA::JobGroupDefaults::SIZE_LIMIT_GB,
            log_storage_duration => OpenQA::JobGroupDefaults::KEEP_LOGS_IN_DAYS,
            important_log_storage_duration => OpenQA::JobGroupDefaults::KEEP_IMPORTANT_LOGS_IN_DAYS,
            result_storage_duration => undef,    # set via _set_default_storage_durations
            important_result_storage_duration => undef,    # set via _set_default_storage_durations
            job_storage_duration => undef,    # set via _set_default_storage_durations
            important_job_storage_duration => undef,    # set via _set_default_storage_durations
        },
        no_group_limits => {
            log_storage_duration => OpenQA::JobGroupDefaults::KEEP_LOGS_IN_DAYS,
            important_log_storage_duration => OpenQA::JobGroupDefaults::KEEP_IMPORTANT_LOGS_IN_DAYS,
            result_storage_duration => undef,    # set via _set_default_storage_durations
            important_result_storage_duration => undef,    # set via _set_default_storage_durations
            job_storage_duration => undef,    # set via _set_default_storage_durations
            important_job_storage_duration => undef,    # set via _set_default_storage_durations
        },
        minion_task_triggers => {
            on_job_done => '',
        },
        misc_limits => {
            untracked_assets_storage_duration => 14,
            result_cleanup_max_free_percentage => 100,
            asset_cleanup_max_free_percentage => 100,
            screenshot_cleanup_batch_size => OpenQA::Task::Job::Limit::DEFAULT_SCREENSHOTS_PER_BATCH,
            screenshot_cleanup_batches_per_minion_job => OpenQA::Task::Job::Limit::DEFAULT_BATCHES_PER_MINION_JOB,
            result_cleanup_min_free_percentage => undef,
            archive_cleanup_min_free_percentage => undef,
            cleanup_min_free_dry_run => undef,
            results_min_free_disk_space_percentage => undef,
            archive_min_free_disk_space_percentage => undef,
            dry_min_free_disk_space_cleanup => undef,
            minion_job_max_age => ONE_WEEK,
            generic_default_limit => 1000,
            generic_max_limit => 10000,
            tests_overview_max_jobs => 2000,
            tests_overview_summary_max_groups => 7,
            job_groups_overview_max_jobs => 25000,
            all_tests_default_finished_jobs => 500,
            all_tests_max_finished_jobs => 5000,
            admin_table_default_limit => 10000,
            admin_table_max_limit => 100000,
            list_templates_default_limit => 5000,
            list_templates_max_limit => 20000,
            next_jobs_default_limit => 500,
            next_jobs_max_limit => 10000,
            previous_jobs_default_limit => 500,
            previous_jobs_max_limit => 10000,
            job_settings_max_recent_jobs => 20000,
            assets_default_limit => 100000,
            assets_max_limit => 200000,
            max_online_workers => 1000,
            wait_for_grutask_retries => 6,    # exponential, ~4 minutes
            gru_task_reconcile_grace => 5 * ONE_MINUTE,
            worker_limit_retry_delay => ONE_HOUR / 4,
            mcp_max_result_size => 500000,
            scheduled_product_min_storage_duration => 34,
            create_zip_archive_limit => 2,
            throttle_failing_job_threshold => 2,
            throttle_failing_job_prio_step => 10,
            throttle_failing_job_history_length => 20,
            prio_throttling_parameters => 'MAX_JOB_TIME:0.007',
            prio_throttling_patterns => 'CASEDIR:15:!~^https?:,CASEDIR:15:=~^$',
            prio_throttling_data => undef,
            prio_group_parameters => 'full_name:Development:50',
            prio_group_data => undef,
            job_settings_lifecycle_rules => undef,
            job_group_overview_max_unauth_builds_limit => 400,
            immediate_job_priority => -1,
        },
        archiving => {
            archive_preserved_important_jobs => 0,
            archive_important_jobs_min_free_percentage => 0,
            archive_keep_free_percentage => 5,
            archive_max_duration => 300,
            archive_marker => '.openqa-archive',
            archive_retries => 10,
        },
        worker_reservation => {%{+WORKER_RESERVATION_DURATION_DEFAULTS}, comment_required => 1},
        job_impact => {
            enabled => 1,
            model_version => 1,
            currency => 'EUR',
            slot_power_w => '',
            slot_base_w => 20,
            cpu_w => 10,
            mem_w => 0.392,
            pue => 1.5,
            grid_g_per_kwh => 300,
            eur_per_kwh => 0.20,
            hw_eur_per_slot_hour => 0.01,
            embodied_g_per_slot_hour => 1,
            default_vcpus => 1,
            default_ram_mb => 1024,
            allow_job_setting_overrides => 0,
        },
        job_details_archive => {
            job_details_archive_cache_dir => undef,
            job_details_archive_cache_limit_gb => 5,
            job_details_archive_cache_min_free_percentage => 10,
            job_details_archive_cache_watermark_percentage => 80,
        },
        job_settings_ui => {
            keys_to_render_as_links => '',
            default_data_dir => 'data',
        },
        'assets/storage_duration' => {
            # intentionally left blank for overview
        },
        secrets => {github_token => ''},
        # allow dynamic config keys based on job results
        hooks => {},
        influxdb => {
            ignored_failed_minion_jobs => '',
        },
        carry_over => {%CARRY_OVER_DEFAULTS},
        test_settings => {},
        custom_test => {
            casedir => 'https://github.com/os-autoinst/os-autoinst-distri-example.git',
            needles_dir => '',
            hdd => '',
            module => '',
            console => '',
            qemucpu => '',
            distri => 'example',
            version => '0',
            flavor => 'DVD',
            arch => 'x86_64',
            machine => '64bit',
            build => 'custom',
            test => 'custom_test',
            schedule => 'tests/boot',
        },
        job_settings_lifecycle => {},
        'test_preset example' => {
            title => 'Create example test',
            info => 'Parameters to create an example test have been pre-filled in the following form. '
              . 'You can simply submit the form as-is to test your openQA setup.',
            casedir => 'https://github.com/os-autoinst/os-autoinst-distri-example.git',
            distri => 'example',
            build => 'openqa',
            needles_dir => '%%CASEDIR%%/needles',
            settings => 'PRODUCTDIR=.',
        }};
}

sub read_config ($app) {
    my $defaults = default_config();

    # in development and test mode we use fake auth and log to stderr
    my %devel_and_test_defaults = (
        auth => {method => 'Fake'},
        logging => {file => undef, level => 'debug'},
        # disable results_…_percentage for consistent results despite possibly limited storage in test env
        scheduler => {map { ("${_}_min_free_storage_space_percentage" => 0) } qw(results archive assets)},
    );
    my %mode_defaults = (development => \%devel_and_test_defaults, test => \%devel_and_test_defaults);

    my $config = _load_config($app, $defaults, \%mode_defaults);
    my $global_config = $config->{global};
    $global_config->{recognized_referers} = [split /\s+/, $global_config->{recognized_referers}];
    if (my $regex = $global_config->{auto_clone_regex}) {
        $app->log->warn(
            "Specified auto_clone_regex is invalid: $@Not restarting any jobs reported as incomplete by workers.")
          unless eval { $global_config->{auto_clone_regex} = qr/$regex/ };
    }
    $config->{_openid_secret} = random_string(16);
    $config->{auth}->{method} =~ s/\s//g;
    if ($config->{audit}->{blacklist}) {
        $app->log->warn("Deprecated use of config key '[audit]: blacklist'. Use '[audit]: blocklist' instead");
        $config->{audit}->{blocklist} = delete $config->{audit}->{blacklist};
    }
    my $misc_limits = $config->{misc_limits};
    for my $item (
        [qw(results_min_free_disk_space_percentage result_cleanup_min_free_percentage)],
        [qw(archive_min_free_disk_space_percentage archive_cleanup_min_free_percentage)],
        [qw(dry_min_free_disk_space_cleanup cleanup_min_free_dry_run)])
    {
        my ($old_key, $new_key) = @$item;
        next unless defined(my $old_value = delete $misc_limits->{$old_key});
        if (defined $misc_limits->{$new_key}) {
            $app->log->warn("Conflict: both '$old_key' (deprecated) and '$new_key' are set. Using '$new_key'.");
        }
        else {
            $app->log->warn(
                "Deprecated use of config key '[misc_limits]: $old_key'. Use '[misc_limits]: $new_key' instead");
            $misc_limits->{$new_key} = $old_value;
        }
    }
    my $minion_task_triggers = $config->{minion_task_triggers};
    $minion_task_triggers->{$_} = [split /\s+/, $minion_task_triggers->{$_}] for keys %{$minion_task_triggers};
    if (my $minion_fail_job_blocklist = $config->{influxdb}->{ignored_failed_minion_jobs}) {
        $config->{influxdb}->{ignored_failed_minion_jobs} = [split /\s+/, $minion_fail_job_blocklist];
    }
    $config->{misc_limits}->{prio_throttling_data} = _load_prio_throttling($app, $config);
    $config->{misc_limits}->{prio_group_data} = _load_prio_group_throttling($app, $config);
    $config->{misc_limits}->{job_settings_lifecycle_rules} = parse_lifecycle_rules($config);
    my $results = delete $global_config->{parallel_children_collapsable_results};
    $global_config->{parallel_children_collapsable_results_sel}
      = ' .status' . (join '', map { ":not(.result_$_)" } split /\s+/, $results);
    _validate_worker_reservation_config($app);
    _validate_worker_timeout($app);
    _validate_immediate_job_priority($app);
    _validate_security_policy($app, $global_config);
    _parse_job_impact_by_class($config);
    _validate_job_impact_config($app);
    _set_default_storage_durations($_) for $config->{default_group_limits}, $config->{no_group_limits};
    return $config;
}

my @JOB_IMPACT_FREE_TEXT_KEYS = qw(currency);

sub _validate_job_impact_section ($app, $cfg, $name, $defaults, $drop_invalid = 0) {
    for my $key (sort keys %$defaults) {
        next unless exists $cfg->{$key};
        next if grep { $_ eq $key } @JOB_IMPACT_FREE_TEXT_KEYS;
        my $val = $cfg->{$key};
        my $fallback = $defaults->{$key};
        my $is_valid;
        if ($key eq 'enabled' || $key eq 'allow_job_setting_overrides') {
            $is_valid = defined $val && $val =~ /^[01]$/;
        }
        elsif ($key eq 'slot_power_w') {
            $is_valid = !defined $val || $val eq '' || (looks_like_number($val) && $val >= 0);
            $fallback = '';
        }
        else {
            $is_valid = defined $val && looks_like_number($val) && $val >= 0;
        }
        next if $is_valid;
        # a defaulted class key would override the global section instead of inheriting it
        if ($drop_invalid) {
            $app->log->warn("Invalid $name $key specified, ignoring");
            delete $cfg->{$key};
            next;
        }
        my $shown_fallback = $fallback eq '' ? "''" : $fallback;
        $app->log->warn("Invalid $name $key specified, defaulting to $shown_fallback");
        $cfg->{$key} = $fallback;
    }
}

sub _validate_job_impact_config ($app) {
    my $defaults = default_config()->{job_impact};
    _validate_job_impact_section($app, $app->config->{job_impact}, 'job_impact', $defaults);
    for my $class (sort keys %{$app->config->{job_impact_by_class} // {}}) {
        _validate_job_impact_section($app, $app->config->{job_impact_by_class}{$class},
            "job_impact:$class", $defaults, 1);
    }
}

sub _parse_job_impact_by_class ($config) {
    $config->{job_impact_by_class} = {};
    return unless my $ini = $config->{ini_config};
    for my $section ($ini->Sections) {
        next unless $section =~ /^job_impact:(.+)$/;
        my $class = $1;
        for my $param ($ini->Parameters($section)) {
            my $val = $ini->val($section, $param);
            $config->{job_impact_by_class}{$class}{$param} = trim $val;
        }
    }
}

sub _validate_worker_reservation_config ($app) {
    my $cfg = $app->config->{worker_reservation};
    my $defaults = WORKER_RESERVATION_DURATION_DEFAULTS;
    for my $key (sort keys %$defaults) {
        my $parsed = parse_duration($cfg->{$key});
        $app->log->warn("Invalid worker_reservation $key specified, defaulting to $defaults->{$key} seconds")
          unless defined $parsed;
        $cfg->{$key} = $parsed // $defaults->{$key};
    }
    return undef if ($cfg->{comment_required} // '') =~ /^[01]$/;
    $cfg->{comment_required} = 1;
    $app->log->warn('Invalid worker_reservation comment_required specified, defaulting to 1');
}

sub _validate_worker_timeout ($app) {
    my $global_config = $app->config->{global};
    my $configured_worker_timeout = $global_config->{worker_timeout};
    if (!looks_like_number($configured_worker_timeout) || $configured_worker_timeout < MAX_TIMER) {
        $global_config->{worker_timeout} = DEFAULT_WORKER_TIMEOUT;
        $app->log->warn(
            'The specified worker_timeout is invalid and will be ignored. The timeout must be an integer greater than '
              . MAX_TIMER
              . '.');
    }
}

sub _validate_immediate_job_priority ($app) {
    my $misc_limits = $app->config->{misc_limits};
    my $prio = $misc_limits->{immediate_job_priority};
    return undef unless defined $prio;
    if ($prio eq '') {
        $misc_limits->{immediate_job_priority} = undef;
    }
    elsif (!looks_like_number($prio)) {
        $app->log->warn("Invalid immediate_job_priority '$prio', disabling immediate priority action");
        $misc_limits->{immediate_job_priority} = undef;
    }
    else {
        $misc_limits->{immediate_job_priority} = int $prio;
    }
}

sub _validate_security_policy ($app, $config) {
    if ($config->{file_security_policy} =~ m/^(download-prompt|insecure-browsing|domain:(.+))$/) {
        if (defined(my $domain = $2)) { $config->{file_domain} = $domain }
    }
    else {
        $config->{file_security_policy} = 'download-prompt';
        $app->log->warn('Invalid file_security_policy specified, defaulting to "download-prompt"');
    }
}

sub _max_limit (@limits) {
    # return the maximum limit where zero means infinity and is hence the highest
    return (any { $_ == 0 } @limits) ? 0 : max(@limits);
}

my @DEFAULT_LIMIT_ASSIGNMENTS = (
    ['result', 'log', OpenQA::JobGroupDefaults::KEEP_RESULTS_IN_DAYS],
    ['important_result', 'important_log', OpenQA::JobGroupDefaults::KEEP_IMPORTANT_RESULTS_IN_DAYS],
    ['job', 'result', OpenQA::JobGroupDefaults::KEEP_JOBS_IN_DAYS],
    ['important_job', 'important_result', OpenQA::JobGroupDefaults::KEEP_IMPORTANT_JOBS_IN_DAYS],
);

sub _set_default_storage_durations ($limits) {
    # assign according constant as default but never assign a lower value than the one for the smaller cleanup
    for my $default_limit_assignment (@DEFAULT_LIMIT_ASSIGNMENTS) {
        my ($cleanup, $smaller_cleanup, $default) = @$default_limit_assignment;
        my $duration_key = "${cleanup}_storage_duration";
        my $smaller_cleanup_duration_key = "${smaller_cleanup}_storage_duration";
        $limits->{$duration_key} //= _max_limit($limits->{$smaller_cleanup_duration_key}, $default);
    }
}

# Update config definition from plugin requests
sub update_config ($config, @namespaces) {
    return undef unless my $ini_config = $config->{ini_config};

    # Filter out what plugins are loaded from the used namespaces
    foreach my $plugin (loaded_plugins(@namespaces)) {

        # We take config only if the plugin has the method declared
        next unless ($plugin->can('configuration_fields'));

        # If it is a Mojo::Base class, it requires to be instantiated
        # because the attributes are not populated until creation.
        my $fields
          = $plugin->isa('Mojo::Base')
          ? do { $plugin->new->configuration_fields() }
          : $plugin->configuration_fields();

        # We expect just hashrefs
        next unless (ref($fields) eq 'HASH');

        # Walk the hash with the plugin returns that needs to be fetched
        # by our Ini file parser and fill config from it
        hashwalker $fields => sub ($key, $, $keys) {
            next unless defined(my $v = $ini_config->val(@$keys[0], $key));
            $config->{@$keys[0]}->{$key} = $v;
        };
    }
}

sub prepare_settings_ui_keys ($app) {
    my @link_keys = split /,/, $app->config->{job_settings_ui}->{keys_to_render_as_links};
    $app->config->{settings_ui_links} = {map { $_ => 1 } @link_keys};
}

sub setup_app_defaults ($server) {
    $server->defaults(appname => $server->app->config->{global}->{appname});
    $server->defaults(current_version => detect_current_version($server->app->home));
}

sub setup_template_search_path ($server) { unshift @{$server->renderer->paths}, '/etc/openqa/templates' }

sub setup_plain_exception_handler ($app) {
    $app->routes->any('/*whatever' => {whatever => ''})->to(status => 404, text => 'Not found');
    $app->helper(
        'reply.exception' => sub ($c, $error) {
            my $app = $c->app;
            $error = blessed $error && $error->isa('Mojo::Exception') ? $error : Mojo::Exception->new($error);
            $error = $error->inspect;
            $app->log->error($error);
            $error = 'internal error' if ($app->mode ne 'development');
            $c->render(text => $error, status => 500);
        });
}

sub setup_mojo_tmpdir () {
    unless ($ENV{MOJO_TMPDIR}) {
        $ENV{MOJO_TMPDIR} = assetdir() . '/tmp';
        # Try to create tmpdir if it doesn't exist but don't die if failed to create
        if (!-e $ENV{MOJO_TMPDIR}) {
            try { make_path($ENV{MOJO_TMPDIR}) }
            catch ($e) { print STDERR "Can not create MOJO_TMPDIR : $e\n" }
        }
        delete $ENV{MOJO_TMPDIR} unless -w $ENV{MOJO_TMPDIR};
    }
}

sub load_plugins ($server, $monitoring_root_route = undef, %options) {
    push @{$server->plugins->namespaces}, 'OpenQA::WebAPI::Plugin';
    $server->plugin($_) for qw(Helpers MIMETypes CSRF REST Gru YAML);
    $server->plugin('AuditLog') if $server->config->{global}{audit_enabled};
    $server->plugin('MCP') if $server->config->{global}{mcp_enabled} eq 'read-only';
    # Load arbitrary plugins defined in config: 'plugins' in section
    # '[global]' can be a space-separated list of plugins to load, by
    # module name under OpenQA::WebAPI::Plugin::
    if (defined $server->config->{global}->{plugins} && !$options{no_arbitrary_plugins}) {
        my @plugins = split ' ', $server->config->{global}->{plugins};
        for my $plugin (@plugins) {
            $server->log->info("Loading external plugin $plugin");
            $server->plugin($plugin);
        }
    }
    $server->plugin(NYTProf => {nytprof => {}}) if $server->config->{global}{profiling_enabled};
    $server->plugin(Status => {route => $monitoring_root_route->get('/monitoring')})
      if $monitoring_root_route && $server->config->{global}{monitoring_enabled};
    # load auth module
    my $auth_method = $server->config->{auth}->{method};
    my $auth_module = "OpenQA::WebAPI::Auth::$auth_method";
    if (my $err = load_class $auth_module) {
        $err = 'Module not found' unless ref $err;
        die "Unable to load auth module $auth_module: $err";
    }
    # Optional initialization with access to the app
    if (my $sub = $auth_module->can('auth_setup')) {
        $server->$sub;
    }

    # Read configurations expected by plugins.
    OpenQA::Setup::update_config($server->config, @{$server->plugins->namespaces}, 'OpenQA::WebAPI::Auth');
}

sub set_secure_flag_on_cookies ($c) {
    $c->app->sessions->secure(1) if $c->req->is_secure;
    if (my $days = $c->app->config->{global}->{hsts}) {
        $c->res->headers->header(
            'Strict-Transport-Security' => sprintf 'max-age=%d; includeSubDomains',
            $days * ONE_DAY
        );
    }
}

sub set_secure_flag_on_cookies_of_https_connection ($server) {
    $server->hook(before_dispatch => \&set_secure_flag_on_cookies);
}

sub setup_validator_checks ($server) {
    $server->validator->add_filter(
        seconds_optional => sub ($v, $name, $value) {
            # add seconds if missing so they become optional
            return m/^\d{4}(-\d{2}){2}T\d{2}:\d{2}$/ ? "$value:00" : $value;
        });
    $server->validator->add_check(
        datetime => sub ($validation, $name, $value) {
            try { DateTime::Format::Pg->parse_datetime($value) }
            catch ($e) { return 1 }
            return;
        });
    $server->validator->add_check(
        days => sub ($validation, $name, $value, $min = 0, $max = TIME_LIMIT_DAYS_MAX) {
            return 1 unless defined $value && $value =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
            return 1 if defined $min && $value < $min;
            return 1 if defined $max && $value > $max;
            return undef;
        });
}

# add build_tx time to the header for HMAC time stamp check to avoid large timeouts on uploads
sub add_build_tx_time_header ($app) {
    $app->hook(after_build_tx => sub ($tx, $app) { $tx->req->headers->header('X-Build-Tx-Time' => time) });
}

1;
