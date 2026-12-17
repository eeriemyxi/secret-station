#!/bin/sh
# Runs inside the ss-db container (postgres:18-alpine) to initialize PGDATA
# safely for a stock Android kernel without CONFIG_SYSVIPC, then start postgres.
set -eux

: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"

PGUSER="${POSTGRES_USER:-postgres}"
PGPORT="${POSTGRES_PORT:-5432}"
PGDATA="${PGDATA:-/var/lib/postgresql/18/docker}"
PG_BIN="/usr/local/bin"

export PGDATA

mkdir -p "$(dirname "$PGDATA")" "$PGDATA" /var/run/postgresql
chown -R postgres:postgres "$(dirname "$PGDATA")" /var/run/postgresql
chmod 700 "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
    pwfile=$(mktemp)
    trap 'rm -f "$pwfile"' EXIT
    printf '%s' "$POSTGRES_PASSWORD" > "$pwfile"
    chown postgres:postgres "$pwfile"
    chmod 600 "$pwfile"

    su -s /bin/sh postgres -c \
        "$PG_BIN/initdb -D '$PGDATA' --username='$PGUSER' --pwfile='$pwfile' --encoding=UTF8 --locale=C.UTF-8"
    rm -f "$pwfile"
    trap - EXIT
fi

conf="$PGDATA/postgresql.conf"
hba="$PGDATA/pg_hba.conf"

# Append Android-safe settings idempotently (last setting wins in postgresql.conf).
marker="# --- secret-station termux-arm64 ---"
if ! grep -Fq "$marker" "$conf"; then
    cat >> "$conf" <<EOF

$marker
listen_addresses = '127.0.0.1'
port = ${PGPORT}
shared_memory_type = mmap
dynamic_shared_memory_type = mmap
max_connections = 50
shared_buffers = 64MB
EOF
fi

if ! grep -Fq "127.0.0.1/32" "$hba"; then
    printf 'host all all 127.0.0.1/32 scram-sha-256\n' >> "$hba"
fi

chown postgres:postgres "$conf" "$hba"

exec su -s /bin/sh postgres -c "$PG_BIN/postgres -D '$PGDATA'"
