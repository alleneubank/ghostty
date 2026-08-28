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
  | `manifest` | Atomic commit pointer (GSSM, store version 1): generation, selected slots, dims, primary history page count, committed sizes/digests, timestamp |
  | `ready.{0,1}.gsnp` | Alternating GHOSTSNP prefixes through READY with primary and visible alternate screens |
  | `history.{0,1}` | Alternating history epochs in GHOSTSNP order (HISTORY + PAGE newest→oldest); the selected epoch may append |

- **Codec:** upstream `src/terminal/snapshot/` (GHOSTSNP records). Capture and
  restore use `page.encode` / `screen.encode` / `terminal.encodePrimaryWithAlternate` /
  `history.encode` / `Decoder.ready` / `history.decodePage` / `snapshot.encode` /
  `snapshot.decode` / `snapshot.decodeExact`. There is no private cell packing.
  Generic snapshots continue to use `terminal.encode` when alternate-screen
  state is part of the snapshot.
- **Product store:** Termio scheduling, session identity, retention, quit
  budget, and multi-file publish. Steady-state integrity is per-record CRC
  plus manifest generation and file fingerprints. Epoch rewrite and quit
  publish one `decodeExact` FINISH snapshot into the inactive generation
  (REQ-SNAPSHOT-046). Dual slots or write-temp-rename of that blob both
  satisfy crash-safety. Sustained output may keep a PAGE/HISTORY log.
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
| Steady-state (debounce / batch) | Append only **new complete history pages** in GHOSTSNP codec order (HISTORY framing + PAGE newest→oldest for the new pages) | O(new pages) |
| Screen interval / dirty flush | Rewrite the inactive READY slot (TERMINAL + SCREEN + CONTINUATION + READY), then commit its slot | O(active pages) |
| Reflow, geometry change, invalidate, over limit | One GHOSTSNP snapshot through FINISH into the inactive slot | O(history) |
| Quit / app prepare | Queue every surface, then wait for all of them under one best-effort **termination budget**; write FINISH into the inactive slot; fail closed if that rewrite would exceed the budget | One shared monotonic deadline |

History files are one or more GHOSTSNP HISTORY sequences. Each sequence is
HISTORY + PAGE newest→oldest. Sequences are oldest-batch-first so append
is O(new pages) and does not reread the committed file (REQ-SNAPSHOT-030).
Restore applies the last sequence first; it does not reverse PAGE offsets
inside a sequence.

## Requirements

- REQ-SNAPSHOT-001: App termination must request an explicit final persisted scrollback flush for every surface in the authoritative core app registry before quit completes, including surfaces retained outside the visible controller tree.
- REQ-SNAPSHOT-002: Final termination requests wait no longer than their timeout and never start a second final flush after that attempt expires. Request enqueue and every IO-to-app notification have finite mailbox waits; lifecycle notifications that cannot be dropped use a coalesced surface-owned slot. Native subprocess startup establishes one process-lifetime reaper and preallocates its handoff node before launching the child. Teardown bounds both process-group discovery and child-exit polling, then infallibly transfers an unreaped PID after any wait or signal failure without allocating or creating a thread. An in-flight filesystem write is not interruptible and may finish while IO teardown joins its worker.
- REQ-SNAPSHOT-003: Final termination flush must be performed from the IO side of the surface lifecycle so it observes the latest terminal state.
- REQ-SNAPSHOT-004: Termination must capture the final READY snapshot before requesting graceful child shutdown so an active alternate-screen frame cannot be replaced by the child's return to primary; a bounded post-shutdown drain may follow without rewriting that successful checkpoint.
- REQ-SNAPSHOT-005: Persisted scrollback background scheduling must coalesce bursty output with a short trailing debounce.
- REQ-SNAPSHOT-006: Persisted scrollback background scheduling must cap staleness during sustained output with a longer maximum interval.
- REQ-SNAPSHOT-007: Manifest publish failures must schedule bounded retries without requiring new terminal mutations.
- REQ-SNAPSHOT-008: Successful persisted scrollback flushes must reset retry state.
- REQ-SNAPSHOT-009: Persisted scrollback diagnostics must expose whether a flush was scheduled, rescheduled, retried, completed, failed, or timed out during termination.
- REQ-SNAPSHOT-010: Stale persisted session cleanup must run once during embedded app startup.
- REQ-SNAPSHOT-011: Stale persisted session cleanup must run hourly while the embedded app process remains alive.
- REQ-SNAPSHOT-012: Stale persisted session cleanup must not run synchronously from surface or app teardown. Startup/hourly cleanup runs on independently owned worker state and IO, including its live-registry snapshot, bounds both the top-level scan and per-session deletion, and app teardown only requests worker stop without joining a filesystem operation. Persistent lease files live in a private namespace outside the transcript-directory scan. An expired recognized store is atomically renamed into a private cleanup namespace before the first unlink; every later run resumes bounded flat tombstones without requiring the already-deleted manifest.
- REQ-SNAPSHOT-013: Stale session retention defaults to seven days via `scrollback-persist-retention-days` (clamped to an internal maximum).
- REQ-SNAPSHOT-014: Surface close must flush dirty persisted scrollback before `Termio` releases persisted state.
- REQ-SNAPSHOT-015: Surface focus loss must schedule an already-dirty persisted scrollback state for the next immediate background flush without performing disk IO in the focus callback.
- REQ-SNAPSHOT-016: GUI runtimes with an app-loop consumer must explicitly opt into translating SIGTERM and SIGINT into a graceful shutdown request through an async-signal-safe flag. On macOS the handler also writes a self-pipe watched by the runloop so idle processes still tick. App creation alone is not opt-in. Handlers install only after a host requests the wake fd and a usable pipe exists; the host then watches that fd. Prior handlers are restored when the last consumer leaves. CLI actions, tool runtimes, and embedders without that watcher retain prior operating-system behavior.
- REQ-SNAPSHOT-017: The embedded C API must expose one app-wide termination-preparation entry point for native lifecycle delegates. It must attempt a nonblocking enqueue for every surface before waiting and use one shared monotonic deadline that includes enqueue time.
- REQ-SNAPSHOT-018: Each newly launched terminal process session must skip its first write until it has existed for at least ten seconds and has emitted child-process content. A restored prior checkpoint does not satisfy that new-session gate. The gate applies to every trigger, including final flush and persistence enabled by a config reload; an initial resize alone is not content.
- REQ-SNAPSHOT-019: Persisted scrollback must skip background writes for dirty sessions that have been idle for at least two seconds unless the dirty state has reached the maximum staleness limit.
- REQ-SNAPSHOT-020: Steady-state append capture must inspect and encode only history pages newer than the last persisted newest-page watermark, plus at most the boundary page needed to find it. Older cold pages must not be scanned or restored solely for a normal flush.
- REQ-SNAPSHOT-021: Capture must not permanently re-resident compressed PageList nodes. Prefer `pagePreservingState` (upstream encode already does). Do not use `Node.page()` only to read metadata when a non-restoring accessor exists. Restore-marker discovery during capture must inspect no more than the bounded active-page suffix.
- REQ-SNAPSHOT-022: Full rewrite may read all history pages but must leave nodes compressed after the pass when they were compressed before.
- REQ-SNAPSHOT-023: Session ids used as path segments must reject empty, overlong, and traversal-bearing values at the C-API and `sessionDirPath` boundaries.
- REQ-SNAPSHOT-024: On-disk format is fail-closed across hard breaks (store version / GHOSTSNP version / magic). No migration of older session directories is required; invalid or incompatible dirs are ignored or rejected, and cleanup must leave unrecognized layouts untouched.
- REQ-SNAPSHOT-025: History PAGE log appends must not mix geometries. Adopt a new history epoch (full rewrite) after reflow or dimension change that invalidates the log.
- REQ-SNAPSHOT-026: When a final flush skips a required history rewrite for budget reasons and header dimensions changed, publish nothing for that capture so the prior self-consistent snapshot remains on disk.
- REQ-SNAPSHOT-027: READY prefixes, HISTORY sequences, PAGE records, and FINISH snapshots use the upstream GHOSTSNP codecs exclusively. Private screen-block formats are not written.
- REQ-SNAPSHOT-028: The manifest must be the sole commit point for a checkpoint. An interruption before manifest replacement must leave the prior generation loadable; an interrupted append may leave only an ignored suffix beyond the committed history length. Once atomic manifest replacement is visible, callers must reconcile that generation even if the following directory sync reports an error.
- REQ-SNAPSHOT-029: Session directories and every transcript-bearing file must be owner-only (`0700` directories and `0600` files), including inactive slot files and recognized paths retained by cleanup or created with weaker permissions by an earlier run.
- REQ-SNAPSHOT-030: READY-only checkpoints and history appends must not reread the committed history file or recount the full in-memory history. The in-memory history fingerprint and newest-page watermark advance only after the manifest commits.
- REQ-SNAPSHOT-031: Cleanup must validate the manifest magic and store version before treating a directory as an owned layout. Unsupported versions remain untouched.
- REQ-SNAPSHOT-032: Config reload must immediately apply persistence disable, enable, byte limit, interval, row batch, and retention changes to existing surfaces and rearm an already-scheduled timer against the new policy. Disabling releases persistence state and prevents later writes; enabling still obeys the original session's first-write policy.
- REQ-SNAPSHOT-033: A session id must have one active persistence owner across surfaces and processes before its store is loaded, written, or deleted by cleanup. Ownership comparisons are case-insensitive so ids that alias on default macOS filesystems cannot share a directory. Cleanup publishes an in-process owner marker before filesystem work; a surface boundedly retries that transient marker and then keeps its claim while acquiring the cross-process lease.
- REQ-SNAPSHOT-034: Apple surface identity enables persisted scrollback only on macOS, where the identity participates in restoration. A surface that AppKit cannot restore with the same identity (`window-save-state = never` or a non-restorable custom-command window) must pass no persistence identity. Reloading `window-save-state` to `never` must disable persistence for already-open macOS surfaces before future captures. The C boundary must reject persistence identity for UIKit even if a caller supplies a UUID.
- REQ-SNAPSHOT-035: Flatpak subprocess startup and teardown must not make surface destruction synchronously wait on D-Bus or child exit. Managed startup is detached, has finite RPC timeouts, and owns deep copies of argv, cwd, environment, and all three startup descriptors. Host working directories are passed directly to the bounded HostCommand attempt instead of synchronously probed, and startup failure becomes an ordinary child exit. The GLib worker must not retain pointers to the surface IO loop, completion, userdata, allocator, or IO implementation; IO-side exit observation polls command-owned state and detaches before loop teardown. Detached command and signal work owns process-lifetime allocation and synchronization state.
- REQ-SNAPSHOT-036: Alternate-screen flattening performed during restore creates live history newer than the committed PAGE-log watermark. A following checkpoint must append or replace those promoted pages so a second restore cannot lose the flattened frame.
- REQ-SNAPSHOT-037: A READY-only or append publication derived from an established generation must fail closed if its manifest disappears or becomes invalid. Retry must invalidate that epoch and replace history; it must not commit empty history or retry an impossible append forever.
- REQ-SNAPSHOT-038: A successful READY-only checkpoint with batched history pending must distinguish screen dirtiness from history-only dirtiness and sleep until the row-batch deadline. A blank session with no child output has no persistence timer.
- REQ-SNAPSHOT-039: READY encoding must bound both the aggregate output and per-record scratch allocation before leaving the renderer lock. A permanent oversize failure suppresses timer retries only for the unchanged dirty generation; later terminal mutations remain eligible.
- REQ-SNAPSHOT-040: Core App teardown must remove registry ownership before invoking runtime surface deinit. Progress cannot depend on a runtime callback mutating the registry, and each runtime must synchronously release its core surface exactly once. Ownership-bearing App messages are drained both before surface teardown and after all producer threads have joined.
- REQ-SNAPSHOT-041: Restored bytes provide retained terminal content, not runtime policy for the newly launched shell. Before backend startup, the restored terminal must adopt and enforce the current scrollback byte/line limits and Kitty image storage/loading limits.
- REQ-SNAPSHOT-042: Restore-divider idempotence must never infer ownership from a human-readable substring or rewrite existing terminal cells. Only the exact expected label with the generated dim style may suppress a new divider; older or lookalike content remains untouched.
- REQ-SNAPSHOT-043: A READY prefix or history PAGE batch that cannot be consumed by the write-path verify (REQ-SNAPSHOT-044) must not be published. Encode fails closed if style/hyperlink table counts disagree with the live iterators (`page.encode` `TableCountMismatch`). Failure leaves the prior generation loadable.
- REQ-SNAPSHOT-044: Write-path verify of a READY prefix is `Decoder.ready` framing (envelope through READY, CRC). Write-path verify of a history PAGE/HISTORY batch is per-record CRC and `page.discard` (and HISTORY framing when a HISTORY record is present). Steady-state publish must not hydrate a `TerminalPage` via `page.decode` solely to publish. `page.encode` is the single source of truth for style/hyperlink table counts: `Header` counts must match the live iterators or encode returns `TableCountMismatch`. A framing or table-count failure is not published (REQ-SNAPSHOT-043). Full hydrate may remain in tests and on quit/final flush.
- REQ-SNAPSHOT-045: Committed history is one or more GHOSTSNP HISTORY sequences (HISTORY + PAGE newest→oldest). Restore applies pages inside each sequence in that codec order with no PAGE-offset reverse. Multiple appended sequences are oldest-batch-first on disk so append stays O(new pages) and does not reread the committed file (REQ-SNAPSHOT-020, REQ-SNAPSHOT-030); restore applies the newest sequence first. A history epoch stays geometry-homogeneous (REQ-SNAPSHOT-025).
- REQ-SNAPSHOT-046: Reflow, geometry change, invalidate, over-limit, and quit write one complete GHOSTSNP snapshot through FINISH into the inactive ready slot **and** a matching HISTORY replace into the history file (capped to the persist byte limit). Dual slots or write-temp-rename of that blob both satisfy crash-safety (REQ-SNAPSHOT-028). Restore of an epoch/quit blob uses `snapshot.decode` / `decodeExact` through FINISH and ignores the history file. Later checkpoints return to READY + append. A READY-only publish must not replace a committed FINISH ready slot while the resulting history file is empty (`FinishHistoryDropped`). A skipped or failed FINISH publish leaves the prior generation loadable (REQ-SNAPSHOT-026).
- REQ-SNAPSHOT-047: Capture must publish the stream continuation that reproduces the live parser state. `ContinuationUnavailable`, writer failure, or allocation failure aborts that capture and leaves the prior generation loadable; capture may encode `.ground` only when continuation tracking reports an empty suffix.
- REQ-SNAPSHOT-048: `ghostty_runtime_config_s` may supply `persisted_scrollback_root` as an absolute, null-terminated path borrowed only for `ghostty_app_new`. Zig rejects a non-absolute supplied path, copies an accepted path before returning across the C boundary, and preserves ambient XDG/default behavior when the field is `NULL`.
- REQ-SNAPSHOT-049: The selected persistence root is explicit app/surface/termio context for restore, save, active-session registration, writer leases, and stale cleanup. `Termio` retains its own root copy even while persistence is disabled so a later config reload enables the same store. The detached cleanup worker owns an independent copy that remains valid after App teardown. No persistence root is stored in new process-global state or installed through environment mutation.
- REQ-SNAPSHOT-050: The macOS host resolves the root before `ghostty_app_new` in this order: a nonempty absolute `XDG_STATE_HOME` selects `<xdg>/ghostty/session`; otherwise an available ReleaseLocal App Group container selects `<container>/Library/Application Support/com.mitchellh.ghostty/session`; otherwise it selects `~/.local/state/ghostty/session`. Empty or relative `XDG_STATE_HOME` is diagnosed and treated as unset. An explicit XDG root is an intentional unprotected override.
- REQ-SNAPSHOT-051: Only ReleaseLocal carries App Group `H93YRR23HH.com.mitchellh.ghostty.snapshots` and the matching Info.plist resolver identifier. Its `build-local.sh` manual signing pass selects a Developer ID Application identity for Team `H93YRR23HH`, applies the hardened-runtime distribution seal from `GhosttyReleaseLocal.entitlements` without `get-task-allow`, and may submit through the Keychain profile selected by `GHOSTTY_NOTARY_PROFILE` (default `ghostty-notary`) for stapling. Official Release and ad-hoc Debug builds expose no App Group resolver identifier and keep legacy XDG/default placement.
- REQ-SNAPSHOT-052: Startup emits one source diagnostic naming `app-group`, `explicit-xdg`, `legacy-default`, or `group-unavailable-fallback`. Invalid XDG and group-unavailable fallback are warnings. App Group selection claims `macos15-app-group` protection only when the running app satisfies the notarized code requirement; macOS 13–14 and signed-but-unnotarized builds warn that the isolation guarantee is unavailable.
- REQ-SNAPSHOT-053: Protected-root placement does not change GSSM/GHOSTSNP encoding, permissions, checksums, retention, write scheduling, or write volume. Existing XDG stores are neither migrated nor consulted when the App Group root is selected, and product code never deletes the legacy store.
- REQ-SNAPSHOT-054: Persistence ownership is scoped by `(root, case-insensitive session id)`. Equal session ids in distinct roots do not block, restore, write, lease, or clean one another; aliases within one root still fail closed.
- REQ-SNAPSHOT-055: A Developer ID-signed, hardened, notarized, and stapled ReleaseLocal app on macOS 15 or newer must deny a fresh unentitled probe app filesystem access to the App Group snapshot store after any access prompt is denied. Commands launched inside Ghostty are a documented v1 threat-boundary limitation: responsible-app inheritance may permit their access and that result is recorded but does not weaken unrelated-app isolation acceptance.

## Invariants

- Persisted scrollback remains snapshot-based. Ghostty does not buffer every terminal event for replay.
- Termination preparation and subsequent process teardown introduce no unbounded application-level waits; full mailboxes fail closed, child waits have explicit retry bounds, and large final flushes may cap history work. A filesystem call already executing in the operating system remains uninterruptible.
- Embedded app storage outlives core surface teardown because surface deinit calls through the runtime wrapper.
- Background persistence policy must not require extra knobs beyond the existing `scrollback-persist-*` / `scrollback-snapshot-limit` set to preserve correctness.
- A failed persisted scrollback write must not silently leave the surface permanently stale (retries + generation-gated dirty clear).
- At most one complete capture → publish → reconcile transaction may run for a surface at a time.
- Stale session cleanup must not run on the renderer thread or any teardown path, and its detached worker owns its allocator and IO implementation independently from global/app lifetime.
- Stale session cleanup must not delete an unrecognized session layout that may
  still be owned by another unreleased Ghostty process.
- Signal handlers must not call non-async-signal-safe persistence or app teardown code directly.
- A runtime without a registered graceful-shutdown consumer, or without a usable wake pipe, must not replace SIGTERM or SIGINT handlers.
- Lazy first-write and idle skip thresholds are internal timing policy, not user-facing configuration.
- Capture must not permanently re-resident cold compressed pages as a side effect of a normal flush.
- RAM page compression and GHOSTSNP PAGE framing remain independent systems.
- A legacy or invalid session directory must invalidate any existing primary
  history before a new capture can publish into the same session path.
- An invalid session directory must force the next history replacement even
  during a final flush; the final-flush page cap applies only to valid prior
  history epochs.
- The manifest's primary page count must match the complete PAGE records in its
  committed history prefix (and the HISTORY header `page_count` when present);
  a mismatch rejects the store before restore.
- Steady-state publish verifies READY/PAGE/HISTORY framing without hydrating a
  `TerminalPage` via `page.decode`.
- Restore applies committed history in GHOSTSNP codec order and does not
  reverse a PAGE log by offset collection.
- A non-FINISH ready slot with an empty history file must not supersede a
  FINISH snapshot. An epoch/quit FINISH publish must leave a PAGE log restore
  can apply, except when live history is empty.
- The selected READY file must exactly match the manifest size and BLAKE3
  digest. The selected history file may have an interrupted append suffix, but
  its committed prefix must match the manifest size, digest, and page count.
- A publish failure leaves the committed in-memory fingerprint and page
  watermark unchanged. Retry truncates an uncommitted append suffix before
  appending again.
- Missing/corrupt commit metadata after capture invalidates the in-memory epoch before retry.
- The history byte cap retains the newest complete pages that fit and refuses
  further appends once no new page fits, avoiding repeated over-limit rewrites.
- The persisted READY prefix declares and encodes the primary screen and any
  visible alternate screen. Restore flattens the alternate frame into primary
  before returning the terminal to the shell runtime.
- Required history rewrite must not demote to append onto a pre-reflow log (would splice incompatible geometries).
- Session store ownership is claimed before load and held until persisted state is released; a failed claim disables persistence for that surface without touching the contested store.
- Cleanup claims the same lease before deleting and never holds the in-process registry mutex over filesystem work.
- A custom persistence root is absolute, immutable for the lifetime of each App/Termio/cleanup owner, and never recovered from a dangling embedder pointer.
- Root selection changes placement and access control only; snapshot bytes and publish semantics are identical across roots.

## Decisions

1. **Orthogonal systems.** In-memory `scrollback-compression` (PageList LZ4) and on-disk `scrollback-persist-*` stay separate.
2. **Codec is GHOSTSNP.** `src/terminal/snapshot/` is the only cell/page serialization. Product code composes READY prefixes, HISTORY/PAGE logs, and epoch/quit FINISH snapshots; it does not maintain a parallel grid codec.
3. **Store layout: alternating READY/history slots + manifest commit pointer.** Two write rates: small READY rewrites often; history appends by page watermark; epoch/quit may replace the inactive generation with a FINISH snapshot (Decision 4). Alternate screens have no separate PAGE log because they have no scrollback. Replacement writes an inactive slot before the manifest selects it; append commits a prefix length and digest.
4. **FINISH at epoch and quit, not on every append.** Session dirs remain a product cache. Steady-state integrity is record CRC + manifest generation and file fingerprints. Epoch rewrite (reflow / geometry / invalidate / over-limit) and quit write one GHOSTSNP blob through FINISH into the inactive slot **and** a matching PAGE/HISTORY replace (REQ-SNAPSHOT-046). Later checkpoints return to READY + append. The BRIEF 2× floor holds on `/tmp/ghostty-persist-bench/ascii-4m.vt` (`finish-encode` 30.9 ms vs `history-publish` 60.2 ms).
5. **Capture vs compressed pages.** Steady-state append is cold-path free via `pagePreservingState`; hydrate writes resident pages and lets idle compression reclaim cold history later.
6. **Session compatibility.** Hard break OK: unrecognized session dirs may be ignored or rejected; no migration of incompatible layouts, and cleanup leaves them untouched.
7. **Flattened alternate restore.** Relaunch resumes the primary shell view and appends any captured alternate frame as ordinary primary scrollback. The inactive alternate-screen UI is not resumed because its child process is not resumed. Termination captures that frame before graceful child shutdown and never overwrites a successful pre-shutdown checkpoint with the child's primary-only exit state.
8. **Platform bar.** macOS owns restore lifecycle and session identity. GTK need not implement persist parity; compile-clean if touched.
9. **Retention policy.** Age-based retention (`scrollback-persist-retention-days`) over a total-disk-size cap; silent eviction by total bytes is a non-goal.
10. **Publish watermarks.** In-memory page/dim watermarks and the incremental BLAKE3 state advance only after the manifest commits. A partial data-file write therefore cannot silence layout fail-closed guards or force a full history reread.
11. **Exclusive store ownership.** The in-process registry and an owner-only nonblocking file lease protect the same canonical, case-insensitive session identity. A collision fails closed rather than coordinating concurrent writers.
12. **Live configuration.** Existing surfaces transition persistence state on config reload; a limit change adopts a new history epoch, while scheduling and retention changes update in place.
13. **Two scheduling phases.** READY dirtiness uses debounce/max-staleness deadlines. After READY commits, history-only dirtiness uses only the row-batch deadline, preventing repeated READY rewrites.
14. **Detached cleanup lifetime.** The cleanup worker is reference-counted and owns a C allocator plus a dedicated IO implementation; app teardown signals and releases it without joining.
15. **Detached Flatpak lifetime.** A managed host command and its synchronization IO use the C allocator so the GLib worker can finish after surface, app, and global allocator teardown. Signal requests copy only scalar process data.
16. **Write-path verify is framing; restore is codec order.** Steady-state publish verifies CRC + `page.discard` / READY framing and does not hydrate. Restore applies HISTORY/PAGE in GHOSTSNP order with no offset-reverse walk (REQ-SNAPSHOT-044, REQ-SNAPSHOT-045). (2026-08-17, provisional — BRIEF cuts 1–2)
17. **FINISH keeps a matching PAGE log.** Restore of FINISH ignores the history file, so emptying that file would make a later READY-only drop those pages. Epoch/quit/overflow capture writes FINISH plus a HISTORY replace of the pages that still fit. Later checkpoints are READY + append. Publish refuses `FinishHistoryDropped` when a non-FINISH successor would commit an empty log over a FINISH slot. An already-committed empty FINISH with live pages re-enters through one FINISH+HISTORY rewrite, then READY. (2026-08-19, provisional — operator ordered PAGE-log keep)
18. **Identity must be restorable.** A one-shot macOS UUID is not a persistence identity. Until a durable identity exists independently of AppKit restoration, `window-save-state = never` and custom-command windows pass no session id and write no unreachable transcript. (2026-08-24, provisional — fail-closed identity policy)
19. **ReleaseLocal protected root.** Signed ReleaseLocal uses App Group `H93YRR23HH.com.mitchellh.ghostty.snapshots` unless a valid explicit XDG root overrides it. Release and Debug remain on their existing XDG/default behavior. (2026-08-27, ratified — operator supplied protected-store plan)
20. **No legacy migration.** Selecting the App Group starts an independent store; legacy XDG snapshots remain untouched until the operator separately approves moving the inventoried path to Trash. (2026-08-27, ratified)
21. **Threat boundary v1.** OS denial for unrelated unentitled apps is release-gating. A hostile command running inside Ghostty is not isolated by an XPC broker in v1 and is recorded as a limitation. (2026-08-27, ratified)

## Non-goals

- Redesigning disk storage onto a dual private cell codec.
- Search or index over the on-disk history log.
- Cross-session content-hash deduplication of identical scrollback.
- A total-size disk cap that silently deletes older sessions.
- Guaranteeing that every shell shutdown transcript is captured in full.
- Full GTK or non-macOS restore parity.
- Changing window restoration semantics (`window-save-state`) beyond coexistence with session-id checkpoints.
- Making lazy first-write or idle skip timing user-configurable.
- Maintaining a separate GHOSTSNP FINISH artifact across multi-file append publishes.
- Migrating or deleting legacy XDG snapshots in product code.
- Encrypting snapshot bytes, introducing an XPC broker, or storing bulk terminal state through AppKit restoration.
- Isolating snapshot files from hostile commands launched inside Ghostty in v1.

## Acceptance Criteria

- [ ] Quitting immediately after terminal output restores the latest visible scrollback within the configured timeout budget.
- [ ] Quitting still returns promptly when a child process is slow to exit, a termination mailbox is full, or history rewrite would exceed the final-flush budget.
- [ ] Sustained output does not force a ready rewrite every few hundred milliseconds forever.
- [ ] A transient publish failure retries automatically and later success clears retry state.
- [ ] Diagnostic logs distinguish normal background flushes from termination flushes and retries.
- [ ] A Ghostty process running for more than an hour performs stale session cleanup without requiring restart.
- [ ] Closing or freeing an app never waits for stale cleanup; cleanup never deletes a directory whose writer lease is held by another surface or process.
- [ ] Losing focus with dirty persisted scrollback schedules an immediate flush decision.
- [ ] SIGTERM or SIGINT exits through the normal app quit path instead of flushing from the signal handler; idle processes still wake on macOS.
- [ ] CLI actions and auxiliary tools retain the operating system's default SIGTERM and SIGINT termination behavior.
- [ ] Native embedders can call `ghostty_app_prepare_for_quit`; every registered surface gets a nonblocking request attempt before the shared deadline is spent waiting.
- [ ] Short-lived sessions under ten seconds with terminal output do not create a persisted session directory.
- [ ] Blank sessions and sessions dirtied only by their initial resize do not create a persisted session directory on close or quit.
- [ ] A restored relaunch with no new child output does not rewrite its prior checkpoint on resize, close, or quit.
- [ ] Background persisted scrollback does not write during two-second idle windows unless max staleness requires a write.
- [ ] Steady-state capture does not expand cold pages older than the append window.
- [ ] After a column resize that invalidates scrollback, quit either writes a FINISH snapshot within budget or leaves the prior on-disk snapshot self-consistent (no mixed geometry).
- [ ] Restore uses `Decoder.ready` then applies PAGE/HISTORY in GHOSTSNP codec order with no offset-reverse walk; unfinished VT state is restored via CONTINUATION when present.
- [ ] A READY prefix or PAGE/HISTORY batch that fails CRC / `page.discard` / READY framing is not published; steady-state publish does not call `page.decode`.
- [ ] Epoch rewrite and quit persist one GHOSTSNP snapshot through FINISH in the inactive slot plus a matching PAGE log; restore of that blob uses `snapshot.decode` / `decodeExact`; the next checkpoint may be READY + append.
- [ ] Killing a publish between its data-file writes and manifest commit loads the prior generation; retrying an interrupted append does not duplicate PAGE records.
- [ ] Session files remain owner-only even when created under a permissive process umask.
- [ ] Reloading persistence configuration disables, enables, or retunes existing surfaces without requiring them to be recreated.
- [ ] Two active surfaces or processes cannot write the same session id, including case-only aliases.
- [ ] UIKit surfaces do not pass a persistence session id into the core.
- [ ] macOS surfaces that AppKit cannot restore with the same UUID do not pass a persistence session id into the core.
- [ ] Flatpak surface teardown returns without waiting for synchronous D-Bus or child completion.
- [ ] Restore → alternate flatten → checkpoint → restore retains every flattened row.
- [ ] Restore immediately prunes retained content to the current scrollback and image resource policy.
- [ ] An encoded READY prefix or history PAGE batch that fails to decode is not published; the prior generation remains loadable.
- [ ] Manifest loss between capture and publish causes a replacement retry rather than an empty-history commit or permanent append failure.
- [ ] READY-only history batching sleeps to its batch deadline without a 1 ms timer loop.
- [ ] Oversized READY state fails within its allocation cap and does not retry until the terminal generation changes.
- [ ] Cleanup ownership excludes a new surface through the complete check/delete interval and refuses recursive residue.
- [ ] Full App mailboxes, stalled Flatpak startup, and native children that ignore graceful shutdown cannot make surface teardown wait indefinitely or abandon child ownership.
- [ ] Root-selection tests cover explicit XDG precedence, invalid XDG continuation, App Group success, group failure fallback, and unchanged non-ReleaseLocal legacy selection.
- [ ] The C boundary rejects a relative custom root, copies an absolute root during `ghostty_app_new`, and leaves `NULL` embedders on existing XDG behavior.
- [ ] Restore, save, active ownership, leases, and cleanup remain isolated between two explicit roots; the detached cleanup worker still uses its owned root after App teardown releases its copy.
- [ ] A Developer ID-signed, hardened, notarized, and stapled ReleaseLocal relaunch restores a uniquely marked session from the App Group store without creating or modifying the legacy XDG store; forced group failure and explicit XDG exercise their documented fallbacks.
- [ ] On macOS 15 or newer, a fresh unentitled probe app denied any prompt cannot read, enumerate, create, or modify the protected store. A child-shell probe result is recorded as the v1 threat boundary.

## Test Traceability

- REQ-SNAPSHOT-012: `src/termio/persisted_scrollback.zig` bounded cleanup tests, `registered stale cleanup uses one explicit IO context`, `more than the cleanup scan limit of leases cannot starve stale stores`, `stale cleanup refuses recursive residue outside the flat store layout`, `stale cleanup resumes an interrupted owned tombstone without a manifest`, and independently owned `StaleSessionCleanup` lifecycle
- REQ-SNAPSHOT-015: `src/termio/Termio.zig` test `persisted scrollback lifecycle request flushes dirty state immediately`
- REQ-SNAPSHOT-016: `src/global.zig` tests `graceful shutdown request flag is one-shot` and `graceful shutdown signal installation requires a consumer and wake pipe`
- REQ-SNAPSHOT-002: `src/termio/Exec.zig` tests `subprocess exit wait is bounded when a child never exits`, `timed out subprocess transfers pid to detached reaper`, `subprocess transfers pid ownership after any bounded wait failure`, `password input notification has a finite mailbox wait`, and `child exit notification never waits for app mailbox capacity`; `src/termio/stream_handler.zig` test `surface message fallback has a finite mailbox wait`; `src/Surface.zig` test `child exit lifecycle survives a full app mailbox`; and `src/termio/mailbox.zig` test `nonblocking send refuses a full termio mailbox`
- REQ-SNAPSHOT-017: `src/apprt/embedded.zig` tests `app termination requests every surface before waiting on shared budget`, `app termination queueing consumes the shared budget`, and `app termination continues after an enqueue rejection`, plus C API tests
- REQ-SNAPSHOT-018/019: Termio schedule tests for lazy first write and idle skip, plus `final capture keeps initial blank and short-lived sessions ephemeral` and `restored session first capture still requires current output and age`
- REQ-SNAPSHOT-020..022 / 027 / 030: `persisted_scrollback` ready + history PAGE roundtrip tests, `steady history inspection stops at the committed page`, and `final restored session marker preserves compressed history`
- REQ-SNAPSHOT-023: `isValidSessionId rejects path traversal`
- REQ-SNAPSHOT-028: `interrupted publish preserves the committed generation`, `manifest replacement is the visible publish commit point`, `persisted scrollback reconciles a visible manifest commit after error`, and `interrupted history append retries from the committed prefix`
- REQ-SNAPSHOT-029: `published session contents are owner-only`, including inactive-slot repair, and `stale cleanup repairs retained recognized store permissions`
- REQ-SNAPSHOT-031: `cleanup preserves unsupported manifest versions`
- REQ-SNAPSHOT-032: `persistence config reload chooses disable enable and retune` and `persistence runtime config detects timer-affecting retunes`
- REQ-SNAPSHOT-033: `active session registry tracks registered ids`, `cleanup ownership excludes a surface until deletion finishes`, `session writer lease rejects case aliases until release`, `session writer lease retries a transient cleanup owner`, and `stale cleanup preserves a store leased by another process`
- REQ-SNAPSHOT-034: Swift tests `persistedScrollbackUsesRestorableSurfaceIdentity` and `persistedScrollbackRejectsNonrestorableSurfaceIdentity`, plus Zig tests `persisted session identity is macOS only` and `macOS window save state reload revokes persisted runtime`
- REQ-SNAPSHOT-035: `flatpak teardown requests stop and releases without waiting`, `flatpak startup returns after detached worker launch`, `Flatpak startup failure becomes an ordinary child exit`, `Flatpak working directory selection never performs a synchronous probe`, `managed Flatpak command owns detached startup inputs`, `managed Flatpak startup duplicates and closes every borrowed descriptor`, and `startup descriptor operations duplicate an independently owned handle`
- REQ-SNAPSHOT-036: `flattened alternate history remains newer than the disk watermark`
- REQ-SNAPSHOT-037: `publish fails closed when an expected manifest disappears`
- REQ-SNAPSHOT-038: `persistence scheduler sleeps until output or the history batch deadline`
- REQ-SNAPSHOT-039: `READY encoding is bounded before allocation completes` and `oversized READY suppresses only the unchanged generation`
- REQ-SNAPSHOT-040: `surface registry drain progresses without callback removal`, `surface teardown drains owned messages produced while joining`, embedded wrapper-order coverage, and GTK compile coverage for synchronous core-surface release
- REQ-SNAPSHOT-041: `restored terminal adopts and enforces current resource policy`
- REQ-SNAPSHOT-042: `final restore marker preserves user text containing its label prefix` and restore-marker idempotence/reflow tests
- REQ-SNAPSHOT-043: `verifyReadyPrefix rejects truncated READY`, `verifyHistoryPages rejects truncated history`, and `PAGE encode decode property over generated pages`
- REQ-SNAPSHOT-044: `persisted scrollback publish rejects undiscardable PAGE without hydrating`, `persisted scrollback verifyHistoryPages does not hydrate a well-framed PAGE`, and `snapshot PAGE encode rejects Header table counts that disagree with live iterators`
- REQ-SNAPSHOT-045: `persisted scrollback history encode is a HISTORY sequence newest first`, `persisted scrollback restore applies HISTORY without reversing PAGE offsets`, `persisted scrollback append HISTORY then restore keeps newest near active`, and `interrupted history append retries from the committed prefix`
- REQ-SNAPSHOT-046: `persisted scrollback epoch encode is a FINISH snapshot`, `persisted scrollback restore uses decodeExact for a FINISH ready slot`, `FINISH capture includes a matching HISTORY replace`, `publish refuses READY-only successor of a FINISH slot`, `publish allows READY-only successor of FINISH when PAGE log is populated`, `publish allows READY-only successor of a viewport-only FINISH`, `publish aborts when FINISH successor cannot classify the committed ready`, `publish aborts when committed ready framing cannot be classified`, `FINISH then FINISH successor restore keeps history pages`, `persisted scrollback checkpoint after FINISH returns to READY when the PAGE log is populated`, and `persisted scrollback FINISH capture is not history-pending when the live watermark matches`
- REQ-SNAPSHOT-047: `persisted capture rejects unavailable continuation state`
- REQ-SNAPSHOT-048/049/054: C boundary root validation/copy tests; `custom roots isolate session paths ownership leases and cleanup`; `cleanup worker owns root after app teardown`
- REQ-SNAPSHOT-050..052: Swift `PersistedScrollbackRootResolverTests` plus ReleaseLocal Info.plist/entitlement inspection
- REQ-SNAPSHOT-053: existing persisted-scrollback codec, publish, retention, permission, and scheduling floors
- REQ-SNAPSHOT-055: signed ReleaseLocal restore/fallback/override E2E and fresh unentitled probe-app denial on macOS 15+

## Risk

- REQ-SNAPSHOT-045 and REQ-SNAPSHOT-046 change the session-directory byte layout (HISTORY order, epoch FINISH). This is a store hard-break under REQ-SNAPSHOT-024; no migration of older session directories. High-risk: on-disk format.
- REQ-SNAPSHOT-048..055 change a native C boundary, signing/entitlement configuration, and the macOS storage security boundary. High-risk: public API, security, and release configuration; approved by the operator's 2026-08-27 protected-store plan.
