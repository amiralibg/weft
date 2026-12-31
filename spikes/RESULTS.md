# M0 spike results — macOS 26.5.2 (25F84), arm64, yabai 7.1.25 + SA loaded

Measured 2026-09-03. Single display 1710×1112. Test window: Zen (Gecko) 1694×1056,
plus AX-reachability sampling across Ghostty, Claude, Docker Desktop, WireGuard, Zen.
yabai stopped during S1/S2/S4 so it could not contend on the same AX queues.

Harness: `spike.swift` (`list`/`s1`/`s2`/`s4`), `s24b.swift`, `diag*.swift`.
Private symbols bound with `@_silgen_name`, linked `-F /System/Library/PrivateFrameworks
-framework SkyLight`. No C shim was needed for the spikes.

---

## S0 (unplanned) — AX only vends windows on the **active space**

The most consequential result of the whole M0 round, and it was not on the spike list.

`AXUIElementCopyAttributeValue(app, kAXWindowsAttribute)` returns **0 windows** for any app
whose windows are all on a non-active space. It returns `kAXErrorSuccess` — an empty array,
not an error. Correlated against `SLSCopySpacesForWindows` + `SLSManagedDisplayGetCurrentSpace`
across two samples with different active spaces:

| App | WindowServer | space | active space | AX windows |
| --- | --- | --- | --- | --- |
| Zen | 1 real | 5 | **5** | **1** |
| Ghostty | 1 real | 6 | 5 | 0 |
| Claude | 1 real | 7 | 5 | 0 |
| Docker Desktop | 1 real | 3 | 5 | 0 |
| WireGuard | 1 real | 3 | 5 | 0 |

Second sample, active space 6: Ghostty → 1, everything else → 0. Perfect correlation both times.

Ruled out first: this is *not* the Electron/Gecko `AXManualAccessibility` gate. Poking
`AXManualAccessibility` (accepted, err 0, on Claude and Docker) and `AXEnhancedUserInterface`
(unsupported, −25208) changed nothing — 0 windows before, 0 after.

`CGWindowListCopyWindowInfo` sees **everything**, on every space, always. But it is noisy:
per-app 1710×39 menubar shims, 64×64 cursor windows, 0×0 agents, and `borders`' own overlays.
Filtering on `layer == 0` + both dimensions > 100 + non-empty `SLSCopySpacesForWindows`
result cleaned it to exactly the 8 real windows.

**Consequence:** the world model cannot be built by AX enumeration. Discovery must come from
the WindowServer; AX elements must be captured at `kAXWindowCreatedNotification` time (while
the window is necessarily on the active space) and **held** — a captured element keeps working
after its space goes inactive. Cold start has an unavoidable gap: windows that existed before
`weftd` launched, on non-active spaces, have no AX element until their space is first visited.

---

## S1 — AX frame-set latency: **PASS, with a revised cost model**

Zen, 40 iterations, alternating grow/shrink:

| Call | p50 | p99 | max |
| --- | --- | --- | --- |
| `setPosition` | 0.12 ms | 6.90 ms | 6.90 ms |
| `setSize` | 0.36 ms | 8.00 ms | 8.00 ms |
| `SLSGetWindowBounds` (verify) | 0.03 ms | 3.67 ms | 3.67 ms |
| **full frame-set** | **0.53 ms** | **32.31 ms** | 32.31 ms |

p50 is ~10× better than the §9 budget assumed. The p99 tail is real and lives in the app, not
in us — Gecko relayout. It is an argument for the per-pid queue, not against the budget.

**Revision:** re-position corrections fired **21/40 (53%)**, alternating with grow-vs-shrink.
`setPosition`→`setSize` gets the position wrong about half the time depending on direction.
So the design's "typical 2 IPCs, worst case 3" should read **~2.5 IPCs average**. The verify
step is not an occasional safety net; it is load-bearing. Keeping it on `SLSGetWindowBounds`
(0.03 ms, no app IPC) rather than an AX read-back is what makes that affordable.

---

## S2 — `SLSMoveWindow` position-only: **FAIL for visible windows, PASS for parked**

Speed is not in doubt — **79× faster** than AX:

| | p50 |
| --- | --- |
| `SLSMoveWindow` | 0.002 ms |
| AX `setPosition` | 0.124 ms |

But it desyncs the app. Requesting x = 500 / 900 / 200:

```
requested 500 -> SkyLight 500, AX 8   *** DESYNC ***
requested 900 -> SkyLight 900, AX 8   *** DESYNC ***
requested 200 -> SkyLight 200, AX 8   *** DESYNC ***
```

The WindowServer moves the surface; the app's `NSWindow` never learns. Anything the app
computes in screen coordinates — popover and menu anchors, sheet placement, drag origins —
will be wrong by the delta. **Rejected for the on-screen scroll fast path.** Visible columns
must be moved via AX.

It is, however, exactly right for windows nobody can interact with. See S4.

---

## S4 — parking: **AX FAILS, `SLSMoveWindow` PASSES**

AX clamps off-screen placement hard. For the 1694-wide test window:

```
park x=-2000   -> actual x=-1654   CLAMPED
park x=-5000   -> actual x=-1654   CLAMPED
park x=-20000  -> actual x=-1654   CLAMPED
```

−1654 = −(1694 − 40): macOS enforces **~40 px of every window remaining on screen** when
positioning via Accessibility. The design's `union.minX - 5000` parking scheme is impossible
through AX.

`SLSMoveWindow` has no such clamp:

```
park -2000   -> SkyLight -2000    OK not clamped
park -5000   -> SkyLight -5000    OK not clamped
park -20000  -> SkyLight -20000   OK not clamped
```

**Corollary, found the hard way — un-parking needs a nudge.** After an `SLSMoveWindow` park,
the app still believes it is at its old position. Setting the AX position back to that believed
value is a **no-op**: AX sees no change, sends nothing, and the window stays parked off-screen.
The spike left a live Zen window stranded at −20000 this way. Resync requires writing a
*different* position first, then the real target — a 2-call unpark.

**Net:** park with `SLSMoveWindow` (0.002 ms, no clamp), unpark with `SLSMoveWindow` back
on-screen followed by nudge-then-target AX writes. The asymmetry is fine: parking is the
frequent operation during scrolling, unparking happens only when a column re-enters view.

---

## S3 — scripting addition: **PASS, and two comments in `yabairc` are stale**

Probed through yabai 7.1.25 with its SA loaded, as a proxy for what `weft-sa` will be able to do:

| Operation | Underlying call | Result |
| --- | --- | --- |
| `space --focus` | Dock transition | **OK** |
| `window --space` | `SLSMoveWindowsToManagedSpace` | **OK — and does not switch the focused space** |
| `window --toggle sticky` | `SLSSetWindowTags` | **OK** |
| `space --create` | Dock | **OK** |
| `space --destroy` | Dock | **OK** |
| `window --display next` | — | inconclusive, only one display attached |

The critical one — moving a window to another space *without following it* — works: window
moved from space 6 → 7 while the focused space stayed 3 throughout.

Two corrections to the assumptions in `~/.config/yabai/yabairc`:

- The comment *"macOS 26.x can't make Desktops from the CLI (`space --create` errors)"* is
  **stale**. It works on 26.5.2 / yabai 7.1.25. (Verified by creating space 8 and destroying it.)
- `space --move` to another display could not be tested with one display attached; it stays
  unverified rather than confirmed-broken.

---

## S5 — sketchybar mach port: **deferred**

`sketchybar` is installed (`/opt/homebrew/bin/sketchybar`) but not running and not registered
with launchd, so the bootstrap port could not be probed. Re-run when it is up. The fork
fallback is unaffected either way.

---

## S6 — weft draws its own borders: **works, entirely**

Measured 2026-09-10, macOS 26.5.2 / arm64. Harness: `border.swift`, plus a pixel read-back.

Every private call the native renderer needs succeeds from an ordinary,
unprivileged connection — no scripting addition, no entitlement beyond what weft
already has:

| Call | Result |
| --- | --- |
| `SLSNewWindow(cid, 2, x, y, region, &wid)` | ok |
| `SLSSetWindowResolution(cid, wid, 2.0)` | ok — backing store comes back 800×600 for a 400×300pt window, so the context is drawn in points and is retina-correct |
| `SLSSetWindowOpacity(cid, wid, false)` | ok — required, or the overlay is a filled rectangle |
| `SLSSetMouseEventEnableFlags(cid, wid, false)` | ok — click-through |
| `SLSOrderWindow(cid, ourWID, 1, theirWID)` | **ok** — the rc=1000 refusal in §11.11 applies to reordering *another app's* window, not to ordering *ours* relative to one |
| `SLWindowContextCreate` + `CGContext` stroke | ok |
| `SLSSetWindowShape(cid, wid, x, y, region)` | ok |
| `SLSReleaseWindow` | ok |

Read-back of the overlay's own backing store (`SLWindowContextCreateImage`, no
screen-recording permission needed): 6.8% of pixels painted, 99.4% of those the
stroke colour. An outline, not a fill.

Three findings that are not obvious from the symbol names:

1. **`SLSSetWindowShape`'s `(x, y)` is the window's global origin, not an offset.**
   Passing `0, 0` to "just resize" teleports the window to the corner of the main
   display until the next move. Shape and position are one call.
2. **`SLSTransactionCommit`'s return value is not an error code.** It came back as
   `1158907464`, `90381480`, `19038648` on successive runs — uninitialised. Verify a
   transaction by reading the bounds back, never by the rc.
3. **A `CGSRegionRef` handed back through an out-parameter is owned by ARC.**
   `CGSNewRegionWithRect(&rect, &region)` followed by `CGSReleaseRegion(region)` is a
   double free, and it crashes on the *second* border, not the first. The renderer
   therefore creates and releases regions in C (`BorderShim.h`) so no region ever
   crosses into Swift.

Also confirmed: an overlay is layer 0, larger than 100×100 and owned by a process
with no bundle, so it passes every filter in `WorldReader` — weft tiles its own
borders unless they are excluded by pid.

## S7 — batched window moves: **`SLSTransaction` works**

`SLSTransactionCreate` → N × `SLSTransactionMoveWindowWithGroup` →
`SLSTransactionCommit(t, 0)` moved two windows to their targets, verified by reading
the bounds back. The object is a real CF type (`SLSTransactionGetTypeID` = 80,
description `<SLSTransaction … valid>`) created at +1, so `CF_RETURNS_RETAINED` is
the correct annotation and ARC releases it.

This is what a multi-window tiling change should use: individual `SLSMoveWindow`
calls composite on whatever frame each one lands in, so the windows visibly arrive
one after another.

---

## S8 — moving a window to another desktop with SIP on: **the API refuses, the user gesture works**

Measured 2026-09-15, macOS 27.0 (26A428), arm64. Single display, 7 desktops, current 5.
Harness: `spacesip.swift` (16 probes, one subprocess each) and `dragmove.swift`.

S3 concluded weft needed a scripting addition from two probes. This asked the same
question sixteen more ways before accepting the answer.

### Every SkyLight route refuses an ordinary connection

Each probe acted on a window belonging to a disposable helper *process* — another
connection, another PSN, exactly as Safari's window is — and was verified by
re-reading `SLSCopySpacesForWindows`, never by return code.

| Family | Calls tried | Result |
| --- | --- | --- |
| Direct | `SLSMoveWindowsToManagedSpace`, `SLSAddWindowsToSpaces`+`SLSRemoveWindowsFromSpaces`, `SLSSpaceAddWindowsAndRemoveFromSpaces`, `SLSReassociateWindowsSpacesByGeometry` | no movement |
| Owner connection | the same, passing `SLSGetWindowOwner`'s cid instead of ours | no movement |
| Transactions | `SLSTransactionMoveWindowsToManagedSpace`, `…AddWindowToSpaceAndRemoveFromSpaces`, `…BatchReassociateWindowsToSpace` | no movement |
| Space ownership | `SLSSpaceAddOwner` + `SLSSpaceSetOwners`, then move | no movement |
| Drag pipeline | `SLSPackagesAddWindowToDraggingSpace` → `…AssignDraggedWindowToDestinationSpace` → `…Remove…` | no movement |
| Per-process | `SLSProcessAssignToSpace`, `SLSProcessAssignToAllSpaces` | no movement |
| Sticky | `SLSSetWindowTags`, `SLSTransactionSetWindowTags`, `SLSAddWindowsToSpaces` over every desktop | tag never set |

Three results worth more than the verdict:

1. **`rc = 0` is a lie in this area.** `SLSSetWindowTags` and both `SLSProcessAssignTo…`
   calls return `kCGErrorSuccess` and do nothing. `SLSDesktopTagBitModificationIsSupported`
   returns **true** while the tag is dropped — it reports the feature existing, not the
   caller being allowed. Verify by re-reading; never by rc. (Same lesson as S6 finding 2.)
2. **`SLSSetWindowListWorkspace` returns 1006, `kCGErrorNotImplemented`.** The pre-Spaces
   workspace API is a dead stub on 27, not a permission refusal. It is exported and gone.
3. **Several of these return void.** A first pass read `rc` from them and got `12255232`,
   `19857408`, `0xBB0000`-shaped garbage — an uninitialised `x0`, not an error code. Any
   conclusion drawn from those numbers would have been invented.

### A held mouse blocks a synthetic swipe; a bound shortcut goes through

If macOS will not move a window by API, the remaining SIP-on route is the gesture a
person uses: hold the window, change desktop, let go.

| Step | Result |
| --- | --- |
| Synthetic grab of a title bar actually drags the window | **yes** — window moved (300, 460) → (355, 497), the exact offset requested |
| Dock swipe with nothing held | **lands in ~20 ms** |
| Dock swipe while the window is held | **never lands** — with weft's own copy *and* with the shipped `dockswipe` binary, so it is the hold, not the implementation |
| Space shortcut with nothing held | **switches** |
| Space shortcut while the window is held | **switches, and the window travels with it** — desktop 5 → 6, window reported on [6] |

So Dock ignores a *gesture* while a drag session owns the event stream, but a bound
keyboard shortcut still reaches it, and the dragged window follows exactly as it does
for a human.

**The shortcut cannot be assumed.** "Move left/right a space" are symbolic hotkeys 79
and 81; on this Mac they are remapped to ⌘⌥H / ⌘⌥L, and a posted ⌃→ did nothing. An
implementation has to read `com.apple.symbolichotkeys` the way
`SpaceControl.missionControlSwitchShortcuts()` already does for ⌃1–⌃9 (118–126, all
`enabled = 0` here) and use whatever is actually bound — or report that none is.

### Sticky has a different SIP-on route

Dock's own per-application assignment is reachable through Accessibility: the Dock item's
`AXShowMenu` yields an `Options` submenu whose items are exactly
`Assign To`, `All Desktops`, `This Desktop`, `None`. Per-application rather than per-window.

**It works**, and it does retag the windows:

```
before assignment:  window 1250 on [5]              (1 desktop)
after assignment:   window 1250 on [8, 7, 6, 4, 5]  (5 desktops)
```

It took three attempts to establish, and the first two failures were both instrument
error rather than mechanism failure — which is the running theme of this section:

1. Judged by `SLSCopySpacesForWindows` against a window that already existed, then by
   `SLSWindowIsOnCurrentSpace`, which returns false for a window provably on the current
   desktop. It fails its own control; whatever it means, it is not its name. Presence is
   read from `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` instead — public, and it
   passes the control.
2. The probe app was an unbundled process. Dock keys this assignment to a bundle
   identifier, so there was nothing to key it to and the menu item ticked against
   nothing. A minimal `.app` with a `CFBundleIdentifier` behaves completely differently.

So sticky is available on macOS 27 with SIP on, per application, and persists. weft does
not drive it: the menu is a synthetic click into another process's UI, and per-application
is a different shape from the per-window verb `sticky` implies.

### Harness caveats, recorded because they nearly became findings

- The first run judged per-process assignment against a window that already existed.
  Those calls govern where an application's *next* window opens; the rewrite has the
  helper open a second window after the call and measures that one.
- A probe in the ownership or transaction family moved the current desktop from 5 to 6
  mid-run. Which one is unattributed — re-running to find out costs another desktop
  switch — so treat `SLSSpaceAddOwner`/`SLSSetOwners` as having side effects.
- `dockswipe list` read immediately after a swipe reports the pre-commit desktop. Reads
  need a settle of ~1 s, or a landing wait, before they mean anything.

### Confirmed in weft's own code

`SpaceControl.moveWindowToSpace` → `DragMove`, run against a window the harness created:

```
window 1223 on [5]; moving to desktop 8
capability: moveWindowToSpace=true
returned true; window now on [8]
user's desktop: started 5, now 5
```

Three desktops in one call, so the multi-press path works where it counts, and the user
was left on the desktop they started on without the harness having to correct anything.
The check ran from a temporary executable target rather than from `weftd`, because
starting the daemon would have tiled every window on the machine to answer one question.

### …and then it failed in the shipped daemon (2026-09-16)

Reported after installing 0.9.1: `space move-window` "just switches to the new space
slowly with animation, it is not moving the window there". The animation is the tell —
that is the Mission Control shortcut firing with **nothing held**.

Two hypotheses, the first wrong:

1. *The grab misses a title bar.* Testable, and false. `spikes/dragmove keywindow <wid>`
   grabs a real window and reports whether it moved under the opening nudge, before any
   keystroke goes out. Against Mattermost (an Electron window, 1710×1074): `window MOVED
   — held`, the window travelled 7 → 5, was carried back, and the desktop was restored.
   The mechanism is fine on real windows.
2. *weft fights its own drag.* The difference between that run and the user's is that
   **weftd was running for theirs**. A carry produces exactly the notifications a user
   drag does, so weft reacts to it:
   - `.windowMoved` → `applier.isEcho` is false (a dragged frame never matches the one
     weft last asked for) → `scheduleDragSettleApply()`, which re-applies the layout
     **150 ms** later;
   - each desktop change during the carry → `checkSpaceChanged()` → sweep and re-apply.

   Either one writes an AX frame to the window being held, and an AX move during a drag
   ends the drag session: the window is dropped where it stands and the remaining
   keypresses change desktop carrying nothing. Exactly the report.

Fix: `DragMove.isCarrying`, held for the whole operation including the desktop changes at
both ends, checked by `scheduleDragSettleApply`, `checkSpaceChanged` and
`applyCurrentSpace` — the last as the funnel, because the path that has not been traced
yet is the one that would drop the window.

### Border theories that were wrong, recorded so they are not re-run

The same report said borders were visibly broken — a ring around no window at all. Two
confident explanations were produced and both were refuted by measurement:

- *A fullscreen window with a monstrous frame.* A Zen window measured 3824×2130 at
  (−1055, −2130), which looks absurd until the displays are read: the second display is
  **3840×2160 at (−1063, −2160)**, a 4K monitor above and left of the built-in. The
  window is an ordinary maximised window on it. `spikes/spacetype.swift` also reports no
  window larger than every display.
- *A fullscreen space weft fails to filter.* `isFullscreen` is `type == 4`, and the space
  reported 0 — but so does **every** space on this machine, and the dict from
  `SLSCopyManagedDisplaySpaces` agrees with the function everywhere. Nothing is
  misreported.
- *Negative-origin display mapping.* `BorderRenderer.readScreens()` converts AppKit's
  bottom-left frames with `primaryHeight - f.maxY`; for the 4K display that is
  `1112 − 3272 = −2160`, matching `CGDisplayBounds` exactly. `Frame.contains` handles
  negative coordinates correctly.

**Resolved 2026-09-17 — DESIGN §22.** It was none of these, and the tell was in a
later report: it happened while *staying on one desktop*, opening and closing windows.
The renderer was drawing each ring around the frame weft had **asked** the window for,
and `applyFrames` is fire-and-forget — so every ring was around a rectangle its window
had not reached yet, for anywhere from half a millisecond to never. Opening or closing
a window re-slots every sibling at once, which is why those were the moments it showed.
Geometry now comes from `SLSGetWindowBounds` on every pass; the layout only says which
windows get a border.

---

## S9 — emulated workspaces: **every app parks, and the WindowServer does it in 0.2 ms**

Measured 2026-09-18, macOS 27.0, arm64. Single display, 7 desktops, 5 windows.
Harness: `virtual.swift`, visiting each desktop in turn so every application is asked
while its window is the one on screen.

The question is whether weft could stop tracking native Spaces and emulate them the way
AeroSpace does — one native Space, every window on it, and a workspace switch is windows
moved off screen and back. It is not asked for its own sake. Most of `SpaceControl`,
`DockSwipe`, `DragMove`, `SpaceShortcut` and the three stacked heuristics in
`checkSpaceChanged` exist only because the WindowServer will neither move a window
between desktops (S8) nor say reliably which desktop is showing. If windows can be
parked, that entire layer is deletable.

Two things decide it, and neither can be reasoned out — they are properties of the
applications on the machine.

### Does the application accept being put off screen?

| app | kind | parks to | still visible | stayed 1s | restored |
| --- | --- | --- | --- | --- | --- |
| Happ | VPN client | (1709,1080) | 1×32pt | yes | yes |
| Zen | browser | (1709,1080) | 1×32pt | yes | yes |
| Ghostty | terminal | (1709,1080) | 1×32pt | yes | yes |
| Finder | AppKit | (1709,1060) | 1×52pt | yes | yes |
| T3 Code | Electron | (1709,1080) | 1×32pt | yes | yes |

**5 of 5, through Accessibility, including the Electron app and the terminal that cannot
be carried between desktops at all.** None crawled back, all restored to the exact pixel.

**S4's "AX clamps parking" is direction-dependent, and that is why this works.** S4 parked
to negative x and was clamped to −(width − 40): macOS keeps 40px of a window reachable.
Parking into the bottom-**right** corner is not clamped the same way — the window's left
edge lands on the pixel asked for, leaving 1pt of width on screen. The vertical *is*
clamped, by 31–51pt, because macOS will not put a title bar below the bottom of the
screen. A sliver always remains, exactly as AeroSpace documents; here it is one point wide.

### What does a switch cost?

| method | 5 windows | per window | landed | app knows |
| --- | --- | --- | --- | --- |
| AX `setPosition` | 148 ms | 30 ms | 1×32pt visible | yes |
| `SLSMoveWindow` | **1 ms** | **0.2 ms** | **1×1pt visible** | no |

The WindowServer path is 150× faster, lands on the exact pixel because no application is
consulted and so none can clamp, and restored 5 of 5 exactly. S4's nudge caveat does not
bite here: a park and an unpark that both go through `SLSMoveWindow` leave the app's own
idea of its position untouched throughout, so it is consistent again the moment the
window is back. The nudge is only needed when the two methods are mixed.

A workspace switch is bounded by the machine's *total* window count rather than any one
desktop's, since every window lives on one native Space. At 0.2 ms a window, thirty
windows is 6 ms — against the ~500 ms of animation a native Space switch costs today.

### What this does not answer

- **Mission Control, ⌘-Tab and the Dock** with every window piled onto one native Space.
  AeroSpace's own guide calls Mission Control unusable without "Group windows by
  application" turned on, and that is a change weft would be imposing on the user.
- **Native fullscreen**, which creates its own Space and has no place in this model.
- **Long parks.** These windows were off screen for ~1.2 s. An application parked for an
  hour may behave differently — timers, occlusion state, `NSWindowOcclusionState` driving
  render throttling in Electron and browsers.
- **Crash recovery.** A daemon that dies with windows parked strands them at a sliver.
  weft has the primitive already (`AXApplier.restore`, the S4 nudge) and the harness
  writes a state file for the same reason, but nothing wires it to a crash yet.
- **Five windows on one machine.** Fifty windows across a dozen applications is the
  sample that would settle it.

---

## S10 — the bridged move operation: **another process's window moves, SIP on, ~10 ms**

Measured 2026-10-09, macOS 27.0.1 (26A434), arm64. Two displays: four desktops on the
first, one on the second. Harness: `bridgedmove.swift`.

S8 did not try this route. yabai 7.1.25 (asmvik/yabai#2788) moves windows with it:

```
op = [[SLSBridgedMoveWindowsToManagedSpaceOperation alloc] initWithWindows:wids spaceID:sid]
SLSPerformAsynchronousBridgedWindowManagementOperation(op)
```

The perform function is a C++ static, `__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation`.
`dlsym` does not see it. Walking SkyLight's `LC_SYMTAB` in memory does, the way yabai's
`macho_find_symbol` does.

Same rules as S8: a helper window in its own process with `.regular` policy, judged only by
re-reading `SLSCopySpacesForWindows`, the user's desktop checked before and after.

| Move | Result |
| --- | --- |
| Same display, desktop 78 → 81 | `[78] → [81]`, **10.2 ms** |
| Back, 81 → 78 | `[81] → [78]`, **6.3 ms** |
| Cross-display, 78 → 344 (the other display's current desktop) | `[78] → [344]`, **15.4 ms** |
| Back, 344 → 78 | `[344] → [78]`, **10.4 ms** |

The user's current desktop did not change in any row. The perform call's return value is
a pointer-shaped number (`503770022048`) and means nothing, the same lesson as S8 finding 3.

What this changes: the first of WORKSPACES.md's two reasons for leaving native desktops,
"it will not move another app's window between desktops", is false on 27.0.1. A move is
one call, asynchronous, landing in ~10 ms, with no title bar, no held mouse and no
desktop animation, so the Ghostty case is no longer special.

What it does not settle:
- **Fragility.** A non-exported C++ static found by symbol-table walk is the most fragile
  dependency weft would have. It has to be resolved at launch, self-tested once by a
  read-back like this one, and fall back to `DragMove` when absent.
- **The window's frame on a cross-display move.** Only membership was read. Whether the
  frame follows to the other display or must be set afterwards is untested.
- **Real applications.** One helper window. Electron, a browser, a title-bar-less
  terminal and a fullscreen-adjacent window still need a row each:
  `./bridgedmove move <wid> <n>`.
- **The second reason**, knowing which desktop is showing, is untouched by this.

---

## S11 — the rest of the bridged family: **switch yes, create no, frames follow**

Measured 2026-10-09, macOS 27.0.1 (26A434), arm64, same two displays as S10
(display 1: desktops 3, 76, 78, 81; display 2: 344). weftd not running.
Harness: `nativeops.swift`. Helper windows only; judged by read-back, and the
switch rows by a screenshot taken mid-probe as well.

SkyLight has ~90 `SLSBridged*Operation` classes. Asynchronous ones go through
S10's perform function; synchronous ones (those returning a result) through
`__ZL54_SLSPerformSynchronousBridgedWindowManagementOperationP46SLSSynchronousBridgedWindowManagementOperation`,
also a non-exported static found by the same symbol-table walk.

| Probe | Result |
| --- | --- |
| Batch move, 5 windows in one operation | all on the target desktop in **7.1 ms**, back in 3.6 ms |
| Cross-display move | **the frame follows**: (200,580) on the built-in → (544,−2130) inside the 4K display; back restores (200,580) exactly |
| AX write to a window on a desktop not showing, through an element captured while it was visible | **applied** in 2.5 ms, window **stays** on the hidden desktop, user's desktop unchanged. The app's `kAXWindows` is empty meanwhile (S0 again) |
| `SpaceCreate` (sync) | returns a `SpaceIDResult` with an id, but no display gains a desktop, Dock's `com.apple.spaces` never lists it, and `SLSSpaceGetType` on it is 3 — which it also returns for id 99999. **Nothing observable is created** |
| `MoveManagedSpaceToDisplayIndex` on that id | nothing |
| `SpaceDestroy` | unjudgeable (nothing to destroy); not tried on a real desktop |
| `AddWindowsToSpaces` over every desktop (sticky) | **refused** — window stays on one desktop. The bridge is not a blanket pass |
| `ManagedDisplaySetCurrentSpace` alone | WindowServer reports the new desktop in 14–29 ms, **but the screen does not change**: the old desktop's windows stay on glass and two apps' menus draw over each other. A desync, not a switch |
| `ShowSpaces([to])` + `HideSpaces([from])` + `SetCurrentSpace` | **a clean switch** in 16–21 ms, two desktops away in one step, no animation; target's windows paint, its app takes the menu bar, nothing of the old desktop left on screen |
| Dock agreement after either switch | a Dock swipe afterwards steps from the *new* desktop, so the Dock's notion of current follows |
| `SLSManagedDisplayIsAnimating` | **never true**, polled at 1 ms through a Dock swipe and a bridged switch. Useless for those; a finger swipe is untested |

What this changes:
- Moving windows is no longer the hard part; S10 plus the batch and the
  cross-display rows close it. weft still writes the tile frame afterwards,
  but the window lands on the right display on its own.
- **A desktop can be laid out before it is shown**, provided weft holds an AX
  element for each window on it — so a switch can be paint-only.
- Switching has a route that is neither a synthetic gesture nor a keystroke:
  the show/hide/set-current triple, which is the sequence yabai's scripting
  addition used to run inside Dock. It must be run as a triple; set-current
  alone corrupts the screen.
- **Desktops cannot be created or destroyed.** The user owns the desktop
  count.

Still open: the triple on the second display and with a fullscreen space in
the list; Mission Control opened right after a triple; a finger swipe against
`IsAnimating`; real applications for the move (Ghostty without a title bar,
Zen, an Electron app); `ProcessAssignToAllSpaces` with a bundled helper.

---

## S12 — real applications, a finger swipe: **moves hold; the cross-display frame is not weft's to trust**

Measured 2026-10-09, macOS 27.0.1, same two displays, weftd not running;
spikes 4 and 5 by the agent, the rest by the maintainer. Harness:
`nativeops.swift` (`windows`, `moveto`, `watch`, `switch … showhide stay`,
`scale`, `tri`).

| Window | Move | Result | Frame |
| --- | --- | --- | --- |
| Ghostty, `macos-titlebar-style = hidden` | 78 → 81 → 78 | **5.1 / 4.6 ms** | unchanged, (0,38) 1710×1074 |
| Zen, on the showing desktop | 76 → 78 → 76 | **5.0 / 8.5 ms** | unchanged |
| T3 Code (Electron), 4K → built-in | 344 → 76 | **3.9 ms** | (1039,−1796) → **(1709,1080)**: the built-in's bottom-right corner, one point on screen |
| T3 Code, built-in → 4K | 76 → 344 | **5.2 ms** | (0,38) → (1152,−2130), inside the 4K display |

**The window with no title bar moves like any other**, which was the case S8
could not do at all.

**The cross-display row matters more than its timing.** macOS put T3 Code at
exactly the corner weft 0.9.21 parks windows in (S9's `(1709,1080)`). The
likely reason is that macOS restores a window's last position on the display
it arrives on, and that position was a park spot. S11's helper window, which
had no history, landed inside the display. In either case, after a
cross-display move the frame is whatever macOS remembers, so weft has to set
it every time, for floating windows as well as tiled ones.

**Finger swipes:** four swipes on the built-in display over ~6 s. The
current-space read changed once per swipe, and `SLSManagedDisplayIsAnimating`
**never reported true**. It cannot tell weft when a swipe has finished. When
the read changes relative to the end of the animation is not measured.

**Mission Control after a triple switch:** the switch landed in 17.7 ms. The
target's 4 windows were on screen and none from the old desktop. Mission
Control opened on desktop 1 and agreed with the switch. macOS 27 marks no
"current" desktop in the strip, so there was no highlight to check.

**Rendering and input after a move:** Ghostty and Zen both drew normally and
took typing on the desktop they were moved to (confirmed by eye).

**Spike 5, scale: 30 windows in 10 processes** (`./nativeops scale 10`, helper
windows only, 3 per process). Every move judged by reading back each window's
desktop; 10 rounds per row, there and back.

| Batch | Lands (median / max) | Failed |
| --- | --- | --- |
| 1 operation, 30 windows, same display | 20–23 / 29 ms | 0 of 20 |
| 3 operations × 10, three desktops | 22–24 / 27 ms | 0 of 20 |
| 10 operations × 3, one per process | 22–23 / 29 ms | 0 of 20 |
| 1 operation, 30 windows, other display's hidden desktop | 20–22 / 24 ms | 0 of 20 |
| 2 operations × 15, one per display | 22–24 / 32 ms | 0 of 20 |

One operation, same display, against batch size (median, all arrived):

| Windows | 1 | 3 | 5 | 10 | 20 | 30 |
| --- | --- | --- | --- | --- | --- | --- |
| ms | 4.9 | 5.2 | 8.6 | 13.2 | 18.6 | 23.9 |

- **Every window arrived, every time** (200 batched moves). Windows from ten
  processes in one operation move as well as one process's windows.
- **~10 ms holds up to about ten windows, not thirty.** The cost is about
  4 ms plus 0.65 ms per window, and the windows of one batch arrive together
  (the first lands about 2 ms before the last). How the windows are split into
  operations makes no difference: one, three or ten operations for 30 windows
  all take ~22 ms.
- After a cross-display batch all 30 frames were inside the target display,
  and back on the main display after the return (helper windows have no
  remembered position there; S12's T3 Code row still applies).
- A read-back pass over 30 windows costs 1.5 ms, so a per-window verify is
  affordable.
- The user's desktop did not change in any row.

For the design: a single `move-window` stays at ~5 ms, inside its budget.
Only batches of many windows (spread, migration, rules at login) go past
10 ms, and those are not per-keystroke. "One operation per destination
desktop" stands; nothing is gained or lost by splitting.

**Spike 4, the triple on the second display and past a fullscreen Space**
(`./nativeops tri <display> <n|s<sid>> [docksync]`). The 4K now has two
desktops (344, 417); TextEdit was put in native fullscreen on the built-in,
whose list became `3 76 78 81 425(fullscreen)`. Each row is judged by the
current-space read-back, the on-screen window list, the other display's
current space, and a screenshot of both displays taken 0.6 s after landing.

| Display | Switch | Read-back | Screen | Dock |
| --- | --- | --- | --- | --- |
| 4K | 344 → 417 (empty) | 30.6 ms | empty desktop, Finder's menu bar, nothing left of 344 | a swipe left afterwards lands on 344: **in sync** |
| 4K | 344 → 417 | 22.4 ms | empty desktop | — |
| 4K | 417 → 344 | 31.8 ms | Ghostty, T3 Code, Linear back; Ghostty's menu bar | — |
| built-in | **fullscreen 425 → desktop 1 (3)**, four positions | 31.5 ms | desktop 1's app, its menu bar, nothing of TextEdit | a swipe right afterwards lands on 76: **in sync** |
| built-in | 76 → 81, fullscreen Space in the list | 28.0 ms | empty desktop, Finder's menu bar | — |
| built-in | 81 → fullscreen 425 (restoring) | 13.7 ms | TextEdit fullscreen as before | — |

- **The triple works on the second display and with a fullscreen Space in the
  list**, including out of a fullscreen Space, which is what ⌥N does when
  pressed in a fullscreen app. The other display's current space never
  changed, and nothing from the old space was left on screen in any row.
- **Timing is slower than S11's 16–21 ms.** Three of six landed at
  30.6–31.8 ms, just over NATIVE.md's 30 ms switch budget, before any verify.
  Six samples; not enough to say whether the second display or the
  fullscreen Space costs time, or whether S11 was simply a quiet moment.
- **"The target's windows are on screen" needs a narrower definition.** Each
  of three rows had a window on the target desktop that was not on screen
  after a correct switch: Stats' ordered-out popovers and JankyBorders'
  overlay. They are not on screen when that desktop is shown by any means.
  A verify over every window on the desktop would have failed a good switch
  and turned the triple off. The verify must count only windows weft manages
  (tiled or floating, ordinary layer, not ordered out).

Both displays were back on their starting spaces after the probe.

---

## Design changes this forces

1. **Discovery moves off AX entirely** (S0). WindowServer for enumeration, AX captured at
   window-creation time and cached. New cold-start caveat to document.
2. **Parking switches from AX to `SLSMoveWindow`** (S4), plus a nudge-then-target unpark.
3. **Scroll fast path via `SLSMoveWindow` is rejected** for visible windows (S2); AX
   position-only remains the path, at 0.12 ms p50 — fast enough that it was never the problem.
4. **Frame-set cost revised** to ~2.5 IPCs average (S1); verify step is load-bearing.
5. **`space --create`/`--destroy` are available**, not broken (S3) — the capability probe can
   report them as working on this build.
6. **Borders move in-process** (S6). JankyBorders becomes optional rather than the
   only option, and the borders weft draws are the ones weft is managing — a
   menu-bar popover never gets one, because it was never in a layout.
7. **Multi-window moves go through one transaction** (S7), so a retile is one
   compositor frame rather than one per window.
8. **`space move-window` and `sticky` do not need a scripting addition** (S8), and so
   weft does not need one at all. Moving a window is hold + bound space shortcut +
   release, read from the user's own symbolic hotkeys; sticky is Dock's per-application
   "All Desktops" through Accessibility. Both work with SIP on, which retires weft-sa
   before it was written — along with the Dock byte-pattern table §11 calls the largest
   ongoing maintenance cost in the project.
9. **Emulated workspaces are open to weft** (S9), and this is a decision rather than a
   change. Every window on the machine parked off screen and came back, and the
   WindowServer does it in 0.2 ms a window — so the native-Space layer, which is most of
   the complexity in the daemon and the source of the focus and current-space bugs, could
   go. What it costs is macOS's own window UI: Mission Control, ⌘-Tab and the Dock would
   see every window on one Space. Nothing here settles that trade; it establishes that
   the trade is available.

## S13 — WindowServer window events (2026-12-31, macOS 27.0.1, SIP on)

`spikes/wsevents.swift`. `SLSRegisterConnectionNotifyProc` from an ordinary
connection, about another process's window. Delivered on the main run loop.

| event | payload | needs `SLSRequestNotificationsForWindows` |
|---|---|---|
| 1325 joined a desktop | desktop u64, window u32 | no |
| 1326 left a desktop | desktop u64, window u32 | no |
| 815 ordered in, 816 ordered out | window u32 | yes |
| 806 moved, 807 resized, 804 closed | window u32 | yes |

`orderOut` and a kept `close` send 816 only; the window keeps its desktop and
leaves the public window list. A swipe or Mission Control sends 815 and then
816 for the windows of every desktop.

## S14 — Another app's window on a private space (2026-12-31, macOS 27.0.1, SIP on)

`SLSSpaceCreate` from an ordinary connection returns a space (type 3). A bridged
move of another app's window to it is submitted and does nothing: 250 ms later
the window still reads back on its desktop and is on screen. So a private space
cannot hide a window; hiding the app or minimising the window can.

## S15 — Pictures of windows on hidden desktops (2026-12-31, macOS 27.0.1)

`CGWindowListCreateImage` (by symbol; its header is gone) and
`SLSHWCaptureWindowList` both return a real picture of a window on a desktop
that is not showing, 10 to 13 ms at full Retina size. Needs Screen Recording.
