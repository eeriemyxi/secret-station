#!/system/bin/sh
# Magisk /data/adb/service.d/secret-station.sh
# Installed by `./manage.sh boot install` with __STACK_DIR__ expanded.

STACK_DIR="__STACK_DIR__"
TERMUX_USR="/data/data/com.termux/files/usr"
TERMUX_HOME="/data/data/com.termux/files/home"
LOG="/data/local/tmp/secret-station-boot.log"

while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done

# Wait for user credential-encrypted storage (/data/data/com.termux) after unlock.
while [ ! -x "$TERMUX_USR/bin/bash" ] || [ ! -x "$STACK_DIR/manage.sh" ]; do
    sleep 3
done

sleep 5

export PREFIX="$TERMUX_USR"
export HOME="$TERMUX_HOME"
export TERMUX__PREFIX="$TERMUX_USR"
export TERMUX__HOME="$TERMUX_HOME"
export CD_SU_MOUNT_MASTER=1
export PATH="$TERMUX_USR/bin:$TERMUX_USR/bin/applets:/system/bin:/system/xbin"
export LD_PRELOAD="$TERMUX_USR/lib/libtermux-exec-ld-preload.so"
[ -f "$LD_PRELOAD" ] || export LD_PRELOAD="$TERMUX_USR/lib/libtermux-exec.so"

"$TERMUX_USR/bin/bash" "$STACK_DIR/manage.sh" up >"$LOG" 2>&1 || true
