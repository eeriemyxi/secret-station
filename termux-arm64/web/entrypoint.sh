#!/bin/sh
# Runs Comentario, Caddy, and ntai inside one container.
# Keeps all processes bound cleanly and tears down all three on INT/TERM.
set -eu

: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
: "${BASE_URL:?BASE_URL is required}"

POSTGRES_HOST="${POSTGRES_HOST:-127.0.0.1}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
COMENTARIO_PORT="${COMENTARIO_PORT:-18080}"
NTAI_PORT="${NTAI_PORT:-18081}"
HTTP_PORT="${HTTP_PORT:-8080}"
CADDY_LISTEN="${CADDY_LISTEN:-:${HTTP_PORT}}"
COMENTARIO_XSRF_SECRET="${COMENTARIO_XSRF_SECRET:-change-this-to-a-random-30-plus-char-string}"

export PORT="${COMENTARIO_PORT}"
export HOST="${HOST:-127.0.0.1}"

mkdir -p /data /data/config

# Render Comentario secrets.yaml
sed \
    -e "s|__POSTGRES_HOST__|${POSTGRES_HOST}|g" \
    -e "s|__POSTGRES_PORT__|${POSTGRES_PORT}|g" \
    -e "s|__POSTGRES_PASSWORD__|${POSTGRES_PASSWORD}|g" \
    -e "s|__COMENTARIO_XSRF_SECRET__|${COMENTARIO_XSRF_SECRET}|g" \
    /etc/comentario/secrets.yaml.tmpl > /data/secrets.yaml
chmod 600 /data/secrets.yaml

# Render Caddyfile
sed \
    -e "s|__CADDY_LISTEN__|${CADDY_LISTEN}|g" \
    -e "s|__COMENTARIO_PORT__|${COMENTARIO_PORT}|g" \
    -e "s|__NTAI_PORT__|${NTAI_PORT}|g" \
    /etc/caddy/Caddyfile.tmpl > /data/Caddyfile

/opt/comentario/comentario --secrets /data/secrets.yaml &
comentario_pid=$!

caddy run --config /data/Caddyfile --adapter caddyfile &
caddy_pid=$!

ntai_bin="${HOME:-/root}/.local/bin/ntai"
if [ ! -x "$ntai_bin" ]; then
    ntai_bin="$(command -v ntai || true)"
fi
[ -n "$ntai_bin" ] || { echo "ntai binary not found" >&2; exit 1; }
"$ntai_bin" web --port "${NTAI_PORT}" &
ntai_pid=$!

stopping=0
cleanup() {
    stopping=1
    kill -TERM "$comentario_pid" "$caddy_pid" "$ntai_pid" 2>/dev/null || true
}
trap cleanup INT TERM

# If any process dies, stop the others and fail so the supervisor notices.
while kill -0 "$comentario_pid" 2>/dev/null && \
      kill -0 "$caddy_pid" 2>/dev/null && \
      kill -0 "$ntai_pid" 2>/dev/null; do
    sleep 1
done

cleanup
wait "$comentario_pid" "$caddy_pid" "$ntai_pid" 2>/dev/null || true
[ "$stopping" = 1 ] && exit 0
exit 1
