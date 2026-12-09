#!/usr/bin/env bash
#
# Verify a Mikywalk VPS deployment, layer by layer.
#
#   sudo bash deploy/verify.sh
#
# Every check prints PASS, FAIL or SKIP, and the script exits non-zero if any
# check failed. Run it as the last step of a deploy and as the first step of a
# diagnosis: the first FAIL is the layer that is broken, and everything below it
# is a consequence.
#
# It is deliberately read-only. It changes nothing, so it is safe to run on a box
# you are still unsure about.
#
# Override the defaults from the environment if the names ever change:
#   BACKEND_HOST=... MAPS_HOST=... MAPS_FILE=... bash deploy/verify.sh

set -uo pipefail

BACKEND_HOST="${BACKEND_HOST:-backend.thomasfeyens.be}"
MAPS_HOST="${MAPS_HOST:-maps.thomasfeyens.be}"
MAPS_FILE="${MAPS_FILE:-benelux.pmtiles}"
MAPS_ROOT="${MAPS_ROOT:-/srv/maps}"
CADDYFILE="${CADDYFILE:-/etc/caddy/Caddyfile}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_DIR="$REPO/backend"
ENV_FILE="${ENV_FILE:-$COMPOSE_DIR/.env}"

fails=0
skips=0

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; fails=$((fails + 1)); }
skip() { printf 'SKIP  %s\n' "$1"; skips=$((skips + 1)); }
note() { printf '      %s\n' "$1"; }

section() { printf '\n== %s ==\n' "$1"; }

# --- 1. Caddy binary -------------------------------------------------------
# 2.10 is the floor: basic_auth exists since 2.8, but 2.10 is the first release
# built on Go 1.24, which negotiates the X25519MLKEM768 hybrid post-quantum key
# exchange on TLS 1.3. On an older binary the whole config is rejected, the reload fails,
# and Caddy keeps serving whatever it was already serving — which on a fresh
# install is the default :80 hello page. Nothing listens on 443 and every HTTPS
# connection is refused.
section "Caddy binary"

if ! command -v caddy >/dev/null 2>&1; then
	fail "caddy is not installed"
else
	version="$(caddy version 2>/dev/null | awk '{print $1}' | sed 's/^v//')"
	if [ -z "$version" ]; then
		fail "caddy version printed nothing"
	elif [ "$(printf '%s\n2.10.0\n' "$version" | sort -V | head -1)" = "2.10.0" ]; then
		pass "caddy $version (>= 2.10, so basic_auth is understood and TLS 1.3 uses the PQ key exchange)"
	else
		fail "caddy $version is older than 2.10; the post-quantum TLS key exchange is unavailable"
		note "upgrade Caddy from dl.cloudsmith.io (see deploy/VPS.md section 6), then systemctl reload caddy"
	fi
fi

# --- 2. Caddy config -------------------------------------------------------
section "Caddy config"

if [ ! -r "$CADDYFILE" ]; then
	fail "$CADDYFILE is missing or unreadable"
elif caddy validate --config "$CADDYFILE" >/tmp/mikywalk-caddy-validate.log 2>&1; then
	pass "$CADDYFILE validates"
else
	fail "$CADDYFILE does not validate"
	note "the reason is in /tmp/mikywalk-caddy-validate.log:"
	tail -5 /tmp/mikywalk-caddy-validate.log | sed 's/^/      /'
fi

# --- 3. Caddy service ------------------------------------------------------
section "Caddy service"

if systemctl is-active --quiet caddy; then
	pass "caddy is running"
else
	fail "caddy is not running"
	note "systemctl status caddy; journalctl -u caddy -n 50 --no-pager"
fi

# --- 4. Listening sockets --------------------------------------------------
# A config that validates but was never loaded looks exactly like a firewall
# problem from outside. This is the check that tells them apart.
section "Listening sockets"

for port in 80 443; do
	if ss -ltnH 2>/dev/null | grep -q ":$port "; then
		pass "something is listening on :$port"
	else
		fail "nothing is listening on :$port"
	fi
done

# --- 5. DNS ----------------------------------------------------------------
section "DNS"

for host in "$BACKEND_HOST" "$MAPS_HOST"; do
	if getent hosts "$host" >/dev/null 2>&1; then
		pass "$host resolves to $(getent hosts "$host" | awk '{print $1}' | head -1)"
	else
		fail "$host does not resolve"
	fi
done

# --- 6. Map files ----------------------------------------------------------
# Caddy runs as the caddy user. A file that root can read and caddy cannot is a
# 403 that looks like a broken map, not a permissions problem.
section "Map files"

if [ ! -d "$MAPS_ROOT" ]; then
	fail "$MAPS_ROOT does not exist"
elif [ ! -f "$MAPS_ROOT/$MAPS_FILE" ]; then
	fail "$MAPS_ROOT/$MAPS_FILE does not exist"
	note "step 9 of deploy/VPS.md builds it with pmtiles extract"
elif ! sudo -u caddy test -r "$MAPS_ROOT/$MAPS_FILE" 2>/dev/null; then
	fail "the caddy user cannot read $MAPS_ROOT/$MAPS_FILE"
	note "chmod -R a+rX $MAPS_ROOT"
else
	pass "the caddy user can read $MAPS_ROOT/$MAPS_FILE"
fi

# --- 7. Containers ---------------------------------------------------------
section "Containers"

if ! command -v docker >/dev/null 2>&1; then
	fail "docker is not installed"
else
	running="$(cd "$COMPOSE_DIR" && docker compose ps --services --status running 2>/dev/null | sort | tr '\n' ' ')"
	for service in redis backend; do
		case " $running " in
		*" $service "*) pass "$service is running" ;;
		*) fail "$service is not running (running: ${running:-none})" ;;
		esac
	done

	container="$(cd "$COMPOSE_DIR" && docker compose ps -q backend 2>/dev/null)"
	if [ -n "$container" ]; then
		health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null)"
		case "$health" in
		healthy) pass "backend container is healthy" ;;
		none) skip "backend container has no healthcheck" ;;
		*) fail "backend container is $health" ;;
		esac
	fi
fi

# --- 8. Backend over loopback ---------------------------------------------
# Before the proxy, so a 502 from Caddy can be attributed to the app rather than
# to TLS.
section "Backend over loopback"

if curl -fsS --max-time 5 http://127.0.0.1:8000/health >/dev/null 2>&1; then
	pass "http://127.0.0.1:8000/health answers"
else
	fail "http://127.0.0.1:8000/health does not answer"
	note "cd $COMPOSE_DIR && docker compose logs --tail 50 backend"
fi

# --- 9. Backend over HTTPS -------------------------------------------------
section "Backend over HTTPS"

body="$(curl -fsS --max-time 10 "https://$BACKEND_HOST/health" 2>/dev/null)"
if [ -n "$body" ]; then
	pass "https://$BACKEND_HOST/health answers"
else
	fail "https://$BACKEND_HOST/health does not answer"
	note "journalctl -u caddy -n 50 --no-pager"
fi

# --- 10. Maps over HTTPS ---------------------------------------------------
# 206 is the whole point: a 200 means range requests are broken and the map will
# not load, even though the file is being served.
section "Maps over HTTPS"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
	-H 'Range: bytes=0-16383' "https://$MAPS_HOST/$MAPS_FILE" 2>/dev/null)"
case "$code" in
206) pass "range request on $MAPS_FILE answers 206" ;;
200) fail "range request on $MAPS_FILE answers 200; range support is broken" ;;
000) fail "https://$MAPS_HOST/$MAPS_FILE did not connect at all" ;;
*) fail "https://$MAPS_HOST/$MAPS_FILE answered $code" ;;
esac

# --- 11. Glyph cache validators -------------------------------------------
# MapLibre Native mishandles a 304 on glyphs and renders no text at all, so the
# font and sprite responses must carry no ETag and no Last-Modified.
section "Glyph cache validators"

font_url="https://$MAPS_HOST/fonts/Noto%20Sans%20Regular/0-255.pbf"
headers="$(curl -sI --max-time 10 "$font_url" 2>/dev/null)"
font_status="$(printf '%s' "$headers" | head -1 | awk '{print $2}')"

if [ "$font_status" = "200" ]; then
	if printf '%s' "$headers" | grep -qi '^etag:'; then
		fail "the font response carries an ETag; street names will not render"
	else
		pass "the font response carries no ETag"
	fi
elif [ "$font_status" = "404" ]; then
	skip "no font at $font_url (different basemaps-assets layout?)"
else
	fail "the font request answered ${font_status:-nothing}"
fi

# --- 12. Certificate -------------------------------------------------------
# "Caddy Local Authority" means the certificate is the internal CA, which no
# browser or phone will trust. That is the local Caddyfile, not this one.
section "Certificate"

issuer="$(echo | openssl s_client -connect "$BACKEND_HOST:443" -servername "$BACKEND_HOST" 2>/dev/null \
	| openssl x509 -noout -issuer 2>/dev/null)"

if [ -z "$issuer" ]; then
	fail "could not complete a TLS handshake with $BACKEND_HOST:443"
	note "journalctl -u caddy -n 50 --no-pager"
elif printf '%s' "$issuer" | grep -qi 'Caddy Local Authority'; then
	fail "$BACKEND_HOST is serving Caddy's internal CA, not a public certificate"
	note "the local backend/Caddyfile is loaded instead of deploy/Caddyfile"
else
	pass "$BACKEND_HOST certificate issuer: ${issuer#issuer=}"
fi

# --- 13. Post-quantum transport --------------------------------------------
# deploy/Caddyfile pins `protocols tls1.3`, and Caddy >= 2.10 (Go 1.24)
# negotiates the X25519MLKEM768 hybrid post-quantum key exchange on TLS 1.3.
# These checks fail loudly when a deploy lands on an older Caddy or a Caddyfile
# without the pin, so the post-quantum upgrade cannot be pushed half-way.
section "Post-quantum transport"

if grep -q 'protocols[[:space:]]\+tls1\.3' "$CADDYFILE" 2>/dev/null; then
	pass "$CADDYFILE pins TLS 1.3"
else
	fail "$CADDYFILE does not pin 'protocols tls1.3'"
	note "sudo cp $REPO/deploy/Caddyfile $CADDYFILE && sudo systemctl reload caddy"
fi

if echo | openssl s_client -connect "$BACKEND_HOST:443" -servername "$BACKEND_HOST" -tls1_2 >/dev/null 2>&1; then
	fail "TLS 1.2 is still accepted by $BACKEND_HOST"
	note "reload Caddy with the pinned Caddyfile: sudo systemctl reload caddy"
else
	pass "TLS 1.2 is refused"
fi

pq_group="$(echo | openssl s_client -connect "$BACKEND_HOST:443" -servername "$BACKEND_HOST" -tls1_3 2>/dev/null | grep -i 'Server Temp Key' || true)"
if printf '%s' "$pq_group" | grep -qi 'X25519MLKEM768'; then
	pass "TLS 1.3 negotiates the X25519MLKEM768 post-quantum key exchange"
elif [ -z "$pq_group" ]; then
	fail "could not complete a TLS 1.3 handshake with $BACKEND_HOST:443"
else
	fail "TLS 1.3 negotiated '${pq_group#*: }', not the post-quantum hybrid"
	note "needs Caddy >= 2.10 (Go 1.24): caddy version"
fi

# --- 14. JWT secret length -------------------------------------------------
# Tokens are HS512 since the post-quantum PR, and config.validate() refuses to
# boot below 64 bytes, so a box running a shorter secret has a backend that is
# down. Only the length is ever printed, never the value.
section "JWT secret (HS512)"

if [ ! -r "$ENV_FILE" ]; then
	skip "$ENV_FILE is missing or unreadable; cannot check the JWT_SECRET length"
elif ! grep -q '^JWT_SECRET=' "$ENV_FILE"; then
	fail "$ENV_FILE has no JWT_SECRET line"
else
	secret="$(sed -n 's/^JWT_SECRET=//p' "$ENV_FILE" | tail -1)"
	bytes="${#secret}"
	if [ "$bytes" -ge 64 ]; then
		pass "JWT_SECRET in $ENV_FILE is $bytes bytes (>= 64 required for HS512)"
	else
		fail "JWT_SECRET in $ENV_FILE is only $bytes bytes; HS512 needs >= 64 and the backend refuses to boot"
		note "rotate without printing it: JWT_SECRET=\$(python3 -c \"import secrets; print(secrets.token_urlsafe(48))\")"
		note "then: cd $COMPOSE_DIR && docker compose up -d"
	fi
fi

# --- Summary ---------------------------------------------------------------
printf '\n'
if [ "$fails" -eq 0 ]; then
	printf 'OK: every check passed'
	[ "$skips" -gt 0 ] && printf ' (%d skipped)' "$skips"
	printf '.\n'
	exit 0
fi

printf 'FAILED: %d check(s) failed' "$fails"
[ "$skips" -gt 0 ] && printf ', %d skipped' "$skips"
printf '.\n'
printf 'Start at the first FAIL above; everything after it is a consequence.\n'
exit 1
