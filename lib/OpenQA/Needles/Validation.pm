# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Needles::Validation;
use Mojo::Base -strict, -signatures;

use Exporter qw(import);
use Cwd qw(realpath);
use File::Basename qw(dirname);
use Mojo::File qw(path);
use Feature::Compat::Try;
use OpenQA::YAML qw(load_yaml);
use OpenQA::Log qw(log_warning);
use OpenQA::Utils qw(BUG_TRACKER_MARKERS);

our @EXPORT_OK = qw(validate_needle_name load_needle_validation_config);

my $DEFAULT_RULES = 'timestamp,name_whitespace,workaround_bugref,single_click_area';

my %SUPPORTED_RULES = (
    timestamp => \&_rule_timestamp,
    name_whitespace => \&_rule_name_whitespace,
    workaround_bugref => \&_rule_workaround_bugref,
    single_click_area => \&_rule_single_click_area,
);

sub _rule_list ($value) {
    my @rules = ref $value eq 'ARRAY' ? @$value : split /\s*,\s*/, ($value // '');
    @rules = grep { defined && length } map { my $rule = $_ // ''; $rule =~ s/^\s+|\s+$//gr } @rules;
    return \@rules;
}

sub load_needle_validation_config ($needledir, $instance_config) {
    my $config = _load_instance_config($instance_config->{validation_config});
    _merge_repo_config($config, $needledir);
    return _finalize_config($config);
}

sub _default_config () {
    return {validation => 'disabled', validation_rules => _rule_list($DEFAULT_RULES)};
}

sub _load_instance_config ($path) {
    return _default_config() unless defined $path && length $path;
    my $instance_config = _load_yaml_file($path);
    return _default_config() unless $instance_config;
    return {
        validation => $instance_config->{validation} // 'disabled',
        validation_rules => _rule_list($instance_config->{validation_rules} // $DEFAULT_RULES),
    };
}

sub _resolve_config_path ($path) {
    return $path if path($path)->is_abs;
    return path($ENV{OPENQA_CONFIG} // '/etc/openqa', $path)->to_string;
}

sub _load_yaml_file ($path) {
    my $real_path = realpath _resolve_config_path($path);
    unless (defined $real_path && -f $real_path) {
        log_warning "Needle validation config '$path' does not exist, continuing without it";
        return undef;
    }
    my $config;
    try { $config = load_yaml 'file', $real_path }
    catch ($e) {
        log_warning "Failed to load needle validation config from $real_path: $e";
        return undef;
    }
    return ref $config eq 'HASH' ? $config : undef;
}

sub _merge_repo_config ($config, $needledir) {
    return unless defined $needledir && -d $needledir;
    my $real_needledir = realpath $needledir;
    return unless defined $real_needledir;
    my $real_yaml_path = realpath "$real_needledir/.openqa-needle-validation.yaml";
    return unless defined $real_yaml_path && -f $real_yaml_path;
    return unless dirname($real_yaml_path) eq $real_needledir;
    my $repo_config;
    try { $repo_config = load_yaml 'file', $real_yaml_path }
    catch ($e) {
        log_warning "Failed to load repo needle validation config from $real_yaml_path: $e";
        return;
    }
    return unless ref $repo_config eq 'HASH';
    $config->{validation} = $repo_config->{validation} if defined $repo_config->{validation};
    $config->{validation_rules} = _rule_list($repo_config->{validation_rules})
      if defined $repo_config->{validation_rules};
}

sub _finalize_config ($config) {
    my $mode = $config->{validation};
    if (!defined $mode || $mode !~ /^(?:disabled|warn|block)$/) {
        my $shown = defined $mode ? $mode : '';
        log_warning "Invalid needle validation mode '$shown', falling back to 'disabled'";
        $config->{validation} = 'disabled';
    }
    my (@rules, @unknown);
    for my $rule (@{$config->{validation_rules}}) {
        if ($SUPPORTED_RULES{$rule}) { push @rules, $rule }
        else { push @unknown, $rule }
    }
    log_warning "Ignoring unknown needle validation rule(s): @unknown" if @unknown;
    $config->{validation_rules} = \@rules;
    return $config;
}

sub validate_needle_name ($needle, $json, $rules) {
    return [] unless defined $needle && ref $json eq 'HASH' && ref $rules eq 'ARRAY';
    my @errors = grep { defined } map {
        my $validator = $SUPPORTED_RULES{$_};
        $validator ? $validator->($needle, $json) : undef
    } @$rules;
    return \@errors;
}

sub _rule_timestamp ($needle, $json) {
    my $tmp = $needle;
    $tmp =~ s/[_-][0-9]{1,2}$//;
    my @parts = split /-/, $tmp;
    my $timestamp = $parts[-1] // '';
    $timestamp =~ s/_.*$//;
    if ($timestamp !~ /^[0-9]+$/ || length($timestamp) < 8 || $timestamp < 20_130_000) {
        return
"Needle '$needle' has missing or invalid timestamp suffix (valid suffixes: -YYYYMMDD or -YYYYMMDD_n with n=0…99) at the end!";
    }
    return undef;
}

sub _rule_name_whitespace ($needle, $json) {
    return undef unless $needle =~ /(?:^\s|\s$)/;
    return "Needle '$needle' has leading or trailing whitespace!";
}

sub _rule_workaround_bugref ($needle, $json) {
    my $properties = $json->{properties} // [];
    my $has_workaround
      = ref $properties eq 'ARRAY'
      ? grep { (ref $_ eq 'HASH' ? $_->{name} // '' : $_) eq 'workaround' } @$properties
      : (!ref $properties && $properties =~ /workaround/);
    if ($has_workaround) {
        my $markers = BUG_TRACKER_MARKERS;
        unless ($needle =~ /(?<![A-Za-z0-9])(?:(?:$markers)#?\d+|jsc#?[A-Z]+-\d+)(?![A-Za-z0-9])/i) {
            return "Needle '$needle' includes a workaround tag but has no bug-ID in filename!";
        }
    }
    return undef;
}

sub _rule_single_click_area ($needle, $json) {
    my $areas = $json->{area} // [];
    if (ref $areas eq 'ARRAY') {
        my $click_count = grep { ($_->{type} // '') eq 'click' } @$areas;
        if ($click_count > 1) {
            return "Needle '$needle' has $click_count areas with type=click while only one is allowed!";
        }
    }
    return undef;
}

1;
