# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::JobSettings::Lifecycle;

use Mojo::Base -strict, -signatures;
use Feature::Compat::Try;
use OpenQA::Log qw(log_warning);

use Exporter 'import';

our @EXPORT_OK = qw(
  parse_lifecycle_rules
  check_setting
  check_settings
  format_matches
  add_warnings
  apply_test_suffix
  validate_settings_for_submission
  apply_lifecycle_prio
  change_prio_returning_sign
  lifecycle_matches
  worst_level
  worst_matches_by_key
  level_styles
);

use constant LEVEL_STYLES => {
    error => {badge => 'bg-danger', alert => 'alert-danger'},
    warning => {badge => 'bg-warning text-dark', alert => 'alert-warning'},
    info => {badge => 'bg-info text-dark', alert => 'alert-info'},
};
use constant LEVEL_ORDER => [qw(info warning error)];
use constant LEVEL_RANK => {map { LEVEL_ORDER->[$_] => $_ + 1 } 0 .. $#{+LEVEL_ORDER}};
use constant ALLOWED_LEVELS => {map { $_ => 1 } @{+LEVEL_ORDER}};

sub _parse_rule ($rule_id, $rule_str) {
    my @parts = split /(?<!\\):/, $rule_str, 4;
    if (@parts < 4 || grep { $_ eq '' } @parts[0 .. 2]) {
        log_warning("Invalid lifecycle rule format for '$rule_id': '$rule_str'");
        return ();
    }

    my ($key, $pattern, $level, $remaining) = @parts;
    if ($key =~ /^\+/) {
        log_warning("Lifecycle rule key '$key' must not carry the '+' override prefix for '$rule_id'");
        return ();
    }
    if (!ALLOWED_LEVELS->{$level}) {
        log_warning("Invalid lifecycle rule level '$level' for '$rule_id': '$rule_str'");
        return ();
    }

    my ($op, $regex_str) = $pattern =~ /^(!~|=~)(.*)$/ ? ($1, $2) : ('=~', $pattern);
    $regex_str =~ s/\\:/:/g;
    my $compiled_regex;
    try { $compiled_regex = qr/$regex_str/ }
    catch ($e) {
        log_warning("Invalid lifecycle rule regex for '$rule_id': '$rule_str'");
        return ();
    }

    my ($prio, $explanation) = $remaining =~ /^([+-]?\d+):(.*)$/ ? (0 + $1, $2) : (undef, $remaining);
    return {
        id => $rule_id,
        key => $key,
        op => $op,
        regex => $compiled_regex,
        regex_str => $regex_str,
        level => $level,
        prio => $prio,
        explanation => $explanation,
    };
}

sub parse_lifecycle_rules ($config) {
    my $cached = $config->{misc_limits}->{job_settings_lifecycle_rules};
    return $cached if defined $cached;

    my $rules_hash = $config->{job_settings_lifecycle};
    my @parsed_rules = map { _parse_rule($_, $rules_hash->{$_}) } sort keys %$rules_hash;
    return $config->{misc_limits}->{job_settings_lifecycle_rules} = \@parsed_rules;
}

sub check_setting ($key, $value, $rules) {
    my $val_str = $value // '';
    # a '+' prefix makes a setting override the global test settings, so the rule
    # has to match the key in the form the scheduled job carries it
    (my $rule_key = $key) =~ s/^\+//;
    return map {
        ($_->{op} eq '=~' ? ($val_str =~ $_->{regex}) : ($val_str !~ $_->{regex}))
          ? {
            key => $key,
            value => $value,
            level => $_->{level},
            explanation => $_->{explanation},
            prio_adjustment => $_->{prio},
          }
          : ()
    } grep { $_->{key} eq $rule_key } @$rules;
}

sub check_settings ($settings, $rules) {
    return map { check_setting($_, $settings->{$_}, $rules) } sort keys %$settings;
}

sub format_matches ($matches) {
    return map {
        sprintf "Setting '%s' with value '%s' %s: %s", $_->{key}, $_->{value} // '',
          $_->{level} eq 'error' ? 'is rejected by a lifecycle rule' : 'has a lifecycle notice', $_->{explanation}
    } @$matches;
}

sub add_warnings ($matches, $warnings) {
    return unless $matches && @$matches && $warnings;
    my %seen = map { $_ => 1 } @$warnings;
    push @$warnings, grep { !$seen{$_}++ } format_matches([grep { $_->{level} ne 'error' } @$matches]);
}

sub apply_test_suffix ($settings, $test_suffix) {
    $settings->{TEST} .= $test_suffix if defined $test_suffix;
}

sub validate_settings_for_submission ($settings, $config) {
    my @errors = grep { $_->{level} eq 'error' } check_settings($settings, parse_lifecycle_rules($config));
    return undef unless @errors;
    return join "\n", format_matches(\@errors);
}

sub change_prio_returning_sign ($new_job_args, $adjustment) {
    $new_job_args->{priority} += $adjustment;
    return $adjustment >= 0 ? '+' : '';
}

sub apply_lifecycle_prio ($settings, $new_job_args, $throttling_info, $rules) {
    for my $match (check_settings($settings, $rules)) {
        my $adj = $match->{prio_adjustment};
        next unless defined $adj;
        my $sign = change_prio_returning_sign($new_job_args, $adj);
        push @$throttling_info, sprintf '%s [%s%s: value %s]', $match->{key}, $sign, $adj, $match->{value} // '';
    }
}

sub lifecycle_matches ($config, $settings) {
    return check_settings($settings, parse_lifecycle_rules($config));
}

sub level_styles ($level) { LEVEL_STYLES->{$level} }

sub _level_rank ($level) { LEVEL_RANK->{$level} // 0 }

sub worst_level ($matches) {
    my ($worst, $worst_rank);
    for my $match (@$matches) {
        my $rank = _level_rank($match->{level}) or next;
        ($worst, $worst_rank) = ($match->{level}, $rank) if !$worst_rank || $rank > $worst_rank;
    }
    return $worst;
}

sub worst_matches_by_key ($matches) {
    my %by_key;
    for my $match (@$matches) {
        my $rank = _level_rank($match->{level}) or next;
        my $key = $match->{key};
        my $current = $by_key{$key};
        $by_key{$key} = $match if !$current || $rank > _level_rank($current->{level});
    }
    return \%by_key;
}

1;
