# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Test::Mojo;
use Test::Warnings ':report_warnings';
use OpenQA::Test::TimeLimit '8';
use OpenQA::Test::Case;

my $test_case = OpenQA::Test::Case->new;
$test_case->init_data;

my $t = Test::Mojo->new('OpenQA::WebAPI');
$t->get_ok('/robots.txt')->status_is(200)->content_type_like(qr{^text/plain});

sub _crawler_rules ($body) {
    my (%rules, @agents);
    my $group_has_rules = 0;
    for my $line (split /\n/, $body) {
        next if $line =~ /^\s*(?:#|$)/;
        if ($line =~ /^User-agent:\s*(\S+)/) {
            (@agents, $group_has_rules) = ((), 0) if $group_has_rules;
            push @agents, $1;
            $rules{$1} //= [];
            next;
        }
        next unless my ($type, $path) = $line =~ /^(Allow|Disallow):\s*(\S+)/;
        push @{$rules{$_}}, [$type, $path] for @agents;
        $group_has_rules = 1;
    }
    return \%rules;
}

sub _denied ($rules, $agent, $url) {
    (my $path = $url) =~ s{\Ahttps?://[^/]+}{};
    my ($denied, $longest) = (0, -1);
    for my $rule (@{$rules->{$agent} // $rules->{'*'}}) {
        my ($type, $rule_path) = @$rule;
        my $pattern = join '.*', map { quotemeta } split /\*/, $rule_path, -1;
        next unless $path =~ /\A$pattern/;
        my $length = length $rule_path;
        next if $longest > $length || ($longest == $length && ($denied == 0 || $type eq 'Disallow'));
        ($denied, $longest) = ($type eq 'Disallow' ? 1 : 0, $length);
    }
    return $denied;
}

my $rules = _crawler_rules($t->tx->res->body);
ok _denied($rules, '*', '/tests/overview?distri=openSUSE&version=Tumbleweed&build=20240101&groupid=1'),
  'build overview query page denied';
ok _denied($rules, '*', '/tests/latest'), 'latest results page denied';
ok _denied($rules, '*', '/tests/list_ajax'), 'job listing ajax denied';
ok _denied($rules, '*', '/dashboard_build_results'), 'build results dashboard denied';
ok _denied($rules, '*', '/group_overview/1'), 'job group overview denied';
ok _denied($rules, '*', '/parent_group_overview/1'), 'job group parent overview denied';
ok _denied($rules, '*', '/tests/1234/logfile'), 'per-job logfile denied';
ok _denied($rules, '*', '/needles/opensuse/some-needle.png'), 'needle images denied';
ok !_denied($rules, '*', '/tests/1234'), 'single test result page stays indexable';
ok !_denied($rules, '*', '/tests/1234/modules/2/steps/1'), 'test result step page stays indexable';
my @expected_denies = qw(
  /admin/ /api/ /archives/ /assets/ /dashboard_build_results /group_overview/
  /health /image/ /liveviewhandler/ /needles/ /parent_group_overview/ /search
  /tests/latest /tests/list_ajax /tests/list_running_ajax /tests/list_scheduled_ajax
  /tests/overview /tests/*/asset/ /tests/*/developer/ /tests/*/file/
  /tests/*/images/ /tests/*/liveterminal /tests/*/livelog /tests/*/logfile
  /tests/*/video
);
my @star_denies = map { $_->[1] } grep { $_->[0] eq 'Disallow' } @{$rules->{'*'}};
is_deeply \@star_denies, \@expected_denies, 'default crawler group denies the expected paths';
ok _denied($rules, '*', s/\*/1234/gr), "deny rule $_ enforced" for @expected_denies;
ok _denied($rules, $_, '/tests/1234'), "$_ denied on test results"
  for qw(GPTBot ClaudeBot anthropic-ai Claude-Web Google-Extended GoogleOther
  Google-CloudVertexBot CCBot Bytespider Amazonbot meta-externalagent Scrapy);
ok !_denied($rules, $_, '/tests/1234'), "$_ stays indexable on test results"
  for qw(OAI-SearchBot PerplexityBot Claude-SearchBot ChatGPT-User Claude-User
  Perplexity-User meta-webindexer meta-externalfetcher);
ok _denied($rules, $_, '/tests/overview'), "$_ inherits the default group's denies"
  for qw(OAI-SearchBot PerplexityBot Claude-SearchBot ChatGPT-User Claude-User
  Perplexity-User meta-webindexer meta-externalfetcher);

my $tied = _crawler_rules("User-agent: *\nDisallow: /tests/1234\nAllow: /tests/1234\n");
ok !_denied($tied, '*', '/tests/1234'), 'allow wins over an equally long disallow';
my $nested = _crawler_rules("User-agent: *\nDisallow: /tests\nAllow: /tests/1\n");
ok !_denied($nested, '*', '/tests/1'), 'more specific allow rule wins';
ok _denied($nested, '*', '/tests/2'), 'shorter disallow rule still applies';

done_testing;
