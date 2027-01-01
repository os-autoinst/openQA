# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package Perl::Critic::Policy::OpenQA::ProhibitCircumfixDereferencing;

use strict;
use warnings;
use experimental 'signatures';
use base 'Perl::Critic::Policy';

use Perl::Critic::Utils qw{ :severities :classification :ppi };

our $VERSION = '0.01';

my $DESC = q{Circumfix dereferencing used instead of postfix dereferencing};
my $EXPL = q{Use postfix dereferencing ($ref->@* or $ref->%* etc.) instead of @{...} or %{...}};

sub supported_parameters (@) {
    return (
        {
            name           => 'allow_in_quotes',
            description    => 'Allow @{...} inside double-quoted strings (useful if postderef_qq is not enabled).',
            default_string => '1',
            behavior       => 'boolean',
        },
    );
}

sub default_severity { return $SEVERITY_HIGH; }
sub default_themes { return qw(openqa) }
sub applies_to       { return 'PPI::Token::Cast'; }

sub violates ($self, $elem, $document) {
    # Check if the next significant sibling is a curly-brace block: @{ ... } or %{ ... }
    my $next = $elem->snext_sibling();
    return unless $next;
    return unless $next->isa('PPI::Structure::Block');

    # Optional: skip casts inside double-quoted strings if allow_in_quotes is true
    if ( $self->{_allow_in_quotes} && _is_inside_string($elem) ) {
        return;
    }

    return $self->violation( $DESC, $EXPL, $elem );
}

sub _is_inside_string ($elem) {
    my $parent = $elem->parent();
    while ($parent) {
        return 1 if $parent->isa('PPI::Token::Quote::Double')
                 || $parent->isa('PPI::Token::Quote::Interpolate')
                 || $parent->isa('PPI::Token::HereDoc');
        $parent = $parent->parent();
    }
    return 0;
}

1;

__END__

=pod

=head1 NAME

Perl::Critic::Policy::OpenQA::ProhibitCircumfixDereferencing - Circumfix dereferencing used instead of postfix dereferencing

=head1 DESCRIPTION

    # Array deref
    my @items = $hash->{key}->@*;              # OK
    my @items = @$arrayref;                    # OK
    my @items = @{ $hash->{key} };             # NOT OK

    # Hash deref
    my @keys = keys $hash->{key}->%*;          # OK
    my @keys = keys %$hash_ref;                # OK
    my @keys = keys %{ $hash->{key} };         # NOT OK

    # Array slice
    my @first_two = $hash->{key}->@[0, 1];     # OK
    my @first_two = @$arrayref[0, 1];          # OK
    my @first_two = @{ $hash->{key} }[0, 1];   # NOT OK

    # Hash slice
    my @vals = $hash->{key}->@{qw(id name)};   # OK
    my @vals = @$hashref{qw(id name)};         # OK
    my @vals = @{ $hash->{key} }{qw(id name)}; # NOT OK

    # Hash subset
    my %hash = $hash->{key}->%{qw(id name)};   # OK
    my %hash = @$hashref{qw(id name)};         # OK
    my %hash = %{ $hash->{key} }{qw(id name)}; # NOT OK

    # Scalar deref
    my $val = $hash->{key}->$*;                # OK
    my $val = $$scalarref;                     # OK
    my $val = ${ $hash->{key} };               # NOT OK

    # Code deref with arguments
    $hash->{key}->(@args);                     # OK
    &$coderef(@args);                          # OK
    &{ $hash->{key} }(@args);                  # NOT OK

    # Code deref without arguments
    $hash->{key}->&*;                          # OK
    &$coderef;                                 # OK
    &{ $hash->{key}} };                        # NOT OK

