# macVNC — Architecture

A menu-bar macOS VNC **server**: it captures the local display(s) with
ScreenCaptureKit, composites them into one framebuffer, and serves them over
RFB via LibVNCServer. Written in C + Objective-C with **Manual Reference
Counting** (no ARC).

## Design in one sentence

Keep all non-trivial logic in small, dependency-free, unit-tested **pure C
modules**, and keep the Objective-C layer as thin glue to macOS frameworks
(AppKit, ScreenCaptureKit, IOKit, Security) and to LibVNCServer.

## Layers

```
                 ┌──────────────────────────────────────────────┐
   UI / glue     │ main.m → AppDelegate (status bar, lifecycle)  │
   (Obj-C)       │   MacVNCPreferences · MacVNCPermissionsPanel  │
                 │   MacVNCStartupConfig (defaults+env → config) │
                 │   MacVNCRelauncher · MacVNCLoginItem          │
                 │   MacVNCPassword · MacVNCDefaultsKeys         │
                 └───────────────┬──────────────────────────────┘
                                 │ MacVNCServerConfig (by value)
                                 │ macVNCCaptureAllowed (policy in)
                 ┌───────────────▼──────────────────────────────┐
   Server core   │ mac.m: ScreenInit, client lifecycle,          │
   (C / Obj-C)   │        start/stop, listener teardown          │
                 │   MacVNCCaptureSession (owns ScreenCaptureKit) │
                 │   MacVNCCompositor (pixels → canvas, locking) │
                 │   MacVNCCaptureSupervisor (watchdog/rearm)   │
                 │   MacVNCInput (kbd/ptr)  MacVNCPowerMgmt      │
                 │   MacVNCDisplayWake      ScreenCapturer (SCK) │
                 │   MacVNCCurtainWindow (black locally only)    │
                 │   MacVNCCurtainInput (local keys and clicks)  │
                 │   MacVNCCurtainController (when, and only when)│
                 └───────────────┬──────────────────────────────┘
                                 │ function-pointer / block seams
                 ┌───────────────▼──────────────────────────────┐
   Pure logic    │ DisplayLayout · DisplaySelection              │
                 │ MacVNCLayoutRegistry                         │
   (C, tested)   │ CompositeFramebuffer · MacVNCStatusText       │
                 │ MacVNCPermissionUI · MacVNCStartFailure       │
                 │ MacVNCAllowlistPlan                           │
                 │ NetworkAccess · NetworkCIDR · NetworkInventory │
                 │ NetworkPolicyResolver · FirstFrameBudget       │
                 │ FrameMailbox · PointerState                    │
                 │ KeyboardModifierState · CaptureRate · RFBKeySym│
                 │ MacVNCCurtainPolicy                            │
                 └───────────────────────────────────────────────┘
```

The core holds no permission policy: it asks through `macVNCCaptureAllowed`
(NULL = unrestricted). Reading TCC in the core would put the decision that can
raise macOS's own screen-recording dialog inside the file that starts the
server, and would make the "no permission, no capture" rule untestable.

## Module responsibilities

Pure logic, each with a unit test wired into `ctest` (`.c` for C modules,
`.m` for the Objective-C ones — `MacVNCStatusText`, `MacVNCPermissionUI`,
`MacVNCStartFailure`, which are Foundation-only and free of AppKit):
- **DisplayLayout** — build a non-overlapping composite layout; map a
  framebuffer point back to a global display coordinate; compare two layouts
  The canvas is the desk at the highest scale present: origins are scaled by
  that factor, each display keeps its own size. What "its own size" means is
  the CALLER's choice - points (the picture the point grid always gave) or the
  mode's backing pixels (four times the pixels for a 2x panel, and so four
  times every full frame). See MacVNCServerConfig.captureBackingPixels. A mixed-DPI
  desk therefore leaves black gaps around its coarser displays - the price of
  an arrangement that still matches the system's, and of capturing a Retina
  panel at the resolution it actually has (it used to be described, and so
  streamed, at its POINT size - three quarters of its pixels never left the
  machine). A uniform desk has no gap and lays out exactly as before.
  POSITIONALLY (`macVNCDisplayLayoutsEqual`) so a re-arm can tell "the same
  desk" from "the desk changed shape" - a reorder counts as a change, because
  two real callers read a layout by array index and a reorder that looked like
  "no change" would misattribute their per-index state across displays.
- **DisplaySelection** — which attached displays a run captures (all / primary /
  one index); order is preserved because the composite layout depends on it.
- **MacVNCLayoutRegistry** — owns the published desk layout (double-buffered,
  swap-by-pointer so the capture hot path never locks), the capture-session
  generation counter (monotonic for the process, never reset, so a stale
  frame from a retired session can never collide with the current one), and
  the pinned-display identity a `displayNumber >= 0` selection resolves to
  once per server run. Extracted from mac.m
  (.pi/plans/core-decomposition.md, step 7) as a pure move: the four globals
  it owns used to live directly in the server core with the same semantics.
  Set-once enforcement for the pin is deliberately NOT here - the registry's
  own `PinDisplay` is last-write-wins, and mac.m's `applySelectionAndBuildLayout`
  is what refuses to call it a second time in a run - see the header for why
  that split stays where it is. The pin is `_Atomic` (step 10/H2) even though
  this module never contends on it itself: the only cross-thread access is
  `macVNCPinnedDisplayIDForTesting()` reading it from a test's own thread
  while the capture control path writes it, and before this fix that safety
  depended on an incidental happens-before edge through a completely
  different counter (a rearm/rebuild count) a future refactor could silently
  move - the atomic makes the ordering guarantee explicit instead of
  accidental. The session generation counter is independent of a layout
  publish, not a proxy for it: a same-shape re-arm bumps the generation
  without publishing a new layout at all (it rebuilds onto the layout already
  published), so identifying a frame's session by which layout copy it used
  would not work - the generation counter is what actually does that job.
- **CompositeFramebuffer** — tile-diff copy of one BGRA display into the shared
  canvas; reports dirty rects through an injected callback.
- **NetworkAccess / NetworkCIDR / NetworkInventory** — IPv4/CIDR parsing,
  allowlist matching, interface enumeration.
- **NetworkPolicyResolver** — pure decision `defaults/env → {bind, allowlist,
  access mode}`; fail-closed by default.
- **FirstFrameBudget** — ONE deadline for "every display has produced its first
  frame", shared across displays so a two-monitor Mac does not double a client's
  wait, plus `macVNCMonotonicNow()`, the shared sleep-INCLUSIVE clock (curtain
  mode, power management, the keep-warm timer, the event tap) and
  `macVNCUptimeNow()`, a second, sleep-EXCLUSIVE clock added for one consumer
  only - CaptureLiveness's silence measurement, which must not count a system
  sleep as stream death (measured: `CLOCK_MONOTONIC` advances during sleep on
  this deployment target, `CLOCK_UPTIME_RAW` does not). Two clocks, not one
  redefined, because everything else already depends on the first one's
  existing, sleep-inclusive meaning. `mac.m`'s
  `INITIAL_READINESS_TIMEOUT_NANOSECONDS` (8s) is why viewers never show their
  "no data yet" checkerboard placeholder - `AUTH_OK` is held back until real
  pixels exist for every display. It grew from the original 3s (chosen when
  captures were always warm) because measured cold starts on this machine are
  1.3-2.1s for two displays, and that margin disappeared once power
  assertions became session-scoped - the panel may now be asleep and
  ScreenCaptureKit has to wake it first. A CEILING, not a delay: the wait
  returns the moment every display has delivered, so a warm reconnect still
  costs 0.00s.
- **FrameMailbox** — thread-safe single-slot latest-frame handoff with
  injected release/activity callbacks.
- **PointerState / KeyboardModifierState** — input resolution state machines.
- **CaptureRate** — validate FPS, derive the frame interval.
- **MacVNCStatusText** — status-bar strings from observed state (a stopped
  server reports no clients whatever the counter holds).
- **MacVNCPermissionUI** — chips, hint, button title, and the
  `shouldStartServer` / `shouldShowPanel` decisions, from one snapshot.
- **MacVNCAllowlistPlan** — turns a Preferences selection into the allowlist
  that gets saved: interface preset plus manual entries, de-duplicated in order,
  with a verdict of OK / admits-nobody / admits-everyone. Allow-all is detected
  by PREFIX (any `/0`), never by matching the literal `0.0.0.0/0`.
- **MacVNCStartFailure** — what to say when the server does not come up.
  Silence on a real failure and a port-collision alert stacked over the
  permission panel are both wrong; the decision is pure and tested.
  `macVNCShouldActOnCaptureFailure` separates two questions a single
  server-generation parameter used to answer at once: is the reporting run
  still live (staleness), and has THIS capture attempt's failure already been
  acted on (the dedup latch, keyed on a caller-supplied `occurrence` - mac.m
  passes the capture-session generation). Collapsing them into one value was
  correct while a server run could only ever raise one capture failure; once
  the capture-liveness watchdog could raise several distinct ones per run, the
  same value silently swallowed every failure after the first.
- **MacVNCLogSink** (`.c` half) — when to rotate the log file, given its
  current size and the length of the line about to be written. Pure so it
  cannot repeat the failure it exists to end: macVNC's stderr is `/dev/null`
  under Finder, so a rfbLog line that never reaches a file never reaches
  anyone.

Objective-C glue:
- **AppDelegate** — status-bar UI, timers, server start/stop, permission flow;
  installs the capture-permission policy into the core; the first thing it
  does on launch is `macVNCLogSinkInstall()`, before anything else can call
  `rfbLog`.
- **MacVNCLogSink** (`.m` half) — opens `~/Library/Logs/macVNC/macvnc.log`,
  installs itself as LibVNCServer's `rfbLog`/`rfbErr`, and serialises every
  call (client threads, capture callbacks, `gCaptureStopQueue`, main thread)
  behind one mutex. Also writes stderr, unconditionally and first, so running
  the binary from a terminal keeps working exactly as documented in the
  README. Never uninstalled — see the header for why an explicit teardown
  would reintroduce a shutdown-time race for the very mutex it exists to
  avoid.
- **MacVNCCompositor** — composites raw BGRA pixels into the shared canvas
  (`macVNCCompositorSubmitFrame(geometry, pixels, stride, hint)`); OWNS the screen
  pointer (`macVNCCompositorSetScreen`) — detach takes the compositor lock, so
  returning from it means no in-flight composite can reach the screen.
  Taking pixels rather than a `CMSampleBuffer` is what makes the hot path
  unit-testable without a live capture stream — see `tests/test_compositor_submit.m`.
  Takes every client's `sendMutex` with `trylock` only: LibVNCServer holds it
  for the whole encode-and-write, so waiting would let one stalled viewer
  freeze the screen for all clients. A refused frame must be re-submitted, not
  dropped.
- **CaptureRate** — parses and validates the capture rate, derives the framebuffer
  defer window from it (`macVNCFramebufferDeferMilliseconds`, a fixed 10 ms
  coalescing window rather than the frame interval it used to be), and owns the
  rate ladder the settings UI offers. The ladder lives here, not in the UI, so
  a test can assert the SHIPPED default is on it - otherwise changing the
  default would silently downgrade the popup to "Custom - N fps".
- **MacVNCEncryptionPolicy** — decides whether an unencrypted viewer is admitted
  (`macVNCEncryptionAdmits`). Pure, so "who is let in" is tested without a
  socket. It exists because the ORDER of security types cannot be controlled:
  LibVNCServer inserts each handler at the head of its list and sends the list
  from the head (`auth.c:58-69`, `:224`), and registers its own VncAuth handler
  lazily on the FIRST connection - after ours - so plain is always offered
  first and every viewer takes it. Refusing is the only reliable lever.
  Enforced in `macVNCPasswordCheck`, the first moment the answer is known:
  `cl->sslctx` is non-NULL only once the VeNCrypt handshake has completed.
  The refusal is indistinguishable from a wrong password on the wire, and
  explicit in the log.
- **`macVNCTLSHandleVeNCrypt`'s subtype greeting is fixed-width by the spec**
  (TigerVNC `SSecurityVeNCrypt`, QEMU `vnc-auth-vencrypt`), not by our choice:
  `U8` version ack, `U8` subtype count, then `U32` per subtype - the count and
  the final subtype ack are both a single byte, never `U32`. This module used
  to send the count as a `U32` and the ack as a `U32`; a real viewer read
  those four bytes as "ack 0, zero subtypes" and gave up with "The server
  reported no VeNCrypt sub-types". It went unnoticed because the only client
  that ever tested it was a script written against this code rather than
  against the specification.
- **MacVNCImageProfile** — maps a stored setting name (`viewer`, `lossless`, or
  a level `0`-`7`) to encoder levels (`macVNCParseImageProfile`). Pure, and the
  ladder is measured rather than chosen: levels 8 and 9 are refused because both
  cost MORE bytes than lossless while being worse than lossless, and the
  compression level is fixed because levels 1-9 are byte-identical. On a
  rejected name the output is left untouched, so callers pre-load the default
  instead of restating it in every branch.
- **MacVNCCurtainPolicy** — the way BACK from curtain mode: whether what the
  person standing at the Mac typed lifts the curtain
  (`macVNCCurtainPolicyFeed`). Pure, because the caller is a `CGEventTapCallBack`
  behind a black screen: the module never sleeps, never allocates and never
  reads a clock — the caller passes the monotonic timestamp in, and the throttle
  after a wrong attempt is a CAPPED deadline it compares against, since a
  blocking callback makes WindowServer disable the tap and an uncapped backoff
  is indistinguishable from a lockout. It compares only the 8 effective bytes
  VNC's DES auth keys itself from (`MACVNC_CURTAIN_SECRET_EFFECTIVE_BYTES`,
  mirroring `MACVNC_VNC_PASSWORD_EFFECTIVE_MAX`), constant-time and with no
  early exit; a full-string comparison would refuse a password the server
  itself accepts. Its input is already-translated UTF-16 units, as
  `CGEventKeyboardGetUnicodeString` produces them, buffered as UTF-8 BYTES so
  the comparison agrees with the server on non-ASCII secrets. It refuses to arm
  without a usable secret (`macVNCCurtainPolicyArm`) — deliberately breaking the
  parser modules' leave-the-output-untouched rule, because here "untouched"
  would mean a curtain still armed with a password the owner just cleared. The
  typing buffer is fixed and cleared on every outcome, and
  `macVNCCurtainPolicySecretChanged` is the seam for "any change to the secret
  lifts the curtain".
- **MacVNCSweepSchedule** — decides when a display must be composited in full
  regardless of the dirty hint (`macVNCSweepScheduleDueAt`). Pure, so the
  safety net under the hint is tested directly: first frame always sweeps, the
  deadline is inclusive, a display that went quiet owes ONE sweep rather than
  a burst, and a missing schedule fails safe by sweeping.
- **MacVNCCaptureSession** — owns ScreenCaptureKit. Builds one stream per
  display from a `MacVNCDisplayLayout`, unwraps each `CMSampleBuffer` to plain
  BGRA pixels, reads the frame's dirty-rectangle metadata into a
  `MacVNCDirtyHint`, classifies `SCStreamError` into "permission denial or not",
  and shares ONE first-frame budget across displays so a two-monitor Mac does
  not make the client wait twice as long. Because it holds the framework,
  `mac.m` no longer includes ScreenCaptureKit at all.
  It also owns the curtain's capture half
  (`macVNCCaptureSessionSetSelfExcluded`): every stream's filter is rebuilt to
  exclude THIS APPLICATION and swapped onto the RUNNING stream with
  `-updateContentFilter:completionHandler:`. Excluding by application rather
  than by window is what makes the exclusion survive window recreation, so
  display hot-plug is a pure window-creation problem — but it is NOT
  order-independent, as this document claimed until a live run said otherwise:
  naming ourselves needs an `SCRunningApplication`, and a discovery lists only
  the owners of shareable WINDOWS, so the caller must already have a window on
  screen when it asks. A session with no live stream reports FAILURE, because
  "nothing to exclude" must not read as "the curtain may go up".
  WHICH application the filter names is resolved by `ScreenCapturer`, and that
  resolution is the one thing 43 green test targets did not cover: see below.
- **MacVNCCurtainWindow** — the curtain's screen half: one borderless black
  window per `NSScreen` at `NSScreenSaverWindowLevel` (joining all Spaces, and
  auxiliary to full-screen apps, because the level alone covers neither),
  ordered in with `orderFrontRegardless` so the LSUIElement app never activates
  or takes focus. Three rules are load-bearing. (1) The window is `setOpaque:NO`
  with `MACVNC_CURTAIN_ALPHA` = 0.999: an opaque occluder would make every
  window under it report `NSWindowOcclusionState` "not visible", well-behaved
  apps would stop drawing, and the REMOTE viewer would get a frozen desktop
  that a "not black" acceptance test still passes. 0.999 is a luminance
  criterion, not a taste: `(1 - alpha) * 255 = 0.255` of one 8-bit level, which
  quantises to 0 even over pure white — stated for 8-BIT output, since the same
  arithmetic yields level 1 of 1023 on a 10-bit panel (the header says so, and
  the on-device luminance check is what would justify changing the value). (2)
  The raise ARMS before it asks: the windows are ordered in at
  `MACVNC_CURTAIN_ARMING_ALPHA` = 1/255 FIRST, because ScreenCaptureKit lists
  an application only while it owns a window and this LSUIElement app owns none
  — a live run with 797 delivered frames proved the previous "filter first"
  order impossible, not merely slow. 1/255 is the mirrored luminance criterion:
  non-zero, since a window at alpha 0 is a plausible thing for a window server
  not to composite at all, and at most ONE 8-bit level of dimming over pure
  white, since at that instant the exclusion is not yet in place and whatever
  the armed window costs, it costs the REMOTE viewer too. The mapping from the
  two states to the two alphas is a published pure function
  (`macVNCCurtainOccluderAlpha`) so it is checkable without a window server.
  (3) Raise and lift are MIRRORED orders — arm the windows, swap the filter,
  then make them opaque; order them out and drop them back to the armed alpha,
  then restore the filter (ordering out is what gives the local user their
  screen back, so it goes first, and the alpha follows so the next raise arms
  from a known state) — and a swap that never answers is a FAILURE, bounded by
  `MACVNC_CURTAIN_FILTER_SWAP_TIMEOUT_NANOSECONDS`, after which the windows are
  ordered out WHILE STILL INVISIBLE and the exclusion is taken back, so a
  refused raise leaked nothing to either party. (4) A RAISE THAT COVERS NOTHING
  IS A FAILED RAISE, and only a MEASUREMENT can tell the difference: everything
  above the occluder seam is bookkeeping, and bookkeeping is never wrong about
  itself — with no screen attached, or with every window creation refused,
  `-setCovering:` and `-setVisible:` iterate an empty set, succeed at nothing,
  and the state machine still arrives at Up. A live differential measurement
  caught exactly that: with the curtain "up", a second server that does NOT
  exclude this application sampled the same framebuffer region as the curtained
  one and got an identical non-black picture, while the app logged no failure at
  all. So the last step of a raise is `-auditCoverageForPhase:`, which asks
  AppKit AND the window server (`CGWindowListCopyWindowInfo`, reading no window
  NAME, so it can raise no TCC prompt) what is on the glass — frame against
  screen frame, alpha, ordered-in, active Space, level, opacity, occlusion
  state, window number, and the compositor's own alpha and bounds — logs one
  line per screen, and fails the raise through the same fail-safe path as a
  failed swap when the numbers disagree: a curtain that does not cover must not
  report success while local input is already suppressed. It found the cause on
  its first live run — `alpha=0.99900 | window server alpha=0.00392`, the
  arming alpha — which is rule (5). (5) A WINDOW CHANGE IS NOT MADE UNTIL THE
  WINDOW SERVER HAS IT: `-[NSWindow setAlphaValue:]` records the value on the
  object and leaves the compositor half to the implicit CoreAnimation
  transaction, which commits at the END of a run-loop pass — and a raise arms,
  swaps, covers and measures inside ONE pass. Measured, not deduced: after
  `-setAlphaValue:0.999` the window server still composited 0.00392; after
  `-displayIfNeeded` it still did (drawing pixels is not the same as changing a
  window's compositing alpha); after `[CATransaction flush]` it had 0.99900,
  as it did after a run-loop turn — identically inside a main-QUEUE block,
  which is how a raise resolves, so "it runs off the main thread" was NOT the
  cause. The AppKit occluder set therefore commits
  (`macVNCCurtainCommitWindowChanges`, `[CATransaction flush]`) before
  returning from ANY change it makes — the covering alpha, a new window's armed
  alpha before it can be ordered in at the default 1.0, a re-fit, ordering in
  and ordering out — so every route commits by construction rather than by each
  caller remembering to. The commit is an injectable seam
  (`macVNCCurtainSetWindowCommit`), because otherwise that rule could only be
  tested by putting a black window on somebody's screen. Partial coverage counts as failure: one
  display curtained and one showing the remote party's work is the thing the
  feature exists to prevent. The lift audits again, so the raised interval is
  bracketed by two timestamped measurements instead of one claim. The window
  set, the ordering and
  the timeout sit above injected seams (occluders, exclusion, scheduler), so
  `tests/test_curtain_window.m` exercises hot-plug (including hot-plug WHILE
  armed, which must stay armed), both orders, the timeout, each way of covering
  nothing (no screen, a refused window, a partially covered desk, and windows
  that are ordered in but measured not covering)
  and the late-answer race with no display attached, plus the rule that a
  curtain which is DOWN answers `NSApplicationDidChangeScreenParameters` with
  nothing at all — a resolution change or a display sleep must not quietly
  allocate a window per screen for a curtain nobody raised.
  `tests/test_capture_exclusion.m` covers the other side of the seam: one
  answer per request, on the main thread, surviving a session rebuilt from
  another thread. A curtain dropped mid-transition still ANSWERS its pending
  completion, and one deallocated while Up hides its windows AND gives the
  stream back — hiding only the windows would leave the remote viewer without
  this application forever, with nobody left to ask for it back.
- **MacVNCCurtainController** — the one place that answers "should the curtain
  be up", above five injected seams (the curtain, the input suppression the tap
  will provide, the capture health, the secret and the clock), so every raise
  and lift transition is a unit test with no device, no tap, no window and no
  real time. Four rules carry the design. (1) The raise is EDGE-triggered, on
  the transition to a first authenticated client and on nothing else: a
  level-triggered raise would make the escape hatch a no-op — lift,
  re-evaluate, re-raise — so every other input can only LIFT. (2) A local lift
  LATCHES the rest of the app run down; latching only until the next connection
  would let whoever holds the VNC password re-blind the local user by
  reconnecting in a loop. (3) A live stream plus an authenticated client is a
  CONTINUOUSLY enforced invariant, not a raise-time precondition: it is
  re-checked on every event and on a heartbeat
  (`MACVNC_CURTAIN_HEARTBEAT_NANOSECONDS`), which is also what catches the two
  failures nobody reports — a stream that died after the raise, and a session
  rebuilt by a server stop/start, whose new streams carry the default filter
  again and no longer exclude us (`macVNCCaptureSessionSelfExcluded`). A beat
  that arrives more than `MACVNC_CURTAIN_HEARTBEAT_STALL_NANOSECONDS` late means
  time nobody observed (suspension, sleep, a stalled main queue) and lifts,
  because input fails open by itself while the SCREEN does not. (4) Without
  input suppression there is no curtain: a controller with no tap seam, or a
  tap that reports it cannot be armed, refuses to raise rather than producing a
  black screen with a live keyboard. It also refuses without a usable password
  (`macVNCCurtainPolicyArm`) and lifts when the secret changes in the 8 bytes
  the server can actually see (`macVNCCurtainPolicySecretChanged`). Raised
  state is never persisted and nothing raises at launch. **AppDelegate**
  constructs it at launch and feeds it: the preference (`MacVNCKeyCurtain`,
  off by default), the server's running state, the authenticated client count,
  the capture-failure report, and the local session's usability. The CURTAIN is
  passed in rather than built by the factory, because its window set is also
  the tap's focus seam and there must be exactly one of it.
- **MacVNCCurtainInput** — the curtain's input half: the event tap that
  swallows what the person standing at the Mac types and clicks, and the only
  path back in (it feeds **MacVNCCurtainPolicy** and reports the unlock). Six
  rules carry it. (1) THREE preconditions, not one: Accessibility trust
  (checked with the prompt SUPPRESSED — no code path here may raise a macOS
  dialog), a non-NULL `CGEventTapCreate`, AND the keyboard bits still present
  in the EFFECTIVE mask, read back with `CGGetEventTapList`
  (`macVNCCurtainInputMaskKeepsKeyboard`). The third is not a re-check of the
  first: without trust the keyboard bits are silently cleared while the tap is
  still created, which would give a black screen with a fully live keyboard
  typing into invisible applications — so any of the three failing means
  `-beginSuppressingInput` answers NO and the curtain stays down. (2) Our own
  injection passes through UNMODIFIED: `CGEventPost` delivers to taps at the
  same location, so the remote viewer's own input arrives here. It is
  recognised by `MACVNC_CURTAIN_INPUT_EVENT_MAGIC`, set on the server's private
  event source in **MacVNCInput**, plus the posting process id for the one
  legacy path (`CGPostMouseEvent`) that has no source to tag
  (`macVNCCurtainInputEventIsSelfInjected`). (3) The tap runs on ITS OWN thread
  and run loop, and is torn down there (disable, invalidate, release) —
  cross-thread invalidation is a use-after-free, and a wedge on the main thread
  would take the callback and the AppKit path down together. (4) The callback
  cannot block: no shared lock, no I/O, no sleep, no keystroke logging; the
  unlock policy has exactly ONE owner (the tap thread), so keys arriving
  through the window are carried onto it rather than locked against. (5) FOCUS:
  the curtain window is NOT key while the tap is healthy — the tap is the only
  path to the policy and a key window would collect the REMOTE party's
  keystrokes — and becomes key ONLY while the tap path is known unavailable
  (secure input on, or a tap that could not be re-enabled), where its `keyDown:`
  applies the same self-injection tag. Secure input is polled ON THE TAP'S OWN
  THREAD (`IsSecureEventInputEnabled` is not thread safe), corroborated by
  "keys stopped while the pointer kept moving"
  (`macVNCCurtainInputSecureInputSuspected`), and the focus hand-over LATCHES
  for the rest of the suppression session — taking focus is an app activation,
  which deactivates the secure-input owner, so following the next reading back
  down would flap at 10 Hz with the local user's password split across two
  applications. (6) The watchdog measures LATENCY, NOT SILENCE
  (`macVNCCurtainInputWatchdogEvaluate`) — with one deliberate exception. An
  idle user produces no EVENTS, so "no callbacks for N seconds" would fire in
  the feature's normal state; a callback is therefore judged only by how long
  it has been in flight, and the main-thread heartbeat by how long it has gone
  unacknowledged. THE POLL IS THE EXCEPTION: it is timer-driven, so nobody has
  to act for it to run, and its silence IS a fault — it is the only detector of
  a tap that went deaf without saying so (a disabled tap never delivers the
  disable notification, which is itself an event) and it shares the run loop
  with the callback, so without that clause a wedged tap thread reads as
  healthy while the screen is black and the keyboard live. Unobserved time is
  not a wedge: `CLOCK_MONOTONIC` advances while a frozen process sleeps, so the
  watchdog measures its OWN observation gap first and re-baselines rather than
  killing a healthy server on lid-open. Its action, when something really is
  stuck, is `abort()`, because process death is the only thing that restores
  the SCREEN from outside a wedged main thread. All six rules are decided ABOVE
  the `MacVNCCurtainInputTap` seam and exercised by
  `tests/test_curtain_input.m` with real `CGEvent`s and no tap at all; the tap
  itself, the thread, the watchdog's abort and the AppKit key window need a
  device and live in **MacVNCCurtainEventTap**. **AppDelegate** constructs it as the controller's suppression seam,
  with the controller as its observer through a one-way bridge (the controller
  retains the input, so a direct back-reference would be a cycle). That
  observer is load-bearing rather than decorative: the focus hand-over on
  secure input latches, and it is safe only because the controller LIFTS
  synchronously inside the same main-queue block, ending suppression and giving
  the focus back. An observer that kept the curtain up would leave the curtain
  window key, where `-keyDown:` drops self-injected events - the REMOTE
  viewer's keyboard would die while their mouse kept working.
  `tests/test_curtain_controller.m` exercises that composition with the real
  input module above a fake tap.
- **MacVNCCurtainEventTap** — the device half of **MacVNCCurtainInput**, and
  the only part of curtain mode a test cannot reach: `CGEventTapCreate`, the
  tap's own thread and run loop, the poll timer, the teardown order, the
  watchdog thread and its `abort()`. It is a separate file precisely because
  **MacVNCCurtainInput**'s own header lists six things that are ARGUED rather
  than tested — the monotone refusal latch, publishing setup success only while
  nobody has given up on it, the handler retained for BOTH threads and released
  only when both joins succeed, the semaphore lifetimes on every timeout
  branch, the watchdog's start handshake, and the resume grace window — and
  every one of them lives here, so the untested surface is a file rather than
  the bottom half of one. A watchdog whose start handshake times out leaves
  `_watchdogRunning` set (so the bounded join really runs instead of reporting
  a thread nobody joined as gone) AND latches `_refuseForever` (so no later
  arming can be satisfied by that thread), which is the same discipline the tap
  half already applies to a join that timed out. The production wiring
  (`+inputWithDefaultSeamsFocus:`) is implemented here too, so linking the
  device is what pulls it in: the three curtain test targets compile
  `MacVNCCurtainInput.m` and no tap at all.

### The dirty hint is an optimisation, never the source of truth

Comparing all 29.5 MB of a captured frame against the canvas was the most
expensive thing the server did per frame (measured: 44 ms average, 536 ms worst,
29% CPU while streaming). ScreenCaptureKit already reports which rectangles it
repainted, so that metadata now bounds the comparison — 3 ms average, 5% CPU.

Being wrong about a hint means a region of the client's screen stays stale, so
the hint is treated as untrusted input at four levels:

The entry point is `macVNCCompositeDisplayFrameHinted`; passing no hint falls
back to `macVNCCompositeDisplayFrame`, the full sweep.

1. **Every hinted tile is still compared** before being copied, so an
   over-reporting hint costs a scan and nothing else, and a rectangle whose
   pixels did not actually change produces no client traffic.
2. **Rectangles are clamped into the frame and aligned down to the tile grid.**
   `compositeTileRange` asserts the band it receives is in range, so deleting a
   clamp fails the tests instead of forming pointers outside the buffers.
3. **Anything unexpected means "sweep everything"**, never "nothing changed":
   missing or malformed metadata, or more than `MACVNC_MAX_HINT_RECTS` (32)
   rectangles, all yield `count == 0`, which the compositor treats as a full
   sweep.
4. **Every display is swept in full every 5 seconds regardless.** If a hint
   ever under-reports, the next sweep repairs the region rather than leaving a
   permanent hole. That schedule is `MacVNCSweepSchedule`, a pure module rather
   than a timestamp inside the capture callback: it is the rule that makes
   trusting a hint safe, so it is worth being able to test it without a live
   capture stream.

Verified empirically, not just by construction: a temporary audit ran a FULL
sweep immediately after each hinted composite over the same pixels and counted
the tiles the hint had missed. Under window-dragging and scrolling load across
two displays — 500 hinted frames, 61 225 tiles found by the hint — the audit
found **0** missed tiles, which is also what proves the rectangles arrive in
pixels rather than points.
- **MacVNCRelauncher** — `posix_spawn` of our own executable, used when a newly
  granted permission needs a fresh process. Both permissions bind at launch.
- **MacVNCDefaultsKeys** — defaults keys *and* their registered fallbacks, so a
  new key without a default cannot slip through (an absent allowlist default
  would mean an empty allowlist, not loopback-only). `MacVNCKeyCurtain` is off
  by default, and that value is a safety decision: the curtain is raised by
  whoever connects with the VNC password, so shipping it on would let the
  remote party blind the person standing at the Mac.
- **MacVNCStartupConfig** — pure builder: `NSUserDefaults` + environment →
  `MacVNCServerConfig` (owns backing storage; unit-tested).
- **MacVNCPreferences** — the Preferences dialog (view build / policy resolve /
  persist).
- **MacVNCPermissions / MacVNCPermissionsPanel** — Screen-Recording &
  Accessibility checks and the gate panel.
- **MacVNCInput** — keyboard/pointer injection; owns the CGEventSource, keymaps
  and input mutexes; geometry is injected via `macVNCInputSetContext`. The
  event source carries `MACVNC_CURTAIN_INPUT_EVENT_MAGIC` so a raised curtain's
  tap can tell the remote viewer's input from the local user's; the one path
  that cannot be tagged (`CGPostMouseEvent`, kept because it takes a button
  MASK plus a position, so drags and double clicks need no synthesis) is
  identified by process id instead. The tag is inert without a tap, so a server
  that never raises a curtain behaves exactly as before.
- **MacVNCPowerMgmt** — two session-scoped IOPMAssertions (system sleep +
  display sleep), created by the capture reconciler when the first client
  connects and released when the last leaves; `undim` is a throttled activity
  nudge. Never touches global Energy Saver values.
- **MacVNCPowerMgmt keep-awake** — a SECOND assertion pair, held while the
  SERVER runs rather than while a viewer watches, and off unless the user asks
  for it in Preferences. It exists because macOS here was set to lock the moment
  the display turns off, and two accidents were hiding that: a leaked
  `UserIsActive` assertion in this app and an external `caffeinate` agent.
  Fixing the leak and removing the agent made both supports vanish at once, and
  every remote connection then arrived at the macOS login screen. Reconciled
  level-triggered from `updateMenuStatus`, so start, stop and a Preferences
  change all converge on one place that re-reads both facts.
- **MacVNCDisplayWake** — declares local user activity to light a sleeping or
  dimmed panel, and holds the `UserIsActive` assertion that
  `IOPMAssertionDeclareUserActivity` creates until the last viewer leaves. It is
  declared where a client is COUNTED, i.e. after authentication: doing it on
  TCP accept let anyone who could reach the port wake this Mac's screen without
  the password, and left the assertion held forever because an unauthenticated
  client never reaches the reconciler that releases it. Released paired with
  the OTHER capture assertions, not with a full server stop - holding a
  `UserIsActive` assertion with no viewer connected is a `caffeinate` by
  another name, measured on a live machine as "macVNC remote session" held for
  HOURS after the last client left, which by itself stopped the display from
  ever idle-sleeping.
- **DisplayReadiness** — whether the whole desk has woken up. The enumeration in
  `mac.m` used to wait for "at least one active display", which on a sleeping
  desk is whichever panel woke first: the server then built a 3840x2160 canvas
  for a 5550x2715 desk and the second monitor stayed invisible until a manual
  restart. `CGGetOnlineDisplayList` reports every attached display with correct
  bounds even while it is asleep (measured), so the wait now has a target
  instead of a threshold. Mirrored secondaries are dropped from that target: the
  active list excludes them, the online list does not, and identical bounds make
  the layout builder fail as overlapping.
- **CaptureLiveness** — whether a stream that is technically running is still
  delivering frames. Measured, not imagined: the desk changed shape once while
  captures were live, `SCStream` went silent with no `didStopWithError`, and
  macVNC served viewers a 42-hour-old canvas until someone restarted the app by
  hand. `mac.m`'s `compositeCapturedFrame` stamps a per-display timestamp at
  the one place a frame becomes pixels, through `MacVNCCaptureSupervisor`'s
  `NoteFrame` (step 8 below); its 1Hz watchdog on the existing capture-stop
  queue reads the freshest one (`freshestFrameStamp()` - see FIX-C below for
  why it is the maximum over the layout's displays, not the minimum this
  originally shipped as) and asks this module for a verdict: `Alive`,
  `Rearm` (stop, re-read the desk WITHOUT waking it, and either rebuild the
  SAME layout's streams or - when the re-read shows the desk itself changed
  shape, per `macVNCDisplayLayoutsEqual` - swap the canvas with
  `rfbNewFramebuffer` and rebuild onto the new one; no server restart either
  way), or `GiveUp` (report the failure through the path that already handles
  a real capture error). `swapCanvas()`'s order within that swap is
  deliberate and every step depends on the one before it: detach the
  compositor (blocks any in-flight composite from touching a buffer about to
  be freed) before publishing the new layout; publish before swapping
  `frameBufferOne`'s pointer (a reader must never see the new pointer paired
  with the old layout); swap the pointer before `rfbNewFramebuffer` (which
  reads `frameBufferOne` to hand LibVNCServer the new buffer); restore the
  pixel format and already-connected clients' translators to correct
  (`applyServerPixelFormat`/`refreshConnectedClientTranslators` - see "Pixel
  format survives a desk-shape swap" below) BEFORE re-attaching the
  compositor, so a connected client is never handed a frame under the format
  `rfbNewFramebuffer` just reset; re-attach only once the new screen is
  fully described; free the old buffer only once nothing can still be
  reading or writing it. No client, or captures not running, is always
  `Alive` - the design this replaces would have re-armed a display that idled
  itself to sleep with nobody watching.
  The published layout itself is double-buffered (`mac.m`, two fixed slots plus
  an atomic pointer): the first version of the shape-changed swap published a
  new layout with an in-place struct copy, which raced `compositeCapturedFrame`'s
  unsynchronised read of that same global (a stuck old-generation callback can
  still be reading it - see `MacVNCCaptureSession.h` on why StopAndWait's wait
  is bounded rather than infinite). The swap is now a single atomic pointer
  store into whichever slot is not currently published, and every reader loads
  the pointer exactly once per call so it sees one self-consistent publish.
  A frame no longer identifies ITS OWN display by comparing pointer addresses
  into those two slots either: that recovered the right index for a callback
  stuck across exactly one re-arm, and the wrong one two re-arms later, when
  the same slot is reused and the address match fires again against content
  that belongs to a different session entirely. `MacVNCCaptureFrameOrigin`
  (`MacVNCCaptureSession.h`) carries a `generation` instead - a counter `mac.m`
  bumps once per `macVNCCaptureSessionBuild` call and never reuses, checked
  against the CURRENT value before `compositeCapturedFrame` reads anything else
  - so a frame from any retired session is rejected the same way whether it is
  one re-arm stale or a hundred, and the address scan it replaced is gone.
  `rearmCaptures()` claims the NEW generation FIRST, before anything else -
  before `StopAndWait`, before the old session's streams have even begun
  tearing down: any frame the OLD session might still deliver (`StopAndWait`'s
  drain is bounded, and a stream whose work never quiesced is deliberately
  leaked rather than freed while a callback may still touch it) must find the
  generation already advanced, however early it arrives - even mid-drain,
  even before the new session exists. Claiming it any later would leave
  exactly that window open.
  Why the layout publish is its own lock-free mechanism rather than a second
  use of `compositorMutex`, which `macVNCCompositorSubmitFrame` already takes
  once per frame: that mutex is held only for the duration of one pixel copy.
  A shape-changed re-arm's `StopAndWait` is bounded but genuinely
  multi-second - it waits on ScreenCaptureKit tearing down a live stream. Layout
  publish sharing `compositorMutex` would mean every composite, on every
  display, for every connected client, blocks behind that wait - turning a
  watchdog built to stop one stalled stream from freezing a viewer into a
  mechanism that freezes every viewer for the re-arm's duration instead. The
  generation+index origin above is orthogonal to this and would be needed
  either way: it answers "which SESSION produced this frame", not "which COPY
  of the layout struct is current" - a lock around the struct does not tell a
  retired callback that it is retired.
  A whole-diff integration audit of the above then caught four more seams,
  fixed together as one follow-up:
  1. A failed `rearmCaptures()` used to leave `gLastRearmNs`/`gRearmsSinceFrame`
     untouched, so the very next 1Hz tick saw identical inputs, resolved
     `Rearm` again, failed again - forever, with `maxRearms`/`GiveUp`
     unreachable on exactly the path most likely to need them. A failed
     attempt now advances both, on top of (not instead of) the immediate
     failure report that attempt already sends.
  2. That immediate report - and every watchdog report after the first in one
     server run - used to be silently swallowed: `macVNCShouldActOnCaptureFailure`
     deduplicated by the SERVER generation, which is fine for the one failure a
     run used to be able to raise, and wrong once several distinct failures can
     happen in the same run. It now takes the staleness check (server
     generation: is this run still live) and the dedup latch (a caller-supplied
     `occurrence` - mac.m passes the capture-session generation, which changes on
     every `Build`, successful or not) as two independent parameters instead of
     one value reused for both jobs.
  3. The silence window was measured with `CLOCK_MONOTONIC`, which - measured
     directly on this deployment target - advances during system sleep by
     exactly as much as the machine slept. The first watchdog tick after any
     sleep past the 4s silence window therefore saw mostly sleep as "silence"
     and force-rebuilt a stream that was about to resume on its own. The
     watchdog's own timestamps (`gLastFrameNs`, `gCapturesStartedNs`,
     `gLastRearmNs`, the snapshot's `nowNs`) now use `macVNCUptimeNow()`
     (`FirstFrameBudget.h`, `CLOCK_UPTIME_RAW`) instead - a SEPARATE clock, not a
     redefinition of `macVNCMonotonicNow()`, because the keep-warm timer's
     deadline deliberately still needs the sleep-INCLUSIVE clock to agree with
     when its own `dispatch_source` timer actually fires, and curtain mode/power
     management/the event tap already depend on `macVNCMonotonicNow()`'s
     existing meaning.
  4. A denied or failed power assertion (`dimmingInit()`) lets a display
     idle-sleep with a client still connected, which is a legitimate reason for
     `SCStream` to go silent that the watchdog could not tell apart from the bug
     it exists to catch - burning the whole re-arm budget on a display no
     rebuild can wake. `MacVNCCaptureLivenessInput` gained `anyDisplayActive`
     (a plain, non-waking `CGGetActiveDisplayList` count); no display active is
     now its own `Alive` rule, ahead of the timing rules, so it costs nothing
     and reports nothing until a display is actually there to judge again.

  A second follow-up ("FIX-B") then closed what that audit found ADJACENT to
  the watchdog rather than inside it - the recovery paths a live re-arm feeds
  into, which the first follow-up left untouched:
  1. `reconcileCaptureState()`'s connect branch used to call only
     `macVNCCaptureSessionStart()` - a plain restart of whichever
     `ScreenCapturer` set the last successful `Build` produced, silently bound
     to whatever the desk looked like THEN. Neither a full keep-warm stop nor
     `vncServerDropCaptures()` (the recovery a capture failure's
     `KeepServing` response takes) ever calls `Build` again on its own, so a
     capture failure used to loop "GiveUp -> KeepServing -> restart the SAME
     already-dead session -> silent again -> GiveUp", forever, with no
     user-visible report after the first. A monitor added or removed while
     nobody was connected - the ordinary way the measured incident's own
     trigger happens - stayed invisible to the composite canvas the same way,
     indefinitely. `startCapturesForNewClient()` (`mac.m`) now reuses
     `rearmCaptures()`'s own same-shape/different-shape rebuild for every
     connect EXCEPT the one that immediately follows `ScreenInit`'s own
     waking resolve (`gCaptureSessionFreshAtStartup`, consumed once), off
     `captureControlMutex` and serialised on the same `gCaptureStopQueue`
     re-arm already owns exclusively - a second client arriving mid-rebuild is
     a no-op once it sees `gCapturesRunning` already true, not a second
     rebuild racing the first.
  2. A rebuild's `macVNCCaptureSessionBuild()` always installs the default,
     non-excluding filter, so curtain mode's exclusion silently dropped out
     from under every re-arm - including the common, fast, otherwise
     invisible "same shape, stream came back" case - and the curtain
     controller's own heartbeat (which may only ever LIFT, by design, with no
     debounce or grace period) took the curtain down for the rest of that
     session, logged as if the stream had actually died. The first attempt at
     this fix kept Build's reset and had `mac.m` re-request exclusion
     AFTER `Start()` instead - a fresh review measured that as **not
     actually closing the race, only narrowing it**: `Start()` constructs the
     `SCStream` asynchronously, so the post-`Start()` request routinely lost
     that race on its first try, and the whole of the PRECEDING
     `StopAndWait`/`Build` interval - documented elsewhere in this same file
     as "bounded but real seconds" - was already exposed to the heartbeat
     with no protection at all. At 1 Hz, real seconds means at least one
     heartbeat tick lands inside that window on essentially every rearm, not
     a rare tail case.
     The fix that actually closes it moves the decision INTO the rebuild
     instead of racing to correct it afterwards: `macVNCCaptureSessionBuild()`
     takes a `desiredExcluded` parameter (`mac.m` passes whatever
     `macVNCCaptureSessionSelfExcluded()` read a moment before the rebuild),
     and when true, publishes `macVNCCaptureSessionSelfExcluded() == true`
     from the moment `Build` RETURNS - before any `SCStream` exists, before
     `Start()` has even been called. `macVNCCaptureSessionStart()` then drives
     the same bounded, best-effort retry the first attempt had, but now
     entirely inside `MacVNCCaptureSession.m`: a failed attempt's `false`
     write is immediately re-asserted back to `true` (for the same session
     generation) within the SAME main-queue callback that wrote it, before
     control ever returns to the run loop - and because the curtain
     heartbeat is itself only ever scheduled onto that same main queue, no
     other block can observe the value in between the two writes. Only once
     every retry is exhausted does the `false` reading stand, which is the
     one case a lift is actually owed. The curtain controller and its
     heartbeat are untouched: the fix removes the false reading at its
     source rather than teaching the reader to tolerate it, which is also why
     it needed no debounce added on the controller's side.
     Pinned directly in `tests/test_capture_exclusion.m`:
     `testDesiredExclusionSurvivesARebuildImmediately` (true from the instant
     `Build` returns, no stream, no `Start()`) and
     `testDesiredExclusionEventuallyLapsesIfNeverConfirmed` (a rebuild that
     can never actually confirm still lapses to `false`, only after its
     retries are exhausted, never on the first failed attempt).
  3. `displayNumber >= 0` selects by POSITION in whatever CoreGraphics just
     enumerated, so a desk event that reorders the enumeration can make a live
     re-arm silently redirect a PINNED selection to a DIFFERENT physical
     monitor - a bug the original display-reconfiguration plan named and
     deferred as startup-only, now reachable live and unattended. Detected
     only after the fact at this point (`logIfPinnedSelectionChangedDisplay()`,
     logging previous id vs. resolved id rather than leaving it inside the
     generic "desk shape changed" line); fixed at the source, and this
     detector removed as no longer reachable, by FIX-E below.
  4. With repeated failures now individually counted (item 1 above plus the
     first follow-up's occurrence-based dedup), calling
     `reportCaptureFailure()` - the one function that can turn into an
     `NSAlert`, or a `KeepServing`/`StopServer` decision, in `AppDelegate` -
     from every failed attempt would mean up to `maxRearms` distinct
     user-visible events inside one ~30s budget, for a condition that is,
     until the LAST attempt, still recoverable. Shipped instead: an
     intermediate failed attempt is a LOG event only (`rfbErr`, naming the
     attempt number out of `maxRearms`); `reportCaptureFailure()` is called
     ONLY from `GiveUp`, the one point this mechanism actually owes the user
     an answer. The bookkeeping (`gRearmsSinceFrame`, `gLastRearmNs`) still
     advances on every failed attempt regardless of who is watching the log,
     so `GiveUp` remains reachable on the same budget either way - and
     `GiveUp`'s call still flows through the pre-existing
     `macVNCResolveCaptureFailure()` decision unchanged, so "no displays
     attached -> stop the server" is exactly as it was before this diff.
     (`docs/TESTING.md`'s `capture_liveness_rearm_failure` target is the
     integration proof that the count `GiveUp` depends on actually advances
     on failure, not just on success.)

  A third follow-up ("FIX-C") corrected the plan's own founding assumption,
  disproved by the FIRST live production run of everything above: "a still
  screen is not silence: ScreenCaptureKit keeps delivering frames at the
  configured rate whether or not pixels changed" is false for an IDLE
  display. Measured on 2026-09-12: a two-display desk where the user worked
  on only one panel produced nine re-arms in about two minutes on the idle
  panel's stale stamp alone, tearing down and rebuilding BOTH displays'
  capture every ~10s, while the active display's viewer received a real,
  working session throughout (3144 ZRLE events, 1547 FramebufferUpdate
  requests, in that same window). The watchdog's per-display frame stamps
  were sound; `oldestFrameStamp()` - the MINIMUM stamp over the layout - was
  not: it made ANY idle display look like a dead stream, forever. Renamed to
  `freshestFrameStamp()` and changed to the MAXIMUM: silence now means NO
  display in the layout is producing frames, which is what the mechanism was
  actually meant to catch (a stream that stopped, not a display with nothing
  new to draw). This deliberately gives up "one of several displays died
  while the rest keep working" as a DIFFERENT, narrower failure the watchdog
  no longer detects on its own - catching that would need a separate, more
  conservative mechanism (a much longer per-display threshold, re-arming only
  the affected display) and is left undone on purpose, noted in
  `.pi/plans/capture-liveness.md` rather than silently dropped.
  `compositeCapturedFrame`'s per-frame reset of `gRearmsSinceFrame` (unchanged
  by this fix) turned out to need no separate correction: it and silence now
  share the exact same trigger - a frame from ANY display - so a tick that
  resets the counter is, by construction, a tick where the very next silence
  check already reports `Alive` before the counter is even read. `GiveUp`
  remains reachable specifically because reaching it requires the one
  condition (no display, ever) under which that reset never fires at all.
  Before the MIN-to-MAX fix, this same unconditional reset was the OTHER half
  of the measured bug: silence was judged by the OLDEST (idle display's)
  stamp while the reset fired on the NEWEST (working display's) frame, so the
  two disagreed - the working display's frames kept clearing a counter the
  idle display's silence kept trying to raise, twelve re-arms in two minutes,
  `GiveUp` never reached. Fixing the silence definition alone already closes
  that; it was never a separate defect in the reset. Bounded, not absolute,
  even now: `captureLivenessWatchdogFired()` reads `freshestFrameStamp()` and
  `rearmsSinceFrame` as two SEPARATE lock-free loads, not one atomic
  transaction, so a frame landing on the capture-callback thread between
  those two reads can pair a now-stale timestamp with a just-cleared counter
  - reading as more silence than is true for exactly one watchdog tick, at
  most one spurious re-arm, never compounding, and never blocking `GiveUp`
  (reachable within `maxRearms`+1 attempts either way).
  Also added, small enough to ship alongside: when silence is observed, the
  watchdog cannot otherwise tell "stream is dead" from "Screen Recording
  access is not granted" - SCK raises no error for the latter, it simply
  delivers nothing, same as a genuinely dead stream. Both the re-arm and the
  `GiveUp` log lines now name a denied/ungranted permission when
  `captureIsAllowed()` says so at that moment - a one-word difference for an
  operator, no prompting, no new resolver rule.
  (`docs/TESTING.md`'s `capture_liveness_rearm_multidisplay` target is the
  integration proof that `GiveUp` is still reached, via the SUCCESS branch,
  when neither display is fed anything at all; its sibling
  `capture_liveness_rearm_multidisplay_idle` asserts the OTHER half - zero
  re-arms while one display is fed continuously and the other never is - in
  its own target with its own real ctest `SKIP` on a single-display host,
  after the original combined test's soft `printf`-only skip left that case
  silently unproven on such a host.)

  A fourth follow-up ("FIX-D") closed the one gap the silence-based watchdog
  above cannot see BY CONSTRUCTION: a display that is RESIZED, not silenced.
  `ScreenCapturer.m` pins `SCStreamConfiguration.width`/`height` at `Build`
  time from `CGDisplayPixelsWide`/`High`, so once a display's mode changes,
  ScreenCaptureKit keeps delivering frames at the OLD dimensions - just
  rescaled - forever. Measured on the installed build (2026-09-12): changing
  the built-in display's mode mid-session (1710x1112 -> 1470x956) produced
  753 client updates and ZERO re-arms while the canvas stayed stuck at the
  pre-change 5552x2715 composite size the whole time. Frames never stopped,
  so nothing about it looked like silence.

  The fix reacts to macOS's OWN notice instead of waiting to notice the
  effect: `AppDelegate` observes `NSApplicationDidChangeScreenParametersNotification`
  and calls `vncServerNoteDeskShapeMayHaveChanged()` - the one
  new core entry point, unconditional and AppKit-free like every other core
  function. A no-op while idle (`vncConnectedClients == 0`): a change with
  nobody watching is already covered by the next connect reading the desk
  fresh. Otherwise it debounces on the EXISTING `gCaptureStopQueue` (no new
  queue) - a real reconfiguration fires this notification several times as
  the desk settles, sometimes mid-negotiation, so reading immediately risks
  rebuilding onto geometry that is itself about to change again; 500ms
  coalesces a burst into one evaluation, timed from the LAST notification,
  by rescheduling one persistent, reused timer rather than creating a new
  one per call. Once settled: re-read the desk WITHOUT waking it (the same
  `resolveDeskLayoutWithoutWaking()` re-arm already used, never
  `readAttachedDisplays()`'s waking variant), compare against the published
  layout with the EXISTING `macVNCDisplayLayoutsEqual()`, and rebuild - via
  the EXISTING `rearmCaptures()`, unchanged - only if they differ. An
  unchanged desk rebuilds nothing (see FIX-E below for a correction to what
  this comparison used to log even then).

  This is why FIX-D is cheap where the ORIGINAL `display-reconfiguration.md`
  plan's proposal to react to reconfiguration was rejected: every objection
  that plan raised against it is answered by machinery this file's earlier
  follow-ups already built for an unrelated reason. See that plan's own
  "superseded by FIX-D" note for the point-by-point answer. Deliberately
  NOT sharing `gRearmsSinceFrame`/`gLastRearmNs`/`gCaptureRearmCount` with
  the silence watchdog: those bound the SILENCE-driven cooldown/`maxRearms`
  budget, and a shape-driven rearm folded into the same counters would let
  a display that reconfigures several times in a row push the silence
  watchdog toward a `GiveUp` it never earned. A failed shape-driven rebuild
  still reaches the user: it calls the same `reportCaptureFailure()` every
  other trigger uses, just counted separately
  (`macVNCDeskShapeRebuildCountForTesting`/`...FailureCountForTesting`).
  (`docs/TESTING.md`'s `capture_liveness_rearm_deskshape` target is the
  integration proof: a burst of notifications collapses to one evaluation;
  an unchanged desk rebuilds nothing; a desk forced to look different
  rebuilds exactly once, through the real `rearmCaptures()`; idle is a
  no-op.)

  A fifth follow-up ("FIX-E") closed two loose ends a whole-diff review found
  in FIX-D itself.

  First, a doc/behaviour mismatch: this file and the plan both said an
  unchanged desk "does nothing and logs nothing" - true for captures, false
  for the log. FIX-D's debounce evaluation reads the desk through
  `resolveDeskLayoutWithoutWaking()` PURELY TO COMPARE against the published
  layout, but that function calls the same `collectDisplayInputs()` startup
  uses, which unconditionally logs one "Found ... display ..." line per
  attached display - so a burst of screen-parameter notifications on a
  connected session printed a full display enumeration on every evaluation,
  changed or not. Verified live: the log showed the "Found primary/secondary
  display" pair on every debounce tick regardless of outcome. Fixed at the
  source: `collectDisplayInputs()` and `resolveDeskLayoutWithoutWaking()` both
  take a `logEnumeration` flag now. TRUE for every caller already committed to
  ACTING on the read - startup's `readAttachedDisplays()`, and
  `rearmCaptures()`'s own re-read, which only ever runs when a rebuild is
  actually happening. FALSE for FIX-D's debounce probe, the one caller that
  might discard the read entirely. The existing `Display configuration
  changed: canvas AxB -> CxD; re-arming display captures` line - which only
  ever prints when a rebuild is really about to happen - is unchanged and
  still the one honest signal of a real change.

  Second, S4 (long deferred by `.pi/plans/display-reconfiguration.md`, and by
  FIX-B's item 3 above, as "its own, larger, still-deferred change"):
  `displayNumber >= 0` selected by POSITION in whatever CoreGraphics
  enumerated, which only mattered at startup before FIX-D made re-selection
  live and unattended - a desk event reordering the enumeration mid-session
  could silently move a pinned capture to a different physical monitor, with
  only a log line noticing after the fact
  (`logIfPinnedSelectionChangedDisplay()`, now removed). Fixed by resolving
  `displayNumber >= 0` to a concrete `CGDirectDisplayID` the FIRST time a
  server run selects it (`gPinnedDisplayID`, reset to 0 - never a real id -
  at every server start alongside `displayNumber` itself) and selecting by
  that IDENTITY on every later call (`macVNCSelectDisplayByID()`, new in
  `DisplaySelection.c`, pure and tested in `test_display_selection.c`
  alongside the existing position-based `macVNCSelectDisplays()`), never by
  position again. If the pinned display is no longer attached,
  `applySelectionAndBuildLayout()` refuses outright rather than substituting
  another monitor - the same `reportCaptureFailure(false)` path a failed
  rebuild already uses, never a server stop. `-1` (primary) and `-2` (all)
  are untouched: they never populate `gPinnedDisplayID` and keep
  re-evaluating live, which is what those settings mean.
- **MacVNCCaptureSupervisor** — owns the watchdog/desk-shape state the
  `CaptureLiveness` narrative above describes: `gLastFrameNs[]`,
  `gCapturesStartedNs`, `gLastRearmNs`, `gRearmsSinceFrame`, the 1Hz
  liveness timer and the FIX-D desk-shape debounce timer, all extracted from
  `mac.m` (.pi/plans/core-decomposition.md, step 8) as a pure move - the same
  pattern as step 7's `MacVNCLayoutRegistry`. What it does NOT own, on
  purpose: `rfbScreen`/`frameBufferOne` (`rearmCaptures()` stays in `mac.m`,
  injected here as the `rearm` hook, so this module never touches
  LibVNCServer's screen or canvas) and `captureControlMutex` (this module is
  not thread-safe alone; `mac.m`'s `reconcileCaptureState()` still takes that
  lock exactly where it always has - I3 unchanged - and hands this module
  only what it read under it, through an injected `snapshot` hook). The one
  thing step 8 DID change, stated honestly: the pre-step-8 watchdog held
  `captureControlMutex` across EIGHT reads in one struct literal
  (`gCapturesRunning`, `vncConnectedClients`, and six atomic values); now
  only the first two are read under it and the six are read lock-free. For
  `gLastFrameNs[]` that costs nothing - `compositeCapturedFrame` never wrote
  it under the lock. But `startCapturesForNewClient` DOES write
  `gCapturesStartedNs`/`gLastRearmNs`/`gRearmsSinceFrame` under the lock, as
  one group with `gCapturesRunning = true`, so the old single critical
  section genuinely excluded a tick from seeing that group half-written, and
  the new code does not. It is inconsequential, not by accident but by the
  order of checks in `macVNCResolveCaptureLiveness`: its FIRST test is
  `!clientsConnected || !capturesRunning -> Alive`, before any torn field is
  consulted, and the only writer of the group also resets
  `capturesStartedNs` to now in that same transition, so the other torn
  combination lands inside the grace window - also `Alive`. No reachable
  interleaving changes the verdict; the debounce path still reads its two
  gates together under the lock, exactly as before.
- **Pixel format survives a desk-shape swap** — SCK hands us BGRA in memory
  (`ScreenCapturer.m`'s `kCVPixelFormatType_32BGRA`): red is byte offset 2,
  bit shift 16 in a little-endian 32-bit read. LibVNCServer's
  `rfbInitServerFormat()` instead defaults to `redShift=0` (as if we were
  RGBA), and BOTH `rfbGetScreen()` (startup) and `rfbNewFramebuffer()`
  (every desk-shape swap, `swapCanvas()`) call it internally - so `mac.m`'s
  `applyServerPixelFormat()` must run after EITHER, not just once at
  startup. Measured 2026-09-12: a fresh start announced `16/8/0` to a
  connecting client; after two live desk-shape rebuilds with a client
  connected, a NEW client was announced `0/8/16` - a live red/blue swap,
  reproduced and then fixed. Second finding, from disassembling
  `libvncserver.0.9.15` (`_rfbNewFramebuffer`, offsets `0x3d48-0x3d60`):
  `rfbNewFramebuffer()` snapshots `serverFormat` before its own reset, and if
  the reset changed it, calls `screen->setTranslateFunction(cl)` for every
  ALREADY-CONNECTED client right then - against the wrong intermediate
  format, immediately stale once `applyServerPixelFormat()` corrects it back.
  `mac.m`'s `refreshConnectedClientTranslators()` re-runs that same call once
  the format is correct again; without it, clients connected across a swap
  would keep a translator built for `redShift=0` against a BGRA canvas, with
  no reconnect in sight to fix it.
- **MacVNCClamshellPolicy / MacVNCClamshellMarker / MacVNCClamshell** —
  closed-display mode. The policy
  half is pure C and holds every rule; the marker owns the persisted record; the
  adapter sends
  `kPMSetClamshellSleepState` (12, from the public SDK header `IOPMLibDefs.h`)
  to `IOPMrootDomain`, clearing the last term of
  `shouldSleepOnClamshellClosed()`. Unlike everything else in this section it
  sets state the kernel does **not** reclaim: `RootDomainUserClient::clientClose`
  does not clear the mask, so a crash while armed would leave this Mac unable to
  sleep on lid close until it reboots. Hence three rules that have no analogue
  in the assertion modules. First, a marker is written to defaults **before**
  the arming call and cleared **after** the disarming one, so a crash in either
  gap strands a marker rather than a bit; a marker that cannot be persisted
  **refuses the arm**, because a bit nobody recorded is the one state no later
  run can repair. Second, that marker carries **pid and boot session**, and
  recovery acts only on a record from this boot whose owner is gone: a record
  from an earlier boot describes a mask the kernel already zeroed (clearing on
  it would cancel Amphetamine's setting), and a record whose owner is alive
  belongs to the second instance this project routinely runs on another port
  under the same bundle id and therefore the same defaults domain. Third, the
  quit path latches against re-arming and then withdraws only what **we** hold
  — the bit is shared with powerd and has no reference count, so unconditional
  cleanup would cancel someone else's. Fourth, it arms only on wall power, so a
  lid-shut laptop on battery still sleeps.
  Reconciliation is level-triggered on the client count and runs outside
  `captureControlMutex`: hanging it off the capture start/stop edges skipped
  viewers who reconnected inside the 30 s keep-warm window, and doing its
  cfprefsd and IOKit work under the lock serialised every connect. When the
  preference is off and nothing is held it returns before touching IOKit at all. There is no gate of the kind the curtain window has, and that is not
  an omission: the kernel returns `kIOReturnSuccess` unconditionally and never
  republishes the mask, so the effect is unobservable from software.
- **MacVNCPassword** — password load/store (plaintext in defaults, by request)
  and the hardened `MACVNC_PASSWORD_FILE` reader.
- **ScreenCapturer** — one display's SCStream lifecycle + readiness, and the
  resolution of THIS process's own `SCRunningApplication` — the object the
  curtain's filter excludes.
  `applications` lists the owners of shareable CONTENT, and content means
  WINDOWS — so a menu-bar app that owns none is ABSENT from every discovery
  result. TWO live runs were needed to establish that. The first showed
  "application no" for every display with the plain
  `+[SCShareableContent getShareableContentWithCompletionHandler:]`; the fix
  that followed — asking
  `+getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:`
  with `onScreenWindowsOnly:NO` — printed the SAME line on the same hardware.
  So the variant was never the cause, and the ordering was: the curtain now
  arms an invisible window BEFORE the request (see **MacVNCCurtainWindow**),
  and the application is resolved when it is NEEDED
  (`-resolveOwnApplicationWithCompletionHandler:`, one round trip per stream,
  then cached) rather than only at stream start — but ONLY behind a running
  stream, because a discovery is what can raise a Screen Recording prompt and a
  live stream is the proof the permission is already granted. Because that was
  twice guessed and twice wrong, it is now MEASURED: the discovery is censused
  (`macVNCTakeShareableContentCensus`) and logged
  (`macVNCLogShareableContentCensus`) ONCE PER PROCESS at stream start, when
  this process owns no curtain window, and again at every exclusion request,
  when it does — the stream-start half is `dispatch_once` because captures
  start on every first-client edge for every user, curtain mode or not, and an
  experiment that has an answer must not keep asking in everybody's log — so one run
  of the app decides whether owning a window is what makes us listed, and the
  log says outright when it is not ("SCK lists N window(s) of this process but
  not the process itself"), which is the only evidence that would justify
  excluding by window instead. Unresolved still fails CLOSED:
  `macVNCCaptureExclusionMayProceed` refuses an exclusion that
  can name nobody, since a filter excluding nothing would report success and
  hand the remote viewer a black screen. The discovery is an injected seam
  (`macVNCSetOwnApplicationDiscovery`, applications AND windows), so
  `tests/test_capture_exclusion.m` feeds it each of the three census states —
  including "we own windows and are still not listed", the one that would refute
  the design — without reaching ScreenCaptureKit.

## Key seams (dependency inversion)

- `vncServerStart(const MacVNCServerConfig *)` — immutable config **by value**;
  the core keeps a private copy. No ambient mutable globals in the public API.
- `macVNCInputSetContext(screen, layout)` — input module never reaches into
  server-core globals for geometry.
- `macVNCScreenCaptureFailureHandler` — function pointer so the core reports
  capture failures without depending on AppKit/UI.
- `macVNCCaptureAllowed` — the core asks whether it may touch capture and never
  reads TCC itself.
- `macVNCAuthenticatedClientsChangedHandler` — the core says only "the
  authenticated client count may have moved", never how far: notifications are
  raised on client threads, and two of them delivered out of order with a count
  attached could invent a connection that never happened. The reader hops to
  the main queue and asks `vncAuthenticatedClientsReceivingUpdates`, which is
  atomic and current. That is the NARROWER of the two client counts on purpose:
  it moves only after a client's first frames arrived, while
  `vncConnectedClients` moves at password-accept time because captures have to
  start before any frame can exist. A curtain raised on the earlier number
  would black the local screen out for up to the readiness timeout while the
  remote viewer still had a placeholder. The count moves when the wait ENDS,
  not when it SUCCEEDS - a deliberate choice: on timeout the client is counted
  anyway, so a curtain can go up over a viewer still holding a placeholder,
  the same failure shape as counting at password-accept time, bounded to that
  timeout. Gating on success instead would silently disable curtain mode for
  every viewer whose displays are merely slow rather than broken; the
  genuinely broken case is covered separately, by the curtain controller's
  own heartbeat re-checking that a capture stream is live.
- `vncServerCopyPassword` — the password the RUNNING server authenticates
  against, whatever it was configured from. Curtain mode arms its escape hatch
  with THAT secret and no other: one read from defaults instead would arm the
  curtain with a password the server does not accept whenever it came from
  `MACVNC_PASSWORD_FILE`, i.e. a curtain nobody can type away. A password that would not fit the caller's buffer is refused rather
  than truncated, because a truncated secret is a different secret.
- `FrameMailbox` / `CompositeFramebuffer` callbacks — producers are agnostic to
  how frames are freed and how dirty regions are consumed.

## Tests

`ctest` runs 52 targets (the number is enforced: `architecture_doc` compares
this sentence against CMakeLists.txt's `add_test` count, so a target added or
commented out fails the suite until this line is updated deliberately). Every
assertion added here is checked by mutating the source and confirming the test
goes red — a green test proves nothing until it has been seen to fail. Test
targets and `macvnc_core_testable` get `-UNDEBUG` automatically, and
`tests/assert_guard.c` (compiled into each of them) makes the build **fail**
if NDEBUG survives anywhere: a hand-maintained list once shipped a test that
printed "all assertions passed" while checking nothing, and the old property
check verified a flag it had set itself two lines earlier.

`tests/*.py` are end-to-end scripts driven by hand (they need a live server, a
real client and a granted permission). They are **not** part of `ctest` and
must not be counted as automated coverage.

## Concurrency model

- `serverLifecycleMutex` serialises start/stop; `compositorMutex` (owned by
  **MacVNCCompositor**) guards the shared canvas; `clientLifecycleMutex` guards
  per-client state and BOTH client counts; `vncConnectedClients` /
  `vncAuthenticatedClientsReceivingUpdates` / `publishedServerPort` are
  `_Atomic`. The two counts differ by the first-frame wait, and each client's
  per-client state records which of them it was added to, so a viewer that
  leaves during that wait subtracts from exactly the ones it joined. Both
  counts move through one set of functions that the production paths AND the
  test hooks call, so `tests/test_client_counts.m` asserts the rules rather
  than a copy of them; `tests/test_curtain_controller.m` pins the other half,
  which count the wiring feeds the curtain. The narrow count moves when the
  wait ENDS, not when it succeeds - a timed-out wait still counts, because
  gating on success would disable curtain mode for viewers that are merely
  slow, and the controller's live-stream invariant covers the broken case.
- `passwordMutex` is a LEAF taken only around the `strdup`/`free`/`memcpy` of
  the installed password: the curtain reads it from the main thread
  (`vncServerCopyPassword`) while a start or stop may be replacing it, and
  `serverLifecycleMutex` - the other candidate - is held across client-thread
  joins for seconds. It is only ever nested INSIDE the lifecycle lock, never
  the reverse, and nothing is called while it is held.
- **MacVNCCaptureSession** holds ONE lock, and EVERY function takes it. It used
  to be only three, on the argument that the other readers run on client
  threads which `rfbShutdownServer(screen, TRUE)` joins before any writer runs.
  That argument was false and the counter-example ships: the capture keep-warm
  timer fires on `gCaptureStopQueue` — a queue nothing joins — and calls
  `macVNCCaptureSessionStopAndWait()` and `macVNCCaptureSessionCount()` after
  dropping `captureControlMutex`, so it can overlap the `Reset` inside
  `vncServerStopLocked` that nils and releases the list it is enumerating. The
  main thread is the other unjoined caller (`macVNCCaptureSessionSetSelfExcluded`
  and `macVNCCaptureSessionSelfExcluded`, the curtain's seams). So the rule is
  now the one with no per-caller reasoning to keep true: readers snapshot the
  list under the lock, which retains every stream for the call, and work on the
  snapshot; writers swap the pointer under the lock and release the old list
  outside it. The lock is a LEAF (taken under `serverLifecycleMutex`, never held
  while messaging a capturer) and is never held across
  `-[ScreenCapturer dealloc]`, whose bounded sample-queue drain would otherwise
  stall the main thread for seconds.
- `captureControlMutex` serialises capture start/stop and is **never** held
  together with `clientLifecycleMutex`, so no order can arise between them.
  Captures run iff `vncConnectedClients > 0`; both the connect and disconnect
  paths call `reconcileCaptureState()` after updating the count and after
  dropping the client lock, because stopping waits (bounded) for in-flight
  ScreenCaptureKit work and holding the client lock across that would stall a
  reconnect.
- **Lock order:** `serverLifecycleMutex` → `compositorMutex` → per-client
  `sendMutex` → per-client `updateMutex`. The first edge exists because
  `vncServerStopLocked` calls `macVNCCompositorSetScreen(NULL)` while holding
  the lifecycle mutex, and the detach blocks on the compositor lock — anyone
  adding a lifecycle acquisition INSIDE the composite path would deadlock the
  server. The last edge is LibVNCServer's own order, verified in the 0.9.15
  sources: the update thread takes `sendMutex` (main.c:507) and then
  `updateMutex` (rfbserver.c:3234) inside `rfbSendFramebufferUpdate`, while
  `rfbMarkRectAsModified` — which our composite path calls — takes only
  `updateMutex` (main.c:419). Both sides therefore order sendMutex above
  updateMutex; no ABBA edge exists.
  `lockCurrentClients` retains each client so it can't be freed mid-composite;
  `clientLifecycleMutex` is never taken while holding the compositor lock.
  The compositor takes every `sendMutex` with `trylock`, and that stands on its
  own argument: LibVNCServer holds a client's `sendMutex` for the whole
  encode-and-write, so ONE viewer that stops reading its socket (congested link,
  suspended laptop, hostile peer) would freeze the screen for every client.
  A refused frame is re-submitted by `ScreenCapturer`'s retry, not dropped.
- **Screen publication:** `rfbScreen` is set to NULL *before* `rfbScreenCleanup`,
  because the capture stop is deliberately bounded and a late frame must see
  NULL rather than a freed pointer.
- **Image profile is imposed per frame, on purpose:** `displayHook` sets
  `cl->tightQualityLevel` and `cl->tightCompressLevel` from the configured
  profile before every framebuffer update. It OVERRIDES what the viewer asked
  for, because most viewers send their own level and a setting that only applied
  when they stayed silent would do nothing on real devices; the honest way to
  disagree is the `viewer` profile, which does not install the hook at all.
  LibVNCServer offers no hook after SetEncodings, so this is the only seam - the
  same `displayHook` that was deleted in `28b7b62` for having no purpose.
  Verified live: with the client requesting quality 7 in every run, bytes per
  megapixel followed OUR profile (level 0: 155 KB, level 5: 167 KB, lossless:
  205 KB).
- **First-frame wait ends on the answer, not on the clock:** a capture failure
  goes through `-[ScreenCapturer reportCaptureError:]`, which broadcasts the
  readiness condition BEFORE calling the error handler. Without that, a client
  that had just authenticated sat out the whole 8-second budget waiting for a
  frame that was never coming (`tests/test_first_frame_wait.m` fails if the
  wait starts consuming its budget again). The wake does not fake readiness:
  `_firstFrameReady` stays NO, so the waiter reports "not ready" immediately.
- **Main-thread rule:** every server query the menu timer makes
  (`vncServerCopyActiveBindAddress`, `vncServerActivePolicyAllowsEveryone`,
  `vncServerCloseListeners`) takes the lifecycle
  lock with `trylock` and returns the safe answer when it is busy. Blocking
  would freeze the menu bar behind a stop that is waiting on capture.
- **Teardown ordering** (`vncServerStopLocked`): `rfbShutdownServer(TRUE)` joins
  every client thread AND the listener thread (verified in the 0.9.15 sources,
  main.c:1200-1250: per-client `pthread_join` at :1218, listener join at :1245)
  **before** capturers stop and before `macVNCInputShutdown` clears the injected
  context — so input/compositing callbacks can never touch freed objects.
- **ScreenCapturer quiescence:** a `dispatch_group` is entered for every async
  unit and drained on stop/dealloc; a generation counter rejects stale
  callbacks. Do not "simplify" this without a concurrency argument.

## Build & test

```
cmake -S . -B build -DBUILD_TESTING=ON -DCMAKE_PREFIX_PATH=/opt/homebrew/opt/libvncserver
cmake --build build -j
ctest --test-dir build          # keep the display awake (caffeinate) for capture tests
```

Release/notarization lives in `packaging/make_release.sh` (+ `packaging/entitlements.plist`):
Developer ID + hardened runtime + `com.apple.security.cs.disable-library-validation`
(required so the bundled Homebrew dylibs load for VNC DES auth).

Two invariants that are easy to “optimise” and thereby break — both learned the hard way:

1. **Bundle the real dylib targets** (`os.path.realpath`), never the version symlinks,
   or a stale OpenSSL gets shipped.
2. **Keep `disable-library-validation`.** Verified by A/B re-signing one bundle twice:
   without it the reference client gets `INIT_FAILED` and the server logs
   `rfbAuthProcessClientMessage: password check failed`; with it, `AUTH_OK`. This is
   true even though the script signs every bundled dylib with our own Developer ID,
   so “the dylibs are same-team signed, drop the entitlement” does **not** work.
   Validate any change here with the reference libvncclient — `vncdotool` reports a
   false `AUTH OK` and will hide the regression.

These files are intentionally under `packaging/`, not `build/`: `build/` is CMake
scratch and is git-ignored, so keeping the signing recipe there meant a routine
`rm -rf build` destroyed it irrecoverably.
