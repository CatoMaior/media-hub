#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE="$SCRIPT_DIR/.env"
ENV_EXAMPLE="$SCRIPT_DIR/.env.example"
CONFIG_DIR="$SCRIPT_DIR/config"
RCLONE_CONF="$CONFIG_DIR/rclone.conf"
RULES_CONF="$CONFIG_DIR/rules.conf"
RULES_EXAMPLE="$CONFIG_DIR/rules.conf.example"

# --- Helpers ------------------------------------------------------------------
log()  { printf '\033[1;34m[media-hub]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[media-hub]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[media-hub]\033[0m %s\n' "$*" >&2; }

detect_compose() {
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD=(docker-compose)
    else
        err "Neither 'docker compose' (v2) nor 'docker-compose' (v1) found."
        exit 1
    fi
}

load_env_file() {
    local file="$1"
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|\#*) continue ;;
        esac
        if [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
            local key="${line%%=*}"
            local val="${line#*=}"
            if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
                val="${BASH_REMATCH[1]}"
            fi
            export "$key=$val"
        fi
    done < "$file"
}

load_env() {
    load_env_file "$ENV_FILE"
}

require_env() {
    if [ ! -f "$ENV_FILE" ]; then
        err ".env not found. Run './ctl.sh init' first."
        exit 1
    fi
    load_env
}

resolve_path() {
    local p="$1"
    case "$p" in
        /*) printf '%s\n' "$p" ;;
        *)  printf '%s/%s\n' "$SCRIPT_DIR" "${p#./}" ;;
    esac
}

ensure_runtime_dirs() {
    load_env
    mkdir -p "$CONFIG_DIR" \
        "$(resolve_path "${REMOTE_FUSE_HOST:-./runtime/fuse}")" \
        "$(resolve_path "${REMOTE_MOUNT_HOST:-./runtime/fuse/remote}")" \
        "$(resolve_path "${MERGED_DIR:-./runtime/merged}")" \
        "$(resolve_path "${VFS_CACHE_DIR:-./runtime/rclone-cache}")" \
        "$(resolve_path "${MINIDLNA_CACHE_DIR:-./runtime/minidlna-cache}")"
}

prompt_var() {
    local var_name="$1"
    local prompt_text="$2"
    local default_val="$3"
    local is_secret="${4:-0}"
    local current_val="${!var_name:-$default_val}"
    local input=""

    if [ "$is_secret" = "1" ]; then
        local hint="empty"
        [ -n "$current_val" ] && hint="set"
        read -r -s -p "$prompt_text [$hint]: " input
        printf '\n'
    else
        read -r -p "$prompt_text [$current_val]: " input
    fi

    if [ -z "$input" ]; then
        printf -v "$var_name" '%s' "$current_val"
    else
        printf -v "$var_name" '%s' "$input"
    fi
}

wait_rclone_healthy() {
    local timeout="${1:-60}"
    local elapsed=0
    log "Waiting for media-hub-rclone to become healthy..."
    while [ "$elapsed" -lt "$timeout" ]; do
        local status
        status=$(docker inspect -f '{{.State.Health.Status}}' media-hub-rclone 2>/dev/null || echo "missing")
        if [ "$status" = "healthy" ]; then
            log "media-hub-rclone is healthy."
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    warn "Timed out waiting for media-hub-rclone healthy status (check './ctl.sh logs rclone')."
    return 1
}

trigger_merger_rescan() {
    if docker ps --format '{{.Names}}' | grep -qx 'media-hub-merger'; then
        docker kill -s SIGUSR1 media-hub-merger >/dev/null
        log "Triggered immediate merger rescan (SIGUSR1)."
    else
        warn "media-hub-merger is not running; skipping rescan signal."
    fi
}

# --- Commands -----------------------------------------------------------------
cmd_init() {
    detect_compose
    log "=== First-time setup wizard (media-hub) ==="

    # 1. Host prerequisite checks
    if ! command -v docker >/dev/null 2>&1; then
        err "Docker is not installed."
        exit 1
    fi
    if [ ! -e /dev/fuse ]; then
        warn "/dev/fuse not found! FUSE mounts inside Docker will fail."
    fi
    if [ -f /etc/fuse.conf ]; then
        if ! grep -Eq '^\s*user_allow_other' /etc/fuse.conf; then
            warn "'user_allow_other' is not enabled in /etc/fuse.conf. rclone --allow-other may fail."
            warn "Fix with: echo 'user_allow_other' | sudo tee -a /etc/fuse.conf"
        fi
    else
        warn "/etc/fuse.conf not found; ensure fuse3/fuse is installed and user_allow_other is enabled."
    fi

    if command -v timedatectl >/dev/null 2>&1; then
        local synced
        synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo "unknown")
        if [ "$synced" != "yes" ]; then
            warn "System clock NTP is not synchronized ($synced). OAuth tokens may fail if clock drifts!"
        fi
    fi

    # 2. Load existing .env or .env.example as defaults
    if [ -f "$ENV_FILE" ]; then
        log "Existing .env found; current values will be used as defaults."
        load_env
    elif [ -f "$ENV_EXAMPLE" ]; then
        load_env_file "$ENV_EXAMPLE"
    fi

    echo ""
    log "Configure environment (.env):"
    prompt_var TZ "Timezone" "${TZ:-Europe/Rome}"
    prompt_var LOCAL_MEDIA_DIR "Local media directory (read-only)" "${LOCAL_MEDIA_DIR:-/srv/media}"
    prompt_var REMOTE_FUSE_HOST "Shared FUSE parent directory on host" "$SCRIPT_DIR/runtime/fuse"
    REMOTE_MOUNT_HOST="$REMOTE_FUSE_HOST/remote"
    prompt_var MERGED_DIR "Merged library output directory" "$SCRIPT_DIR/runtime/merged"
    prompt_var VFS_CACHE_DIR "rclone VFS cache directory (use HDD, not small SD)" "${VFS_CACHE_DIR:-/srv/rclone-cache}"
    prompt_var MINIDLNA_CACHE_DIR "MiniDLNA cache/DB directory" "$SCRIPT_DIR/runtime/minidlna-cache"
    prompt_var RCLONE_REMOTE "rclone remote to mount" "${RCLONE_REMOTE:-cloud-crypt:}"
    prompt_var RCLONE_OAUTH_REMOTE "rclone OAuth base remote (for reconnect)" "${RCLONE_OAUTH_REMOTE:-cloud}"
    prompt_var VFS_CACHE_MAX_SIZE "rclone VFS cache max size" "${VFS_CACHE_MAX_SIZE:-30G}"
    prompt_var MINIDLNA_FRIENDLY_NAME "DLNA server friendly name" "${MINIDLNA_FRIENDLY_NAME:-Raspberry Pi}"
    prompt_var MINIDLNA_PORT "MiniDLNA HTTP port" "${MINIDLNA_PORT:-8200}"
    prompt_var TELEGRAM_BOT_TOKEN "Telegram bot token (optional, Enter to skip)" "${TELEGRAM_BOT_TOKEN:-}" 1
    prompt_var TELEGRAM_CHAT_ID "Telegram chat ID (optional, Enter to skip)" "${TELEGRAM_CHAT_ID:-}"

    cat > "$ENV_FILE" <<EOF
TZ=$TZ
LOCAL_MEDIA_DIR=$LOCAL_MEDIA_DIR
REMOTE_FUSE_HOST=$REMOTE_FUSE_HOST
REMOTE_MOUNT_HOST=$REMOTE_MOUNT_HOST
MERGED_DIR=$MERGED_DIR
VFS_CACHE_DIR=$VFS_CACHE_DIR
MINIDLNA_CACHE_DIR=$MINIDLNA_CACHE_DIR
RCLONE_REMOTE=$RCLONE_REMOTE
RCLONE_OAUTH_REMOTE=$RCLONE_OAUTH_REMOTE
VFS_CACHE_MAX_SIZE=$VFS_CACHE_MAX_SIZE
VFS_CACHE_MAX_AGE=${VFS_CACHE_MAX_AGE:-24h}
DIR_CACHE_TIME=${DIR_CACHE_TIME:-1000h}
POLL_INTERVAL=${POLL_INTERVAL:-30s}
RCLONE_UPLOAD_TRANSFERS=${RCLONE_UPLOAD_TRANSFERS:-1}
RCLONE_UPLOAD_BWLIMIT=${RCLONE_UPLOAD_BWLIMIT:-}
MERGER_INTERVAL=${MERGER_INTERVAL:-60}
MERGER_FILM_DIR=${MERGER_FILM_DIR:-Film}
MINIDLNA_FRIENDLY_NAME=$MINIDLNA_FRIENDLY_NAME
MINIDLNA_PORT=$MINIDLNA_PORT
MINIDLNA_ROOT_CONTAINER=${MINIDLNA_ROOT_CONTAINER:-B}
TELEGRAM_BOT_TOKEN=$TELEGRAM_BOT_TOKEN
TELEGRAM_CHAT_ID=$TELEGRAM_CHAT_ID
EOF
    chmod 600 "$ENV_FILE"
    log "Saved $ENV_FILE (chmod 600)."

    # 3. Ensure rules.conf & runtime directories
    mkdir -p "$CONFIG_DIR"
    if [ ! -f "$RULES_CONF" ] && [ -f "$RULES_EXAMPLE" ]; then
        cp "$RULES_EXAMPLE" "$RULES_CONF"
        log "Created $RULES_CONF from example."
    fi
    ensure_runtime_dirs
    log "Created runtime directories."

    # 4. Configure rclone.conf
    echo ""
    log "Configure rclone ($RCLONE_CONF):"
    echo "  1) Import an existing rclone.conf file"
    echo "  2) Create/edit rclone.conf interactively via rclone container"
    echo "  3) Skip (keep current / configure later)"
    local rclone_choice="3"
    if [ ! -f "$RCLONE_CONF" ]; then
        rclone_choice="1"
    fi
    read -r -p "Choose [1/2/3] (default $rclone_choice): " ans
    ans="${ans:-$rclone_choice}"

    case "$ans" in
        1)
            local src_conf=""
            read -r -p "Path to existing rclone.conf [/home/pi/Scripts/Cose belle/rclone.conf]: " src_conf
            src_conf="${src_conf:-/home/pi/Scripts/Cose belle/rclone.conf}"
            if [ -f "$src_conf" ]; then
                cp "$src_conf" "$RCLONE_CONF"
                chmod 600 "$RCLONE_CONF" 2>/dev/null || true
                log "Imported $RCLONE_CONF (chmod 600)."
            else
                err "File not found: $src_conf"
                exit 1
            fi
            ;;
        2)
            log "If running over SSH, forward port 53682 first: ssh -L 53682:localhost:53682 <user>@<host>"
            docker run --rm -it \
                -p 127.0.0.1:53682:53682 \
                -v "$CONFIG_DIR:/config/rclone:rw" \
                rclone/rclone:latest --config /config/rclone/rclone.conf config
            [ -f "$RCLONE_CONF" ] && chmod 600 "$RCLONE_CONF"
            ;;
        3)
            log "Skipped rclone.conf setup."
            ;;
        *)
            warn "Unknown option '$ans'; skipping."
            ;;
    esac

    # 5. Optional verification
    echo ""
    read -r -p "Run a quick rclone remote listing test now? [y/N]: " test_ans
    if [ "${test_ans:-N}" = "y" ] || [ "${test_ans:-N}" = "Y" ]; then
        if [ -f "$RCLONE_CONF" ]; then
            docker run --rm -v "$CONFIG_DIR:/config/rclone:rw" \
                rclone/rclone:latest --config /config/rclone/rclone.conf \
                lsd "$RCLONE_REMOTE" --max-depth 1
        else
            warn "Cannot test: $RCLONE_CONF missing."
        fi
    fi

    log "Init complete! Start the stack with: ./ctl.sh up"
}

cmd_up() {
    detect_compose
    require_env
    ensure_runtime_dirs
    if [ ! -f "$RCLONE_CONF" ]; then
        err "$RCLONE_CONF not found. Run './ctl.sh init' first."
        exit 1
    fi
    chmod 600 "$RCLONE_CONF" 2>/dev/null || true
    "${COMPOSE_CMD[@]}" up -d --build
}

cmd_down() {
    detect_compose
    require_env
    "${COMPOSE_CMD[@]}" down
}

cmd_restart() {
    detect_compose
    require_env
    "${COMPOSE_CMD[@]}" restart "$@"
}

cmd_status() {
    detect_compose
    require_env
    "${COMPOSE_CMD[@]}" ps
    echo ""
    local port="${MINIDLNA_PORT:-8200}"
    if curl -fsS "http://127.0.0.1:${port}/" >/dev/null 2>&1; then
        log "MiniDLNA HTTP status reachable at http://127.0.0.1:${port}/"
    else
        warn "MiniDLNA HTTP status not reachable on port ${port}."
    fi
}

cmd_logs() {
    detect_compose
    require_env
    "${COMPOSE_CMD[@]}" logs -f --tail=100 "$@"
}

cmd_reconnect() {
    require_env
    if [ ! -f "$RCLONE_CONF" ]; then
        err "$RCLONE_CONF not found. Run './ctl.sh init' first."
        exit 1
    fi

    local headless=0
    if [ "${1:-}" = "--headless" ]; then
        headless=1
    fi

    local remote_name="${RCLONE_OAUTH_REMOTE:-cloud}"
    remote_name="${remote_name%:}"

    if [ "$headless" -eq 1 ]; then
        log "Headless OAuth reconnect for '${remote_name}:'."
        log "On a machine with a browser, run: rclone authorize \"onedrive\""
        log "Then paste the resulting token JSON when prompted."
        docker run --rm -it \
            -v "$CONFIG_DIR:/config/rclone:rw" \
            rclone/rclone:latest \
            --config /config/rclone/rclone.conf \
            config reconnect "${remote_name}:" --auto-confirm=false
    else
        log "Interactive OAuth reconnect for '${remote_name}:' (port 53682)."
        log "If connected via SSH, make sure you forwarded the port:"
        log "  ssh -L 53682:localhost:53682 $(whoami)@$(hostname)"
        log "(Or re-run with './ctl.sh reconnect --headless' to paste a token manually.)"
        docker run --rm -it \
            -p 127.0.0.1:53682:53682 \
            -v "$CONFIG_DIR:/config/rclone:rw" \
            rclone/rclone:latest \
            --config /config/rclone/rclone.conf \
            config reconnect "${remote_name}:"
    fi

    chmod 600 "$RCLONE_CONF" 2>/dev/null || true

    if docker ps -a --format '{{.Names}}' | grep -qx 'media-hub-rclone'; then
        log "Restarting media-hub-rclone..."
        docker restart media-hub-rclone >/dev/null
        wait_rclone_healthy 60 || true
        trigger_merger_rescan
    fi
}

send_upload_notification() {
    local dest="$1"
    local log_file="$2"

    local tree_output pretty_tree report_file
    report_file="$(mktemp /tmp/media-hub-upload-report.XXXXXX)"

    tree_output=$(docker run --rm \
        -v "$CONFIG_DIR:/config/rclone:rw" \
        rclone/rclone:latest \
        --config /config/rclone/rclone.conf \
        ls "$dest" --human-readable 2>/dev/null || true)
    pretty_tree=$(printf '%s\n' "$tree_output" | awk '{$1=""; print $0}')

    {
        if [ -f "$log_file" ]; then
            cat "$log_file"
            printf '\n\n'
        fi
        printf '=== Directory Tree (%s) ===\n%s\n' "$dest" "$pretty_tree"
    } > "$report_file"

    if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; then
        log "Sending Telegram upload notification..."
        curl -fsS -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" \
            -F "chat_id=${TELEGRAM_CHAT_ID}" \
            -F "caption=Upload completed to '${dest}'" \
            -F "document=@${report_file};filename=Upload_log.txt" >/dev/null \
            || warn "Telegram notification failed."
    else
        log "Telegram not configured (TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID empty); skipping notification."
    fi

    rm -f "$report_file"
}

cmd_upload() {
    require_env
    if [ ! -f "$RCLONE_CONF" ]; then
        err "$RCLONE_CONF not found."
        exit 1
    fi

    local dest_base="${RCLONE_REMOTE:-cloud-crypt:}"
    local subdir=""
    local notify_only=0
    local sources=()

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --to)
                shift
                subdir="${1:-}"
                subdir="${subdir#/}"
                subdir="${subdir%/}"
                ;;
            -n|--notification-only)
                notify_only=1
                ;;
            -h|--help)
                cat <<EOF
Usage: ./ctl.sh upload [OPTIONS] <SOURCE1> [SOURCE2 ...]

Options:
  --to <subdir>            Upload into a specific remote subdirectory (e.g. --to Film)
  -n, --notification-only  Only send the Telegram notification + remote tree
  -h, --help               Show this help
EOF
                return 0
                ;;
            *)
                sources+=("$1")
                ;;
        esac
        shift
    done

    local dest="$dest_base"
    if [ -n "$subdir" ]; then
        dest="${dest_base%/}/$subdir"
    fi

    local log_file
    log_file="$(mktemp /tmp/media-hub-upload.XXXXXX.log)"
    trap 'rm -f "$log_file"' RETURN

    if [ "$notify_only" -eq 1 ]; then
        send_upload_notification "$dest" "$log_file"
        return 0
    fi

    if [ "${#sources[@]}" -eq 0 ]; then
        err "At least one source path is required."
        exit 1
    fi

    local transfers="${RCLONE_UPLOAD_TRANSFERS:-1}"
    local bw_args=()
    if [ -n "${RCLONE_UPLOAD_BWLIMIT:-}" ]; then
        bw_args=(--bwlimit "$RCLONE_UPLOAD_BWLIMIT")
    fi

    for src in "${sources[@]}"; do
        if [ ! -e "$src" ]; then
            warn "'$src' does not exist; skipping."
            continue
        fi
        local abs_src
        abs_src="$(cd "$(dirname "$src")" && pwd)/$(basename "$src")"
        local base
        base="$(basename "$abs_src")"
        local target="$dest"
        if [ -d "$abs_src" ]; then
            target="${dest%/}/$base"
        fi

        log "Uploading '$abs_src' -> '$target' (transfers=$transfers, bwlimit=${RCLONE_UPLOAD_BWLIMIT:-unlimited})..."
        docker run --rm -it \
            -v "$CONFIG_DIR:/config/rclone:rw" \
            -v "$abs_src:/upload/$base:ro" \
            -v "$log_file:/tmp/upload.log:rw" \
            rclone/rclone:latest \
            --config /config/rclone/rclone.conf \
            --copy-links \
            --log-file /tmp/upload.log \
            --log-level INFO \
            --transfers "$transfers" \
            "${bw_args[@]}" \
            --order-by name,asc \
            copy -P "/upload/$base" "$target"
    done

    if docker ps --format '{{.Names}}' | grep -qx 'media-hub-rclone'; then
        log "Refreshing rclone VFS directory cache..."
        docker exec media-hub-rclone rclone rc --url http://127.0.0.1:5572 vfs/refresh recursive=true >/dev/null || true
    fi

    trigger_merger_rescan
    send_upload_notification "$dest" "$log_file"
}

cmd_rescan() {
    require_env
    if [ "${1:-}" = "--full" ]; then
        local cache_dir
        cache_dir="$(resolve_path "${MINIDLNA_CACHE_DIR:-./runtime/minidlna-cache}")"
        mkdir -p "$cache_dir"
        touch "$cache_dir/.force-rebuild"
        trigger_merger_rescan
        detect_compose
        log "Restarting minidlna with full DB rebuild (-R)..."
        "${COMPOSE_CMD[@]}" restart minidlna
    else
        trigger_merger_rescan
    fi
}

cmd_dry_run() {
    detect_compose
    require_env
    "${COMPOSE_CMD[@]}" run --rm merger python3 -u /app/merger.py --once --dry-run
}

cmd_deploy() {
    local target="${1:-}"
    local remote_dir="${2:-~/Docker/media-hub}"
    if [ -z "$target" ]; then
        err "Usage: ./ctl.sh deploy <user@host> [remote_dir]"
        exit 1
    fi
    log "Deploying media-hub to ${target}:${remote_dir}..."
    rsync -avz --delete \
        --exclude '.env' \
        --exclude 'config/rclone.conf' \
        --exclude 'config/rules.conf' \
        --exclude 'runtime/' \
        --exclude '*.log' \
        --exclude '__pycache__/' \
        "$SCRIPT_DIR/" "${target}:${remote_dir}/"
    log "Deploy complete."
}

usage() {
    cat <<EOF
Usage: ./ctl.sh <command> [args...]

Commands:
  init                   Interactive first-time setup (.env, rclone.conf, dirs)
  up                     Build and start all services in background
  down                   Stop and remove containers
  restart [service]      Restart all or a single service
  status                 Show container status and MiniDLNA reachability
  logs [service]         Follow container logs
  reconnect [--headless] Refresh OAuth token (port-forward 53682 or token paste)
  upload [opts] <path..> Upload files/folders to remote & refresh library
  rescan [--full]        Trigger merger rescan (--full rebuilds MiniDLNA DB)
  dry-run                Preview merger symlink changes without touching disk
  deploy <host> [dir]    Rsync stack to remote host (excluding secrets/runtime)
EOF
}

cmd="${1:-}"
[ -z "$cmd" ] && { usage; exit 1; }
shift

case "$cmd" in
    init)      cmd_init "$@" ;;
    up)        cmd_up "$@" ;;
    down)      cmd_down "$@" ;;
    restart)   cmd_restart "$@" ;;
    status)    cmd_status "$@" ;;
    logs)      cmd_logs "$@" ;;
    reconnect) cmd_reconnect "$@" ;;
    upload)    cmd_upload "$@" ;;
    rescan)    cmd_rescan "$@" ;;
    dry-run)   cmd_dry_run "$@" ;;
    deploy)    cmd_deploy "$@" ;;
    -h|--help|help) usage ;;
    *)
        err "Unknown command: $cmd"
        usage
        exit 1
        ;;
esac
