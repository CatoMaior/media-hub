#!/usr/bin/env python3
"""Incremental, auto-discovering media symlink merger for local + remote libraries."""

from __future__ import annotations

import argparse
import fnmatch
import logging
import os
import re
import signal
import sys
import threading
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath
from typing import Dict, List, Optional, Set, Tuple

VIDEO_EXTENSIONS = {
    ".mkv", ".mp4", ".avi", ".mov", ".m4v",
    ".webm", ".ts", ".wmv", ".flv", ".mpg", ".mpeg",
}
TEMP_PATTERNS = ("*.part", "*.tmp", "*.crdownload", "*.!qB")

_LANG_TAG_AT_END_RE = re.compile(r"\s*\([^)]*\)\s*$")


def clean_title_from_stem(stem: str) -> str:
    left = stem.rsplit(" - ", 1)[0].strip()
    left = _LANG_TAG_AT_END_RE.sub("", left).strip()
    return left or stem


def extract_res_from_stem(stem: str) -> str:
    parts = stem.rsplit(" - ", 1)
    return parts[1].strip() if len(parts) == 2 else ""


@dataclass
class Rule:
    pattern: str
    dest: str
    line_no: int = 0


@dataclass
class RulesConfig:
    ignore_patterns: List[str]
    ignore_dirnames: Set[str]
    rules: List[Rule]


@dataclass
class SyncState:
    prev_remote_ok: Optional[bool] = None
    seen_local_stats: Dict[PurePosixPath, Tuple[int, int]] = field(default_factory=dict)
    synced_local_stats: Dict[PurePosixPath, Tuple[int, int]] = field(default_factory=dict)
    deferred_logged: Set[PurePosixPath] = field(default_factory=set)


def parse_rules(rules_path: Path) -> RulesConfig:
    cfg = RulesConfig(ignore_patterns=[], ignore_dirnames=set(), rules=[])
    if not rules_path.is_file():
        return cfg

    for line_no, raw in enumerate(rules_path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("@ignore_dir"):
            parts = line.split(maxsplit=1)
            if len(parts) == 2 and parts[1].strip():
                cfg.ignore_dirnames.add(parts[1].strip())
            continue
        if line.startswith("@ignore"):
            parts = line.split(maxsplit=1)
            if len(parts) == 2 and parts[1].strip():
                cfg.ignore_patterns.append(parts[1].strip())
            continue
        if "->" in line:
            left, right = line.split("->", 1)
            patt = left.strip().lstrip("/")
            dest = right.strip()
            if patt and dest:
                cfg.rules.append(Rule(pattern=patt, dest=dest, line_no=line_no))
            continue
        logging.warning("rules.conf line %d ignored (unrecognized syntax): %s", line_no, raw)

    return cfg


def is_ignored(rel: PurePosixPath, cfg: RulesConfig) -> bool:
    for part in rel.parts:
        if part.startswith("."):
            return True
        if part in cfg.ignore_dirnames:
            return True
    name = rel.name
    for patt in TEMP_PATTERNS:
        if fnmatch.fnmatch(name, patt):
            return True
    rel_str = rel.as_posix()
    for patt in cfg.ignore_patterns:
        if fnmatch.fnmatch(name, patt) or fnmatch.fnmatch(rel_str, patt):
            return True
    return False


def match_rule(rel: PurePosixPath, rules: List[Rule]) -> Optional[Rule]:
    rel_str = rel.as_posix()
    for r in rules:
        if fnmatch.fnmatch(rel_str, r.pattern):
            return r
    return None


def expand_rule_dest(rel: PurePosixPath, rule: Rule) -> PurePosixPath:
    if rule.dest == ".":
        return rel
    stem = rel.stem
    parent = rel.parent.as_posix()
    if parent == ".":
        parent = ""
    mapping = {
        "REL": rel.as_posix(),
        "FILE": rel.name,
        "DIR": parent,
        "STEM": stem,
        "EXT": rel.suffix,
        "TITLE": clean_title_from_stem(stem),
        "RES": extract_res_from_stem(stem),
    }
    dest = rule.dest
    for k, v in mapping.items():
        dest = dest.replace(f"${{{k}}}", v).replace(f"${k}", v)
    dest = re.sub(r"/+", "/", dest).strip("/")
    return PurePosixPath(dest)


def is_remote_available(remote_root: Path) -> bool:
    try:
        if not remote_root.is_dir():
            return False
    except OSError:
        return False

    # Check /proc/mounts first if running on Linux
    proc_mounts = Path("/proc/mounts")
    if proc_mounts.is_file():
        try:
            remote_resolved = str(remote_root.resolve())
            mounts_text = proc_mounts.read_text(encoding="utf-8", errors="ignore")
            for line in mounts_text.splitlines():
                parts = line.split()
                if len(parts) >= 3 and parts[1] == remote_resolved and "fuse" in parts[2]:
                    try:
                        next(remote_root.iterdir())
                        return True
                    except (StopIteration, OSError):
                        return False
        except OSError:
            return False

    # Fallback (e.g. local tests without FUSE): check if directory has any non-hidden entry
    try:
        for entry in remote_root.iterdir():
            if not entry.name.startswith("."):
                return True
    except OSError:
        return False
    return False


def scan_root(root: Path, cfg: RulesConfig) -> List[Tuple[PurePosixPath, Path]]:
    found: List[Tuple[PurePosixPath, Path]] = []
    try:
        if not root.is_dir():
            return found
    except OSError:
        return found
    try:
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            cur = Path(dirpath)
            rel_dir = cur.relative_to(root)
            dirnames[:] = sorted(
                d for d in dirnames
                if not d.startswith(".") and d not in cfg.ignore_dirnames
            )
            for fname in sorted(filenames):
                rel = PurePosixPath(*(rel_dir.parts + (fname,)))
                if is_ignored(rel, cfg):
                    continue
                found.append((rel, cur / fname))
    except OSError as exc:
        logging.warning("Error scanning '%s': %s", root, exc)
    return found


def filter_stable_local(
    local_items: List[Tuple[PurePosixPath, Path]],
    state: SyncState,
    min_age: float,
) -> Tuple[List[Tuple[PurePosixPath, Path]], Set[Path], Dict[PurePosixPath, Tuple[int, int]]]:
    """Defer local files that appear to be actively written/copied.

    Returns (ready_items, force_refresh_targets, current_stats_map).
    """
    now = time.time()
    ready: List[Tuple[PurePosixPath, Path]] = []
    force_refresh: Set[Path] = set()
    cur_stats: Dict[PurePosixPath, Tuple[int, int]] = {}
    still_deferred: Set[PurePosixPath] = set()

    for rel, abs_path in local_items:
        try:
            st = abs_path.stat()
        except OSError:
            continue
        sig = (st.st_size, st.st_mtime_ns)
        cur_stats[rel] = sig

        age = now - st.st_mtime
        prev_sig = state.seen_local_stats.get(rel)
        is_changing = prev_sig is not None and prev_sig != sig
        is_too_new = min_age > 0 and age < min_age

        if is_too_new or is_changing:
            still_deferred.add(rel)
            if rel not in state.deferred_logged:
                reason = "size/mtime changed" if is_changing else f"age {age:.0f}s < {min_age:.0f}s"
                logging.info("Deferring unstable local file '%s' (%s).", rel, reason)
            continue

        # File is stable now
        prev_synced = state.synced_local_stats.get(rel)
        if prev_synced is not None and prev_synced != sig:
            force_refresh.add(abs_path)
        ready.append((rel, abs_path))

    state.seen_local_stats = cur_stats
    state.deferred_logged = still_deferred
    return ready, force_refresh, {rel: cur_stats[rel] for rel, _ in ready}


def build_desired_tree(
    local_items: List[Tuple[PurePosixPath, Path]],
    remote_items: List[Tuple[PurePosixPath, Path]],
    cfg: RulesConfig,
    film_dir: str,
) -> Dict[PurePosixPath, Path]:
    """Return mapping: relative destination path -> target path."""
    desired: Dict[PurePosixPath, Path] = {}

    items: List[Tuple[str, PurePosixPath, Path]] = []
    for rel, abs_path in local_items:
        items.append(("local", rel, abs_path))
    for rel, abs_path in remote_items:
        items.append(("remote", rel, abs_path))

    film_videos: List[Tuple[str, PurePosixPath, Path, str]] = []
    film_sidecars: List[Tuple[str, PurePosixPath, Path]] = []

    def add_dest(dst: PurePosixPath, target: Path, src_kind: str) -> None:
        if dst in desired:
            if src_kind == "local":
                desired[dst] = target
            return
        desired[dst] = target

    for src_kind, rel, abs_path in items:
        rule = match_rule(rel, cfg.rules)
        if rule is not None:
            dst = expand_rule_dest(rel, rule)
            add_dest(dst, abs_path, src_kind)
            continue

        if len(rel.parts) >= 2 and rel.parts[0] == film_dir:
            if rel.suffix.lower() in VIDEO_EXTENSIONS:
                title = clean_title_from_stem(rel.stem)
                film_videos.append((src_kind, rel, abs_path, title))
            else:
                film_sidecars.append((src_kind, rel, abs_path))
            continue

        add_dest(rel, abs_path, src_kind)

    groups: Dict[str, List[Tuple[str, PurePosixPath, Path, str]]] = defaultdict(list)
    for entry in film_videos:
        key = entry[3].casefold()
        groups[key].append(entry)

    stem_to_film_folder: Dict[str, str] = {}
    for _, entries in groups.items():
        distinct_names = {e[1].name for e in entries}
        if len(distinct_names) >= 2:
            canonical_title = entries[0][3]
            for src_kind, rel, abs_path, _ in entries:
                dst = PurePosixPath(film_dir) / canonical_title / rel.name
                add_dest(dst, abs_path, src_kind)
                stem_to_film_folder[rel.stem.casefold()] = canonical_title
        else:
            for src_kind, rel, abs_path, _ in entries:
                dst = PurePosixPath(film_dir) / rel.name
                add_dest(dst, abs_path, src_kind)

    for src_kind, rel, abs_path in film_sidecars:
        folder = stem_to_film_folder.get(rel.stem.casefold())
        if folder:
            dst = PurePosixPath(film_dir) / folder / rel.name
        else:
            dst = PurePosixPath(film_dir) / rel.name
        add_dest(dst, abs_path, src_kind)

    return desired


def existing_remote_symlinks(out_root: Path, remote_prefix: str) -> bool:
    if not out_root.is_dir():
        return False
    for dirpath, _, filenames in os.walk(out_root):
        for fname in filenames:
            p = Path(dirpath) / fname
            if p.is_symlink():
                try:
                    if os.readlink(p).startswith(remote_prefix):
                        return True
                except OSError:
                    pass
    return False


def sync_tree(
    out_root: Path,
    desired: Dict[PurePosixPath, Path],
    remote_prefix: str,
    preserve_remote: bool,
    dry_run: bool,
    refresh_remote: bool = False,
    force_refresh_targets: Optional[Set[Path]] = None,
) -> Tuple[int, int, int, int]:
    """Incrementally sync symlinks in out_root. Returns (added, updated, removed, kept_remote)."""
    added = updated = removed = kept_remote = 0
    refresh_targets = force_refresh_targets or set()

    if not dry_run:
        out_root.mkdir(parents=True, exist_ok=True)

    # 1. Remove orphaned symlinks (and stale non-dir files), respecting preserve_remote
    if out_root.is_dir():
        for dirpath, _, filenames in os.walk(out_root, topdown=False):
            cur = Path(dirpath)
            for fname in filenames:
                p = cur / fname
                rel = PurePosixPath(*p.relative_to(out_root).parts)
                if rel in desired:
                    continue
                if preserve_remote and p.is_symlink():
                    try:
                        if os.readlink(p).startswith(remote_prefix):
                            kept_remote += 1
                            continue
                    except OSError:
                        pass
                removed += 1
                if dry_run:
                    logging.info("[DRY-RUN] REMOVE %s", rel)
                else:
                    p.unlink(missing_ok=True)

    # 2. Create or update desired symlinks
    for rel, target in sorted(desired.items()):
        dst = out_root / Path(*rel.parts)
        target_str = str(target)
        must_refresh = (
            (refresh_remote and target_str.startswith(remote_prefix))
            or (target in refresh_targets)
        )
        if dst.is_symlink():
            try:
                same_target = os.readlink(dst) == target_str
            except OSError:
                same_target = False
            if same_target and not must_refresh:
                continue
            updated += 1
            if dry_run:
                logging.info("[DRY-RUN] UPDATE %s -> %s", rel, target_str)
            else:
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.unlink(missing_ok=True)
                dst.symlink_to(target_str)
        elif dst.exists():
            updated += 1
            if dry_run:
                logging.info("[DRY-RUN] REPLACE %s -> %s", rel, target_str)
            else:
                dst.unlink()
                dst.symlink_to(target_str)
        else:
            added += 1
            if dry_run:
                logging.info("[DRY-RUN] ADD    %s -> %s", rel, target_str)
            else:
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.symlink_to(target_str)

    # 3. Prune empty directories bottom-up
    if not dry_run and out_root.is_dir():
        for dirpath, _, _ in os.walk(out_root, topdown=False):
            cur = Path(dirpath)
            if cur == out_root:
                continue
            try:
                if not any(cur.iterdir()):
                    cur.rmdir()
            except OSError:
                pass

    return added, updated, removed, kept_remote


def run_sync(args: argparse.Namespace, state: Optional[SyncState] = None) -> int:
    local_root = Path(args.local)
    remote_root = Path(args.remote)
    out_root = Path(args.out)
    rules_path = Path(args.rules)

    cfg = parse_rules(rules_path)
    remote_ok = is_remote_available(remote_root)
    try:
        remote_prefix = str(remote_root.resolve(strict=False)).rstrip("/") + "/"
    except OSError:
        remote_prefix = str(remote_root).rstrip("/") + "/"

    preserve_remote = False
    refresh_remote = False

    if not remote_ok:
        if existing_remote_symlinks(out_root, remote_prefix):
            preserve_remote = True
            logging.warning(
                "Remote mount '%s' is unavailable or empty; preserving existing remote symlinks in '%s' (anti-empty protection).",
                remote_root,
                out_root,
            )
        else:
            logging.warning("Remote mount '%s' is unavailable or empty; syncing local media only.", remote_root)
    elif state is not None and state.prev_remote_ok is False:
        refresh_remote = True
        logging.info("Remote mount '%s' recovered; refreshing remote symlinks to trigger MiniDLNA inotify.", remote_root)

    raw_local_items = scan_root(local_root, cfg)
    force_refresh_targets: Set[Path] = set()
    ready_local_stats: Dict[PurePosixPath, Tuple[int, int]] = {}

    if state is not None and not args.dry_run and not args.once:
        local_items, force_refresh_targets, ready_local_stats = filter_stable_local(
            raw_local_items, state, args.min_age,
        )
    else:
        local_items = raw_local_items

    remote_items = scan_root(remote_root, cfg) if remote_ok else []

    desired = build_desired_tree(
        local_items=local_items,
        remote_items=remote_items,
        cfg=cfg,
        film_dir=args.film_dir,
    )

    if args.dry_run:
        logging.info("[DRY-RUN] Planned total symlinks: %d", len(desired))
        for rel, target in sorted(desired.items()):
            logging.info("[DRY-RUN] PLAN   %s -> %s", rel, target)

    added, updated, removed, kept_remote = sync_tree(
        out_root=out_root,
        desired=desired,
        remote_prefix=remote_prefix,
        preserve_remote=preserve_remote,
        dry_run=args.dry_run,
        refresh_remote=refresh_remote,
        force_refresh_targets=force_refresh_targets,
    )

    if state is not None:
        state.prev_remote_ok = remote_ok
        if not args.dry_run:
            state.synced_local_stats = ready_local_stats

    if args.dry_run or added or updated or removed or kept_remote:
        logging.info(
            "Sync complete: total=%d added=%d updated=%d removed=%d preserved_remote=%d",
            len(desired), added, updated, removed, kept_remote,
        )
    return 0


def main() -> int:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [merger] %(levelname)s: %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    parser = argparse.ArgumentParser(description="Incremental media library symlink merger")
    parser.add_argument("--local", default=os.environ.get("MERGER_LOCAL_DIR", "/data/local"))
    parser.add_argument("--remote", default=os.environ.get("MERGER_REMOTE_DIR", "/data/remote"))
    parser.add_argument("--out", default=os.environ.get("MERGER_OUT_DIR", "/data/merged"))
    parser.add_argument("--rules", default=os.environ.get("MERGER_RULES_FILE", "/config/rules.conf"))
    parser.add_argument("--film-dir", default=os.environ.get("MERGER_FILM_DIR", "Film"))
    parser.add_argument("--interval", type=int, default=int(os.environ.get("MERGER_INTERVAL", "60")))
    parser.add_argument("--min-age", type=float, default=float(os.environ.get("MERGER_MIN_FILE_AGE", "15")))
    parser.add_argument("--once", action="store_true", help="Run a single sync pass and exit")
    parser.add_argument("--dry-run", action="store_true", help="Print planned changes without modifying disk")
    args = parser.parse_args()

    if args.once or args.dry_run:
        return run_sync(args)

    wake_event = threading.Event()
    stop_event = threading.Event()
    state = SyncState()

    def handle_usr1(_signum: int, _frame: object) -> None:
        logging.info("Received SIGUSR1, triggering immediate rescan...")
        wake_event.set()

    def handle_stop(_signum: int, _frame: object) -> None:
        logging.info("Received shutdown signal, exiting...")
        stop_event.set()
        wake_event.set()

    signal.signal(signal.SIGUSR1, handle_usr1)
    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)

    logging.info(
        "Starting merger daemon (local=%s, remote=%s, out=%s, interval=%ds, min_age=%.0fs)",
        args.local, args.remote, args.out, args.interval, args.min_age,
    )

    while not stop_event.is_set():
        try:
            run_sync(args, state)
        except Exception:
            logging.exception("Unexpected error during sync pass")
        wake_event.wait(timeout=max(5, args.interval))
        wake_event.clear()

    return 0


if __name__ == "__main__":
    sys.exit(main())
