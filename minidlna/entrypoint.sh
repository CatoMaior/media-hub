#!/bin/sh
set -eu

DB_DIR="/var/cache/minidlna"
LOG_DIR="/var/log/minidlna"
CONF_FILE="/etc/minidlna.conf"
REBUILD_FLAG="$DB_DIR/.force-rebuild"
PID_FILE="/run/minidlna/minidlna.pid"

mkdir -p "$DB_DIR" "$LOG_DIR" "$(dirname "$PID_FILE")"
rm -f "$PID_FILE"

cat > "$CONF_FILE" <<EOF
media_dir=V,/data/merged
db_dir=$DB_DIR
log_dir=$LOG_DIR
root_container=${MINIDLNA_ROOT_CONTAINER:-B}
port=${MINIDLNA_PORT:-8200}
friendly_name=${MINIDLNA_FRIENDLY_NAME:-Media Hub}
inotify=yes
wide_links=yes
enable_tivo=no
strict_dlna=no
notify_interval=60
EOF

SCAN_FLAG="-r"
if [ -f "$REBUILD_FLAG" ]; then
    echo "[minidlna] Force rebuild requested (-R)"
    rm -f "$REBUILD_FLAG"
    SCAN_FLAG="-R"
fi

echo "[minidlna] Starting minidlnad ($SCAN_FLAG) on port ${MINIDLNA_PORT:-8200}..."
exec minidlnad -d -P "$PID_FILE" -f "$CONF_FILE" "$SCAN_FLAG"
