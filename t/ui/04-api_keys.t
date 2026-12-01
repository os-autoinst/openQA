# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Test::Mojo;
use Test::Warnings ':report_warnings';
use OpenQA::Test::TimeLimit '8';
use OpenQA::Test::Case;

my $test_case = OpenQA::Test::Case->new;
$test_case->init_data(fixtures_glob => '03-users.pl');

my $t = Test::Mojo->new('OpenQA::WebAPI');

#
# No login, no api_keys
$t->get_ok('/api_keys')->status_is(302);

#
# So let's grab the CSRF token and login as Percival
$t->get_ok('/tests');
my $token = $t->tx->res->dom->at('meta[name=csrf-token]')->attr('content');
$test_case->login($t, 'percival');

#
# And perform some 'legitimate' actions

# Percival can see all his keys, but not the Lancelot's one
$t->get_ok('/api_keys')->status_is(200)->element_exists('#api_key_3', 'keys are there')
  ->element_exists('#api_key_4', 'keys are there')->element_exists('#api_key_5', 'keys are there')
  ->element_exists_not('#api_key_99901', "no other users's keys")->text_isnt('#api_key_3 .expiration' => 'never')
  ->text_is('#api_key_5 .expiration' => 'never')
  ->element_exists('#api-key-comment', 'comment input has specific element ID');

# When clicking in 'create' a new API key is displayed in the listing
$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->element_exists('#api_key_3', 'keys are there')
  ->element_exists('#api_key_6', 'keys are there');

# It's also possible to specify an expiration date
$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {t_expiration => '2016-01-05'})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->text_is('#api_key_6 .expiration' => 'never')
  ->text_like('#api_key_7 .expiration' => qr/2016-01-05/);

# check invalid expiration date
$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {t_expiration => 'asdlfj'})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->element_exists_not('#api_key_8', 'No invalid key created')
  ->element_exists('#flash-messages .alert-danger', 'Error message displayed');

# And to delete keys
$t->delete_ok('/api_keys/6', {'X-CSRF-Token' => $token})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->element_exists_not('#api_key_6', 'API key 6 is gone')
  ->content_like(qr/API key deleted/, 'deletion is reported');

#
# Now let's try to cheat the system

# Try to delete Lancelot's key
$t->delete_ok('/api_keys/99901', {'X-CSRF-Token' => $token})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->content_like(qr/API key not found/, 'error is displayed');

# Try to create an API key for Lancelot
$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {user_id => 99902, user => 99902})->status_is(302);
$t->get_ok('/api_keys')->status_is(200)->element_exists('#api_key_3', 'Percival keys are there')
  ->element_exists('#api_key_8', 'and the new one belongs to Percival, not Lancelot');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {comment => 'ui test key'})
  ->status_is(302, 'create api key with comment redirects');
$t->get_ok('/api_keys')->status_is(200, 'api keys listing page displays')
  ->text_is('#api_key_8 .comment' => '', 'key created without comment displays empty comment cell')
  ->text_like('#api_key_9 .comment' => qr/ui test key/, 'created key displays comment in UI table');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {comment => '   '})
  ->status_is(302, 'create api key with whitespace comment redirects');
$t->get_ok('/api_keys')->status_is(200, 'api keys listing page displays')
  ->text_is('#api_key_10 .comment' => '', 'key created with whitespace comment displays empty comment cell');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {comment => '<script>alert("xss")</script>'})
  ->status_is(302, 'create api key with HTML comment redirects');
$t->get_ok('/api_keys')->status_is(200, 'api keys listing page displays')->text_is(
    '#api_key_11 .comment' => '<script>alert("xss")</script>',
    'comment with HTML special characters is safely rendered as text'
)->element_exists_not('#api_key_11 .comment script', 'HTML tags in comment are not rendered as DOM elements');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {role => 'user'})
  ->status_is(302, 'create unprivileged api key redirects');
$t->get_ok('/api_keys')->status_is(200, 'api keys listing page displays')
  ->text_is('#api_key_12 .role' => 'User', 'unprivileged key shows User role')
  ->text_is('#api_key_3 .role' => 'Operator', 'operator key shows Operator role');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {role => 'user', is_admin => 1})
  ->status_is(302, 'specifying both role and is_admin redirects with error');
$t->get_ok('/api_keys')->status_is(200)
  ->content_like(qr/Cannot specify both role and is_operator\/is_admin/, 'conflicting role params display error');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {is_operator => 1})
  ->status_is(302, 'a lone is_operator flag redirects with error');
$t->get_ok('/api_keys')->status_is(200)
  ->content_like(qr/Specify both is_operator and is_admin/, 'the lone flag is reported in the web UI');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {role => 'invalid'})
  ->status_is(302, 'invalid role redirects with error');
$t->get_ok('/api_keys')->status_is(200)
  ->content_like(qr/Invalid role parameter .*: role/, 'invalid role is reported by name');

$t->post_ok('/api_keys', {'X-CSRF-Token' => $token} => form => {role => 'admin'})
  ->status_is(302, 'non-admin cannot create admin key in web UI');
$t->get_ok('/api_keys')->status_is(200, 'api keys listing page displays')
  ->content_like(qr/Cannot grant administrator role exceeding own permissions/, 'error flash is shown');

done_testing();
