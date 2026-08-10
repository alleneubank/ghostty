---
name: snapshot-debug
description: >-
  Investigate and debug Ghostty scrollback snapshot persistence issues.
  Use when scrollback restore fails after app restart, upgrade, or rebase+rebuild.
  Use when investigating missing manifests, FileNotFound errors, UUID mismatches,
  or cleanup race conditions. Also use to take pre/post restart inventory of
  snapshots for QA validation.
---

# Snapshot Debug

Diagnostic toolkit for Ghostty's persisted scrollback feature (session-directory
store + upstream GHOSTSNP codec). Covers save/load/cleanup and failure modes.

Authoritative contract: `src/termio/SPEC.md`.

## Quick Commands

### Session inventory

Decode GSSM session manifests and list session files:

```bash
uv run .claude/skills/snapshot-debug/scripts/snapshot_inventory.py
```

Save inventory for pre/post restart comparison:

```bash
uv run .claude/skills/snapshot-debug/scripts/snapshot_inventory.py --save /tmp/snap-before.json
```

JSON output:

```bash
uv run .claude/skills/snapshot-debug/scripts/snapshot_inventory.py --json
```

### Restore / persist logs

Debug builds use bundle ID `com.mitchellh.ghostty.debug`. Prefer streaming:

```bash
# Debug app (build-local.sh --debug)
log stream --level debug --style compact \
  --predicate 'subsystem CONTAINS "ghostty" OR processImagePath CONTAINS "Ghostty"'

# Or filter after the fact:
log show --last 10m --info --debug --style compact \
  --predicate 'subsystem CONTAINS "ghostty"' \
  | rg -i 'scrollback|persist|restore|cleanup|manifest|ready\.gsnp|GHOSTSNP'
```

Release/production subsystem is typically `com.mitchellh.ghostty`.

### Log levels

| Level | Visibility | Examples |
|-------|-----------|----------|
| info  | Release + Debug | `persisted scrollback restore loaded`, restore disabled/unavailable |
| warn  | Release + Debug | `persisted scrollback restore skipped path=... err=...` |
| debug | Debug only | `persisted scrollback save enabled`, schedule/flush details |

## QA Workflow: Pre/Post Restart

1. Before quit: inventory → `/tmp/snap-before.json`
2. Quit Ghostty (final flush runs on terminate)
3. Relaunch, open restored windows
4. Inventory again; logs should show `restore loaded` per surface UUID
5. Compare UUID sets if restores fail (`FileNotFound` often means new surface UUIDs)

## Architecture (present)

### On-disk store (product, store version 1)

```text
$XDG_STATE_HOME/ghostty/session/{surface_uuid}/
  manifest          # GSSM v1: generation, cols, rows, history page counts, timestamp
  ready.gsnp        # GHOSTSNP prefix through READY (atomic rewrite)
  history.primary   # PAGE records, oldest→newest (append or full replace)
  history.alt       # optional PAGE log for alternate history
```

- `manifest` magic `GSSM`, store version `1`, fixed 34-byte layout (see inventory script).
- `ready.gsnp` and PAGE records use `src/terminal/snapshot/` GHOSTSNP codecs.
- Fail-closed: wrong magic/version or GHOSTSNP decode errors ⇒ ignore the dir.

### Write policy

| Trigger | Write |
|---------|--------|
| Steady-state | Append new complete history **pages** only |
| Screen interval / dirty flush | Rewrite `ready.gsnp` |
| Reflow / invalidate / over limit | Full history rewrite + ready |
| Quit / `ghostty_app_persist_all` | Same policy under termination budget; fail closed |

### Load path

```
Surface init (surface_uuid → session_id)
  → maybeLoadPersistedScrollback
  → persisted_scrollback.load (manifest + ready + history files)
  → restore: Decoder.ready then history.decodePage (newest→oldest)
  → feed CONTINUATION into terminal stream
  → restored-session marker (dim local-timezone banner)
```

### Key files

| Role | Path |
|------|------|
| Requirements | `src/termio/SPEC.md` |
| Capture / schedule / restore | `src/termio/Termio.zig` |
| Store I/O + encode helpers | `src/termio/persisted_scrollback.zig` |
| GHOSTSNP codec | `src/terminal/snapshot/` |
| Session id + persist_all C API | `src/apprt/embedded.zig` |
| macOS quit flush | `macos/Sources/App/macOS/AppDelegate.swift` |

### UUID / session id

```
SurfaceView.id (UUID)
  → surface_cfg.surfaceUUID
  → ghostty_surface_config_s.surface_uuid
  → Termio session_id
  → …/session/{uuid}/
```

UUID mismatch after app upgrade: old dirs remain until retention cleanup
(`scrollback-persist-retention-days`, default 7).

## Failure checklist

| Symptom | Check |
|---------|--------|
| `restore skipped` + FileNotFound | UUID changed or dir cleaned |
| `restore skipped` + InvalidManifest / UnsupportedStoreVersion | Wrong magic/version; hard break |
| `restore skipped` + GHOSTSNP decode errors | Corrupt `ready.gsnp` or format drift |
| `restore disabled reason=snapshot-limit-zero` | Config |
| `restore unavailable reason=no-session-id` | apprt did not pass UUID |
| No `save enabled` in debug logs | Persist mode disabled or no session id |
| Final flush skips large history rewrite | Quit budget (SPEC REQ-SNAPSHOT-002/026) |
