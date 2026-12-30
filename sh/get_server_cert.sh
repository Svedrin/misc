#!/bin/bash
#
# Retrieve the certificate of an HTTPS server that uses a self-signed cert,
# and print an nginx config snippet that makes nginx verify the upstream
# against exactly that cert.
#
# The cert is NOT validated when retrieving it, so compare the fingerprint
# (printed on stderr) if you don't trust the network in between.
#
# Before anything is output, the script connects again the way nginx will do
# it: trusting only this cert, sending proxy_ssl_name as SNI and verifying the
# cert against it. If that fails, there is an error instead of a snippet.

set -e
set -u
set -o pipefail

NGINX_DIR="/etc/nginx"
TIMEOUT=15

JUMPHOST=""
OUTFILE=""
URL=""

function usage () {
    echo "Usage: $0 [-J <jumphost>] [-o <outfile>] https://<host>[:<port>][/<path>]"
    echo
    echo "  -J <jumphost>  Connect through an SSH session to <jumphost>"
    echo "  -o <outfile>   Write the cert to <outfile> and the nginx snippet to stdout."
    echo "                 Without -o, the cert goes to stdout and the snippet to stderr."
    echo "  -h, --help     Show this help"
    echo
    echo "The port defaults to 443. IPv6 addresses need brackets: https://[::1]:443"
}

function die () {
    echo "Error: $*" >&2
    exit 1
}

function cleanup () {
    if [ -S "$TEMP_DIR/ctl" ]; then
        ssh -S "$TEMP_DIR/ctl" -O exit -- "$JUMPHOST" 2>/dev/null || /bin/true
    fi
    rm -rf "$TEMP_DIR"
}

# Prints all names the cert in $CERT was issued for: DNS SANs first, then the CN.
function cert_names () {
    <<<"$CERT" openssl x509 -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/^ *DNS://p' || /bin/true
    <<<"$CERT" openssl x509 -noout -subject -nameopt multiline \
        | sed -n 's/^ *commonName *= //p'
}

# Runs s_client, sending $1 as SNI. Any other arguments are passed on.
function tls_connect () {
    local SNI_ARGS=(-servername "$1")
    # SNI must not be sent for IP addresses (and nginx doesn't do so either)
    if [[ "$1" =~ ^\[|^[0-9.]+$ ]]; then
        SNI_ARGS=(-noservername)
    fi
    shift
    timeout "$TIMEOUT" openssl s_client "${CONNECT_ARGS[@]}" "${SNI_ARGS[@]}" "$@" \
        </dev/null >"$TEMP_DIR/out" 2>"$TEMP_DIR/err"
}

# Checks if nginx will accept the server when using $1 as proxy_ssl_name.
# The options mirror nginx's defaults for proxy_ssl_*.
function nginx_accepts () {
    tls_connect "$1" \
        -CAfile "$TEMP_DIR/cert.pem" -no-CApath -no-CAstore \
        -verify 1 -verify_return_error -verify_hostname "$1" \
        -min_protocol TLSv1.2 \
        && grep -q 'Verify return code: 0 (ok)' "$TEMP_DIR/out"
}

# Prints the first name that nginx will accept, preferring $HOST.
function find_ssl_name () {
    local NAME
    while read -r NAME; do
        # The names come from an unverified cert, don't let it inject config.
        # This also skips wildcards, which can't be used as proxy_ssl_name.
        if ! [[ "$NAME" =~ ^[A-Za-z0-9_]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]]; then
            continue
        fi
        if nginx_accepts "$NAME"; then
            echo "$NAME"
            return 0
        fi
        echo "Tried proxy_ssl_name $NAME: $(grep -m1 'verify error' "$TEMP_DIR/err" \
            || echo "TLS handshake failed")" >&2
    done < <( (echo "$HOST"; cert_names) | awk '!seen[$0]++')
    return 1
}

function print_snippet () {
    <<SNIPPET cat
proxy_ssl_verify                on;
proxy_ssl_server_name           on;
proxy_ssl_name                  $SSL_NAME;
proxy_ssl_trusted_certificate   $CERT_PATH;
SNIPPET
}

while [ -n "${1:-}" ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;

        -J)
            JUMPHOST="${2:?"-J needs a jumphost"}"
            shift       # params with args need an extra shift
            ;;

        -o)
            OUTFILE="${2:?"-o needs a file name"}"
            shift
            ;;

        -*)
            echo "Unknown option $1, see --help" >&2
            exit 3
            ;;

        *)
            if [ -n "$URL" ]; then
                echo "Only one URL can be specified, see --help" >&2
                exit 3
            fi
            URL="$1"
            ;;
    esac
    shift
done

if [ -z "$URL" ]; then
    usage >&2
    exit 3
fi

for TOOL in openssl ssh; do
    if ! which "$TOOL" >/dev/null; then
        echo "$TOOL is missing -> abort" >&2
        exit 4
    fi
done

if ! [[ "$URL" =~ ^https://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_]([A-Za-z0-9._-]*[A-Za-z0-9])?)(:([0-9]+))?([/?#].*)?$ ]]; then
    die "invalid URL '$URL', expected https://<host>[:<port>][/<path>]"
fi
HOST="${BASH_REMATCH[1]}"
PORT="${BASH_REMATCH[4]:-443}"

# Location of the cert in the nginx config. Files that are written somewhere
# below $NGINX_DIR stay where they are, others are expected to be copied there.
# Relative paths keep their directories: ssl/foo.pem -> $NGINX_DIR/ssl/foo.pem
if [ -n "$OUTFILE" ]; then
    CERT_PATH="$(realpath -m -s -- "$OUTFILE")"
    if [[ "$CERT_PATH" != "$NGINX_DIR/"* ]] && [[ "$OUTFILE" != /* ]]; then
        CERT_PATH="$(realpath -m -s -- "$NGINX_DIR/$OUTFILE")"
    fi
    # Absolute paths elsewhere, or relative ones that leave $NGINX_DIR using ..
    if [[ "$CERT_PATH" != "$NGINX_DIR/"* ]]; then
        CERT_PATH="$NGINX_DIR/$(basename -- "$OUTFILE")"
    fi
    if ! [[ "$CERT_PATH" =~ ^[A-Za-z0-9/._+@-]+$ ]]; then
        die "'$CERT_PATH' contains characters that are not safe in an nginx config"
    fi
fi

TEMP_DIR="$(mktemp -d)"
trap cleanup EXIT

if [ -n "$JUMPHOST" ]; then
    # Forward a unix socket rather than a TCP port, so we can't run into port
    # conflicts. ssh -f only returns once the forwarding is set up, and cleanup
    # terminates the session, so there's nothing to wait for.
    ssh -f -N -M -S "$TEMP_DIR/ctl" \
        -o ExitOnForwardFailure=yes \
        -L "$TEMP_DIR/sock:$HOST:$PORT" \
        -- "$JUMPHOST" >&2 || die "could not connect to jumphost $JUMPHOST"
    CONNECT_ARGS=(-unix "$TEMP_DIR/sock")
else
    CONNECT_ARGS=(-connect "$HOST:$PORT")
fi

# s_client may fail even though we got the cert, so only check if there is a
# cert in its output.
tls_connect "$HOST" || /bin/true

if ! CERT="$(openssl x509 -in "$TEMP_DIR/out" 2>/dev/null)"; then
    cat "$TEMP_DIR/err" >&2
    die "could not retrieve a certificate from $HOST:$PORT"
fi
echo "$CERT" > "$TEMP_DIR/cert.pem"

if ! SSL_NAME="$(find_ssl_name)"; then
    <<<"$CERT" openssl x509 -noout -subject -issuer -dates >&2
    die "nginx would not accept this server with any name in its cert, so there is no working config"
fi

<<<"$CERT" openssl x509 -noout -fingerprint -sha256 >&2

if [ -n "$OUTFILE" ]; then
    echo "$CERT" > "$OUTFILE"
    print_snippet
else
    CERT_PATH="$NGINX_DIR/$SSL_NAME.pem"
    echo "$CERT"
    print_snippet >&2
fi
