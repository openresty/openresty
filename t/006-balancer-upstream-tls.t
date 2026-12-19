# vim:set ft= ts=4 sw=4 et fdm=marker:

use Test::Nginx::Socket::Lua;
use File::Temp qw(tempdir);
use IPC::Run ();

my $directory = tempdir(CLEANUP => 1);
$ENV{TEST_NGINX_UPSTREAM_TLS_CERT} = "$directory/cert.pem";
$ENV{TEST_NGINX_UPSTREAM_TLS_KEY} = "$directory/key.pem";

my ($output, $errors);
IPC::Run::run [
    'openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
    '-keyout', $ENV{TEST_NGINX_UPSTREAM_TLS_KEY},
    '-out', $ENV{TEST_NGINX_UPSTREAM_TLS_CERT},
    '-days', '1', '-subj', '/CN=localhost',
], \undef, \$output, \$errors
    or die "Cannot generate upstream TLS certificate: $errors";

repeat_each(1);
plan tests => repeat_each() * (blocks() * 3 + 1);

no_long_string();
log_level('info');

our $HttpConfig = <<'_EOC_';
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_2;
        ssl_certificate "$TEST_NGINX_UPSTREAM_TLS_CERT";
        ssl_certificate_key "$TEST_NGINX_UPSTREAM_TLS_KEY";

        location / {
            return 200 "$https:$connection_requests\n";
        }

        location = /protocol {
            return 200 "$https:$ssl_protocol\n";
        }
    }

    upstream backend {
        server 0.0.0.1;

        balancer_by_lua_block {
            local balancer = require "ngx.balancer"
            local port = $TEST_NGINX_RAND_PORT_1
            if ngx.var.arg_plain then
                port = $TEST_NGINX_RAND_PORT_2
            end

            local ok, err = balancer.set_current_peer("127.0.0.1", port)
            assert(ok, err)

            ok, err = balancer.set_upstream_tls(true)
            assert(ok, err)
        }

        keepalive 64;
        keepalive_requests 1000;
        keepalive_timeout 60s;
    }
_EOC_

add_block_preprocessor(sub {
    my $block = shift;
    $block->set_value("http_config", $HttpConfig);
});

run_tests();

__DATA__

=== TEST 1: static HTTP proxy target can enable upstream TLS
--- config
    location = /t {
        proxy_pass http://backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
--- request
GET /t
--- error_code: 200
--- response_body
on:1
--- no_error_log
[error]



=== TEST 2: upgraded TLS connections are reused by upstream keepalive
--- config
    location = /t {
        content_by_lua_block {
            for i = 1, 3 do
                local res = ngx.location.capture("/proxy")
                ngx.print(res.status, ": ", res.body)
            end
        }
    }

    location = /proxy {
        internal;
        proxy_pass http://backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
--- request
GET /t
--- error_code: 200
--- response_body
200: on:1
200: on:2
200: on:3
--- no_error_log
[error]



=== TEST 3: unnamed location inherits the HTTP proxy TLS context
--- config
    location = /t {
        proxy_pass http://backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";

        if ($arg_nested) {
            set $nested 1;
        }
    }
--- request
GET /t?nested=1
--- error_code: 200
--- response_body
on:1
--- no_error_log
[error]



=== TEST 4: HTTP proxy TLS upgrade honors location SSL options
--- config
    location = /t {
        proxy_pass http://backend/protocol;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_ssl_protocols TLSv1.2;
        proxy_ssl_ciphers HIGH;
        proxy_ssl_server_name on;
        proxy_ssl_name localhost;
    }
--- request
GET /t
--- error_code: 200
--- response_body
on:TLSv1.2
--- no_error_log
[error]



=== TEST 5: TLS to a plain HTTP backend returns 502 without crashing
--- config
    location = /t {
        proxy_pass http://backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_connect_timeout 1s;
        proxy_read_timeout 1s;
    }
--- request
GET /t?plain=1
--- error_code: 502
--- response_body_like: 502 Bad Gateway
--- error_log
SSL_do_handshake() failed
--- no_error_log
[alert]



=== TEST 6: variable HTTP proxy targets still initialize the SSL context
--- config
    location = /t {
        set $target backend;
        proxy_pass http://$target;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
--- request
GET /t
--- error_code: 200
--- response_body
on:1
--- no_error_log
[error]
