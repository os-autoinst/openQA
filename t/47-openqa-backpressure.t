#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings ':report_warnings';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Backpressure qw(record_chunk_write chunk_write_average chunk_write_samples reset_chunk_write_stats);
use OpenQA::Test::TimeLimit '5';

subtest 'state is empty before the first sample' => sub {
    reset_chunk_write_stats;
    my $average = chunk_write_average;
    my $samples = chunk_write_samples;
    is $average, undef, 'no average yet';
    is $samples, 0, 'no samples counted';
};

subtest 'first sample initialises the average' => sub {
    reset_chunk_write_stats;
    my $average = record_chunk_write(2);
    my $samples = chunk_write_samples;
    is $average, 2, 'first duration becomes the average';
    is $samples, 1, 'first sample counted';
};

subtest 'later samples are weighted towards the newest one' => sub {
    reset_chunk_write_stats;
    record_chunk_write(0);
    my $average = sprintf '%.3f', record_chunk_write(1);
    is $average, '0.200', 'average after a slow sample following a fast one';
    record_chunk_write(1) for 1 .. 5;
    $average = sprintf '%.3f', chunk_write_average;
    my $samples = chunk_write_samples;
    is $average, '0.738', 'average converges towards repeated samples';
    is $samples, 7, 'every sample counted';
};

subtest 'reset forgets the previous samples' => sub {
    record_chunk_write(3);
    reset_chunk_write_stats;
    my $average = chunk_write_average;
    my $samples = chunk_write_samples;
    is $average, undef, 'average forgotten';
    is $samples, 0, 'counter forgotten';
    $average = record_chunk_write(1);
    is $average, 1, 'next sample starts from scratch';
};

done_testing;
