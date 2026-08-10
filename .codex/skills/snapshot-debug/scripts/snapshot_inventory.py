#!/usr/bin/env python3
"""Inventory Ghostty persisted scrollback session directories.

Reads session dirs under ~/.local/state/ghostty/session/*/:
  manifest (GSSM v1), ready.gsnp, history.primary, history.alt

Usage:
    uv run scripts/snapshot_inventory.py [--save PATH] [--json]
"""
# /// script
# requires-python = ">=3.10"
# ///

import argparse
import datetime
import json
import os
import pathlib
import struct
import sys

MAGIC = b"GSSM"
STORE_VERSION = 1
MANIFEST_SIZE = 34  # 4 + 2 + 8 + 2 + 2 + 4 + 4 + 8


def parse_manifest(path: pathlib.Path) -> dict | None:
    """Parse a GSSM store-v1 manifest and return metadata dict."""
    data = path.read_bytes()
    if len(data) < MANIFEST_SIZE or data[:4] != MAGIC:
        return None

    version = struct.unpack_from("<H", data, 4)[0]
    if version != STORE_VERSION:
        return None

    generation = struct.unpack_from("<Q", data, 6)[0]
    cols = struct.unpack_from("<H", data, 14)[0]
    rows = struct.unpack_from("<H", data, 16)[0]
    history_pages_primary = struct.unpack_from("<I", data, 18)[0]
    history_pages_alt = struct.unpack_from("<I", data, 22)[0]
    timestamp = struct.unpack_from("<q", data, 26)[0]

    session_dir = path.parent
    ready = session_dir / "ready.gsnp"
    hist_p = session_dir / "history.primary"
    hist_a = session_dir / "history.alt"

    def fsize(p: pathlib.Path) -> int:
        try:
            return p.stat().st_size
        except FileNotFoundError:
            return 0

    stat = path.stat()
    return {
        "uuid": session_dir.name,
        "generation": generation,
        "timestamp": timestamp,
        "cols": cols,
        "rows": rows,
        "history_pages_primary": history_pages_primary,
        "history_pages_alt": history_pages_alt,
        "ready_bytes": fsize(ready),
        "history_primary_bytes": fsize(hist_p),
        "history_alt_bytes": fsize(hist_a),
        "has_ready": ready.is_file(),
        "has_history_primary": hist_p.is_file(),
        "has_history_alt": hist_a.is_file(),
        "modified": stat.st_mtime,
        "manifest_size": stat.st_size,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Ghostty session store inventory")
    parser.add_argument(
        "--save", metavar="PATH", help="save inventory to file for later comparison"
    )
    parser.add_argument("--json", action="store_true", help="output as JSON")
    parser.add_argument(
        "--session-dir",
        default=os.path.expanduser("~/.local/state/ghostty/session"),
        help="session directory (default: ~/.local/state/ghostty/session)",
    )
    args = parser.parse_args()

    session = pathlib.Path(args.session_dir)
    if not session.exists():
        print(f"session directory not found: {session}", file=sys.stderr)
        sys.exit(1)

    results = []
    legacy = 0
    for d in sorted(session.iterdir()):
        if not d.is_dir():
            continue
        f = d / "manifest"
        if not f.is_file():
            # Older fork layouts or incomplete dirs (not GSSM).
            if any((d / name).exists() for name in ("header", "screen", "scrollback", "ready.gsnp")):
                legacy += 1
            continue
        entry = parse_manifest(f)
        if entry:
            results.append(entry)
        else:
            legacy += 1

    results.sort(key=lambda r: -r["modified"])

    if args.json or args.save:
        output = json.dumps(results, indent=2)
        if args.save:
            pathlib.Path(args.save).write_text(output)
            print(f"saved {len(results)} entries to {args.save}")
        if args.json:
            print(output)
            return

    print(
        f"{'ID':8}  {'Gen':>6}  {'Dims':7}  {'HistP':>5}  "
        f"{'Ready':>8}  {'HistB':>8}  {'Modified':11}"
    )
    print("-" * 72)
    for r in results:
        short_id = r["uuid"][:8]
        dims = f"{r['cols']}x{r['rows']}"
        mod = datetime.datetime.fromtimestamp(r["modified"]).strftime("%m-%d %H:%M")
        ready = f"{r['ready_bytes']}B" if r["has_ready"] else "missing"
        hist = f"{r['history_primary_bytes']}B" if r["has_history_primary"] else "—"
        print(
            f"{short_id}  {r['generation']:6d}  {dims:>7}  {r['history_pages_primary']:5d}  "
            f"{ready:>8}  {hist:>8}  {mod:>11}"
        )

    print(f"\nTotal: {len(results)} GSSM sessions")
    if legacy:
        print(f"Unrecognized session dirs (ignored on restore): {legacy}")


if __name__ == "__main__":
    main()
