# Shared shell helpers for termux-arm64/manage.sh.
# shellcheck shell=bash

log()  { printf '[termux-arm64] %s\n' "$*"; }
warn() { printf '[termux-arm64] WARN: %s\n' "$*" >&2; }
die()  { printf '[termux-arm64] ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

detect_termux() {
    [ -n "${TERMUX_VERSION:-}" ] || [ -d "/data/data/com.termux/files/usr" ]
}

# su discovery and its `--help` probe are cached in globals: run_root is called
# for nearly every container command, and re-probing costs two process spawns
# each time. `_su_probe` must run in the current shell (not $(...)), or the
# cache would be lost with the subshell.
_SU_PROBED=0
_SU_BIN=""
_SU_TARGET=0
_SU_MOUNT_MASTER=0

_su_probe() {
    if [ "$_SU_PROBED" = 1 ]; then
        [ -n "$_SU_BIN" ]
        return
    fi
    _SU_PROBED=1
    local p help
    if [ -n "${CD_SU_PATH:-}" ] && [ -x "${CD_SU_PATH}" ]; then
        _SU_BIN="$CD_SU_PATH"
    else
        for p in /system/bin/su /debug_ramdisk/su /system/xbin/su /sbin/su /su/bin/su; do
            if [ -x "$p" ]; then
                _SU_BIN="$p"
                break
            fi
        done
        [ -n "$_SU_BIN" ] || _SU_BIN=$(command -v su 2>/dev/null || true)
    fi
    [ -n "$_SU_BIN" ] || return 1
    help=$("$_SU_BIN" --help 2>&1 || true)
    case "$help" in *--target*) _SU_TARGET=1 ;; esac
    case "$help" in *--mount-master*) _SU_MOUNT_MASTER=1 ;; esac
}

run_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
        return $?
    fi
    _su_probe || die "root required and no usable su binary found"
    local cmd_str
    printf -v cmd_str '%q ' "$@"
    if [ "$_SU_TARGET" = 1 ]; then
        "$_SU_BIN" --target 0 -c "$cmd_str"
    elif [ "$_SU_MOUNT_MASTER" = 1 ]; then
        "$_SU_BIN" --mount-master -c "$cmd_str"
    else
        "$_SU_BIN" -c "$cmd_str"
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
    chmod 600 "$env_file" 2>/dev/null || true
}

# Parse .env with compose's dotenv semantics, NOT by sourcing it: values are
# everything after the first `=`, so passwords containing `&`, spaces or `=`
# survive (sourcing would execute them as shell). Handles `export `, comments,
# blank lines, CRLF, and single/double quotes (`\"` and `\\` escapes only).
load_env() {
    local env_file="$STACK_DIR/.env"
    [ -f "$env_file" ] || die "missing $env_file (run './manage.sh bootstrap' or copy .env.example to .env)"
    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            ''|\#*) continue ;;
            export\ *) line="${line#export }" ;;
        esac
        key="${line%%=*}"
        case "$key" in
            ''|*[!A-Za-z0-9_]*|[0-9]*) continue ;;
        esac
        val="${line#*=}"
        case "$val" in
            \"*)
                val="${val#\"}"
                local out="" ch nxt
                while [ -n "$val" ]; do
                    ch="${val:0:1}"; val="${val:1}"
                    if [ "$ch" = "\\" ] && [ -n "$val" ]; then
                        nxt="${val:0:1}"; val="${val:1}"
                        case "$nxt" in
                            '"') out+='"' ;;
                            '\\') out+='\\' ;;
                            *) out+="\\$nxt" ;;
                        esac
                    elif [ "$ch" = '"' ]; then
                        break
                    else
                        out+="$ch"
                    fi
                done
                val="$out"
                ;;
            \'*)
                val="${val#\'}"
                local out="" ch
                while [ -n "$val" ]; do
                    ch="${val:0:1}"; val="${val:1}"
                    if [ "$ch" = \' ]; then
                        break
                    fi
                    out+="$ch"
                done
                val="$out"
                ;;
            *)
                # Compose strips an inline comment only when `#` is preceded
                # by whitespace; the value itself keeps everything else.
                val="${val%"${val##*[![:space:]]}"}"  # trim trailing whitespace
                case "$val" in
                    *[[:space:]]\#*) val="${val%%[[:space:]]\#*}" ;;
                esac
                val="${val%"${val##*[![:space:]]}"}"
                ;;
        esac
        export "$key=$val"
    done < "$env_file"

    : "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in termux-arm64/.env}"
    : "${POSTGRES_USER:=postgres}"
    : "${POSTGRES_DB:=comentario}"
    : "${HTTP_PORT:=8080}"
    : "${BASE_URL:=http://localhost:${HTTP_PORT}/comentario}"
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

# One Python process polls until the deadline: the old loop spawned a fresh
# interpreter every second, which on the phone costs more than the wait itself.
wait_tcp_port() {
    python3 - "$1" "${2:-30}" <<'PY'
import socket, sys, time

port, timeout = int(sys.argv[1]), float(sys.argv[2])
deadline = time.monotonic() + timeout
while time.monotonic() < deadline:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
            sys.exit(0)
    except OSError:
        time.sleep(0.1)
sys.exit(1)
PY
}

check_port_free() {
    local port="$1"
    ! python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.5); s.connect(('127.0.0.1', int(sys.argv[1]))); s.close()" "$port" 2>/dev/null
}

# Wait until nothing listens on *port* any more. `down` must not return while a
# just-stopped server still holds its port, or an immediate `restart` fails in
# `up`'s port check.
wait_port_closed() {
    python3 - "$1" "${2:-15}" <<'PY'
import socket, sys, time

port, timeout = int(sys.argv[1]), float(sys.argv[2])
deadline = time.monotonic() + timeout
while time.monotonic() < deadline:
    sock = socket.socket()
    sock.settimeout(0.5)
    try:
        sock.connect(("127.0.0.1", port))
    except OSError:
        sys.exit(0)
    finally:
        sock.close()
    time.sleep(0.1)
sys.exit(1)
PY
}
