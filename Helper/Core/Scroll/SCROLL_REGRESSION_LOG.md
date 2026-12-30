# Scroll regression ledger

This is the canonical history and regression contract for the fork's TB800 scroll engine. Read it before changing
scroll input, analysis, animation, output events, display-link scheduling, or scroll tuning.

Older references:

- [`ScrollNotes.md`](ScrollNotes.md)
- [`Bug Log [Aug 2025] - Scroll Stopped Working.md`](Bug%20Log%20%5BAug%202025%5D%20-%20Scroll%20Stopped%20Working.md)
- [`../../../DEVELOPING.md`](../../../DEVELOPING.md)
- [`../../../PLAN.md`](../../../PLAN.md)

## Non-negotiable behavior

- A new physical report must be handled immediately. Never hold it behind a timer or an event-count confirmation gate.
- A new event must be able to accelerate or retarget an active glide immediately and without discarding its current
  velocity.
- Direction reversal must cancel old-direction motion immediately and still process the report that requested the
  reversal.
- The first report has no measured cadence. It must use a bounded normal-smoothness start. Slow smoothing may begin
  with the second measured report.
- Extremely slow input should form continuous motion across sparse reports. Acceleration must invalidate remembered
  slow cadence on the same report.
- An animator's requested-running state is not proof that display callbacks are alive.
- Animated sessions must send their terminal phase. Do not strand an application in a synthetic gesture session.
- App changes, modifier/config changes, and display changes must not carry stale animation state into the next target.
- A click must not disturb ring scrolling (2026-12-29).
- Keep maximum output rate, initial distance, and retained carry separately bounded. Do not create a delayed distance
  reservoir.

## Reading the telemetry

The rolling capture is `/tmp/mac-trackball-fix-scroll.log`; active data first lands in numbered `.segment.*` files.

```bash
./dev.sh logs-record
./dev.sh logs-record-snapshot
./dev.sh logs-record-stop
```

Important records:

| Record | Meaning |
|---|---|
| `MFSCROLL_INPUT cont=0` | Physical wheel report entering the engine |
| `MFSCROLL_INPUT cont=1` | Unmarked continuous input; MMF's own marked output now bypasses tap decoding/telemetry |
| `MFSCROLL_LATENCY` | Physical input to first animated output and time queued before processing |
| `MFSCROLL_CONTEXT` | Target app, display, pointer movement, and requested animator state |
| `MFSCROLL_DISPLAY` | Display binding, start, callback resumption, or stalled-link recovery |
| `MFSCROLL_TAP` | Event-tap disable/re-enable state |

Correlate physical input, latency, display, and output records using the same helper PID.

## Shared-path invariants

The entries from 2026-07-17 to 2026-08-21 described the legacy TB800 engine and were removed on 2026-12-15 (read
them in git at `4f31a5aa5`). These rules from them still protect code that runs:

- **DisplayLink liveness** (`Shared/Animation/DisplayLink.m`, `TouchAnimator.swift`, `RingScrollRenderer.m`). If new
  input finds no callback for over 100 ms, stop the link, drop the stale tail and phase, and cold-start that same
  report (`recover-stall`). A cold start without a first callback has a 110 ms watchdog, at most 3 restarts, then
  aborts to a stopped state (`watchdog-cold-*`). A display reconfiguration marks the link outdated on the link queue
  and the link is rebuilt just before its next start, never mid-animation (`refresh-before-start`). While no display
  is active there is no link: creating it is skipped (`create-skipped`), the link stays outdated and the next start
  tries again (2026-12-30). A failed creation with an active display still aborts the helper. Callbacks are
  async, one running and one waiting; stale-generation and backlogged frames are dropped. Never sync-wait inside the
  CoreVideo callback (lock inversion).
- **Session reset** (`Scroll.m`, `ScrollConfig.swift`). The target is the window under the pointer: the event field,
  or `NSWindow windowNumberAtPoint` when TB800 HID leaves it zero. A window or bundle change, modifier change
  (sampled on every physical report), config reload, or a mouse-down outside ring-live (effects and other
  TouchAnimator scrolling, 2026-12-29) resets the session before analysis: end the synthetic
  phase, release any synthetic Command key, clear animator and analyzer state, then process the same report.
  Direction cancellation runs for custom and System acceleration and keeps the current tick.
- **Zoom lifecycle** (`Scroll.m:110-190`, `SwitchMaster.swift:412-436`). The zoom phase belongs to the physical
  gesture, not the animator: the first report posts a zero-value `Began` synchronously, later frames post `Changed`
  at `(dx+dy)/800`, and exactly one zero-value `Ended` is posted on Ctrl release (the keyboard listener turns active
  during a Ctrl zoom), latched-mode exit or any reset, which also bumps the generation and cancels TouchAnimator.
  Chromium bundles get one +380/800 or −250/800 impulse on the first nonzero `Changed` only. Rejected: the boost on
  `Began` or for all apps (PDF jump), and uniform 2× scaling (did not start Chromium page zoom). Zoom uses the
  linear TouchDriver curve.
- **Hot path and config** (`ScrollSyntheticEvent.h`, `ScrollConfig.swift`, `Remap.m`, `ScrollOutputPolicy.h`). MMF's
  own output carries a `kCGEventSourceUserData` marker and returns from the tap before decoding or telemetry.
  ScrollConfig instances are immutable snapshots built directly, never via `shallowCopy` (it crashed); reloads are
  generation-locked and each animator block captures its own config. Remap publishes mode and table atomically by
  generation.

## Ring-live rules

The entries from 2026-09-01 to 2026-12-15 tuned the TB800 engine step by step and were condensed on 2026-12-30 (read
them in git at `02da8a54f`). What still holds is below; the date names the entry with the evidence. Pixel and velocity
values are at the owner's settings.

### Input and routing (`RingHIDSource`, `RingInputCorrelator.h`, `Scroll.m`)

- The model runs on raw HID counts from a non-seizing observer matched to vendor `1149`, product `33129`, usage Generic
  Desktop Mouse; the receiver has a second collection that must not match. CG line units are already accelerated by
  WindowServer. Wheel has the opposite sign of CGEvent, Pan the same (2026-09-02).
- A CG report pairs with a raw sample of the same device, axis and sign at most `30 ms` old. Pairing never waits. A miss
  goes to TouchAnimator with its CG units: fed to the ring model they read as `107 counts/s` and hit the speed cap
  (2026-09-11).
- After a long idle the receiver can send one count in the wrong direction. It is real HID input and cannot be told from
  a deliberate count when it arrives, so no filter, vote or confirmation can remove it (2026-09-02).
- Ring-live is the only TB800 engine in every build (2026-12-13). It takes paired Regular custom-acceleration reports
  without an effect. Effects, the main wheel's modifier-driven horizontal scrolling, System acceleration, non-Regular
  curves, other devices and misses use plain TouchAnimator; `MFSCROLL_RING_ROUTE` logs the reason.
- Wheel and Pan are separate controls that can report at the same time. Each has its own motion state; they share one
  generation, display link and event stream. An axis change is never a reset: that caused stutter (2026-09-04).

### Motion model (`RingMotionModel.h`, `RingMotionPlane.h`)

- One exponential velocity state per axis. Changing the decay keeps the remaining distance. Initial distance, velocity
  and remaining distance are capped separately. Above 20 reports/s the decay shortens, so speed is not limited by the
  remaining-distance cap; raising that cap would only lengthen the tail (2026-09-02).
- A fresh opening is a first report, a report with at most one visible pixel left, or any reversal, because a reversal
  discards the old motion. It moves at least the normal opening distance (`35 px`), opens at least at the normal opening
  velocity (`439 px/s`) and shows 3 px within two 144 Hz frames (2026-09-05 to 2026-09-08). The owner accepted that
  this also enlarges the wrong-direction count.
- Established slow turning glides: the decay keeps a fraction `r` of the velocity until the next report, with
  `r = 0.25 + 0.38 x Slow Smoothness`. The shorter of the current interval and the average cadence counts, so speeding
  up works on the same report. A higher slope coasted too long after release (2026-12-14).
- A live report without an established cadence is still pulled towards the opening velocity, less so the more old motion
  is visible (2026-09-06).
- A slow vertical reversal keeps the measured speed and cadence but none of the old motion. A horizontal one resets both
  (2026-09-09, 2026-09-27).
- Pan is linear: every count moves the same distance and there is no fast decay, because Pan arrives in bursts of counts
  the hand did not make. Vertical is unaffected (2026-12-14).

### Renderer (`RingScrollRenderer.m`)

- It shares TouchAnimator's display link and queue, so there is only one output at a time. A reset publishes its
  generation before it is queued, so an old callback cannot post. After a gap of more than 100 ms between frames the old
  tail is dropped, not posted as one burst (2026-09-02).

### Rejected

- Timers, a second confirming report, direction votes, or replaying held reports: they delay real input.
- Raising a "stopped" threshold in pixels or reports/s: each time the weak start only moved to the new boundary. The
  opening-velocity rule replaced those thresholds (2026-09-06).
- Sparse decay as `cadence x 0.75`: it can keep at most 26% of the velocity, so slow turning pulsed (2026-12-14).
- A spin-up limit for Pan bursts: a burst lasts 15-90 ms and was only trimmed by 5% (2026-12-14).
- A second display link for the ring: old and new output would overlap (2026-09-02).

### Healthy telemetry, for comparison

First output p50 4-7 ms and p95 9-13 ms, queue p50 0.5-1 ms, near 100% pairing, frame gap at most 8.333 ms at 120 Hz.
In the captured "slow start" complaints delivery was normal, so look at the response shape first.

### Never checked

More than one display, and the full app and effect matrix below.

### Volume ring (`Actions.m`)

Not a scroll path, but the same bursts: every press of buttons 9/10 posts 1.5 quarter volume steps on average. The earlier
time-based step filter followed how long a turn took, not how far it went (2026-12-15).

## Required regression pass

For every material scroll change, test the affected case plus adjacent behaviors:

1. Fresh single slow report: visible response on the first display frame.
2. Extremely slow repeated reports: continuous glide.
3. Slow to fast: acceleration and smoothness blend immediately on the new report.
4. Fast to slow: no velocity notch, delayed reservoir, or long unwanted tail.
5. Stop after fast motion: no same-direction secondary burst.
6. Stop with hardware rebound: at most the normal opening distance (2026-09-08).
7. Deliberate reversal during active motion: old coast stops and the first opposite report is delivered.
8. Deliberate slow reversal after a pause: no timer-based dead zone.
9. Scroll after an idle/parked display: no need to move the mouse first.
10. App switch and content boundary: new target responds and no old phase leaks across.
11. Each attached display, including scrolling without moving the pointer first.
12. Horizontal scrolling, zoom/effect paths, Safari rubber-banding, Chromium, Telegram, Finder, and VS Code/Xcode.

After testing, inspect:

- no unexplained `MFSCROLL_TAP` disable;
- normal input queue time;
- first-output latency within roughly one or two display frames;
- ring-live output cadence (`MFSCROLL_RING_FRAME`) while animation is producing pixels;
- recovery records only when callbacks were actually stale;
- no distance retained from a cancelled direction or previous target.

## How to add an entry

Append at the end. Condense old entries only when the owner asks. Include:

- date and concise symptom;
- exact log timestamps/records and helper PID when available;
- confirmed root cause versus inference;
- files/commit involved;
- behavior intentionally preserved;
- commands and manual cases used for verification;
- known ambiguity or remaining risk.

## Regression history

## 2026-12-29 — WebKit draws the ring's glide itself in Browser and Safari

Symptom: TB800 scrolling in WebKit (the owner's page is Facebook) was visibly less smooth than a Magic Mouse. Request:
"scroll as smoothly as a Magic Mouse in WebKit".

Evidence: measured with a prototype in a real WebKit view. On a busy page, fast phase-less helper output reached 60 new
positions/s, the prototype 104 and a Magic Mouse 92. Helper delivery was not the cause.

Root cause: phase-less wheel events move the page only when WebKit handles each one. A scroll with gesture and momentum
phases plus attached hardware (IOHID) data is drawn by WebKit on every display refresh, also while the page is busy.

Change (`RingWebKitGlide.h`, `RingWebKitGlideOutput.h/.m`, `Scroll.m`, `IOHIDEvent-Reconstructed.h`, `dev.sh`,
`Tests/RingWebKitGlideTests.c`; plan `12-29-webkit-glide`):

- `sendRingLiveOutput` turns the renderer's output into glides for `com.pixeption.browser` and `com.apple.Safari`.
  Slow output is a finger drag. Faster output is a momentum glide, restarted after 100 ms or once the ring's speed has
  left it by 1.4x. The end of a flick is one last glide that WebKit slows down by itself.
- The app under the pointer is looked up when output starts, and kept until the next start.
- An open gesture or glide is closed 100 ms after the last output, 900 ms after a flick's last glide, and on every
  session reset.
- The sender ID is the physical event's own (field 87); WebKit needs the event service's ID, not the HID device's.
- Quiet events never use phase "began", because WebKit then holds frames for the page. Every other one sits one point
  to the side, because WebKit merges equal events. They are posted at the session tap: an event posted at the HID tap
  can move the pointer to its location.

Preserved behavior: the motion model, renderer, distances and caps are unchanged. Every other app still gets phase-less
events: Chromium can stall in an open gesture. The TouchAnimator path is unchanged.

Verification: `./dev.sh scroll-tests` and the Release build pass. The model matches the prototype over a replay of
11,264 recorded inputs, and the built events match it field by field. Live (helper PID `25879`): `webKitGlide=1` over
Browser and `0` over Chrome, input queue p50 0.6 ms / p95 3.4 / max 4.7, no tap disable or crash report. The owner
checked slow notches, flicks and reversals and accepted the feel.

Remaining tradeoffs: the speed tables were measured at 120 Hz only. Not checked: horizontal Pan through a glide, long
sessions, other displays, and the one-point offset at a window or screen edge. Telemetry for Safari was not captured.

## 2026-12-29 — a click no longer interrupts ring scrolling

Symptom: "after gliding and click, it pauses a bit then continue to gliding, I think click should not affect the
gliding".

Evidence (helper PID `25879`): the ring was still spinning at each click. At `23:26:14.101` a left mouse-down reset the
session while the ring sent a report every 38-54 ms. The next report opened as a first report: velocity went from
5,785 px/s to the normal opening and was back at only 1,906 px/s 44 ms later. `23:26:20.138` and `23:26:21.900` show
the same shape. Queue and display telemetry were healthy.

Root cause: every mouse-down called `resetState_Unsafe()`, to mirror a trackpad, where a press ends the momentum. A
free-spinning ring keeps reporting after the click, so the reset could only cause a notch, not a stop.

Change (`Scroll.m`): mouse-down does nothing while ring-live owns scrolling. This replaces the mouse-down reset rule
for the ring, at the owner's request.

Preserved behavior: a new window or app still resets on its first report, so nothing carries over to a new target.
Effects and other TouchAnimator scrolling still reset on mouse-down, which also ends an open zoom phase.

Verification: `./dev.sh scroll-tests` and the Release build pass. The owner accepted it by feel. Capture of that check
(helper PID `57719`, `23:28:47-23:28:56`): 179/179 reports paired, 7 reversals, no session reset after the first report,
first output p50 4.0 ms / p95 9.0, queue p50 0.7 ms / p95 3.5, maximum frame gap 8.333 ms, no tap disable or recovery.

Remaining tradeoffs: a click no longer cuts short a coast after the ring has stopped, in any app. A click that brings
another app to the front still resets once, through the app-change rule. Clicks during ring-live are no longer logged.

## 2026-12-30 — slow turning after a flick is followed again in Browser and Safari

Symptom: found by a code review of the 2026-12-29 WebKit glide, not reported by the owner. After a fast flick, slow
turning the same way moved nothing for as long as it lasted. A reset also carried the old speed into the next gesture.

Evidence: a replay of 21 fast reports and then slow ones through the motion model and the glide policy. Reports every 150
and 200 ms, and horizontal ones every 100 ms, gave 312, 183 and 376 renderer pixels and no WebKit step at all. The two
captures of `23:27-23:30` (helper PIDs `25879` and `57719`) show that a freely spinning ring sends 1-4 more reports
70-150 ms apart while WebKit draws the last glide of a flick.

Root cause: during that last glide, output that looked like a fading tail was dropped, and one or two pixels per frame
always looks like one. `MFWebKitGlideFinish` kept the followed and peak speed, direction and last report time.

Change (`RingWebKitGlide.h`, `RingWebKitGlideOutput.h/.m`, `Scroll.m`, `Tests/RingWebKitGlideTests.c`):

- The policy is told which output comes from a new ring report. The first report after WebKit's last glide has run its
  measured 776 ms ends it and is followed at once. Any output of the other ring ends it immediately, also when it is
  smaller than the fading tail. The last glide starts only once the other ring is still, and neither a flick's speed nor
  its peak passes to the other ring.
- Finishing clears the whole glide state. The first glide no longer divides by a zero speed.

Rejected: ending the last glide on any new report. The spinning ring's own reports would then cut off every flick ending.

Preserved behavior: a reversal or faster turning still ends the last glide at once. The coast that is left after it, with
no new report, still moves nothing. The motion model and renderer are unchanged.

Verification: `./dev.sh scroll-tests` and the Release build pass; the three new tests fail on the old policy. The replay
above now starts moving after 757, 807 and 7 ms. Of 66 recorded flick endings, 65 are unchanged and one ends 16 ms
sooner. In 12,600 simulated overlaps of a vertical flick with Pan, horizontal pixels in frames without a step fell from
61,657 to 0. In 151,200 more with Pan reports 5-50 ms apart, too slow to be a flick alone, none gets a last glide from
the vertical flick. The owner accepted it by feel on 2026-12-30 (helper PID `94524`). The last two minutes of that session
hold 224 vertical reports with 17 reversals: input to first output p50 5.2 ms / p95 9.0, maximum frame gap 8.333 ms. They
hold no horizontal report, so Pan after a flick is proved by the simulation and tests only.

Remaining tradeoffs: slow turning that starts within the 776 ms is not followed until the first report after them; WebKit's
glide moves the page meanwhile. Momentum is still replaced without a stop, and a coast is still not tied to its window.

## 2026-12-30 — the helper no longer crashes when it starts while the screen is asleep

Symptom: started while the screen slept, the helper crashed every 10 s until the screen woke. Earlier entries (2026-09-01,
2026-09-02, 2026-09-04) recorded the same crash as an environment problem.

Evidence: 69 crash reports of one night (`Mac Mouse Fix Helper-2026-12-30-*.ips`), all from `Scroll load_Manual` through
`TouchAnimatorBase.init` to the `mfabort` in `DisplayLink.m`. The system log shows `invalid display count (0)`.

Root cause: `CVDisplayLinkCreateWithActiveCGDisplays` returns `-6661` while no display is active, on every retry, and the
code aborted after 20 tries. By the code, a running helper could abort the same way in `refresh-before-start`.

Change (`Shared/Animation/DisplayLink.m`):

- When creation fails and `CGGetActiveDisplayList` reports no display, the setup returns NO and leaves the link NULL. The
  abort stays for a failure with an active display, the case it was added for.
- Init then marks the link outdated, so the next start creates it. A start that still finds no display skips binding and
  the 100 start attempts, and marks the link outdated again.
- The nominal frame time is 1/60 s while there is no link, instead of 0/0. No current caller reads it without a link.

Preserved behavior: with an active display, creation, refresh, start, stall recovery and the cold-start watchdog are
unchanged. No second link, timer or wait inside the CoreVideo callback was added.

Verification: `./dev.sh scroll-tests` and the Release build pass. A throwaway harness compiled the real `DisplayLink.m` with
a switch that hides the displays. The old file aborts at init. The new one survives init and two starts without a display,
delivers 59 frames in 0.5 s after the wake, survives losing the display again, and recovers a start that was pending across
the wake. Both abort when creation fails with an active display. Installed as helper PID `68193`: ring-live and the TB800
attached, no new crash report.

Remaining tradeoffs: not yet checked with a display that is really asleep. Launch steps after the scroll engine were only
read, not run, without a display. Scrolling posted while no display is active is dropped after the watchdog's restarts.
`PointerFreeze.m:404` reads `NSScreen.screens[0]` and would still throw if a pointer freeze is drawn without a display.
