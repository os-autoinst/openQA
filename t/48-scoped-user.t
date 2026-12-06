#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -base, -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '6';
use Test::Warnings ':report_warnings';
use OpenQA::Shared::ScopedUser;

{

    package TestUser;
    use Mojo::Base -base, -signatures;
    has [qw(is_admin is_operator id name username)];

    package TestApiKey;
    use Mojo::Base -base, -signatures;
    has [qw(is_admin is_operator)];
}

sub scoped_user ($account_admin, $account_operator, $key_admin = undef, $key_operator = undef) {
    my $user = TestUser->new(
        is_admin => $account_admin,
        is_operator => $account_operator,
        id => 1234,
        name => 'Test Account',
        username => 'test_account'
    );
    my $api_key = defined $key_admin ? TestApiKey->new(is_admin => $key_admin, is_operator => $key_operator) : undef;
    return OpenQA::Shared::ScopedUser->new(user => $user, api_key => $api_key);
}

my @role_cases = (
    ['admin account without an API key is an admin', undef, 1, 0, 1, 1, 'admin'],
    ['admin account with an admin key is an admin', [1, 0], 1, 0, 1, 1, 'admin'],
    ['admin account with an operator key is an operator', [0, 1], 1, 0, 0, 1, 'operator'],
    ['admin account with an unprivileged key is a user', [0, 0], 1, 0, 0, 0, 'user'],
    ['operator account without an API key is an operator', undef, 0, 1, 0, 1, 'operator'],
    ['operator account with an operator key is an operator', [0, 1], 0, 1, 0, 1, 'operator'],
    ['operator account with an admin key is an operator', [1, 0], 0, 1, 0, 1, 'operator'],
    ['operator account with an unprivileged key is a user', [0, 0], 0, 1, 0, 0, 'user'],
    ['user account without an API key is a user', undef, 0, 0, 0, 0, 'user'],
    ['user account with an operator key is a user', [0, 1], 0, 0, 0, 0, 'user'],
);

for my $case (@role_cases) {
    my ($description, $key_flags, $account_admin, $account_operator, $admin, $operator, $role) = @$case;
    subtest $description => sub {
        my $scoped = scoped_user($account_admin, $account_operator, $key_flags ? @$key_flags : ());
        is $scoped->is_admin, $admin, 'administrator access';
        is $scoped->is_operator, $operator, 'operator access';
        is $scoped->role, $role, 'effective role';
    };
}

subtest 'roles map to permission pairs' => sub {
    is_deeply [OpenQA::Shared::ScopedUser->permissions_for_role('admin')], [1, 1], 'admin grants operator and admin';
    is_deeply [OpenQA::Shared::ScopedUser->permissions_for_role('operator')], [1, 0], 'operator grants operator only';
    is_deeply [OpenQA::Shared::ScopedUser->permissions_for_role('user')], [0, 0], 'user grants neither';
};

subtest 'labels name the effective role' => sub {
    is scoped_user(1, 1)->label, 'Administrator', 'admin account is labelled Administrator';
    is scoped_user(0, 1)->label, 'Operator', 'operator account is labelled Operator';
    is scoped_user(0, 0)->label, 'User', 'unprivileged account is labelled User';
};

subtest 'granting roles above the caller scope is refused' => sub {
    my $operator = scoped_user(0, 1);
    is $operator->validate_grant(0, 0), undef, 'an operator may grant an unprivileged key';
    is $operator->validate_grant(0, 1), undef, 'an operator may grant an operator key';
    like $operator->validate_grant(1, 0), qr/administrator role/, 'an operator may not grant an admin key';

    my $user = scoped_user(0, 0);
    is $user->validate_grant(0, 0), undef, 'an unprivileged caller may grant an unprivileged key';
    like $user->validate_grant(0, 1), qr/operator role/, 'an unprivileged caller may not grant an operator key';
};

subtest 'account details are passed through' => sub {
    my $scoped = scoped_user(1, 1);
    is $scoped->id, 1234, 'account id';
    is $scoped->name, 'Test Account', 'account name';
    is $scoped->username, 'test_account', 'account username';
};

subtest 'a missing account has no access' => sub {
    my $scoped = OpenQA::Shared::ScopedUser->new;
    ok !$scoped->is_admin, 'no administrator access without an account';
    ok !$scoped->is_operator, 'no operator access without an account';
};

done_testing();
