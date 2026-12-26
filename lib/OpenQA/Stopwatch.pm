# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Stopwatch;
use Mojo::Base -base, -signatures;

use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

has laps => sub { {} };

sub new ($class, @args) {
    my $self = $class->SUPER::new(@args);
    $self->{_start} = $self->{_last} = clock_gettime(CLOCK_MONOTONIC);
    return $self;
}

sub lap ($self, $name) {
    my $now = clock_gettime(CLOCK_MONOTONIC);
    my $elapsed = $now - $self->{_last};
    $self->{_last} = $now;
    return $self->laps->{$name} = $elapsed;
}

sub total ($self) { clock_gettime(CLOCK_MONOTONIC) - $self->{_start} }

1;
