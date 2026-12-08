#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::Mojo;
use OpenQA::Test::Case;
use OpenQA::Test::Client 'client';
use OpenQA::Test::TimeLimit '10';

my $test_case = OpenQA::Test::Case->new;
my $schema = $test_case->init_data(fixtures_glob => '03-users.pl');
my $t = client(Test::Mojo->new('OpenQA::WebAPI'), apikey => 'ARTHURKEY01', apisecret => 'EXCALIBUR');

my $products = $schema->resultset('ScheduledProducts');
$products->delete;
my $user = $schema->resultset('Users')->find({username => 'arthur'});
for my $product (['Beta', '1.0'], ['Gamma', '0.5'], ['Alpha', '2.0']) {
    my ($flavor, $version) = @$product;
    $products->create(
        {
            distri => 'openSUSE',
            version => $version,
            flavor => $flavor,
            arch => 'x86_64',
            build => '20261208',
            iso => "$flavor.iso",
            settings => {},
            results => {},
            user_id => $user->id,
        });
}

subtest 'sorting by flavor orders by flavor instead of version' => sub {
    $t->get_ok('/admin/productlog/ajax?draw=1&start=0&length=10&order%5B0%5D%5Bcolumn%5D=6&order%5B0%5D%5Bdir%5D=asc')
      ->status_is(200);
    my $json = $t->tx->res->json;
    is $json->{recordsTotal}, 3, 'all three products are returned';
    is_deeply [map { $_->{flavor} } @{$json->{data}}], [qw(Alpha Beta Gamma)], 'flavors are sorted alphabetically';
};

subtest 'sorting by id orders by id' => sub {
    $t->get_ok('/admin/productlog/ajax?draw=2&start=0&length=10&order%5B0%5D%5Bcolumn%5D=0&order%5B0%5D%5Bdir%5D=desc')
      ->status_is(200);
    my @ids = map { $_->{id} } @{$t->tx->res->json->{data}};
    is_deeply \@ids, [sort { $b <=> $a } @ids], 'ids are sorted descending';
};

done_testing();
