# Testing

## Test layers

### Unit tests

```bash
ctest --test-dir build-arm64 --output-on-failure
```

Registered tests:

- `keysym_mapping`: ASCII, RFB Unicode, legacy X11 Cyrillic lower/upper, `ё`/`Ё`, unsupported non-BMP input; the unapplied-form normalization (both client encodings of a shifted key must yield the same stroke, upper-row symbols, Cyrillic blocks, and the deliberate refusal to guess at extended Cyrillic — asserted on BOTH members of a case pair, because a range test there marks lowercase letters as needing Shift); and the key-stroke plan, i.e. which map answers and what event flags follow, including that the text fallback carries none and that Alt-Gr does not change the plan. Mutation-checked: deleting the Shift flag from the plan aborts this test.
- `display_layout`: negative origins, vertically offset displays, seams, gaps, order independence, overlap rejection, RFB size limits, pointer mapping, and `macVNCDisplayLayoutsEqual` (identical, reordered, resized, moved, count differs, empty, canvas-size-only difference, NULL handling).
- `display_selection`: `macVNCSelectDisplays` (all/primary/one-by-index, primary missing falls back to the first display, out-of-range refused, empty/overflow counts, NULL arguments) and (FIX-E) `macVNCSelectDisplayByID` - the id-pinned entry point a capture-liveness re-arm uses so `displayNumber >= 0` follows a display's IDENTITY rather than its position: pinned id present, pinned id absent (refused, never substituted), pinned id present but at a DIFFERENT index than before (the exact shape a hot-unplug/replug reorder produces), empty/NULL handling matching its sibling.
- `compositor`: BGRA placement, padded source rows, alpha-only noise suppression, black gaps, unchanged frames, partial dirty tiles, isolation of unrelated pixels.
- `pointer_state`: valid positions, gap suppression, drag into gap, and release at the last valid position.
- `keyboard_modifiers`: left/right modifier tracking, macOS flag mapping, one-shot Fn auto-release, and reset.
- `capture_rate`: unset/empty 12 FPS default, valid values and `1..60` boundaries, malformed/out-of-range rejection, and integer ceiling conversion (`12 FPS → 84 ms`) for global per-client framebuffer deferral.
- `frame_mailbox`: latest-pending replacement and balanced ownership, one concurrent drain owner, no lost wakeup at the empty boundary, metadata ownership, and lifecycle quiescence.
- `readiness_policy`: deterministic one-total-deadline budget arithmetic, immediate readiness, one timeout transition, delayed recovery, and no repeated timeout/recovery diagnostics.
- `capture_liveness`: whether a technically-running capture stream is still delivering frames - idle/not-running is always alive, no display currently active is always alive (even with the re-arm budget already spent - a sleeping display is not a dead stream, and a rebuild cannot wake it), the first-frame grace window, the silence threshold boundary, the re-arm cooldown, `GiveUp` after the re-arm budget is spent, a fresh frame resetting the count, and the shipped grace/silence/cooldown/max-re-arms constants.
- `first_frame_budget` also pins the relationship between the two monotonic clocks `FirstFrameBudget.h` now exposes: `macVNCUptimeNow() <= macVNCMonotonicNow()` always, since the latter counts time the machine spent asleep and the former does not - the fact a whole-diff audit measured directly (`CLOCK_MONOTONIC` advanced by exactly as much sleep time as `mach_continuous_time() - mach_absolute_time()` reported across 20 real sleep events) and that motivated adding the second clock rather than changing what the first one means for its other, unrelated callers (curtain mode, power management, the keep-warm timer, the event tap).
- `capture_liveness_rearm`: one full re-arm cycle through the mac.m glue (watchdog timer, `rearmCaptures()`, the frame-arrival stamp) on a real, throwaway-port server run with the liveness windows shrunk to milliseconds via the test hooks - not just `capture_liveness`'s pure resolver in isolation. Also feeds a synthetic frame (correctly sized off the real, currently published layout) directly through the real `compositeCapturedFrame` carrying a generation retired by the re-arm(s) already observed, and asserts it is rejected before touching the per-display liveness timestamp - then repeats it with the CURRENT generation and asserts that one IS accepted, proving the rejection above was about the stale generation specifically. This is the one guarantee no live-ScreenCaptureKit test can exercise deterministically: a genuinely stuck, retired-session callback cannot be provoked on demand. Skips visibly (77) on a host with no usable display, the same as `capture_restart`/`server_init_failure`.
- `capture_liveness_rearm_failure`: the FAILURE half of a live re-arm through the same real glue, using the same fault-injection seam `server_init_failure` uses against `macVNCCaptureSessionBuild()` (armed only AFTER an initial real Build succeeds, so the server genuinely starts first). Asserts the bookkeeping a failed attempt advances (`gRearmsSinceFrame`/`gLastRearmNs`, not just the success-only counter), that attempts are spaced by the shrunk cooldown rather than spinning within one 1Hz tick, and that `GiveUp` is actually reached - the end-to-end proof that a rebuild which keeps failing the same way is bounded to an honest answer, not an infinite retry. Skips visibly (77) the same way.
- `capture_liveness_rearm_multidisplay` (FIX-C): a production regression neither test above could see - both only ever ran a single-display layout. Runs a real two-or-more-display server (`displayNumber = -2`), lets every display go silent (no synthetic feed at all, real ScreenCaptureKit not expected to hold a grant either) and asserts `GiveUp` is still reached with `rearmSuccesses >= 3` and `rearmFailures == 0` - the SUCCESS-branch complement of `capture_liveness_rearm_failure`'s forced-failure case, proving a working rebuild with nothing to show for it cannot loop forever either. Skips visibly (77) if `GiveUp` never arrives within its own generous budget.
- `capture_liveness_rearm_multidisplay_idle` (FIX-C, split into its own target): the OTHER half of the same production regression, measured live on 2026-09-12 (nine re-arms in ~2 minutes on an idle second display while the active one served a real, working session: 3144 ZRLE events, 1547 `FramebufferUpdate` requests). Feeds a synthetic frame to display index 0 every 20ms - faster than the shrunk silence window - while NEVER feeding display index 1, for several real 1Hz watchdog ticks, and asserts zero re-arms: an idle-but-present second display must not by itself force a rebuild of a desk whose other display is fine. Needs its own target, not a second case inside the file above, because on a single-display host it must `return 77` visibly rather than fall through to a bare `printf(...SKIPPED...)` that still let the binary exit 0 - the previous combined shape let this half go silently unproven on such a host, indistinguishable in the ctest summary from having actually run.
- `capture_liveness_rearm_deskshape` (FIX-D): the one gap the silence-based watchdog above cannot see by construction - a display that is RESIZED, not silenced, keeps delivering frames (`ScreenCapturer.m` pins `SCStreamConfiguration.width`/`height` at `Build` time), measured live on 2026-09-12 (753 client updates, zero re-arms, canvas stuck at the pre-change size across a real mode change). Drives `vncServerNoteDeskShapeMayHaveChanged()` directly - the same core entry point `AppDelegate`'s `NSApplicationDidChangeScreenParametersNotification` observer calls, exercised here without linking AppKit. Asserts the decision, not the plumbing: a burst of 8 notifications 5ms apart collapses to exactly one debounced evaluation (`macVNCDeskShapeRecheckCountForTesting`); against the real, unchanged live desk that evaluation decides against a rebuild (`macVNCDeskShapeRebuildCountForTesting == 0`); a desk forced to look different (`macVNCForceDeskShapeDifferentForTesting`, since faking a real CoreGraphics reconfiguration is neither reproducible on demand nor available without physical hardware) produces exactly one rebuild through the real, unmocked `rearmCaptures()`; and a notification with no client connected never even reaches the debounce timer. Skips visibly (77) the same way as its siblings. (FIX-E: the comparison read this test drives no longer logs a "Found ... display ..." line per attached display on the equal-layout path - only a real rebuild, startup's own read, or the one honest "Display configuration changed" line still does.) Also asserts a bug found by reading this path (2026-09-12): the "forced different" trigger always takes the SAME-SHAPE branch on any box (`rearmCaptures()` independently re-reads the real, unchanged desk), so nothing above ever calls `rfbNewFramebuffer()` - the one call that resets `rfbScreen->serverFormat` to the wrong RGBA default (`applyServerPixelFormat()` in `mac.m`; confirmed against the actual `libvncserver.0.9.15` binary by disassembly, not guessed). `macVNCRebuildFramebufferForTesting()` drives that exact swap mechanism directly (a same-shape self-swap through the real `swapCanvas()`, independent of the shape-changed decision), and the test asserts `macVNCServerPixelFormatForTesting()` reads BGRA's correct 16/8/0 both before and after - the after-assertion fails with 0/8/16 (a live red/blue swap) if either `applyServerPixelFormat()`'s post-swap call or `refreshConnectedClientTranslators()` is removed.
- `capture_exclusion` also pins Build's `desiredExcluded` parameter (the fix for a race a whole-diff review found - see `src/ARCHITECTURE.md`'s `CaptureLiveness` entry): `testDesiredExclusionSurvivesARebuildImmediately` asserts `macVNCCaptureSessionSelfExcluded()` reads `true` from the instant `Build` returns when asked to preserve it, before any `SCStream` exists and before `Start()` is even called - the previous design read `false` for the whole of that interval, which the curtain's un-debounced 1Hz heartbeat could and did observe. `testDesiredExclusionEventuallyLapsesIfNeverConfirmed` asserts the OTHER half: a rebuild that can never actually confirm the exclusion (no on-screen window for this bare test binary to be discovered by) still lapses to `false`, but only once its bounded retries are exhausted, never on the first failed attempt - proving the optimistic reading is a bounded grace, not a permanent one. (F2, post-effort test-gap fix) `testExclusionSurvivesUnderConcurrentHeartbeatStylePolling` samples `macVNCCaptureSessionSelfExcluded()` from a DEDICATED BACKGROUND THREAD - genuinely concurrent with, not interleaved with, the retry machinery on the main queue - and asserts every sample before the eventual lapse read `true` and none after it flipped back; passes clean under `-fsanitize=thread`. `testFailedRebuildDoesNotLeaveExclusionOnWithADeadSession` asserts the failure direction: a `Build` that itself refuses (an empty layout) never leaves the flag reading `true` over the dead session it left behind.
- `capture_liveness_rearm_pin` (F1, post-effort test-gap fix): the display-PINNING glue in `mac.m` (`gPinnedDisplayID`/`applySelectionAndBuildLayout`), previously verified only by manual code-tracing. Drives a real server with `displayNumber = 0` and asserts the pin is set on the first resolve (no client needed), survives a desk-shape-triggered rearm, survives a silence-triggered rearm, survives a reconnect-after-keep-warm rebuild, and - forced via a test-only fault injection standing in for an unplug (`macVNCForcePinnedDisplayGoneForTesting`, the one condition this environment cannot otherwise produce on demand) - that a vanished pin REFUSES rather than substituting another monitor, leaving the published layout and the pin itself untouched, without stopping the server. A second `vncServerStartWithResult` in the same process re-derives the pin fresh rather than reusing the first run's. Does not and cannot prove that a hot-unplug/replug REORDER resolves position 0 to a genuinely different physical display after the pin is lost - not reproducible without a second monitor to disconnect; covered instead by `DisplaySelection.c`'s own pure unit tests plus inspection of the unconditional `gPinnedDisplayID = 0` reset this file's step 5 exercises indirectly.
- `server_init_failure`: a compile-only capturer-initialization fault seam verifies the injected fault is consumed, `vncServerStart()` failure cleans lifecycle resources (including keyboard maps), reports port `-1`, leaves the authenticated count at zero, and tolerates concurrent/repeated stop. Hosts without an active display explicitly skip. The seam is absent from the production app target.
- `test_start_failure` (ctest target `start_failure`): also pins `macVNCShouldActOnCaptureFailure`'s two independent parameters - a stale server generation never acts regardless of occurrence; the SAME occurrence within a live run acts once and then latches; a DISTINCT occurrence in that same run (a second failed re-arm attempt, or a `GiveUp` after several) acts again rather than being swallowed by the old single-generation latch; a `NULL` latch applies only the staleness rule.
- `log_sink`: the rotation decision `macVNCLogSinkShouldRotate` in isolation - under/at/over the cap, an empty file with an oversized single line never rotating (the loop-forever case), and the shipped cap/filenames pinned so a change to any of them is a deliberate diff. No filesystem; the file handling, mutex and `rfbLog`/`rfbErr` installation in `MacVNCLogSink.m` are glue with no decision left in them once this function answers correctly - see `src/MacVNCLogSink.h` for why macVNC's stderr going to `/dev/null` under Finder made this necessary.

### Fail-closed configuration test

```bash
python3 tests/test_config_failclosed.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --listen "<private-overlay-ip>" \
  --base-port 5920
```

Missing, empty, wrong-owner, group/other-readable, non-regular, or symlinked configured password paths must open no listener. A non-empty `MACVNC_CAPTURE_FPS` that is not a decimal integer in `1..60` must also open no listener. The automated test covers missing, empty, exposed mode, FIFO, symlink, and malformed/out-of-range FPS cases; owner validation is enforced by the same descriptor-based path.

### Lifecycle black-box test

The lifecycle test launches an isolated server on a temporary port and verifies authenticated behavior:

```bash
python3 tests/test_lifecycle.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --password-file "$HOME/.config/macvnc/password" \
  --listen "<private-overlay-ip>" \
  --port 5916 \
  --display -2 \
  --expected-width 5552 \
  --expected-height 2715
```

Acceptance gates:

1. Listener idle CPU is below 10%.
2. Pre-auth TCP/RFB churn starts no capture.
3. First successful password check starts capture and waits for a non-black first framebuffer.
4. A valid auth response may disconnect immediately without reading `SecurityResult` or `ServerInit`, interleaved with a successful reconnect.
5. Second authenticated client reuses capture streams without duplicate starts.
6. After the first of two clients disconnects, the second receives another usable real frame and measured CPU remains above idle.
7. Disconnecting the last authenticated client stops capture and returns CPU to idle.
8. Rapid authenticated start/stop churn cannot leave capture running.
9. Logs contain post-auth start and last-authenticated-client stop events.

### Active shutdown test

```bash
python3 tests/test_active_shutdown.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --password-file "$HOME/.config/macvnc/password" \
  --fixture tests/fixtures/dual-display-5552x2715.json \
  --port 5918 \
  --cycles 3
```

By default each cycle keeps both display captures active, sends a Cocoa terminate request to the exact PID, and requires the RFB client to observe closure, the capture-stop log to appear, and the process to exit 0. The disruptive pointer-motion variant is opt-in only: add both `--stress-pointer-input --allow-input-injection`. It moves the real macOS pointer with button mask zero, so it never clicks or drags, and must never be run in an interactive session without explicit approval.

### Cold first-frame readiness test

```bash
python3 tests/test_first_frame.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --password-file "$HOME/.config/macvnc/password" \
  --fixture tests/fixtures/dual-display-5552x2715.json \
  --attempts 10
```

Every fresh process must return real content on its first full framebuffer request. With explicit fixture metadata, every named physical-display region must independently exceed its non-black threshold; without `--fixture`, the portable fallback asserts only aggregate real content. The successful password check starts capture and delays SecurityResult/ServerInit completion for at most one shared three-second deadline across all selected displays. The pure readiness-policy regression covers deterministic remaining-budget arithmetic and a frame arriving after the initial deadline: the client transitions from timed out to ready exactly once instead of remaining stale or logging on every framebuffer hook.

### Composite RFB test

```bash
python3 tests/test_rfb_multidisplay.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --password-file "$HOME/.config/macvnc/password" \
  --fixture tests/fixtures/dual-display-5552x2715.json \
  --listen "<private-overlay-ip>" \
  --port 5917
```

For the documented two-display fixture, it verifies:

- one `ServerInit` reports aligned `5552×2715`;
- external display region is non-black;
- internal display region is non-black;
- upper-left and lower-right physical gaps are exactly black;
- one TCP/RFB endpoint is used.

Temporary test ports are closed when tests finish.

### Backpressure black-box test (controlled hardware/TCC fixture only)

```bash
python3 tests/test_backpressure.py \
  --app "$PWD/build-arm64/macVNC.app/Contents/MacOS/macVNC" \
  --password-file "$HOME/.config/macvnc/password" \
  --fixture tests/fixtures/dual-display-5552x2715.json \
  --listen "<private-overlay-ip>" \
  --port 5930 \
  --low-fps 3 \
  --duration 4 \
  --allow-input-injection
```

The script runs two fresh app processes: one with `MACVNC_CAPTURE_FPS` explicitly unset (therefore 12 FPS) and one at the requested low FPS. During continuous RFB pointer motion and incremental framebuffer requests it counts actual `FramebufferUpdate` messages, enforces the configured ceiling with declared tolerance/slack, samples RSS and bounds both median growth and total span, checks the exact final `PointerPos` and its cursor region become fresh, records updates during an idle interval, then requires new motion to deliver its exact `PointerPos` through the outstanding incremental request. Idle update count is measured rather than constrained because unrelated on-screen animation is not stopped by the test. It requires Screen Recording and Accessibility approval for the exact app signature and explicit matching fixture geometry. It posts real macOS pointer events and therefore fails closed unless `--allow-input-injection` is supplied. Never run it during an interactive session without explicit approval. It is intentionally not registered in CTest or generic GitHub-hosted CI.

## Manual RealVNC E2E

Record the exact viewer device/version and verify:

1. Connect through the private overlay address and VNC password.
2. Confirm both physical displays are reachable by panning/zooming one desktop.
3. Confirm black areas match the macOS display arrangement rather than missing content.
4. Move and click the pointer on each display.
5. Confirm pointer input in black gaps causes no unintended click.
6. Type Latin and Russian text, including `ё` and `Ё`.
7. Press mobile Fn, type a normal key, and verify Fn is no longer latched; typing `F` afterwards must not toggle fullscreen.
8. Disconnect while a modifier is down and verify reconnect starts with clear modifier flags.
9. Disconnect and confirm server CPU returns near zero.
10. Reconnect and confirm both capture streams restart.

## Performance evidence

Do not compare implementations using different resolutions or workloads. A valid comparison fixes:

- framebuffer dimensions;
- client pixel format and encodings;
- visual workload;
- test duration;
- network path.

For high-motion validation, keep both displays selected and confirm RSS reaches a plateau rather than growing with retained samples. After motion stops, current content should replace intermediate frames promptly, and disconnect/shutdown should wait for at most the processing frame plus latest pending frame per display. Capture is capped independently per display (12 FPS by default), while LibVNCServer defers/coalesces actual framebuffer sends globally per client across the one composite desktop using `ceil(1000 / FPS)` milliseconds (84 ms by default). Input processing and pointer defer behavior remain unchanged. Inspect logs for at most one readiness timeout and one recovery per affected client.

Measure separately:

- update FPS;
- input-to-frame latency (average, p50, p95);
- wire bitrate;
- compressed bytes per update;
- changed area and rectangle count;
- active and idle CPU;
- RSS;
- subjective mobile input quality.

## TCC note

An ad-hoc signature can change after rebuilding, invalidating Accessibility or Screen Recording approval. Run tests from the same stable signed path when possible. If a permission is stale, use System Settings or scoped `tccutil reset`—never edit the TCC database directly.
