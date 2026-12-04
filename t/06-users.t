#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Utils;
require OpenQA::Test::Database;
use OpenQA::Test::TimeLimit '10';
use Test::Mojo;
use Test::Warnings ':report_warnings';
use Test::Output 'combined_like';

OpenQA::Test::Database->new->create;
my $t = Test::Mojo->new('OpenQA::WebAPI');
my $schema = $t->app->schema;
my $users = $schema->resultset('Users');

subtest 'new users are not ops and admins' => sub {
    my $mordred_id = 'https://openid.badguys.uk/mordred';
    my $user = $users->create({username => $mordred_id});
    ok !$user->is_admin, 'new users are not admin by default';
    ok !$user->is_operator, 'new users are not operator by default';
};

subtest 'system user presence' => sub {
    my $system_user = $users->system;
    ok $system_user, 'system user exists';
    ok !$system_user->is_admin, 'system user is not an admin';
    ok !$system_user->is_operator, 'system user is not an operator';
    is $system_user->email, 'noemail@open.qa', 'system user`s email uses open.qa domain';
    subtest 'deleted system user handled' => sub {
        $schema->txn_begin;
        $users->search({username => 'system', provider => ''})->delete;
        combined_like { is $users->system, undef, 'system returns undef if user has been deleted' }
        qr/automatic commenting.*does not work/, 'warning logged if system user is missing';
        $schema->txn_rollback;
    };
};

subtest 'new user is admin if no admin is present' => sub {
    my $admins = $users->search({is_admin => 1});
    while (my $admin = $admins->next) { $admin->update({is_admin => 0}) }
    ok !$users->search({is_admin => 1})->all, 'no admin is present';
    my $user = $users->create_user('test_user');
    ok $user->is_admin, 'new user is admin by default if there was no admin';
    ok $user->is_operator, 'new user is operator by default if there was no admin';
};

subtest 'gravatar URL' => sub {
    my $user = $users->create({username => 'user-without-e-mail'});
    is $user->gravatar, '//www.gravatar.com/avatar?s=40', 'without e-mail';
    like $users->find(1)->gravatar, qr|//www.gravatar.com/avatar/[a-f0-9]{32}\?d=wavatar&s=40|, 'with e-mail';
};

subtest 'auth provider mismatch' => sub {
    $users->create_user('collision_user', provider => '');
    ok $users->find({username => 'collision_user', provider => ''}), 'initial user created';
    throws_ok { $users->create_user('collision_user', provider => 'oauth2@github') }
    qr/Auth provider mismatch: Account 'collision_user' is registered via 'default'/,
      'throws error on provider mismatch';
    lives_ok { $users->create_user('collision_user', provider => '') } 'works if provider matches existing one';
};

subtest 'registration never adopts an existing account' => sub {
    $users->create_user('takenuser', provider => 'Local', password => 'first-password-hash');

    throws_ok { $users->register_user('takenuser', provider => 'Local', password => 'second-password-hash') }
    qr/duplicate key value violates unique constraint "users_username_provider"/,
      'registering a taken username raises the unique constraint';
    is $users->find({username => 'takenuser'})->password, 'first-password-hash',
      'the existing account keeps its password';
};

subtest 'create_user refreshes the details of a known account' => sub {
    my $user = $users->create_user(
        'refreshed_user',
        provider => 'openid',
        email => 'old@example.com',
        fullname => 'Old Name',
        nickname => 'old-nick',
    );
    my $user_id = $user->id;
    my $refreshed = $users->create_user(
        'refreshed_user',
        provider => 'openid',
        email => 'new@example.com',
        fullname => 'New Name',
        nickname => 'new-nick',
    );
    is $refreshed->id, $user_id, 'the same account is returned';
    is $refreshed->email, 'new@example.com', 'the e-mail address is refreshed';
    is $refreshed->fullname, 'New Name', 'the full name is refreshed';
    is $refreshed->nickname, 'new-nick', 'the nickname is refreshed';
    is $users->search({username => 'refreshed_user'})->count, 1, 'no additional account is created';
};

subtest 'password column' => sub {
    my $source = $users->result_source;
    ok $source->has_column('password'), 'password column is defined on Users schema';
    my $info = $source->column_info('password');
    is $info->{data_type}, 'text', 'password column has text data type';
    ok $info->{is_nullable}, 'password column is nullable';
    my $user_without_pw = $users->create({username => 'user_without_password'});
    ok $user_without_pw, 'user can be created without specifying password';
    is $user_without_pw->password, undef, 'password defaults to undef when omitted';
    my $user_with_pw = $users->create(
        {
            username => 'user_with_password',
            password => '$2b$12$some22characterlongdummyhashval',
        });
    ok $user_with_pw, 'user can be created with password';
    is $user_with_pw->password, '$2b$12$some22characterlongdummyhashval',
      'password value is stored and retrieved correctly';
};

done_testing();
