#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings ':report_warnings';
use Time::HiRes qw(sleep);

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use OpenQA::Backpressure
  qw(chunk_pause record_chunk_write chunk_write_average chunk_write_samples reset_chunk_write_stats);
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

subtest 'no pause without a threshold or a measurement' => sub {
    my $disabled = chunk_pause(10, 0, 5);
    my $unmeasured = chunk_pause(undef, 1, 5);
    my $within = chunk_pause(1, 2, 5);
    is $disabled, 0, 'pacing disabled by a threshold of 0';
    is $unmeasured, 0, 'no pause before the first measurement';
    is $within, 0, 'no pause while the average stays within the threshold';
};

subtest 'pause covers the excess over the threshold, capped' => sub {
    my $excess = chunk_pause(3, 1, 10);
    my $capped = chunk_pause(31, 1, 5);
    my $rounded = chunk_pause(1.234, 1, 5);
    my $max_disabled = chunk_pause(3, 1, 0);
    is $excess, 2, 'pause equals the excess';
    is $capped, 5, 'pause capped at the maximum';
    is $rounded, 0.23, 'pause rounded to hundredths of a second';
    is $max_disabled, 0, 'a maximum of 0 disables pacing';
};

subtest 'a sample older than the maximum age is forgotten' => sub {
    reset_chunk_write_stats;
    record_chunk_write(3);
    sleep 0.05;
    my $fresh = chunk_write_average(5);
    my $aged = chunk_write_average(0.01);
    my $samples = chunk_write_samples;
    is $fresh, 3, 'a sample within the maximum age is kept';
    is $aged, undef, 'a sample older than the maximum age is dropped';
    is $samples, 0, 'the dropped sample is forgotten';
    my $unset = chunk_write_average;
    is $unset, undef, 'a reader without a maximum age also sees nothing left';
};

subtest 'an old sample does not pace anything' => sub {
    reset_chunk_write_stats;
    record_chunk_write(30);
    sleep 0.05;
    my $pause = chunk_pause(chunk_write_average(0.01), 1, 5);
    is $pause, 0, 'no pause is derived from load that the process no longer carries';
};

done_testing;
