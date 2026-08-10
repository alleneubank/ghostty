# Persisted Scrollback

Ghostty can restore a surface's prior scrollback after relaunch. Without an
explicit lifecycle, AppKit quit and signal-driven exit can tear down the
process before the IO thread finishes writing durable state. This spec is
the contract for that lifecycle, the on-disk store, and how capture interacts
with in-memory page compression.

User-facing knobs live in `Config` (`scrollback-snapshot-limit`,
`scrollback-persist-*`). This file is the agent- and engineer-facing
requirements surface for the termio implementation.

## Domain Model

- A `Surface` owns a `Termio`, renderer thread, and IO thread.
- `Termio` owns persisted scrollback state for one terminal session,
  keyed by a stable session id (macOS `surface_uuid`).
- On-disk layout is a **session directory** under XDG state
  (`…/ghostty/session/{session_id}/`):

  | File | Role |
  |------|------|
  | `manifest` | Exact-size tiny product header (GSSM, store version 1): generation, dims, primary history page count, file sizes/digests, timestamp |
  | `ready.gsnp` | GHOSTSNP prefix through READY with primary and visible alternate screens (atomic rewrite) |
  | `history.primary` | Append-only PAGE records, oldest→newest |

- **Codec:** upstream `src/terminal/snapshot/` (GHOSTSNP records). Capture and
  restore use `page.encode` / `screen.encode` / `terminal.encodePrimaryWithAlternate` /
  `Decoder.ready` / `history.decodePage`. There is no private cell packing.
  Generic snapshots continue to use `terminal.encode` when alternate-screen
  state is part of the snapshot.
- **Product store:** Termio scheduling, session identity, retention, quit
  budget, and multi-file publish. The store is not required to be a single
  `decodeExact` FINISH artifact on every flush; integrity is per-record CRC
  plus manifest generation and file fingerprints.
- Persisted data is a **snapshot of terminal state**, not a replay log of
  every VT event.
- Persisted state restores the primary shell runtime. When an alternate screen
  exists, its captured visible frame is flattened into primary scrollback as
  ordinary content; the alternate runtime is not resumed.
- In-memory scrollback compression (`scrollback-compression` / PageList
  LZ4) and on-disk PAGE framing are **orthogonal**.

## Write policy

| Trigger | Write | Cost |
|---------|-------|------|
| Steady-state (debounce / batch) | Append only **new complete history pages** as PAGE records | O(new pages) |
| Screen interval / dirty flush | Rewrite `ready.gsnp` (TERMINAL + SCREEN + CONTINUATION + READY) | O(active pages) |
| Reflow, geometry change, invalidate, over limit | Full history rewrite + ready | O(history) |
| Quit / `persist_all` | Same policy with a best-effort **termination budget**; fail closed if rewrite would exceed it | Budget checked between synchronous surface flushes |

History files are oldest→newest. Restore applies pages newest→oldest so
`history.decodePage` prepends correctly.

## Requirements

- REQ-SNAPSHOT-001: App termination must request an explicit final persisted scrollback flush for every active macOS surface before quit completes.
- REQ-SNAPSHOT-002: Final termination requests wait no longer than their timeout and never start a second final flush after that attempt expires. An in-flight filesystem write is not interruptible and may finish while IO teardown joins its worker.
- REQ-SNAPSHOT-003: Final termination flush must be performed from the IO side of the surface lifecycle so it observes the latest terminal state.
- REQ-SNAPSHOT-004: Termination must capture the final READY snapshot before requesting graceful child shutdown so an active alternate-screen frame cannot be replaced by the child's return to primary; a bounded post-shutdown drain may follow without rewriting that successful checkpoint.
- REQ-SNAPSHOT-005: Persisted scrollback background scheduling must coalesce bursty output with a short trailing debounce.
- REQ-SNAPSHOT-006: Persisted scrollback background scheduling must cap staleness during sustained output with a longer maximum interval.
- REQ-SNAPSHOT-007: Manifest publish failures must schedule bounded retries without requiring new terminal mutations.
- REQ-SNAPSHOT-008: Successful persisted scrollback flushes must reset retry state.
- REQ-SNAPSHOT-009: Persisted scrollback diagnostics must expose whether a flush was scheduled, rescheduled, retried, completed, failed, or timed out during termination.
- REQ-SNAPSHOT-010: Stale persisted session cleanup must run once during embedded app startup.
- REQ-SNAPSHOT-011: Stale persisted session cleanup must run hourly while the embedded app process remains alive.
- REQ-SNAPSHOT-012: Stale persisted session cleanup may run from session close, rate-limited so closing many tabs cannot trigger repeated full directory sweeps. Close-path cleanup must protect every currently registered live session id (not only the closing surface).
- REQ-SNAPSHOT-013: Stale session retention defaults to seven days via `scrollback-persist-retention-days` (clamped to an internal maximum).
- REQ-SNAPSHOT-014: Surface close must flush dirty persisted scrollback before `Termio` releases persisted state.
- REQ-SNAPSHOT-015: Surface focus loss must schedule an already-dirty persisted scrollback state for the next immediate background flush without performing disk IO in the focus callback.
- REQ-SNAPSHOT-016: SIGTERM and SIGINT must request graceful app shutdown through an async-signal-safe flag that the app loop consumes. On macOS the handler also writes a self-pipe watched by the runloop so idle processes still tick.
- REQ-SNAPSHOT-017: The embedded C API must expose an app-wide persisted scrollback flush entry point for native lifecycle delegates to call before process teardown.
- REQ-SNAPSHOT-018: Persisted scrollback must skip the first write until the terminal session has existed for at least ten seconds and has emitted content.
- REQ-SNAPSHOT-019: Persisted scrollback must skip background writes for dirty sessions that have been idle for at least two seconds unless the dirty state has reached the maximum staleness limit.
- REQ-SNAPSHOT-020: Steady-state append capture must only encode history pages newer than the last persisted watermark. Older cold pages must not be restored solely for a normal flush.
- REQ-SNAPSHOT-021: Capture must not permanently re-resident compressed PageList nodes. Prefer `pagePreservingState` (upstream encode already does). Do not use `Node.page()` only to read metadata when a non-restoring accessor exists.
- REQ-SNAPSHOT-022: Full rewrite may read all history pages but must leave nodes compressed after the pass when they were compressed before.
- REQ-SNAPSHOT-023: Session ids used as path segments must reject empty, overlong, and traversal-bearing values at the C-API and `sessionDirPath` boundaries.
- REQ-SNAPSHOT-024: On-disk format is fail-closed across hard breaks (store version / GHOSTSNP version / magic). No migration of older session directories is required; invalid or incompatible dirs are ignored or rejected, and cleanup must leave unrecognized layouts untouched.
- REQ-SNAPSHOT-025: History PAGE log appends must not mix geometries. Adopt a new history epoch (full rewrite) after reflow or dimension change that invalidates the log.
- REQ-SNAPSHOT-026: When a final flush skips a required history rewrite for budget reasons and header dimensions changed, publish nothing for that capture so the prior self-consistent snapshot remains on disk.
- REQ-SNAPSHOT-027: READY prefixes and PAGE records use the upstream GHOSTSNP codecs exclusively. Private screen-block formats are not written.

## Invariants

- Persisted scrollback remains snapshot-based. Ghostty does not buffer every terminal event for replay.
- Termination preparation must never block indefinitely; large final flushes may cap history work and fail closed rather than hang quit.
- Background persistence policy must not require extra knobs beyond the existing `scrollback-persist-*` / `scrollback-snapshot-limit` set to preserve correctness.
- A failed persisted scrollback write must not silently leave the surface permanently stale (retries + generation-gated dirty clear).
- Stale session cleanup must not run on the renderer thread.
- Stale session cleanup must not delete an unrecognized session layout that may
  still be owned by another unreleased Ghostty process.
- Signal handlers must not call non-async-signal-safe persistence or app teardown code directly.
- Lazy first-write and idle skip thresholds are internal timing policy, not user-facing configuration.
- Capture must not permanently re-resident cold compressed pages as a side effect of a normal flush.
- RAM page compression and GHOSTSNP PAGE framing remain independent systems.
- A legacy or invalid session directory must invalidate any existing primary
  history before a new capture can publish into the same session path.
- An invalid session directory must force the next history replacement even
  during a final flush; the final-flush page cap applies only to valid prior
  history epochs.
- The manifest's primary page count must match the complete PAGE records in
  `history.primary`; a mismatch rejects the store before restore.
- The manifest's READY/history sizes and BLAKE3 digests must match the files
  loaded from the session directory; a mismatch rejects the store before
  restore, including same-count mixed-generation files.
- A publish failure after any history write invalidates the in-memory history
  watermark before retry, so a retry replaces rather than appends.
- The history byte cap retains the newest complete pages that fit and refuses
  further appends once no new page fits, avoiding repeated over-limit rewrites.
- The persisted READY prefix declares and encodes the primary screen and any
  visible alternate screen. Restore flattens the alternate frame into primary
  before returning the terminal to the shell runtime.
- Required history rewrite must not demote to append onto a pre-reflow log (would splice incompatible geometries).

## Decisions

1. **Orthogonal systems.** In-memory `scrollback-compression` (PageList LZ4) and on-disk `scrollback-persist-*` stay separate.
2. **Codec is GHOSTSNP.** `src/terminal/snapshot/` is the only cell/page serialization. Product code composes READY prefixes and PAGE append logs; it does not maintain a parallel grid codec.
3. **Store layout: READY screens + primary history PAGE log + manifest.** Two write rates: small READY rewrites often; history appends by page watermark; full rewrite on epoch boundaries. Alternate screens have no separate PAGE log because they have no scrollback.
4. **No FINISH-on-every-append.** Session dirs are a product cache; integrity is record CRC + manifest generation and file fingerprints. Optional full FINISH materialization is a non-goal for restore.
5. **Capture vs compressed pages.** Steady-state append is cold-path free via `pagePreservingState`; hydrate writes resident pages and lets idle compression reclaim cold history later.
6. **Session compatibility.** Hard break OK: unrecognized session dirs may be ignored or rejected; no migration of incompatible layouts, and cleanup leaves them untouched.
7. **Flattened alternate restore.** Relaunch resumes the primary shell view and appends any captured alternate frame as ordinary primary scrollback. The inactive alternate-screen UI is not resumed because its child process is not resumed. Termination captures that frame before graceful child shutdown and never overwrites a successful pre-shutdown checkpoint with the child's primary-only exit state.
8. **Platform bar.** macOS owns restore lifecycle and session identity. GTK need not implement persist parity; compile-clean if touched.
9. **Retention policy.** Age-based retention (`scrollback-persist-retention-days`) over a total-disk-size cap; silent eviction by total bytes is a non-goal.
10. **Publish watermarks.** In-memory page/dim watermarks advance only after a fully successful multi-file publish so a partial READY write cannot silence layout fail-closed guards.

## Non-goals

- Redesigning disk storage onto a dual private cell codec.
- Search or index over the on-disk history log.
- Cross-session content-hash deduplication of identical scrollback.
- A total-size disk cap that silently deletes older sessions.
- Guaranteeing that every shell shutdown transcript is captured in full.
- Full GTK or non-macOS restore parity.
- Changing window restoration semantics (`window-save-state`) beyond coexistence with session-id checkpoints.
- Making lazy first-write or idle skip timing user-configurable.
- Maintaining BLAKE3 FINISH digests across multi-file append publishes.

## Acceptance Criteria

- [ ] Quitting immediately after terminal output restores the latest visible scrollback within the configured timeout budget.
- [ ] Quitting still returns promptly when a child process is slow to exit or when history rewrite would exceed the final-flush budget.
- [ ] Sustained output does not force a ready rewrite every few hundred milliseconds forever.
- [ ] A transient publish failure retries automatically and later success clears retry state.
- [ ] Diagnostic logs distinguish normal background flushes from termination flushes and retries.
- [ ] A Ghostty process running for more than an hour performs stale session cleanup without requiring restart.
- [ ] Closing a surface may run rate-limited stale cleanup, and cleanup never deletes a session directory that still has a live registered surface.
- [ ] Losing focus with dirty persisted scrollback schedules an immediate flush decision.
- [ ] SIGTERM or SIGINT exits through the normal app quit path instead of flushing from the signal handler; idle processes still wake on macOS.
- [ ] Native embedders can call `ghostty_app_persist_all` before application termination.
- [ ] Short-lived sessions under ten seconds with terminal output do not create a persisted session directory.
- [ ] Background persisted scrollback does not write during two-second idle windows unless max staleness requires a write.
- [ ] Steady-state capture does not expand cold pages older than the append window.
- [ ] After a column resize that invalidates scrollback, quit either fully rewrites history within budget or leaves the prior on-disk snapshot self-consistent (no mixed geometry).
- [ ] Restore uses `Decoder.ready` then prepends history PAGE records; unfinished VT state is restored via CONTINUATION when present.

## Test Traceability

- REQ-SNAPSHOT-012: `src/termio/persisted_scrollback.zig` cleanup tests
- REQ-SNAPSHOT-015: `src/termio/Termio.zig` test `persisted scrollback lifecycle request flushes dirty state immediately`
- REQ-SNAPSHOT-016: `src/global.zig` test `graceful shutdown request flag is one-shot`
- REQ-SNAPSHOT-017: `src/apprt/embedded.zig` surface UUID / persist_all C API tests
- REQ-SNAPSHOT-018/019: Termio schedule tests for lazy first write and idle skip
- REQ-SNAPSHOT-020..022 / 027: `persisted_scrollback` ready + history PAGE roundtrip tests
- REQ-SNAPSHOT-023: `isValidSessionId rejects path traversal`
