#!/bin/sh
set -eu

CONF="/config/rclone/rclone.conf"
MOUNT_POINT="/fuse/remote"
CACHE_DIR="/cache"
AUTH_ERR_FILE="/tmp/auth_error"
ALERT_STAMP_FILE="/tmp/auth_alert_last"
ALERT_COOLDOWN=21600 # 6 hours

mkdir -p "$MOUNT_POINT" "$CACHE_DIR" "$(dirname "$CONF")"

if [ ! -f "$CONF" ]; then
    echo "[rclone] ERROR: $CONF not found. Run './ctl.sh init' on the host first." >&2
    exit 1
fi

cleanup_mount() {
    fusermount3 -uz "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null || true
}

cleanup_mount
rm -f "$AUTH_ERR_FILE"

RCLONE_PID=""
shutdown() {
    echo "[rclone] Received shutdown signal, unmounting $MOUNT_POINT..."
    if [ -n "$RCLONE_PID" ] && kill -0 "$RCLONE_PID" 2>/dev/null; then
        kill -TERM "$RCLONE_PID" 2>/dev/null || true
        wait "$RCLONE_PID" 2>/dev/null || true
    fi
    cleanup_mount
    exit 0
}
trap shutdown INT TERM

send_auth_alert() {
    msg="$1"
    [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || return 0
    now=$(date +%s)
    last=0
    if [ -f "$ALERT_STAMP_FILE" ]; then
        last=$(cat "$ALERT_STAMP_FILE" 2>/dev/null || echo 0)
    fi
    if [ $((now - last)) -lt "$ALERT_COOLDOWN" ]; then
        return 0
    fi
    echo "$now" > "$ALERT_STAMP_FILE"
    text="[media-hub] OAuth/Auth error on rclone (${RCLONE_REMOTE:-cloud-crypt:}).
Run: ./ctl.sh reconnect
Details: $msg"
    curl -fsS -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${text}" >/dev/null 2>&1 || true
}

monitor_logs() {
    while IFS= read -r line; do
        printf '%s\n' "$line"
        case "$line" in
            *"invalid_grant"*|*"AADSTS"*|*"token expired"*|*"couldn't fetch token"*|*"401 Unauthorized"*)
                date +%s > "$AUTH_ERR_FILE"
                send_auth_alert "$line"
                ;;
        esac
    done
}

LOG_PIPE="/tmp/rclone_log.pipe"
rm -f "$LOG_PIPE"
mkfifo "$LOG_PIPE"
monitor_logs < "$LOG_PIPE" &
MON_PID=$!

echo "[rclone] Mounting ${RCLONE_REMOTE:-cloud-crypt:} at $MOUNT_POINT (cache: $CACHE_DIR, max: ${VFS_CACHE_MAX_SIZE:-30G}, buf: ${VFS_BUFFER_SIZE:-0}, chunk: ${VFS_READ_CHUNK_SIZE:-16M}->${VFS_READ_CHUNK_SIZE_LIMIT:-64M}, read-ahead: ${VFS_READ_AHEAD:-0})..."

rclone mount "${RCLONE_REMOTE:-cloud-crypt:}" "$MOUNT_POINT" \
    --config "$CONF" \
    --allow-other \
    --vfs-cache-mode full \
    --cache-dir "$CACHE_DIR" \
    --vfs-cache-max-size "${VFS_CACHE_MAX_SIZE:-30G}" \
    --vfs-cache-max-age "${VFS_CACHE_MAX_AGE:-24h}" \
    --buffer-size "${VFS_BUFFER_SIZE:-0}" \
    --vfs-read-chunk-size "${VFS_READ_CHUNK_SIZE:-16M}" \
    --vfs-read-chunk-size-limit "${VFS_READ_CHUNK_SIZE_LIMIT:-64M}" \
    --vfs-read-ahead "${VFS_READ_AHEAD:-0}" \
    --dir-cache-time "${DIR_CACHE_TIME:-1000h}" \
    --poll-interval "${POLL_INTERVAL:-30s}" \
    --rc \
    --rc-addr :5572 \
    --rc-no-auth \
    --log-level INFO \
    > "$LOG_PIPE" 2>&1 &
RCLONE_PID=$!

set +e
wait "$RCLONE_PID"
RC=$?
set -e

rm -f "$LOG_PIPE"
wait "$MON_PID" 2>/dev/null || true
cleanup_mount
exit "$RC"
