# Container runtime adapter backed by sabamdarif/chroot-distro.
# shellcheck shell=bash
# Keeping all chroot-distro invocations isolated here makes it straightforward
# to swap backends (e.g. raw toybox chroot + unshare) without touching manage.sh.
#
# Every helper puts the container name first, before any options: chroot-distro's
# argparse accepts options in any order, and a fixed shape keeps run/exec forms
# uniform and reviewable.

cd_env() {
    export CD_SU_MOUNT_MASTER=1
    if [ -n "${PREFIX:-}" ]; then
        export TERMUX__PREFIX="$PREFIX"
    fi
    if [ -n "${HOME:-}" ]; then
        export TERMUX__HOME="$HOME"
    fi
}

# chroot-distro keys every RUN on the environment the step can see: TERM,
# COLORTERM and the proxy variables come from this shell, and the CD_* flags
# change the isolation inputs. A rebuild from a different terminal (or boot
# context) would miss every cached step and re-download everything, so builds
# always run with the same normalized environment.
rt_build_env() {
    cd_env
    export TERM=dumb
    # Bound the cache so old layers cannot grow without limit; 8 GiB keeps
    # several generations of the web image on a phone with tens of GB free.
    export CD_BUILD_CACHE_MAX="${CD_BUILD_CACHE_MAX:-8G}"
    unset COLORTERM \
        HTTP_PROXY HTTPS_PROXY NO_PROXY FTP_PROXY ALL_PROXY \
        http_proxy https_proxy no_proxy ftp_proxy all_proxy \
        CD_USE_NS CD_USE_ISOLATION CD_NO_CAP_DROP
}

rt_available() {
    command -v chroot-distro >/dev/null 2>&1
}

rt_version() {
    chroot-distro --version 2>/dev/null | awk '{print $NF}'
}

rt_install_runtime() {
    local pinned="$1"
    local wheel_dir="$STACK_DIR/_bundle/wheels"

    require_cmd python3
    require_cmd pip

    if rt_available && [ "$(rt_version)" = "$pinned" ]; then
        log "chroot-distro $pinned already installed."
        return 0
    fi

    if [ -d "$wheel_dir" ] && ls "$wheel_dir"/chroot_distro-*.whl >/dev/null 2>&1; then
        log "Installing chroot-distro==$pinned from offline bundle ($wheel_dir)..."
        pip install --no-index --find-links "$wheel_dir" "chroot-distro==$pinned"
    else
        log "Installing chroot-distro==$pinned from PyPI..."
        pip install "chroot-distro==$pinned"
    fi
}

# On Termux every chroot-distro call elevates through su and pays its Python
# startup: `list -q` measured 1.2-1.7 s on the device. Prime the two queries
# once per manage.sh process and invalidate after anything that changes them.
_RT_STATE_READY=0
_RT_LIST=""
_RT_PS_JSON=""

rt_state_invalidate() {
    _RT_STATE_READY=0
    _RT_LIST=""
    _RT_PS_JSON=""
}

rt_state_prime() {
    [ "$_RT_STATE_READY" = 1 ] && return 0
    cd_env
    _RT_LIST=$(chroot-distro list -q 2>/dev/null || true)
    _RT_PS_JSON=$(chroot-distro ps --json 2>/dev/null || printf '{"sessions":[]}')
    _RT_STATE_READY=1
}

rt_container_exists() {
    rt_state_prime
    printf '%s\n' "$_RT_LIST" | grep -Fxq "$1"
}

rt_container_running() {
    rt_state_prime
    printf '%s' "$_RT_PS_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
name = sys.argv[1]
alive = any(s.get("container") == name for s in data.get("sessions", []))
sys.exit(0 if alive else 1)
' "$1" 2>/dev/null
}

rt_install_image() {
    local name="$1"
    local image="$2"
    cd_env
    chroot-distro install -a arm64 --name "$name" "$image"
    rt_state_invalidate
}

rt_build_image() {
    local tag="$1"
    local dockerfile="$2"
    local context_dir="$3"
    shift 3
    rt_build_env
    chroot-distro build -a arm64 -f "$dockerfile" -t "$tag" "$@" "$context_dir"
}

rt_export_oci() {
    local tag="$1"
    local dockerfile="$2"
    local out_file="$3"
    local context_dir="$4"
    shift 4
    rt_build_env
    rm -f "$out_file"
    chroot-distro build -a arm64 -f "$dockerfile" -t "$tag" -o "$out_file" "$@" "$context_dir"
}

rt_run_isolated() {
    local name="$1"
    shift
    cd_env
    chroot-distro run --isolated "$name" "$@"
}

rt_run_detached_isolated() {
    local name="$1"
    shift
    cd_env
    chroot-distro run -d --isolated "$name" "$@"
    rt_state_invalidate
}

# `--minimal` keeps only basic mounts and silently ignores custom binds, so
# /data would be a plain rootfs directory. Plain `run` honors the bind; none of
# the namespace modes are requested here.
rt_run_detached_with_binds() {
    local name="$1"
    shift
    cd_env
    chroot-distro run -d "$name" "$@"
    rt_state_invalidate
}

rt_exec_root() {
    local name="$1"
    shift
    cd_env
    chroot-distro login "$name" "$@"
}

rt_exec_root_isolated() {
    local name="$1"
    shift
    cd_env
    chroot-distro login --isolated "$name" "$@"
}

rt_copy_to() {
    local src="$1"
    local name="$2"
    local dst="$3"
    cd_env
    chroot-distro copy "$src" "${name}:${dst}"
}

rt_sync_dir_to() {
    local src="$1"
    local name="$2"
    local dst="$3"
    cd_env
    chroot-distro sync -d "$src" "${name}:${dst}"
}

rt_stop() {
    local name="$1"
    local rc=0
    cd_env
    if rt_container_running "$name"; then
        chroot-distro kill "$name" || rc=1
        rt_state_invalidate
    fi
    if rt_container_exists "$name"; then
        chroot-distro unmount "$name" >/dev/null 2>&1 || rc=1
        rt_state_invalidate
    fi
    return "$rc"
}

rt_remove() {
    local name="$1"
    cd_env
    if rt_container_exists "$name"; then
        rt_stop "$name" || warn "$name did not stop or unmount cleanly before removal"
        chroot-distro remove "$name"
        rt_state_invalidate
    fi
}

rt_backup_container() {
    local name="$1"
    local out_file="$2"
    local tmpdir tmp
    cd_env
    # Keep the previous archive until the new one is complete: a failed backup
    # must not leave the operator without the old bundle. The temp file keeps
    # the final name (and therefore the compression extension).
    tmpdir=$(mktemp -d "$(dirname "$out_file")/.bundle.XXXXXX")
    tmp="$tmpdir/$(basename "$out_file")"
    if chroot-distro backup "$name" -o "$tmp"; then
        mv -f "$tmp" "$out_file"
        rmdir "$tmpdir" 2>/dev/null || true
    else
        rm -rf "$tmpdir"
        return 1
    fi
}

rt_log_file() {
    local name="$1"
    local prefix="${TERMUX__PREFIX:-${PREFIX:-/data/data/com.termux/files/usr}}"
    printf '%s/var/lib/chroot-distro/data/%s/run.log\n' "$prefix" "$name"
}

rt_info() {
    cd_env
    chroot-distro info
}

rt_list() {
    cd_env
    chroot-distro list
}

rt_ps() {
    cd_env
    chroot-distro ps
}

rt_clear_build_cache() {
    cd_env
    chroot-distro clear-cache --build-cache "$@"
}
