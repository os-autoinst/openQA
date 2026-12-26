#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::MockModule;

my $mock_log;

BEGIN {
    $mock_log = Test::MockModule->new('OpenQA::Log');
    $mock_log->redefine('log_warning', sub { });
}

use OpenQA::Needles::Validation qw(validate_needle_name load_needle_validation_config);
use Mojo::File qw(tempdir);

subtest 'validate_needle_name with timestamp rule' => sub {
    my $rules = ['timestamp'];

    is_deeply validate_needle_name('needle-20260813', {}, $rules), [], 'Accept valid YYYYMMDD suffix';
    is_deeply validate_needle_name('needle-20260813_1', {}, $rules), [], 'Accept valid YYYYMMDD_n suffix';
    is_deeply validate_needle_name('needle-20260813-1', {}, $rules), [], 'Accept valid YYYYMMDD-n suffix';
    is_deeply validate_needle_name('needle-20130000', {}, $rules), [], 'Accept valid boundary timestamp 20130000';

    my $errs1 = validate_needle_name('needle-20121231', {}, $rules);
    is scalar(@$errs1), 1, 'Reject year before 2013';
    like $errs1->[0], qr/missing or invalid timestamp suffix/, 'Error message warns about year boundary';

    my $errs2 = validate_needle_name('needle-20260813-sle12', {}, $rules);
    is scalar(@$errs2), 1, 'Reject suffix with non-numeric trailing OS version';
    like $errs2->[0], qr/missing or invalid timestamp suffix/, 'Error message warns about trailing text';

    is_deeply validate_needle_name('needle', {}, $rules),
      [
"Needle 'needle' has missing or invalid timestamp suffix (valid suffixes: -YYYYMMDD or -YYYYMMDD_n with n=0…99) at the end!"
      ],
      'Reject needle name with no suffix';

    is_deeply validate_needle_name('needle-abcdefgh', {}, $rules),
      [
"Needle 'needle-abcdefgh' has missing or invalid timestamp suffix (valid suffixes: -YYYYMMDD or -YYYYMMDD_n with n=0…99) at the end!"
      ],
      'Reject non-numeric suffix';

    is_deeply validate_needle_name('needle-20260813_100', {}, $rules), [],
      'Accept larger indexes matching python test.py behavior';
};

subtest 'validate_needle_name with name_whitespace rule' => sub {
    my $rules = ['name_whitespace'];

    is_deeply validate_needle_name('needle-20260813', {}, $rules), [], 'Accept a name without surrounding whitespace';
    is_deeply validate_needle_name('needle with spaces-20260813', {}, $rules), [], 'Accept interior whitespace';

    is_deeply validate_needle_name('grub-menu-sles16-highlighted-systemd-20261211 ', {}, $rules),
      ["Needle 'grub-menu-sles16-highlighted-systemd-20261211 ' has leading or trailing whitespace!"],
      'Reject the needle name from #211626 with its trailing space';

    is scalar(@{validate_needle_name(' needle-20260813', {}, $rules)}), 1, 'Reject a leading space';
};

subtest 'validate_needle_name with workaround_bugref rule' => sub {
    my $rules = ['workaround_bugref'];

    is_deeply validate_needle_name('needle', {}, $rules), [], 'Always pass when no properties exist';
    is_deeply validate_needle_name('needle', {properties => []}, $rules), [],
      'Always pass when properties array is empty';
    is_deeply validate_needle_name('needle', {properties => ['some_tag']}, $rules), [],
      'Always pass when workpiece is not tagged workaround';

    my $errs = validate_needle_name('needle-20260813', {properties => ['workaround']}, $rules);
    is scalar(@$errs), 1, 'Reject workaround needle without bugref in name';
    like $errs->[0], qr/includes a workaround tag but has no bug-ID/, 'Error message mentions missing bug-ID';

    is_deeply validate_needle_name('needle-poo12345-20260813', {properties => ['workaround']}, $rules), [],
      'Accept workaround needle with poo bugref';
    is_deeply validate_needle_name('needle-bsc#12345-20260813', {properties => ['workaround']}, $rules), [],
      'Accept workaround needle with bsc bugref';
    is_deeply validate_needle_name('needle-jsc#SLE-12345-20260813', {properties => ['workaround']}, $rules), [],
      'Accept workaround needle with jsc bugref';

    for my $name (
        qw(needle-kdelibs-20260813 needle-bootstrap-20260813 needle-xfdo-20260813 needle-pooabc-20260813
        needle-kde5crash-20260813 needle-kde55crash-20260813)
      )
    {
        my $false_positive = validate_needle_name($name, {properties => ['workaround']}, $rules);
        is scalar(@$false_positive), 1, "Reject $name, tracker marker only appears inside a word";
    }

    is scalar(@{validate_needle_name('needle-bsc#1234567retry-20260813', {properties => ['workaround']}, $rules)}), 1,
      'Reject a bugref whose digits only match when backtracked';

    is_deeply validate_needle_name('needle-boo#1160707_retry-20260813', {properties => ['workaround']}, $rules),
      [], 'Accept a bugref that a separator follows';

    is_deeply validate_needle_name('needle-20260813', {properties => 'workaround'}, $rules),
      ["Needle 'needle-20260813' includes a workaround tag but has no bug-ID in filename!"],
      'Fallback to scalar property check and reject missing bugref';
    is_deeply validate_needle_name('needle-bsc123-20260813', {properties => 'workaround'}, $rules), [],
      'Fallback to scalar property check and accept valid bugref';
};

subtest 'validate_needle_name with property objects as submitted by the needle editor' => sub {
    my $rules = ['workaround_bugref'];

    is_deeply validate_needle_name('needle-20260813', {properties => [{name => 'workaround'}]}, $rules),
      ["Needle 'needle-20260813' includes a workaround tag but has no bug-ID in filename!"],
      'Reject workaround property object without bugref in name';
    is_deeply validate_needle_name('needle-20260813', {properties => [{name => 'workaround', value => 'reason'}]},
        $rules),
      ["Needle 'needle-20260813' includes a workaround tag but has no bug-ID in filename!"],
      'Reject workaround property object carrying a description';
    is_deeply validate_needle_name('needle-poo12345-20260813', {properties => [{name => 'workaround'}]}, $rules), [],
      'Accept workaround property object with bugref in name';
    is_deeply validate_needle_name('needle-20260813', {properties => [{name => 'other'}, {name => 'workaround'}]},
        $rules),
      ["Needle 'needle-20260813' includes a workaround tag but has no bug-ID in filename!"],
      'Reject workaround property object among other properties';
    is_deeply validate_needle_name('needle-20260813', {properties => [{value => 'workaround'}]}, $rules), [],
      'Ignore property object without name';
};

subtest 'validate_needle_name with single_click_area rule' => sub {
    my $rules = ['single_click_area'];

    is_deeply validate_needle_name('needle', {}, $rules), [], 'Pass when area key is missing';
    is_deeply validate_needle_name('needle', {area => []}, $rules), [], 'Pass when area list is empty';
    is_deeply validate_needle_name('needle', {area => [{type => 'match'}]}, $rules), [],
      'Pass when containing only match areas';
    is_deeply validate_needle_name('needle', {area => [{type => 'click'}, {type => 'match'}]}, $rules), [],
      'Pass when containing exactly one click area';

    my $errs = validate_needle_name('needle', {area => [{type => 'click'}, {type => 'click'}]}, $rules);
    is scalar(@$errs), 1, 'Reject when containing multiple click areas';
    like $errs->[0], qr/has 2 areas with type=click/, 'Error message reports number of click areas found';
};

subtest 'validate_needle_name with input it must not die on' => sub {
    my $rules = ['timestamp', 'name_whitespace', 'workaround_bugref', 'single_click_area'];

    is_deeply validate_needle_name('needle-20260813', [], $rules), [],
      'Skip all rules for a JSON payload that is no object';
    is_deeply validate_needle_name('needle-20260813', 'not json', $rules), [],
      'Skip all rules for a JSON payload that is no reference';
    is_deeply validate_needle_name(undef, {}, $rules), [], 'Skip all rules for an undefined needle name';
    is_deeply validate_needle_name('needle-20260813', {}, 'timestamp'), [], 'Skip all rules for rules that are no list';
    is_deeply validate_needle_name('needle-20260813', {}, ['unknown_rule']), [],
      'Skip rules the instance does not support';
};

subtest 'load_needle_validation_config from repo' => sub {
    my $instance_dir = tempdir()->make_path;
    my $instance_file = $instance_dir->child('instance-validation.yaml');
    $instance_file->spew("validation: disabled\nvalidation_rules:\n  - timestamp\n");
    my $instance_config = {validation_config => $instance_file->to_string};

    is_deeply load_needle_validation_config(undef, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Fallback to instance defaults when needledir is undefined';

    is_deeply load_needle_validation_config('/nonexistent', $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Fallback to instance defaults when needledir does not exist';

    my $tempdir = tempdir();
    is_deeply load_needle_validation_config($tempdir->to_string, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Fallback to instance defaults when no configuration file is present in needledir';

    my $yaml_content = <<'YAML';
validation: block
validation_rules:
  - workaround_bugref
  - single_click_area
YAML
    my $config_file = $tempdir->child('.openqa-needle-validation.yaml');
    $config_file->spew($yaml_content);

    is_deeply load_needle_validation_config($tempdir->to_string, $instance_config),
      {validation => 'block', validation_rules => ['workaround_bugref', 'single_click_area']},
      'Successfully load validation config with array rules from repo file';

    my $yaml_content2 = <<'YAML';
validation: warn
validation_rules: timestamp,single_click_area
YAML
    $config_file->spew($yaml_content2);

    is_deeply load_needle_validation_config($tempdir->to_string, $instance_config),
      {validation => 'warn', validation_rules => ['timestamp', 'single_click_area']},
      'Successfully load validation config with comma-separated string rules from repo file';

    my $yaml_content_bad = "validation: :\n  invalid yaml";
    $config_file->spew($yaml_content_bad);

    is_deeply load_needle_validation_config($tempdir->to_string, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Gracefully fallback to instance defaults when repo configuration file has malformed YAML';

    $config_file->spew("validation_rules:\n  - timestamp\n  - \n");
    is_deeply load_needle_validation_config($tempdir->to_string, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Drop empty entries from the rule list of the repo configuration file';
};

subtest 'load_needle_validation_config from the instance YAML file' => sub {
    my $defaults = ['timestamp', 'name_whitespace', 'workaround_bugref', 'single_click_area'];
    is_deeply load_needle_validation_config('/nonexistent', {}),
      {validation => 'disabled', validation_rules => $defaults},
      'Fall back to disabled and the default rules without a configured file';

    is_deeply load_needle_validation_config('/nonexistent', {validation_config => '/nonexistent.yaml'}),
      {validation => 'disabled', validation_rules => $defaults},
      'Fall back when the configured file does not exist';

    my $dir = tempdir()->make_path;
    my $file = $dir->child('validation.yaml');
    $file->spew("validation: warn\nvalidation_rules: [timestamp, bogus]\n");
    is_deeply load_needle_validation_config('/nonexistent', {validation_config => $file->to_string}),
      {validation => 'warn', validation_rules => ['timestamp']},
      'Load the mode and drop unknown rules';

    $file->spew("validation: Block\n");
    is_deeply load_needle_validation_config('/nonexistent', {validation_config => $file->to_string}),
      {validation => 'disabled', validation_rules => $defaults},
      'Fall back to disabled for a mode with wrong case';

    $file->spew("validation: [broken\n");
    is_deeply load_needle_validation_config('/nonexistent', {validation_config => $file->to_string}),
      {validation => 'disabled', validation_rules => $defaults},
      'Fall back on malformed YAML';

    $file->spew("validation: block\nvalidation_rules: [timestamp]\n");
    local $ENV{OPENQA_CONFIG} = $dir->to_string;
    is_deeply load_needle_validation_config('/nonexistent', {validation_config => 'validation.yaml'}),
      {validation => 'block', validation_rules => ['timestamp']},
      'Resolve a relative path against the configuration directory';
};

subtest 'load_needle_validation_config only reads the configuration of its own repository' => sub {
    my $instance_dir = tempdir()->make_path;
    my $instance_file = $instance_dir->child('instance-validation.yaml');
    $instance_file->spew("validation: disabled\nvalidation_rules:\n  - timestamp\n");
    my $instance_config = {validation_config => $instance_file->to_string};

    my $parent = tempdir();
    my $needledir = $parent->child('opensuse')->make_path;
    my $sibling = $parent->child('opensuse-evil')->make_path;
    $sibling->child('config.yaml')->spew("validation: block\nvalidation_rules:\n  - timestamp\n");
    symlink $sibling->child('config.yaml')->to_string, $needledir->child('.openqa-needle-validation.yaml')->to_string
      or BAIL_OUT("failed to link repo configuration: $!");

    is_deeply load_needle_validation_config($needledir->to_string, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Ignore a linked configuration escaping into a directory whose name extends the needle directory';

    unlink $needledir->child('.openqa-needle-validation.yaml');
    my $outside = tempdir();
    $outside->child('config.yaml')->spew("validation: block\nvalidation_rules:\n  - timestamp\n");
    symlink $outside->child('config.yaml')->to_string, $needledir->child('.openqa-needle-validation.yaml')->to_string
      or BAIL_OUT("failed to link repo configuration: $!");
    is_deeply load_needle_validation_config($needledir->to_string, $instance_config),
      {validation => 'disabled', validation_rules => ['timestamp']},
      'Ignore a linked configuration pointing outside the needle directory';
};

done_testing;
