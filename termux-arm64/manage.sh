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
  rebuild                 Full rebuild of ss-web image from Dockerfile + export OCI archive
  psql                    Open psql shell in comentario database
  backup [dir]            Create pg_dumpall tarball compatible with root `just __restore`
  restore <file>          Restore a postgres-*.tar.gz dump (wipes current DB cluster)
  bundle                  Save offline wheels, DB snapshot, and web OCI archive to _bundle/_dist
  reset                   Wipe DB + web _data and bring up a clean stack (keeps .env & backups)
  destroy [--purge-cache] Stop and remove containers and _data/
  boot <install|uninstall|status>
                          Manage Magisk service.d auto-start script
EOF
}

build_args_from_versions() {
    printf '%s\n' \
        --build-arg "ALPINE_VERSION=${ALPINE_VERSION}" \
        --build-arg "HUGO_VERSION=${HUGO_VERSION}" \
        --build-arg "COMENTARIO_VERSION=${COMENTARIO_VERSION}" \
        --build-arg "PAPERMOD_COMMIT=${PAPERMOD_COMMIT}" \
        --build-arg "UV_VERSION=${UV_VERSION}" \
        --build-arg "NTAI_VERSION=${NTAI_VERSION}"
}

build_web_container() {
    local -a bargs
    mapfile -t bargs < <(build_args_from_versions)
    rt_build_and_install \
        "$WEB_IMAGE_TAG" \
        "$WEB_CONTAINER_NAME" \
        "$STACK_DIR/web/Dockerfile" \
        "$REPO_ROOT" \
        "${bargs[@]}"
}

install_db_container() {
    local db_tar="$BUNDLE_DIR/ss-db.tar.xz"
    if [ -f "$db_tar" ]; then
        log "Restoring $DB_CONTAINER_NAME from offline archive $db_tar..."
        cd_env
        chroot-distro install --name "$DB_CONTAINER_NAME" "$db_tar"
    else
        log "Installing $DB_CONTAINER_NAME from $POSTGRES_IMAGE..."
        rt_install_image "$DB_CONTAINER_NAME" "$POSTGRES_IMAGE"
        rt_copy_to "$STACK_DIR/db/sysv_shm_shim.c" "$DB_CONTAINER_NAME" "/tmp/sysv_shm_shim.c"
        rt_run_isolated "$DB_CONTAINER_NAME" --entrypoint /bin/sh -- -c '
set -eux
apk add --no-cache gcc musl-dev
gcc -shared -fPIC /tmp/sysv_shm_shim.c -o /usr/local/lib/libsysv_shm_shim.so
chmod 755 /usr/local/lib/libsysv_shm_shim.so

PG_BIN=$(command -v postgres || find /usr -name postgres -type f 2>/dev/null | head -n1)
[ -n "$PG_BIN" ] || { echo "postgres binary not found" >&2; exit 1; }

if [ ! -f "${PG_BIN}.real" ]; then
    mv "$PG_BIN" "${PG_BIN}.real"
fi

cat <<"EOF" > "$PG_BIN"
#!/bin/sh
export LD_PRELOAD=/usr/local/lib/libsysv_shm_shim.so
exec "$0.real" "$@"
EOF
chmod 755 "$PG_BIN"
rm -f /tmp/sysv_shm_shim.c
'
    fi

    rt_copy_to "$STACK_DIR/db/init-postgres.sh" "$DB_CONTAINER_NAME" "/usr/local/bin/init-postgres.sh"
    rt_exec_root "$DB_CONTAINER_NAME" -- chmod 755 /usr/local/bin/init-postgres.sh
}

run_migrations() {
    log "Applying database migrations..."
    tar -C "$REPO_ROOT/migrations" -cf - . | \
        rt_run_isolated "$DB_CONTAINER_NAME" \
            -e "PGHOST=127.0.0.1" \
            -e "PGPORT=${POSTGRES_PORT}" \
            -e "PGUSER=postgres" \
            -e "PGPASSWORD=${POSTGRES_PASSWORD}" \
            -e "PGDATABASE=postgres" \
            -e "MIGRATIONS_DIR=/tmp/migrations" \
            -- sh -c 'mkdir -p /tmp/migrations && tar -xf - -C /tmp/migrations && sh /tmp/migrations/migrate.sh'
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

    local su_bin
    if su_bin=$(detect_su_bin); then
        printf '  [OK] %-14s %s\n' "su" "$su_bin"
        if "$su_bin" --help 2>&1 | grep -q -- '--target'; then
            printf '  [OK] %-14s %s\n' "mount-master" "--target 0 supported"
        else
            printf '  [WARN] %-12s %s\n' "mount-master" "--target 0 not advertised"
        fi
    else
        printf '  [MISSING] su\n'
        ok=0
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
            else
                printf '  [BUSY] port %-6s already listening\n' "$p"
            fi
        done
        if grep -Fq 'https://myxi.eu.cc/comentario/comentario.js' "$REPO_ROOT/layouts/partials/comments.html" \
           && [ "$BASE_URL" != "https://myxi.eu.cc/comentario" ]; then
            warn "layouts/partials/comments.html hardcodes https://myxi.eu.cc/comentario/comentario.js while BASE_URL=$BASE_URL."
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
    mkdir -p "$WEB_DATA_DIR" "$BUNDLE_DIR" "$DIST_DIR"

    if ! rt_container_exists "$DB_CONTAINER_NAME"; then
        install_db_container
    else
        log "Container $DB_CONTAINER_NAME already exists."
        rt_copy_to "$STACK_DIR/db/init-postgres.sh" "$DB_CONTAINER_NAME" "/usr/local/bin/init-postgres.sh"
        rt_exec_root "$DB_CONTAINER_NAME" -- chmod 755 /usr/local/bin/init-postgres.sh
    fi

    if ! rt_container_exists "$WEB_CONTAINER_NAME"; then
        log "Building and installing $WEB_CONTAINER_NAME..."
        build_web_container
    else
        log "Container $WEB_CONTAINER_NAME already exists (use './manage.sh rebuild' to rebuild)."
    fi

    log "Bootstrap complete. Next: review termux-arm64/.env and run './manage.sh up'."
}

cmd_up() {
    ensure_env_file
    load_env
    rt_available || die "chroot-distro not installed; run './manage.sh bootstrap' first"
    rt_container_exists "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME missing; run './manage.sh bootstrap'"
    rt_container_exists "$WEB_CONTAINER_NAME" || die "$WEB_CONTAINER_NAME missing; run './manage.sh bootstrap'"

    mkdir -p "$WEB_DATA_DIR"

    if ! rt_container_running "$DB_CONTAINER_NAME"; then
        check_port_free "$POSTGRES_PORT" || die "port $POSTGRES_PORT is already in use"
        log "Starting $DB_CONTAINER_NAME..."
        rt_run_detached_isolated "$DB_CONTAINER_NAME" \
            --entrypoint /usr/local/bin/init-postgres.sh \
            -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
            -e "POSTGRES_USER=postgres" \
            -e "POSTGRES_PORT=${POSTGRES_PORT}"
    else
        log "$DB_CONTAINER_NAME is already running."
    fi

    log "Waiting for PostgreSQL on 127.0.0.1:${POSTGRES_PORT}..."
    wait_tcp_port "$POSTGRES_PORT" 40 || die "PostgreSQL did not listen on port $POSTGRES_PORT in time"

    # Wait until pg_isready succeeds before running migrations.
    local i=0
    until rt_run_isolated "$DB_CONTAINER_NAME" -- pg_isready -h 127.0.0.1 -p "$POSTGRES_PORT" -U postgres -d postgres >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt 30 ] || die "pg_isready timed out"
        sleep 1
    done

    run_migrations

    if ! rt_container_running "$WEB_CONTAINER_NAME"; then
        for p in "$HTTP_PORT" "$COMENTARIO_PORT" "$NTAI_PORT"; do
            check_port_free "$p" || die "port $p is already in use"
        done
        log "Starting $WEB_CONTAINER_NAME on http://127.0.0.1:${HTTP_PORT}..."
        rt_run_detached_ns_binds "$WEB_CONTAINER_NAME" \
            --bind "$WEB_DATA_DIR:/data" \
            -e "POSTGRES_HOST=${POSTGRES_HOST}" \
            -e "POSTGRES_PORT=${POSTGRES_PORT}" \
            -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
            -e "COMENTARIO_XSRF_SECRET=${COMENTARIO_XSRF_SECRET}" \
            -e "BASE_URL=${BASE_URL}" \
            -e "HTTP_PORT=${HTTP_PORT}" \
            -e "CADDY_LISTEN=${CADDY_LISTEN}" \
            -e "COMENTARIO_PORT=${COMENTARIO_PORT}" \
            -e "NTAI_PORT=${NTAI_PORT}" \
            -e "XDG_DATA_HOME=/data" \
            -e "XDG_CONFIG_HOME=/data/config" \
            -e "HOME=/root"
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
    log "Stopping $WEB_CONTAINER_NAME..."
    rt_stop "$WEB_CONTAINER_NAME"
    log "Stopping $DB_CONTAINER_NAME..."
    rt_stop "$DB_CONTAINER_NAME"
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
            code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HTTP_PORT}${path}" || echo "000")
            printf '  %-24s -> HTTP %s\n' "$path" "$code"
        done
    fi
}

cmd_logs() {
    local target="${1:-web}"
    shift || true
    local follow=0
    if [ "${1:-}" = "-f" ]; then
        follow=1
    fi
    local name
    case "$target" in
        db|"$DB_CONTAINER_NAME") name="$DB_CONTAINER_NAME" ;;
        web|"$WEB_CONTAINER_NAME") name="$WEB_CONTAINER_NAME" ;;
        *) die "unknown log target: $target (use db or web)" ;;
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
    local name
    case "$target" in
        db|"$DB_CONTAINER_NAME") name="$DB_CONTAINER_NAME" ;;
        web|"$WEB_CONTAINER_NAME") name="$WEB_CONTAINER_NAME" ;;
        *) die "unknown shell target: $target (use db or web)" ;;
    esac
    rt_exec_root_isolated "$name"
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
    load_env
    rt_container_exists "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME missing; run bootstrap first"
    log "Stopping $WEB_CONTAINER_NAME..."
    rt_stop "$WEB_CONTAINER_NAME"
    log "Rebuilding $WEB_CONTAINER_NAME from Dockerfile..."
    rt_remove "$WEB_CONTAINER_NAME"
    build_web_container
    mkdir -p "$DIST_DIR"
    log "Exporting OCI archive to $DIST_DIR/secret-station-arm64.oci.tar.gz..."
    local -a bargs
    mapfile -t bargs < <(build_args_from_versions)
    rt_export_oci \
        "$WEB_IMAGE_TAG" \
        "$STACK_DIR/web/Dockerfile" \
        "$DIST_DIR/secret-station-arm64.oci.tar.gz" \
        "$REPO_ROOT" \
        "${bargs[@]}"
    cmd_up
}

cmd_psql() {
    load_env
    rt_container_running "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME is not running"
    rt_exec_root_isolated "$DB_CONTAINER_NAME" -- psql -h 127.0.0.1 -p "$POSTGRES_PORT" -U postgres -d comentario
}

cmd_backup() {
    load_env
    local dir="${1:-$REPO_ROOT/backups}"
    rt_container_running "$DB_CONTAINER_NAME" || die "$DB_CONTAINER_NAME is not running"
    mkdir -p "$dir"
    local out="$dir/postgres-$(date +%Y%m%d-%H%M%S).tar.gz"
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT

    log "Dumping PostgreSQL cluster to $out..."
    rt_exec_root_isolated "$DB_CONTAINER_NAME" -- pg_dumpall -h 127.0.0.1 -p "$POSTGRES_PORT" -U postgres > "$tmp/postgres.sql"
    [ -s "$tmp/postgres.sql" ] || die "pg_dumpall produced an empty dump"
    tar -czf "$out" -C "$tmp" postgres.sql
    chmod 600 "$out"
    log "Backup written: $out ($(du -h "$out" | cut -f1))"
}

cmd_restore() {
    local file="${1:-}"
    [ -n "$file" ] || die "usage: ./manage.sh restore <backups/postgres-*.tar.gz>"
    [ -f "$file" ] || die "no such file: $file"

    load_env
    confirm_destructive "Restoring $file will STOP the stack and WIPE the PostgreSQL cluster in $DB_CONTAINER_NAME."

    log "Stopping stack..."
    rt_stop "$WEB_CONTAINER_NAME"
    rt_stop "$DB_CONTAINER_NAME"

    log "Wiping PGDATA in $DB_CONTAINER_NAME..."
    rt_exec_root "$DB_CONTAINER_NAME" -- rm -rf /var/lib/postgresql/18/docker

    log "Starting clean PostgreSQL cluster..."
    rt_run_detached_isolated "$DB_CONTAINER_NAME" \
        --entrypoint /usr/local/bin/init-postgres.sh \
        -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
        -e "POSTGRES_USER=postgres" \
        -e "POSTGRES_PORT=${POSTGRES_PORT}"

    wait_tcp_port "$POSTGRES_PORT" 40 || die "PostgreSQL failed to start"
    local i=0
    until rt_exec_root "$DB_CONTAINER_NAME" -- pg_isready -h 127.0.0.1 -p "$POSTGRES_PORT" -U postgres -d postgres >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt 30 ] || die "pg_isready timed out"
        sleep 1
    done

    log "Importing $file..."
    gunzip -c "$file" | tar -xO postgres.sql | \
        rt_exec_root "$DB_CONTAINER_NAME" -- psql -h 127.0.0.1 -p "$POSTGRES_PORT" -U postgres -d postgres || true
    log 'Note: any "role postgres already exists" error during pg_dumpall restore is expected.'

    cmd_up
}

cmd_bundle() {
    load_env
    mkdir -p "$BUNDLE_DIR/wheels" "$DIST_DIR"

    log "Downloading chroot-distro==$CHROOT_DISTRO_VERSION wheels into $BUNDLE_DIR/wheels..."
    pip download --dest "$BUNDLE_DIR/wheels" "chroot-distro==$CHROOT_DISTRO_VERSION"

    local was_running=0
    if rt_container_running "$DB_CONTAINER_NAME"; then
        was_running=1
        log "Stopping containers briefly for consistent rootfs archive..."
        cmd_down
    fi

    if rt_container_exists "$DB_CONTAINER_NAME"; then
        log "Backing up $DB_CONTAINER_NAME rootfs to $BUNDLE_DIR/ss-db.tar.xz..."
        rt_backup_container "$DB_CONTAINER_NAME" "$BUNDLE_DIR/ss-db.tar.xz"
    fi

    log "Exporting OCI archive to $DIST_DIR/secret-station-arm64.oci.tar.gz..."
    local -a bargs
    mapfile -t bargs < <(build_args_from_versions)
    rt_export_oci \
        "$WEB_IMAGE_TAG" \
        "$STACK_DIR/web/Dockerfile" \
        "$DIST_DIR/secret-station-arm64.oci.tar.gz" \
        "$REPO_ROOT" \
        "${bargs[@]}"

    if [ "$was_running" = 1 ]; then
        cmd_up
    fi
    log "Offline bundle ready under $BUNDLE_DIR and $DIST_DIR."
}

cmd_reset() {
    load_env
    confirm_destructive "This DELETES the PostgreSQL database cluster and $WEB_DATA_DIR (preserving .env and backups/)."
    cmd_down
    if rt_container_exists "$DB_CONTAINER_NAME"; then
        rt_exec_root "$DB_CONTAINER_NAME" -- rm -rf /var/lib/postgresql/18/docker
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
    confirm_destructive "This stops and permanently REMOVES $WEB_CONTAINER_NAME, $DB_CONTAINER_NAME, and $WEB_DATA_DIR."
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
            local tmp
            tmp=$(mktemp)
            trap 'rm -f "$tmp"' EXIT
            sed "s|__STACK_DIR__|${STACK_DIR}|g" "$src" > "$tmp"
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
        reset)      cmd_reset "$@" ;;
        destroy)    cmd_destroy "$@" ;;
        boot)       cmd_boot "$@" ;;
        help|-h|--help) usage ;;
        *) die "unknown command: $cmd (try './manage.sh help')" ;;
    esac
}

main "$@"
