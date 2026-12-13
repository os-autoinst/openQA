# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Plugin::REST;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Scalar::Util 'blessed';
use Carp 'croak';

sub register ($self, $app, $config) {
    # special anchor tag with data-method
    $app->helper(
        action_link => sub ($c, $method, $content, @args) {
            my $url = $content;
            return '' unless $c->is_operator;
            croak 'url is not a url' unless blessed $url && $url->isa('Mojo::URL');
            return $c->tag('a', href => $url, 'data-method' => $method, @args);
        });

    # special anchor tag for post links
    $app->helper(link_post => sub ($c, @args) { $c->action_link('post', @args) });

    $app->hook(
        before_dispatch => sub ($c) {
            my $req = $c->req;
            # Make original url available for signature verification
            $c->stash(_original_url => $req->url->clone);

            # Support legacy clients using query parameters for non GET requests
            # We allowed everything in the past, but need to restrict the
            # OpenAPI spec to use its features and avoid extra code
            if ($req->method =~ m/^(POST|PUT|PATCH)$/ && $req->url->path->contains('/api/v1')) {
                my $query = $req->query_params;
                if (@{$query->names}) {
                    my $method = $req->method;
                    my $path = $req->url->path;
                    #print STDERR "!!!!!!!!!!! [$method $path] removing query parameter(s) (@{$query->names})\n";
                    $req->body_params->merge($query);
                    $req->url->query(Mojo::Parameters->new);
                    if (  !$req->headers->content_type
                        || $req->headers->content_type eq 'application/x-www-form-urlencoded')
                    {
                        $req->headers->content_type('application/x-www-form-urlencoded');
                        my $existing = $req->body;
                        my $new_body
                          = length $existing
                          ? "$existing&" . $query->to_string
                          : $query->to_string;
                        $req->body($new_body);
                    }
                }
            }

            # Map deprecated "format" parameter to "_format" for content negotiation
            # and allow "_method" parameter to override request method.
            for my $params ($req->query_params, $req->body_params) {
                my $formats = $params->every_param('format');
                next unless @$formats;
                $params->remove('format');
                unless (@{$params->every_param('_format')}) {
                    $params->append(_format => $_) for @$formats;
                }
            }


            return unless my $method = $req->param('_method');
            $req->method($method);
        });
}

1;
