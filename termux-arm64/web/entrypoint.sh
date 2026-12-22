#!/bin/sh
# Runs Comentario, Caddy, and ntai inside one container.
# Keeps all processes bound cleanly and tears down all three on INT/TERM.
set -eu

mkdir -p /data /data/config

# manage.sh writes the web tier's settings and secrets to the /data bind as a
# 0600 file, so they never appear on the container command line. Direct
# chroot-distro runs without it fall back to the image environment.
if [ -f /data/secret-station.env ]; then
    set -a
    # shellcheck disable=SC1091
    . /data/secret-station.env
    set +a
fi

: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
: "${BASE_URL:?BASE_URL is required}"

POSTGRES_HOST="${POSTGRES_HOST:-127.0.0.1}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
POSTGRES_USER="${POSTGRES_USER:-postgres}"
POSTGRES_DB="${POSTGRES_DB:-comentario}"
COMENTARIO_PORT="${COMENTARIO_PORT:-18080}"
NTAI_PORT="${NTAI_PORT:-18081}"
HTTP_PORT="${HTTP_PORT:-8080}"
CADDY_LISTEN="${CADDY_LISTEN:-:${HTTP_PORT}}"
COMENTARIO_XSRF_SECRET="${COMENTARIO_XSRF_SECRET:-change-this-to-a-random-30-plus-char-string}"

export BASE_URL
export PORT="${COMENTARIO_PORT}"
export HOST="${HOST:-127.0.0.1}"

# Escape sed replacement metacharacters so values with `&`, `|` or a backslash
# are substituted literally, and escape YAML double-quoted scalars.
sed_escape() { printf '%s' "$1" | sed 's/[&|\\]/\\&/g'; }
yaml_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
postgres_host_sed=$(sed_escape "$(yaml_escape "$POSTGRES_HOST")")
postgres_port_sed=$(sed_escape "$POSTGRES_PORT")
postgres_user_sed=$(sed_escape "$(yaml_escape "$POSTGRES_USER")")
postgres_db_sed=$(sed_escape "$(yaml_escape "$POSTGRES_DB")")
postgres_password_sed=$(sed_escape "$(yaml_escape "$POSTGRES_PASSWORD")")
xsrf_secret_sed=$(sed_escape "$(yaml_escape "$COMENTARIO_XSRF_SECRET")")
caddy_listen_sed=$(sed_escape "$CADDY_LISTEN")

# Render Comentario secrets.yaml
sed \
    -e "s|__POSTGRES_HOST__|${postgres_host_sed}|g" \
    -e "s|__POSTGRES_PORT__|${postgres_port_sed}|g" \
    -e "s|__POSTGRES_USER__|${postgres_user_sed}|g" \
    -e "s|__POSTGRES_DB__|${postgres_db_sed}|g" \
    -e "s|__POSTGRES_PASSWORD__|${postgres_password_sed}|g" \
    -e "s|__COMENTARIO_XSRF_SECRET__|${xsrf_secret_sed}|g" \
    /etc/comentario/secrets.yaml.tmpl > /data/secrets.yaml
chmod 600 /data/secrets.yaml

# Render Caddyfile
sed \
    -e "s|__CADDY_LISTEN__|${caddy_listen_sed}|g" \
    -e "s|__COMENTARIO_PORT__|${COMENTARIO_PORT}|g" \
    -e "s|__NTAI_PORT__|${NTAI_PORT}|g" \
    /etc/caddy/Caddyfile.tmpl > /data/Caddyfile

/opt/comentario/comentario --secrets /data/secrets.yaml &
comentario_pid=$!

caddy run --config /data/Caddyfile --adapter caddyfile &
caddy_pid=$!

ntai_bin="/root/.local/bin/ntai"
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
