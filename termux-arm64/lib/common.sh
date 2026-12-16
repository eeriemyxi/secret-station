# Shared shell helpers for termux-arm64/manage.sh.

log()  { printf '[termux-arm64] %s\n' "$*"; }
warn() { printf '[termux-arm64] WARN: %s\n' "$*" >&2; }
die()  { printf '[termux-arm64] ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

detect_termux() {
    [ -n "${TERMUX_VERSION:-}" ] || [ -d "/data/data/com.termux/files/usr" ]
}

detect_su_bin() {
    if [ -n "${CD_SU_PATH:-}" ] && [ -x "${CD_SU_PATH}" ]; then
        printf '%s\n' "$CD_SU_PATH"
        return 0
    fi
    local p
    for p in /system/bin/su /debug_ramdisk/su /system/xbin/su /sbin/su /su/bin/su; do
        if [ -x "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    command -v su 2>/dev/null || return 1
}

run_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
        return $?
    fi
    local su_bin
    su_bin=$(detect_su_bin) || die "root required and no usable su binary found"
    local cmd_str
    printf -v cmd_str '%q ' "$@"
    if "$su_bin" --help 2>&1 | grep -q -- '--target'; then
        "$su_bin" --target 0 -c "$cmd_str"
    elif "$su_bin" --help 2>&1 | grep -q -- '--mount-master'; then
        "$su_bin" --mount-master -c "$cmd_str"
    else
        "$su_bin" -c "$cmd_str"
    fi
}

load_versions() {
    local vfile="$STACK_DIR/versions.env"
    [ -f "$vfile" ] || die "missing $vfile"
    # shellcheck disable=SC1090
    . "$vfile"
}

ensure_env_file() {
    local env_file="$STACK_DIR/.env"
    local example_file="$STACK_DIR/.env.example"
    if [ ! -f "$env_file" ]; then
        [ -f "$example_file" ] || die "missing $example_file"
        cp "$example_file" "$env_file"
        chmod 600 "$env_file"
        log "Created $env_file from .env.example (edit POSTGRES_PASSWORD / BASE_URL before production use)."
    fi
}

load_env() {
    local env_file="$STACK_DIR/.env"
    [ -f "$env_file" ] || die "missing $env_file (run './manage.sh bootstrap' or copy .env.example to .env)"
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a

    : "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in termux-arm64/.env}"
    : "${BASE_URL:=http://localhost:${HTTP_PORT:-8080}/comentario}"
    : "${HTTP_PORT:=8080}"
    : "${POSTGRES_HOST:=127.0.0.1}"
    : "${POSTGRES_PORT:=5432}"
    : "${COMENTARIO_PORT:=18080}"
    : "${NTAI_PORT:=18081}"
    : "${CADDY_LISTEN:=:${HTTP_PORT}}"
    : "${COMENTARIO_XSRF_SECRET:=change-this-to-a-random-30-plus-char-string}"
}

confirm_destructive() {
    local prompt="$1"
    local answer=""
    if [ "${YES:-0}" = "1" ]; then
        return 0
    fi
    printf '%s\n' "$prompt"
    read -rp 'Type "yes" to continue: ' answer
    [ "$answer" = "yes" ] || die "aborted"
}

wait_tcp_port() {
    local port="$1"
    local timeout="${2:-30}"
    local i=0
    while [ "$i" -lt "$timeout" ]; do
        if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(1); s.connect(('127.0.0.1', int(sys.argv[1]))); s.close()" "$port" 2>/dev/null; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

check_port_free() {
    local port="$1"
    ! python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.5); s.connect(('127.0.0.1', int(sys.argv[1]))); s.close()" "$port" 2>/dev/null
}
