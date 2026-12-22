#!/usr/bin/env bash
# High-level lifecycle manager for Secret Station on rooted ARM64 Termux.
set -euo pipefail

STACK_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$STACK_DIR/.." && pwd)"

# shellcheck source=lib/common.sh
. "$STACK_DIR/lib/common.sh"
# shellcheck source=lib/runtime_cd.sh
. "$STACK_DIR/lib/runtime_cd.sh"

load_versions

WEB_DATA_DIR="$STACK_DIR/_data/web"
BUNDLE_DIR="$STACK_DIR/_bundle"
DIST_DIR="$STACK_DIR/_dist"
DB_SEED_CONTAINER_NAME="ss-db-seed"
DB_SEED_ARCHIVE="$BUNDLE_DIR/ss-db.tar.xz"
DB_SEED_MANIFEST="$BUNDLE_DIR/ss-db.manifest"
DB_SHIM_STAMP="/usr/local/lib/sysv_shm_shim.src"
HOST_BACKUP_DIR="$REPO_ROOT/backups"
PGDATA_IN_CONTAINER="/var/lib/postgresql/18/docker"
BOOT_SERVICE_DST="/data/adb/service.d/secret-station.sh"

usage() {
    cat <<'EOF'
Usage: ./manage.sh <command> [args]

Commands:
  doctor                  Check Termux packages, root/su, kernel support, ports, and conflicts
  bootstrap               Install pinned runtime, prep Android host, create DB & web containers
  up                      Start DB, run migrations, start web (Hugo + Comentario + Caddy + ntai)
  down                    Stop web and DB containers cleanly and verify unmounts
  restart                 Stop and start the stack
  status                  Show containers, running sessions, listening ports, and HTTP probes
  logs [db|web] [-f]      Show or follow container run.log (default: web)
  shell [db|web]          Open interactive shell in ss-db or ss-web (default: web)
  site                    Rebuild Hugo site and sync updated /srv into ss-web (fast update)
  rebuild [--no-start]    Rebuild ss-web from Dockerfile and reinstall it
  psql                    Open psql shell in comentario database
  backup [dir]            Create pg_dumpall tarball compatible with root `just __restore`
  restore <file>          Restore a postgres-*.tar.gz dump (wipes current DB cluster)
  bundle                  Cache offline wheels, pristine DB seed, and web OCI tarball
  cache [status|prune [SIZE]]
                          Inspect or prune chroot-distro's build cache
  reset                   Wipe DB cluster + web _data and bring up a clean stack (keeps .env & backups)
  destroy [--purge-cache] Stop and remove containers and _data/ (backups/ kept)
  boot <install|uninstall|status>
                          Manage Magisk service.d auto-start script
EOF
}

build_args_from_versions() {
    printf '%s\n' \
        --build-arg "ALPINE_VERSION=${ALPINE_VERSION}" \
        --build-arg "HUGO_VERSION=${HUGO_VERSION}" \
        --build-arg "COMENTARIO_VERSION=${COMENTARIO_VERSION}" \
        --build-arg "COMENTARIO_AMD64_SHA256=${COMENTARIO_AMD64_SHA256}" \
        --build-arg "COMENTARIO_ARM64_SHA256=${COMENTARIO_ARM64_SHA256}" \
        --build-arg "PAPERMOD_COMMIT=${PAPERMOD_COMMIT}" \
        --build-arg "UV_VERSION=${UV_VERSION}" \
        --build-arg "UV_AARCH64_MUSL_SHA256=${UV_AARCH64_MUSL_SHA256}" \
        --build-arg "UV_X86_64_MUSL_SHA256=${UV_X86_64_MUSL_SHA256}" \
        --build-arg "NTAI_VERSION=${NTAI_VERSION}"
}

build_web_image() {
    local -a bargs
    mapfile -t bargs < <(build_args_from_versions)
    rt_build_image \
        "$WEB_IMAGE_TAG" \
        "$STACK_DIR/web/Dockerfile" \
        "$REPO_ROOT" \
        "${bargs[@]}"
}

db_shim_hash() {
    sha256sum "$STACK_DIR/db/sysv_shm_shim.c" | cut -d' ' -f1
}

# Compile the shim and wrap the postgres binary inside *name*. Needs network
# once for gcc/musl-dev; the result is stamped so later runs can skip it.
compile_db_shim() {
    local name="$1" want
    want=$(db_shim_hash)
    log "Compiling the SysV shm shim in $name..."
    rt_copy_to "$STACK_DIR/db/sysv_shm_shim.c" "$name" "/tmp/sysv_shm_shim.c"
    rt_run_isolated "$name" --entrypoint /bin/sh -- -c '
set -eu
apk add --no-cache gcc musl-dev
gcc -shared -fPIC /tmp/sysv_shm_shim.c -o /usr/local/lib/libsysv_shm_shim.so
chmod 755 /usr/local/lib/libsysv_shm_shim.so
apk del gcc musl-dev

PG_BIN=$(command -v postgres || find /usr -name postgres -type f 2>/dev/null | head -n1)
[ -n "$PG_BIN" ] || { echo "postgres binary not found" >&2; exit 1; }

if [ ! -f "${PG_BIN}.real" ]; then
    mv "$PG_BIN" "${PG_BIN}.real"
fi

cat <<"WRAP" > "$PG_BIN"
#!/bin/sh
export LD_PRELOAD=/usr/local/lib/libsysv_shm_shim.so
exec "$0.real" "$@"
WRAP
chmod 755 "$PG_BIN"
rm -f /tmp/sysv_shm_shim.c
'
    rt_exec_root "$name" -- sh -c "printf '%s\n' '$want' > $DB_SHIM_STAMP"
}

# Copy the current init script and rebuild the shim only when its source
# changed. The old code baked the shim at first install and never refreshed it.
refresh_db_payload() {
    local name="$1" want have
    rt_copy_to "$STACK_DIR/db/init-postgres.sh" "$name" "/usr/local/bin/init-postgres.sh"
    rt_exec_root "$name" -- chmod 755 /usr/local/bin/init-postgres.sh
    want=$(db_shim_hash)
    have=$(rt_exec_root "$name" -- sh -c "cat $DB_SHIM_STAMP 2>/dev/null || true" 2>/dev/null | tr -d '[:space:]')
    if [ "$want" != "$have" ]; then
        compile_db_shim "$name"
    fi
}

db_seed_is_current() {
    [ -f "$DB_SEED_ARCHIVE" ] && [ -f "$DB_SEED_MANIFEST" ] || return 1
    grep -Fxq "chroot_distro=${CHROOT_DISTRO_VERSION}" "$DB_SEED_MANIFEST" || return 1
    grep -Fxq "postgres_image=${POSTGRES_IMAGE}" "$DB_SEED_MANIFEST" || return 1
    grep -Fxq "shim_sha256=$(db_shim_hash)" "$DB_SEED_MANIFEST" || return 1
    grep -Fxq "init_sha256=$(sha256sum "$STACK_DIR/db/init-postgres.sh" | cut -d' ' -f1)" "$DB_SEED_MANIFEST" || return 1
    return 0
}

install_db_container() {
    if db_seed_is_current; then
        log "Restoring $DB_CONTAINER_NAME from offline archive $DB_SEED_ARCHIVE..."
        cd_env
        chroot-distro install --name "$DB_CONTAINER_NAME" "$DB_SEED_ARCHIVE"
        rt_state_invalidate
    else
        if [ -f "$DB_SEED_ARCHIVE" ]; then
            warn "Ignoring stale or unverified DB seed archive $DB_SEED_ARCHIVE; run './manage.sh bundle' to rebuild it."
        fi
        log "Installing $DB_CONTAINER_NAME from $POSTGRES_IMAGE..."
        rt_install_image "$DB_CONTAINER_NAME" "$POSTGRES_IMAGE"
        compile_db_shim "$DB_CONTAINER_NAME"
    fi
    refresh_db_payload "$DB_CONTAINER_NAME"
}

db_run_env_args() {
    printf '%s\0%s\0' \
        "-e" "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
        "-e" "POSTGRES_USER=${POSTGRES_USER}" \
        "-e" "POSTGRES_DB=${POSTGRES_DB}" \
        "-e" "POSTGRES_PORT=${POSTGRES_PORT}" \
        "-e" "PGDATA=${PGDATA_IN_CONTAINER}"
}

# Single-quote a value for a POSIX shell (the entrypoint sources the file).
sh_quote() {
    local s="$1"
    s=${s//\'/\'\\\'\'}
    printf "'%s'" "$s"
}

# Only what the web tier consumes is written to the /data bind as a 0600 file
# that the entrypoint sources. This keeps secrets off the container command
# line (the old code passed every .env key, POSTGRES_PASSWORD included) and
# uses the parsed environment rather than re-reading the file, so CRLF, inline
# comments and defaults cannot diverge from load_env.
write_web_env_file() {
    local out="$WEB_DATA_DIR/secret-station.env" key
    mkdir -p "$WEB_DATA_DIR"
    (
        umask 077
        for key in \
            BASE_URL \
            HTTP_PORT \
            POSTGRES_HOST \
            POSTGRES_PORT \
            POSTGRES_USER \
            POSTGRES_DB \
            POSTGRES_PASSWORD \
            COMENTARIO_XSRF_SECRET \
            COMENTARIO_PORT \
            NTAI_PORT \
            CADDY_LISTEN
        do
            printf '%s=%s\n' "$key" "$(sh_quote "${!key-}")"
        done
    ) > "$out"
    chmod 600 "$out"
}

run_migrations() {
    log "Applying database migrations..."
    tar -C "$REPO_ROOT/migrations" -cf - . | \
        rt_run_isolated "$DB_CONTAINER_NAME" \
            -e "PGHOST=127.0.0.1" \
            -e "PGPORT=${POSTGRES_PORT}" \
            -e "PGUSER=${POSTGRES_USER}" \
            -e "PGPASSWORD=${POSTGRES_PASSWORD}" \
            -e "PGDATABASE=postgres" \
            -e "MIGRATIONS_DIR=/tmp/migrations" \
            -- sh -c 'mkdir -p /tmp/migrations && tar -xf - -C /tmp/migrations && sh /tmp/migrations/migrate.sh'
}

wait_for_postgres() {
    log "Waiting for PostgreSQL on 127.0.0.1:${POSTGRES_PORT}..."
    # One chroot session loops internally. The old code spawned a full root
    # login for every pg_isready attempt (up to 30), each ~1-2 s on the phone.
    # Require an authenticated query so the init script's ALTER ROLE has run.
    rt_run_isolated "$DB_CONTAINER_NAME" \
        -e "PGPASSWORD=${POSTGRES_PASSWORD}" \
        -- sh -c '
i=0
until pg_isready -h 127.0.0.1 -p "$1" >/dev/null 2>&1 && \
      psql -h 127.0.0.1 -p "$1" -U "$2" -d postgres -tAc "SELECT 1" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 40 ] || exit 1
    sleep 1
done
' _ "$POSTGRES_PORT" "$POSTGRES_USER" || die "PostgreSQL did not become ready on port $POSTGRES_PORT"
}

cmd_doctor() {
    local ok=1
    log "Checking host environment..."
    detect_termux || warn "Not running inside Termux."

    for cmd in python3 pip curl tar gzip xz; do
        if command -v "$cmd" >/dev/null 2>&1; then
            printf '  [OK] %-14s %s\n' "$cmd" "$(command -v "$cmd")"
        else
            printf '  [MISSING] %s\n' "$cmd"
            ok=0
        fi
    done

    if _su_probe; then
        printf '  [OK] %-14s %s\n' "su" "$_SU_BIN"
        if [ "$_SU_TARGET" = 1 ] || [ "$_SU_MOUNT_MASTER" = 1 ]; then
            printf '  [OK] %-14s %s\n' "mount-master" "supported"
        else
            printf '  [WARN] %-12s %s\n' "mount-master" "not advertised"
        fi
    else
        printf '  [MISSING] su\n'
        ok=0
    fi

    # Kernel: CONFIG_SYSVIPC disabled is expected on stock Android. ss-db
    # bundles an mmap-backed SysV shm shim for exactly this, so informational.
    if zcat /proc/config.gz 2>/dev/null | grep -q '^# CONFIG_SYSVIPC is not set' \
        || [ ! -d /proc/sysvipc ]; then
        log "Kernel CONFIG_SYSVIPC unavailable; ss-db will use the bundled SysV shm shim (expected)."
    fi

    if detect_termux && [ -n "${PREFIX:-}" ] && [ -d "$PREFIX/var/service/dockerd" ] && [ ! -f "$PREFIX/var/service/dockerd/down" ]; then
        warn "Termux dockerd service appears enabled and may crash-loop on stock kernel ($PREFIX/var/service/dockerd)."
    fi

    if rt_available; then
        printf '  [OK] %-14s %s\n' "chroot-distro" "$(rt_version) (pinned: $CHROOT_DISTRO_VERSION)"
        rt_info
    else
        printf '  [MISSING] chroot-distro (run ./manage.sh bootstrap)\n'
    fi

    if [ -f "$STACK_DIR/.env" ]; then
        load_env
        for p in "$HTTP_PORT" "$POSTGRES_PORT" "$COMENTARIO_PORT" "$NTAI_PORT"; do
            if check_port_free "$p"; then
                printf '  [OK] port %-8s free\n' "$p"
            elif rt_available && rt_container_running "$WEB_CONTAINER_NAME" \
                && { [ "$p" = "$HTTP_PORT" ] || [ "$p" = "$COMENTARIO_PORT" ] || [ "$p" = "$NTAI_PORT" ]; }; then
                printf '  [OK] port %-8s in use by %s\n' "$p" "$WEB_CONTAINER_NAME"
            elif rt_available && rt_container_running "$DB_CONTAINER_NAME" && [ "$p" = "$POSTGRES_PORT" ]; then
                printf '  [OK] port %-8s in use by %s\n' "$p" "$DB_CONTAINER_NAME"
            else
                printf '  [BUSY] port %-6s already listening\n' "$p"
            fi
        done

        if [ "$POSTGRES_PASSWORD" = "change-me-in-production" ]; then
            warn "POSTGRES_PASSWORD is still the .env.example placeholder; change it."
        fi
        if [ "$COMENTARIO_XSRF_SECRET" = "change-this-to-a-random-30-plus-char-string" ]; then
            warn "COMENTARIO_XSRF_SECRET is still the .env.example placeholder; change it."
        fi
        if grep -Fq 'https://myxi.eu.cc/comentario/comentario.js' "$REPO_ROOT/layouts/partials/comments.html" \
           && [ "$BASE_URL" != "https://myxi.eu.cc/comentario" ]; then
            warn "layouts/partials/comments.html hardcodes https://myxi.eu.cc/comentario/comentario.js while BASE_URL=$BASE_URL."
            warn "Comentario bakes BASE_URL into /comentario/comentario.js; set BASE_URL=https://myxi.eu.cc/comentario in termux-arm64/.env."
        fi
        local df_root avail_kb
        df_root="${PREFIX:-$HOME}"
        avail_kb=$(df -Pk "$df_root" 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -n "${avail_kb:-}" ] && [ "$avail_kb" -lt 5242880 ]; then
            warn "Only $((avail_kb / 1024)) MiB free under $df_root; builds need several GiB."
        fi
    else
        warn "No $STACK_DIR/.env yet (will be created from .env.example on bootstrap)."
    fi

    [ "$ok" = 1 ] || die "doctor found missing prerequisites"
}

cmd_bootstrap() {
    require_cmd python3
    require_cmd curl
    require_cmd tar

    ensure_env_file
    load_env

    rt_install_runtime "$CHROOT_DISTRO_VERSION"
    mkdir -p "$WEB_DATA_DIR" "$BUNDLE_DIR" "$DIST_DIR" "$HOST_BACKUP_DIR"

    if ! rt_container_exists "$DB_CONTAINER_NAME"; then
        install_db_container
    else
        log "Container $DB_CONTAINER_NAME already exists."
        refresh_db_payload "$DB_CONTAINER_NAME"
    fi

    if ! rt_container_exists "$WEB_CONTAINER_NAME"; then
        log "Building $WEB_IMAGE_TAG..."
        build_web_image
        log "Installing $WEB_CONTAINER_NAME..."
        rt_install_image "$WEB_CONTAINER_NAME" "$WEB_IMAGE_TAG"
    else
        log "Container $WEB_CONTAINER_NAME already exists (use './manage.sh rebuild' to rebuild)."
    fi

    log "Bootstrap complete. Next: review termux-arm64/.env and run './manage.sh up'."
}

cmd_up() {
    ensure_env_file
    load_env
    if grep -Fq 'https://myxi.eu.cc/comentario/comentario.js' "$REPO_ROOT/layouts/partials/comments.html" \
       && [ "$BASE_URL" != "https://myxi.eu.cc/comentario" ]; then
        warn "BASE_URL=$BASE_URL but layouts/partials/comments.html loads https://myxi.eu.cc/comentario/comentario.js."
        warn "Comentario bakes BASE_URL into /comentario/comentario.js; set BASE_URL=https://myxi.eu.cc/comentario in termux-arm64/.env."
    fi
    rt_available || die "chroot-distro not installed; run './manage.sh bootstrap' first"
    rt_container_exists "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME missing; run './manage.sh bootstrap'"
    rt_container_exists "$WEB_CONTAINER_NAME" || die "$WEB_CONTAINER_NAME missing; run './manage.sh bootstrap'"

    mkdir -p "$WEB_DATA_DIR" "$HOST_BACKUP_DIR"

    if ! rt_container_running "$DB_CONTAINER_NAME"; then
        check_port_free "$POSTGRES_PORT" || die "port $POSTGRES_PORT is already in use"
        log "Starting $DB_CONTAINER_NAME..."
        local -a db_env
        mapfile -d '' db_env < <(db_run_env_args)
        rt_run_detached_isolated "$DB_CONTAINER_NAME" \
            --entrypoint /usr/local/bin/init-postgres.sh \
            "${db_env[@]}"
    else
        log "$DB_CONTAINER_NAME is already running."
    fi

    wait_for_postgres
    run_migrations

    if ! rt_container_running "$WEB_CONTAINER_NAME"; then
        for p in "$HTTP_PORT" "$COMENTARIO_PORT" "$NTAI_PORT"; do
            check_port_free "$p" || die "port $p is already in use"
        done
        log "Starting $WEB_CONTAINER_NAME on http://127.0.0.1:${HTTP_PORT}..."
        write_web_env_file
        rt_run_detached_with_binds "$WEB_CONTAINER_NAME" \
            --bind "$WEB_DATA_DIR:/data"
    else
        log "$WEB_CONTAINER_NAME is already running."
    fi

    wait_tcp_port "$HTTP_PORT" 30 || die "Caddy did not listen on port $HTTP_PORT in time"
    wait_tcp_port "$COMENTARIO_PORT" 30 || die "Comentario did not listen on port $COMENTARIO_PORT in time"
    wait_tcp_port "$NTAI_PORT" 30 || die "ntai did not listen on port $NTAI_PORT in time"

    log "Stack is up: http://127.0.0.1:${HTTP_PORT}"
}

cmd_down() {
    rt_available || die "chroot-distro not installed"
    if [ -f "$STACK_DIR/.env" ]; then
        load_env
    fi
    local rc=0 p
    log "Stopping $WEB_CONTAINER_NAME..."
    rt_stop "$WEB_CONTAINER_NAME" || rc=1
    log "Stopping $DB_CONTAINER_NAME..."
    rt_stop "$DB_CONTAINER_NAME" || rc=1
    # A just-stopped server can hold its port for a moment; `restart` would
    # then fail in `up`'s port check.
    if [ -f "$STACK_DIR/.env" ]; then
        for p in "$HTTP_PORT" "$COMENTARIO_PORT" "$NTAI_PORT" "$POSTGRES_PORT"; do
            wait_port_closed "$p" 15 || warn "port $p is still in use after stop"
        done
    fi
    [ "$rc" = 0 ] || warn "one or more containers did not stop or unmount cleanly"
    log "Stack stopped."
}

cmd_restart() {
    cmd_down
    cmd_up
}

cmd_status() {
    rt_available || die "chroot-distro not installed"
    rt_list
    printf '\n'
    rt_ps
    if [ -f "$STACK_DIR/.env" ]; then
        load_env
        printf '\nHTTP probes (127.0.0.1:%s):\n' "$HTTP_PORT"
        for path in / /comentario/api/user /ntai/; do
            local code
            code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HTTP_PORT}${path}" || echo "000")
            printf '  %-24s -> HTTP %s\n' "$path" "$code"
        done
    fi
}

cmd_logs() {
    local target="web" follow=0 arg
    for arg in "$@"; do
        case "$arg" in
            -f|--follow) follow=1 ;;
            db|web|"$DB_CONTAINER_NAME"|"$WEB_CONTAINER_NAME") target="$arg" ;;
            *) die "unknown log argument: $arg (use db|web and -f)" ;;
        esac
    done
    local name
    case "$target" in
        db|"$DB_CONTAINER_NAME") name="$DB_CONTAINER_NAME" ;;
        *) name="$WEB_CONTAINER_NAME" ;;
    esac
    local logfile
    logfile=$(rt_log_file "$name")
    if [ "$follow" = 1 ]; then
        run_root tail -n 100 -f "$logfile"
    else
        run_root tail -n 100 "$logfile"
    fi
}

cmd_shell() {
    local target="${1:-web}"
    case "$target" in
        db|"$DB_CONTAINER_NAME")
            rt_exec_root_isolated "$DB_CONTAINER_NAME"
            ;;
        web|"$WEB_CONTAINER_NAME")
            # Same filesystem view as the running web tier; an isolated login
            # would not see /data.
            rt_exec_root "$WEB_CONTAINER_NAME" \
                --bind "$WEB_DATA_DIR:/data" \
                --work-dir /
            ;;
        *) die "unknown shell target: $target (use db or web)" ;;
    esac
}

cmd_site() {
    rt_container_exists "$WEB_CONTAINER_NAME" || die "$WEB_CONTAINER_NAME is not installed"
    local tmp_public
    tmp_public=$(mktemp -d)
    trap 'rm -rf "$tmp_public"' EXIT

    log "Rebuilding Hugo static site inside $WEB_CONTAINER_NAME..."
    if [ -d "$REPO_ROOT/themes/PaperMod" ] && [ -n "$(ls -A "$REPO_ROOT/themes/PaperMod" 2>/dev/null)" ]; then
        rt_exec_root "$WEB_CONTAINER_NAME" \
            --bind "$REPO_ROOT:/src:ro" \
            --bind "$tmp_public:/tmp/out" \
            -- sh -eu -c '
                apk add --no-cache hugo >/dev/null 2>&1 || true
                if command -v hugo >/dev/null 2>&1; then
                    hugo -s /src --gc --minify --destination /tmp/out
                else
                    exit 42
                fi
            ' || {
                log "Falling back to full image rebuild for site..."
                cmd_rebuild
                return 0
            }
        log "Syncing updated static files to ${WEB_CONTAINER_NAME}:/srv..."
        rt_sync_dir_to "$tmp_public/" "$WEB_CONTAINER_NAME" "/srv"
        log "Site updated."
    else
        log "Theme submodule not checked out locally; running full web rebuild..."
        cmd_rebuild
    fi
}

cmd_rebuild() {
    local start_after=1
    [ "${1:-}" = "--no-start" ] && start_after=0
    load_env
    rt_container_exists "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME missing; run bootstrap first"

    # Build before touching the live container: the old code removed ss-web
    # first, so an interrupted build left the stack without a web tier.
    log "Building $WEB_IMAGE_TAG..."
    build_web_image

    log "Installing the new image over $WEB_CONTAINER_NAME..."
    rt_stop "$WEB_CONTAINER_NAME" || warn "old $WEB_CONTAINER_NAME did not stop cleanly"
    rt_remove "$WEB_CONTAINER_NAME"
    rt_install_image "$WEB_CONTAINER_NAME" "$WEB_IMAGE_TAG"

    if [ "$start_after" = 1 ]; then
        cmd_up
    else
        log "Rebuild complete; stack not started (--no-start)."
    fi
}

cmd_psql() {
    load_env
    rt_container_running "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME is not running"
    rt_exec_root_isolated "$DB_CONTAINER_NAME" \
        -e "PGPASSWORD=${POSTGRES_PASSWORD}" \
        -- psql -h 127.0.0.1 -p "$POSTGRES_PORT" -U "$POSTGRES_USER" -d "$POSTGRES_DB"
}

cmd_backup() {
    load_env
    local dir="${1:-$HOST_BACKUP_DIR}"
    rt_container_running "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME is not running"
    mkdir -p "$dir"
    local out="$dir/postgres-$(date +%Y%m%d-%H%M%S).tar.gz"
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT

    log "Dumping PostgreSQL cluster to $out..."
    rt_exec_root_isolated "$DB_CONTAINER_NAME" \
        -e "PGPASSWORD=${POSTGRES_PASSWORD}" \
        -- pg_dumpall -h 127.0.0.1 -p "$POSTGRES_PORT" -U "$POSTGRES_USER" > "$tmp/postgres.sql"
    [ -s "$tmp/postgres.sql" ] || die "pg_dumpall produced an empty dump"
    local out_tmp="$out.tmp"
    tar -czf "$out_tmp" -C "$tmp" postgres.sql
    chmod 600 "$out_tmp"
    mv -f "$out_tmp" "$out"
    log "Backup written: $out ($(du -h "$out" | cut -f1))"
}

cmd_restore() {
    local file="${1:-}"
    [ -n "$file" ] || die "usage: ./manage.sh restore <backups/postgres-*.tar.gz>"
    [ -f "$file" ] || die "no such file: $file"

    load_env
    confirm_destructive "Restoring $file will STOP the stack and WIPE the PostgreSQL cluster in $DB_CONTAINER_NAME."

    log "Stopping stack..."
    rt_stop "$WEB_CONTAINER_NAME" || warn "$WEB_CONTAINER_NAME did not stop cleanly"
    rt_stop "$DB_CONTAINER_NAME" || warn "$DB_CONTAINER_NAME did not stop cleanly"

    log "Wiping PGDATA in $DB_CONTAINER_NAME..."
    rt_exec_root "$DB_CONTAINER_NAME" -- rm -rf "$PGDATA_IN_CONTAINER"

    log "Starting clean PostgreSQL cluster..."
    local -a db_env
    mapfile -d '' db_env < <(db_run_env_args)
    rt_run_detached_isolated "$DB_CONTAINER_NAME" \
        --entrypoint /usr/local/bin/init-postgres.sh \
        "${db_env[@]}"

    wait_for_postgres

    log "Importing $file..."
    # Import over the local socket as the postgres OS user (auth-local=trust):
    # pg_dumpall rewrites role passwords, so password auth would break mid-restore.
    gunzip -c "$file" | tar -xO postgres.sql | \
        rt_exec_root_isolated "$DB_CONTAINER_NAME" \
            -- su -s /bin/sh postgres -c \
                "exec psql -X -q -U '$POSTGRES_USER' -d postgres -p '$POSTGRES_PORT'"
    log 'Note: any "role postgres already exists" error during pg_dumpall restore is expected.'

    log "Re-applying POSTGRES_PASSWORD from .env..."
    local role_sql pw_sql
    role_sql=$(printf '%s' "$POSTGRES_USER" | sed 's/"/""/g')
    pw_sql=$(printf '%s' "$POSTGRES_PASSWORD" | sed "s/'/''/g")
    printf 'ALTER ROLE "%s" PASSWORD %s;\n' "$role_sql" "'$pw_sql'" | \
        rt_exec_root_isolated "$DB_CONTAINER_NAME" \
            -- su -s /bin/sh postgres -c \
                "exec psql -X -q -v ON_ERROR_STOP=1 -U '$POSTGRES_USER' -d postgres -p '$POSTGRES_PORT' -f -"

    cmd_up
}

cmd_cache() {
    local sub="${1:-status}" keep="${2:-}"
    local prefix="${TERMUX__PREFIX:-${PREFIX:-/data/data/com.termux/files/usr}}"
    local cache_dir="$prefix/var/lib/chroot-distro/cache"
    case "$sub" in
        status)
            if [ -d "$cache_dir" ]; then
                run_root du -sh "$cache_dir" 2>/dev/null || true
                run_root sh -c "du -sh '$cache_dir'/* 2>/dev/null" || true
            else
                log "No build cache at $cache_dir"
            fi
            ;;
        prune)
            rt_available || die "chroot-distro not installed"
            if [ -n "$keep" ]; then
                log "Pruning the build cache to $keep..."
                rt_clear_build_cache --keep "$keep"
            else
                log "Purging the build cache..."
                rt_clear_build_cache
            fi
            ;;
        *) die "usage: ./manage.sh cache [status|prune [SIZE]]" ;;
    esac
}

source_tree_hash() {
    local d
    for d in "$@"; do
        [ -d "$d" ] || continue
        find "$d" -type f ! -name '*.pyc' -print0
    done | sort -z | xargs -0 sha256sum
}

# Content hash of everything the web image is built from, used to skip an
# unchanged OCI export.
web_input_hash() {
    {
        sha256sum \
            "$STACK_DIR/web/Dockerfile" \
            "$STACK_DIR/web/entrypoint.sh" \
            "$STACK_DIR/web/Caddyfile.tmpl" \
            "$STACK_DIR/web/secrets.yaml.tmpl" \
            "$STACK_DIR/versions.env" \
            "$REPO_ROOT/hugo.yml"
        source_tree_hash \
            "$REPO_ROOT/layouts" \
            "$REPO_ROOT/static" \
            "$REPO_ROOT/assets" \
            "$REPO_ROOT/content" \
            "$REPO_ROOT/archetypes"
    } | sha256sum | cut -d' ' -f1
}

# Pristine DB seed: postgres rootfs + shim + init script, no cluster data.
# The old bundle archived the live ss-db rootfs (including PGDATA), so it was
# huge, contained the user's data, and restoring it resurrected old rows.
build_db_seed() {
    local seed="$DB_SEED_CONTAINER_NAME"
    log "Building a pristine DB seed from $POSTGRES_IMAGE..."
    rt_remove "$seed"
    rt_install_image "$seed" "$POSTGRES_IMAGE"
    compile_db_shim "$seed"
    rt_copy_to "$STACK_DIR/db/init-postgres.sh" "$seed" "/usr/local/bin/init-postgres.sh"
    rt_exec_root "$seed" -- chmod 755 /usr/local/bin/init-postgres.sh
    rt_stop "$seed" || warn "DB seed did not unmount cleanly"
    log "Archiving $seed to $DB_SEED_ARCHIVE..."
    rt_backup_container "$seed" "$DB_SEED_ARCHIVE"
    rt_remove "$seed"
    {
        printf 'chroot_distro=%s\n' "$CHROOT_DISTRO_VERSION"
        printf 'postgres_image=%s\n' "$POSTGRES_IMAGE"
        printf 'shim_sha256=%s\n' "$(db_shim_hash)"
        printf 'init_sha256=%s\n' "$(sha256sum "$STACK_DIR/db/init-postgres.sh" | cut -d' ' -f1)"
    } > "$DB_SEED_MANIFEST"
}

export_web_oci() {
    local archive="$DIST_DIR/secret-station-arm64.oci.tar.gz"
    local stamp="$DIST_DIR/secret-station-arm64.oci.sha256"
    local hash
    hash=$(web_input_hash)
    if [ -f "$archive" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$hash" ]; then
        log "OCI archive is current ($archive); skipping export."
        return 0
    fi
    log "Exporting OCI archive to $archive..."
    local -a bargs
    mapfile -t bargs < <(build_args_from_versions)
    rt_export_oci \
        "$WEB_IMAGE_TAG" \
        "$STACK_DIR/web/Dockerfile" \
        "$archive" \
        "$REPO_ROOT" \
        "${bargs[@]}"
    printf '%s\n' "$hash" > "$stamp"
}

cmd_bundle() {
    load_env
    rt_available || die "chroot-distro not installed; run './manage.sh bootstrap' first"
    mkdir -p "$BUNDLE_DIR/wheels" "$DIST_DIR"

    if compgen -G "$BUNDLE_DIR/wheels/chroot_distro-*.whl" >/dev/null; then
        log "chroot-distro wheel already bundled."
    else
        log "Downloading chroot-distro==$CHROOT_DISTRO_VERSION wheels into $BUNDLE_DIR/wheels..."
        pip download --dest "$BUNDLE_DIR/wheels" "chroot-distro==$CHROOT_DISTRO_VERSION"
    fi

    # The running stack is untouched: the seed is a separate container and an
    # OCI export only builds an image.
    build_db_seed
    export_web_oci
    log "Offline bundle ready under $BUNDLE_DIR and $DIST_DIR."
}

cmd_reset() {
    load_env
    confirm_destructive "This DELETES the PostgreSQL database cluster and $WEB_DATA_DIR (preserving .env and backups/)."
    cmd_down
    if rt_container_exists "$DB_CONTAINER_NAME"; then
        rt_exec_root "$DB_CONTAINER_NAME" -- rm -rf "$PGDATA_IN_CONTAINER"
    fi
    rm -rf "$WEB_DATA_DIR"
    mkdir -p "$WEB_DATA_DIR"
    cmd_up
}

cmd_destroy() {
    local purge_cache=0
    if [ "${1:-}" = "--purge-cache" ]; then
        purge_cache=1
    fi
    confirm_destructive "This stops and permanently REMOVES $WEB_CONTAINER_NAME, $DB_CONTAINER_NAME, and $WEB_DATA_DIR (backups/ is kept)."
    if rt_available; then
        rt_remove "$WEB_CONTAINER_NAME"
        rt_remove "$DB_CONTAINER_NAME"
        if [ "$purge_cache" = 1 ]; then
            rt_clear_build_cache || true
        fi
    fi
    rm -rf "$WEB_DATA_DIR"
    log "Destroyed containers and runtime data."
}

cmd_boot() {
    local sub="${1:-status}"
    local src="$STACK_DIR/boot/secret-station.sh"
    case "$sub" in
        install)
            [ -f "$src" ] || die "missing $src"
            local tmp dir_sed
            tmp=$(mktemp)
            trap 'rm -f "$tmp"' EXIT
            # Escape sed replacement metacharacters: a path containing & or |
            # would otherwise expand to the match or break the s/// delimiter.
            dir_sed=$(printf '%s' "$STACK_DIR" | sed 's/[&|\\]/\\&/g')
            sed "s|__STACK_DIR__|${dir_sed}|g" "$src" > "$tmp"
            run_root cp "$tmp" "$BOOT_SERVICE_DST"
            run_root chmod 755 "$BOOT_SERVICE_DST"
            log "Installed Magisk boot script at $BOOT_SERVICE_DST"
            ;;
        uninstall)
            run_root rm -f "$BOOT_SERVICE_DST"
            log "Removed $BOOT_SERVICE_DST"
            ;;
        status)
            if run_root test -f "$BOOT_SERVICE_DST"; then
                log "Installed: $BOOT_SERVICE_DST"
            else
                log "Not installed: $BOOT_SERVICE_DST"
            fi
            ;;
        *)
            die "usage: ./manage.sh boot <install|uninstall|status>"
            ;;
    esac
}

main() {
    local cmd="${1:-help}"
    shift || true
    case "$cmd" in
        doctor)     cmd_doctor "$@" ;;
        bootstrap)  cmd_bootstrap "$@" ;;
        up)         cmd_up "$@" ;;
        down)       cmd_down "$@" ;;
        restart)    cmd_restart "$@" ;;
        status)     cmd_status "$@" ;;
        logs)       cmd_logs "$@" ;;
        shell)      cmd_shell "$@" ;;
        site)       cmd_site "$@" ;;
        rebuild)    cmd_rebuild "$@" ;;
        psql)       cmd_psql "$@" ;;
        backup)     cmd_backup "$@" ;;
        restore)    cmd_restore "$@" ;;
        bundle)     cmd_bundle "$@" ;;
        cache)      cmd_cache "$@" ;;
        reset)      cmd_reset "$@" ;;
        destroy)    cmd_destroy "$@" ;;
        boot)       cmd_boot "$@" ;;
        help|-h|--help) usage ;;
        *) die "unknown command: $cmd (try './manage.sh help')" ;;
    esac
}

main "$@"
