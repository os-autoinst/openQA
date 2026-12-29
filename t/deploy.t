#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use Test::Warnings ':report_warnings';
use Test::MockModule;
use Test::Mojo;
use Test::Output qw(stderr_like);
use Mojo::File 'tempdir';
use DBIx::Class::DeploymentHandler;
use SQL::Translator;
use OpenQA::Schema;
use OpenQA::Test::TimeLimit '20';
use OpenQA::Test::Case;
use Mojo::File 'path';
use List::Util 'min';


# find the oldest still supported schema version which is defined by the oldest deploy folder
# which is still present
my $oldest_still_supported_schema_version
  = min(@{path($FindBin::Bin, '../dbicdh/PostgreSQL/deploy')->list({dir => 1})->map('basename')});
ok $oldest_still_supported_schema_version, 'found oldest still supported schema version';

sub ensure_schema_is_created_and_empty ($schema) {
    my $dbh = $schema->storage->dbh;
    $dbh->do('SET client_min_messages TO WARNING;');
    $dbh->do('drop schema if exists deploy cascade');
    $dbh->do('create schema deploy');
    $dbh->do('SET search_path TO deploy');
}
my $schema = OpenQA::Schema::connect_db(mode => 'test', deploy => 0, from_script => 1);
ensure_schema_is_created_and_empty $schema;

my $dh = DBIx::Class::DeploymentHandler->new(
    {
        schema => $schema,
        script_directory => 'dbicdh',
        databases => 'PostgreSQL',
        force_overwrite => 0,
    });
throws_ok { $dh->version_storage->database_version } 'DBIx::Class::Exception',
  'DB not deployed by plain schema connection with deploy => 0';

my $ret = $schema->deploy;
ok $dh->version_storage->database_version, 'DB deployed';
is $dh->version_storage->database_version, $dh->schema_version, 'Schema at correct version';
is $ret, 2, 'Expected return value (2) for a deployment';

OpenQA::Schema::disconnect_db;
$schema = OpenQA::Schema::connect_db(mode => 'test', deploy => 0, from_script => 1);
ensure_schema_is_created_and_empty $schema;

# redeploy DB to the oldest still supported version and check if deployment upgrades the DB
$dh = DBIx::Class::DeploymentHandler->new(
    {
        schema => $schema,
        script_directory => 'dbicdh',
        databases => 'PostgreSQL',
        sql_translator_args => {add_drop_table => 0},
        force_overwrite => 1,
    });
$dh->install({version => $oldest_still_supported_schema_version});
$schema->create_system_user;

ok $dh->version_storage->database_version, 'DB deployed';
is $dh->version_storage->database_version, $oldest_still_supported_schema_version, 'Schema at correct, old, version';
stderr_like { $ret = $schema->deploy }
qr{Job IDs will be converted to bigint.*Worker database IDs.*Further database IDs}s, 'Expected warnings are logged';

# insert default fixtures so this test is at least a little bit closer to migrations in production
OpenQA::Test::Database->new->insert_fixtures($schema);

ok $dh->version_storage->database_version, 'DB deployed';
is $dh->version_storage->database_version, $dh->schema_version, 'Schema at correct version';
is $ret, 1, 'Expected return value (1) for an upgrade';

# check another deployment call doesn't do a thing
$ret = $schema->deploy;
ok $dh->version_storage->database_version, 'DB deployed';
is $dh->version_storage->database_version, $dh->schema_version, 'Schema at correct version';
is $ret, 0, 'Expected return value (0) for no action needed';

subtest 'serving common pages works after db migrations' => sub {
    my $t = Test::Mojo->new('OpenQA::WebAPI');
    for my $page (qw(/ /tests /tests/overview /admin/workers /admin/groups /admin/job_templates/1001)) {
        $t->get_ok($page)->status_is(200);
    }
};

subtest 'Full schema init+upgrade cycle works' => sub {
    $ENV{OPENQA_SCHEMA_VERSION_OVERRIDE} = my $schema_version = $dh->schema_version + 1;
    my $new_schema_dir = tempdir;
    my $initdb = "$FindBin::RealBin/../script/initdb";
    my $out = qx{$initdb --dir=$new_schema_dir --prepare_init};
    is $?, 0, 'initdb ok';
    is $out, '', 'initdb shows no errors';
    $ENV{OPENQA_SCHEMA_VERSION_OVERRIDE} = ++$schema_version;
    $out = qx{$initdb --dir=$new_schema_dir --prepare_init};
    is $?, 0, 'initdb ok for new version';
    is $out, '', 'initdb shows no errors for new version';
    my $upgradedb = "$FindBin::RealBin/../script/upgradedb";
    $out = qx{$upgradedb --dir=$new_schema_dir --prepare_upgrades};
    is $?, 0, 'upgradedb ok';
    is $out, '', 'upgradedb shows no errors';
    $out = qx{$upgradedb --dir=$new_schema_dir --prepare_upgrades};
    is $? >> 8, 1, 'upgradedb exists with non-zero return code if schema dir already exists';
    like $out, qr/use.*--force/i, 'upgradedb suggests using --force if schmea dir already exists';
};

subtest 'unexpected database version errors propagate' => sub {
    DBIx::Class::DeploymentHandler::VersionStorage::Standard->meta->make_mutable;
    DBIx::Class::DeploymentHandler->meta->make_mutable;
    my $version_storage_mock = Test::MockModule->new('DBIx::Class::DeploymentHandler::VersionStorage::Standard');
    $version_storage_mock->redefine(database_version => sub { die "connection failed\n" });
    my $install_called = 0;
    my $dh_mock = Test::MockModule->new('DBIx::Class::DeploymentHandler');
    $dh_mock->redefine(install => sub { $install_called = 1; die "install must not run\n" });
    throws_ok { $schema->deploy } qr/connection failed/, 'connection error propagated';
    is $install_called, 0, 'install not attempted';
};

subtest 'root production database connections are rejected' => sub {
    is OpenQA::Schema::_running_as_root(), 0, 'test process not running as root';
    OpenQA::Schema::disconnect_db;
    my $schema_mock = Test::MockModule->new('OpenQA::Schema', no_auto => 1);
    $schema_mock->redefine(_running_as_root => sub { 1 });
    throws_ok { OpenQA::Schema::connect_db(mode => 'production', from_script => 1) }
    qr/Refusing to connect to the openQA database as root.*geekotest/,
      'production connection as root rejected with actionable message';
    ok OpenQA::Schema::connect_db(mode => 'test', deploy => 0, from_script => 1),
      'test database connection still allowed as root';
};

done_testing();
