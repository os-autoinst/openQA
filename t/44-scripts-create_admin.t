#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings ':report_warnings';

use FindBin '$Bin';
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '15';
use OpenQA::Test::Database;
use OpenQA::WebAPI::Auth::Local 'verify_password';

my $schema_name = OpenQA::Test::Database::generate_schema_name;
my $schema = OpenQA::Test::Database->new->create(schema_name => $schema_name);
my $users = $schema->resultset('Users');

$ENV{OPENQA_DATABASE} = 'test';
$ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

sub all_users () {
    [sort map { $_->username } $users->search({})->all]
}

is_deeply all_users, [qw(system)], 'only system user initially present';

my $cmd = "$Bin/../script/create_admin";
my $output = qx{"$cmd" test-user --email test-email --nickname test-nick --fullname test-full 2>&1};
is $?, 0, 'command exited with zero return code';
note "output: $output";

ok my $new_user = $users->find({username => 'test-user'}), 'new user created'
  or BAIL_OUT 'unexpected set users present: ' . always_explain all_users;
is $new_user->email, 'test-email', 'e-mail set';
is $new_user->nickname, 'test-nick', 'nickname set';
is $new_user->fullname, 'test-full', 'fullname set';
is $new_user->api_keys->count, 1, 'API keys created';

subtest 'attempt to create 2nd admin' => sub {
    my $output = qx{"$cmd" test-user2 --email test-email2 --nickname test-nick2 --fullname test-full2 2>&1};
    is $? >> 8, 1, 'command exited with return code 1';
    is_deeply all_users, [qw(system test-user)], 'creation of 2nd admin prevented';
    like $output, qr/already exists/i, 'expected explanation';
};

subtest 'attempt to supply an invalid key/secret' => sub {
    my $output = qx{"$cmd" test-user2 --key foo --secret bar 2>&1};
    is $? >> 8, 255, 'command exited with return code 255';
    like $output, qr/must.*be.*hexadecimals/i, 'expected explanation';
};

subtest 'no positional argument' => sub {
    my $output = qx{"$cmd" --email someone\@example.com 2>&1};
    is $? >> 8, 1, 'command exited with return code 1';
    like $output, qr/usage/i, 'usage shown when user argument is missing';
};

subtest '--help prints usage and exits cleanly' => sub {
    my $output = qx{"$cmd" --help 2>&1};
    is $? >> 8, 0, 'command exited with return code 0';
    like $output, qr/usage/i, 'usage shown';
    like $output, qr/--email/, 'email option documented';
    like $output, qr/--nickname/, 'nickname option documented';
    like $output, qr/--password/, 'password option documented';
};

subtest 'options before the positional argument are accepted' => sub {
    # The Getopt::Long permute behavior allows options to be interspersed with
    # positional arguments which is more user friendly than requiring a strict
    # order.
    my $output = qx{"$cmd" --email leading\@example.com test-user3 2>&1};
    is $? >> 8, 1, 'command exited with return code 1 because admin already exists';
    like $output, qr/already exists/i, 'admin check still triggered, proving the user argument was parsed';
};

subtest 'reject a password the web flows would refuse' => sub {
    my $output = qx{"$cmd" rejected-short-pass --password short7 2>&1};
    is $? >> 8, 255, 'command exited with return code 255';
    like $output, qr/at least 8 characters/, 'expected explanation for a password below the minimum length';
    ok !$users->find({username => 'rejected-short-pass'}), 'no account created';
};

subtest 'create a local admin despite an existing OpenID admin' => sub {
    my $output = qx{"$cmd" local-admin --password localadminpass 2>&1};
    is $?, 0, 'command exited with zero return code';
    note "output: $output";

    ok my $local_admin = $users->find({username => 'local-admin', provider => 'Local'}), 'local admin created'
      or BAIL_OUT 'unexpected set users present: ' . always_explain all_users;
    is $local_admin->is_admin, 1, 'local account has admin privileges';
    ok verify_password('localadminpass', $local_admin->password), 'password stored for the local account';
    is $local_admin->api_keys->count, 1, 'API keys created for the local admin';
};

subtest 'attempt to create 2nd local admin' => sub {
    my $output = qx{"$cmd" local-admin2 --password anotherpass123 2>&1};
    is $? >> 8, 1, 'command exited with return code 1';
    like $output, qr/local admin .*already exists/i, 'expected explanation';
    ok !$users->find({username => 'local-admin2'}), 'creation of 2nd local admin prevented';
};

done_testing;
