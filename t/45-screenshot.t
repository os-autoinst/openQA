# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -base, -signatures;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../t/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::Warnings ':report_warnings';
use Compress::Zlib qw(compress);
use OpenQA::Test::TimeLimit '10';
use OpenQA::Test::Screenshot qw(load_png compare_png);

sub png_chunk ($type, $data) {
    return pack('N', length $data) . $type . $data . ("\0" x 4);
}

sub png ($width, $height, $depth, $color, $interlace, $raw) {
    my $ihdr = pack 'N2C5', $width, $height, $depth, $color, 0, 0, $interlace;
    return "\x89PNG\r\n\x1a\n" . png_chunk('IHDR', $ihdr) . png_chunk('IDAT', compress $raw) . png_chunk('IEND', '');
}

subtest 'decodes every PNG scanline filter' => sub {
    my @rows = ([0, [10, 20, 30]], [1, [40, 10, 10]], [2, [30, 30, 30]], [3, [65, 20, 20]], [4, [30, 10, 10]]);
    my $raw = join '', map { pack 'C*', $_->[0], @{$_->[1]} } @rows;
    my $decoded = load_png(png(3, 5, 8, 0, 0, $raw));
    is $decoded->{width}, 3, 'width decoded';
    is $decoded->{height}, 5, 'height decoded';
    is $decoded->{channels}, 1, 'grayscale channel count decoded';
    is_deeply $decoded->{pixels}, [[10, 20, 30], [40, 50, 60], [70, 80, 90], [100, 110, 120], [130, 140, 150]],
      'none, sub, up, average and paeth rows decode to the original pixels';
};

subtest 'decodes RGB and RGBA channels' => sub {
    is_deeply load_png(png(1, 1, 8, 2, 0, pack 'C*', 0, 1, 2, 3))->{pixels}, [[1, 2, 3]], 'RGB channels decoded';
    is_deeply load_png(png(1, 1, 8, 6, 0, pack 'C*', 0, 1, 2, 3, 4))->{pixels}, [[1, 2, 3, 4]], 'RGBA channels decoded';
};

subtest 'rejects malformed PNG input' => sub {
    throws_ok { load_png('not a png') } qr/not a PNG/, 'missing signature rejected';
    throws_ok { load_png("\x89PNG\r\n\x1a\n\0\0") } qr/truncated PNG chunk/, 'truncated chunk rejected';
    throws_ok { load_png(png(1, 1, 8, 0, 1, pack 'C*', 0, 0)) } qr/interlaced PNG not supported/,
      'interlaced image rejected';
    throws_ok { load_png(png(1, 1, 16, 0, 0, pack 'C*', 0, 0)) } qr/only 8-bit PNG supported/, '16-bit image rejected';
    throws_ok { load_png(png(1, 1, 8, 3, 0, pack 'C*', 0, 0)) } qr/color type 3 not supported/,
      'indexed color rejected';
    throws_ok { load_png(png(1, 1, 8, 0, 0, pack 'C*', 5, 0)) } qr/filter 5 not supported/,
      'unknown scanline filter rejected';
    my $ihdr = pack 'N2C5', 1, 1, 8, 0, 0, 0, 0;
    my $invalid
      = "\x89PNG\r\n\x1a\n" . png_chunk('IHDR', $ihdr) . png_chunk('IDAT', 'not zlib') . png_chunk('IEND', '');
    throws_ok { load_png($invalid) } qr/cannot decompress PNG data/, 'invalid compressed data rejected';
    throws_ok { load_png(png(2, 1, 8, 0, 0, pack 'C*', 0, 10)) } qr/truncated PNG data/,
      'truncated scanline data rejected';
    throws_ok { load_png(png(0, 0, 8, 0, 0, '')) } qr/invalid PNG dimensions/, 'zero dimensions rejected';
};

subtest 'compares decoded pixel images' => sub {
    my $one = {width => 2, height => 2, channels => 1, pixels => [[10, 10], [10, 10]]};
    my $same = {width => 2, height => 2, channels => 1, pixels => [[10, 10], [10, 10]]};
    my $different = {width => 2, height => 2, channels => 1, pixels => [[10, 10], [10, 200]]};
    is compare_png($one, $same), 0, 'identical images differ by zero percent';
    is compare_png($one, $different), 25, 'one differing pixel is a quarter of a 2x2 image';
    is compare_png($one, {%$same, pixels => [[200, 200], [10, 10]]}), 50,
      'both differing pixels of a row count separately';
    is compare_png($one, $different, 250), 0, 'channel differences within tolerance are ignored';
    is compare_png($one, {%$same, width => 1}), 100, 'width mismatch counts every pixel as different';
    is compare_png($one, {%$same, height => 1}), 100, 'height mismatch counts every pixel as different';
    is compare_png($one, {%$same, channels => 3}), 100, 'channel mismatch counts every pixel as different';
};

done_testing();
