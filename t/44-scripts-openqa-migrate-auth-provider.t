#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings qw(warning warnings :report_warnings);

use FindBin '$Bin';
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::Output qw/ combined_from combined_like combined_unlike/;
use OpenQA::Test::TimeLimit '10';
use OpenQA::Test::Database;
use OpenQA::WebAPI::Auth::Local qw(hash_password verify_password);

my $script = "$Bin/../script/openqa-migrate-auth-provider";
my $schema_name = OpenQA::Test::Database::generate_schema_name;
my $schema = OpenQA::Test::Database->new->create(schema_name => $schema_name);

require $script;
subtest 'usage and option validation' => sub {
    throws_ok { local @ARGV = qw(); migrate_auth_provider::main() } qr/Mandatory parameter.*to_provider/;

    throws_ok { local @ARGV = qw(--to-provider all); migrate_auth_provider::main() }
    qr/--to-provider 'all' is a sentinel of --from-provider only/;
};

subtest 'dry-run and apply migration workflow' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    my $alice = $users->create_user(
        'https://www.opensuse.org/openid/user/alice',
        provider => '',
        email => 'alice@example.com',
        nickname => 'alice',
        fullname => 'Alice Cooper'
    );
    my $bob = $users->create_user(
        'https://www.opensuse.org/openid/user/bob',
        provider => '',
        email => 'bob@example.com',
        nickname => 'bob',
        fullname => 'Bob Builder'
    );
    my $alice_id = $alice->id;
    my $api_key = $alice->api_keys->create({key => '1111222233334444', secret => 'AAAABBBBCCCCDDDD'});

    my @common_args
      = ('--from-provider', '', qw(--to-provider Local --strip-prefix ^https://www.opensuse.org/openid/user/));

    combined_like {
        local @ARGV = @common_args;
        like warning { is migrate_auth_provider::main(), 0, 'success' }, qr/Warning: no --password given/,
          'got warning about missing password'
    }
    qr/DRY-RUN mode.*2 account\(s\) ready to migrate/is, 'dry-run found 2 candidates';


    my $alice_unchanged = $users->find($alice_id);
    is $alice_unchanged->username, 'https://www.opensuse.org/openid/user/alice', 'dry-run leaves username unchanged';
    is $alice_unchanged->provider, '', 'dry-run leaves provider unchanged';

    throws_ok {
        local @ARGV = (@common_args, qw(--password short --apply));
        migrate_auth_provider::main()
    }
    qr/Invalid --password: Password must be at least 8 characters/, 'apply refuses a password that fails validation';

    throws_ok {
        local @ARGV = (@common_args, qw(--apply));
        migrate_auth_provider::main()
    }
    qr/--password is required/, 'missing password reported';
    is $users->find($alice_id)->provider, '', 'refused migration leaves the provider unchanged';

    combined_like {
        local @ARGV = (@common_args, qw(--password test-password-1 --apply));
        is migrate_auth_provider::main(), 0, 'success'
    }
    qr/Successfully migrated 2 user account\(s\) to 'Local'/s;

    my $alice_migrated = $users->find($alice_id);
    is $alice_migrated->username, 'alice', 'alice username updated';
    is $alice_migrated->provider, 'Local', 'alice provider updated to Local';
    ok verify_password('test-password-1', $alice_migrated->password), 'alice authenticates with the initial password';
    is $alice_migrated->api_keys->first->key, '1111222233334444', 'alice api key preserved via foreign key';

    my $bob_migrated = $users->find($bob->id);
    is $bob_migrated->username, 'bob', 'bob username updated';
    is $bob_migrated->provider, 'Local', 'bob provider updated to Local';

    my $system_user = $users->find({username => 'system'});
    is $system_user->provider, '', 'system user provider preserved';

    $users->create_user(
        'https://www.opensuse.org/openid/user/alice',
        provider => 'other_openid',
        email => 'alice_alt@example.com',
        nickname => 'alice_alt',
    );
    like warning {
        throws_ok {
            local @ARGV
              = qw(--from-provider other_openid --to-provider Local --strip-prefix ^https://www.opensuse.org/openid/user/ --password test-password-1 --apply);
            migrate_auth_provider::main()
        }
        qr/Conflict/i, 'conflict reported in output';
    }, qr/username 'alice' already belongs to an account/, 'warning about conflict';
};

subtest 'intra-batch username collision' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    my $first = $users->create_user(
        'https://www.opensuse.org/openid/user/first',
        provider => '',
        email => 'first@example.com',
        nickname => 'shared',
    );
    my $second = $users->create_user(
        'https://www.opensuse.org/openid/user/second',
        provider => '',
        email => 'second@example.com',
        nickname => 'shared',
    );
    my ($first_id, $second_id) = ($first->id, $second->id);
    my @common_args = ('--from-provider', '', qw(--to-provider Local --use-nickname));

    my @warnings = warnings {
        combined_like {
            local @ARGV = (@common_args);
            is migrate_auth_provider::main(), 1, 'conflict';
        }
        qr/Dry-run complete: 1 account\(s\) ready to migrate, 1 skipped, 0 unchanged, 1 conflict\(s\)/s,
          'intra-batch collision names both user IDs';
    };
    like $warnings[0], qr/Warning: no --password given/, 'got warning about missing password';
    like $warnings[1], qr/Conflict: target account 'shared'.*multiple users.*\Q$first_id\E and \Q$second_id\E/,
      'intra-batch collisionnames both user IDs';

    like warning {
        throws_ok {
            local @ARGV = (@common_args, qw(--password test-password-1 --apply));
            migrate_auth_provider::main()
        }
        qr/Aborting migration: 1 conflict\(s\)/, 'apply aborts before touching the database';
    }, qr/would be assigned to multiple users/, 'warning about conflict';

    my $first_unchanged = $users->find($first_id);
    is $first_unchanged->username, 'https://www.opensuse.org/openid/user/first', 'first username unchanged';
    is $first_unchanged->provider, '', 'first provider unchanged';
    my $second_unchanged = $users->find($second_id);
    is $second_unchanged->username, 'https://www.opensuse.org/openid/user/second', 'second username unchanged';
    is $second_unchanged->provider, '', 'second provider unchanged';
};

subtest 'empty username after stripping' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    my $prefix = 'https://www.opensuse.org/openid/user/';
    my $empty_user = $users->create_user($prefix, provider => '', email => 'empty@example.com');
    my $empty_id = $empty_user->id;

    my $pattern = '^https://www\.opensuse\.org/openid/user/';
    my @warnings = warnings {
        combined_like {
            local @ARGV
              = ('--from-provider', '', qw(--to-provider Local --password test-password-1 --strip-prefix), $pattern);
            is migrate_auth_provider::main(), 0, 'success'
        }
        qr/Dry-run complete/s;
    };
    like $warnings[0], qr/stripped username is empty, skipping/, '';

    is $users->find($empty_id)->username, $prefix, 'empty-username row left unchanged';
    is $users->find($empty_id)->provider, '', 'empty-username provider left unchanged';
};

subtest 'accounts already on the target provider keep their password' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    my $renamed
      = $users->create_user('steady-local', provider => 'Local', password => hash_password('kept-password-1'));
    my $passwordless = $users->create_user('steady-nopassword', provider => 'Local');
    my $untouched
      = $users->create_user('keep-local', provider => 'Local', password => hash_password('kept-password-2'));
    my ($renamed_id, $passwordless_id, $untouched_id) = ($renamed->id, $passwordless->id, $untouched->id);

    combined_like {
        local @ARGV
          = qw(--from-provider Local --to-provider Local --password initial-password-1 --strip-prefix ^steady- --apply);
        is migrate_auth_provider::main(), 0, 'apply succeeds while reusing existing passwords'
    }
    qr/Successfully migrated 2 user account\(s\) to 'Local'/s, 'only the renamed accounts count as migrated';


    my $renamed_migrated = $users->find($renamed_id);
    is $renamed_migrated->username, 'local', 'renamed account carries its new username';
    ok verify_password('kept-password-1', $renamed_migrated->password), 'renamed account keeps its password';

    my $passwordless_migrated = $users->find($passwordless_id);
    is $passwordless_migrated->username, 'nopassword', 'account without a password is renamed';
    ok verify_password('initial-password-1', $passwordless_migrated->password),
      'account without a password receives the initial password';

    my $untouched_after = $users->find($untouched_id);
    is $untouched_after->username, 'keep-local', 'account already on the target provider keeps its username';
    ok verify_password('kept-password-2', $untouched_after->password), 'unchanged account keeps its password';
};

subtest 'from-provider all selects users of every provider' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    $users->create_user('sentinel-openid', provider => '', nickname => 'sentinel-openid');
    $users->create_user('sentinel-oauth2', provider => 'oauth2@example', nickname => 'sentinel-oauth2');

    my $all_output = combined_from {
        local @ARGV = qw(--from-provider all --to-provider oauth2@example);
        is migrate_auth_provider::main(), 0, 'dry-run succeeds with the all sentinel'
    };


    like $all_output, qr/with provider "all"/, 'output names the all sentinel';
    like $all_output, qr/'sentinel-openid' \(OpenID\)/, 'empty provider is shown as OpenID';
    like $all_output, qr/1 account\(s\) already on 'oauth2\@example' unchanged, skipped/,
      'account already on the target provider is reported as unchanged';
    unlike $all_output, qr/'sentinel-oauth2' \(oauth2\@example\) ->/,
      'account already on the target provider is not scheduled for migration';

    my @warnings = warnings {
        combined_unlike {
            local @ARGV = qw(--from-provider oauth2@example --to-provider Local);
            is migrate_auth_provider::main(), 0, 'dry-run succeeds with the all sentinel'
        }
        qr/sentinel-openid/, 'an explicit provider excludes other providers';
    };
    like $warnings[0], qr/Warning: no --password given/, 'warning about password';
};

subtest 'target username already belongs to another provider' => sub {
    my $users = $schema->resultset('Users');

    local $ENV{OPENQA_DATABASE} = 'test';
    local $ENV{OPENQA_DATABASE_SEARCH_PATH} = $schema_name;

    my $existing = $users->create_user('taken-name', provider => 'oauth2@example', email => 'taken@example.com');
    my $legacy = $users->create_user(
        'https://www.opensuse.org/openid/user/taken-name',
        provider => 'legacy-example',
        email => 'legacy@example.com',
    );

    my @warnings = warnings {
        combined_like {
            local @ARGV
              = qw(--from-provider legacy-example --to-provider Local --strip-prefix ^https://www.opensuse.org/openid/user/);
            is migrate_auth_provider::main(), 1, 'dry-run reports the conflict through a non-zero exit code';
        }
        qr/0 account\(s\) ready to migrate, 0 skipped, 0 unchanged, 1 conflict\(s\)/,
          'conflict names the provider that already holds the username';
    };
    like $warnings[0], qr/Warning: no --password given/, 'warning about password';
    like $warnings[1],
      qr/Conflict: username 'taken-name' already belongs to an account with provider 'oauth2\@example'/,
      'conflict names the provider that already holds the username';

    like warning {
        combined_like {
            throws_ok {
                local @ARGV
                  = qw(--from-provider legacy-example --to-provider Local --strip-prefix ^https://www.opensuse.org/openid/user/ --password test-password-1 --apply);
                migrate_auth_provider::main()
            }
            qr/Aborting migration: 1 conflict\(s\)/i, 'apply reports the conflict count';
        }
        qr/Found 1 active user accounts with provider 'legacy-example'/, 'warning about conflict';
    }, qr/Conflict: username 'taken-name' already belongs/, 'reports username';

    is $users->find($existing->id)->provider, 'oauth2@example', 'the account of the other provider is untouched';
    my $legacy_after = $users->find($legacy->id);
    is $legacy_after->provider, 'legacy-example', 'the colliding account keeps its provider';
    is $legacy_after->username, 'https://www.opensuse.org/openid/user/taken-name',
      'the colliding account keeps its username';
};

done_testing;
