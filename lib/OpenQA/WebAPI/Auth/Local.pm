# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Auth::Local;
use Mojo::Base -signatures;

use Carp 'croak';
use Crypt::PRNG qw(random_string);
use Exporter 'import';
use Mojo::Util qw(encode secure_compare);
use OpenQA::Log 'log_warning';

our @EXPORT_OK = qw(hash_password verify_password validate_password MAX_PASSWORD_BYTES);

use constant MAX_PASSWORD_BYTES => 72;

sub validate_password ($password, $username = undef) {
    return 'Password must be at least 8 characters' if !defined $password || length $password < 8;

    my $bytes = utf8::is_utf8($password) ? encode('UTF-8', $password) : $password;
    return 'Password must be at most ' . MAX_PASSWORD_BYTES . ' bytes' if length $bytes > MAX_PASSWORD_BYTES;

    return 'Password cannot be whitespace only' if $password =~ /^\s*$/;

    return 'Password cannot match username' if defined $username && $username eq $password;

    return undef;
}

sub hash_password ($pw) {
    croak 'Password is required' unless $pw;
    $pw = encode('UTF-8', $pw) if utf8::is_utf8($pw);
    croak 'Password must be at most ' . MAX_PASSWORD_BYTES . ' bytes' if length $pw > MAX_PASSWORD_BYTES;
    my $hash = _crypt($pw, '$2b$12$' . random_string(22));
    return $hash if $hash =~ /^\$2b\$12\$/;
    log_warning 'crypt() supports no bcrypt hashes, hashing the password with SHA-512 instead';
    $hash = _crypt($pw, '$6$' . random_string(16));
    croak 'crypt() supports neither bcrypt nor SHA-512 hashes' unless $hash =~ /^\$6\$/;
    return $hash;
}

sub verify_password ($pw, $hash) {
    return 0 unless $pw && $hash && $hash =~ /^\$(?:2[aby]\$|6\$)/;
    $pw = encode('UTF-8', $pw) if utf8::is_utf8($pw);
    return secure_compare(_crypt($pw, $hash) // '', $hash);
}

sub _crypt ($pw, $setting) { return crypt $pw, $setting }

sub auth_setup ($server) {
    return;
}

sub auth_logout ($c) {
    delete $c->session->{user};
    delete $c->session->{user_id};
    return;
}

sub auth_login ($c) {
    if ($c->req->method eq 'GET') {
        $c->render('main/login');
        return (manual => 1);
    }

    return (error => 'Bad CSRF token!') unless $c->valid_csrf;

    my $username = $c->param('username');
    my $password = $c->param('password');

    if ($username && $password) {
        my $user = $c->schema->resultset('Users')->find({username => $username, provider => 'Local'});
        my $stored = $user && !$user->is_deleted ? $user->password : undef;
        my $valid = verify_password($password, $stored // _dummy_hash());
        if ($user && !$user->is_deleted && $stored && $valid) {
            $c->session->{user} = $user->username;
            $c->session->{user_id} = $user->id;
            return (error => 0);
        }
    }

    return (error => 'Invalid username or password');
}

my $DUMMY_HASH;

sub _dummy_hash () { $DUMMY_HASH //= hash_password(random_string(32)) }

1;
