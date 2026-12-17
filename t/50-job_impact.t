# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use utf8;
use Mojo::Base -signatures;

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';
my $builder = Test::More->builder;
binmode $builder->output, ':encoding(UTF-8)';
binmode $builder->failure_output, ':encoding(UTF-8)';
binmode $builder->todo_output, ':encoding(UTF-8)';
use OpenQA::JobImpact qw(
  resolve_factors
  resources
  power_w
  assess
);

subtest 'factor resolution and precedence levels' => sub {
    my $defaults = resolve_factors();
    is $defaults->{cpu_w}, 10, 'default cpu_w is 10';
    is $defaults->{slot_base_w}, 20, 'default slot_base_w is 20';
    is $defaults->{currency}, 'EUR', 'default currency is EUR';
    is $defaults->{allow_job_setting_overrides}, 0, 'default allow_job_setting_overrides is 0';
    is $defaults->{sources}->{cpu_w}, 'default', 'default source for cpu_w is default';
    is $defaults->{sources}->{currency}, 'default', 'default source for currency is default';

    my $ini_override = resolve_factors(config => {cpu_w => 12, currency => 'USD'},);
    is $ini_override->{cpu_w}, 12, 'openqa.ini overrides default cpu_w';
    is $ini_override->{currency}, 'USD', 'openqa.ini overrides default currency';
    is $ini_override->{mem_w}, 0.392, 'unspecified mem_w remains default';
    is $ini_override->{sources}->{cpu_w}, 'ini', 'source for ini-overridden cpu_w is ini';
    is $ini_override->{sources}->{currency}, 'ini', 'source for ini-overridden currency is ini';
    is $ini_override->{sources}->{mem_w}, 'default', 'source for untouched mem_w is default';

    my $full_config_override = resolve_factors(config => {%$defaults, cpu_w => 15},);
    is $full_config_override->{cpu_w}, 15, 'full config hash overrides cpu_w';
    is $full_config_override->{sources}->{cpu_w}, 'ini', 'source for modified key in full config is ini';
    is $full_config_override->{sources}->{mem_w}, 'default', 'source for unchanged key in full config is default';

    my $numeric_default = resolve_factors(config => {%$defaults, cpu_w => 10, currency => 'EUR'});
    is $numeric_default->{sources}->{cpu_w}, 'default', 'numerically equal config value keeps the default source';
    is $numeric_default->{sources}->{currency}, 'default', 'string-equal config value keeps the default source';

    my $class_override = resolve_factors(
        config => {cpu_w => 12, slot_base_w => 25},
        by_class => {
            qemu_ppc64le => {slot_base_w => 40, cpu_w => 15},
            tap => {slot_base_w => 30},
        },
        worker_class => 'qemu_ppc64le,tap',
    );
    is $class_override->{slot_base_w}, 40, 'first matching worker class overrides slot_base_w';
    is $class_override->{cpu_w}, 15, 'first matching worker class overrides cpu_w';
    is $class_override->{sources}->{slot_base_w}, 'ini_class:qemu_ppc64le', 'source is ini_class:qemu_ppc64le';
    is $class_override->{sources}->{cpu_w}, 'ini_class:qemu_ppc64le', 'source is ini_class:qemu_ppc64le';

    my $second_class_match = resolve_factors(
        by_class => {tap => {slot_base_w => 35}},
        worker_class => 'unknown_class, tap',
    );
    is $second_class_match->{slot_base_w}, 35, 'subsequent class in comma list matches when first is absent';
    is $second_class_match->{sources}->{slot_base_w}, 'ini_class:tap', 'source indicates matched class';

    my $unknown_ini_key = resolve_factors(config => {cpu_w => 12, cpu_watts => 15, currency_symbol => '€'});
    is $unknown_ini_key->{cpu_w}, 12, 'known key of the job_impact section still overrides the default';
    ok !exists $unknown_ini_key->{cpu_watts}, 'unknown job_impact key is dropped from the factors';
    ok !exists $unknown_ini_key->{sources}->{cpu_watts}, 'unknown job_impact key is not recorded as a source';
    ok !exists $unknown_ini_key->{currency_symbol}, 'currency_symbol is dropped as no formatter reads it';

    my $unknown_class_key = resolve_factors(
        by_class => {tap => {slot_base_w => 35, cpu_watts => 15}},
        worker_class => 'tap',
    );
    is $unknown_class_key->{slot_base_w}, 35, 'known key of a class section still overrides the default';
    ok !exists $unknown_class_key->{cpu_watts}, 'key unknown to the defaults is dropped from the factors';
    ok !exists $unknown_class_key->{sources}->{cpu_watts}, 'dropped key is not recorded as an applied source';

    my $job_disallowed = resolve_factors(
        config => {cpu_w => 12, allow_job_setting_overrides => 0},
        job_settings => {
            JOB_IMPACT_CPU_W => 25,
            JOB_IMPACT_ALLOW_JOB_SETTING_OVERRIDES => 1,
        },
    );
    is $job_disallowed->{cpu_w}, 12, 'job settings cannot override factors when anti-gaming default is 0';
    is $job_disallowed->{allow_job_setting_overrides}, 0, 'job settings cannot self-enable overrides';
    is $job_disallowed->{sources}->{cpu_w}, 'ini', 'source remains ini when job override is disallowed';

    my $job_allowed = resolve_factors(
        config => {cpu_w => 12, allow_job_setting_overrides => 1},
        job_settings => {
            JOB_IMPACT_CPU_W => 25,
            JOB_IMPACT_MEM_W => 0.5,
            JOB_IMPACT_ALLOW_JOB_SETTING_OVERRIDES => 0,
            UNKNOWN_SETTING => 123,
            JOB_IMPACT_PUE => -1,
        },
    );
    is $job_allowed->{cpu_w}, 25, 'job settings override factors when allow_job_setting_overrides is 1';
    is $job_allowed->{mem_w}, 0.5, 'job settings override mem_w';
    is $job_allowed->{pue}, 1.5, 'negative numeric override in job settings is ignored';
    is $job_allowed->{sources}->{cpu_w}, 'job', 'source for job override is job';
    is $job_allowed->{sources}->{mem_w}, 'job', 'source for job override is job';
    is $job_allowed->{sources}->{pue}, 'default', 'source for rejected override remains default';

    my $unprefixed = resolve_factors(
        config => {allow_job_setting_overrides => 1},
        job_settings => {PUE => 3, CURRENCY => 'USD', JOB_IMPACT_CPU_W => 25},
    );
    is $unprefixed->{cpu_w}, 25, 'prefixed job setting still overrides the factor';
    is $unprefixed->{pue}, 1.5, 'job setting without the JOB_IMPACT_ prefix is not applied as a factor';
    is $unprefixed->{currency}, 'EUR', 'job setting named like a factor without the prefix is ignored';
    is $unprefixed->{sources}->{pue}, 'default', 'unprefixed job setting is not recorded as a source';
};

subtest 'resources parsing and default fallbacks' => sub {
    my @cases = (
        {
            desc => 'valid QEMUCPUS and QEMURAM in MB converted to GB',
            settings => {QEMUCPUS => 4, QEMURAM => 2048},
            factors => {},
            exp_vcpus => 4,
            exp_ram_gb => 2,
        },
        {
            desc => 'missing settings fall back to factor defaults',
            settings => {},
            factors => {default_vcpus => 2, default_ram_mb => 4096},
            exp_vcpus => 2,
            exp_ram_gb => 4,
        },
        {
            desc => 'non-numeric settings fall back to base defaults',
            settings => {QEMUCPUS => 'four', QEMURAM => 'two_g'},
            factors => {},
            exp_vcpus => 1,
            exp_ram_gb => 1,
        },
        {
            desc => 'negative and zero settings fall back to factor defaults',
            settings => {QEMUCPUS => 0, QEMURAM => -1024},
            factors => {default_vcpus => 1, default_ram_mb => 1024},
            exp_vcpus => 1,
            exp_ram_gb => 1,
        },
        {
            desc => 'no arguments provided falls back safely',
            settings => undef,
            factors => undef,
            exp_vcpus => 1,
            exp_ram_gb => 1,
        },
        {
            desc => 'settings above the resource maximum are capped',
            settings => {QEMUCPUS => 1e9, QEMURAM => 1e45},
            factors => {},
            exp_vcpus => 512,
            exp_ram_gb => 1024,
        },
        {
            desc => 'factor defaults above the maximum are kept as configured',
            settings => {},
            factors => {default_vcpus => 1024, default_ram_mb => 4_194_304},
            exp_vcpus => 1024,
            exp_ram_gb => 4096,
        },
    );

    for my $case (@cases) {
        my $res = resources($case->{settings}, $case->{factors});
        is $res->{vcpus}, $case->{exp_vcpus}, "vcpus correct for $case->{desc}";
        is $res->{ram_gb}, $case->{exp_ram_gb}, "ram_gb correct for $case->{desc}";
    }
};

subtest 'class section without an applicable value does not stop the search' => sub {
    my $factors = resolve_factors(
        config => {},
        by_class => {qemu_empty => {}, qemu_b => {slot_base_w => 60}},
        worker_class => 'qemu_empty,qemu_b',
    );
    is $factors->{slot_base_w}, 60, 'the next class with an applicable value decides';
    is $factors->{sources}->{slot_base_w}, 'ini_class:qemu_b', 'the factor is sourced from that class';
};

subtest 'power wattage calculation' => sub {
    my @cases = (
        {
            desc => 'standard component model with 1 vcpu and 1 gb ram',
            resources => {vcpus => 1, ram_gb => 1},
            factors => {slot_base_w => 20, cpu_w => 10, mem_w => 0.392},
            exp_power => 30.392,
        },
        {
            desc => 'component model with custom 4 vcpus and 8 gb ram',
            resources => {vcpus => 4, ram_gb => 8},
            factors => {slot_base_w => 20, cpu_w => 10, mem_w => 0.392},
            exp_power => 20 + (4 * 10) + (8 * 0.392),
        },
        {
            desc => 'slot_power_w overrides component model formula',
            resources => {vcpus => 8, ram_gb => 32},
            factors => {slot_power_w => 150, slot_base_w => 20, cpu_w => 10, mem_w => 0.392},
            exp_power => 150,
        },
        {
            desc => 'zero slot_power_w uses the configured fixed power',
            resources => {vcpus => 8, ram_gb => 32},
            factors => {slot_power_w => 0, slot_base_w => 20, cpu_w => 10, mem_w => 0.392},
            exp_power => 0,
        },
        {
            desc => 'empty slot_power_w falls back to component model',
            resources => {vcpus => 2, ram_gb => 2},
            factors => {slot_power_w => '', slot_base_w => 20, cpu_w => 10, mem_w => 0.392},
            exp_power => 20 + 20 + 0.784,
        },
        {
            desc => 'no arguments provided falls back to default component power',
            resources => undef,
            factors => undef,
            exp_power => 30.392,
        },
    );

    for my $case (@cases) {
        my $power = power_w($case->{resources}, $case->{factors});
        is sprintf('%.3f', $power), sprintf('%.3f', $case->{exp_power}), "power wattage correct for $case->{desc}";
    }
};

subtest 'impact assessment calculation' => sub {
    my @cases = (
        {
            desc => 'standard 1 hour run with default factors',
            seconds => 3600,
            settings => {QEMUCPUS => 1, QEMURAM => 1024},
            factors => {
                slot_base_w => 20,
                cpu_w => 10,
                mem_w => 0.392,
                pue => 1.5,
                grid_g_per_kwh => 300,
                embodied_g_per_slot_hour => 1,
                eur_per_kwh => 0.20,
                hw_eur_per_slot_hour => 0.01,
                model_version => 1,
            },
            exp_energy => 0.045588,
            exp_carbon => 14.6764,
            exp_cost_energy => 0.0091176,
            exp_cost_hw => 0.01,
            exp_cost_total => 0.0191176,
        },
        {
            desc => 'fixed slot_power_w run for 2 hours',
            seconds => 7200,
            settings => {},
            factors => {
                slot_power_w => 150,
                pue => 1.5,
                grid_g_per_kwh => 300,
                embodied_g_per_slot_hour => 1,
                eur_per_kwh => 0.20,
                hw_eur_per_slot_hour => 0.01,
                model_version => 1,
            },
            exp_energy => 0.45,
            exp_carbon => 137,
            exp_cost_energy => 0.09,
            exp_cost_hw => 0.02,
            exp_cost_total => 0.11,
        },
        {
            desc => 'zero duration returns zero impact values',
            seconds => 0,
            settings => {},
            factors => {},
            exp_energy => 0,
            exp_carbon => 0,
            exp_cost_energy => 0,
            exp_cost_hw => 0,
            exp_cost_total => 0,
        },
    );

    for my $case (@cases) {
        my $res = assess(
            seconds => $case->{seconds},
            settings => $case->{settings},
            factors => $case->{factors},
        );
        is $res->{seconds}, $case->{seconds}, "seconds preserved for $case->{desc}";
        is sprintf('%.6f', $res->{energy_kwh}), sprintf('%.6f', $case->{exp_energy}),
          "energy_kwh within tolerance for $case->{desc}";
        is sprintf('%.4f', $res->{carbon_g}), sprintf('%.4f', $case->{exp_carbon}),
          "carbon_g within tolerance for $case->{desc}";
        is sprintf('%.6f', $res->{cost}->{energy}), sprintf('%.6f', $case->{exp_cost_energy}),
          "energy cost within tolerance for $case->{desc}";
        is sprintf('%.4f', $res->{cost}->{hardware}), sprintf('%.4f', $case->{exp_cost_hw}),
          "hardware cost within tolerance for $case->{desc}";
        is sprintf('%.6f', $res->{cost}->{total}), sprintf('%.6f', $case->{exp_cost_total}),
          "total cost within tolerance for $case->{desc}";
        is $res->{model_version}, 1, "model version recorded for $case->{desc}";
    }

    subtest 'invalid and undef duration rejection' => sub {
        is assess(seconds => undef), undef, 'undef seconds returns undef';
        is assess(seconds => -10), undef, 'negative seconds returns undef';
        is assess(seconds => 'invalid'), undef, 'non-numeric seconds returns undef';
    };
};

done_testing();
