#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;
use Test::Warnings ':report_warnings';
use OpenQA::Stopwatch;
use OpenQA::Test::TimeLimit '10';

subtest 'record laps and total elapsed time' => sub {
    my $stopwatch = OpenQA::Stopwatch->new;
    my $load = $stopwatch->lap('load');
    my $scan = $stopwatch->lap('scan');
    ok $load >= 0, 'first lap is non-negative';
    ok $scan >= 0, 'second lap is non-negative';
    is_deeply $stopwatch->laps, {load => $load, scan => $scan}, 'laps are stored by name';
    ok $stopwatch->total >= $load + $scan, 'total covers the recorded laps';
    my $with_laps = OpenQA::Stopwatch->new(laps => {preset => 1});
    is_deeply $with_laps->laps, {preset => 1}, 'constructor passes attributes to Mojo::Base';
};

done_testing;
