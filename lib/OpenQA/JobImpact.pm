# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::JobImpact;
use Mojo::Base -strict, -signatures;

use Exporter 'import';
use Scalar::Util 'looks_like_number';
use OpenQA::Setup;

our @EXPORT_OK = qw(
  resolve_factors
  resources
  power_w
  assess
);

# the impact columns are real, so job settings must not push them out of range
use constant {
    MAX_VCPUS => 512,
    MAX_RAM_MB => 1024 * 1024,
};

sub _is_valid_factor_value ($key, $val) {
    return 0 unless defined $val;
    return 1 if $key eq 'slot_power_w' && $val eq '';
    if ($key eq 'currency') {
        return 1;
    }
    return looks_like_number($val) && $val >= 0;
}

sub _is_same_value ($val, $expected) {
    return $val == $expected if looks_like_number($val) && looks_like_number($expected);
    return $val eq $expected;
}

sub resolve_factors (%args) {
    my $defaults = $args{defaults} // OpenQA::Setup::default_config()->{job_impact};
    my $config = $args{config} // {};
    my $by_class = $args{by_class} // {};
    my $worker_class = $args{worker_class} // '';
    my $job_settings = $args{job_settings} // {};

    my %factors = %$defaults;
    my %sources = map { $_ => 'default' } keys %factors;

    for my $k (keys %$config) {
        my $v = $config->{$k};
        next unless exists $defaults->{$k};
        next if !defined $v;
        next if $v eq '' && $k ne 'slot_power_w';
        next unless _is_valid_factor_value($k, $v);
        next if defined $defaults->{$k} && _is_same_value($v, $defaults->{$k});
        $factors{$k} = $v;
        $sources{$k} = 'ini';
    }

    my @classes = split /\s*,\s*/, $worker_class;
    for my $c (@classes) {
        next unless $c && exists $by_class->{$c} && ref $by_class->{$c} eq 'HASH';
        my $class_factors = $by_class->{$c};
        my $applied = 0;
        for my $k (keys %$class_factors) {
            my $v = $class_factors->{$k};
            next unless exists $defaults->{$k};
            next if !defined $v;
            next if $v eq '' && $k ne 'slot_power_w';
            next unless _is_valid_factor_value($k, $v);
            $factors{$k} = $v;
            $sources{$k} = "ini_class:$c";
            $applied++;
        }
        last if $applied;
    }

    if ($factors{allow_job_setting_overrides}) {
        for my $raw_k (keys %$job_settings) {
            my $v = $job_settings->{$raw_k};
            next unless $raw_k =~ /^job_impact_/i;
            my $k = lc $raw_k;
            $k =~ s/^job_impact_//;
            next if $k eq 'allow_job_setting_overrides';
            next if !defined $v;
            next if $v eq '' && $k ne 'slot_power_w';
            next unless exists $defaults->{$k};
            next unless _is_valid_factor_value($k, $v);
            $factors{$k} = $v;
            $sources{$k} = 'job';
        }
    }

    return {%factors, sources => \%sources};
}

sub _bounded_setting ($value, $fallback, $max) {
    my $setting = (defined $value && looks_like_number($value) && $value > 0) ? $value + 0 : undef;
    return $fallback + 0 unless defined $setting;
    return $setting > $max ? $max : $setting;
}

sub resources ($settings = {}, $factors = {}) {
    $settings //= {};
    $factors //= {};

    my $vcpus = _bounded_setting($settings->{QEMUCPUS}, $factors->{default_vcpus} // 1, MAX_VCPUS);
    my $ram_mb = _bounded_setting($settings->{QEMURAM}, $factors->{default_ram_mb} // 1024, MAX_RAM_MB);

    return {vcpus => $vcpus, ram_gb => $ram_mb / 1024};
}

sub power_w ($resources = {}, $factors = {}) {
    $resources //= {};
    $factors //= {};

    if (   defined $factors->{slot_power_w}
        && looks_like_number($factors->{slot_power_w})
        && $factors->{slot_power_w} >= 0)
    {
        return $factors->{slot_power_w} + 0;
    }

    my $slot_base_w = $factors->{slot_base_w} // 20;
    my $cpu_w = $factors->{cpu_w} // 10;
    my $mem_w = $factors->{mem_w} // 0.392;

    my $vcpus = $resources->{vcpus} // 1;
    my $ram_gb = $resources->{ram_gb} // 1;

    return $slot_base_w + ($vcpus * $cpu_w) + ($ram_gb * $mem_w);
}

sub assess (%args) {
    my $seconds = $args{seconds};
    return undef if !defined $seconds || !looks_like_number($seconds) || $seconds < 0;

    my $factors = $args{factors} // {};
    my $resources = $args{resources} // resources($args{settings} // {}, $factors);

    my $hours = $seconds / 3600;
    my $pue = $factors->{pue} // 1.5;
    my $power = power_w($resources, $factors);
    my $energy_kwh = ($power * $hours * $pue) / 1000;

    my $grid_g_per_kwh = $factors->{grid_g_per_kwh} // 300;
    my $embodied_g_per_slot_hour = $factors->{embodied_g_per_slot_hour} // 1;
    my $carbon_g = ($energy_kwh * $grid_g_per_kwh) + ($embodied_g_per_slot_hour * $hours);

    my $eur_per_kwh = $factors->{eur_per_kwh} // 0.20;
    my $hw_eur_per_slot_hour = $factors->{hw_eur_per_slot_hour} // 0.01;
    my $cost_energy = $energy_kwh * $eur_per_kwh;
    my $cost_hardware = $hw_eur_per_slot_hour * $hours;
    my $cost_total = $cost_energy + $cost_hardware;

    my $model_version = $factors->{model_version} // 1;

    return {
        seconds => $seconds + 0,
        energy_kwh => $energy_kwh,
        carbon_g => $carbon_g,
        cost => {
            energy => $cost_energy,
            hardware => $cost_hardware,
            total => $cost_total,
        },
        model_version => $model_version + 0,
    };
}

1;
