#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use Test::Mojo;
use Test::Warnings ':report_warnings';
use Mojo::JSON qw(to_json);

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '20';
use OpenQA::Test::Case;
use OpenQA::Client;

use OpenQA::SeleniumTest;

OpenQA::Test::Case->new->init_data;

driver_missing unless my $driver = call_driver;

my $t = Test::Mojo->new('OpenQA::WebAPI');
# we need to talk to the phantom instance or else we're using wrong database
my $url = OpenQA::SeleniumTest::get_mojo_url;

subtest 'Perl modules' => sub {
    my $search = $driver->find_element_by_id('global-search');
    $search->click();
    is $search->get_text(), '', 'empty search entry by default';

    $search->send_keys('timezone');
    $search->send_keys(Selenium::Remote::WDKeys->KEYS->{enter});
    wait_for_element(selector => '#results .list-group-item');

    like $driver->get_title(), qr/Search/, 'search shown' or return;
    my $header = $driver->find_element_by_id('results-heading');
    my $results = $driver->find_element_by_id('results');
    my @entries = $results->children('.list-group-item');
    is $header->get_text(), 'Search results: ' . (@entries - 1) . ' matches found', 'number of results in header';
    is scalar @entries, 3, '3 elements' or return;

    shift @entries;
    my $first = $entries[0];
    is $first->child('.occurrence')->get_text(), 'opensuse/tests/installation/installer_timezone.pm',
      'expected occurrence';

    my $second = $entries[1];
    is $second->child('.occurrence')->get_text(), 'opensuse/tests/installation/installer_timezone.pm',
      'expected occurrence';
    is $second->child('.contents')->get_text(),
      qq{    3 # Summary: Verify timezone settings page\n}
      . qq{   10     assert_screen 'inst-timezone', 125 || die 'no timezone';},
      'expected contents';
};

subtest 'Search error responses' => sub {
    $driver->get('/search');
    my @cases = (
        [to_json({error => "boom\nfurther details"}), 500, 'boom'],
        [to_json({error_status => 42}), 500, '42'],
        [to_json({error => 1}), 500, 'Server returned 500: Internal Server Error'],
        [to_json({error_status => []}), 500, 'Server returned 500: Internal Server Error'],
        [to_json({error_status => {}}), 500, 'Server returned 500: Internal Server Error'],
        [to_json({error => '<b>oops</b>'}), 500, '<b>oops</b>'],
        ['plain failure', 500, 'plain failure'],
        ['', 500, 'Server returned 500: Internal Server Error'],
        [to_json({}), 200, 'Invalid search results'],
    );
    $driver->execute_script('window._searchTestOriginalFetch = window.fetch;');
    for my $case (@cases) {
        my ($body, $status, $expected) = @$case;
        $driver->execute_script('document.getElementById("flash-messages").innerHTML = "";'
              . 'window.fetch = () => Promise.resolve(new Response('
              . to_json($body)
              . ", {status: $status, statusText: 'Internal Server Error'}));"
              . 'renderSearchResults("timezone", "/search");');
        my $flash = wait_for_element(
            selector => '#flash-messages .alert-danger',
            description => "error flash for '$body'"
        );
        is $flash->get_text, "Search resulted in error: $expected", "error message shown for '$body'";
    }
    $driver->execute_script('window.fetch = window._searchTestOriginalFetch; delete window._searchTestOriginalFetch;');
};

subtest 'Restart error responses' => sub {
    $driver->get('/search');
    my $body = to_json({error => '<b>oops</b>'});
    $driver->execute_script('document.getElementById("flash-messages").innerHTML = "";'
          . 'window._restartTestOriginalFetch = window.fetch;'
          . 'window.fetch = () => Promise.resolve(new Response('
          . to_json($body)
          . ", {status: 500, statusText: 'Internal Server Error'}));"
          . 'restartJob("/api/v1/jobs/99939/restart", 99939, undefined, {redirect: false});');
    my $flash = wait_for_element(selector => '#flash-messages .alert-danger', description => 'restart error flash');
    is scalar @{$driver->find_elements('#flash-messages .alert-danger b', 'css')}, 0,
      'restart error message does not render server HTML';
    like $flash->get_text, qr/Unable to restart job:.*<b>oops<\/b>/s, 'restart error shows escaped server message';
    $driver->execute_script(
        'window.fetch = window._restartTestOriginalFetch; delete window._restartTestOriginalFetch;');
};

subtest 'URL and port helpers' => sub {
    $driver->get('/search');
    ok $driver->execute_script('return makeUrlPort(5) === (location.port ? ":" + (Number(location.port) + 5) : "");'),
      'port delta applied to explicit port only';
    ok $driver->execute_script('return makeUrlPort() === (location.port ? ":" + location.port : "");'),
      'missing port delta leaves explicit port unchanged';
    ok $driver->execute_script('return makeUrlPort("5") === (location.port ? ":" + (Number(location.port) + 5) : "");'),
      'string port delta is parsed as a number';
    ok $driver->execute_script('return makeUrlPort("nonsense") === (location.port ? ":" + location.port : "");'),
      'non-numeric port delta leaves explicit port unchanged';
    ok $driver->execute_script('return makeWsUrlAbsolute("/ws", 0) === "ws://" + location.hostname'
          . ' + (location.port ? ":" + location.port : "") + "/ws";'),
      'websocket URL uses ws scheme and current port';
    ok $driver->execute_script('return makeWsUrlAbsolute("wss://example.com/ws", 0) === "wss://example.com/ws";'),
      'absolute wss URL is returned unchanged';
    ok $driver->execute_script('history.replaceState({}, "", "/search#results");'
          . 'updateQueryParams({q: ["timezone"]});'
          . 'if (location.pathname !== "/search" || location.search !== "?q=timezone"'
          . ' || location.hash !== "#results") return false;'
          . 'updateQueryParams({});'
          . 'return location.pathname === "/search" && location.hash === "#results"'
          . ' && location.search === "" && !location.href.includes("?");'),
      'query updates preserve path and hash while empty parameters omit question mark';
};

END { kill_driver() }
done_testing();
