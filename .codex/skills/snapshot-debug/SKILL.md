---
name: snapshot-debug
description: >-
  Investigate Ghostty persisted-scrollback save, restore, manifest, slot,
  session-identity, and cleanup failures. Use for pre/post restart inventory,
  corrupt or missing session stores, and persistence lifecycle diagnostics.
---

# Snapshot Debug

Diagnose Ghostty's GHOSTSNP-backed persisted-scrollback session store. Treat
`src/termio/SPEC.md` and `src/termio/persisted_scrollback.zig` as authoritative.

## Inventory

The inventory script parses the current fixed-size `GSSM` store manifest. It
does not decode the selected READY or HISTORY payload.

```bash
python3 .codex/skills/snapshot-debug/scripts/snapshot_inventory.py
python3 .codex/skills/snapshot-debug/scripts/snapshot_inventory.py --json
python3 .codex/skills/snapshot-debug/scripts/snapshot_inventory.py --save /tmp/snap-before.json
```

Pass `--session-dir PATH` when `XDG_STATE_HOME` or the target build uses a
non-default state root. Compare saved JSON inventories by session UUID,
generation, selected slots, dimensions, page count, and fingerprints.

Run the script regression before changing its decoder:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 \
  .codex/skills/snapshot-debug/scripts/test_snapshot_inventory.py
```

## Logs

On macOS, query the Ghostty subsystem and then filter the output:

```bash
log show --last 10m --info \
  --predicate 'subsystem == "com.mitchellh.ghostty"' \
  --style compact 2>&1 \
  | grep -Ei 'scrollback|persist|restore|cleanup|manifest'
```

Interpret the stable messages literally:

- `restore loaded` means the selected store decoded and hydrated.
- `restore skipped ... FileNotFound` means the UUID-selected store or one of
  its manifest-selected files was absent.
- `restore skipped ... ReadyManifestMismatch` or
  `HistoryManifestMismatch` means size, digest, or page-count integrity failed.
- `restore ... decode failed` means the selected GHOSTSNP stream was invalid.
- `restore disabled` means a config gate is off.
- `restore unavailable reason=no-session-id` means the app runtime supplied no
  stable surface identity.
- `manifest committed before post-commit error` means the new generation is
  visible despite cleanup or bookkeeping failure after the atomic commit.

## Current Store Layout

Each valid session directory is flat:

```text
…/ghostty/session/{session_id}/
  manifest
  ready.0.gsnp or ready.1.gsnp
  history.0 or history.1
```

The manifest is exactly 112 bytes, little-endian:

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `GSSM` |
| 4 | 2 | store version (`1`) |
| 6 | 8 | generation |
| 14 | 1 | selected READY slot (`0` or `1`) |
| 15 | 1 | selected HISTORY slot (`0` or `1`) |
| 16 | 2 | columns |
| 18 | 2 | rows |
| 20 | 4 | primary history page count |
| 24 | 8 | capture timestamp |
| 32 | 8 | READY byte length |
| 40 | 32 | READY BLAKE3 digest |
| 72 | 8 | HISTORY byte length |
| 80 | 32 | HISTORY BLAKE3 digest |

`GSSM` is the product-store format. The selected READY file and the PAGE
records inside HISTORY use the upstream GHOSTSNP codec. Do not parse either as
the old monolithic `GSNP` manifest layout.

## Save and Commit Flow

1. `Termio` gates capture by config, session ownership, terminal output,
   debounce, retry, and generation state.
2. A checkpoint encodes active terminal state through GHOSTSNP READY. New
   complete history pages are encoded as HISTORY/PAGE sequences. Epoch and
   quit captures encode through FINISH and replace the matching history epoch.
3. `persisted_scrollback.publish` writes the inactive READY slot and either
   appends or replaces HISTORY according to the capture plan.
4. It verifies stream framing, records sizes and BLAKE3 digests, then atomically
   replaces `manifest`. That replacement is the sole commit point.
5. After commit, superseded slot files may be deleted. A post-commit cleanup
   failure must not be interpreted as a failed publish.

## Load and Restore Flow

1. The app runtime supplies the stable surface UUID as `session_id` through
   `Surface.Options` and `termio.Options`.
2. `Termio` claims the in-process identity and cross-process writer lease.
3. `persisted_scrollback.load` validates the exact manifest layout, recognized
   files, selected sizes, BLAKE3 digests, and HISTORY page count.
4. READY restores the terminal. HISTORY/PAGE sequences extend primary history
   in codec order. A FINISH slot is decoded as an exact snapshot.
5. A captured alternate frame is flattened into primary scrollback; its live
   application modes are reset for the newly launched shell.
6. The retained VT continuation is replayed exactly once after the restored
   terminal reaches its final address.

## Cleanup and Ownership

Cleanup scans only recognized `GSSM` stores older than the configured retention
period. It skips active session IDs, takes the per-session lease, validates the
bounded flat layout, renames the directory into `.cleanup`, and removes the
tombstone. Unknown formats are preserved rather than guessed at. `.locks`
contains cross-process lease files and is not a session store.

## Triage Order

1. Confirm persistence is enabled by `scrollback-snapshot-limit` and
   `scrollback-persist-mode`.
2. Capture inventory before restart and note UUID, generation, slots, sizes,
   page count, and digests.
3. Restart, collect restore logs, and capture inventory again.
4. If the UUID changed, trace macOS state restoration and surface identity
   plumbing before inspecting codec data.
5. If the UUID is stable but a file is missing, compare the manifest-selected
   slot to directory contents and inspect writer/cleanup ownership.
6. If an integrity field differs, preserve the directory before another
   publish and identify whether the selected file changed before or after the
   manifest commit.
7. If framing or hydration fails, reduce the selected GHOSTSNP records with the
   snapshot fuzz/debug harness; do not reinterpret product-store bytes as the
   legacy monolithic format.

## Key Files

- `src/termio/SPEC.md` — requirements, invariants, and acceptance floors
- `src/termio/Termio.zig` — scheduling, lifecycle capture, restore orchestration
- `src/termio/persisted_scrollback.zig` — store, manifest, codecs, ownership,
  publish, load, and cleanup
- `src/terminal/snapshot/` — upstream GHOSTSNP record codecs
- `src/apprt/embedded.zig` and `src/Surface.zig` — surface UUID plumbing
