#!/bin/sh
# Runs inside the ss-db container (postgres:18-alpine) to initialize PGDATA
# safely for a stock Android kernel without CONFIG_SYSVIPC, then start postgres.
#
# INVARIANT: never enable xtrace here. The password arrives in the
# environment, and `set -x` printed it into run.log (twice) on the device.
set -eu

: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"

PGUSER="${POSTGRES_USER:-postgres}"
PGDATABASE="${POSTGRES_DB:-comentario}"
PGPORT="${POSTGRES_PORT:-5432}"
PGDATA="${PGDATA:-/var/lib/postgresql/18/docker}"

case "$PGUSER" in *[!A-Za-z0-9_]*) echo "POSTGRES_USER must be [A-Za-z0-9_]" >&2; exit 1 ;; esac
case "$PGDATABASE" in *[!A-Za-z0-9_]*) echo "POSTGRES_DB must be [A-Za-z0-9_]" >&2; exit 1 ;; esac
case "$PGPORT" in *[!0-9]*|'') echo "POSTGRES_PORT must be numeric" >&2; exit 1 ;; esac

export PGDATA

PG_BIN=$(dirname "$(command -v postgres || echo /usr/local/bin/postgres)")
[ -x "$PG_BIN/initdb" ] || PG_BIN=/usr/local/bin

log() { printf '[*] %s\n' "$*"; }

mkdir -p "$(dirname "$PGDATA")" "$PGDATA" /var/run/postgresql

# A recursive chown of the whole cluster on every start is a long walk once the
# database has thousands of files. Only fix ownership when it is actually wrong.
if [ "$(stat -c %u:%g "$PGDATA")" != "$(id -u postgres):$(id -g postgres)" ]; then
    log "Fixing ownership of $PGDATA..."
    chown -R postgres:postgres "$(dirname "$PGDATA")"
fi
chown postgres:postgres /var/run/postgresql
chmod 700 "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
    if [ -n "$(ls -A "$PGDATA" 2>/dev/null)" ]; then
        echo "PGDATA is non-empty but has no PG_VERSION; refusing to initdb over it" >&2
        exit 1
    fi
    log "Initializing a new cluster in $PGDATA..."
    pwfile=$(mktemp)
    trap 'rm -f "$pwfile"' EXIT
    printf '%s' "$POSTGRES_PASSWORD" > "$pwfile"
    chown postgres:postgres "$pwfile"
    chmod 600 "$pwfile"
    # Host auth is scram from the start: initdb's default `trust` host line
    # would shadow any scram line appended after it (first match wins).
    su -s /bin/sh postgres -c \
        "$PG_BIN/initdb -D '$PGDATA' --username='$PGUSER' --pwfile='$pwfile' --encoding=UTF8 --locale=C.UTF-8 --auth-local=trust --auth-host=scram-sha-256"
    rm -f "$pwfile"
    trap - EXIT
fi

conf="$PGDATA/postgresql.conf"
hba="$PGDATA/pg_hba.conf"

# Settings live in an included file rewritten on every start. Baking them into
# postgresql.conf once left postgres on a stale port after .env changed, while
# manage.sh waited on the new one.
if grep -Fq "# --- secret-station termux-arm64 ---" "$conf"; then
    # Migrate the old inline block away (it was always appended at EOF).
    sed -i '/^# --- secret-station termux-arm64 ---$/,$d' "$conf"
fi
if ! grep -Eq "^include_if_exists[[:space:]]*=[[:space:]]*'secret-station\.conf'" "$conf"; then
    printf "\ninclude_if_exists = 'secret-station.conf'\n" >> "$conf"
fi
cat > "$PGDATA/secret-station.conf" <<EOF
# Managed by init-postgres.sh; rewritten on every start.
listen_addresses = '127.0.0.1'
port = ${PGPORT}
shared_memory_type = mmap
dynamic_shared_memory_type = mmap
max_connections = 50
shared_buffers = 64MB
EOF

# initdb writes `host ... 127.0.0.1/32 trust`; normalize existing clusters too.
# BRE (not -E): BusyBox sed's extended-regex support varies by build.
ensure_hba_scram() {
    sed -i "s|^\(host[[:space:]]\{1,\}all[[:space:]]\{1,\}all[[:space:]]\{1,\}$2\)[[:space:]]\{1,\}trust[[:space:]]*$|\1 scram-sha-256|" "$hba"
    grep -Eq "^host[[:space:]]+all[[:space:]]+all[[:space:]]+$2[[:space:]]+scram-sha-256" "$hba" \
        || printf 'host all all %s scram-sha-256\n' "$1" >> "$hba"
}
ensure_hba_scram 127.0.0.1/32 '127\.0\.0\.1/32'
ensure_hba_scram ::1/128 '::1/128'

chown postgres:postgres "$conf" "$hba" "$PGDATA/secret-station.conf"

log "Starting PostgreSQL on 127.0.0.1:${PGPORT}..."
# exec inside su so PG_PID is postgres itself, not su's shell: the TERM trap
# must reach the server for a fast shutdown.
su -s /bin/sh postgres -c "exec $PG_BIN/postgres -D '$PGDATA'" &
PG_PID=$!
# If any setup step below fails, `set -e` exits this script while postgres keeps
# running as an orphan (chroot-distro then reports untracked guest processes).
# Tear the server down on the way out, whatever the reason.
cleanup() {
    if [ -n "${PG_PID:-}" ] && kill -0 "$PG_PID" 2>/dev/null; then
        kill -TERM "$PG_PID" 2>/dev/null || true
        wait "$PG_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 143' TERM INT

i=0
until pg_isready -h 127.0.0.1 -p "$PGPORT" >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 30 ] || ! kill -0 "$PG_PID" 2>/dev/null; then
        echo "postgres did not become ready" >&2
        kill -TERM "$PG_PID" 2>/dev/null || true
        wait "$PG_PID" || true
        exit 1
    fi
    sleep 1
done

# .env is the source of truth for the superuser password: re-apply it on every
# start (local socket is trust) so editing POSTGRES_PASSWORD does not silently
# leave the cluster on the old one. The password goes over stdin, never argv.
role_sql=$(printf '%s' "$PGUSER" | sed 's/"/""/g')
pw_sql=$(printf '%s' "$POSTGRES_PASSWORD" | sed "s/'/''/g")
printf 'ALTER ROLE "%s" PASSWORD %s;\n' "$role_sql" "'$pw_sql'" \
    | su -s /bin/sh postgres -c "$PG_BIN/psql -X -q -v ON_ERROR_STOP=1 -U '$PGUSER' -d postgres -p '$PGPORT' -f -"

rc=0
wait "$PG_PID" || rc=$?
PG_PID=""
exit "$rc"
