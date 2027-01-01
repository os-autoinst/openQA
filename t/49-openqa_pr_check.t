#!/usr/bin/perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings ':report_warnings';
use Mojo::File qw(path tempdir);

my $tool = path(__FILE__)->realpath->dirname->dirname->child('tools', 'openqa_pr_check');
my $bin = tempdir(CLEANUP => 1);
my $argv = $bin->child('argv');
my $stderr = $bin->child('stderr');

for my $name (qw(curl openqa-cli)) {
    $bin->child($name)->spew(<<~'SCRIPT')->chmod(0755);
        #!/bin/bash
        printf '%s\n' "$@" > "$STUB_ARGV"
        printf '%s' "${STUB_OUTPUT:-}"
        exit "${STUB_EXIT:-0}"
        SCRIPT
}

sub run_tool ($command, %env) {
    local %ENV = (
        %ENV,
        (
            map { $_ => undef }
              qw(PR_NUMBER OPENQA_API_KEY OPENQA_API_SECRET OPENQA_HOST OPENQA_GROUP_ID HEAD_CLONE_URL HEAD_REF GH_TOKEN GITHUB_REPOSITORY BUILD)
        ),
        PATH => "$bin:$ENV{PATH}",
        STUB_ARGV => "$argv",
        %env
    );
    my $stdout = qx{$tool $command 2>$stderr};
    return {stdout => $stdout, status => $? >> 8, stderr => $stderr->slurp};
}

my $valid = {PR_NUMBER => 42, OPENQA_API_KEY => 'key', OPENQA_API_SECRET => 'secret'};

is run_tool('validate-env', %$valid)->{status}, 0, 'valid environment passes';
like run_tool('validate-env', %$valid, PR_NUMBER => 'feature/x')->{stderr},
  qr/PR number must be numeric, got 'feature\/x'/,
  'non-numeric pull request number is named in the error';
like run_tool('validate-env', %$valid, OPENQA_API_SECRET => undef)->{stderr},
  qr/OPENQA_API_KEY or OPENQA_API_SECRET/, 'missing API secret is named in the error';

{
    my $result = run_tool('git-url', HEAD_CLONE_URL => 'https://github.com/okurz/openQA', HEAD_REF => 'feature/x');
    is $result->{status}, 0, 'fork clone URL is accepted without an API call';
    is $result->{stdout}, "git_url=https://github.com/okurz/openQA#feature/x\n",
      'fork clone URL and ref form the git URL';
}

{
    my $result = run_tool(
        'git-url',
        %$valid,
        GH_TOKEN => 'token',
        GITHUB_REPOSITORY => 'os-autoinst/openQA',
        STUB_OUTPUT => '{"head":{"repo":{"clone_url":"https://github.com/okurz/openQA"},"ref":"feature/x"}}'
    );
    is $result->{status}, 0, 'missing clone URL falls back to the API';
    is $result->{stdout}, "git_url=https://github.com/okurz/openQA#feature/x\n", 'API fallback forms the git URL';
    like $argv->slurp, qr{^Authorization: Bearer token$}m, 'API fallback sends the step token';
    like $argv->slurp, qr{^https://api.github.com/repos/os-autoinst/openQA/pulls/42$}m,
      'API fallback addresses the pull request of the repository';
}

for my $case (
    ['empty', {HEAD_CLONE_URL => '', HEAD_REF => ''}],
    ['null clone', {STUB_OUTPUT => '{"head":{"repo":{"clone_url":null},"ref":"feature/x"}}'}],
    ['null ref', {STUB_OUTPUT => '{"head":{"repo":{"clone_url":"https://github.com/okurz/openQA"},"ref":null}}'}],
    ['null both', {STUB_OUTPUT => '{"head":{"repo":{"clone_url":null},"ref":null}}'}],
  )
{
    my $result
      = run_tool('git-url', %$valid, GH_TOKEN => 'token', GITHUB_REPOSITORY => 'os-autoinst/openQA', %{$case->[1]});
    is $result->{status}, 1, "$case->[0] git URL is rejected";
    is $result->{stdout}, '', "$case->[0] git URL writes no output";
    like $result->{stderr}, qr/Could not determine git URL for PR 42/, "$case->[0] git URL is named in the error";
}

my $job_group = {OPENQA_HOST => 'https://openqa.example', OPENQA_GROUP_ID => 1};
{
    my $result = run_tool('latest-build', %$job_group,
        STUB_OUTPUT => '{"build_results":[{"build":"old","tag":{"description":"untagged"}},'
          . '{"build":"20261201","tag":{"description":"published"}}]}');
    is $result->{status}, 0, 'published build is found';
    is $result->{stdout}, "build=20261201\n", 'only the published build is selected';
    like $argv->slurp, qr{^https://openqa\.example$}m, 'build lookup uses the configured host';
    like $argv->slurp, qr{^job_groups/1/build_results$}m, 'build lookup uses the configured job group';
}

{
    my $result = run_tool('latest-build', %$job_group, STUB_OUTPUT => '{"build_results":[]}');
    is $result->{status}, 1, 'missing published build fails';
    like $result->{stderr}, qr/no published build in job group 1/, 'missing build names the job group';
}

{
    my $result = run_tool('latest-build', %$job_group, STUB_EXIT => 1);
    is $result->{status}, 1, 'failed API query fails';
    like $result->{stderr}, qr{Querying job group 1 on https://openqa\.example failed},
      'failed API query names the job group and host instead of the missing build';
}

{
    my $result = run_tool('summary', OPENQA_HOST => 'https://openqa.example', BUILD => 'PR-8121');
    is $result->{status}, 0, 'summary is rendered';
    is $result->{stdout},
"### openQA-in-openQA Test Run\n[PR-8121 Overview](https://openqa.example/tests/overview?flavor=dev&build=PR-8121)\n",
      'summary links the build overview';
    like $result->{stderr}, qr{^Overview URL: https://openqa\.example/tests/overview}m,
      'summary logs the overview URL separately from the step summary';
}

{
    my $result = run_tool('unknown');
    is $result->{status}, 2, 'unknown command fails';
    like $result->{stderr}, qr/usage: openqa_pr_check \{validate-env\|git-url\|latest-build\|summary\}/,
      'unknown command prints the usage';
}

{
    my $workflow
      = path(__FILE__)->realpath->dirname->dirname->child('.github', 'workflows', 'openqa-pr-check.yml')->slurp;
    like $workflow, qr{^\s+LATEST_BUILD: \$\{\{ steps\.latest_build\.outputs\.build \}\}\s*$}m,
      'the build value is delivered through the step env:';
    like $workflow, qr{HDD_1=".*\$LATEST_BUILD.*"}m, 'the script references $LATEST_BUILD from the env:';
    my $count = () = $workflow =~ /\$\{\{ steps\.latest_build\.outputs\.build \}\}/g;
    is $count, 1, 'the build expression appears exactly once (in env:, not in a run: block)';
}

for my $case (
    ['git-url', {}, qr/GH_TOKEN is not set/, 'GH_TOKEN'],
    ['git-url', {GH_TOKEN => 'token'}, qr/GITHUB_REPOSITORY is not set/, 'GITHUB_REPOSITORY'],
    [
        'git-url', {GH_TOKEN => 'token', GITHUB_REPOSITORY => 'os-autoinst/openQA'}, qr/PR_NUMBER is not set/,
        'PR_NUMBER'
    ],
    ['latest-build', {}, qr/OPENQA_HOST is not set/, 'OPENQA_HOST'],
    ['latest-build', {OPENQA_HOST => 'https://openqa.example'}, qr/OPENQA_GROUP_ID is not set/, 'OPENQA_GROUP_ID'],
    ['summary', {}, qr/OPENQA_HOST and BUILD must be set/, 'summary settings'],
  )
{
    my $result = run_tool($case->[0], %{$case->[1]});
    is $result->{status}, 1, "$case->[0] fails on missing $case->[3]";
    like $result->{stderr}, $case->[2], "$case->[0] names the missing $case->[3]";
}

done_testing;
