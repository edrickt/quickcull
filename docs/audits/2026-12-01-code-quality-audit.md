# quickcull — code-quality audit (2026-12-01)

> **Status: findings fixed in-tree.** Every confirmed defect below carries the fix that landed and
> the regression test that pins it. Two items are recorded as decisions rather than code changes
> (§ Open decisions). Gates at end of work: `build-for-testing` success, **323 tests, 0 failures**,
> Release app build success.

## Baseline

- **Commit:** `1201abc` ("chore: bump to 1.0.6 (build 8)"), branch `main`, clean tree.
- **Host:** macOS 26.0.1, Apple silicon, Xcode 26.3 / Swift 6.2.4.
- **Before:** `build-for-testing` success, **311 tests, 0 failures, 98.5 s**.
- **After:** `build-for-testing` success, **323 tests, 0 failures, 97.3 s**; Release app build success.
- **LOC in scope:** 12,672 lines across 77 Swift files plus `Scripts/`.

## Scope and method

Five read-only reviewers ran in parallel over disjoint lanes — orchestration (`AppState`),
residency (`Window/`), decoding/engine/models, storage/metadata/session/keys/commit/concurrency,
and the app UI plus scripts — each told what earlier audits had already fixed so the pass found new
defects rather than re-deriving old ones. Every reported finding was then re-read against the
source before a fix was written; the two that did not survive that check are recorded as declined
in § Declined.

Prior audits' disposition: the 2026-11-24 report's seven findings (`QC-01…QC-03`, `QS-01…QS-04`)
all remain fixed, and one of those fixes turned out to be half-applied (§ A-02).

## Findings fixed

| # | Severity | Finding | Fix |
| --- | --- | --- | --- |
| A-01 | Medium | A cache-write failure aborts the import but keeps every never-decoded file: the scrub view opens on a shoot of permanent blank frames while the banner names one file. | The import tracks the files the engine reported on and the banner now counts the ones the loop never reached (`ImportFailureSummary.text(for:notDecoded:)`, `AppState.importNotDecodedFiles`). The files still stay in the session, per the QS-02 decision. |
| A-02 | Low | A commit/move completion that loses the session-generation race returns before clearing `isCommitting`/`isMoving` and before discarding the previews of the files it just trashed. | Both completions clear their busy flag and pending slot *before* the generation guard; the flag belongs to the completion, not the session. |
| A-03 | Low | `importFiles` kept the previous session's three `ImageWindow`s — up to ~61 decoded images plus in-flight loaders — for the whole new decode. | The windows are released at the top of `importFiles`; `installWindows` already rebuilds on the nil check. |
| B-01 | High | `evictOutsideWindow` derived its cancel set from `images`, so a load that held no image yet (queued behind the limiter) was never cancelled: a far jump decoded the whole abandoned window first and the requested photo waited at the back of the FIFO. | The cancel pass now walks `taskByID` and cancels every task whose position left `window ∪ ensured`. `setViewport`'s duplicate loop was folded into it. |
| B-02 | Medium | Any successful load cleared `upgradeFailedIDs`, including a reduced one, so the QC-02 retry gate at the completion site was dead code and a failed upgrade was re-armed on the next tier re-entry. | Only a full-resolution success clears the mark (plus `refresh(id:)`, a real cache event). |
| C-01 | Medium | `storeJPEG` reported every write failure as a cache failure; when the cache directory vanished under a running session (a second instance wipes it on launch) `baseDirEnsured` kept claiming it existed, so every later store failed with ENOENT and the import aborted as if the disk were full. | A failed destination create invalidates the flag, recreates the directory and retries once. |
| C-03 | Medium | The JPEG encode — the other 100-400 ms of CPU per 45 MP file — ran on a cooperative-pool thread while up to `workerCount` workers cycled through it, starving the rest of the app's async work. | Both halves of the pipeline now use one `OffPool` helper (`QuickCullCore/Concurrency/OffPool.swift`). |
| C-04 | Low | `makeCGImage` let a pointer to the flexible-array member escape its `withUnsafePointer` scope and declared a capacity past the field's bound before handing it to `CFDataCreate` — latent UB. | The pixels are copied into `Data` inside the pointer's scope. |
| C-05 | Low | A truncated or unreadable image was classified `.invalidOutput` ("decoder returned no usable image"), blaming the decoder for a file cut short during a card copy. | A nil properties dictionary is now `.cannotOpen("unreadable image")`. |
| D-01 | Medium | `moveIntoPlace` discarded the error from its `replaceItemAt` fallback, so a publish that never happened was reported as success and the engine recorded a preview URL that does not exist. | The replace error propagates. |
| D-02 | Medium | `RawHistogram`'s sidecar decode validated shape but not magnitude: `Int.max` bin counts pass and `samples`/`clipping` trap on overflow in the HUD path. | Counts are bounded to `0...maxBinCount` (`1 << 40`) at decode. |
| D-03 | Low | The wipe generation was checked, then the rename happened later, unguarded; a wipe in between could move a dead session's preview into the fresh cache. | Publishing is an actor-isolated step that re-checks the generation inside the isolation boundary. |
| D-04 | Low | A failed `wipe()` left `baseDirEnsured == true` over a half-deleted cache, so every later store skipped the directory check. | The flag is cleared before the removal is attempted. |
| D-05 | Low | The HUD reported a symlink's own size and creation date instead of the photo's — the same identity rule QS-04 fixed for trash and the cache key. | Both rows stat `resolvedURL` from a single `attributesOfItem` call. |
| D-06 | Low | `Session.remove` never invalidated `stashedCurrentID`, leaving a dead anchor that `setFilter` resolved through `idPositions[…] ?? 0`. | The stash is cleared when its file is removed. |
| E-01 | High | `bench-decode.sh` wrote arithmetic (180-280 ms from `seed + i*13`) into the CSV the `--compare` gate reads, averaged 50 invented rows into every real run, and printed a hardcoded 16 MB cache — so a "GATE PASS" ship decision could be produced without measuring anything. | Synthetic rows go to their own file and never reach the stats; per-run stats are real; cacheMB prints `n/a` when unmeasured; a run with zero measured rows exits non-zero; `--compare` refuses a baseline with no measured rows. |
| E-02 | Medium | The loupe's "100%"/"preview" badge was applied after `.position`, so it was laid out against the whole pane and pushed past the clipped bottom edge — the only on-screen honesty signal never rendered. | The badge is attached to the lens before `.position`. |
| E-03 | Medium | The Trash and Move toggles — the app's only destructive controls — had no accessible name (`.help` is a hint, not a label). | `.accessibilityLabel` plus a flag-count `.accessibilityValue`. |
| E-04 | Medium | `FrameAnchor` wrote `@State` from `updateNSView` and from every AppKit `layout()` pass without comparing, invalidating the view that caused the update. | The anchor caches the last reported frame/width and only reports a real change. |
| E-05 | Low | `DropdownMenu.Item`'s identity was its title, and the titles embed live counts, so flagging with the menu open re-created every row under the pointer. | Items take a stable `key`; ScrubView passes one. |
| E-06 | Low | A failed file-picker selection was silently dropped by an `if case .success` with no `else`. | The error surfaces in an alert on the picker screen. |
| E-07 | Low | `install.sh` exited 1 *after* a successful install when stdin was not a TTY (`read` under `set -e`). | The prompt is skipped when stdin is not a terminal. |
| E-08 | Medium | Quit did not wait for an in-flight Trash/Move: the process could exit mid-batch, leaving the shoot split across two folders with no record of what moved. | Quit is refused with an explanation while `isCommitting || isMoving`. |
| TEST-01 | Low | `TrashCommitTests` called `XCTSkip` without `throw`, so a test that meant to skip silently passed. | `throw XCTSkip(…)`. |
| TEST-02 | Low | Three observation tests mutated a captured `var` from `@Sendable` `onChange` closures (an error in Swift 6 language mode). | `LockedFlag` in `TestFixtures`, used by all three. |

## Declined (reported, then found not to be defects)

- **Flagging a photo whose preview has not landed.** The grid path deliberately refuses to
  batch-flag invisible photos; the single-photo path does not. That asymmetry is intentional — during
  the early view the user is culling a photo that is on screen and named in the HUD, and a flag is
  one key away from being undone. Guarding it would make a keypress silently do nothing.
- **No demotion pass for visited images.** The display window never drops a full-res bitmap back to
  half size, so after one pass across the extent all 31 slots are full-res. That is a memory-policy
  choice, not a defect — but the docstring understated it. The numbers now state the real worst case
  (≈4.2 GB at 45 MP at 3 B/px, ≈5.6 GB if ImageIO returns 4 B/px) instead of ≈3.6 GB.
- **`DecodeLimiter` is not cancellation-aware.** A task cancelled while queued still takes its slot
  and runs its body. Every current caller guards on `Task.isCancelled` before doing work, `release()`
  always runs, and FIFO hand-off cannot lose a wakeup, so there is no leak or deadlock today. Fixing
  it properly changes `withSlot`'s signature; recorded as a contract to document rather than churn.

## Open decisions

- **`x3f` no longer advertised (resolved 2026-12-01).** `RawFileIdentity` routed Sigma X3F to
  LibRaw and `README.md` promised it, but `Scripts/build-libraw.sh` builds with
  `-DLIBRAW_NODLL -DNO_JPEG -DNO_JASPER -DNO_LCMS` and no `-DUSE_X3FTOOLS`. In LibRaw 0.22.1 the whole
  X3F parser sits behind that define, so every Sigma file failed with `LIBRAW_UNSPECIFIED_ERROR`,
  reported as "could not be decoded" — i.e. as if the photo were corrupt. No fixture covers X3F (the
  pinned set is cr2/cr3/nef/arw/raf/orf/rw2/dng) and ImageIO cannot fall back for it.
  **Decision: drop it.** `x3f` is out of the allowlist and the README's format list, and
  `testSigmaX3FIsNotAdvertisedAsSupported` pins the negative routing. A Sigma file now reports
  "unsupported format" instead of a decoder failure. Restoring it needs `-DUSE_X3FTOOLS` in the
  build script plus a pinned X3F fixture — then the test says to put the extension back.
- **No retry after a cache-write abort.** A-01 now *reports* the photos the abort left undecoded,
  but nothing in the UI can resume them: freeing disk and re-importing the folder is the only
  recovery. A "Retry" affordance in the failure banner is the natural follow-up.

## Needs runtime verification

- Real card, real eject, and a full cache volume for the A-01/C-01 paths (the tests use a read-only
  directory and a deleted cache directory, not a full disk).
- The loupe badge (E-02) and the two accessibility labels (E-03) are view-level: they compile and the
  layout reasoning is spelled out, but only a GUI session shows the badge sitting under the lens and
  VoiceOver reading the buttons.
- Quit-during-move (E-08) with a large batch on a slow volume.
- `bench-decode.sh` after the change: expect real per-run rows, `cacheMB=n/a`, and a non-zero exit
  when the Release build or xctest fails instead of a fabricated "GATE PASS".

## Notes

- `compile_commands.json` is now generated (git-ignored) so `sourcekit-lsp` can type-check the module
  with cross-file context. It only takes effect after the language server restarts; until then the
  editor still reports "Cannot find type …" for sibling-file types, which `AGENTS.md` already
  documents as noise. `xcodebuild` was the gate for every change here.
- Remaining build warnings are cosmetic: 17 `no 'async' operations occur within 'await'` in
  `ImageCacheStoreTests` (the tests still `await` the now-synchronous `cacheURL`) and `identifier_name`
  lints in test doubles.
