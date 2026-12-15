# media-hub

Portable Docker Compose stack combining a local media library and an encrypted `rclone` cloud mount into a unified DLNA server (**MiniDLNA**) with automatic multi-version movie grouping, `inotify` live updates, and zero host dependencies beyond Docker.

## Architecture

```text
  Local Media Library ──(ro)──┐
                              ├──▶ merger (Python daemon) ──▶ /data/merged (symlinks) ──▶ minidlna (DLNA/UPnP :8200)
  rclone (FUSE rshared) ──────┘        ▲                                                      ▲
    ├── VFS Cache (HDD)                └───────── ./ctl.sh (rescan / upload / reconnect) ─────┘
    └── RC API (:5572) + OAuth monitor ──▶ Telegram alerts (optional)
```

### Services

- **`rclone`**: Mounts an encrypted `rclone` remote via FUSE (`rshared`), stores VFS cache on external storage (`VFS_CACHE_DIR`), exposes the internal RC API (`:5572`), and monitors logs for OAuth token expiration.
- **`merger`**: Python daemon that auto-discovers local and remote media, groups multi-version movies under `Film/<Title>/<File>`, merges series folders recursively, and updates symlinks incrementally (never `rmtree`, with anti-empty protection if the remote mount drops).
- **`minidlna`**: Serves `/data/merged` over DLNA/UPnP (`network_mode: host`, `wide_links=yes`, `inotify=yes`).

## Quick Start

```bash
./ctl.sh init      # interactive setup (.env, config/rclone.conf, config/rules.conf)
./ctl.sh dry-run   # optional: preview the merged symlink tree
./ctl.sh up        # build and start all services
./ctl.sh status    # inspect container health and mounts
```

## Management CLI (`./ctl.sh`)

| Command | Description |
| :--- | :--- |
| `./ctl.sh init` | Interactive first-time setup (generates `.env` and `config/rclone.conf`) |
| `./ctl.sh up` | Start the Docker Compose stack |
| `./ctl.sh down` | Stop the stack |
| `./ctl.sh restart` | Restart all services |
| `./ctl.sh status` | Show container status and mount health |
| `./ctl.sh logs [service]` | Tail logs for all services or a specific container |
| `./ctl.sh reconnect [--headless]` | Refresh `rclone` OAuth token (port-forward `53682` or manual token paste) |
| `./ctl.sh upload [--to DIR] <file>` | Upload media to the encrypted remote, refresh VFS cache, and rescan |
| `./ctl.sh rescan` | Trigger an immediate `merger` rescan |
| `./ctl.sh dry-run` | Preview the merged symlink tree without writing changes |
| `./ctl.sh deploy <host> [dir]` | Rsync the stack to a remote host (excluding secrets and `runtime/`) |

## Credential Refresh (`rclone` OAuth)

`rclone` persists refreshed OAuth tokens automatically into `./config/rclone.conf` (mounted as a `:rw` directory). If your provider revokes the refresh token:

1. If Telegram is configured in `.env`, `rclone` sends an alert.
2. Refresh via SSH port-forwarding (no browser needed on the headless host):
   ```bash
   ssh -L 53682:localhost:53682 user@host
   ./ctl.sh reconnect
   ```
3. Headless fallback (paste the token from `rclone authorize "<backend>"` run on your PC):
   ```bash
   ./ctl.sh reconnect --headless
   ```

## Uploading Media

```bash
./ctl.sh upload /path/to/Movie.mkv
./ctl.sh upload --to Film /path/to/Movie.mkv
```

Uploads run inside an ephemeral `rclone` container (unlimited speed by default; set `RCLONE_UPLOAD_BWLIMIT` in `.env` if needed), refresh the VFS cache, trigger `merger`, and optionally notify via Telegram.

## Custom Merging Rules

Copy `config/rules.conf.example` to `config/rules.conf` (or let `./ctl.sh init` create it) to add `@ignore` patterns, `@ignore_dir` exclusions, or custom `pattern -> destination` path overrides.

## Project Structure

```text
media-hub/
├── config/
│   └── rules.conf.example   # Optional merger ignore/routing rules template
├── merger/                  # Python incremental symlink merger container
├── minidlna/                # MiniDLNA container & entrypoint
├── rclone/                  # rclone FUSE mount, healthcheck & OAuth monitor
├── .env.example             # Environment configuration template
├── ctl.sh                   # Stack management CLI
├── docker-compose.yml       # Service definitions
└── README.md
```
