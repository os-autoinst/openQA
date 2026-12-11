#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Mojo::File qw(path tempdir);
use Mojo::Home;
use Mojolicious;
use Mojolicious::Plugin::AssetPack;
use OpenQA::Test::TimeLimit '10';
use Test::Warnings ':report_warnings';
use YAML::PP qw(LoadFile);

my $home = tempdir(CLEANUP => 1);
my $asset_path = path($home, 'assets');
$asset_path->make_path;
$asset_path->child('code.js')->spurt("var a = 1;\n}); //# sourceMappingURL=code.js.map\n");
$asset_path->child('inline.js')->spurt("foo(); //# sourceMappingURL=inline.js.map\nbar();\n");
$asset_path->child('string.js')->spurt("const map = '//# sourceMappingURL=string.js.map';\nvar b = 2;\n");
$asset_path->child('plain.js')->spurt("var c = 3;\n");
$asset_path->child('style.css')->spurt("body { color: red; }\n/*# sourceMappingURL=style.css.map */\n");
$asset_path->child('data.txt')->spurt("//# sourceMappingURL=data.txt.map\n");
$asset_path->child('assetpack.def')
  ->spurt(join "\n", map { "! $_\n< $_" } qw(code.js inline.js string.js plain.js style.css data.txt));

my $app = Mojolicious->new(home => Mojo::Home->new($home))->mode('production');
$app->plugin(AssetPack => {pipes => ['StripSourceMappingURL']});
$app->asset->process;
my $by_topic = $app->asset->{by_topic};
my $content = sub { $by_topic->{$_[0]}[0]->content };

subtest 'JavaScript' => sub {
    unlike $content->('code.js'), qr/sourceMappingURL/, 'source map reference removed';
    like $content->('code.js'), qr/var a = 1;/, 'code kept';
    is $content->('plain.js'), "var c = 3;\n", 'file without a reference is unchanged';
};

subtest 'JavaScript in the middle of a file' => sub {
    unlike $content->('inline.js'), qr/sourceMappingURL/, 'source map reference removed';
    like $content->('inline.js'), qr/foo\(\); *\nbar\(\);/, 'the line break ending the comment is kept';
};

subtest 'JavaScript without a trailing reference' => sub {
    like $content->('string.js'), qr{sourceMappingURL=string\.js\.map}, 'reference inside a string literal is kept';
};

subtest 'CSS' => sub {
    unlike $content->('style.css'), qr/sourceMappingURL/, 'source map reference removed';
    like $content->('style.css'), qr/color: red/, 'style kept';
};

subtest 'other formats' => sub {
    like $content->('data.txt'), qr{sourceMappingURL=data\.txt\.map}, 'text asset is untouched';
};

subtest 'wiring' => sub {
    my $config = LoadFile(path($FindBin::Bin, '..', 'assets', 'assetpack.yml'));
    ok + (grep { $_ eq 'StripSourceMappingURL' } @{$config->{pipes}}), 'pipe is enabled in assetpack.yml';
};

done_testing();
