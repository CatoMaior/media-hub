#!/bin/sh
set -eu

MOUNT_POINT="/fuse/remote"
AUTH_ERR_FILE="/tmp/auth_error"

if ! grep -q " $MOUNT_POINT fuse.rclone " /proc/mounts; then
    echo "rclone FUSE mount not active on $MOUNT_POINT" >&2
    exit 1
fi

if ! rclone rc --url http://127.0.0.1:5572 core/pid >/dev/null 2>&1; then
    echo "rclone RC endpoint not responding" >&2
    exit 1
fi

if [ -f "$AUTH_ERR_FILE" ]; then
    err_ts=$(cat "$AUTH_ERR_FILE" 2>/dev/null || echo 0)
    now=$(date +%s)
    if [ $((now - err_ts)) -lt 600 ]; then
        echo "recent OAuth/auth error detected; run ./ctl.sh reconnect" >&2
        exit 1
    fi
fi

exit 0
