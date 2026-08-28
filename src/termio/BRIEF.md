# BRIEF — persisted scrollback store

> Law doc for the termio persisted-scrollback store, present-tense, no narrated
> history — git is the changelog. The Boundary and ratified Decisions amend
> only with human confirmation; the driver appends provisional Decisions,
> marked and dated. Floor waivers are dated Decisions below.

## Bar

A session checkpoint is a GHOSTSNP snapshot the codec already knows how to
write and read; persist owns scheduling, identity, crash-safe publish, and
quit — not a second cell/page format.

## Dimensions

- **Codec fidelity** — READY prefixes and PAGE/HISTORY bytes are upstream
  `src/terminal/snapshot` records. Persist composes them; it does not pack
  cells.
- **Fail-closed publish** — unrestorable bytes never replace a prior
  generation (REQ-SNAPSHOT-043).
- **Cost** — steady-state flush is O(new complete history pages); epoch
  rewrite is O(history) and only at reflow, geometry change, invalidate,
  over-limit, or quit.
- **Crash safety** — the manifest is the sole commit point; an interrupted
  write leaves the prior generation loadable (REQ-SNAPSHOT-028).
- **Restore product** — relaunch resumes the primary shell; a captured
  alternate frame is ordinary primary scrollback, not a live TUI.
- **Observability** — a skipped or failed publish is diagnosable from
  structured logs without re-running.
- **Storage boundary** — signed and notarized ReleaseLocal snapshots use the selected App
  Group root, while explicit XDG and non-ReleaseLocal builds remain visibly
  unprotected by design (REQ-SNAPSHOT-048..055).

## Floors

| Dimension | Floor (threshold + measurement) |
|---|---|
| Codec fidelity | `rg -n 'cell packing|private.*codec|GSNP v1' src/termio/persisted_scrollback.zig` is empty of a parallel grid codec; encode/decode go through `snapshot.page` / `snapshot.screen` / `Decoder.ready` / `history.decodePage` / `snapshot.encode`. |
| Fail-closed publish | `zig build test -Demit-macos-app=false -Dtest-filter=persisted_scrollback` and `-Dtest-filter="persisted scrollback"` pass. A READY/PAGE batch that fails framing or table-count checks is not published, and an unavailable stream continuation aborts capture. |
| Cost | `ghostty-bench +persisted-scrollback --mode=report` plus timed `history-encode`, `history-framing`, `history-publish`, `finish-encode`, and `ready-publish`. Steady-state `history-framing` must not hydrate a `TerminalPage` per page. FINISH at epoch lands only if `finish-encode` of the medium corpus is not worse than 2× `history-publish` on the same binary (median hyperfine). |
| Crash safety | Existing interrupted-publish / manifest-commit tests stay green. Dual slots or write-temp-rename of one FINISH blob both satisfy the floor. |
| Restore product | `ready restore flattens alternate screen into primary scrollback` and `flattened alternate history remains newer than the disk watermark` stay green. Flatten happens at capture or as committed PAGEs, not as live pages the next checkpoint must special-case. |
| Observability | Failures log `err={}` / `phase=` / `reason=` (ghostty-code-patterns). A publish skip is visible without a debugger. |
| Storage boundary | Zig root-isolation/ownership tests and Swift resolver tests pass. A Developer ID-signed, hardened, notarized, and stapled ReleaseLocal app reports Team `H93YRR23HH`, contains only the declared App Group entitlement/Info identifier and no `get-task-allow`, restores from that group store without touching legacy XDG, and on macOS 15+ a fresh unentitled probe denied any prompt fails to enumerate/read/write the store. |

## Oracle

- **Pre-ship:** `zig build test -Demit-macos-app=false -Dtest-filter=persisted_scrollback`, `-Dtest-filter="persisted scrollback"`, `-Dtest-filter=persistence`, `-Dtest-filter=snapshot`; `zig build test-lib-vt -Dtest-filter=page_gen` and `-Dtest-filter=vt_feed`. Timed floors: `hyperfine --warmup 2 --runs 6` on `ghostty-bench +persisted-scrollback` against `/tmp/ghostty-persist-bench/ascii-{1m,4m}.vt` with `--terminal-cols=80 --terminal-rows=24 --max-scrollback=67108864`. Maker ≠ judge: the binary and the recorded medians are the oracle, not the implementer's read of a single run.
- **Post-ship:** dogfood restore after quit; persist warn/error logs on PixelProton. Not a loop floor.
- **Security gate:** a fresh-context reviewer receives REQ-SNAPSHOT-048..055,
  the signed-app evidence, and probe source/output. Completion requires no
  unresolved high-severity finding and a passing live unrelated-app denial;
  the implementation author is not the reviewer.

## Never — instant fail

- Publish a READY prefix or PAGE batch that `page.discard` / `Decoder.ready` cannot consume.
- Mix geometries in one history epoch.
- Resume an alternate-screen TUI after relaunch.
- Re-resident cold LZ4 pages for a steady-state flush.
- Weaken REQ-SNAPSHOT-043 to “encode succeeded, ship it.”
- Force-push, open a PR, or cut a release.
- Weakening a floor, or removing a failing item without a dated waiver Decision and a replacement.
- Asking the human to lower the bar.
- Claiming protected storage from an ad-hoc or unnotarized signature, a missing App Group
  entitlement, an unreadable diagnostic, or a unit test in place of the live
  macOS access-denial probe.
- Migrating, deleting, encrypting, or silently falling back from legacy
  snapshots.

## Decisions

- **Priority / tradeoffs:** fail-closed publish > codec fidelity > crash safety > restore product > cost. Cost may drop a FINISH-every-epoch design; it may not drop framing checks or flatten-as-committed-bytes.
- **Assumptions:** persist remains macOS-identity-only (REQ-SNAPSHOT-034). GHOSTSNP envelope version stays 1 unless upstream bumps it. Store hard-break is allowed (REQ-SNAPSHOT-024).
- Keep dual-rate capture: READY often, history by watermark, full rewrite on epoch/quit. (2026-08-17, ratified — SPEC Decision 3)
- Flatten alternate; do not resume the child TUI. (2026-08-17, ratified — SPEC Decision 7)
- GHOSTSNP is the only cell/page codec. (2026-08-17, ratified — SPEC Decision 2)
- Cut 1: write-path verify is CRC + `page.discard` / READY framing; `TableCountMismatch` is `page.encode`'s single source of truth for table counts; full hydrate stays in tests and may stay on quit/final flush. (2026-08-17, ratified — operator ordered the three cuts)
- Cut 2: stop reversing HISTORY on restore. Disk order matches GHOSTSNP (newest→oldest + `HISTORY` record) or restore reads a real HISTORY sequence. (2026-08-17, ratified)
- Cut 3: epoch rewrite (reflow / geometry / invalidate / quit) writes one GHOSTSNP blob through FINISH into the inactive slot iff the cost floor holds; sustained output may keep a PAGE log. (2026-08-17, ratified — gated on the 2× median)
- Unit 1 4m medians are the comparison point (`finish-encode` 30.9 ms vs `history-publish` 60.2 ms); a redesign that loses persist tests or publish fail-closed is not a win even if faster. (2026-08-17, provisional)
- Cut 3 2× floor holds on `/tmp/ghostty-persist-bench/ascii-4m.vt` (FINISH 30.9 ms vs history-publish 60.2 ms). Epoch/quit writes a FINISH blob. (2026-08-17, provisional — Unit 1 hyperfine)
- Epoch/quit FINISH publishes a matching PAGE/HISTORY replace. Later checkpoints return to READY + append. READY-only over an empty log remains unpublished (`FinishHistoryDropped`). (2026-08-19, provisional — REQ-SNAPSHOT-046)
- A macOS surface receives a persistence identity only when AppKit can restore that same UUID. `window-save-state = never` and custom-command windows fail closed until an independent durable identity exists; reloading to `never` revokes persistence for open surfaces. (2026-08-24, provisional — REQ-SNAPSHOT-034)
- ReleaseLocal selects App Group `H93YRR23HH.com.mitchellh.ghostty.snapshots`
  after valid explicit XDG precedence; Release and Debug keep legacy behavior.
  Group failure is functional but loudly unprotected. (2026-08-27, ratified —
  operator supplied protected-store plan)
- Snapshot bytes stay unencrypted and legacy XDG stores are not migrated.
  Unrelated-app denial is the v1 security gate; hostile child commands remain
  a recorded limitation. (2026-08-27, ratified)

## Boundary — requires the human

- Publish: `git push --force-with-lease fork main`, any PR, merge, or release tag.
- Credentials: GitHub auth, 1Password agent, any secret.
- Direction: changing restore product (resume TUI, drop flatten); migrating old GSSM session dirs instead of hard-break; landing persist on GTK.
