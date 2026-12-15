# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::CustomTest;
use Mojo::Base -strict, -signatures;

=head1 NAME

OpenQA::CustomTest - generic test modules and settings for custom test jobs

=cut

=head2 custom_test_settings

    my $settings = custom_test_settings($base_settings, $module, $schedule, \%overrides);

Derive the settings of a custom test job: settings matching the skipped
patterns (publishing, dependency, job group, priority, C<RETRY>), the previous
custom test module asset and previous custom test modules in C<SCHEDULE> are
dropped, C<$module> is appended to the boot modules, C<TEST> gets a
C<:custom_test> suffix and job done hooks are disabled. C<%overrides> are
applied last; an empty value deletes a setting.

=head2 config_settings

Build job settings from the C<[custom_test]> config section: the documented
keys are mapped to their job settings, e.g. C<hdd> becomes the C<HDD_1> asset
name, and any key in upper case is passed through as a job setting, e.g.
C<DESKTOP = textmode>. Settings the feature owns (C<SCHEDULE>, C<TEST>,
C<ASSET_<n>>, group, priority, publishing, dependency and retry settings) are
skipped, and image settings are reduced to their basename like C<hdd>.

=head2 test_module_name

    my $name = test_module_name($code, $language);

Return the content-addressed module name C<custom_test_<12 hex>.<ext>> for the
code, e.g. C<custom_test_1a2b3c4d5e6f.pm>.

=head2 store_test_module

Store the code below C<ASSETDIR/other> and return the module name, so the file
can be scheduled and downloaded as an C<ASSET_<n>> of a job.

=head2 normalize_schedule

    my @modules = normalize_schedule($schedule);

Split a comma-separated C<SCHEDULE> value, trim each entry and drop empty ones.

=cut

use Exporter qw(import);
use Digest::SHA qw(sha1_hex);
use Encode qw(encode_utf8);
use Mojo::File qw(path);
use OpenQA::Utils qw(assetdir);

our @EXPORT_OK
  = qw(TEST_MODULE test_module_name store_test_module custom_test_settings config_settings normalize_schedule supported_languages);

my %EXTENSIONS = (perl => 'pm', python => 'py', lua => 'lua');

use constant TEST_MODULE => <<~'EOM';
    from testapi import *

    def commands(name):
        return [c for c in get_var(name, '').splitlines() if c.strip()]

    def run(self):
        select_console(get_var('CUSTOM_TEST_CONSOLE', 'user-console'))
        timeout = int(get_var('CUSTOM_TEST_TIMEOUT', 300))
        for command in commands('CUSTOM_TEST_PRE_COMMANDS'):
            assert_script_run(command, timeout)
        exit_code = 0
        url = get_var('CUSTOM_TEST_URL', '')
        if url:
            quoted = url.replace("'", "'\\''")
            assert_script_run("curl -sSfL -o /tmp/custom_test '" + quoted + "' && chmod +x /tmp/custom_test", timeout)
            exit_code = script_run('(set -o pipefail; /tmp/custom_test 2>&1 | tee /tmp/custom_test.log)', timeout)
            upload_logs('/tmp/custom_test.log', 'failok', 1)
        for command in commands('CUSTOM_TEST_POST_COMMANDS'):
            assert_script_run(command, timeout)
        if exit_code is None:
            raise Exception('Custom test timed out after %d seconds: the problem might reproduce' % timeout)
        if exit_code:
            raise Exception('Custom test exited with code %d: the problem reproduces' % exit_code)
    EOM

my $CUSTOM_TEST_MODULE = qr/^custom_test_[0-9a-f]{12}\.(?:@{[join '|', sort values %EXTENSIONS]})$/;
# settings of a base job which must not be inherited by a custom test job
my $SKIPPED_SETTINGS
  = qr/^(NAME|JOB_TEMPLATE_NAME|RETRY|START_(DIRECTLY_)?AFTER_TEST|PARALLEL_WITH|_(START_(DIRECTLY_)?AFTER|PARALLEL)_JOBS|(FORCE_)?PUBLISH_HDD_\d+|STORE_HDD_\d+|PUBLISH_PFLASH_VARS|_?GROUP(_ID)?|PRIORITY)$/;

=head2 supported_languages

Return the languages supported for custom test module code.

=cut

sub supported_languages () { sort keys %EXTENSIONS }

sub normalize_schedule ($schedule) {
    return grep { length } map { s/^\s+|\s+$//gr } split /,/, $schedule // '';
}

sub test_module_name ($code, $language = 'perl') {
    die "Unsupported custom test language '$language'\n" unless my $extension = $EXTENSIONS{$language};
    my $hash = substr sha1_hex(encode_utf8 $code), 0, 12;
    return "custom_test_$hash.$extension";
}

sub store_test_module ($code, $language = 'perl') {
    my $name = test_module_name($code, $language);
    my $file = path(assetdir(), 'other', $name);
    return $name if -e $file;
    my $tmp_file = $file->dirname->make_path->child("$name.$$.tmp");
    $tmp_file->spew(encode_utf8 $code)->move_to($file);
    return $name;
}

sub config_settings ($config) {
    my %settings = (TEST => $config->{test} // 'custom_test', BUILD => $config->{build} // 'custom');
    my %map = (
        DISTRI => 'distri',
        VERSION => 'version',
        FLAVOR => 'flavor',
        ARCH => 'arch',
        MACHINE => 'machine',
        CASEDIR => 'casedir',
        NEEDLES_DIR => 'needles_dir',
        QEMUCPU => 'qemucpu',
        CUSTOM_TEST_CONSOLE => 'console'
    );
    for my $setting (keys %map) {
        my $value = $config->{$map{$setting}};
        $settings{$setting} = $value if defined $value && length $value;
    }
    my $hdd = $config->{hdd};
    $settings{HDD_1} = path($hdd)->basename if defined $hdd && length $hdd;
    # pass through job settings in upper case, e.g. DESKTOP; the feature owns
    # schedule, test and the module assets, image settings take a basename
    for my $key (keys %$config) {
        next unless $key =~ /^[A-Z][A-Z0-9_]*$/;
        next if $key =~ /^(?:SCHEDULE|TEST|ASSET_\d+)$/ || $key =~ $SKIPPED_SETTINGS;
        my $value = $config->{$key} // '';
        next unless length $value;
        $settings{$key} = $key =~ /^(?:HDD_\d+|ISO(?:_\d+)?)$/ ? path($value)->basename : $value;
    }
    return \%settings;
}

sub custom_test_settings ($base_settings, $module, $schedule, $overrides = {}) {
    my %settings = map { $_ => $base_settings->{$_} }
      grep { $_ !~ $SKIPPED_SETTINGS && !(/^ASSET_\d+$/ && $base_settings->{$_} =~ $CUSTOM_TEST_MODULE) }
      keys %$base_settings;
    if ($module =~ $CUSTOM_TEST_MODULE) {
        my $asset_nr = 1;
        ++$asset_nr while exists $settings{"ASSET_$asset_nr"};
        $settings{"ASSET_$asset_nr"} = $module;
    }
    my @boot_modules = grep { $_ !~ $CUSTOM_TEST_MODULE && $_ ne $module } normalize_schedule($schedule);
    $settings{SCHEDULE} = join ',', @boot_modules, $module;
    $settings{TEST}
      = $settings{TEST} eq 'custom_test'
      ? $settings{TEST}
      : ($settings{TEST} =~ s/:custom_test$//r) . ':custom_test';
    $settings{_TRIGGER_JOB_DONE_HOOK} = 0;
    for my $key (keys %$overrides) {
        my $value = $overrides->{$key};
        length $value ? ($settings{$key} = $value) : delete $settings{$key};
    }
    return \%settings;
}

1;
