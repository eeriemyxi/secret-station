# Container runtime adapter backed by sabamdarif/chroot-distro.
# Keeping all chroot-distro invocations isolated here makes it straightforward
# to swap backends (e.g. raw toybox chroot + unshare) without touching manage.sh.

cd_env() {
    export CD_SU_MOUNT_MASTER=1
    if [ -n "${PREFIX:-}" ]; then
        export TERMUX__PREFIX="$PREFIX"
    fi
    if [ -n "${HOME:-}" ]; then
        export TERMUX__HOME="$HOME"
    fi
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

rt_container_exists() {
    local name="$1"
    cd_env
    chroot-distro list -q 2>/dev/null | grep -Fxq "$name"
}

rt_container_running() {
    local name="$1"
    cd_env
    python3 -c '
import json, subprocess, sys
out = subprocess.check_output(["chroot-distro", "ps", "--json"], text=True)
data = json.loads(out)
name = sys.argv[1]
alive = any(s.get("container") == name for s in data.get("sessions", []))
sys.exit(0 if alive else 1)
' "$name" 2>/dev/null
}

rt_install_image() {
    local name="$1"
    local image="$2"
    cd_env
    chroot-distro install -a arm64 --name "$name" "$image"
}

rt_build_and_install() {
    local tag="$1"
    local name="$2"
    local dockerfile="$3"
    local context_dir="$4"
    shift 4
    cd_env
    chroot-distro build -a arm64 -f "$dockerfile" -t "$tag" --install-as "$name" "$@" "$context_dir"
}

rt_export_oci() {
    local tag="$1"
    local dockerfile="$2"
    local out_file="$3"
    local context_dir="$4"
    shift 4
    cd_env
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
    chroot-distro run -d --isolated "$@" "$name"
}

rt_run_ns_binds() {
    local name="$1"
    shift
    cd_env
    CD_USE_NS=1 chroot-distro run --minimal "$name" "$@"
}

rt_run_detached_ns_binds() {
    local name="$1"
    shift
    cd_env
    CD_USE_NS=1 chroot-distro run -d --minimal "$@" "$name"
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
    cd_env
    if rt_container_running "$name"; then
        chroot-distro kill "$name" || true
    fi
    chroot-distro unmount "$name" >/dev/null 2>&1 || true
}

rt_remove() {
    local name="$1"
    cd_env
    if rt_container_exists "$name"; then
        rt_stop "$name"
        chroot-distro remove "$name"
    fi
}

rt_backup_container() {
    local name="$1"
    local out_file="$2"
    cd_env
    rm -f "$out_file"
    chroot-distro backup "$name" -o "$out_file"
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
