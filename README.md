# media-hub

Portable Docker Compose stack combining a local video library and an encrypted `rclone` cloud mount into a unified DLNA server (**MiniDLNA**) with automatic multi-version video grouping, `inotify` live updates, and zero host dependencies beyond Docker.

## Architecture

```text
  Local Video Library ──(ro)──┐
                              ├──▶ merger (Python daemon) ──▶ /data/merged (symlinks) ──▶ minidlna (DLNA/UPnP :8200)
  rclone (FUSE rshared) ──────┘        ▲                                                      ▲
    ├── VFS Cache (HDD)                └───────── ./ctl.sh (rescan / upload / reconnect) ─────┘
    └── RC API (:5572) + OAuth monitor ──▶ Telegram alerts (optional)
```

### Services

- **`rclone`**: Mounts an encrypted `rclone` remote via FUSE (`rshared`), stores VFS cache on external storage (`VFS_CACHE_DIR`), exposes the internal RC API (`:5572`), and monitors logs for OAuth token expiration.
- **`merger`**: Python daemon that auto-discovers local and remote video files, groups multiple versions of the same title under `<MERGER_FILM_DIR>/<Title>/<File>`, merges nested collections recursively, and updates symlinks incrementally (never `rmtree`, with anti-empty protection if the remote mount drops).
- **`minidlna`**: Serves `/data/merged` over DLNA/UPnP (`network_mode: host`, `wide_links=yes`, `inotify=yes`).

## Example: Merged Library Layout

`merger` combines your local directory and your mounted `rclone` remote into a single symlink tree (all titles below are public-domain works):

```text
Local ($LOCAL_MEDIA_DIR)
├── Nosferatu (1922) - 720p.mkv
├── Metropolis (1927).mkv
└── Charlie Chaplin Shorts/
    └── The Tramp (1915).mkv

Remote ($REMOTE_MOUNT_HOST)
├── Nosferatu (1922) - 1080p.mkv
└── Charlie Chaplin Shorts/
    └── The Kid (1921).mkv
```

Resulting merged tree served by MiniDLNA (`/data/merged`, with `MERGER_FILM_DIR=Videos`):

```text
/data/merged
├── Videos/
│   ├── Nosferatu (1922)/                   # multi-version video files grouped automatically
│   │   ├── Nosferatu (1922) - 720p.mkv     -> local
│   │   └── Nosferatu (1922) - 1080p.mkv    -> remote
│   └── Metropolis (1927).mkv               -> local (single version stays flat)
└── Charlie Chaplin Shorts/                 # nested folders merged recursively
    ├── The Tramp (1915).mkv                -> local
    └── The Kid (1921).mkv                  -> remote
```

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
| `./ctl.sh upload [--to DIR] <file>` | Upload video files to the encrypted remote, refresh VFS cache, and rescan |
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

## Uploading Video Files

```bash
./ctl.sh upload /path/to/Nosferatu_1922.mkv
./ctl.sh upload --to Videos /path/to/Metropolis_1927.mkv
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
