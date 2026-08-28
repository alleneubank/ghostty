#!/usr/bin/env python3
"""Decode Ghostty's GSSM session manifests and display an inventory.

Usage:
    python3 scripts/snapshot_inventory.py [--save PATH] [--json]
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
MANIFEST = struct.Struct("<4sHQBBHHIqQ32sQ32s")
VALID_SLOTS = {0, 1}


def parse_manifest(path: pathlib.Path) -> dict | None:
    """Parse a current GSSM manifest, returning None for unknown layouts."""
    data = path.read_bytes()
    if len(data) != MANIFEST.size:
        return None

    (
        magic,
        version,
        generation,
        ready_slot,
        history_slot,
        cols,
        rows,
        history_pages,
        timestamp,
        ready_size,
        ready_digest,
        history_size,
        history_digest,
    ) = MANIFEST.unpack(data)
    if (
        magic != MAGIC
        or version != STORE_VERSION
        or ready_slot not in VALID_SLOTS
        or history_slot not in VALID_SLOTS
    ):
        return None

    stat = path.stat()
    return {
        "uuid": path.parent.name,
        "size": stat.st_size,
        "modified": stat.st_mtime,
        "version": version,
        "generation": generation,
        "ready_slot": ready_slot,
        "ready_file": f"ready.{ready_slot}.gsnp",
        "history_slot": history_slot,
        "history_file": f"history.{history_slot}",
        "cols": cols,
        "rows": rows,
        "history_pages": history_pages,
        "timestamp": timestamp,
        "ready_size": ready_size,
        "ready_digest": ready_digest.hex(),
        "history_size": history_size,
        "history_digest": history_digest.hex(),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Ghostty snapshot inventory")
    parser.add_argument(
        "--save", metavar="PATH", help="save JSON inventory for later comparison"
    )
    parser.add_argument("--json", action="store_true", help="output as JSON")
    parser.add_argument(
        "--session-dir",
        default=os.path.expanduser("~/.local/state/ghostty/session"),
        help="session directory (default: ~/.local/state/ghostty/session)",
    )
    args = parser.parse_args()

    session_dir = pathlib.Path(args.session_dir)
    if not session_dir.exists():
        print(f"session directory not found: {session_dir}", file=sys.stderr)
        sys.exit(1)

    results = []
    for directory in sorted(session_dir.iterdir()):
        manifest_path = directory / "manifest"
        if not manifest_path.is_file():
            continue
        entry = parse_manifest(manifest_path)
        if entry is not None:
            results.append(entry)

    results.sort(key=lambda result: -result["modified"])

    output = json.dumps(results, indent=2)
    if args.save:
        pathlib.Path(args.save).write_text(output + "\n", encoding="utf-8")
        print(f"saved {len(results)} entries to {args.save}")
    if args.json:
        print(output)
        return

    print(
        f"{'ID':8}  {'Gen':>6}  {'Dims':>9}  {'Pages':>5}  "
        f"{'READY':>10}  {'HISTORY':>10}  {'Modified':11}"
    )
    print("-" * 82)
    for result in results:
        short_id = result["uuid"][:8]
        dims = f"{result['cols']}x{result['rows']}"
        ready_size = f"{result['ready_size']}B"
        history_size = f"{result['history_size']}B"
        modified = datetime.datetime.fromtimestamp(result["modified"]).strftime(
            "%m-%d %H:%M"
        )
        print(
            f"{short_id}  {result['generation']:>6}  {dims:>9}  "
            f"{result['history_pages']:>5}  {ready_size:>10}  "
            f"{history_size:>10}  {modified:>11}"
        )

    print(f"\nTotal: {len(results)} manifests")


if __name__ == "__main__":
    main()
