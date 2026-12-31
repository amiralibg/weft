// weftd — M2: core serial queue + observers + event bus + socket loop.
//
// Flow (§3):
//   observers ──→ core.async ──→ reduce/resync ──→ applyQueue → AXApplier
//   socket bg queue → Command parse → core.sync reduce → applyQueue → reply
// AX never runs on the core queue; the bus fans out on .utility.

import AppKit
import CoreGraphics
import Foundation
import WeftConfig
import WeftCore
import WeftInput
import WeftIPC
import WeftPlatform

final class Daemon: @unchecked Sendable {
    /// Owns `spaces` and the per-window metadata below. Held for the duration
    /// of dictionary mutations and nothing else: **no AX, no SLS sweep, no
    /// frame apply may run here** (§3, "the one rule that makes this fast").
    /// Every keybind takes `core.sync`, so anything slow on this queue is
    /// latency the user feels on every keypress.
    private let core = DispatchQueue(label: "weft.core")
    private let coreKey = DispatchSpecificKey<UInt8>()
    private let applyQueue = DispatchQueue(label: "weft.apply", qos: .userInitiated)
    private let layoutSaveQueue = DispatchQueue(label: "weft.layout-save", qos: .utility)
    /// `WEFT_TRACE=1` puts every bus event in the log. Off by default: it is
    /// a write syscall per event, and the events are the noisiest thing weft
    /// does.
    static let traceEvents = ProcessInfo.processInfo.environment["WEFT_TRACE"] == "1"
    /// Serializes keybind commands. The tap callback must never block (§6),
    /// and handleCommand blocks (core.sync + apply wait) — so input lands
    /// here and runs off the tap thread, in press order.
    private let incoming = DispatchQueue(label: "weft.incoming")
    /// Observer events and world resyncs. Serial, off-core: reading the
    /// WindowServer, binding AX elements and applying frames all happen here,
    /// touching `core` only for the microseconds of the state swap.
    private let syncQueue = DispatchQueue(label: "weft.sync", qos: .userInitiated)
    private let applier: AXApplier
    private let hub = SubscriberHub()
    private let bus = EventBus()
    private let observers = ObserverSet()
    /// The WindowServer's own window events, and whether they have proved
    /// themselves. The trust is touched only from `syncQueue`.
    private let serverEvents = ServerEventSource()
    private var serverTrust = ServerEventTrust()
    /// Windows reported off screen, waiting out `orderedOutSettle`.
    private var orderedOut: Set<WindowID> = []
    private var pendingOrderedOut: DispatchWorkItem?
    /// A sweep's layout is waiting for the mouse button to come up.
    private var waitingForRelease = false
    /// The 0.9.21 park ledger, read once at startup to bring back anything an
    /// older weft left off screen. weft no longer parks; the ledger goes in
    /// the release after this one (NATIVE.md, "Persistence").
    private let parker: Parker
    /// Held while a switch decides and performs a desktop switch, so a switch
    /// from a keybind and one from the sync queue (focus) do not interleave.
    private let visibility = NSRecursiveLock()
    /// The private routes this macOS build passed (NATIVE.md, "Self-tests
    /// and degradation"). Set once the launch self-test is in; until then
    /// nothing bridged runs. Under `routesLock`.
    private var routesLocked: NativeRoutes?
    private let routesLock = NSLock()
    /// A bridged switch failed its per-call verify: the triple is off for the
    /// rest of this launch, and switches go by Dock swipe.
    private var bridgedSwitchOffLocked = false
    /// Debounced handling of a display reconfiguration storm.
    private var pendingDisplaySettle: DispatchWorkItem?
    private let input = InputManager()
    /// Per-space tiling + labels (M4). Single-space `State` values are built
    /// on demand from the current space's tree for the pure reducer.
    private var spaces = SpaceState()
    private var pids: [WindowID: Int32] = [:]
    private var appNames: [WindowID: String] = [:]
    private var windowTitles: [WindowID: String] = [:]
    private let bordersBridge = BordersBridge()
    private let sketchybarBridge = SketchybarBridge()
    /// Usable rect per display uuid (top-left origin, menu bar + Dock already
    /// excluded), and the display uuids west→east. Refreshed on every sweep
    /// and on display reconfiguration. Written from the sync queue and read
    /// from the core queue and the command path, hence the lock — this used
    /// to be one `Frame` for the whole machine.
    private var screensByUUID: [String: Frame] = [:]
    private var displayOrder: [String] = []
    private let screensLock = NSLock()
    private var manualFloat: Set<WindowID> = []
    /// Where each hand-floated window was when it was last put back into the
    /// layout. Floating it again restores that geometry instead of re-centring
    /// it, so `float toggle` is a toggle rather than a reset. Pruned with the
    /// rest of the per-window tables on every sweep.
    private var floatFrames: [WindowID: Frame] = [:]

    private struct DragState {
        var windowID: WindowID
        var button: MouseButton
        var startPoint: CGPoint
        var lastPoint: CGPoint
        var startFrame: Frame
        var isFloating: Bool
        /// The border being dragged, when this is a bare border drag.
        var divider: Divider?
        /// Everything this gesture changes is one step to undo.
        let run = LayoutHistory.Run(id: "drag \(DispatchTime.now().uptimeNanoseconds)", gap: .infinity)
        /// Motion seen since the last resize step was emitted.
        ///
        /// A tiled resize is quantised — it only fires past a threshold — and
        /// the threshold used to be applied to a single drag event's delta and
        /// the remainder thrown away. A normal mouse reports one to five
        /// points per event, so nothing ever cleared the bar: resizing a tiled
        /// window by dragging did nothing at all unless you flicked the mouse.
        /// Carrying the remainder makes a slow drag resize smoothly and a fast
        /// one behave as it always did.
        var pendingX: Double = 0
        var pendingY: Double = 0
        /// Whether this gesture has actually written a frame. A press that
        /// moved nothing has nothing to flush and nothing to announce.
        var movedGeometry = false
        /// A tiled window being carried with the modifier held: it follows
        /// the pointer, and the other windows make room for it.
        var carrying = false
        /// What they show, and the desktop they are on.
        var live: (drag: LiveDrag, sid: SpaceID)?
    }
    private let dropPreview = DropPreview()
    /// Points a carried tile must travel before it lifts out of its slot, so
    /// a modifier-click that wobbles does not move anything.
    private static let carryThreshold: Double = 6
    private var currentDrag: DragState?
    /// Points of accumulated drag before a tiled resize step is emitted.
    ///
    /// Two, not eight. Eight was chosen to keep the command rate down when
    /// every step meant a string round trip and an unthrottled frame write;
    /// the drag path now skips the parser and coalesces its writes, so the
    /// only thing the threshold still costs is visible stepping. At 2pt a
    /// drag tracks the cursor.
    private static let resizeStep: Double = 2
    /// Borders between tiled windows on the visible spaces, for hit-testing a
    /// bare mouse-down. Written on the sync/apply paths, read on the incoming
    /// queue; the tap gets its own copy of just the rectangles.
    private var dividerZones: [Divider] = []
    /// Where stack members peek out behind the front one, on the visible
    /// spaces. Published to the tap as bare rects; kept here with the member
    /// each belongs to, so a claimed click can be resolved. Under
    /// `dividerLock`, alongside the divider zones it is refreshed with.
    private var stackPeekZones: [StackPeek] = []
    private let dividerLock = NSLock()

    /// Whether Accessibility was already granted when this process started.
    ///
    /// A grant that arrives afterwards flips `AXIsProcessTrusted()` to true,
    /// and every AX call still fails: the app connections this process opened
    /// while untrusted stay untrusted for its lifetime. So weft comes up
    /// looking healthy — green permissions, no errors — and cannot move a
    /// window until it is restarted, which nothing told the user to do. This
    /// is the flag that lets the Setup window put a button in front of them
    /// instead.
    private let launchedTrusted = AXIsProcessTrusted()

    init?() {
        // Hiding falls back to Accessibility when the WindowServer move fails
        // its self-test; the two share one applier and its per-app queues.
        let applier = AXApplier()
        self.applier = applier
        self.parker = Parker(fallback: AXParkMover(applier: applier))
        core.setSpecific(key: coreKey, value: 1)
        let layout = SpaceControl.displayLayout()
        guard !layout.isEmpty else {
            fputs("weftd: no display found\n", stderr)
            return nil
        }
        self.screensByUUID = Dictionary(uniqueKeysWithValues: SpaceControl.tilingAreas(layout))
        self.displayOrder = layout.map { $0.uuid }
        loadConfigFile(initial: true)
        applier.liveAnimator.enabled = currentConfig().general.placementAnimation
        applier.liveAnimator.stiffness = currentConfig().general.placementStiffness
        bus.sink = { [hub, weak self] event in
            // Encode only if somebody is listening. `hub` is the `weftctl
            // subscribe` fan-out, and the trace is off unless asked for:
            // writing a JSON line to the log file for every focus change and
            // every window move is a synchronous file write on a path that
            // fires dozens of times a second, and the file it grows is one
            // nobody reads until something is already wrong.
            if hub.hasSubscribers || Daemon.traceEvents,
               let data = try? JSONEncoder().encode(event),
               let line = String(data: data, encoding: .utf8)
            {
                hub.broadcast(line)
                if Daemon.traceEvents { fputs("event \(line)\n", stderr) }
            }
            guard let self else { return }
            // Both consumers below are opt-in, and the summary costs a
            // core-queue hop on every flushed event. Skip it when neither
            // would read it.
            let integrations = self.currentConfig().integrations
            let bordersWantColour = integrations.borders.enabled
                && (!integrations.borders.activeColor.isEmpty || !integrations.borders.modeColor.isEmpty)
            guard integrations.sketchybar.enabled || bordersWantColour else { return }
            let state = self.currentStateSummary()
            self.sketchybarBridge.trigger(event: event.kind.rawValue, state: state)
            if let lk = state.layout {
                self.bordersBridge.updateColor(layout: lk, mode: state.mode, config: self.currentConfig().integrations.borders)
            }
        }
        // The first sweep is NOT run here.
        //
        // It reads the whole WindowServer and does two rounds of AX work, and
        // until it returned nothing else in `main` had run — so the socket did
        // not exist yet. Everything that talks to weftd (`weftctl`, and the
        // menu-bar app's reconnect loop) got connection-refused for the whole
        // of it and reported the engine as down, which is most of what a
        // restart *feels* like. `main` starts the listener and then calls
        // `start()`.
        observers.onEvent = { [weak self] event in
            guard let self else { return }
            // Off-core (was core.async): handling an event reads the whole
            // WindowServer and can apply frames, which must never block the
            // queue every keybind synchronises on.
            syncQueue.async { [weak self] in self?.handleObserverEvent(event) }
        }
        observers.start()
        let hears = serverEvents.start { [weak self] event in
            guard let self else { return }
            syncQueue.async { [weak self] in self?.handleServerEvent(event) }
        }
        if !hears { fputs("weftd: no window events from the WindowServer on this macOS — asking each app instead\n", stderr) }
        // Seed it, or the first check reads a difference against an empty
        // dictionary and spends a full sweep re-discovering the desktop the
        // startup sweep just finished with.
        let seeded = SpaceControl.currentSpaceByDisplay()
        actedSpacesLock.withLock { actedSpacesLocked = seeded }
        watchCurrent()
        startConfigWatcher()
        // Input last, and off the init path: tap creation can stall for
        // seconds in TCC when permission is missing, and daemon startup
        // (socket, observers, initial tile) must never wait on it.
        // Keybinds simply start working a few seconds later when granted.
        input.onCommand = { [weak self] command in self?.postCommand(command) }
        input.onModeChange = { [weak self] mode in
            self?.bus.emit(DaemonEvent(kind: .modeChanged, mode: mode))
            fputs("weftd: mode \(mode)\n", stderr)
        }
        input.updateMouseModifier(currentConfig().general.mouseModifier)
        input.setBorderDragEnabled(currentConfig().general.mouseBorderResize)
        WorldReader.manageMenubarApps = currentConfig().general.manageMenubarApps
        input.onMouseGesture = { [weak self] gesture in
            self?.handleMouseGesture(gesture)
        }
        input.onSecureInputBlocking = { [weak self] in
            fputs("weftd: secure input is on — macOS is withholding keystrokes from weft's keybinds\n", stderr)
            self?.bus.emit(DaemonEvent(
                kind: .commandFailed, title: "secure-input",
                message: "An app has secure input on (a password field, or a terminal's Secure Keyboard Entry), "
                    + "so macOS is hiding keystrokes from weft. Shortcuts work again once it ends."
            ))
        }
        // The tap can come up long after launch, when the user grants Input
        // Monitoring with weftd already running. It starts from `.default`
        // with whatever keymap `init` handed it, so re-apply the config that
        // is current by then — a reload may have replaced it in the meantime.
        input.onTapInstalledLate = { [weak self] in
            guard let self else { return }
            let cfg = self.currentConfig()
            self.input.updateKeymap(cfg.keymap)
            self.input.updateMouseModifier(cfg.general.mouseModifier)
            self.input.setBorderDragEnabled(cfg.general.mouseBorderResize)
            self.syncQueue.async { [weak self] in self?.refreshDividerZones() }
            fputs("weftd: input tap installed late — keybinds are live\n", stderr)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t0 = Date()
            let ok = self?.input.start() ?? false
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            fputs(
                "weftd: input tap \(ok ? "installed (mode default)" : "denied — grant Input Monitoring; socket still live") [\(ms)ms]\n",
                stderr
            )
            if !ok {
                self?.requestInputAccess(reason: "tap denied at startup")
            }
            self?.startTapWatch()
        }
    }

    /// Keeps the event tap alive for the life of the daemon.
    ///
    /// A tap that failed at startup — Accessibility not granted yet, or TCC
    /// still settling after a login or an OS update — was only ever retried
    /// when something queried permissions, which in practice meant only while
    /// WeftBar was running and polling. Otherwise keybinds stayed dead until
    /// weftd was restarted. A live tap can also be switched off or invalidated
    /// without the callback ever hearing about it, and the same check turns it
    /// back on or rebuilds it. Every 5 s with a wide leeway: two cheap calls,
    /// nothing on core.
    private func startTapWatch() {
        tapWatchQueue.async { [weak self] in
            guard let self, self.tapWatch == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.tapWatchQueue)
            timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(2))
            timer.setEventHandler { [weak self] in _ = self?.input.ensureTap() }
            timer.resume()
            self.tapWatch = timer
        }
    }

    private let tapWatchQueue = DispatchQueue(label: "weft.tap-watch", qos: .utility)
    /// Touched only on `tapWatchQueue`.
    private var tapWatch: DispatchSourceTimer?

    /// Ask TCC for Input Monitoring — and, more to the point, get weftd *listed*.
    ///
    /// This is not about showing a dialog. It is what makes macOS add a weftd
    /// row to the Input Monitoring list; without it the list has no such row
    /// and the only way in is the `+` picker, which cannot browse to
    /// `~/.local/bin` because a dotted directory is hidden. Being told to
    /// "find weftd" in a folder Finder refuses to show is the whole of that
    /// complaint.
    ///
    /// It does raise a system modal, though, and at startup that modal landed
    /// on top of the Setup window whose entire job is to walk the user through
    /// this permission — a second, unexplained dialog from a process with no
    /// window of its own. So when WeftBar is running it is left to Setup,
    /// which calls `request-input-access` over the socket at the step where
    /// the user is already reading about Input Monitoring.
    private func requestInputAccess(reason: String) {
        // Only ever for Setup. weftd used to ask by itself when no Setup
        // window was open, which put a system dialog up out of nowhere; now
        // every permission prompt comes from a Setup step the user clicked.
        if reason == "Setup asked" {
            _ = CGRequestListenEventAccess()
            fputs("weftd: requested Input Monitoring (\(reason)) — weftd should now be listed "
                + "in System Settings › Privacy & Security › Input Monitoring; switch it on\n",
                stderr)
            return
        }
        fputs("weftd: Input Monitoring not granted; leaving the request to the Setup "
            + "window rather than stacking a second dialog on top of it\n", stderr)
    }

    /// Is WeftBar — and therefore possibly its Setup window — running?
    private static func setupIsRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.weft.bar").isEmpty
    }

    /// Everything that must happen once, after the socket is listening.
    ///
    /// Callers that arrive during the first sweep are not turned away: the
    /// socket accepts them, and `handle` runs their command on `incoming`
    /// behind the sweep, so the worst case is a command that answers late
    /// rather than one that fails.
    func start() {
        // Said once, at the top of the log, because it explains everything
        // after it: with Stage Manager on, macOS moves windows weft has just
        // placed, and each of those moves reads like a weft bug.
        if SystemChecks.stageManagerEnabled() {
            fputs(
                "weftd: WARNING Stage Manager is on — macOS will move windows weft places. "
                    + "Turn it off: \(SystemChecks.stageManagerSetting)\n",
                stderr
            )
        }
        if SystemChecks.rearrangesSpacesByUse() {
            fputs(
                "weftd: WARNING macOS rearranges desktops by recent use, so desktop numbers change as you work. "
                    + "Turn it off: \(SystemChecks.rearrangeSpacesSetting)\n",
                stderr
            )
        }
        // On the sync queue, not the caller's: `main` calls this and then
        // enters `CFRunLoopRun`, and the main run loop is where NSWorkspace
        // delivers app-launch, app-quit and space-change notifications. Doing
        // the sweep on the main thread means none of those arrive until it
        // finishes. The queue is serial, so anything the observers post in the
        // meantime is handled after the first sweep, in order.
        //
        // The unpark goes on the same serial queue, ahead of the sweep, so the
        // order is structural rather than a matter of timing. It has to
        // finish first: the sweep reads every window's frame from SkyLight,
        // and a parked window read at the corner is adopted as its real one —
        // a float workspace remembers the corner as the user's arrangement,
        // `inserting(in:)` picks split axes from it, and the sweep tiles
        // around windows it should have been putting back.
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.unparkFromLedger()
            self.restoreFloating()
            // The invisible tests before the first sweep, whose rules may move
            // windows; the visible switch test after it, when this macOS
            // build has none on record.
            self.testRoutes(visible: false)
            self.syncFromSnapshot(initial: true)
            if self.routes?[.switchDesktop].state == .untested { self.testRoutes(visible: true) }
            // The first launch after 0.9.21: its workspaces become desktops.
            // After the first sweep, so every window is bound and a move
            // across displays can set its frame.
            if FileManager.default.fileExists(atPath: Daemon.membershipFile().path) {
                let r = self.spread(rules: false, dryRun: false)
                fputs("weftd: spread from 0.9.21: \(r.ok ? r.output ?? "done" : r.error ?? "failed")\n", stderr)
            }
        }
    }

    func stop() {
        // The layouts first: a restart in this boot puts every tree back from
        // them. Nothing is parked any more; the unpark is for a ledger an
        // older weft left that the startup pass could not finish.
        serverEvents.stop()
        writeLayouts(layoutsSnapshot())
        parker.unparkAll()
        // A borders weft started goes with it: Quit Weft means no weft on
        // screen, and a border ring around the last focused window is weft.
        bordersBridge.stop()
    }

    /// The launch self-test (NATIVE.md, "Self-tests and degradation"): the
    /// symbol walk and the invisible move test every launch, the visible
    /// switch test once per macOS build — after the first sweep, so the
    /// desktops it switches between are already tiled.
    private func testRoutes(visible: Bool) {
        let routes = NativeSelfTest.routes(allowVisible: visible)
        routesLock.withLock { routesLocked = routes }
        let line = NativeRoute.allCases.map { "\($0.rawValue) \(routes[$0].state.rawValue)" }.joined(separator: ", ")
        fputs("weftd: native routes on \(routes.macOSBuild): \(line); switching by \(routes.switchMethod.rawValue)\n", stderr)
        for route in NativeRoute.allCases where routes[route].state == .failed {
            fputs("weftd: \(route.rawValue) failed (\(routes[route].detail)) — lost: \(route.lostWithout)\n", stderr)
        }
    }

    /// The routes this launch may use. Nil until the self-test is in.
    private var routes: NativeRoutes? { routesLock.withLock { routesLocked } }

    /// Put back anything a previous run left off screen.
    ///
    /// 0.9.21 hid workspaces by parking their windows at a screen corner, with
    /// a ledger of where each came from. The first launch of 0.9.22 brings
    /// every one of them back, and nothing parks again.
    ///
    /// Needs no AX, no display lookup and no permission — the ledger holds
    /// each window's frame, and the move is pure WindowServer.
    private func unparkFromLedger() {
        let outcome = parker.unparkAll()
        guard !outcome.isEmpty else { return }
        if !outcome.restored.isEmpty {
            fputs("weftd: unparked \(outcome.restored.count) window(s) from a previous run\n", stderr)
        }
        // A window the WindowServer would not move is still off screen, and
        // its entry is kept so the next launch tries again.
        if !outcome.refused.isEmpty {
            fputs(
                "weftd: could not unpark \(outcome.refused) — still off screen\n", stderr
            )
        }
        // Not a failure: the id belongs to a different window now, or the app
        // moved its own window while it was hidden. Said out loud because it
        // is the difference between a window weft chose not to touch and one
        // it lost.
        if !outcome.notOurs.isEmpty {
            fputs(
                "weftd: ignoring stale park entries for \(outcome.notOurs) — "
                    + "not where they were left\n",
                stderr
            )
        }
        if let note = outcome.note { fputs("weftd: \(note)\n", stderr) }
    }

    private func warpMouseToWindow(_ wid: WindowID, target: Frame? = nil) {
        guard currentConfig().general.mouseFollowsFocus else { return }
        guard let frame = target ?? WorldReader.frame(of: wid) else { return }
        if let currentPos = CGEvent(source: nil)?.location,
           frame.contains(x: Double(currentPos.x), y: Double(currentPos.y))
        {
            return
        }
        let center = CGPoint(x: frame.x + frame.width / 2.0, y: frame.y + frame.height / 2.0)
        CGWarpMouseCursorPosition(center)
    }

    /// `target` is where the window is *going*, when the caller knows.
    ///
    /// The warp used to read the window's live frame, which races the frame
    /// write it was triggered by: on any retile the cursor landed on the
    /// window's old rectangle.
    private func focusAndWarp(window: WindowID, pid: Int32, target: Frame? = nil) {
        noteFocusedWindow(window)
        applier.focusWindow(window, pid: pid)
        warpMouseToWindow(window, target: target)
        bus.emit(DaemonEvent(kind: .windowFocused, window: window))
    }

    private func findWindow(at point: CGPoint) -> (wid: WindowID, frame: Frame, isFloating: Bool)? {
        let px = Double(point.x)
        let py = Double(point.y)
        let sp = readSpaces()
        // A float on a desktop that is not showing keeps its frame — only
        // the desktop is hidden — so it must not be found under the pointer.
        let showing = Set(sp.visibleWorkspaces)
        // Off-core (this runs on `incoming`), so take the set through core
        // rather than reading the live one under the frame reads below.
        for wid in core.sync(execute: { self.manualFloat }) {
            guard let ws = sp.workspace(holding: wid), showing.contains(ws) else { continue }
            if let f = WorldReader.frame(of: wid), f.contains(x: px, y: py) {
                return (wid, f, true)
            }
        }
        // The pointer decides which display, and that display's current
        // space owns the layout under it — not whichever space has keyboard
        // focus, which may be on the other monitor entirely.
        let onDisplay = displayUUID(containing: point)
        guard let sid = onDisplay.flatMap({ sp.currentByDisplay[$0] }) ?? sp.currentSpace,
              let layout = sp.layout(on: sid)
        else { return nil }
        let screen = usableScreen(for: sid)
        let config = tilingConfig()
        switch layout {
        case .tiling(let t):
            let frames = WeftCore.layout(t, in: screen, config: config)
            for (w, f) in frames where f.contains(x: px, y: py) {
                return (w, f, false)
            }
        case .float(let fl):
            for w in fl.windows.reversed() {
                if let f = WorldReader.frame(of: w), f.contains(x: px, y: py) {
                    return (w, f, true)
                }
            }
        }
        return nil
    }

    private func handleMouseGesture(_ gesture: MouseGesture) {
        incoming.async { [weak self] in
            guard let self else { return }
            self.processMouseGesture(gesture)
        }
    }

    private func processMouseGesture(_ gesture: MouseGesture) {
        switch gesture {
        case .down(let button, let location):
            // A press with a carry still on the books: its release was lost
            // (the tap was disabled meanwhile). Put that desktop back first.
            if let lost = currentDrag?.live {
                currentDrag = nil
                var drag = lost.drag
                _ = drag.cancel()
                finishLiveDrag(drag, on: lost.sid)
            }
            if button == .border {
                // The tap already decided this press is on a border; find
                // which one, and start dragging it. Focus is deliberately NOT
                // taken: grabbing a border is not selecting a window, and
                // pulling focus across the screen on every drag would be
                // exactly the "windows moving by themselves" complaint.
                // A stack strip first: a click on a member peeking out
                // behind the front one means "that one", and it is the one
                // bare click here that *should* take focus.
                let (zones, peeks) = dividerLock.withLock { (dividerZones, stackPeekZones) }
                let px = Double(location.x), py = Double(location.y)
                if let peek = peeks.first(where: { $0.rect.contains(x: px, y: py) }) {
                    raiseStackMember(peek.member)
                    return
                }
                guard let d = divider(
                    at: Double(location.x), y: Double(location.y), in: zones
                ) else { return }
                currentDrag = DragState(
                    windowID: d.a, button: button,
                    startPoint: location, lastPoint: location,
                    startFrame: .zero, isFloating: false, divider: d
                )
                draggedLock.withLock { weftDragging = true }
                return
            }
            guard let hit = findWindow(at: location) else { return }
            draggedLock.withLock { weftDragging = true }
            noteFocusedWindow(hit.wid)
            if let pid = pid(of: hit.wid) {
                applier.focusWindow(hit.wid, pid: pid)
            }
            raiseFronts([hit.wid])
            currentDrag = DragState(
                windowID: hit.wid,
                button: button,
                startPoint: location,
                lastPoint: location,
                startFrame: hit.frame,
                isFloating: hit.isFloating
            )
        case .drag(let button, let location):
            guard var drag = currentDrag else { return }
            let dx = Double(location.x - drag.lastPoint.x)
            let dy = Double(location.y - drag.lastPoint.y)
            drag.lastPoint = location
            if let d = drag.divider {
                // Border drag: no threshold and no quantisation. The border
                // is under the cursor, so anything other than "it moves with
                // the cursor" reads as broken.
                let delta = d.axis == .horizontal ? dx : dy
                guard abs(delta) > 0.01 else { currentDrag = drag; return }
                drag.movedGeometry = true
                currentDrag = drag
                dragDivider(d, by: delta, run: drag.run)
                return
            }
            // Floating drags are measured from where the gesture *started*,
            // against the frame the window had then.
            //
            // They used to read the window's live frame and add this event's
            // delta to it. With the writes coalesced that read is a lagging
            // source — it returns the frame from two events ago — so the
            // deltas it was adding to were stale and the window fell steadily
            // behind the cursor, keeping whatever it had lost. Total offset
            // from the start point cannot drift, and it is self-correcting if
            // a write is dropped.
            let totalX = Double(location.x - drag.startPoint.x)
            let totalY = Double(location.y - drag.startPoint.y)
            if button == .left {
                if drag.isFloating {
                    let f = drag.startFrame
                    drag.movedGeometry = true
                    applyFramesCoalesced([drag.windowID: Frame(
                        x: f.x + totalX, y: f.y + totalY, width: f.width, height: f.height
                    )])
                } else if drag.carrying || hypot(totalX, totalY) >= Self.carryThreshold {
                    // Carry the tile: the real window follows the pointer
                    // (positions only — a WindowServer move, no app IPC), and
                    // the drop preview tracks the tile under it.
                    drag.carrying = true
                    let f = drag.startFrame
                    applier.applyDragFrames(
                        frames: [drag.windowID: Frame(x: f.x + totalX, y: f.y + totalY, width: f.width, height: f.height)],
                        pids: allPids()
                    )
                    if drag.live == nil { drag.live = beginLiveDrag(drag.windowID).map { ($0.0, $0.1) } }
                    if var live = drag.live {
                        let now = ProcessInfo.processInfo.systemUptime
                        if live.drag.moved(x: Double(location.x), y: Double(location.y), at: now) { showLiveDrag(live.drag) }
                        drag.live = live
                        if live.drag.isWaiting { settleCarryLater(drag.run) }
                    }
                }
            } else if button == .right {
                if drag.isFloating {
                    let f = drag.startFrame
                    drag.movedGeometry = true
                    applyFramesCoalesced([drag.windowID: Frame(
                        x: f.x, y: f.y,
                        width: max(f.width + totalX, 100),
                        height: max(f.height + totalY, 100)
                    )])
                } else {
                    drag.pendingX += dx
                    drag.pendingY += dy
                    if abs(drag.pendingX) >= Self.resizeStep {
                        let amount = drag.pendingX
                        drag.movedGeometry = true
                        dragResize(amount > 0 ? .right : .left, by: abs(amount), run: drag.run)
                        drag.pendingX = 0
                    }
                    if abs(drag.pendingY) >= Self.resizeStep {
                        let amount = drag.pendingY
                        drag.movedGeometry = true
                        dragResize(amount > 0 ? .down : .up, by: abs(amount), run: drag.run)
                        drag.pendingY = 0
                    }
                }
            }
            currentDrag = drag
        case .up(let button, let location):
            draggedLock.withLock { weftDragging = false }
            guard let drag = currentDrag else { return }
            currentDrag = nil
            if drag.carrying {
                dropPreview.hide()
                finishCarry(drag)
                return
            }
            // Every gesture that moved geometry fed the coalescer and
            // suppressed the per-event bus traffic, so the tail of it is
            // settled here. A press that never moved anything — a plain click
            // on a floating window — settles nothing and emits nothing.
            if drag.movedGeometry {
                // Flush whatever the coalescer was holding back, then let the
                // borders and the bar catch up with the final geometry.
                flushPendingApply()
                // The borders moved with the windows, so the grab zones the
                // tap is hit-testing against describe the layout as it was
                // before the drag. Leaving them stale is a click swallowed
                // where there is nothing left to drag — and after a resize
                // that is exactly where the user's cursor already is.
                refreshDividerZones()
                bus.emit(stateChangedEvent())
                scheduleLayoutSave()
                return
            }
            if button == .left && !drag.isFloating {
                if let target = findWindow(at: location), target.wid != drag.windowID {
                    updateSpaces { sp in
                        guard let sid = self.currentSID() else { return }
                        switch sp.layout(on: sid) {
                        case .tiling(let t):
                            let next = t.swapping(drag.windowID, target.wid)
                            sp.setLayout(.tiling(next), on: sid)
                            noteEdit(on: sid, from: t, to: next)
                        case .float, nil:
                            break
                        }
                    }
                    applyCurrentSpace()
                    bus.emit(stateChangedEvent())
                    scheduleLayoutSave()
                }
            }
        }
    }

    /// The carried tile was let go: what was shown becomes the layout.
    private func finishCarry(_ drag: DragState) {
        if let live = drag.live { return finishLiveDrag(live.drag, on: live.sid) }
        // Not tiled anywhere to rearrange; back where it was.
        dropPreview.hide()
        if let sid = showingDesktop(holding: drag.windowID, in: readSpaces()) { applySpaceLayout(sid, force: true) }
    }

    /// Look again once the pointer has rested: a still mouse sends nothing.
    private func settleCarryLater(_ run: LayoutHistory.Run) {
        incoming.asyncAfter(deadline: .now() + LiveDrag.dwell) { [weak self] in
            guard let self, let drag = currentDrag, drag.run == run, var live = drag.live else { return }
            let changed = live.drag.settle(at: ProcessInfo.processInfo.systemUptime)
            currentDrag?.live = live
            if changed { showLiveDrag(live.drag) }
        }
    }

    // MARK: - Live rearranging

    /// A drag of `wid`'s tile, ready to preview: nil unless it is tiled on a
    /// desktop that shows.
    private func beginLiveDrag(_ wid: WindowID) -> (LiveDrag, SpaceID)? {
        let sp = readSpaces()
        guard let sid = showingDesktop(holding: wid, in: sp),
              case .tiling(let tree)? = sp.layout(on: sid), tree.fullscreen == nil
        else { return nil }
        draggedLock.withLock { liveDesktop = sid }
        return (LiveDrag(window: wid, tree: tree, area: usableScreen(for: sid), config: tilingConfig()), sid)
    }

    /// Put the desktop as the drag shows it: the others gliding aside, and the
    /// room they leave marked.
    private func showLiveDrag(_ live: LiveDrag) {
        if !live.others.isEmpty { applyFrames(live.others) }
        if live.start.windows.count > 1, let landing = live.landing { dropPreview.show(landing) }
    }

    /// The window was let go: make what was shown the layout. Always written,
    /// carried window included: it is wherever the hand left it.
    private func finishLiveDrag(_ live: LiveDrag, on sid: SpaceID) {
        var live = live
        _ = live.release()
        dropPreview.hide()
        draggedLock.withLock { liveDesktop = nil }
        updateSpaces { s in
            // The layout there is now: a window may have opened or closed.
            guard case .tiling(let tree)? = s.layout(on: sid) else { return }
            let next = live.applied(to: tree)
            guard next != tree else { return }
            s.setLayout(.tiling(next), on: sid)
            noteEdit(on: sid, from: tree, to: next)
        }
        scheduleLayoutSave()
        // Forced: a carry moves the window with `SLSMoveWindow`, so its app
        // still believes its old position until it is told (S2).
        applySpaceLayout(sid, force: true)
        bus.emit(stateChangedEvent())
    }

    /// A tiled window being dragged by its own title bar. macOS moves the
    /// window; weft only watches, and makes room. Sync queue only.
    private var titleDrag: (live: LiveDrag, sid: SpaceID)?
    /// How often a title-bar drag is looked at while it lasts: nothing tells
    /// weft that the button came up, or that the pointer is resting.
    private static let titleDragPoll = 0.016

    /// A window moved with the left button down. True when that is, or has
    /// become, a title-bar drag weft is following.
    private func followTitleDrag(_ wid: WindowID, at frame: Frame) -> Bool {
        if let drag = titleDrag { return drag.live.window == wid }
        guard currentConfig().general.dragToRearrange,
              let pointer = CGEvent(source: nil)?.location,
              frame.contains(x: pointer.x, y: pointer.y),
              let (live, sid) = beginLiveDrag(wid), let slot = live.landing,
              // The same size, somewhere else: moved, not resized by an edge.
              abs(frame.width - slot.width) <= 8, abs(frame.height - slot.height) <= 8,
              hypot(frame.x - slot.x, frame.y - slot.y) >= Self.carryThreshold, live.start.windows.count > 1
        else {
            draggedLock.withLock { liveDesktop = nil }
            return false
        }
        titleDrag = (live, sid)
        // This is weft's to finish now, not the settle's.
        draggedLock.withLock {
            dragged.remove(wid)
            handMoved.remove(wid)
        }
        stepTitleDrag()
        return true
    }

    private func stepTitleDrag() {
        guard var drag = titleDrag else { return }
        let wid = drag.live.window
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let frame = WorldReader.frame(of: wid)
        // Gone, or its size changed under the hand — macOS's own tiling at a
        // screen edge: not a rearrangement any more.
        let sizeKept = frame.map { f in
            WeftCore.layout(drag.live.start, in: drag.live.area, config: tilingConfig())[wid]
                .map { abs(f.width - $0.width) <= 8 && abs(f.height - $0.height) <= 8 } ?? false
        } ?? false
        if NSEvent.pressedMouseButtons & 1 == 0 || !sizeKept {
            titleDrag = nil
            let home = readSpaces().displayBySpace[drag.sid]
            // The whole display, menu bar included: that is where a hand
            // reaching for the top half ends up.
            if sizeKept, let home, displayFrame(home).contains(x: pointer.x, y: pointer.y) {
                finishLiveDrag(drag.live, on: drag.sid)
            } else {
                // Let go over another display, where macOS files it; or no
                // longer a move. The settle knows what to do with both.
                dropPreview.hide()
                draggedLock.withLock { liveDesktop = nil }
                if drag.live.cancel() { applyFrames(drag.live.others) }
                scheduleDragSettleApply(wid, byHand: true)
            }
            return
        }
        if drag.live.moved(x: pointer.x, y: pointer.y, at: ProcessInfo.processInfo.systemUptime) { showLiveDrag(drag.live) }
        titleDrag = drag
        syncQueue.asyncAfter(deadline: .now() + Self.titleDragPoll) { [weak self] in self?.stepTitleDrag() }
    }

    // MARK: - Border dragging

    /// Move one border by `delta` points along its axis and repaint.
    ///
    /// Runs on the incoming queue, once per mouse event. Everything expensive
    /// is either pure (the ratio edit) or coalesced (the frame writes), so a
    /// 120 Hz drag costs 120 tree edits and however many frame writes the two
    /// apps involved can actually absorb.
    private func dragDivider(_ d: Divider, by delta: Double, run: LayoutHistory.Run) {
        let frames: [WindowID: Frame]? = core.sync {
            guard let sid = self.spaces.currentSpace,
                  case .tiling(let tree)? = self.spaces.layout(on: sid)
            else { return nil }
            let screen = self.usableScreen(for: sid)
            let config = self.tilingConfig()
            let current = WeftCore.layout(tree, in: screen, config: config)
            let next = tree.resizing(
                divider: d.a, d.b, axis: d.axis,
                deltaPoints: delta, frames: current
            )
            guard next != tree else { return nil }
            self.spaces.setLayout(.tiling(next), on: sid)
            self.noteEdit(on: sid, from: tree, to: next, run: run)
            return WeftCore.layout(next, in: screen, config: config)
        }
        guard let frames else { return }
        applyFramesCoalesced(frames)
    }

    /// A click on a stack's peeking strip: bring that member to the front.
    ///
    /// The same state change `stack next` makes, aimed at one member rather
    /// than the next one along. No cursor warp: the pointer is already on the
    /// strip the user clicked, and yanking it to the window's centre would
    /// be the opposite of what they just did.
    private func raiseStackMember(_ wid: WindowID) {
        let sp = readSpaces()
        guard let sid = sp.visibleSpaces.first(where: {
            sp.layout(on: $0)?.windows.contains(wid) == true
        }), let pid = pid(of: wid) else { return }
        updateSpaces { s in
            if case .tiling(let t)? = s.layout(on: sid), t.windows.contains(wid) {
                s.setLayout(.tiling(t.focusing(wid)), on: sid)
            }
        }
        applySpaceLayout(sid)
        noteFocusedWindow(wid)
        applier.focusWindow(wid, pid: pid)
        bus.emit(DaemonEvent(kind: .windowFocused, window: wid))
        bus.emit(stateChangedEvent())
    }

    /// Latest-wins frame writes, for drags.
    ///
    /// AX frame writes are cross-process and take single-digit milliseconds
    /// per window; a mouse reports every 8 ms. Queueing one apply per event
    /// builds a backlog the drag never catches up with — the window keeps
    /// resizing for a second after the button comes up, which is what a
    /// "slow" resize actually is. So: at most one apply in flight, and the
    /// newest target replaces any that were waiting. Intermediate frames of a
    /// drag are worth nothing once a newer one exists.
    private let applyCoalesceLock = NSLock()
    private var lastDragFrames: [WindowID: Frame]?

    private func applyFramesCoalesced(_ frames: [WindowID: Frame]) {
        applyCoalesceLock.withLock { lastDragFrames = frames }
        // Positions go out on every event — a WindowServer transaction, no
        // app IPC — and the applier holds its own latest-wins queue for the
        // AX size writes, which are the only part an app can be slow at.
        applier.applyDragFrames(frames: frames, pids: allPids())
    }

    /// Run the full frame-set protocol over the drag's final geometry.
    ///
    /// The gesture itself deliberately skips the read-back-and-correct pass,
    /// so this is where an app that quietly refused a size, or landed a few
    /// points off, is put right — once, when the button comes up.
    private func flushPendingApply() {
        let last: [WindowID: Frame]? = applyCoalesceLock.withLock {
            let n = lastDragFrames
            lastDragFrames = nil
            return n
        }
        // Forced: the drag moved every window with `SLSMoveWindow`, so the
        // WindowServer already agrees with the target and the usual diff would
        // skip the AX write — leaving each app believing the position it had
        // before the gesture, for the life of the window (S2).
        if let last { applyFrames(last, force: true) }
    }

    /// Republish the borders the mouse can grab, as the layout is *now*.
    ///
    /// Called from the apply path, so the zones can never describe a layout
    /// that is no longer on screen — a stale zone means a click swallowed
    /// where there is nothing to drag, which is worse than no zones at all.
    private func refreshDividerZones() {
        let cfg = currentConfig().general
        guard cfg.mouseBorderResize else {
            dividerLock.withLock {
                dividerZones = []
                stackPeekZones = []
            }
            input.updateDividerZones([])
            input.updateStackZones([])
            return
        }
        let config = tilingConfig(cfg)
        var all: [Divider] = []
        var peeks: [StackPeek] = []
        // One core hop for the whole refresh, not one per space: this runs at
        // the end of every apply, and the core queue is what keybinds wait on.
        let sp = readSpaces()
        // Which desktops are showing, asked of the WindowServer rather than of
        // weft's cache of it. The two disagree for as long as it takes weft to
        // notice a switch it did not perform — a trackpad swipe, Mission
        // Control, an app activating elsewhere — and `space focus` already
        // refuses to trust the cache for exactly that reason. Grab zones
        // describe what is *on screen*: believing the cache here puts the
        // previous desktop's grab zones over the new one.
        // One call, ~40 µs, no window list.
        let showing = WorldReader.currentSpaces()
        for (uuid, sid) in showing {
            guard let layout = sp.layout(on: sid) else { continue }
            let screen = usableScreen(onDisplay: sp.displayBySpace[sid] ?? uuid)
            let frames: [WindowID: Frame]
            var grabbable = true
            switch layout {
            case .tiling(let tree):
                // A fullscreen window covers its neighbours, so there is no
                // border to grab and every pair overlaps anyway.
                grabbable = tree.fullscreen == nil
                frames = WeftCore.layout(tree, in: screen, config: config)
                peeks += stackPeeks(in: tree, frames: frames)
            case .float:
                // Nothing to grab between windows the user placed by hand.
                continue
            }
            if grabbable {
                all += dividers(in: frames, innerGap: cfg.innerGap)
            }
        }
        dividerLock.withLock {
            dividerZones = all
            stackPeekZones = peeks
        }
        input.updateDividerZones(all.map(\.rect))
        input.updateStackZones(peeks.map(\.rect))
    }

    /// Keybind entry point. Returns immediately (tap-thread safe); the command
    /// runs serialized on `incoming`, sharing handleCommand with the socket.
    func postCommand(_ command: String) {
        incoming.async { [weak self] in
            guard let self else { return }
            let response = self.handleCommand(command)
            if !response.ok {
                fputs("weftd: input command failed: \(response.error ?? command)\n", stderr)
                // Said on screen as well. A keybind that does nothing looks
                // exactly like a keybind weft never heard, and the reason —
                // a paused display, an unknown workspace — was only ever in
                // this log. WeftBar shows it.
                self.bus.emit(DaemonEvent(kind: .commandFailed, title: command, message: response.error))
            }
        }
    }

    private func currentSpaceLayoutKind() -> LayoutKind? {
        guard let sid = currentSID(), let l = readSpaces().layout(on: sid) else { return nil }
        switch l {
        case .tiling: return .bsp
        case .float: return .float
        }
    }

    /// Snapshot for the bus/bridges. Runs on every flushed event, so it takes
    /// the core queue exactly once — it used to hop four times per event
    /// (readSpaces + currentSID + currentSpaceLayoutKind + currentLayout×2),
    /// and that contention lands directly on keybind latency.
    private func currentStateSummary() -> StateSummary {
        struct Snap {
            var sid: SpaceID?
            var label: String?
            var kind: LayoutKind?
            var count: Int
            var focus: WindowID?
            var app: String?
            var title: String?
            var pid: Int32?
        }
        let snap: Snap = core.sync {
            let sp = self.spaces
            let sid = sp.currentSpace
            let layout = sid.flatMap { sp.layout(on: $0) }
            let focus = layout?.focus
            return Snap(
                sid: sid,
                label: sid.flatMap { sp.workspace(on: $0)?.label },
                kind: layout?.kind,
                count: layout?.windows.count ?? 0,
                focus: focus,
                app: focus.flatMap { self.appNames[$0] },
                title: focus.flatMap { self.windowTitles[$0] },
                pid: focus.flatMap { self.pids[$0] }
            )
        }
        let ctx: WindowContext? = snap.focus.map { wid in
            WindowContext(
                wid: wid,
                app: snap.app,
                bundleID: snap.pid.flatMap { bundleID(for: $0) },
                title: snap.title
            )
        }
        return StateSummary(
            spaceID: snap.sid,
            spaceLabel: snap.label,
            layout: snap.kind,
            windowCount: snap.count,
            focused: ctx,
            mode: input.currentMode
        )
    }

    // MARK: - Screens (one usable rect per display)

    /// Usable rect for the display that owns `sid`, in AX/SLS coordinates
    /// (top-left origin), with the config reserve taken off each edge.
    ///
    /// Every layout computation is keyed by space, because a space belongs to
    /// exactly one display: the previous single rect, derived from
    /// `NSScreen.main`, tiled every space on a second monitor into the first
    /// monitor's frame — off-screen entirely when the second display sits
    /// above or west of the primary.
    ///
    /// An unknown space (unvisited, or a display that vanished mid-command)
    /// falls back to the westmost display rather than failing: a window
    /// somewhere beats a window nowhere.
    private func usableScreen(for sid: SpaceID?) -> Frame {
        usableScreen(onDisplay: sid.flatMap { readSpaces().displayBySpace[$0] })
    }

    private func usableScreen(onDisplay uuid: String?) -> Frame {
        // `reserve` applies to every display, matching `external_bar all:…`
        // — a bar height taken off only the main display is `external_bar
        // main`, which is a config question, not a geometry one.
        let res = currentConfig().general.reserve
        // The fallback is silent, and silence is the problem: a space whose
        // display does not resolve gets laid out into the *first* display's
        // rect, so its windows stay where they are and its borders are drawn
        // around a slot on another screen — a ring around nothing. Whether that
        // ever actually happens is exactly what a border bug report needs to
        // answer, so it says so instead of guessing later.
        let (raw, fellBackTo): (Frame, String?) = screensLock.withLock {
            if let uuid, let f = screensByUUID[uuid] { return (f, nil) }
            let first = displayOrder.first
            let frame = first.flatMap { screensByUUID[$0] } ?? Frame(x: 0, y: 0, width: 1, height: 1)
            return (frame, first ?? "none")
        }
        if let fellBackTo, Trace.logging {
            fputs(
                "weftd: no screen for display \(uuid ?? "nil") — laying out against \(fellBackTo) "
                    + "instead. Frames computed against the wrong display look exactly like a "
                    + "border around nothing.\n",
                stderr
            )
        }
        return Frame(
            x: raw.x + res.left,
            y: raw.y + res.top,
            width: max(raw.width - res.left - res.right, 1),
            height: max(raw.height - res.top - res.bottom, 1)
        )
    }

    /// Re-read display geometry. Cheap (CG + NSScreen, no WindowServer sweep,
    /// no AX), so every sweep does it — a resolution change, a Dock move or a
    /// monitor being unplugged otherwise leaves layouts sized to a screen that
    /// no longer exists.
    private func refreshScreens() {
        let layout = SpaceControl.displayLayout()
        guard !layout.isEmpty else { return }
        screensLock.withLock {
            screensByUUID = Dictionary(uniqueKeysWithValues: SpaceControl.tilingAreas(layout))
            displayOrder = layout.map { $0.uuid }
        }
    }

    /// Record that `wid` now has focus, and with it which display the user is
    /// on: the display owning the visible space that holds the window.
    ///
    /// This replaces asking SLS for the active menu bar display, which turns
    /// out to be the wrong question. `SLSCopyActiveMenuBarDisplayIdentifier`
    /// is right at startup but only updates on real user interaction — after
    /// weft activates a window itself it keeps reporting the display it last
    /// saw a click on, so `focus display` set it and every following command
    /// read the stale value back. Membership is exact, costs no IPC, and is
    /// information the daemon already has.
    private func noteFocusedWindow(_ wid: WindowID) {
        systemFocusLock.withLock {
            systemFocusLocked = wid
            focusHistory.note(wid)
        }
        // Where the window physically is, for the ones membership cannot
        // answer for. A float, a rule's `manage = false`, a quirked window and
        // a panel are in no layout at all, so the loop below never matched
        // them and `focusedDisplay` stayed on the display the user had left —
        // and with it `currentSpace`, which is the space every following
        // command, every border pass and every new window resolves against.
        // Clicking a floating window on the second monitor and then pressing a
        // space keybind acted on the first monitor's desktop.
        let onDisplay = WorldReader.frame(of: wid).flatMap { f in
            displayUUID(containing: CGPoint(x: f.x + f.width / 2, y: f.y + f.height / 2))
        }
        updateSpaces { sp in
            for sid in sp.visibleSpaces where sp.layout(on: sid)?.windows.contains(wid) == true {
                sp.focusedDisplay = sp.displayBySpace[sid]
                return
            }
            if let onDisplay, sp.currentByDisplay[onDisplay] != nil {
                sp.focusedDisplay = onDisplay
            }
        }
    }

    /// The window macOS says has focus, whether or not weft manages it.
    ///
    /// A float or a window a rule unmanaged is in no layout, so nothing in
    /// `SpaceState` records that it is the one the user is typing into.
    /// Written from the observer thread, read from the apply path.
    private var systemFocusLocked: WindowID?
    /// Every window in the order it last had focus, for the switcher. With
    /// `systemFocusLocked`, under the same lock.
    private var focusHistory = FocusHistory()
    private let systemFocusLock = NSLock()

    /// Whether focus is on a window no layout owns — a float over the tiles.
    private func focusIsUnmanaged() -> Bool {
        guard let focus = systemFocusLock.withLock({ systemFocusLocked }) else { return false }
        return !readSpaces().workspaces.values.contains { $0.layout.windows.contains(focus) }
    }

    /// Display uuids west→east. The order `focus display west|east` counts in.
    private func displaysWestToEast() -> [String] {
        screensLock.withLock { displayOrder }
    }

    /// The display a screen point falls on — used to route mouse gestures to
    /// the right display's current space.
    private func displayUUID(containing point: CGPoint) -> String? {
        screensLock.withLock {
            displayOrder.first {
                screensByUUID[$0]?.contains(x: Double(point.x), y: Double(point.y)) ?? false
            }
        }
    }

    // MARK: - Core access
    //
    // Observers hop to core via async; socket/input handlers run off-core and
    // hop in via sync. Helpers below do the right thing from either context —
    // never sync onto the queue you're already on (libdispatch traps that).

    /// wid → pid, from whichever queue the caller is on.
    private func pid(of wid: WindowID) -> Int32? {
        isOnCore() ? pids[wid] : core.sync { pids[wid] }
    }

    private func allPids() -> [WindowID: Int32] {
        isOnCore() ? pids : core.sync { pids }
    }

    private func isOnCore() -> Bool {
        DispatchQueue.getSpecific(key: coreKey) != nil
    }

    /// React to the space having changed, whoever changed it.
    ///
    /// Records what it acted on so the watcher below does not do it again for
    /// the same switch.
    private func handleSpaceChange() {
        lazyLock.withLock { lookAgainTries = 4 }
        let now = SpaceControl.currentSpaceByDisplay()
        actedSpacesLock.withLock { actedSpacesLocked = now }
        bus.emit(DaemonEvent(kind: .spaceChanged))
        syncFromSnapshot()
    }

    /// Sweep only if the WindowServer is showing a different desktop from the
    /// one weft last acted on. On `syncQueue`, like everything that sweeps.
    ///
    /// A desktop change is never something weft does any more; it is the user
    /// swiping, or macOS following an app to another desktop, and all weft
    /// needs from it is to pause or resume a display. The notification is the
    /// signal and this is its backstop: it runs once a beat after each
    /// notification (a swipe notifies while the WindowServer is still
    /// animating) and on every focus change (a switch nobody announced usually
    /// moves focus). There is no timer — an idle machine costs nothing.
    private func checkSpaceChanged() {
        let now = SpaceControl.currentSpaceByDisplay()
        let acted = actedSpacesLock.withLock { actedSpacesLocked }
        guard !now.isEmpty, now != acted else { return }
        handleSpaceChange()
    }

    /// Look again after a space notification, for the swipe whose
    /// notification arrived while the WindowServer was still animating.
    private func scheduleSpaceRechecks() {
        syncQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.checkSpaceChanged()
        }
    }

    /// Fill in titles the window list would not give us.
    ///
    /// `kCGWindowName` comes back empty for every other process without Screen
    /// Recording, so title rules quietly never matched for anyone who had not
    /// granted it — and it is the permission people most reasonably decline to
    /// a window manager, since "record my screen" is not what they think they
    /// are agreeing to.
    ///
    /// AX has the same string for the asking and needs a permission weft
    /// cannot work without anyway. Paid for only where it buys something: no
    /// title rules in the config, nothing to do; a title already read, nothing
    /// to do. What is left is one round trip per untitled window on a config
    /// that actually matches on titles.
    private func fillMissingTitles(_ world: World, rules: [Rule]) -> World {
        guard rules.contains(where: { $0.title != nil }) else { return world }
        var world = world
        for i in world.windows.indices where world.windows[i].title.isEmpty {
            if let title = applier.title(of: world.windows[i].id) {
                world.windows[i].title = title
            }
        }
        return world
    }

    /// Whether weftd has ever put up macOS's own prompt for a permission.
    ///
    /// A marker file, not a flag in memory: the prompt is what creates the TCC
    /// row, the row outlives the process, and weftd restarts constantly. In
    /// memory it would prompt again on every restart, which is the behaviour
    /// this is here to stop.
    private func askMarker(_ service: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/weft/.asked-\(service)")
    }

    private func hasAsked(_ service: String) -> Bool {
        FileManager.default.fileExists(atPath: askMarker(service).path)
    }

    private func markAsked(_ service: String) {
        let url = askMarker(service)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }

    private func readSpaces() -> SpaceState {
        isOnCore() ? spaces : core.sync { spaces }
    }

    private func updateSpaces(_ f: (inout SpaceState) -> Void) {
        if isOnCore() { f(&spaces) } else { core.sync { f(&self.spaces) } }
    }

    /// The space every command means by "the current space": the current
    /// space of the display holding the active menu bar. Anchoring at the
    /// first display instead — which this used to do — sent every keybind to
    /// the built-in screen while the user was working on the external one.
    private func currentSID() -> SpaceID? {
        readSpaces().currentSpace
    }

    /// What a desktop with no workspace on it would be laid out as: the kind
    /// the user last chose, else the `[[space]]` declaration, else the general
    /// default. Every caller reaches this through `layout(on:) ?? …`, so it is
    /// only ever asked about a desktop that has nothing — it used to open by
    /// returning the existing layout, which since workspaces became the thing
    /// that holds one is a branch no caller can take.
    private func resolvedInitialLayout(for sid: SpaceID, in sp: SpaceState) -> SpaceLayout {
        let cfg = currentConfig()
        let ws = sp.workspace(on: sid)
        let kind = ws?.overrideKind
            ?? cfg.spaces.first(where: { $0.label == (ws?.label ?? "") })?.layout
            ?? cfg.general.defaultLayout
        switch kind {
        case .float: return .float(FloatState())
        case .bsp: return .tiling(Tree())
        }
    }

    /// Current space's layout (dual-context). Absent (unvisited) reads as an
    /// empty layout matching space/default config — sync fills it in.
    private func currentLayout() -> SpaceLayout {
        let sp = readSpaces()
        guard let sid = sp.currentSpace else { return .tiling(Tree()) }
        return sp.layout(on: sid) ?? resolvedInitialLayout(for: sid, in: sp)
    }

    private func storeLayout(_ layout: SpaceLayout) {
        updateSpaces { sp in
            if let sid = sp.currentSpace {
                sp.setLayout(layout, on: sid)
            }
        }
    }

    // MARK: - Membership

    /// Rebuild per-space membership from a fresh WindowServer snapshot:
    /// insert new windows (id order) into each space's tree, drop gone ones,
    /// bind AX + apply layouts for CURRENT spaces only (S0: other spaces'
    /// windows aren't AX-enumerable — their layouts compute now and apply on
    /// space_changed). Safe to call from any thread.
    func syncFromSnapshot(initial: Bool = false) {
        // ── Phase 1 (off-core): read the world. No lock, no queue held. ──
        dispatchPrecondition(condition: .notOnQueue(core))
        // Closing Mission Control sweeps everything again.
        if missionControlOpen { return }
        let t0 = Date()
        var world = WorldReader.snapshot()
        let tRead = Date()
        Trace.record("sweep.world", ms: tRead.timeIntervalSince(t0) * 1000)
        refreshScreens()
        let cfg = currentConfig()
        world = fillMissingTitles(world, rules: cfg.rules)
        // sid → display, and the display keyboard focus is on. Both are read
        // here, off-core, because `activeDisplayUUID` is a WindowServer round
        // trip and the core queue is what every keybind waits on.
        var displayBySpace: [SpaceID: String] = [:]
        for space in world.spaces { displayBySpace[space.id] = space.displayUUID }
        let focusedDisplay = SpaceControl.activeDisplayUUID(
            known: Set(world.displays.map { $0.uuid })
        )
        // Mission Control order: display-major, then SLS order within each
        // display — exactly how the user counts desktops, and how yabai
        // numbers them. `world.spaces` is already built in that order and
        // fullscreen spaces are filtered out by WorldReader (§11 risk 6).
        let liveSids = Set(world.spaces.map { $0.id })
        let allSids = world.displays.flatMap { $0.spaces.filter(liveSids.contains) }
        let worldWids = Set(world.windows.map { $0.id })
        let screenLocked = SystemChecks.screenLocked()
        let worldPids = Set(world.windows.map { $0.pid })
        let onScreenWids = Set(world.windows.lazy.filter { $0.onScreen != false }.map(\.id))
        // Bundle ids come from NSRunningApplication; resolve them before
        // taking the core queue so a slow lookup is not everyone's problem.
        var bundles: [Int32: String?] = [:]
        for pid in worldPids { bundles[pid] = bundleID(for: pid) }
        // Classify windows we have not seen before. One AX read each, here in
        // phase 1 where AX is allowed, never on the core queue (§13.2).
        let now = Date()
        // Windows judged "not a real window" a few seconds ago and never asked
        // again. See `negativeVerdict`: the first answer is taken while the
        // app may still be starting, and used to be the only one there was.
        let (unclassified, visibleSids, sinceSnapshot, recheck, wasNegative) = core.sync {
            let due = Set(
                self.negativeVerdict
                    .filter {
                        !self.recheckedNegatives.contains($0.key)
                            && now.timeIntervalSince($0.value) >= Self.negativeRecheckDelay
                    }
                    .map { $0.key }
            )
            let visible = Set(self.spaces.visibleSpaces)
            return (
                world.windows.filter {
                    guard self.standardWindow[$0.id] == nil || due.contains($0.id) else { return false }
                    // Closed but kept: on a desktop that shows, not on screen.
                    // Its app does not list it, so asking says nothing — and
                    // it used to run out the "AX cannot see it" clock below
                    // while hidden, so weft ignored it once shown again.
                    return $0.onScreen != false || Set($0.spaces).isDisjoint(with: visible)
                },
                visible,
                self.unbindableSince,
                due,
                Set(self.negativeVerdict.keys)
            )
        }
        var freshlyClassified: [WindowID: Bool] = [:]
        var freshUnbindable: [WindowID: Date] = [:]
        var minimizedNow: Set<WindowID> = []
        // One fan-out for the whole sweep. Asking window by window meant a
        // cold start walked every app in series before anything was tiled.
        let tClassify0 = Date()
        let verdicts = applier.classifyBatch(unclassified.map { (wid: $0.id, pid: $0.pid) })
        let tClassify = Date()
        if !unclassified.isEmpty {
            Trace.record(
                "sweep.classify", ms: tClassify.timeIntervalSince(tClassify0) * 1000,
                detail: "\(unclassified.count) window(s)"
            )
        }
        for w in unclassified {
            if let verdict = verdicts[w.id] {
                switch verdict {
                case .success:
                    freshlyClassified[w.id] = true
                case .failure(.minimized):
                    // Kept, "a dialog" outlived the Dock: the window came back
                    // floating, and was missing from the switcher.
                    minimizedNow.insert(w.id)
                case .failure(let why):
                    freshlyClassified[w.id] = false
                    if !wasNegative.contains(w.id) {
                        fputs("weftd: floating \(w.app) (\(w.id)) — \(Self.reason(why))\n", stderr)
                    }
                }
                continue
            }
            // No AX element at all. On a space that is NOT visible this means
            // nothing — S0, the window is simply not enumerable yet. On a
            // visible space it is the signature of something that is not a
            // window: Stats' 280x674 panel passes every CGWindowList filter
            // weft had (layer 0, both dimensions over 100px) and got tiled
            // next to the user's terminal.
            guard !Set(w.spaces).isDisjoint(with: visibleSids) else { continue }
            let first = sinceSnapshot[w.id] ?? now
            freshUnbindable[w.id] = first
            if now.timeIntervalSince(first) >= 1.0 {
                freshlyClassified[w.id] = false
                if !wasNegative.contains(w.id) {
                    fputs("weftd: ignoring \(w.app) (\(w.id)) — on screen but AX cannot see it\n", stderr)
                }
            }
        }
        // One usable rect per space, not one for the machine: the split axis
        // a new window picks depends on the shape of the slot it lands in,
        // and that shape is the shape of *its own* display.
        var usableBySpace: [SpaceID: Frame] = [:]
        for (sid, uuid) in displayBySpace {
            usableBySpace[sid] = usableScreen(onDisplay: uuid)
        }

        // ── Phase 2 (on core, microseconds): swap the authoritative state. ──
        // Rule-driven space moves are *collected* here and performed in phase
        // 3: each one is a socket round trip plus a settle sleep, which has no
        // business running on the queue every keybind synchronises on.
        struct RuleMove {
            let wid: WindowID
            let app: String
            let targetWsID: WorkspaceID
            let label: String
        }
        var pendingMoves: [RuleMove] = []
        // Windows whose fullscreen memo says "not home yet": one bridged move
        // each, carried out in phase 3 like the rule moves.
        var pendingFullscreen: [FullscreenRestore] = []
        // Windows kept out of every layout this sweep until AX says what they
        // are (see the hold in the membership loop).
        var held: Set<WindowID> = []
        // Scratchpads whose window a press was waiting for.
        var padsArrived: [String] = []
        // For telling a borderless-fullscreen game or player from a window,
        // and for numbering the displays west to east.
        let screenFrames = SpaceControl.displayLayout()
        let mainDisplay = SpaceControl.mainDisplayUUID()
        let reported = world.displays.map { d in
            DisplayDesktops(
                uuid: d.uuid,
                desktops: d.spaces.filter(liveSids.contains),
                current: d.currentSpace,
                isMain: d.uuid == mainDisplay,
                originX: screenFrames.first { $0.uuid == d.uuid }?.frame.x ?? 0
            )
        }
        let (currentSids, visible, total) = core.sync { () -> (Set<SpaceID>, [WindowInfo], Int) in
            var sp = self.spaces
            // Which workspaces already existed, taken before `adoptDisplays`
            // creates any. A workspace absent here is a desktop weft has not
            // seen this launch, and further down that is what earns it a
            // seeded layout kind.
            let priorKeys = Set(sp.workspaces.keys)
            let oldCurrent = sp.currentSpace
            if sp.workspaces.isEmpty {
                // Fresh launch: labels from weft.toml [[space]], else
                // labels.json, else numbers. Delete labels.json to re-adopt
                // the config's names wholesale.
                let declared = cfg.spaces.map { $0.label }
                sp.adoptDisplays(reported, names: !declared.isEmpty ? declared : Daemon.loadLabels())
                // After, not before: a saved layout belongs to a desktop's
                // place, and `adoptDisplays` is what numbers the places.
                Daemon.restoreLayouts(&sp)
            } else {
                // Desktops added, removed or reordered in Mission Control, or
                // a display plugged or unplugged: one workspace per desktop
                // again, layouts kept by SpaceID and stashed by place.
                sp.adoptDisplays(reported)
            }
            // Seed only. The menu-bar display is right at startup but stale
            // afterwards (see noteFocusedWindow), so it must not overwrite a
            // display that focus tracking has since established — and it must
            // still rescue us when the tracked display is unplugged.
            if sp.focusedDisplay == nil || sp.currentByDisplay[sp.focusedDisplay!] == nil {
                sp.focusedDisplay = focusedDisplay
            }
            let newCurrent = sp.currentSpace
            if let old = oldCurrent, let nw = newCurrent, old != nw,
               let previous = sp.active[old] {
                // Only a desktop that still exists can become "recent". It used
                // to be recorded as a raw space id whether or not the desktop
                // survived the sweep, so unplugging a display left `space focus
                // recent` pointing at a dead one and answering "space N is not
                // on any display" until something else moved.
                sp.recentWorkspace = previous
            }
            // Invert window→spaces into per-space membership (all spaces, not
            // just current — unvisited spaces compute layouts blind). Rules +
            // quirks filter unmanaged windows out of every layout (M6).
            self.strikes = self.strikes.filter { worldWids.contains($0.key) }
            self.appNames = self.appNames.filter { worldWids.contains($0.key) || world.fullscreen.contains($0.key) }
            self.windowTitles = self.windowTitles.filter { worldWids.contains($0.key) }
            self.bundleLock.withLock {
                self.bundleCache = self.bundleCache.filter { worldPids.contains($0.key) }
            }
            self.pids = self.pids.filter { worldWids.contains($0.key) }
            self.standardWindow = self.standardWindow.filter { worldWids.contains($0.key) }
            for (wid, standard) in freshlyClassified { self.standardWindow[wid] = standard }
            self.negativeVerdict = self.negativeVerdict.filter { worldWids.contains($0.key) }
            self.recheckedNegatives = self.recheckedNegatives.intersection(worldWids)
            // One re-ask per window, and only for a verdict that went against
            // it. Asked and answered the same way twice is the app telling us
            // the truth; asked once while it was still launching is not.
            self.recheckedNegatives.formUnion(recheck)
            for (wid, standard) in freshlyClassified {
                if standard {
                    self.negativeVerdict.removeValue(forKey: wid)
                    self.recheckedNegatives.remove(wid)
                } else if self.negativeVerdict[wid] == nil {
                    self.negativeVerdict[wid] = now
                }
            }
            self.unbindableSince = self.unbindableSince.filter {
                onScreenWids.contains($0.key) && self.standardWindow[$0.key] == nil
            }
            for (wid, first) in freshUnbindable where self.standardWindow[wid] == nil {
                self.unbindableSince[wid] = first
            }
            self.spaceMoveAttempts = self.spaceMoveAttempts.intersection(worldWids)
            self.spaceMoveUnknown = self.spaceMoveUnknown.filter { worldWids.contains($0.key) }
            self.spaceMoveDeferredLogged = self.spaceMoveDeferredLogged.intersection(worldWids)
            self.fullscreenMoveTries = self.fullscreenMoveTries.filter { self.fullscreenMemos[$0.key] != nil }
            // Fullscreen lifecycle (REDESIGN.md). A window that first shows up
            // on a fullscreen space was last sweep whatever `sp` still says it
            // was — that state is about to be replaced by a world without it —
            // so the memo is written before the membership sync files it out.
            // Windows believed fullscreen that are neither fullscreen nor on
            // screen any more closed while they were: their memories go too.
            self.fullscreenMemos = self.fullscreenMemos.filter {
                world.fullscreen.contains($0.key) || worldWids.contains($0.key)
            }
            let fullscreenEntering = world.fullscreen.subtracting(self.inFullscreenSpace).sorted()
            for wid in fullscreenEntering where self.fullscreenMemos[wid] == nil {
                if let memo = fullscreenMemo(sp, of: wid) {
                    self.fullscreenMemos[wid] = memo
                    let app = self.appNames[wid] ?? "window \(wid)"
                    fputs("weftd: \(app) (\(wid)) went fullscreen from \(sp.label(of: memo.workspace) ?? "?") — remembered\n", stderr)
                }
            }
            self.inFullscreenSpace = world.fullscreen
            var windowDesktops: [WindowID: [SpaceID]] = [:]
            var unmanagedNow: Set<WindowID> = []
            // Unmanaged windows that still belong to a workspace: out of the
            // layout, not out of the workspace. Everything unmanaged except a
            // panel or popover, which belongs to whatever opened it — often
            // the menu bar — and not to the workspace showing at the time.
            var looseDesktops: [WindowID: [SpaceID]] = [:]
            let showing = Set(sp.currentByDisplay.values)
            // Every window some layout already holds, for the hold below.
            let laidOut = Set(sp.workspaces.values.flatMap { $0.layout.windows })
            // On every desktop (Dock › Options › All Desktops): floats, and
            // weft never moves it (NATIVE.md).
            let everywhere = membershipByDesktop(
                Dictionary(uniqueKeysWithValues: world.windows.map { ($0.id, $0.spaces) }), active: sp.active
            ).everywhere
            func fileLoose(_ w: WindowInfo) {
                if screenLocked || w.isTileable(visibleSpaces: showing) { looseDesktops[w.id] = w.spaces }
            }
            for w in world.windows {
                self.pids[w.id] = w.pid
                self.appNames[w.id] = w.app
                self.windowTitles[w.id] = w.title
                // Floated by hand, and it stays floated.
                //
                // `manualFloat` was folded into `unmanagedNow` *after* this
                // loop, which set the "do not manage it" flag and left the
                // window in `windowDesktops` all the same — so the sweep put
                // it straight back into its space's tree and the next apply
                // tiled it. `float toggle` therefore held only until the next
                // sweep: leave the desktop and come back, or open any window
                // anywhere, and the float was a tile again. Every other
                // reason to leave a window alone — a rule, a quirk, a panel —
                // already skips the membership line below, and this is the
                // one that did not.
                // On every desktop: in no workspace, so neither laid out
                // nor loose, and never moved.
                if everywhere.contains(w.id) {
                    unmanagedNow.insert(w.id)
                    continue
                }
                if self.manualFloat.contains(w.id) {
                    unmanagedNow.insert(w.id)
                    fileLoose(w)
                    continue
                }
                // In the Dock on a desktop that is not showing: no tile, and no
                // verdict, so that it is waited for when it comes out.
                if minimizedNow.contains(w.id) { continue }
                // A scratchpad's window: never tiled, moved by no rule, and
                // while put away a member of no desktop, or going there would
                // focus it and bring it back.
                if let name = self.padName(of: w.id) {
                    unmanagedNow.insert(w.id)
                    if w.onScreen == true { self.pads[name]?.away = false }
                    if self.pads[name]?.away == false { fileLoose(w) }
                    continue
                }
                // A window coming out of native fullscreen is still whatever
                // it was when it went in, whatever its frame says this sweep:
                // the exit animation runs at fullscreen size, and the memo
                // below decides the space it returns to.
                let exitingFullscreen = self.fullscreenMemos[w.id] != nil
                // `fullscreen-return = "rule"` hands even the exit to the
                // rule: the memo's restore is muted this sweep, and the
                // window is filed like any first sighting.
                let ruleOwnsExit = exitingFullscreen
                    && cfg.general.fullscreenReturn == .rule
                // Closed but kept: on a showing desktop, not on screen. Not
                // a tile (`isTileable`), and not unmanaged either — if the
                // app shows it again, the next sweep gives it a slot.
                if !screenLocked, !w.isTileable(visibleSpaces: showing) { continue }
                // Not a standard window (a menu-bar extra's panel, a
                // system popover): never tile it, never let it take a slot.
                // Unclassified windows fall through and are managed — a cold
                // AX read on an unvisited space says nothing (S0), and
                // guessing "no" there would unmanage the whole space.
                if self.standardWindow[w.id] == false {
                    unmanagedNow.insert(w.id)
                    continue
                }
                // Not classified yet, on a desktop the user is looking at, and
                // new to every layout: wait for AX's answer before giving it a
                // slot. A sign-in or passkey prompt, a sheet or a popover used
                // to be tiled the moment it appeared — every other window on
                // the desktop squeezed aside — and only floated a sweep or a
                // second later, when AX answered or the "AX cannot see it"
                // timer ran out. Shuttle never tiles a window it has not
                // classified, and nothing jumps. The wait is a sweep or two
                // for a real window (the creation ladder and the follow-up
                // below re-ask), and bounded by that timer for one AX never
                // names. Off-screen desktops still guess "manage" (S0): AX
                // cannot see them, and guessing no would unmanage a whole
                // desktop.
                if self.standardWindow[w.id] == nil, !screenLocked,
                   !Set(w.spaces).isDisjoint(with: showing), !laidOut.contains(w.id) {
                    held.insert(w.id)
                    continue
                }
                let bundle = bundles[w.pid] ?? nil
                if !laidOut.contains(w.id),
                   let claim = self.claimForPad(w, bundle: bundle, declared: cfg.scratchpads)
                {
                    self.pads[claim.name] = Pad(wid: w.id, pid: w.pid)
                    unmanagedNow.insert(w.id)
                    fileLoose(w)
                    if claim.wanted { padsArrived.append(claim.name) }
                    continue
                }
                if let b = bundle, Daemon.autoFloatBundles.contains(b) {
                    unmanagedNow.insert(w.id)
                    fileLoose(w)
                    continue
                }
                // Borderless fullscreen — a game, a video player — covers its
                // whole display, menu bar included. Tiling it would shrink it
                // into a slot; it floats, in its workspace, until it is window
                // sized again. Judged only where the menu bar is showing, which
                // is what makes "covers the menu bar" unambiguous, and never for
                // a window weft already lays out.
                if !exitingFullscreen,
                   Daemon.isBorderlessFullscreen(w.frame, among: screenFrames),
                   !sp.workspaces.values.contains(where: { $0.layout.windows.contains(w.id) }) {
                    unmanagedNow.insert(w.id)
                    fileLoose(w)
                    continue
                }
                if let outcome = matchRules(cfg.rules, app: w.app, bundleID: bundle, title: w.title) {
                    // The space half of a rule is independent of the tiling
                    // half, and is read first: `manage = false` says "do not
                    // lay this window out", not "leave it wherever it opened".
                    // A float with `space = "main"` used to be dropped here
                    // before the move was ever considered, so the rule did
                    // half of what it said and said nothing about the rest.
                    //
                    // Only windows AX has positively classified as standard
                    // are moved. A cross-space move is the one thing in a
                    // sweep that does not correct itself next time round: get
                    // it wrong and the window is on another desktop, and an
                    // app whose sheet or popover was carried off alone stops
                    // routing clicks and scrolls to the parent it left behind.
                    // `nil` here is "AX has not answered yet" — the 1.1s
                    // reclassify sweep is already scheduled, and leaving the
                    // window out of `spaceMoveAttempts` lets that sweep do the
                    // move once the answer is in. Tiling can afford to guess
                    // (§S0); this cannot.
                    //
                    // While a fullscreen memo is open the space half is not
                    // the rule's to make at all: an exit restores the memo,
                    // not the app's assignment. The attempt is not spent
                    // either — the memo settle consumes it when the window is
                    // home, and when the memo dies the rule still gets its one
                    // move afterwards. `fullscreen-return = "rule"` lifts the
                    // silence: the exit is the rule's assignment to make too,
                    // and the restore never runs.
                    if ruleOwnsExit || !exitingFullscreen {
                        switch spaceMoveDecision(
                            outcome: outcome,
                            isStandardWindow: self.standardWindow[w.id],
                            alreadyAttempted: self.spaceMoveAttempts.contains(w.id)
                        ) {
                        case .move(let target):
                            // An unknown label does not spend the attempt: the
                            // rule retires it and asks again for a few sweeps, so
                            // a rule naming a desktop the window could reach (a
                            // config edit mid-launch, labels still seeding) does
                            // its job, and one nobody can satisfy stops trying.
                            if let targetWsID = sp.resolveWorkspace(target) {
                                self.spaceMoveAttempts.insert(w.id)
                                self.spaceMoveUnknown.removeValue(forKey: w.id)
                                pendingMoves.append(RuleMove(wid: w.id, app: w.app, targetWsID: targetWsID, label: target))
                            } else {
                                let tries = self.spaceMoveUnknown[w.id]?.tries ?? 0
                                self.spaceMoveUnknown[w.id] = (label: target, tries: tries + 1)
                                if tries == 0 {
                                    fputs(
                                        "weftd: rule wants '\(w.app)' (\(w.id)) on '\(target)' "
                                            + "but no desktop has that label yet — the move waits a few sweeps\n",
                                        stderr
                                    )
                                } else if tries >= Self.spaceMoveUnknownBudget - 1 {
                                    self.spaceMoveAttempts.insert(w.id)
                                    self.spaceMoveUnknown.removeValue(forKey: w.id)
                                    fputs(
                                        "weftd: rule cannot place '\(w.app)' (\(w.id)) on '\(target)' "
                                            + "— no desktop with that label\n",
                                        stderr
                                    )
                                }
                            }
                        case .wait:
                            // The change that stopped app sheets and popovers
                            // being carried to other desktops. Logged once per
                            // window so a report can show it firing — and show
                            // whether the window it held back was a real one.
                            if self.spaceMoveDeferredLogged.insert(w.id).inserted {
                                fputs(
                                    "weftd: holding '\(w.app)' (\(w.id)) — rule wants space "
                                        + "'\(outcome.space ?? "?")', waiting for AX to say what it is\n",
                                    stderr
                                )
                            }
                        case .skip:
                            // Closes the story on a window that was held: AX has
                            // answered, and the answer was "a panel, not a
                            // window". Left where it is, deliberately.
                            if self.standardWindow[w.id] == false,
                               self.spaceMoveDeferredLogged.remove(w.id) != nil {
                                fputs(
                                    "weftd: '\(w.app)' (\(w.id)) is a panel, not a window — "
                                        + "left on this desktop\n",
                                    stderr
                                )
                            }
                        }
                    }
                    if !outcome.manage {
                        unmanagedNow.insert(w.id)
                        fileLoose(w)
                        continue
                    }
                }
                if self.strikes[w.id, default: 0] >= 2 {
                    unmanagedNow.insert(w.id)
                    fileLoose(w)
                    continue
                }
                windowDesktops[w.id] = w.spaces
            }
            for wid in unmanagedNow.subtracting(self.unmanaged).sorted() {
                fputs("weftd: floating \(wid) (rule/quirk — excluded from layouts)\n", stderr)
            }
            self.manualFloat = self.manualFloat.intersection(worldWids)
            self.floatFrames = self.floatFrames.filter { worldWids.contains($0.key) }
            unmanagedNow.formUnion(self.manualFloat)
            self.unmanaged = unmanagedNow
            // Membership is macOS's: each window is in the workspace of the
            // one desktop the WindowServer reports it on. Laid-out and loose
            // windows go through it together and are split back by which of
            // the two they are, so a float keeps its desktop's membership.
            let live = Set(sp.wsOrder)
            let reconciled = membershipByDesktop(
                windowDesktops.merging(looseDesktops) { tiled, _ in tiled }, active: sp.active
            ).members
            let looseIDs = Set(looseDesktops.keys)
            let membership = reconciled.mapValues { $0.filter { !looseIDs.contains($0) } }
            for id in live {
                sp.workspaces[id]?.loose = Set((reconciled[id] ?? []).filter { looseIDs.contains($0) })
            }
            var screens: [WorkspaceID: Frame] = [:]
            for id in live {
                screens[id] = sp.desktop(of: id).flatMap { usableBySpace[$0] }
            }
            let (synced, _) = syncMembership(
                sp, membership: membership, live: live,
                screens: screens, config: tilingConfig(cfg.general)
            )
            sp = synced
            // Workspaces seen for the first time this launch take the layout
            // the user last chose for them, else the `[[space]]` declaration,
            // else the general default. One that already had a layout keeps it:
            // this branch is seeding, not enforcement.
            for id in live.subtracting(priorKeys) {
                guard let ws = sp.workspaces[id] else { continue }
                let kind = ws.overrideKind
                    ?? cfg.spaces.first(where: { $0.label == ws.label })?.layout
                    ?? cfg.general.defaultLayout
                self.convertLayout(&sp, workspace: id, to: kind)
            }
            // Fullscreen exit: put every window coming out of native
            // fullscreen back where the memo says it was (REDESIGN.md).
            // macOS files it on the space it fullscreened from, so most are
            // home after this sweep's membership sync and need only their old
            // tree slot rebuilt — one neighbour insert. A window that exited
            // to some other desktop (auto-arrange, a drag in Mission Control)
            // gets one bridged move in phase 3 instead. Home settles the
            // memo, and takes the rule's one space decision with it: the
            // `[[rule]] space` assignment wins when the window opens, not
            // when it leaves fullscreen. A memo whose workspace is gone drops
            // through to the old behavior. The user's `fullscreen-return =
            // "rule"` mutes the memo outright — the loop's answer is always
            // `.forget`, so the rule and the sweep alone place the window.
            for wid in self.fullscreenMemos.keys.sorted() {
                guard let memo = self.fullscreenMemos[wid] else { continue }
                switch fullscreenSettle(
                    stillFullscreen: world.fullscreen.contains(wid),
                    memo: memo,
                    state: sp,
                    of: wid,
                    policy: cfg.general.fullscreenReturn
                ) {
                case .fullscreen:
                    continue
                case .forget:
                    self.fullscreenMemos.removeValue(forKey: wid)
                    self.fullscreenMoveTries.removeValue(forKey: wid)
                    if cfg.general.fullscreenReturn == .rule {
                        fputs("weftd: \(wid) left fullscreen under fullscreen-return = \"rule\" — placed like a fresh window\n", stderr)
                    } else {
                        fputs("weftd: \(wid) left fullscreen but its memo workspace is gone — left where it is\n", stderr)
                    }
                case .home(let tree):
                    // The workspace is back to being theirs. The remembered
                    // subtree replaces the reflowed one wholesale — the
                    // paused workspace cannot be commanded or dragged on
                    // while anything is fullscreen, so the members still
                    // match and the arrangement returns exactly — and the
                    // rule's one space decision retires unspent: it applies
                    // when the window opens, not when it exits.
                    if let tree, case .tiling = sp.workspaces[memo.workspace]?.layout {
                        sp.setLayout(.tiling(tree), of: memo.workspace)
                    }
                    self.fullscreenMemos.removeValue(forKey: wid)
                    self.fullscreenMoveTries.removeValue(forKey: wid)
                    self.spaceMoveAttempts.insert(wid)
                    let app = self.appNames[wid] ?? "window \(wid)"
                    fputs("weftd: returned \(app) (\(wid)) from fullscreen to \(sp.label(of: memo.workspace) ?? "?")\n", stderr)
                case .move(let follow):
                    // A memo decision for a window NOT yet on its workspace:
                    // one bridged move, then the next sweep's home settle
                    // restores the remembered slot work. Follow only when the
                    // workspace shows nowhere: the exit was the user's own
                    // act, so a hidden workspace comes into view.
                    pendingFullscreen.append(FullscreenRestore(
                        wid: wid,
                        app: self.appNames[wid] ?? "window \(wid)",
                        targetWsID: memo.workspace,
                        label: sp.label(of: memo.workspace) ?? "?",
                        follow: follow
                    ))
                }
            }
            self.spaces = sp
            let currentSids = Set(sp.currentByDisplay.values)
            let visible = world.windows.filter { !Set($0.spaces).isDisjoint(with: currentSids) }
            let total = sp.workspaces.values.reduce(0) { $0 + $1.layout.windows.count }
            return (currentSids, visible, total)
        }

        // ── Phase 3 (off-core): privileged calls, AX binding, frame writes. ──
        // A window waiting out the "on screen but AX cannot see it" timer needs
        // a sweep after the timer expires to actually be judged. Nothing else
        // guarantees one — a popover that opens while the desktop is otherwise
        // idle produces no further events — so the verdict would never land and
        // it would stay tiled. One shot, cancellable, no steady-state polling.
        if !freshUnbindable.isEmpty {
            pendingClassify?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
            pendingClassify = work
            syncQueue.asyncAfter(deadline: .now() + 1.1, execute: work)
        }
        // A held window is tiled by the first sweep after AX answers. Real
        // windows answer within a sweep or two, so ask again soon rather than
        // leave a new window untiled until the "AX cannot see it" timer.
        if !held.isEmpty {
            pendingHeld?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
            pendingHeld = work
            syncQueue.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        // A window judged "not a real window" gets one more sweep to disagree,
        // once the app has had a few seconds to finish starting. Nothing else
        // guarantees one: an app that opens a window on an otherwise idle
        // desktop produces no further events, so the second answer would never
        // be asked for and the first would stand for the window's whole life.
        let recheckDue: TimeInterval? = core.sync {
            self.negativeVerdict
                .filter { !self.recheckedNegatives.contains($0.key) }
                .map { Self.negativeRecheckDelay - now.timeIntervalSince($0.value) }
                .min()
        }
        if let delay = recheckDue {
            pendingRecheck?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
            pendingRecheck = work
            syncQueue.asyncAfter(deadline: .now() + max(delay, 0.05), execute: work)
        }
        // Rule moves happen here, in phase 3 — *after* phase 2 has already
        // filed each window under the space SLS reported for it. So a window a
        // rule relocates is, from this moment, laid out by the wrong space's
        // tree, and moving a window between spaces produces no event that would
        // bring us back. The membership stayed wrong for the life of the
        // window: two terminals filed under different spaces both computed the
        // east half of their own layout and landed on exactly the same pixels,
        // one invisible underneath the other.
        //
        // Re-sync once the moves have settled. `spaceMoveAttempts` already caps
        // each window at one move for its lifetime, so the extra pass cannot
        // move anything again and cannot feed itself.
        var moved = false
        // Fullscreen restores first, ahead of any rule move the same window
        // could have collected: the memo decides where an exiting window
        // belongs, and once home the sweep settles it and retires the rule's
        // own attempt.
        for m in pendingFullscreen {
            let placed = moveWindow(m.wid, toWorkspace: m.targetWsID, follow: m.follow)
            if placed.ok {
                fputs("weftd: returned \(m.app) (\(m.wid)) from fullscreen to \(m.label)\n", stderr)
                moved = true
            } else {
                let gaveUp: Bool = core.sync {
                    let tries = self.fullscreenMoveTries[m.wid, default: 0] + 1
                    self.fullscreenMoveTries[m.wid] = tries
                    guard tries >= 3 else { return false }
                    self.fullscreenMemos.removeValue(forKey: m.wid)
                    self.fullscreenMoveTries.removeValue(forKey: m.wid)
                    self.spaceMoveAttempts.insert(m.wid)
                    return true
                }
                fputs(
                    "weftd: \(m.app) (\(m.wid)) is not where it fullscreened from — "
                        + "\(gaveUp ? "cannot" : "will retry to") move it back to \(m.label): \(placed.error ?? "?")\n",
                    stderr
                )
            }
        }
        for m in pendingMoves {
            moved = attemptRuleMove(
                wid: m.wid, app: m.app, targetWsID: m.targetWsID, label: m.label
            ) || moved
        }
        for name in padsArrived { _ = summonPad(name) }
        if moved {
            pendingRuleResync?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
            pendingRuleResync = work
            syncQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        let tBind0 = Date()
        applier.bind(windows: visible.map { (wid: $0.id, pid: $0.pid) })
        applier.forget(keeping: worldWids)
        let tBind = Date()
        Trace.record("sweep.bind", ms: tBind.timeIntervalSince(tBind0) * 1000)
        Trace.record("sweep.total", ms: tBind.timeIntervalSince(t0) * 1000)
        // Only the display the user is actually on may raise anything.
        //
        // Raising calls `NSRunningApplication.activate()`, and with two
        // displays this loop raised the focused window of *each* visible
        // space — so the two monitors took it in turns to activate their own
        // window, every activation posted a focused-window notification, and
        // every one of those scheduled another sweep. The daemon sat there
        // flipping focus between two windows on two displays forever, with
        // nobody touching the machine. It is in the log as an unbroken
        // alternation of `windowFocused` between the same two window ids.
        let focusedSID = readSpaces().currentSpace
        layOutDesktops(showing: currentSids, focused: focusedSID)
        lookAgainIfUnbound(showing: currentSids)
        watchCurrent()
        scheduleLayoutSave()
        bus.emit(stateChangedEvent())
        if initial {
            let geometry = displaysWestToEast().enumerated().map { i, uuid -> String in
                let f = usableScreen(onDisplay: uuid)
                let mark = uuid == focusedDisplay ? "*" : ""
                return "\(i + 1)\(mark) \(Int(f.width))x\(Int(f.height))@\(Int(f.x)),\(Int(f.y))"
            }.joined(separator: " ")
            func ms(_ a: Date, _ b: Date) -> Int { Int(b.timeIntervalSince(a) * 1000) }
            fputs("weftd: displays \(geometry) spaces \(currentSids.count) current, \(allSids.count) total, windows \(total)\n", stderr)
            // Where a restart actually goes. Reading the WindowServer is
            // cheap; the two AX phases are not, and both are the kind of cost
            // that grows with how many apps are open — so a number here is
            // the difference between "weft is slow to start" and a fix.
            fputs(
                "weftd: first sweep \(ms(t0, Date()))ms "
                    + "(world \(ms(t0, tRead))ms, classify \(unclassified.count) "
                    + "\(ms(tClassify0, tClassify))ms, bind \(ms(tBind0, tBind))ms)\n",
                stderr
            )
        }
    }

    /// Lay out every showing desktop, and every hidden one whose layout has
    /// changed and whose windows weft holds elements for — so a desktop is in
    /// its tiles before it shows (`desktopsToLayOut`, NATIVE.md "Cold
    /// start"). Sync queue only.
    private func layOutDesktops(showing: Set<SpaceID>, focused: SpaceID?) {
        let sp = readSpaces()
        let config = tilingConfig()
        var computed: [SpaceID: [WindowID: Frame]] = [:]
        for sid in sp.order {
            guard case .tiling(let tree)? = sp.layout(on: sid) else { continue }
            computed[sid] = layout(tree, in: usableScreen(for: sid), config: config)
        }
        let written = lazyLock.withLock { () -> [SpaceID: [WindowID: Frame]] in
            lastWrittenLayouts = lastWrittenLayouts.filter { computed[$0.key] != nil }
            return lastWrittenLayouts
        }
        let todo = desktopsToLayOut(showing: showing, computed: computed, lastWritten: written, bound: applier.isBound)
        // Not while the mouse button is down: a window in the hand is not where
        // its layout says, and would be pulled out of it. Once it is up.
        if NSEvent.pressedMouseButtons & 1 != 0, !todo.isEmpty {
            layOutAfterRelease()
            return
        }
        let live = draggedLock.withLock { liveDesktop }
        for sid in todo where sid != live {
            applySpaceLayout(sid, raiseFocus: sid == focused && showing.contains(sid))
            lazyLock.withLock { lastWrittenLayouts[sid] = computed[sid] }
        }
    }

    /// Sweep again when the mouse button comes up. Nothing announces that, so
    /// look every tenth of a second; it ends with the press.
    private func layOutAfterRelease() {
        func look() {
            syncQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                if NSEvent.pressedMouseButtons & 1 != 0 { return look() }
                waitingForRelease = false
                syncFromSnapshot()
            }
        }
        // A sweep can be on the command queue; the flag is this one's.
        syncQueue.async { [weak self] in
            guard let self, !waitingForRelease else { return }
            waitingForRelease = true
            look()
        }
    }

    /// A desktop just shown may hold windows its app had not listed yet (S0):
    /// sweep again shortly, a few times at most after each desktop change, so
    /// they are tiled once the app answers. No standing timer.
    private func lookAgainIfUnbound(showing: Set<SpaceID>) {
        let sp = readSpaces()
        let windows = showing.flatMap { sp.layout(on: $0)?.windows ?? [] }
        let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
        let go = lazyLock.withLock { () -> Bool in
            guard needsAnotherLook(showingWindows: windows, bound: applier.isBound, triesLeft: lookAgainTries) else {
                return false
            }
            lookAgainTries -= 1
            pendingLookAgain?.cancel()
            pendingLookAgain = work
            return true
        }
        if go { syncQueue.asyncAfter(deadline: .now() + 0.25, execute: work) }
    }

    private func writeSpaces(_ next: SpaceState) {
        updateSpaces { $0 = next }
    }

    /// Drop a dead window from every layout and every side table, right now.
    /// Waiting for the next sweep left the survivors holding the dead
    /// window's half of the split for as long as the sweep took.
    private func forgetWindow(_ wid: WindowID) {
        updateSpaces { sp in sp.removeWindow(wid) }
        core.sync {
            self.pids.removeValue(forKey: wid)
            self.appNames.removeValue(forKey: wid)
            self.windowTitles.removeValue(forKey: wid)
            self.strikes.removeValue(forKey: wid)
            self.standardWindow.removeValue(forKey: wid)
            self.unbindableSince.removeValue(forKey: wid)
            self.manualFloat.remove(wid)
            self.floatFrames.removeValue(forKey: wid)
            self.unmanaged.remove(wid)
            self.negativeVerdict.removeValue(forKey: wid)
            self.recheckedNegatives.remove(wid)
        }
        // Minimising comes through here too, and a scratchpad's window may be
        // in the Dock because weft put it there: only a window that is gone.
        if WorldReader.frame(of: wid) == nil {
            core.sync { if let name = self.padName(of: wid) { self.pads.removeValue(forKey: name) } }
        }
        // An app that keeps a closed window to show again gives it a new AX
        // element when it does; the old one is dead.
        applier.forgetElement(wid)
        // The WindowServer recycles window ids, and `watchOnLoop` skips any wid
        // it already holds an element for — so a dead id left in the observer's
        // table means the next window handed that number never gets a move or
        // resize notification for as long as the daemon runs.
        observers.forgetWindow(wid)
        heldLock.withLock {
            _ = appHeld.removeValue(forKey: wid)
            _ = selfMoves.removeValue(forKey: wid)
        }
    }

    private func watchCurrent() {
        let sp = readSpaces()
        let pids = allPids()
        let currentSids = Set(sp.currentByDisplay.values)
        let wids = currentSids.flatMap { sp.layout(on: $0)?.windows ?? [] }
        observers.watch(
            pids: Array(Set(pids.values)),
            windows: wids.compactMap { wid in pids[wid].map { (wid, $0) } }
        )
        serverEvents.watch(Set(pids.keys))
    }

    // MARK: - Observer events (always on core)

    /// Trailing-edge delayed resync: newborn windows may report no spaces
    /// and no AX element in the first sync after creation — one quiet
    /// follow-up heals both without polling in steady state. 0.3s is the
    /// measured compromise: the tile visibly lands fast, and SLS/AX have
    /// settled by then.
    private var pendingResync: DispatchWorkItem?
    /// Leading debounce for world resyncs. One app launch fires
    /// windowCreated + appLaunched + focusChanged within a few milliseconds,
    /// and each of those used to run a full WindowServer sweep *plus* schedule
    /// a second one — six sweeps for one new window. Both timers live on
    /// `syncQueue` and are only touched from it, so no lock is needed.
    private var pendingFastSync: DispatchWorkItem?
    /// Coalesced trailing apply for user drags. Direct `applyCurrentSpace()`
    /// on every Moved/Resized fought the user's hand (retile mid-drag) and,
    /// combined with unconditional focusAndWarp, looked like windows "moving
    /// by themselves". Now drags settle first, then we tile once.
    private var pendingDragApply: DispatchWorkItem?
    /// One-shot re-check for windows still inside the unbindable grace period.
    private var pendingClassify: DispatchWorkItem?
    /// One-shot second opinion on a window judged "not a real window".
    private var pendingRecheck: DispatchWorkItem?
    /// The quick re-sweep for windows held until AX classifies them.
    private var pendingHeld: DispatchWorkItem?
    /// Follow-up sweep after a rule relocates a window, so layout membership
    /// catches up with where the window actually is.
    private var pendingRuleResync: DispatchWorkItem?
    /// The desktops weft has actually reacted to, per display. Compared
    /// against the WindowServer by `checkSpaceChanged`; also written by the
    /// notification path so a switch weft heard about is not handled twice.
    ///
    /// Written from the observer thread and read from the sync queue, so it
    /// carries its own lock rather than belonging to either.
    private var actedSpacesLocked: [String: SpaceID] = [:]
    private let actedSpacesLock = NSLock()
    /// Mission Control is open (the Dock's AX notifications). The windows are
    /// its to arrange then, and a desktop or a window's desktop can change
    /// under it, so sweeps and frame writes wait; closing it re-reads every
    /// display and every window's desktop (NATIVE.md).
    private var missionControlOpenLocked = false
    private let missionControlLock = NSLock()
    private var missionControlOpen: Bool { missionControlLock.withLock { missionControlOpenLocked } }
    /// Trailing re-apply after `space move-window`, for the size write an app
    /// drops while it is still changing spaces.
    private var pendingMoveSettle: DispatchWorkItem?
    /// Debounced write of `layouts.json`.
    private var pendingLayoutSave: DispatchWorkItem?
    /// The frames last written to each tiling desktop, showing or not, so a
    /// hidden one is written again only when its layout changes. Sweeps run
    /// on the sync queue and, for some commands, on the command queue, so
    /// these three are under `lazyLock`.
    private var lastWrittenLayouts: [SpaceID: [WindowID: Frame]] = [:]
    /// Further sweeps allowed for a desktop just shown whose windows are not
    /// all bound yet; reset on every desktop change.
    private var lookAgainTries = 4
    private var pendingLookAgain: DispatchWorkItem?
    private let lazyLock = NSLock()

    /// Request a world resync. `fast` collapses the current burst into a single
    /// sweep ~20 ms out; the 0.3 s trailing sweep always follows, because a
    /// newborn window reports no spaces and no AX element until SLS settles.
    private func scheduleSync(fast: Bool = true) {
        if fast {
            pendingFastSync?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
            pendingFastSync = work
            syncQueue.asyncAfter(deadline: .now() + 0.02, execute: work)
        }
        pendingResync?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.syncFromSnapshot() }
        pendingResync = work
        syncQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func scheduleDragSettleApply(_ wid: WindowID, byHand: Bool) {
        draggedLock.withLock {
            _ = dragged.insert(wid)
            if byHand { _ = handMoved.insert(wid) }
        }
        armDragSettle()
    }

    /// Settle once things have been quiet for a beat — and the button is up:
    /// judging a window mid-drag would fight the hand.
    private func armDragSettle() {
        pendingDragApply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                self.armDragSettle()
                return
            }
            let (moved, hand) = self.draggedLock.withLock { () -> (Set<WindowID>, Set<WindowID>) in
                defer { self.dragged.removeAll(); self.handMoved.removeAll() }
                return (self.dragged, self.handMoved)
            }
            self.settleMoves(moved, byHand: hand)
            self.bus.emit(self.stateChangedEvent())
        }
        pendingDragApply = work
        syncQueue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Windows moved or resized since the last drag-settle apply.
    private let draggedLock = NSLock()
    private var dragged = Set<WindowID>()
    /// Of those, the ones moved with the mouse button down: by the user.
    private var handMoved = Set<WindowID>()
    /// The desktop whose windows are making room for a dragged one. Sweeps
    /// leave its frames alone: the layout they would write is the one from
    /// before the drag.
    private var liveDesktop: SpaceID?
    /// A weft mouse gesture (modifier drag, border drag) is in progress.
    private var weftDragging = false

    /// Windows whose app keeps putting them somewhere else, and the slot it
    /// keeps refusing. Writes to that slot are skipped (`applyFrames`) until
    /// the layout gives the window a different one. Under `heldLock`.
    private var appHeld: [WindowID: Frame] = [:]
    /// Recent corrections of an app moving its own window, per window and
    /// slot. Under `heldLock`.
    private var selfMoves: [WindowID: (slot: Frame, times: [Double])] = [:]
    private let heldLock = NSLock()
    /// Corrections inside `selfMoveWindow` before weft stops fighting.
    private static let selfMoveLimit = 3
    private static let selfMoveWindow = 10.0

    /// What a move or resize nobody in weft asked for means.
    ///
    /// - Dropped on another display: macOS has filed it on that display's
    ///   desktop; a sweep takes the membership from macOS, so the window
    ///   joins that layout instead of being dragged back.
    /// - Resized by hand: the borders on the edges the user dragged move to
    ///   match, so the new size is kept and the neighbours make room.
    /// - Moved by hand: back into its slot. Rearranging is the modifier
    ///   drag's job, which shows where a window will land before it does.
    /// - Moved by its app: back into its slot — but an app that keeps
    ///   moving it away from the same slot is left alone after a few tries
    ///   rather than fought for ever.
    private func settleMoves(_ moved: Set<WindowID>, byHand: Set<WindowID>) {
        let sp = readSpaces()
        var resync = false
        let now = ProcessInfo.processInfo.systemUptime
        for wid in moved {
            guard let sid = showingDesktop(holding: wid, in: sp),
                  case .tiling(let tree)? = sp.layout(on: sid), tree.windows.contains(wid),
                  let actual = WorldReader.frame(of: wid)
            else { continue }
            let screen = usableScreen(for: sid)
            let config = tilingConfig()
            let frames = WeftCore.layout(tree, in: screen, config: config)
            guard let wanted = frames[wid] else { continue }

            let centre = CGPoint(x: actual.x + actual.width / 2, y: actual.y + actual.height / 2)
            if let landed = displayUUID(containing: centre), let home = sp.displayBySpace[sid], landed != home {
                fputs("weftd: window \(wid) dropped on another display — it joins that desktop\n", stderr)
                resync = true
                continue
            }

            if byHand.contains(wid) {
                heldLock.withLock {
                    _ = appHeld.removeValue(forKey: wid)
                    _ = selfMoves.removeValue(forKey: wid)
                }
                let resized = abs(actual.width - wanted.width) > 4 || abs(actual.height - wanted.height) > 4
                if resized {
                    let next = tree.absorbingHandResize(
                        of: wid, to: actual, frames: frames, innerGap: config.innerGap
                    )
                    if next != tree {
                        updateSpaces { $0.setLayout(.tiling(next), on: sid) }
                        noteEdit(on: sid, from: tree, to: next)
                        scheduleLayoutSave()
                    }
                }
                continue
            }

            // The app's own doing.
            let tries: Int = heldLock.withLock {
                var record: (slot: Frame, times: [Double]) =
                    selfMoves[wid].flatMap { $0.slot == wanted ? $0 : nil } ?? (wanted, [])
                record.times = record.times.filter { now - $0 < Self.selfMoveWindow } + [now]
                selfMoves[wid] = record
                return record.times.count
            }
            if tries > Self.selfMoveLimit {
                let fresh: Bool = heldLock.withLock {
                    defer { appHeld[wid] = wanted }
                    return appHeld[wid] != wanted
                }
                if fresh {
                    fputs("weftd: window \(wid) keeps moving itself out of its tile — leaving it where its app wants it\n", stderr)
                }
            }
        }
        if resync { scheduleSync() }
        applyDesktops(showing: moved)
    }

    /// The showing desktop each window is on, if it is on one.
    private func showingDesktop(holding wid: WindowID, in sp: SpaceState) -> SpaceID? {
        guard let ws = sp.workspace(holding: wid), sp.showingDisplay(of: ws) != nil else { return nil }
        return sp.desktop(of: ws)
    }

    /// Lay out the current desktop and every other showing desktop holding
    /// one of `wids`. The current desktop alone missed the other display: an
    /// app that resized itself there after its first frame (Linear, seen
    /// live) kept the wrong size until something else retiled.
    private func applyDesktops(showing wids: Set<WindowID>, also extra: SpaceID? = nil) {
        let sp = readSpaces()
        let current = sp.currentSpace
        var sids = Set(wids.compactMap { showingDesktop(holding: $0, in: sp) })
        if let current { sids.insert(current) }
        if let extra { sids.insert(extra) }
        for sid in sids.sorted() {
            applySpaceLayout(sid, raiseFocus: sid == current)
        }
    }

    // MARK: - Creation ladder

    /// Windows a creation notification named that have not landed yet, and
    /// when each was announced. Touched only from `syncQueue`, like the other
    /// sweep timers.
    private var awaitedWindows: [WindowID: DispatchTime] = [:]
    /// Apps that have told us they launched but hold no window weft can
    /// settle on yet. Sibling of `awaitedWindows`: the pin for the case where
    /// the creation notification never came — see `.appLaunched`.
    private var awaitedApps: [Int32: DispatchTime] = [:]
    private var pendingLadder: DispatchWorkItem?
    /// When the ladder sweeps, in ms after the newest creation or launch.
    ///
    /// This replaces a fixed pair — one sweep at 20 ms and one at 300 ms — for
    /// the case where something newborn (a window, a launch) is outstanding. A
    /// newborn window usually has no space membership and no AX element at
    /// 20 ms, so in practice it landed on the 300 ms sweep every time: the
    /// visible beat before a new window takes its slot. Sweeping on a doubling
    /// schedule and stopping the moment each waiter is tiled and bound lands a
    /// native app in one or two rungs; a slow Electron launch walks further up
    /// and ends no worse than before. The last rungs are past the old 300 ms
    /// on purpose — they are the heal for a window or an app that took its
    /// time, which a fixed pair used to strand until the next event of
    /// any kind.
    ///
    /// The first rung is as good as at once: a fast app's window can be bound
    /// by the time it is announced, and one look too many costs far less than
    /// a frame's wait for every window.
    private static let creationLadderMs: [Int] = [1, 16, 32, 64, 128, 256, 512, 1024, 2048]

    private func awaitWindow(_ wid: WindowID) {
        if awaitedWindows[wid] == nil { awaitedWindows[wid] = .now() }
        // Restart from the fastest rung: the newest waiter deserves the quick
        // sweeps, and anything older still waiting is checked on each of them.
        runLadder(rung: 0, origin: .now())
    }

    /// Wait for an app's first window by sweeping until one of it is landable.
    ///
    /// The pin that made launches look inconsistent: `watchCurrent()` gives an
    /// app-level observer only to pids weft already holds windows for, so the
    /// `AXWindowCreated` for an app's *first* window could not fire — the
    /// observer did not exist yet — and the ladder never started. OS state did
    /// the only other thing, two sweeps (20 ms + 300 ms) off `appLaunched`, and
    /// an app that was slower than those sat at macOS's size and spot until
    /// the next event of any kind: sometimes the next launch, sometimes a
    /// click this new window stole focus despite never being tiled.
    ///
    /// Two halves: attaching the app's observer right here, before the window
    /// exists — so the creation notification for that first window *can* fire,
    /// and this app's windows wait the fine-grained escalation it brings —
    /// and this pid-keyed ladder as the backstop for when AX observe fails
    /// (`watch` is denied without the Accessibility grant) or the notification
    /// is lost. Settles the moment the app holds one window that is in a
    /// layout with a bound element.
    private func awaitApp(_ pid: Int32) {
        observers.watch(pids: [pid], windows: [])
        if awaitedApps[pid] == nil { awaitedApps[pid] = .now() }
        runLadder(rung: 0, origin: .now())
    }

    private func runLadder(rung: Int, origin: DispatchTime) {
        pendingLadder?.cancel()
        guard rung < Self.creationLadderMs.count else {
            // Out of rungs. Record what never settled so the trace says so,
            // and leave those windows to the ordinary sweeps.
            for (wid, t0) in awaitedWindows {
                Trace.record("create.unsettled", ms: Self.ms(since: t0), detail: "\(wid)")
            }
            for (pid, t0) in awaitedApps {
                Trace.record("create.unsettled", ms: Self.ms(since: t0), detail: "pid \(pid)")
            }
            awaitedWindows.removeAll()
            awaitedApps.removeAll()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Look before sweeping: most of what apps announce is never
            // tiled (Newborn.swift), and a sweep cannot settle it.
            if self.settleAwaited(rung: rung) {
                self.syncFromSnapshot()
                self.settleAwaited(rung: rung)
            }
            if !self.awaitedWindows.isEmpty || !self.awaitedApps.isEmpty {
                self.runLadder(rung: rung + 1, origin: origin)
            }
        }
        pendingLadder = work
        syncQueue.asyncAfter(
            deadline: origin + .milliseconds(Self.creationLadderMs[rung]), execute: work
        )
    }

    /// Drop every awaited thing that has landed: a window in a layout with an
    /// AX element bound (so its frame write is real), a window judged
    /// unmanaged (a rule, a dialog, a panel — landed, just not tiled), or an
    /// app holding one window that is. So does anything that turns out to be
    /// nothing weft tiles, or to have closed.
    ///
    /// True when something still waiting is a window a sweep would read.
    @discardableResult
    private func settleAwaited(rung: Int) -> Bool {
        guard !awaitedWindows.isEmpty || !awaitedApps.isEmpty else { return false }
        var wantsSweep = false
        let sp = readSpaces()
        let readable = WorldReader.readableWindows(ownedBy: Set(awaitedApps.keys))
        let (unmanaged, windowsByApp) = core.sync {
            var byApp: [Int32: [WindowID]] = [:]
            for (wid, pid) in self.pids { byApp[pid, default: []].append(wid) }
            return (self.unmanaged, byApp)
        }
        for (pid, t0) in awaitedApps {
            let landable = windowsByApp[pid]?.first { wid in
                applier.isBound(wid) && sp.workspaces.values.contains { ws in
                    ws.layout.windows.contains(wid)
                }
            }
            guard let landable else {
                let unsettled = (readable[pid] ?? []).contains { !unmanaged.contains($0) }
                    && WorldReader.manages(pid: pid, fresh: true)
                if newbornAppStep(landed: false, unsettled: unsettled) == .sweep { wantsSweep = true }
                continue
            }
            awaitedApps.removeValue(forKey: pid)
            // "Bound in a layout" is the same bar the window half of this
            // settle applies to a window a creation notification named — but
            // this window never got one (the observer may not even exist, the
            // access grant may be missing), so there is no fine-grained
            // escalation to hand it back to. The ordinary sweeps carry it
            // from here: the tile has landed, what is left is verification,
            // and the frame-write check owns that.
            Trace.record(
                "create.settle", ms: Self.ms(since: t0),
                detail: "pid \(pid) at rung \(rung + 1) — window \(landable) landed"
            )
        }
        for (wid, t0) in awaitedWindows {
            // On a hidden desktop — a rule sent it there — it cannot be bound
            // until that desktop shows, and sweeping does not change that.
            let home = sp.order.first { sp.layout(on: $0)?.windows.contains(wid) == true }
            let tiled = home.map { applier.isBound(wid) || !sp.visibleSpaces.contains($0) } ?? false
            let landed = tiled || unmanaged.contains(wid)
            switch newbornStep(look: landed ? .window : WorldReader.look(at: wid), landed: landed, rung: rung) {
            case .sweep: wantsSweep = true
            case .wait: break
            case .settled:
                awaitedWindows.removeValue(forKey: wid)
                // Two phases, so `create.settle` says how long a window takes
                // to land and is not drowned by the tooltips.
                Trace.record(
                    landed ? "create.settle" : "create.ignored", ms: Self.ms(since: t0),
                    detail: "\(wid) at rung \(rung + 1)\(tiled ? "" : ", unmanaged")"
                )
            }
        }
        return wantsSweep
    }

    private static func ms(since t0: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- t0.uptimeNanoseconds) / 1_000_000
    }

    /// Give back the slots of windows that were closed without being
    /// destroyed.
    ///
    /// An app that keeps running after its window closes — Ghostty, most
    /// Electron apps — orders the window out and keeps it, so no destroyed
    /// notification arrives and the survivors never grew into the gap until
    /// some later sweep happened by. One on-screen list per focus change,
    /// compared with what the visible layouts hold, catches it the moment
    /// focus moves: the same instant refill a real destroy gets.
    private func evictOrderedOut() {
        guard !SystemChecks.screenLocked() else { return }
        let sp = readSpaces()
        // Desktops showing right now, asked of the WindowServer rather than
        // the cache: this forgets windows that left the screen, and a swipe
        // the cache has not caught up with takes every window of the desktop
        // swiped away from off screen — which is not them closing.
        let live = SpaceControl.currentSpaceByDisplay()
        let visible = sp.displays.compactMap { d -> SpaceID? in
            guard let current = live[d], sp.active[current] != nil else { return nil }
            return current
        }
        let held = visible.flatMap { sp.layout(on: $0)?.windows ?? [] }
        guard !held.isEmpty else { return }
        let t = Trace.start("focus.visibility")
        let onScreen = WorldReader.onScreenWindowIDs()
        let gone = held.filter { !onScreen.contains($0) }
        t.end(detail: "\(held.count) window(s)")
        guard !gone.isEmpty else { return }
        for wid in gone { forgetWindow(wid) }
        let focusedSID = readSpaces().currentSpace
        for sid in visible {
            applySpaceLayout(sid, raiseFocus: sid == focusedSID)
        }
        bus.emit(stateChangedEvent())
    }

    /// Keyboard focus landed on `wid` — from an AX notification, or from an
    /// app coming forward.
    ///
    /// Both sources are needed and neither is enough. AX names the window but
    /// stays silent when the app merely activates; activation names the app
    /// but not the window. Everything downstream of "focus moved" is here, so
    /// the two paths cannot drift apart.
    /// After the focused tile closes, the keyboard stays on that desktop.
    ///
    /// macOS picks the next window to focus itself — usually the next app in
    /// its own order, which may be on the other display or behind a hidden
    /// app — and the keyboard jumps away from where the user is working.
    /// Shuttle keeps the view still for a moment after a close for the same
    /// reason. Here: for a short while, focus landing anywhere but this
    /// desktop is sent to the tile that took the closed one's space. A
    /// choice macOS makes on this desktop (another window of the same app)
    /// stands.
    private func guardFocusAfterClose(on sid: SpaceID) {
        guard case .tiling(let tree)? = readSpaces().layout(on: sid), let heir = tree.focus else { return }
        let now = ProcessInfo.processInfo.systemUptime
        closeGuardLock.withLock {
            closeGuard = (sid, heir, now, now + Self.closeGuardSeconds)
        }
        // An app with no other window leaves nothing focused at all, and no
        // focus event to hear: hand it over ourselves once macOS has had its
        // turn.
        syncQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            let focused = self.systemFocusLock.withLock { self.systemFocusLocked }
            let onDesktop = focused.map { tree.windows.contains($0) || self.readSpaces().layout(on: sid)?.windows.contains($0) == true } ?? false
            if !onDesktop { self.redirectFocusAfterClose(from: focused) }
        }
    }

    private static let closeGuardSeconds = 0.6
    private let closeGuardLock = NSLock()
    private var closeGuard: (sid: SpaceID, heir: WindowID, armed: Double, until: Double)?

    /// Focus moved somewhere off the desktop a window just closed on: send it
    /// to that desktop's heir instead. True when it did.
    @discardableResult
    private func redirectFocusAfterClose(from wid: WindowID?) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let g = closeGuardLock.withLock({ closeGuard }), now < g.until else { return false }
        // A click since the close is the user choosing where to go.
        let sinceClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        if sinceClick < now - g.armed {
            closeGuardLock.withLock { closeGuard = nil }
            return false
        }
        let sp = readSpaces()
        guard sp.visibleSpaces.contains(g.sid),
              case .tiling(let tree)? = sp.layout(on: g.sid), tree.windows.contains(g.heir),
              wid != g.heir, wid.map({ !tree.windows.contains($0) }) ?? true,
              let pid = pid(of: g.heir)
        else { return false }
        // Once: a second jump is the user, or an app that wants it.
        closeGuardLock.withLock { closeGuard = nil }
        fputs("weftd: a window closed — keeping focus on its desktop (\(g.heir)) rather than \(wid.map(String.init) ?? "nothing")\n", stderr)
        noteFocusedWindow(g.heir)
        raiseFronts([g.heir])
        applier.focusWindow(g.heir, pid: pid)
        return true
    }

    private func focusChanged(to wid: WindowID?) {
        if redirectFocusAfterClose(from: wid) { return }
        // A desktop switch nobody announced usually shows up as focus
        // landing on a window over there. No window list involved, and it
        // is what lets weft notice without polling.
        checkSpaceChanged()
        // Before the rest, and even when focus went to nothing:
        // closing a window moves focus, and for an app that keeps its
        // closed windows this is the only event there is.
        evictOrderedOut()
        guard let wid else { return }
        // weft put focus there itself, for an empty workspace. It is on no
        // display the user chose and holds nothing: recording it would move
        // "here" to whichever screen the sink happens to sit on.
        if isFocusSink(wid) { return }
        // Focus may have crossed to the other display; resolve that
        // before asking whether the window is in "the current" layout.
        noteFocusedWindow(wid)
        // Unknown window: a close whose destroyed notification we missed,
        // a creation the sweep hasn't seen, or simply an unmanaged/float
        // window. This used to run a full WindowServer sweep inline —
        // on the queue every keybind blocks on — which is where the focus
        // lag came from. Ask for a coalesced sweep and return now.
        //
        // "Unknown" means unknown to *any* space on screen, not to the
        // current one. Asking only the current space meant that with two
        // displays attached, every click on the other monitor was a
        // window weft had never heard of and cost a full WindowServer
        // sweep — on a two-display desktop that is most focus changes.
        let sp0 = readSpaces()
        guard let homeSID = sp0.visibleSpaces.first(where: {
            sp0.layout(on: $0)?.windows.contains(wid) == true
        }) else {
            // A float on a showing desktop: remember it as the one to come
            // back to.
            if sp0.workspace(holding: wid) != nil { updateSpaces { $0.noteFocus(wid) } }
            // A float, a rule's `manage = false`, a quirk, a panel: known
            // to the last sweep and deliberately in no layout. Another
            // sweep would reach the same verdict, and clicking back and
            // forth between a tile and a float cost two full WindowServer
            // sweeps plus a re-apply of every visible space per click.
            if core.sync(execute: { self.unmanaged.contains(wid) }) {
                // Say so anyway. This *is* a focus change — it is just a
                // focus change onto a window no layout owns. Returning in
                // silence left the menu bar, sketchybar and anything else
                // on the bus showing the tile the user focused before,
                // for as long as they worked in the float.
                bus.emit(DaemonEvent(kind: .windowFocused, window: wid))
                bus.emit(stateChangedEvent())
                return
            }
            scheduleSync()
            return
        }
        updateSpaces { sp in
            guard let layout = sp.layout(on: homeSID) else { return }
            let sid = homeSID
            sp.noteFocus(wid)
            switch layout {
            case .tiling(let t):
                guard t.windows.contains(wid) else { return }
                sp.setLayout(.tiling(t.focusing(wid)), on: sid)
            case .float(let f):
                guard f.windows.contains(wid) else { return }
                sp.setLayout(.float(f.focusing(wid)), on: sid)
            }
        }
        bus.emit(DaemonEvent(kind: .windowFocused, window: wid))
        bus.emit(stateChangedEvent())
    }

    private func handleObserverEvent(_ event: ObserverEvent) {
        switch event {
        case .windowCreated(let pid, let wid):
            bus.emit(DaemonEvent(kind: .windowCreated, window: wid, app: "pid=\(pid)"))
            if let wid {
                compareWithServer(wid)
                // Even when the server has named it already: that the app
                // names it now means its element is ready to be bound.
                awaitWindow(wid)
            } else if !serverTrust.trusted {
                // Unnamed. The server names every window, so with it there is
                // nothing to look for.
                scheduleSync()
            }
        case .windowDestroyed(let wid):
            awaitedWindows.removeValue(forKey: wid)
            // Reported twice, by the server and by the app: once is enough.
            if serverTrust.trusted, pid(of: wid) == nil { return }
            bus.emit(DaemonEvent(kind: .windowDestroyed, window: wid))
            let wasFocused = systemFocusLock.withLock { systemFocusLocked } == wid
            // Drop the window from every layout immediately so the survivors
            // expand on this frame instead of waiting for the sweep — the
            // "close doesn't expand" lag. The sweep then reconciles: destroy
            // notifications race the WindowServer list, so the dead wid can
            // still appear in CGWindowList for a moment.
            let was = showingDesktop(holding: wid, in: readSpaces())
            forgetWindow(wid)
            applyDesktops(showing: [], also: was)
            if wasFocused, let was { guardFocusAfterClose(on: was) }
            bus.emit(stateChangedEvent())
            scheduleSync(fast: !serverTrust.trusted)
        case .windowMoved(let wid), .windowResized(let wid):
            // Our own writes echo back as moved/resized notifications (classic
            // tiling-WM feedback loop, §11 risk 7). Drop them; a genuine user
            // drag settles first and THEN retiles once (trailing edge), so we
            // never fight the hand mid-drag.
            let actual = WorldReader.frame(of: wid)
            if let actual, applier.isEcho(wid: wid, frame: actual) {
                return
            }
            // One of weft's own mouse gestures is moving windows: it lays the
            // desktop out itself when the button comes up.
            // (The button check keeps a lost mouse-up from muting this for good.)
            if NSEvent.pressedMouseButtons != 0, draggedLock.withLock({ weftDragging }) { return }
            // A left button held down is a hand on the window: the user's
            // doing, always answered. Without it, the app moved its own
            // window (Shuttle's distinction).
            let byHand = (NSEvent.pressedMouseButtons & 1) != 0
            if byHand, let actual, followTitleDrag(wid, at: actual) { return }
            // The others, moving aside.
            if titleDrag != nil { return }
            scheduleDragSettleApply(wid, byHand: byHand)
        case .windowFocused(let wid):
            focusChanged(to: wid)
        case .appActivated(let pid):
            // Clicking another app's window is a focus change that AX never
            // reports: the app's own focused window did not change, only
            // which app is in front. Ask the app what it considers focused
            // and run the same path the AX notification takes.
            let front = FocusedWindow.of(pid: pid)
            if Trace.logging {
                let known = systemFocusLock.withLock { systemFocusLocked }
                if front != known {
                    fputs(
                        "weftd: pid \(pid) came forward on \(front.map(String.init) ?? "nothing")"
                            + " — AX had not said so (weft had \(known.map(String.init) ?? "nothing"))\n",
                        stderr
                    )
                }
            }
            focusChanged(to: front)
        case .appLaunched(let pid, let bundleID):
            bus.emit(DaemonEvent(kind: .appLaunched, app: "\(bundleID) pid=\(pid)"))
            awaitApp(pid)
            // Its first window will be announced; there is none to read yet.
            if !serverTrust.trusted { scheduleSync() }
        case .appTerminated(let pid, let bundleID):
            bus.emit(DaemonEvent(kind: .appTerminated, app: "\(bundleID) pid=\(pid)"))
            awaitedApps.removeValue(forKey: pid)
            applier.forgetApp(pid: pid)
            observers.forgetApp(pid: pid)
            WorldReader.forgetOwner(pid: pid)
            scheduleSync(fast: !serverTrust.trusted)  // same dead-wid-lingers race as windowDestroyed
        case .spaceChanged:
            // Closes the S0 cold-start gap: windows on a newly visited space
            // become AX-bindable here (apply-on-space_changed, §5.0). Runs
            // inline: the user is looking at the new space right now, so this
            // is the one event that must not wait out a debounce.
            handleSpaceChange()
            scheduleSpaceRechecks()
        case .missionControl(let open):
            let was = missionControlLock.withLock { () -> Bool in
                defer { missionControlOpenLocked = open }
                return missionControlOpenLocked
            }
            guard was != open else { return }
            fputs("weftd: Mission Control \(open ? "opened: tiling waits" : "closed: re-reading every desktop")\n", stderr)
            if !open { handleSpaceChange() }
        case .displayChanged:
            // One plug, unplug, wake or arrangement change is a storm of
            // callbacks, and displays can come back one at a time after sleep.
            // Act once the set has been quiet for half a second, so windows
            // move once rather than per callback.
            pendingDisplaySettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in self?.displaysSettled() }
            pendingDisplaySettle = settle
            syncQueue.asyncAfter(deadline: .now() + 0.5, execute: settle)
        }
    }

    // MARK: - WindowServer events

    /// How long a window has to stay off screen before its tile is given up.
    /// Some apps hide and show a window while rebuilding it, and a desktop
    /// switch reports its windows before the switch itself.
    private static let orderedOutSettle = 0.08

    /// What the WindowServer said, on `syncQueue`. Every branch ends in the
    /// path the Accessibility events take, sooner.
    private func handleServerEvent(_ event: ServerEvent) {
        switch event {
        case .joined(let wid, let desktop):
            if serverTrust.heard(wid, at: ProcessInfo.processInfo.systemUptime) {
                fputs("weftd: window events arrive from the WindowServer\n", stderr)
            }
            // One weft lays out on another desktop has moved there.
            let sp = readSpaces()
            if let home = sp.order.first(where: { sp.layout(on: $0)?.windows.contains(wid) == true }), home != desktop {
                scheduleSync()
            } else {
                newWindow(wid)
            }
        case .left(let wid, _):
            orderedOut.remove(wid)
            guard pid(of: wid) != nil else {
                awaitedWindows.removeValue(forKey: wid)
                return
            }
            guard WorldReader.frame(of: wid) != nil else {
                handleObserverEvent(.windowDestroyed(wid))
                return
            }
            // Still there: it moved to another desktop — a drag in Mission
            // Control, or weft's own move, which the sweep then agrees with.
            // On none yet, it is between two, on its way into or out of full
            // screen; a sweep now would forget its place, and `joined` follows.
            if !SpaceControl.spacesForWindow(wid).isEmpty { scheduleSync() }
        case .orderedIn(let wid):
            orderedOut.remove(wid)
            newWindow(wid)
        case .moved(let wid):
            // The app says so too, once it has accepted weft's request; a
            // drag begun before that would go unseen.
            guard titleDrag == nil, !draggedLock.withLock({ weftDragging }),
                  let frame = WorldReader.frame(of: wid), !applier.isEcho(wid: wid, frame: frame)
            else { return }
            _ = followTitleDrag(wid, at: frame)
        case .orderedOut(let wid):
            orderedOut.insert(wid)
            pendingOrderedOut?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.settleOrderedOut() }
            pendingOrderedOut = work
            syncQueue.asyncAfter(deadline: .now() + Self.orderedOutSettle, execute: work)
        }
    }

    /// Wait for a window to land, unless it already has or is being waited
    /// for. Cheap to be wrong about: the ladder looks before it sweeps.
    private func newWindow(_ wid: WindowID) {
        guard !missionControlOpen, awaitedWindows[wid] == nil,
              !core.sync(execute: { self.unmanaged.contains(wid) }),
              !readSpaces().workspaces.values.contains(where: { $0.layout.windows.contains(wid) })
        else { return }
        let look = WorldReader.look(at: wid)
        guard look == .window || look == .notYet else { return }
        // A window made hidden and shown later says only that it was shown.
        serverEvents.watch(also: wid)
        awaitWindow(wid)
    }

    /// Give up the tiles of windows that were closed but kept by their app
    /// (Ghostty, most Electron apps). Nothing else reports this; it used to be
    /// noticed at the next focus change.
    private func settleOrderedOut() {
        let candidates = orderedOut
        orderedOut.removeAll()
        guard !candidates.isEmpty, !missionControlOpen, !SystemChecks.screenLocked() else { return }
        let sp = readSpaces()
        let held = candidates.filter { wid in sp.workspaces.values.contains { $0.layout.windows.contains(wid) } }
        guard !held.isEmpty else { return }
        let gone = closedButKept(
            orderedOut: held, onScreen: WorldReader.onScreenWindowIDs(),
            showing: Set(SpaceControl.currentSpaceByDisplay().values), desktops: SpaceControl.spacesForWindow
        )
        for wid in gone.sorted() { handleObserverEvent(.windowDestroyed(wid)) }
    }

    /// Accessibility named a window. How long after the server did, for the
    /// trace — and if the server never does, a mark against relying on it.
    private func compareWithServer(_ wid: WindowID) {
        if let heard = serverTrust.heardAt(wid) {
            // Much later is the app naming an old window again, not this one.
            let lead = (ProcessInfo.processInfo.systemUptime - heard) * 1000
            if lead < 2_000 { Trace.record("server.lead", ms: lead) }
            return
        }
        // Known already (a window coming out of the Dock), or not one the
        // server would file on a desktop (a menu): no miss.
        guard serverTrust.trusted, pid(of: wid) == nil, WorldReader.look(at: wid) == .window else { return }
        syncQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.serverTrust.shouldHaveHeard(wid) else { return }
            fputs("weftd: the WindowServer stopped announcing windows — asking each app from here on\n", stderr)
        }
    }

    /// The displays changed and have stopped changing.
    ///
    /// Geometry first: a resolution change or an unplug leaves every layout
    /// sized to a screen that no longer exists. The sweep then numbers the
    /// desktops again: a display that went has its desktops' layouts stashed
    /// by place, and one that came back takes them back (`adoptDisplays`).
    ///
    /// Then once more, a beat later: a display that has just arrived gets its
    /// menu bar window and its desktops after CoreGraphics reports it, and a
    /// tiling area read before the bar is there runs under it.
    private func displaysSettled(lookAgain: Bool = true) {
        refreshScreens()
        bus.emit(DaemonEvent(kind: .displayChanged))
        syncFromSnapshot()
        let geometry = displaysWestToEast().enumerated().map { i, uuid -> String in
            let f = usableScreen(onDisplay: uuid)
            return "\(i + 1) \(Int(f.width))x\(Int(f.height))@\(Int(f.x)),\(Int(f.y))"
        }.joined(separator: " ")
        fputs("weftd: displays changed\(lookAgain ? "" : " (second look)"): \(geometry)\n", stderr)
        guard lookAgain else { return }
        let again = DispatchWorkItem { [weak self] in self?.displaysSettled(lookAgain: false) }
        pendingDisplaySettle = again
        syncQueue.asyncAfter(deadline: .now() + 1.5, execute: again)
    }

    // MARK: - Socket handling

    func handle(line: String, conn: IPCConnection) {
        let text: String
        if let data = line.data(using: .utf8),
           let req = try? JSONDecoder().decode(IPCRequest.self, from: data)
        {
            text = req.command
        } else {
            text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Streaming verb: hold the connection open, push bus events.
        if text == "subscribe" || text.hasPrefix("subscribe ") {
            guard subscribeFilters(text) != nil else {
                send(conn, IPCResponse(ok: false, error: "usage: subscribe [--all | kinds...]"))
                conn.close()
                return
            }
            conn.detach()
            hub.add(conn)
            fputs("weftd: subscriber added (\(hub.count))\n", stderr)
            bus.emit(stateChangedEvent())  // instant proof the stream is live
            return
        }

        send(conn, handleCommand(text))
    }

    private func send(_ conn: IPCConnection, _ response: IPCResponse) {
        if let data = try? JSONEncoder().encode(response),
           let str = String(data: data, encoding: .utf8)
        {
            conn.send(str)
        } else {
            conn.send(#"{"ok":false,"error":"encode failed"}"#)
        }
    }

    /// Validates `subscribe` filter args. M2 streams everything (filters land
    /// with the sketchybar bridge in M6.5); unknown kinds are rejected early.
    private func subscribeFilters(_ text: String) -> [String]? {
        let parts = text.split(separator: " ").map(String.init)
        guard parts.first == "subscribe" else { return nil }
        // Every event kind there is, not a hand-kept copy of the list: that
        // copy missed `configReloaded`, so WeftBar's own subscription was
        // refused, it reconnected every half second for ever, and the menu
        // bar only caught up on the next poll or space notification — one
        // desktop behind after a switch.
        let filters = Array(parts.dropFirst())
        if filters.isEmpty || filters == ["--all"] { return [] }
        guard filters.allSatisfy({ DaemonEvent.Kind(rawValue: $0) != nil }) else { return nil }
        return filters
    }

    /// The window a command means when it says "the focused window".
    ///
    /// Not the layout's focus, which is where every one of these verbs used to
    /// start. `SpaceLayout.focus` can only ever name a window that layout
    /// holds, so the moment the user clicks into a float it goes on naming the
    /// *tile* they were in before — and `float toggle`, `space move-window`
    /// and `move display` then quietly operated on that tile. From the user's
    /// side the float could not be acted on at all: the one verb that would
    /// have tiled it again did something else, to a window somewhere else, and
    /// reported success.
    ///
    /// So the system's focus comes first, and the layout's is the fallback.
    /// `systemFocusLocked` is what the observers recorded and costs nothing;
    /// the AX read behind `FocusedWindow.current` covers an event weft missed
    /// and is only ever reached here, never on the tiling path. Both are
    /// checked against the WindowServer before they are believed, so a window
    /// that has since closed or moved off screen cannot be acted on.
    private func activeWindowID() -> WindowID? {
        let visible = Set(readSpaces().visibleSpaces)
        func showing(_ wid: WindowID) -> Bool {
            !Set(SpaceControl.spacesForWindow(wid)).isDisjoint(with: visible)
        }
        if let sys = systemFocusLock.withLock({ systemFocusLocked }), showing(sys) { return sys }
        if let sys = FocusedWindow.current(), !isFocusSink(sys), showing(sys) { return sys }
        return currentLayout().focus
    }

    private func handleFloat(_ mode: StickyMode) -> IPCResponse {
        guard let wid = activeWindowID() else {
            return IPCResponse(ok: false, error: "no focused window to float")
        }
        // `manualFloat`, `unmanaged` and `floatFrames` are core-owned state and
        // this runs on `incoming`, so every read and write of them below goes
        // through core. The screen work cannot: `applySpaceLayout`,
        // `applyFrames`, `raiseFronts` and `focusAndWarp` all assert they are
        // off core. Hence the shape — decide and mutate inside one `core.sync`,
        // then do the screen work after it, outside.
        //
        // Floating by hand is not the only way a window ends up outside every
        // layout. weft floats one itself when its AX verdict says "not a real
        // window" or when two frame writes in a row were refused — and both
        // of those are heuristics taken once, often while the app was still
        // starting up. A window floated that way answered `float toggle` by
        // *floating it again*: added to `manualFloat`, centred at 70%, still
        // not tiled, and reporting success. There was no verb that put it
        // back. The question `float toggle` asks is "is this window in a
        // layout right now", not "did the user put it here".
        let isFloating = core.sync {
            self.manualFloat.contains(wid) || self.padName(of: wid) != nil || self.floatedByVerdict(wid)
        }
        switch mode {
        case .on where isFloating:
            return IPCResponse(ok: true, output: "window \(wid) already floating")
        case .off where !isFloating:
            return IPCResponse(ok: true, output: "window \(wid) already tiled")
        default:
            break
        }
        // The space this window is on, not the space weft thinks the user is
        // on. Floating a window on the second monitor took the *other*
        // display's layout apart instead — the removal was a no-op there, and
        // the window was then centred on a screen it was not on, so it jumped
        // monitors on its way to floating.
        let sp0 = readSpaces()
        let holder = sp0.workspace(holding: wid)
        let home = holder.flatMap { sp0.desktop(of: $0) }
            ?? SpaceControl.spacesForWindow(wid).first(where: { sp0.active[$0] != nil })
            ?? currentSID()
        if isFloating {
            // Snapshot where the user had it before the layout reclaims it,
            // so floating it again lands back in the same place. The AX read
            // stays off core — only the store goes on it.
            let live = WorldReader.frame(of: wid)
            core.sync {
                if let live { self.floatFrames[wid] = live }
                self.manualFloat.remove(wid)
                self.unmanaged.remove(wid)
                if let name = self.padName(of: wid) { self.pads.removeValue(forKey: name) }
                // The user has overruled the heuristic for this window. Say so
                // in the state the next sweep reads, or the sweep re-applies
                // the same verdict and the window floats straight back out —
                // which is `float toggle` doing nothing, slowly.
                self.strikes.removeValue(forKey: wid)
                self.unbindableSince.removeValue(forKey: wid)
                self.negativeVerdict.removeValue(forKey: wid)
                if self.standardWindow[wid] == false { self.standardWindow[wid] = true }
                // Back into the layout of the workspace it floated in — which
                // is not the one showing when it floated in a hidden one.
                self.updateSpaces { sp in
                    if let id = holder ?? home.flatMap({ sp.active[$0] }) {
                        sp.file(wid, in: id, laidOut: true)
                    }
                }
            }
            if let sid = home { applySpaceLayout(sid) }
            bus.emit(stateChangedEvent())
            scheduleLayoutSave()
            return IPCResponse(ok: true, output: "window \(wid) tiled")
        } else {
            let uScreen = usableScreen(for: home)
            // Where the user last left this window floating, if they ever
            // did. Floating a window, moving it, tiling it and floating it
            // again used to snap it back to the centre every time — the
            // second float threw away the whole arrangement the first one
            // was for. Fall back to a centred 70% only the first time.
            let target: Frame = core.sync {
                self.manualFloat.insert(wid)
                self.unmanaged.insert(wid)
                // Out of the layout, not out of the workspace: it hides and
                // shows with the windows it floated among.
                self.updateSpaces { sp in
                    if let id = holder ?? home.flatMap({ sp.active[$0] }) {
                        // Tiled again, it opens beside the focused window; undo
                        // puts it back in the slot it left.
                        if let home, case .tiling(let tree)? = sp.workspaces[id]?.layout {
                            self.noteEdit(on: home, from: tree, to: tree.removing(wid))
                        }
                        sp.file(wid, in: id, laidOut: false)
                    }
                }
                return self.floatFrames[wid].flatMap { remembered -> Frame? in
                    // Ignore geometry from a screen this window is no longer on.
                    let cx = remembered.x + remembered.width / 2
                    let cy = remembered.y + remembered.height / 2
                    return uScreen.contains(x: cx, y: cy) ? remembered : nil
                } ?? Frame(
                    x: uScreen.x + uScreen.width * 0.15,
                    y: uScreen.y + uScreen.height * 0.15,
                    width: uScreen.width * 0.70,
                    height: uScreen.height * 0.70
                )
            }
            if let sid = home { applySpaceLayout(sid) }
            applyFrames([wid: target])
            raiseFronts([wid])
            if let pid = pid(of: wid) {
                focusAndWarp(window: wid, pid: pid)
            }
            bus.emit(stateChangedEvent())
            scheduleLayoutSave()
            return IPCResponse(ok: true, output: "window \(wid) floating")
        }
    }

    /// Focus one window by id, from anywhere.
    ///
    /// The reducer's `setFocus` only ever looked inside the *current* space's
    /// layout and did nothing otherwise, which is most of what the window
    /// switcher lists: picking a window on another desktop silently did
    /// nothing at all. Switch to its space first, then focus it — and handle
    /// floats and unmanaged windows, which are in no layout to be found in.
    private func handleFocusWindow(_ wid: WindowID) -> IPCResponse {
        let sp = readSpaces()
        // Which space holds it: layouts first (cheap), then the WindowServer
        // for windows weft does not manage.
        let targetWs = sp.workspace(holding: wid).flatMap { sp.workspaces[$0] }
        var home: SpaceID? = targetWs?.desktop
        if home == nil {
            home = WorldReader.snapshot().windows
                .first { $0.id == wid }?.spaces.first
        }
        guard let sid = home else {
            return IPCResponse(ok: false, error: "no such window \(wid)")
        }
        if let targetWs {
            if !sp.currentByDisplay.values.contains(sid) {
                if let failure = showWorkspace(targetWs.id, focusWindow: wid) { return failure }
            }
        } else {
            if !sp.currentByDisplay.values.contains(sid) {
                let label = sp.workspace(on: sid)?.label ?? "\(sid)"
                let switched = handleSpace(.focus(label))
                guard switched.ok else { return switched }
            }
        }
        guard let pid = pid(of: wid) else {
            return IPCResponse(ok: false, error: "window \(wid) has no process")
        }
        updateSpaces { s in
            guard let layout = s.layout(on: sid) else { return }
            switch layout {
            case .tiling(let t) where t.windows.contains(wid):
                s.setLayout(.tiling(t.focusing(wid)), on: sid)
            case .float(let f) where f.windows.contains(wid):
                s.setLayout(.float(f.focusing(wid)), on: sid)
            default:
                break
            }
        }
        applySpaceLayout(sid)
        raiseFronts([wid])
        focusAndWarp(window: wid, pid: pid)
        bus.emit(stateChangedEvent())
        return IPCResponse(ok: true, output: "focused \(wid)")
    }

    private func handleCommand(_ text: String) -> IPCResponse {
        // Socket and keybind handlers always run off-core (bg threads and the
        // incoming queue); the core.sync below would trap on-core. Fail fast
        // if that invariant ever breaks instead of deadlocking.
        dispatchPrecondition(condition: .notOnQueue(core))
        // A command is the user saying where focus goes; a close's guard
        // (`guardFocusAfterClose`) must not undo it. Queries are not.
        if !text.hasPrefix("query") { closeGuardLock.withLock { closeGuard = nil } }
        switch text {
        case "sync":
            syncFromSnapshot()
            return IPCResponse(ok: true, output: describe())
        case "retile":
            // Explicit user request: forgive quirked windows and let them back
            // into the layout. Without this, `retile` was powerless against
            // exactly the situation the user reaches for it in.
            forgiveQuirks()
            syncFromSnapshot()
            if let sid = currentSID() {
                applySpaceLayout(sid)
            }
            bus.emit(stateChangedEvent())
            return IPCResponse(ok: true, output: describe())
        case "rescue":
            // Crash debris sweep (§11 risk 3): unpark stranded windows.
            let report = rescue()
            fputs("weftd: \(report)\n", stderr)
            return IPCResponse(ok: true, output: report)
        case "trace reset":
            // `weftctl bench` calls this first, so its numbers describe the
            // run and not the last hour of desktop use.
            Trace.reset()
            return IPCResponse(ok: true, output: "trace reset")
        case "request-accessibility":
            // Setup's Accessibility step, and the only place weftd asks for
            // it. Asking with the prompt is what puts weftd in the list — an
            // unbundled binary gets there no other way — so it has to happen
            // at least once, right after the user clicked the step that says
            // so, never at startup.
            //
            // But only once. macOS's dialog and the Settings pane say the same
            // thing, and opening both put a modal on top of the switch it was
            // telling the user to find. After the first ask the row exists for
            // good, so every later visit checks without prompting and the pane
            // is all the user sees. The reply says which happened; WeftBar
            // opens the pane only when no dialog is on screen.
            let firstAsk = !hasAsked("accessibility")
            if firstAsk { markAsked("accessibility") }
            let trusted = AXIsProcessTrustedWithOptions(
                ["AXTrustedCheckOptionPrompt": firstAsk] as CFDictionary
            )
            if trusted { return IPCResponse(ok: true, output: "granted") }
            return IPCResponse(ok: true, output: firstAsk ? "prompted" : "requested")
        case "request-screen-recording":
            // The same shape as Accessibility, for the same reason.
            // `CGRequestScreenCaptureAccess` is what puts weftd in the list —
            // it does work for an unbundled binary, the row just does not
            // exist until something asks — and it also raises macOS's dialog.
            // Calling it on every visit put that dialog on top of the pane
            // every time, saying what the pane was already showing.
            //
            // Asked once, which is all the registration needs. After that the
            // preflight answers without a dialog and the pane is all the user
            // sees. The reply tells WeftBar which happened.
            if hasAsked("screen-recording") {
                return IPCResponse(
                    ok: true, output: CGPreflightScreenCaptureAccess() ? "granted" : "requested"
                )
            }
            markAsked("screen-recording")
            if CGPreflightScreenCaptureAccess() {
                return IPCResponse(ok: true, output: "granted")
            }
            _ = CGRequestScreenCaptureAccess()
            return IPCResponse(ok: true, output: "prompted")
        case "request-input-access":
            // Ask TCC to list weftd under Input Monitoring, on demand.
            //
            // weftd used to do this by itself the moment its event tap failed,
            // which is during startup — so the system's own modal landed on
            // top of the Setup window that exists to walk the user through
            // exactly this permission, from a process they cannot see. Two
            // dialogs asking for one thing, one of them unexplained. Setup now
            // asks for it when the user is looking at the Input Monitoring
            // step, and weftd only falls back to asking on its own when no
            // Setup window is running to do it (see `requestInputAccess`).
            requestInputAccess(reason: "Setup asked")
            return IPCResponse(ok: true, output: "requested Input Monitoring")
        default:
            break
        }

        if text.hasPrefix("query") {
            return handleQuery(text)
        }

        let command: Command
        do {
            command = try Command.parse(text)
        } catch {
            return IPCResponse(ok: false, error: "parse: \(error)")
        }
        if case .query = command {
            return handleQuery(text)
        }
        return dispatch(command)
    }

    /// Everything past parsing. Split out so the mouse paths — which know
    /// exactly what they mean — can call it without building a string and
    /// parsing it back. A drag emits one of these per mouse event, and
    /// `resize right 3.0` → tokenize → parse → enum was pure overhead on the
    /// one path where it happened a hundred times a second.
    private func dispatch(_ command: Command) -> IPCResponse {
        dispatchPrecondition(condition: .notOnQueue(core))
        let tDispatch = Trace.start("cmd.dispatch")
        defer { tDispatch.end(detail: String(describing: command).prefix(40).description) }
        if case .space(let sub) = command {
            return handleSpace(sub)
        }
        if case .focusDisplay(let target) = command {
            return handleFocusDisplay(target)
        }
        if case .spread(let dryRun) = command {
            return spread(rules: true, dryRun: dryRun)
        }
        if case .refresh(let reset) = command {
            return refresh(reset: reset)
        }
        if command == .undo || command == .redo {
            return stepHistory(command)
        }
        if case .moveWindowToDisplay(let target, let follow) = command {
            return handleMoveWindowToDisplay(target, follow: follow)
        }
        if case .appToggle(let bundleID) = command {
            return handleAppToggle(bundleID)
        }
        if case .switcher(let step, let scope) = command {
            let (entries, current) = switcherWindows(scope: scope, includeAway: false)
            guard let next = SwitcherModel(entries: entries, current: current, step: step).selected, next.id != current else {
                return IPCResponse(ok: false, error: "no other window to switch to")
            }
            return switchTo(next.id)
        }
        if case .scratchpad(let sub) = command {
            switch sub {
            case .toggle(let name): return togglePad(name)
            case .assign(let name): return assignPad(name)
            }
        }
        if case .exec(let shell) = command {
            // The state the command runs against is the state it was bound to
            // react to, so a bind can be `exec notify-send "$WEFT_SPACE_LABEL"`
            // with nothing to query. Same variables the sketchybar bridge
            // publishes, from the same place.
            guard Exec.run(shell, env: currentStateSummary().environment) else {
                return IPCResponse(
                    ok: false,
                    error: "exec refused: \(Exec.maxConcurrent) commands are already running")
            }
            return IPCResponse(ok: true, output: "exec \(shell)")
        }
        if case .float(let mode) = command {
            return handleFloat(mode)
        }
        if case .setFocus(let wid) = command {
            return handleFocusWindow(wid)
        }
        if case .focus(let dir) = command, let target = focusAcrossFloats(dir) {
            return handleFocusWindow(target)
        }

        let outcome = reduceOnCore(command)
        let frames = outcome.frames
        // Fire and forget: the keybind is done as soon as the writes are
        // queued. Z-order and focus follow on the same per-pid queues, so
        // they still land after the frames for each window.
        applyFrames(frames)
        raiseFronts(outcome.raises)
        if let focus = outcome.focus, let pid = pid(of: focus) {
            focusAndWarp(window: focus, pid: pid, target: frames[focus])
        }
        // The borders moved with the windows. A stale grab zone is a click
        // swallowed where there is nothing to drag.
        if !frames.isEmpty {
            refreshDividerZones()
            // The tree changed shape; a restart should find it this way.
            scheduleLayoutSave()
        }
        bus.emit(stateChangedEvent())
        return IPCResponse(ok: true, output: "\(describe()) dispatched=\(frames.count)")
    }

    /// Where `focus <dir>` goes on a tiling workspace that has a float
    /// showing, or when the float is what has focus. Nil leaves the command to
    /// the tree walk, which is all a workspace without floats needs and the
    /// only thing that cycles a stack — so a tile whose stack can cycle that
    /// way says so, and keeps cycling rather than stepping into a float.
    private func focusAcrossFloats(_ dir: Direction) -> WindowID? {
        let sp = readSpaces()
        guard let sid = sp.currentSpace, let ws = sp.workspace(on: sid),
              case .tiling(let tree) = ws.layout
        else { return nil }
        let display = displayFrame(sp.displayBySpace[sid])
        let onScreen = WorldReader.onScreenWindowIDs()
        var floats: [WindowID: Frame] = [:]
        for wid in ws.loose.subtracting(tree.windows) where onScreen.contains(wid) {
            if let f = WorldReader.frame(of: wid), f.intersects(display) { floats[wid] = f }
        }
        let system = systemFocusLock.withLock { systemFocusLocked }
        let focused: WindowID? = system.flatMap { floats[$0] != nil ? $0 : nil } ?? tree.focus
        guard let focused, !floats.isEmpty else { return nil }
        let hidden = hiddenStackMembers(in: tree)
        let tiles = layout(tree, in: usableScreen(for: sid), config: tilingConfig())
            .filter { !hidden.contains($0.key) }
        let cycles = tree.cyclingStack(by: (dir == .east || dir == .south) ? 1 : -1) != tree
        return Reducer.focusTarget(from: focused, tiles: tiles, floats: floats, towards: dir, stackCycles: cycles)
    }

    /// What reducing one command produced, before anything is written.
    private struct ReduceOutcome {
        var frames: [WindowID: Frame] = [:]
        var focus: WindowID?
        var raises: [WindowID] = []
    }

    /// Reduce one command against the current space and commit the new layout
    /// state. Writes nothing to the screen — the caller decides whether the
    /// frames go out immediately (a keybind) or through the drag coalescer.
    private func reduceOnCore(_ command: Command, run: LayoutHistory.Run? = nil) -> ReduceOutcome {
        dispatchPrecondition(condition: .notOnQueue(core))
        let mutations: [Mutation] = core.sync {
            let sid = self.spaces.currentSpace
            let tile = self.tilingConfig()
            let uScreen = self.usableScreen(for: sid)
            switch sid.flatMap({ self.spaces.layout(on: $0) }) ?? .tiling(Tree()) {
            case .tiling(let tree):
                let cur = State(tree: tree, screen: uScreen, config: tile)
                let (n, m) = Reducer.reduce(cur, command)
                if let sid {
                    self.spaces.setLayout(.tiling(n.tree), on: sid)
                    // A resize key held down, or pressed a few times on the
                    // way to the right size, is one step.
                    var run = run
                    if run == nil, case .resize = command {
                        run = LayoutHistory.Run(id: "resize \(tree.focus ?? 0)", gap: 1)
                    }
                    self.noteEdit(on: sid, from: tree, to: n.tree, run: run)
                }
                return m
            case .float(let fl):
                // Live SLS frames, not `remembered`: the user has been moving
                // these windows by hand, so remembered geometry is stale by
                // definition and directional focus would score against it.
                let live = self.liveFrames(of: fl.windows)
                let (n, m) = Reducer.reduceFloat(fl, command: command, frames: live)
                if let sid { self.spaces.setLayout(.float(n), on: sid) }
                return m
            }
        }
        var out = ReduceOutcome()
        for m in mutations {
            switch m {
            case .setFrame(let id, let f): out.frames[id] = f
            case .focusWindow(let id): out.focus = id
            case .raise(let id): out.raises.append(id)
            }
        }
        return out
    }

    /// One step of a modifier-drag resize on a tiled window.
    ///
    /// The same reduction a `resize` keybind performs, minus everything that
    /// only makes sense once: the frames go through the drag coalescer rather
    /// than straight out, and the state-changed event and the divider-zone
    /// rebuild wait for the button to come up. Running the full command path
    /// per mouse event meant a core round trip, an uncoalesced AX write, a
    /// zone rebuild and a bus event — which forks sketchybar — a hundred
    /// times a second, and the drag fell behind the cursor and stayed behind.
    private func dragResize(_ dir: ResizeDirection, by amount: Double, run: LayoutHistory.Run) {
        let outcome = reduceOnCore(.resize(dir, amount), run: run)
        guard !outcome.frames.isEmpty else { return }
        applyFramesCoalesced(outcome.frames)
    }

    // MARK: - Window switcher

    /// Reading the windows for the switcher, apart from the command queue: a
    /// slow command must not hold up the keys of an open panel. Serial, so a
    /// step never overtakes the press that opened it.
    private let switcherQueue = DispatchQueue(label: "weft.switcher", qos: .userInteractive)

    /// Hand the switcher's keys to whoever draws it, on `switcherQueue`.
    func setSwitcherHandler(_ handler: (@Sendable (SwitcherUpdate) -> Void)?) {
        guard let handler else { input.onSwitcher = nil; return }
        input.onSwitcher = { [weak self] key in
            guard let self else { return }
            switcherQueue.async { [weak self] in
                guard let self else { return }
                guard case .begin(let step, let scope) = key else { return handler(.key(key)) }
                let t = Trace.start("switcher.open")
                let (entries, current) = switcherWindows(scope: scope, includeAway: false)
                t.end(detail: "\(entries.count) window(s)")
                handler(.begin(SwitcherModel(entries: entries, current: current, step: step)))
            }
        }
    }

    func releaseSwitcherKeys() { input.releaseSwitcher() }

    /// The windows a switcher lists, most recently used first, and the one
    /// with focus. `includeAway` adds the ones in the Dock and of hidden apps,
    /// which costs a question to an app each; the held switcher goes without.
    /// Never on core.
    func switcherWindows(scope: SwitcherScope, includeAway: Bool) -> (entries: [SwitcherEntry], current: WindowID?) {
        let sp = readSpaces()
        let here = sp.currentSpace
        let showing = Set(sp.visibleSpaces)
        let (panels, padsAway) = core.sync {
            (Set(self.standardWindow.filter { !$0.value }.map(\.key)), Set(self.pads.values.filter(\.away).map(\.wid)))
        }
        var hiddenApps: [Int32: Bool] = [:]
        func isHidden(_ pid: Int32) -> Bool {
            if let known = hiddenApps[pid] { return known }
            let hidden = NSRunningApplication(processIdentifier: pid)?.isHidden == true
            hiddenApps[pid] = hidden
            return hidden
        }
        var found: [WindowID: SwitcherEntry] = [:]
        for w in WorldReader.snapshot().windows where !panels.contains(w.id) && !w.app.isEmpty {
            if scope == .desktop, let here, !w.spaces.contains(here) { continue }
            var place = SwitcherEntry.Place.open
            if isHidden(w.pid) {
                place = .hidden
            } else if w.onScreen != true, !showing.isDisjoint(with: w.spaces) {
                // On a desktop that shows, and not on screen: in the Dock, or
                // closed and only kept by its app, which is no window to go to.
                guard includeAway, applier.isMinimized(w.id, pid: w.pid) else { continue }
                place = .minimized
            } else if padsAway.contains(w.id) {
                place = .minimized
            }
            if place != .open, !includeAway { continue }
            let label = w.spaces.first.flatMap { sp.workspace(on: $0)?.label } ?? ""
            found[w.id] = SwitcherEntry(
                id: w.id, pid: w.pid, app: w.app, title: w.title, desktop: label, place: place,
                aspect: w.frame.height > 0 ? w.frame.width / w.frame.height : 1.6
            )
        }
        // Windows not used since weft started follow in desktop order.
        let inOrder = sp.order.flatMap { sp.workspace(on: $0)?.members ?? [] }.filter { found[$0] != nil }
        let placed = Set(inOrder)
        let all = inOrder + found.keys.filter { !placed.contains($0) }.sorted()
        let (sorted, focus) = systemFocusLock.withLock { (focusHistory.sorted(all), systemFocusLocked) }
        return (sorted.compactMap { found[$0] }, focus.flatMap { found[$0] != nil ? $0 : nil })
    }

    /// Go to a window wherever it is: another desktop, the Dock, a hidden app,
    /// a scratchpad put away.
    private func switchTo(_ wid: WindowID) -> IPCResponse {
        let away: String? = core.sync {
            self.padName(of: wid).flatMap { self.pads[$0]?.away == true ? $0 : nil }
        }
        if let away { return summonPad(away) }
        if let pid = pid(of: wid) {
            if let app = NSRunningApplication(processIdentifier: pid), app.isHidden { app.unhide() }
            if !WorldReader.onScreenWindowIDs().contains(wid), applier.isMinimized(wid, pid: pid) {
                applier.setMinimized(wid, pid: pid, false)
            }
        }
        return handleFocusWindow(wid)
    }

    func postSwitch(to wid: WindowID) {
        incoming.async { [weak self] in
            guard let self else { return }
            let r = switchTo(wid)
            if !r.ok { fputs("weftd: switcher: \(r.error ?? "?")\n", stderr) }
        }
    }

    // MARK: - Scratchpads

    /// The window a scratchpad holds.
    private struct Pad: Codable {
        var wid: WindowID
        var pid: Int32
        /// Put away by weft: its app hidden, or itself in the Dock.
        var away = false
    }

    /// Core-owned, like `spaces`, with everything below it.
    private var pads: [String: Pad] = [:]
    /// Where each was when last put away.
    private var padPlaces: [String: ScratchpadPlace] = [:]
    /// What had focus when each was brought, to give it back to.
    private var padReturn: [String: WindowID] = [:]
    /// The scratchpad whose window has been launched and not seen yet.
    private var padWanted: (name: String, until: Double)?
    private static let padLaunchPatience = 30.0

    /// On core.
    private func padName(of wid: WindowID) -> String? {
        pads.first { $0.value.wid == wid }?.key
    }

    /// Whether a window new to every layout is a scratchpad's: the one just
    /// launched, or one a declaration names by title. On core, in the sweep.
    private func claimForPad(
        _ w: WindowInfo, bundle: String?, declared: [ScratchpadDecl]
    ) -> (name: String, wanted: Bool)? {
        if let wanted = padWanted {
            if ProcessInfo.processInfo.systemUptime > wanted.until {
                padWanted = nil
            } else if ScratchpadDecl.named(wanted.name, in: declared).matches(app: w.app, bundleID: bundle, title: w.title) {
                padWanted = nil
                return (wanted.name, true)
            }
        }
        return declared.first {
            $0.claimsNewWindows && pads[$0.name] == nil && $0.matches(app: w.app, bundleID: bundle, title: w.title)
        }.map { ($0.name, false) }
    }

    /// The scratchpad's window, while it exists.
    private func livePad(_ name: String) -> Pad? {
        guard let pad = core.sync(execute: { self.pads[name] }) else { return nil }
        if WorldReader.frame(of: pad.wid) != nil, NSRunningApplication(processIdentifier: pad.pid) != nil { return pad }
        core.sync { _ = self.pads.removeValue(forKey: name) }
        return nil
    }

    private func togglePad(_ name: String) -> IPCResponse {
        let sp = refreshCurrentDesktops()
        guard let sid = sp.currentSpace, sp.active[sid] != nil else {
            return pausedError(sp, focusedDisplayUUID(sp) ?? "")
        }
        let decl = ScratchpadDecl.named(name, in: currentConfig().scratchpads)
        let focus = systemFocusLock.withLock { systemFocusLocked }
        let onScreen = WorldReader.onScreenWindowIDs()
        var pad = livePad(name)
        var adopted = false
        if pad == nil, let found = windowForPad(decl, focus: focus, onScreen: onScreen) {
            adoptPad(name, found)
            pad = found
            adopted = true
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let step = scratchpadStep(
            exists: pad != nil, adopted: adopted,
            here: pad.map { onScreen.contains($0.wid) && SpaceControl.spacesForWindow($0.wid).contains(sid) } ?? false,
            focused: pad.map { $0.wid == focus && $0.pid == front } ?? false,
            canLaunch: decl.canLaunch
        )
        switch step {
        case .hide:
            return putPadAway(name)
        case .focus:
            if let pad { focusAndWarp(window: pad.wid, pid: pad.pid) }
            return IPCResponse(ok: true, output: "focused scratchpad \(name)")
        case .summon:
            return summonPad(name)
        case .launch:
            return launchPad(decl)
        case .nothing:
            return IPCResponse(
                ok: false,
                error: "scratchpad \(name) has no window. Focus one and run `scratchpad assign \(name)`"
            )
        }
    }

    /// An open window that can be this scratchpad: the focused one, else one
    /// on screen, else any.
    private func windowForPad(_ decl: ScratchpadDecl, focus: WindowID?, onScreen: Set<WindowID>) -> Pad? {
        guard decl.match != Rule() else { return nil }
        let (taken, panels) = core.sync {
            (Set(self.pads.values.map(\.wid)), Set(self.standardWindow.filter { !$0.value }.map(\.key)))
        }
        let rank = { (wid: WindowID) in wid == focus ? 0 : onScreen.contains(wid) ? 1 : 2 }
        return WorldReader.snapshot().windows
            .filter {
                !taken.contains($0.id) && !panels.contains($0.id)
                    && decl.matches(app: $0.app, bundleID: bundleID(for: $0.pid), title: $0.title)
            }
            .min { rank($0.id) == rank($1.id) ? $0.id < $1.id : rank($0.id) < rank($1.id) }
            .map { Pad(wid: $0.id, pid: $0.pid) }
    }

    /// Make a window the scratchpad's: out of its layout, whose other windows
    /// take its room.
    private func adoptPad(_ name: String, _ pad: Pad) {
        let home: SpaceID? = core.sync {
            self.pads[name] = pad
            self.manualFloat.remove(pad.wid)
            self.unmanaged.insert(pad.wid)
            guard let id = self.spaces.workspace(holding: pad.wid), let sid = self.spaces.desktop(of: id) else { return nil }
            if case .tiling(let tree)? = self.spaces.workspaces[id]?.layout, tree.windows.contains(pad.wid) {
                self.noteEdit(on: sid, from: tree, to: tree.removing(pad.wid))
            }
            self.spaces.file(pad.wid, in: id, laidOut: false)
            return sid
        }
        if let home, readSpaces().visibleSpaces.contains(home) { applySpaceLayout(home) }
    }

    private func launchPad(_ decl: ScratchpadDecl) -> IPCResponse {
        core.sync { self.padWanted = (decl.name, ProcessInfo.processInfo.systemUptime + Self.padLaunchPatience) }
        if let launch = decl.launch {
            guard Exec.run(launch, env: currentStateSummary().environment) else {
                return IPCResponse(ok: false, error: "exec refused: \(Exec.maxConcurrent) commands are already running")
            }
        } else if let id = decl.match.bundleID {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                core.sync { self.padWanted = nil }
                return IPCResponse(ok: false, error: "no application with bundle id \(id)")
            }
            // Also how a running app with no window is asked for one.
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        return IPCResponse(ok: true, output: "opening scratchpad \(decl.name)")
    }

    /// Bring a scratchpad's window to the desktop in use: moved and sized
    /// while still out of sight, then shown and focused.
    private func summonPad(_ name: String) -> IPCResponse {
        let sp = readSpaces()
        guard let pad = livePad(name), let sid = sp.currentSpace, let id = sp.active[sid] else {
            return IPCResponse(ok: false, error: "scratchpad \(name) has nowhere to show")
        }
        let (wid, pid) = (pad.wid, pad.pid)
        if let before = systemFocusLock.withLock({ systemFocusLocked }), before != wid {
            core.sync { self.padReturn[name] = before }
        }
        let decl = ScratchpadDecl.named(name, in: currentConfig().scratchpads)
        let remembered: ScratchpadPlace? = core.sync {
            self.pads[name]?.away = false
            self.unmanaged.insert(wid)
            self.pids[wid] = pid
            return self.padPlaces[name]
        }
        if SpaceControl.spacesForWindow(wid) != [sid] {
            visibility.lock()
            let failure = moveWindows([wid], to: sid)
            visibility.unlock()
            if let failure { return failure }
        } else {
            updateSpaces { $0.file(wid, in: id, laidOut: false) }
        }
        let area = usableScreen(for: sid)
        let target = (remembered ?? ScratchpadPlace(width: decl.width, height: decl.height)).frame(in: area)
        applier.placeSynchronously(wid, pid: pid, at: target)
        let wasMinimized = applier.isMinimized(wid, pid: pid)
        if wasMinimized { applier.setMinimized(wid, pid: pid, false) }
        if let app = NSRunningApplication(processIdentifier: pid), app.isHidden { app.unhide() }
        // A window that will not take the size keeps its own, in the middle;
        // and one coming out of the Dock may come back where it went in.
        var settled = target
        if let got = applier.appFrame(wid, pid: pid) {
            if remembered == nil, abs(got.width - target.width) > 8 || abs(got.height - target.height) > 8 {
                settled = ScratchpadPlace(width: got.width / area.width, height: got.height / area.height).frame(in: area)
            }
            if abs(got.x - settled.x) > 2 || abs(got.y - settled.y) > 2 {
                applier.placeSynchronously(wid, pid: pid, at: settled)
            }
        }
        focusAndWarp(window: wid, pid: pid, target: settled)
        bus.emit(stateChangedEvent())
        scheduleLayoutSave()
        // An app that keeps a window it has closed: nothing appears, and the
        // app has to be asked for a new one.
        if decl.canLaunch {
            syncQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, let still = self.core.sync(execute: { self.pads[name] }), still.wid == wid, !still.away,
                      !WorldReader.onScreenWindowIDs().contains(wid),
                      self.readSpaces().currentSpace == sid
                else { return }
                fputs("weftd: scratchpad \(name): window \(wid) did not show — opening another\n", stderr)
                self.core.sync { _ = self.pads.removeValue(forKey: name) }
                _ = self.launchPad(decl)
            }
        }
        return IPCResponse(ok: true, output: "showing scratchpad \(name)")
    }

    /// Put a scratchpad's window away by macOS's own means, so that nothing
    /// weft does can lose it: hide its app when that is its only window, or
    /// minimise it when hiding would take other windows along. (A private
    /// desktop refuses other apps' windows: spikes/RESULTS.md, S14.)
    private func putPadAway(_ name: String) -> IPCResponse {
        guard let pad = livePad(name) else { return IPCResponse(ok: false, error: "scratchpad \(name) has no window") }
        let sp = readSpaces()
        let onScreen = WorldReader.onScreenWindowIDs()
        if let frame = WorldReader.frame(of: pad.wid),
           let display = displayUUID(containing: CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)),
           let place = ScratchpadPlace(of: frame, in: usableScreen(onDisplay: display))
        {
            core.sync { self.padPlaces[name] = place }
        }
        let panels = core.sync { Set(self.standardWindow.filter { !$0.value }.map(\.key)) }
        let showing = Set(sp.visibleSpaces)
        let hasOthers = WorldReader.snapshot().windows.contains { w in
            w.pid == pad.pid && w.id != pad.wid && !panels.contains(w.id)
                && (w.onScreen == true || Set(w.spaces).isDisjoint(with: showing))
        }
        let back = core.sync { self.padReturn.removeValue(forKey: name) }
        core.sync { self.pads[name]?.away = true }
        updateSpaces { $0.removeWindow(pad.wid) }
        let next = back.flatMap { $0 != pad.wid && onScreen.contains($0) ? $0 : nil }
            ?? sp.currentSpace.flatMap { sp.layout(on: $0)?.focus }.flatMap { onScreen.contains($0) ? $0 : nil }
        let hide: @Sendable () -> Void = { [applier] in
            if hasOthers {
                applier.setMinimized(pad.wid, pid: pad.pid, true)
            } else {
                _ = NSRunningApplication(processIdentifier: pad.pid)?.hide()
            }
        }
        if let next, let pid = pid(of: next) {
            // Focus first: left to itself, macOS gives it to the next app in
            // its own order, which may be on another display.
            noteFocusedWindow(next)
            applier.focusWindow(next, pid: pid)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.03, execute: hide)
        } else {
            hide()
            focusNothing()
        }
        bus.emit(stateChangedEvent())
        scheduleLayoutSave()
        return IPCResponse(ok: true, output: "put scratchpad \(name) away")
    }

    private func assignPad(_ name: String) -> IPCResponse {
        guard let wid = activeWindowID(), let pid = pid(of: wid) else {
            return IPCResponse(ok: false, error: "no focused window to put in scratchpad \(name)")
        }
        let holds = core.sync { self.padName(of: wid) }
        if holds == name {
            let tiled = handleFloat(.off)
            return tiled.ok ? IPCResponse(ok: true, output: "took window \(wid) out of scratchpad \(name)") : tiled
        }
        if let other = livePad(name) {
            let app = NSRunningApplication(processIdentifier: other.pid)?.localizedName ?? "another window"
            return IPCResponse(ok: false, error: "scratchpad \(name) already holds \(app)")
        }
        if let holds { core.sync { _ = self.pads.removeValue(forKey: holds) } }
        adoptPad(name, Pad(wid: wid, pid: pid))
        return summonPad(name)
    }

    // MARK: - Undo and redo

    /// What the user has changed on each desktop, for `undo` and `redo`. For
    /// this launch only: a restart keeps the layout, not the way to it.
    /// Core-owned, like `spaces`.
    private var histories: [SpaceID: LayoutHistory] = [:]

    /// Note a change the user made to a desktop's arrangement (`to` nil: it is
    /// not tiled any more). Called beside every `setLayout` that carries out a
    /// key or a gesture, and never by a sweep: windows opening and closing are
    /// not edits. From any queue, and from inside `updateSpaces`.
    private func noteEdit(on sid: SpaceID, from: Tree, to: Tree?, run: LayoutHistory.Run? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        func note() {
            histories[sid, default: LayoutHistory()].record(from: from, to: to, run: run, at: now)
        }
        if isOnCore() { note() } else { core.sync { note() } }
    }

    private func stepHistory(_ command: Command) -> IPCResponse {
        let verb = command == .undo ? "undo" : "redo"
        enum Step { case done(SpaceID), refused(String) }
        let step: Step = core.sync {
            guard let sid = self.spaces.currentSpace, let layout = self.spaces.layout(on: sid) else {
                return .refused("this display is not showing a desktop weft tiles")
            }
            guard case .tiling(let tree) = layout else {
                return .refused("the windows float on this desktop; there is no layout to \(verb)")
            }
            // Desktops that are gone took their history with them.
            self.histories = self.histories.filter { self.spaces.active[$0.key] != nil }
            var history = self.histories[sid] ?? LayoutHistory()
            let next = command == .undo ? history.undo(from: tree) : history.redo(from: tree)
            self.histories[sid] = history
            guard let next else { return .refused("nothing to \(verb) on this desktop") }
            self.spaces.setLayout(.tiling(next), on: sid)
            return .done(sid)
        }
        switch step {
        case .refused(let why):
            return IPCResponse(ok: false, error: why)
        case .done(let sid):
            applySpaceLayout(sid, raiseFocus: true)
            refreshDividerZones()
            scheduleLayoutSave()
            bus.emit(stateChangedEvent())
            return IPCResponse(ok: true, output: command == .undo ? "undone" : "redone")
        }
    }

    // MARK: - Spaces (M4)

    private func handleSpace(_ sub: SpaceCommand) -> IPCResponse {
        switch sub {
        case .focus(let target):
            // From the WindowServer, not the cache: a swipe or a fullscreen app
            // the notification has not reported yet would otherwise decide.
            let sp = refreshCurrentDesktops()
            guard let id = sp.resolveWorkspace(target) else {
                return IPCResponse(ok: false, error: sp.refusal(for: target))
            }
            let plan = sp.planFocus(id)
            let label = sp.label(of: id) ?? target
            let elsewhere = plan.contains { if case .focusDisplay = $0 { true } else { false } }
            return perform(
                plan, done: elsewhere ? "\(label) is showing on the other display — focus moved there" : "switched to \(label)"
            )
        case .moveWindow(let target, let widOpt, let follow):
            let sp = refreshCurrentDesktops()
            guard let id = sp.resolveWorkspace(target) else {
                return IPCResponse(ok: false, error: sp.refusal(for: target))
            }
            guard let wid = widOpt ?? activeWindowID() else {
                return IPCResponse(ok: false, error: "nothing focused")
            }
            return moveWindow(wid, toWorkspace: id, follow: follow)
        case .label(let name):
            guard !name.isEmpty else {
                return IPCResponse(ok: false, error: "usage: space label <name>")
            }
            let sp = refreshCurrentDesktops()
            guard let id = sp.currentWorkspace, let n = sp.number(of: id) else {
                return IPCResponse(ok: false, error: "no current desktop")
            }
            updateSpaces { $0.setLabel(name, number: n) }
            saveLabels()
            bus.emit(stateChangedEvent())
            return IPCResponse(ok: true, output: "desktop \(n) labelled '\(name)'")
        case .layout(let kind):
            let targetKind: LayoutKind
            // Set when the request named something weft no longer does, so
            // the reply can say what it did instead of pretending.
            var note: String?
            if kind == "toggle" {
                let curKind = currentLayout().kind
                targetKind = (curKind == .float) ? .bsp : .float
            } else if kind == "scroll" {
                // A keybind or a habit from before the scroll layout was
                // removed. bsp is what the space would have been anyway.
                targetKind = .bsp
                note = "the scroll layout was removed — using bsp"
                fputs("weftd: space layout scroll requested; \(note!)\n", stderr)
            } else if let lkind = LayoutKind(rawValue: kind) {
                targetKind = lkind
            } else {
                return IPCResponse(ok: false, error: "usage: space layout <bsp|float|toggle>")
            }
            guard let sid = currentSID() else {
                return IPCResponse(ok: false, error: "no current space")
            }
            // Picking a layout is the user saying "arrange this space". A
            // window sitting outside every layout because it once timed out
            // makes that a lie — it stays exactly where it was while the
            // others rearrange around it. Forgive first, then convert.
            forgiveQuirks()
            syncFromSnapshot()
            updateSpaces { sp in
                guard let id = sp.active[sid] else { return }
                // Coming back from float builds a plain row of windows; undo
                // then has the arrangement they were in before.
                if targetKind == .float, case .tiling(let tree)? = sp.layout(on: sid) {
                    noteEdit(on: sid, from: tree, to: nil)
                }
                convertLayout(&sp, workspace: id, to: targetKind)
                // Remember that this was asked for, not derived. Without the
                // record the next config reload, the next time the workspace
                // empties, and the next restart all quietly undo it.
                sp.workspaces[id]?.overrideKind = targetKind
            }
            saveLayoutOverrides()
            if let sid = currentSID() {
                applySpaceLayout(sid)
            }
            bus.emit(stateChangedEvent())
            return IPCResponse(ok: true, output: note.map { "\($0)\n\(describe())" } ?? describe())
        }
    }

    // MARK: - Showing and moving

    /// The display "here" means: the one keyboard focus is on, else the first.
    private func focusedDisplayUUID(_ sp: SpaceState) -> String? {
        if let d = sp.focusedDisplay, sp.currentByDisplay[d] != nil { return d }
        return sp.displays.first
    }

    /// Bring `currentByDisplay` up to date from the WindowServer before a
    /// command decides anything from it — ~40 µs, no window list — and sweep
    /// if it had moved without weft hearing about it.
    private func refreshCurrentDesktops() -> SpaceState {
        let live = SpaceControl.currentSpaceByDisplay()
        guard !live.isEmpty else { return readSpaces() }
        var moved = false
        updateSpaces { s in
            for (uuid, current) in live where s.currentByDisplay[uuid] != nil && s.currentByDisplay[uuid] != current {
                s.currentByDisplay[uuid] = current
                moved = true
            }
        }
        if moved { syncQueue.async { [weak self] in self?.checkSpaceChanged() } }
        return readSpaces()
    }

    /// Why a command did nothing on a display showing a fullscreen app.
    private func pausedError(_ sp: SpaceState, _ display: String) -> IPCResponse {
        let which = displaysWestToEast().firstIndex(of: display).map { "display \($0 + 1)" } ?? "this display"
        return IPCResponse(
            ok: false,
            error: "\(which) is showing a fullscreen app, which weft leaves alone. "
                + "Leave fullscreen or switch to a desktop first."
        )
    }

    /// The whole frame of the display a desktop is on.
    private func displayBounds(for sid: SpaceID) -> Frame {
        displayFrame(readSpaces().displayBySpace[sid])
    }

    private func displayFrame(_ uuid: String?) -> Frame {
        let layout = SpaceControl.displayLayout()
        if let uuid, let d = layout.first(where: { $0.uuid == uuid }) { return d.frame }
        return layout.first?.frame ?? usableScreen(onDisplay: uuid)
    }

    /// A window exactly the size of its display, menu bar included, on a
    /// display whose menu bar is showing.
    static func isBorderlessFullscreen(_ f: Frame, among screens: [SpaceControl.DisplayFrames]) -> Bool {
        screens.contains { d in
            d.visible.y > d.frame.y + 1
                && abs(f.x - d.frame.x) <= 1 && abs(f.y - d.frame.y) <= 1
                && abs(f.width - d.frame.width) <= 1 && abs(f.height - d.frame.height) <= 1
        }
    }

    /// Show a workspace (`space focus`, a click on a window elsewhere): plan
    /// it and carry it out. Nil when it is showing; otherwise the answer.
    @discardableResult
    private func showWorkspace(_ id: WorkspaceID, focusWindow: WindowID? = nil) -> IPCResponse? {
        let sp = refreshCurrentDesktops()
        let r = perform(sp.planFocus(id, window: focusWindow), done: "switched to \(sp.label(of: id) ?? "?")")
        return r.ok ? nil : r
    }

    /// Carry out a plan (WeftCore/SpacePlans.swift), each effect verified on
    /// the Mac. Stops at the first that fails, and answers with why.
    private func perform(_ plan: [SpaceEffect], done: String) -> IPCResponse {
        visibility.lock()
        defer { visibility.unlock() }
        // Set when focus moved to another display: an empty desktop there
        // still gets the pointer, so the next click agrees.
        var movedToDisplay: String?
        // Whether this plan moved windows, and the desktops it re-laid out:
        // their frames get one trailing re-apply (`scheduleMoveSettle`), for
        // the size write an app drops while it is still changing spaces.
        var movedWindows = false
        var retiledSids: [SpaceID] = []
        for effect in plan {
            switch effect {
            case .refuse(let why):
                return IPCResponse(ok: false, error: why)
            case .nothing(let why):
                return IPCResponse(ok: true, output: why)
            case .switchDisplay(let display, let from, let to):
                let previous = readSpaces().currentWorkspace
                let t = Trace.start("switch")
                if let failure = switchDesktop(display: display, from: from, to: to) { return failure }
                t.end()
                updateSpaces { s in
                    s.currentByDisplay[display] = to
                    if let previous, previous != s.active[to] { s.recentWorkspace = previous }
                    s.focusedDisplay = display
                }
                applySpaceLayout(to, raiseFocus: true)
            case .focusDisplay(let display):
                let previous = readSpaces().currentWorkspace
                updateSpaces { s in
                    let there = s.currentByDisplay[display].flatMap { s.active[$0] }
                    if let previous, previous != there { s.recentWorkspace = previous }
                    s.focusedDisplay = display
                }
                movedToDisplay = display
            case .move(let wids, let to):
                if let failure = moveWindows(wids, to: to) { return failure }
                movedWindows = true
            case .retile(let sid):
                retiledSids.append(sid)
                applySpaceLayout(sid, raiseFocus: false)
            case .focus(let wid):
                if let wid, let pid = pid(of: wid) {
                    updateSpaces { s in
                        s.noteFocus(wid)
                        guard let id = s.workspace(holding: wid), let layout = s.workspaces[id]?.layout else { return }
                        switch layout {
                        case .tiling(let t) where t.windows.contains(wid): s.setLayout(.tiling(t.focusing(wid)), of: id)
                        case .float(let f) where f.windows.contains(wid): s.setLayout(.float(f.focusing(wid)), of: id)
                        default: break
                        }
                    }
                    raiseFronts([wid])
                    focusAndWarp(window: wid, pid: pid)
                } else {
                    if let display = movedToDisplay {
                        let screen = usableScreen(onDisplay: display)
                        CGWarpMouseCursorPosition(CGPoint(x: screen.x + screen.width / 2, y: screen.y + screen.height / 2))
                    }
                    focusNothing()
                }
            }
        }
        // The trailing re-apply is not just for a _display_ change. A window
        // changing spaces on the SAME display drops the size write just as
        // often — the space-change animation runs the same way — and this
        // plan's two `.retile` effects wrote while it ran. Without this, the
        // window sat at its old size, stuck halfway into whatever slot the
        // target had; the user's only fix was a float toggle, whose fresh
        // writes happened to say exactly what these would have.
        if movedWindows, !retiledSids.isEmpty {
            scheduleMoveSettle(retiledSids)
        }
        scheduleLayoutSave()
        bus.emit(stateChangedEvent())
        return IPCResponse(ok: true, output: done)
    }

    /// One bridged move of `wids` to desktop `to`, verified by reading every
    /// window's desktop back (NATIVE.md, "Moving windows"); then the windows
    /// are filed there. Nil on success; otherwise the answer.
    private func moveWindows(_ wids: [WindowID], to target: SpaceID) -> IPCResponse? {
        let sp = readSpaces()
        guard let id = sp.active[target], let toDisplay = sp.displayBySpace[target] else {
            return IPCResponse(ok: false, error: "that desktop no longer exists")
        }
        let label = sp.label(of: id) ?? "?"
        guard let routes else {
            return IPCResponse(ok: false, error: "weft is still checking how to move windows on this macOS — try again in a moment")
        }
        guard routes.canMove else {
            return IPCResponse(
                ok: false,
                error: "weft cannot move windows between desktops on this macOS (\(routes[.move].detail)); "
                    + "drag the window in Mission Control instead"
            )
        }
        var fromDisplay: [WindowID: String] = [:]
        var before: [WindowID: Frame] = [:]
        for wid in wids {
            fromDisplay[wid] = sp.workspace(holding: wid).flatMap { sp.display(of: $0) } ?? displayOf(window: wid)
            before[wid] = WorldReader.frame(of: wid)
        }
        let moved = NativeBridge.move(wids, to: target)
        Trace.record("move", ms: moved.milliseconds, detail: "\(wids.count) window(s)")
        guard moved.verdict.complete else {
            let where_ = moved.verdict.missing.map { w in
                "\(w) on \(SpaceControl.spacesForWindow(w).map(String.init).joined(separator: ", "))"
            }.joined(separator: "; ")
            fputs("weftd: bridged move to \(target) did not land for \(where_)\n", stderr)
            return IPCResponse(ok: false, error: "macOS did not move window \(where_) to \(label)")
        }
        let unmanaged = core.sync { self.unmanaged }
        let tile = tilingConfig()
        let screen = usableScreen(for: target)
        updateSpaces { s in
            for wid in wids {
                s.file(wid, in: id, laidOut: !unmanaged.contains(wid), screen: screen, config: tile, focus: true)
            }
        }
        // Across displays the frame is whatever macOS remembers, which can be
        // off screen (S12). A tile is placed by the re-tile that follows; a
        // float keeps its size, centred on the display it arrived on.
        var floats: [WindowID: Frame] = [:]
        var crossed = false
        for wid in wids where fromDisplay[wid] != toDisplay {
            crossed = true
            guard unmanaged.contains(wid), let f = before[wid] else { continue }
            let area = usableScreen(onDisplay: toDisplay)
            let w = min(f.width, area.width), h = min(f.height, area.height)
            floats[wid] = Frame(x: area.x + (area.width - w) / 2, y: area.y + (area.height - h) / 2, width: w, height: h)
        }
        if !floats.isEmpty { applyFrames(floats, force: true) }
        if crossed { scheduleMoveSettle([target]) }
        return nil
    }

    /// Switch one display from `from` to `to` by the best route this macOS
    /// passed: the bridged triple, else Dock swipes. Nil once the display
    /// reads back `to`; otherwise the answer to give.
    ///
    /// The bridged switch returns at the read-back. Its windows are checked
    /// just after, off the keystroke's path; a failed check turns the triple
    /// off for the rest of this launch, with a notice.
    private func switchDesktop(display: String, from: SpaceID, to: SpaceID) -> IPCResponse? {
        guard let routes else {
            return IPCResponse(ok: false, error: "weft is still checking how to switch desktops on this macOS — try again in a moment")
        }
        let bridgedOff = routesLock.withLock { bridgedSwitchOffLocked }
        // The Dock swipe verifies each step itself, so after the triple fails
        // a verify it is used even if its own test was not needed yet.
        let swipeAllowed = [.passed, .untested].contains(routes[.dockSwipe].state) && DockSwipe.isSupported
        let method: SwitchMethod = routes.switchMethod == .bridged && !bridgedOff ? .bridged
            : routes.switchMethod == .dockSwipe || swipeAllowed ? .dockSwipe : .none
        let number = readSpaces().active[to].flatMap { readSpaces().number(of: $0) }.map { "desktop \($0)" } ?? "that desktop"
        switch method {
        case .bridged:
            let tBefore = Trace.start("switch.prepare")
            let sp = readSpaces()
            let members = sp.workspace(on: to)?.members ?? []
            let onScreenBefore = WorldReader.onScreenWindowIDs()
            let expectHidden = (sp.workspace(on: from)?.members ?? []).filter { onScreenBefore.contains($0) }
            tBefore.end()
            let r = Trace.time("switch.land") {
                NativeBridge.switchDisplay(display, from: from, to: to, windows: false)
            }
            guard r.verdict.landed else {
                disableBridgedSwitch("the display did not read back \(number): \(r.verdict.detail)")
                return switchDesktop(display: display, from: SpaceControl.currentSpaceByDisplay()[display] ?? from, to: to)
            }
            let start = Date()
            let pids = allPids()
            syncQueue.async { [weak self] in
                // Asked after the switch: only this check needs it, and asking
                // every running app is most of what weft did before one.
                let expectShown = members.filter { wid in
                    pids[wid].map { NSRunningApplication(processIdentifier: $0)?.isHidden == false } ?? false
                }
                let check = NativeBridge.awaitSwitch(
                    display, to: to, expectShown: expectShown, expectHidden: expectHidden, since: start, quorum: .any
                )
                // A switch the user made since lands somewhere else; only a
                // display still on `to` says anything about this one.
                guard !check.verdict.landed,
                      SpaceControl.currentSpaceByDisplay()[display] == to
                else { return }
                self?.disableBridgedSwitch("after switching to \(number): \(check.verdict.detail)")
            }
            return nil
        case .dockSwipe:
            let r = NativeBridge.dockSwitch(display, to: to)
            guard r.verdict.landed else {
                return IPCResponse(ok: false, error: "the Dock swipe did not reach \(number) (\(r.verdict.detail))")
            }
            return nil
        case .none:
            return IPCResponse(ok: false, error: "weft cannot switch desktops on this macOS; use ⌃←/⌃→ (weftctl doctor says why)")
        }
    }

    /// The bridged switch failed a verify: off for the rest of this launch.
    private func disableBridgedSwitch(_ why: String) {
        let first = routesLock.withLock { () -> Bool in
            defer { bridgedSwitchOffLocked = true }
            return !bridgedSwitchOffLocked
        }
        guard first else { return }
        fputs("weftd: the instant desktop switch failed its check (\(why)) — switching by Dock swipe until weft restarts\n", stderr)
        bus.emit(DaemonEvent(
            kind: .commandFailed, title: "switch",
            message: "weft's instant desktop switch did not check out on this macOS, so desktops switch by "
                + "Dock swipe until weft restarts. weftctl doctor --selftest re-tests it."
        ))
    }

    /// Give keyboard focus to nothing, for a workspace on screen that holds
    /// nothing. Otherwise focus stays on the window just hidden, and typing
    /// goes into a window the user cannot see.
    ///
    /// WeftBar keeps a window for exactly this (`FocusSink`), and focusing it
    /// is an ordinary window focus: it becomes key, and nothing of the user's
    /// is.
    ///
    /// It replaces two guesses. Finder in front with no window key is how
    /// macOS spells "the desktop", but only while Finder has no window — and
    /// "has no window" was read from weft's own list, which a window opened
    /// a moment ago is not on yet: Finder came forward and made that window
    /// key. And WeftBar, activated with no window that can be key, which
    /// macOS is free to treat as not taking focus at all. Both remain as the
    /// fallback for a WeftBar without the sink.
    ///
    /// weft's own record of focus is cleared either way. It named a window on
    /// the desktop just left, and `space move-window` on an empty desktop
    /// would have moved a window the user could not see.
    private func focusNothing() {
        systemFocusLock.withLock { systemFocusLocked = nil }
        let running = { (id: String) in NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
        if let bar = running("com.weft.bar"), let sink = WorldReader.focusSink(ownedBy: bar.processIdentifier) {
            focusSinkLock.withLock { focusSinkLocked = sink }
            applier.focusWindow(sink, pid: bar.processIdentifier)
            return
        }
        let known = Set(allPids().values)
        for bundleID in ["com.apple.finder", "com.weft.bar"] {
            guard let app = running(bundleID), !known.contains(app.processIdentifier) else { continue }
            applier.activate(pid: app.processIdentifier)
            return
        }
    }

    /// The last focus sink `focusNothing` used, so the focus change it causes
    /// is recognised as weft's own and not read as the user focusing a window.
    private var focusSinkLocked: WindowID?
    private let focusSinkLock = NSLock()

    private func isFocusSink(_ wid: WindowID) -> Bool {
        focusSinkLock.withLock { focusSinkLocked == wid }
    }

    /// Re-apply once the apps have finished moving between desktops or
    /// displays.
    ///
    /// A frame written while an app is mid-transition is the one it is most
    /// likely to drop — position usually sticks and size does not, so a window
    /// arrives on the other monitor at its old size, or on the other desktop
    /// stuck halfway into its slot. Moving a window between desktops produces
    /// no event that would bring a sweep, so nothing else would correct it.
    /// One trailing pass over the desktops the move touched, cancelled by the
    /// next move. Scheduled from the sync queue, the only queue that touches
    /// the pending-work items.
    private func scheduleMoveSettle(_ sids: [SpaceID]) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.pendingMoveSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.refreshScreens()
                let visible = self.readSpaces().visibleSpaces
                for sid in sids where visible.contains(sid) {
                    self.applySpaceLayout(sid, raiseFocus: false)
                }
                self.bus.emit(self.stateChangedEvent())
            }
            self.pendingMoveSettle = settle
            self.syncQueue.asyncAfter(deadline: .now() + 0.25, execute: settle)
        }
    }

    /// Move a window to a desktop (NATIVE.md, "Moving windows"): planned
    /// (`planMoveWindow`) and carried out by `perform`.
    private func moveWindow(_ wid: WindowID, toWorkspace id: WorkspaceID, follow: Bool) -> IPCResponse {
        let sp = refreshCurrentDesktops()
        let label = sp.label(of: id) ?? "?"
        return perform(
            sp.planMoveWindow(wid, on: SpaceControl.spacesForWindow(wid), to: id, follow: follow),
            done: "moved \(wid) to \(label)\(follow ? " and followed" : "")"
        )
    }

    // MARK: - Spread (NATIVE.md, "Migration from 0.9.21")

    /// Put 0.9.21's workspaces' windows on the desktops with their numbers
    /// (`planSpread`), and — with `rules` — every open window a `[[rule]]`
    /// names on its desktop. One verified bridged move per desktop.
    /// `membership.json` is deleted once every old workspace with a window
    /// left has its desktop, or when it is from an earlier boot (its window
    /// ids name other windows now). Re-runnable: a second run moves nothing.
    private func spread(rules: Bool, dryRun: Bool) -> IPCResponse {
        let sp = refreshCurrentDesktops()
        let world = WorldReader.snapshot()
        let windowDesktops = Dictionary(world.windows.map { ($0.id, $0.spaces) }, uniquingKeysWith: { a, _ in a })
        let file = Daemon.membershipFile()
        var old: [[WindowID]] = []
        var stale = false
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(SavedMembership.self, from: data) {
            if saved.boot == Daemon.bootTime() { old = saved.workspaces } else { stale = true }
        }
        let plan = planSpread(old: old, desktops: sp.order, windowDesktops: windowDesktops)
        var byDesktop: [SpaceID: [WindowID]] = [:]
        for b in plan.batches { byDesktop[b.desktop, default: []] += b.windows }
        if rules {
            // A rule wins over the old membership for a window both name.
            let cfg = currentConfig()
            let standard = core.sync { self.standardWindow }
            for w in world.windows where standard[w.id] == true {
                guard let target = matchRules(cfg.rules, app: w.app, bundleID: bundleID(for: w.pid), title: w.title)?.space,
                      let id = sp.resolveWorkspace(target), let desktop = sp.desktop(of: id),
                      w.spaces.count == 1, sp.active[w.spaces[0]] != nil, w.spaces != [desktop]
                else { continue }
                for k in byDesktop.keys { byDesktop[k]?.removeAll { $0 == w.id } }
                byDesktop[desktop, default: []].append(w.id)
            }
        }
        let batches = sp.order.compactMap { d in byDesktop[d].flatMap { $0.isEmpty ? nil : (d, $0) } }
        func number(_ d: SpaceID) -> String { sp.active[d].flatMap { sp.number(of: $0) }.map(String.init) ?? "\(d)" }
        var lines = batches.map { "desktop \(number($0.0)): \($0.1.count) window(s)" }
        if !plan.waiting.isEmpty {
            lines.append("old workspace(s) \(plan.waiting.map(String.init).joined(separator: ", ")): no desktop with "
                + "that number yet — their windows stay where they are")
        }
        if stale { lines.append("membership.json is from an earlier login; its windows are gone") }
        if lines.isEmpty { lines = ["nothing to move"] }
        if dryRun { return IPCResponse(ok: true, output: (["would move:"] + lines).joined(separator: "\n")) }

        var failed: [String] = []
        for (desktop, wids) in batches {
            if let failure = moveWindows(wids, to: desktop) { failed.append(failure.error ?? "move to \(number(desktop)) failed") }
        }
        syncFromSnapshot()
        if failed.isEmpty, stale || (plan.complete && !old.isEmpty) {
            try? FileManager.default.removeItem(at: file)
        }
        if !plan.waiting.isEmpty {
            bus.emit(DaemonEvent(
                kind: .commandFailed, title: "spread",
                message: "Old workspaces \(plan.waiting.map(String.init).joined(separator: ", ")) have no desktop yet, "
                    + "so their windows stayed where they are. Add desktops in Mission Control, then run weftctl spread."
            ))
        }
        guard failed.isEmpty else { return IPCResponse(ok: false, error: (lines + failed).joined(separator: "\n")) }
        return IPCResponse(ok: true, output: (["moved:"] + lines).joined(separator: "\n"))
    }

    /// Which display a window is physically on, by its centre.
    private func displayOf(window wid: WindowID) -> String? {
        guard let f = WorldReader.frame(of: wid) else { return nil }
        return displayUUID(containing: CGPoint(x: f.x + f.width / 2, y: f.y + f.height / 2))
    }

    private func handleAppToggle(_ bundleID: String) -> IPCResponse {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if running.isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                return IPCResponse(ok: false, error: "no application with bundle id \(bundleID)")
            }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return IPCResponse(ok: true, output: "launching \(bundleID)")
        }
        guard let app = running.first else {
            return IPCResponse(ok: false, error: "no application with bundle id \(bundleID)")
        }
        if app.isActive {
            app.hide()
            return IPCResponse(ok: true, output: "hid \(bundleID)")
        }
        // A window of the app weft holds: show its workspace and focus it,
        // preferring one already on screen.
        let pid = app.processIdentifier
        let sp = readSpaces()
        let owned = core.sync { self.pids.filter { $0.value == pid }.map { $0.key } }.sorted()
        let held = owned.filter { sp.workspace(holding: $0) != nil }
        if let wid = held.first(where: { w in sp.workspace(holding: w).flatMap { sp.showingDisplay(of: $0) } != nil })
            ?? held.first {
            let focused = handleFocusWindow(wid)
            return focused.ok ? IPCResponse(ok: true, output: "focusing \(bundleID)") : focused
        }
        // None: its windows are on a desktop weft does not manage, or it has
        // none on screen. macOS brings it forward, switching desktop itself if
        // the user's own setting says to — weft does not.
        app.activate()
        return IPCResponse(ok: true, output: "activating \(bundleID)")
    }

    /// Resolve a display target against the display keyboard focus is on.
    ///
    /// `next`/`prev` do not wrap: yabai stops at the last display, and that
    /// failure is what makes `{ … next … } || { … first … }` in a keybind
    /// fall through to the first display instead of quietly doing nothing.
    private enum DisplayResolution {
        case display(String)
        case failed(String)
    }

    private func resolveDisplay(_ target: DisplayTarget) -> DisplayResolution {
        let order = displaysWestToEast()
        guard !order.isEmpty else { return .failed("no displays") }
        let sp = readSpaces()
        let anchor = sp.focusedDisplay.flatMap { order.firstIndex(of: $0) } ?? 0
        let idx: Int
        switch target {
        case .first: idx = 0
        case .last: idx = order.count - 1
        case .index(let n): idx = n - 1
        case .prev: idx = anchor - 1
        case .next: idx = anchor + 1
        case .cycle: idx = (anchor + 1) % order.count
        case .north, .south:
            guard let found = nearestDisplay(from: anchor, in: order, towards: target) else {
                return .failed("no display \(describe(target)) of display \(anchor + 1)")
            }
            return .display(found)
        case .west, .east:
            // Geometry first, arrangement order as the fallback. A monitor
            // stacked *above* the built-in — which is this machine — is
            // neither west nor east of it, and a keybind bound to `west`
            // should still reach the only other screen there is.
            if let found = nearestDisplay(from: anchor, in: order, towards: target) {
                return .display(found)
            }
            idx = target == .west ? anchor - 1 : anchor + 1
        }
        guard order.indices.contains(idx) else {
            if order.count == 1 { return .failed("only one display") }
            return .failed("no display \(describe(target)) of display \(anchor + 1)")
        }
        return .display(order[idx])
    }

    /// Nearest display whose centre lies in `target`'s direction from the
    /// anchor's centre. Nil when nothing is that way.
    private func nearestDisplay(
        from anchor: Int, in order: [String], towards target: DisplayTarget
    ) -> String? {
        let rects = screensLock.withLock { screensByUUID }
        guard order.indices.contains(anchor), let from = rects[order[anchor]] else { return nil }
        func centre(_ f: Frame) -> (x: Double, y: Double) {
            (f.x + f.width / 2, f.y + f.height / 2)
        }
        let origin = centre(from)
        var best: (uuid: String, distance: Double)?
        for (i, uuid) in order.enumerated() where i != anchor {
            guard let f = rects[uuid] else { continue }
            let c = centre(f)
            let dx = c.x - origin.x
            let dy = c.y - origin.y
            let ahead: Bool
            switch target {
            case .west: ahead = dx < 0 && abs(dx) >= abs(dy)
            case .east: ahead = dx > 0 && abs(dx) >= abs(dy)
            case .north: ahead = dy < 0 && abs(dy) > abs(dx)
            case .south: ahead = dy > 0 && abs(dy) > abs(dx)
            default: ahead = false
            }
            guard ahead else { continue }
            let d = dx * dx + dy * dy
            if best == nil || d < best!.distance { best = (uuid, d) }
        }
        return best?.uuid
    }

    private func describe(_ target: DisplayTarget) -> String {
        switch target {
        case .next: return "next"
        case .prev: return "prev"
        case .west: return "west"
        case .east: return "east"
        case .north: return "north"
        case .south: return "south"
        case .first: return "first"
        case .last: return "last"
        case .cycle: return "cycle"
        case .index(let n): return "#\(n)"
        }
    }

    /// Move keyboard focus to another display.
    ///
    /// With separate Spaces per display both displays already show a current
    /// space, so this is not a space switch at all — it is focusing a window
    /// that is *already on screen*. Switching spaces here (which is what the
    /// old anchor-at-display-1 version did) took ~250 ms and could flip the
    /// wrong monitor's desktop.
    private func handleFocusDisplay(_ target: DisplayTarget) -> IPCResponse {
        let uuid: String
        switch resolveDisplay(target) {
        case .display(let u): uuid = u
        case .failed(let e): return IPCResponse(ok: false, error: e)
        }
        let sp = readSpaces()
        guard let sid = sp.currentByDisplay[uuid] else {
            return IPCResponse(ok: false, error: "display \(describe(target)) has no current space")
        }
        if sp.focusedDisplay == uuid {
            return IPCResponse(ok: true, output: "already on display \(describe(target))")
        }
        let label = sp.workspace(on: sid)?.label ?? "\(sid)"
        if let focus = takeFocus(display: uuid, showing: sid) {
            bus.emit(stateChangedEvent())
            return IPCResponse(ok: true, output: "focused \(focus) on \(label)")
        }
        bus.emit(stateChangedEvent())
        return IPCResponse(ok: true, output: "\(label) is empty — pointer moved there")
    }

    /// Move keyboard focus onto `uuid`, whose current space is already `sid`.
    ///
    /// Not a space switch: with separate Spaces per display both displays are
    /// showing something, so this is focusing a window that is on screen
    /// already. Returns the window that took focus, or nil when nothing there
    /// could — in which case weft still moves its own notion of the current
    /// display, because that is what the caller asked for and what makes the
    /// next command and the next window land on the right monitor, and puts
    /// the pointer there so the next click agrees.
    private func takeFocus(display uuid: String, showing sid: SpaceID) -> WindowID? {
        if let focus = readSpaces().layout(on: sid)?.focus, let pid = pid(of: focus) {
            // Activating the window is the display switch; noteFocusedWindow
            // inside focusAndWarp records the display it lives on.
            focusAndWarp(window: focus, pid: pid)
            return focus
        }
        updateSpaces { $0.focusedDisplay = uuid }
        let screen = usableScreen(onDisplay: uuid)
        CGWarpMouseCursorPosition(CGPoint(
            x: screen.x + screen.width / 2, y: screen.y + screen.height / 2
        ))
        return nil
    }

    /// Send the focused window to the workspace showing on another display.
    /// The window does NOT follow focus unless asked (yabai's
    /// `window --display`).
    private func handleMoveWindowToDisplay(
        _ target: DisplayTarget, follow: Bool
    ) -> IPCResponse {
        let uuid: String
        switch resolveDisplay(target) {
        case .display(let u): uuid = u
        case .failed(let e): return IPCResponse(ok: false, error: e)
        }
        let sp = refreshCurrentDesktops()
        if sp.isPaused(uuid) { return pausedError(sp, uuid) }
        guard let desktop = sp.currentByDisplay[uuid], let id = sp.active[desktop] else {
            return IPCResponse(ok: false, error: "display \(describe(target)) has no desktop")
        }
        // The window in front, whether or not it is laid out: a float is the
        // window most likely to need sending, and it is never the layout's
        // focus.
        guard let wid = activeWindowID() else {
            return IPCResponse(ok: false, error: "nothing focused")
        }
        if displayOf(window: wid) == uuid {
            return IPCResponse(ok: true, output: "window \(wid) is already on that display")
        }
        return moveWindow(wid, toWorkspace: id, follow: follow)
    }

    // MARK: - Config (M6)

    private let configLock = NSLock()
    private var _config = ValidatedConfig.default
    private var watcher: ConfigWatcher?
    /// Windows the rules float (manage=false), quirks, or refuser strikes.
    /// Excluded from every layout — model-invisible until they leave.
    private var unmanaged: Set<WindowID> = []
    /// Consecutive frame-set failures per window; ≥2 → auto-float (quirk).
    private var strikes: [WindowID: Int] = [:]
    /// wid → "is a real window", from its AX subrole. Answered once per
    /// window off the core queue and cached for its lifetime; a window we
    /// could not classify yet is simply absent and asked about again next
    /// sweep. Layer-0 and bigger-than-100px is not enough on its own — a
    /// menu-bar extra's panel passes both.
    private var standardWindow: [WindowID: Bool] = [:]
    /// wid → when weft last judged it "not a real window", for the ones that
    /// have not been asked a second time yet.
    ///
    /// The verdict is one AX read, and for a window that has just opened it is
    /// taken at the worst possible moment. An app still starting up reports
    /// its window as fixed-size, or too small to have title-bar buttons, or is
    /// not AX-enumerable at all — and "cached for the window's lifetime" then
    /// means permanently. An app opened for the first time since weft was
    /// installed came up floating and stayed floating, through every sweep,
    /// with `retile` the only way back and nothing to suggest it.
    ///
    /// One re-ask a few seconds later is enough: by then the app has finished
    /// starting, and the second answer is the one worth keeping. It costs
    /// nothing in steady state, because a window nothing was wrong with never
    /// enters this map.
    private var negativeVerdict: [WindowID: Date] = [:]
    /// Windows whose negative verdict has already had its second chance.
    private var recheckedNegatives: Set<WindowID> = []
    private static let negativeRecheckDelay: TimeInterval = 4.0

    /// Whether this window is outside every layout because weft judged it so,
    /// rather than because the user or a rule said to leave it alone.
    ///
    /// Core-queue state; callers are already on core.
    private func floatedByVerdict(_ wid: WindowID) -> Bool {
        standardWindow[wid] == false || strikes[wid, default: 0] >= 2
    }

    /// The log line for a classification refusal, in the user's terms rather
    /// than the AX attribute's.
    private static func reason(_ why: AXApplier.NotTileable) -> String {
        switch why {
        case .subrole: return "it is a dialog or panel, not a window"
        case .minimized: return "it is in the Dock"
        case .fixedSize: return "the app will not let it be resized"
        case .panelChrome: return "it is a small window with no title-bar buttons (a popup)"
        case .modal: return "it is a modal dialog (a sign-in or passkey prompt)"
        case .dialogChrome: return "it is a small window that can neither minimise nor go full screen (a dialog)"
        }
    }
    /// wid → when AX first failed to produce an element for it while its space
    /// was visible. A real window binds immediately (measured: Ghostty binds on
    /// the first sweep, and even windows on *other* spaces bind), so staying
    /// unbindable for a full second while on screen is what a menu-bar extra's
    /// panel looks like. Time, not sweep count: sweeps fire 20 ms apart in a
    /// burst and an app relaunching must not be condemned by that.
    private var unbindableSince: [WindowID: Date] = [:]
    /// Space-rule move attempts (tried once per window lifetime; SA-gated).
    private var spaceMoveAttempts: Set<WindowID> = []
    /// Windows whose rule move could not resolve its target label yet.
    /// Unresolvable labels used to spend the attempt: a rule that named a
    /// desktop that did not exist at that moment never moved the window again,
    /// bad label or timing blip alike. These retry for a few sweeps, then the
    /// attempt is spent and the verdict is final.
    private var spaceMoveUnknown: [WindowID: (label: String, tries: Int)] = [:]
    private static let spaceMoveUnknownBudget = 5

    /// Windows the last snapshot held on a native-fullscreen or Split View
    /// space. The world drops those, so a window disappearing from it means
    /// "went fullscreen" only when this set says nothing else.
    private var inFullscreenSpace: Set<WindowID> = []

    /// Open fullscreen memos (`WeftCore/Fullscreen.swift`), per window: where
    /// it fullscreened from, so leaving fullscreen can put it back there
    /// instead of letting a rule or a reflow decide. Memo-less fullscreen
    /// (weft launched while the window was already in it) exits the old way.
    private var fullscreenMemos: [WindowID: FullscreenMemo] = [:]
    /// Restore-by-bridge attempts per window, so a macOS that cannot move
    /// windows cannot be hammered once per sweep by the retry this needs.
    private var fullscreenMoveTries: [WindowID: Int] = [:]

    /// What a window whose memo says "still not home" needs: one bridged move
    /// to the workspace it fullscreened from. Mirrors `RuleMove`, whose
    /// execution path this reuses, with the follow choice the memo makes.
    private struct FullscreenRestore {
        let wid: WindowID
        let app: String
        let targetWsID: WorkspaceID
        let label: String
        let follow: Bool
    }
    /// Windows already logged as waiting on a classification. The wait is
    /// re-evaluated on every sweep, so without this the log would carry one
    /// line per window per sweep and be useless for exactly the slow, rare
    /// problem it is there to catch.
    private var spaceMoveDeferredLogged: Set<WindowID> = []
    /// pid → bundle id (immutable per pid; NSRunningApplication is cheap).
    private var bundleCache: [Int32: String] = [:]
    private let bundleLock = NSLock()

    /// Bundle ids that never take sizes (Simulator, System Settings).
    /// User rules in weft.toml cover the rest; refuser strikes cover unknowns.
    private static let autoFloatBundles: Set<String> = [
        "com.apple.iphonesimulator",
        "com.apple.systemsettings",
        "com.weft.bar",
    ]

    private func currentConfig() -> ValidatedConfig {
        configLock.withLock { _config }
    }

    /// Hash of the config text last loaded, so an FSEvents burst over an
    /// unchanged file costs one read and nothing else. Guarded by `configLock`.
    private var lastConfigDigest: Int?

    static func configFile() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/weft/weft.toml")
    }

    /// Load (or reload) weft.toml. Missing file = defaults. Parse errors keep
    /// the running config and report line numbers. On success the keymap
    /// swaps live and declared space layouts apply.
    func loadConfigFile(initial: Bool = false) {
        let url = Daemon.configFile()
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8)
        else {
            if initial {
                fputs("weft: no ~/.config/weft/weft.toml — defaults (M6: write one to declare spaces/rules/keys)\n", stderr)
            }
            return
        }
        // FSEvents fires on the directory, and it fires more than once for a
        // single save: an editor writes a temp file and renames it, and the
        // Settings window touches labels.json in the same directory. Both
        // arrived here as a full reload — which re-applies the keymap,
        // restarts the mouse zones and re-derives every declared layout — for
        // a file whose bytes had not changed. Two "config loaded" lines per
        // save is the visible half of it.
        let digest = text.hashValue
        let unchanged: Bool = configLock.withLock {
            defer { lastConfigDigest = digest }
            return !initial && lastConfigDigest == digest
        }
        if unchanged { return }
        let next: ValidatedConfig
        do {
            next = try loadConfig(text)
        } catch let e as ConfigError {
            fputs("weft: config error line \(e.line): \(e.message) — keeping running config\n", stderr)
            if !initial {
                bus.emit(DaemonEvent(kind: .configReloaded, title: "error", message: "Line \(e.line): \(e.message)"))
            }
            return
        } catch {
            fputs("weft: config error: \(error) — keeping running config\n", stderr)
            if !initial { bus.emit(DaemonEvent(kind: .configReloaded, title: "error", message: "\(error)")) }
            return
        }
        let previous: ValidatedConfig = configLock.withLock {
            let old = _config
            _config = next
            return old
        }
        // Loaded, but not everything in it did anything. Said on every load
        // rather than once: the file is the thing being edited, and a warning
        // that only appears at startup is one nobody connects to the key.
        for w in next.warnings {
            fputs("weft: config warning line \(w.line): \(w.message)\n", stderr)
        }
        input.updateKeymap(next.keymap)
        applier.setEnhancedUIExempt(Set(next.general.enhancedUIExempt))
        applier.liveAnimator.enabled = next.general.placementAnimation
        applier.liveAnimator.stiffness = next.general.placementStiffness
        input.updateMouseModifier(next.general.mouseModifier)
        input.setBorderDragEnabled(next.general.mouseBorderResize)
        refreshDividerZones()
        WorldReader.manageMenubarApps = next.general.manageMenubarApps
        bordersBridge.applyConfig(next.integrations.borders, currentLayout: currentSpaceLayoutKind(), currentMode: input.currentMode)
        sketchybarBridge.updateConfig(next.integrations.sketchybar)
        applyDeclaredLayouts()
        // Gaps, stack offset and screen reserve shape every frame, and a
        // reload that changes any of them re-tiles now, from the values just
        // loaded. Settings used to ask for a re-tile itself, straight after
        // writing the file; that sweep usually beat this reload and drew the
        // old values, so every change showed up one step behind.
        let reshaped = previous.general.asTilingConfig() != next.general.asTilingConfig()
            || previous.general.reserve != next.general.reserve
        // Labels are the one thing a reload cannot leave to the next sweep:
        // the sweep only seeds them on a fresh start. An edited `[[space]]`
        // list re-labels the desktops by number; no window moves.
        let names = next.spaces.map { $0.label }
        if !initial, previous.spaces.map({ $0.label }) != names {
            fputs("weft: [[space]] list changed — \(names.count) label(s)\n", stderr)
            syncQueue.async { [weak self] in
                guard let self else { return }
                // Labels attach by number; no window moves.
                self.updateSpaces { $0.relabel(names) }
                self.saveLabels()
                self.syncFromSnapshot()
            }
        } else if !initial, reshaped {
            syncQueue.async { [weak self] in self?.syncFromSnapshot() }
        }
        fputs("weft: config loaded (\(next.spaces.count) spaces, \(next.rules.count) rules, \(next.keymap.modes.count) modes)\n", stderr)
        if !initial {
            bus.emit(DaemonEvent(kind: .configReloaded, title: "ok", message: "config reloaded"))
        }
    }

    /// Convert spaces whose declared layout differs (config is source of
    /// truth — overrides manual `space layout` until the next reload).
    private func applyDeclaredLayouts() {
        let cfg = currentConfig()
        let previous = lastDeclaredLayouts
        lastDeclaredLayouts = Dictionary(
            cfg.spaces.map { ($0.label, $0.layout) }, uniquingKeysWith: { _, b in b }
        )
        guard !cfg.spaces.isEmpty else { return }
        let sp = readSpaces()
        // label → sid for known spaces.
        var changed = false
        var clearedOverride = false
        for decl in cfg.spaces {
            guard let id = sp.id(forLabel: decl.label),
                  let ws = sp.workspaces[id]
            else { continue }  // unknown label yet (space not visited) — applied on first sync
            // Editing `layout =` in weft.toml is an instruction and wins; a
            // reload that did not touch this space's declaration is not, and
            // must not undo a `space layout` the user ran since. Reloads fire
            // on every save of the file, so without this every unrelated edit
            // — a keybind, a rule, a gap — snapped every space back.
            let declarationChanged = previous[decl.label] != decl.layout
            if !declarationChanged, ws.overrideKind != nil { continue }
            if declarationChanged, ws.overrideKind != nil {
                updateSpaces { $0.workspaces[id]?.overrideKind = nil }
                clearedOverride = true
            }
            if ws.layout.kind == decl.layout { continue }
            updateSpaces { sp in
                convertLayout(&sp, workspace: id, to: decl.layout)
            }
            changed = true
        }
        if clearedOverride { saveLayoutOverrides() }
        if changed {
            syncFromSnapshot()
        }
    }

    /// The `[[space]] layout` values the last config load saw, per label. Only
    /// a *change* between loads counts as the user re-deciding in the file.
    private var lastDeclaredLayouts: [String: LayoutKind] = [:]

    /// Convert one workspace's layout preserving membership. INTO float
    /// captures live SLS frames as the remembered arrangement.
    private func convertLayout(
        _ sp: inout SpaceState, workspace id: WorkspaceID, to kind: LayoutKind
    ) {
        let cur = sp.workspaces[id]?.layout ?? .tiling(Tree())
        guard cur.kind != kind else { return }
        switch (kind, cur) {
        case (.bsp, .tiling), (.float, .float):
            break  // already that kind (guarded above; listed for exhaustiveness)
        case (.bsp, .float(let f)):
            sp.setLayout(.tiling(treeFromOrder(f.order, focus: f.focus)), of: id)
        case (.float, .tiling(let t)):
            // The screen comes from `sp`, never from `readSpaces()`. Callers
            // run this inside `updateSpaces`, which holds `spaces` for
            // writing; reading it again from in here is an exclusivity
            // violation, and Swift aborts the daemon on the spot. That is the
            // SIGABRT in `usableScreen(for:)` under `applyDeclaredLayouts`,
            // and `space layout float` walked into the same one.
            let screen = usableScreen(onDisplay: sp.display(of: id))
            sp.setLayout(.float(floatFromWindows(
                t.windows, actuals: conversionFrames(of: t.windows, screen: screen), focus: t.focus
            )), of: id)
        }
    }

    /// Live SLS frames for conversion targets (cheap, no app IPC).
    private func liveFrames(of wids: [WindowID]) -> [WindowID: Frame] {
        var out: [WindowID: Frame] = [:]
        for wid in wids {
            if let f = WorldReader.frame(of: wid) { out[wid] = f }
        }
        return out
    }

    /// The same, with a substitute for any window that is not on a display.
    ///
    /// Converting a space to float remembers every window's live frame as its
    /// floating position. A window that is off every screen — dragged there,
    /// or stranded by an unplugged monitor — would be "restored" to nowhere,
    /// so anything off-display gets a cascaded rect on this space's screen.
    private func conversionFrames(of wids: [WindowID], screen: Frame) -> [WindowID: Frame] {
        let live = liveFrames(of: wids)
        let displays = SpaceControl.displayLayout().map(\.frame)
        var out: [WindowID: Frame] = [:]
        var cascade = 0.0
        for wid in wids {
            if let f = live[wid], displays.contains(where: { $0.intersects(f) }) {
                out[wid] = f
                continue
            }
            out[wid] = Frame(
                x: screen.x + screen.width * 0.1 + cascade,
                y: screen.y + screen.height * 0.1 + cascade,
                width: screen.width * 0.6,
                height: screen.height * 0.6
            )
            cascade += 28
        }
        return out
    }

    private func startConfigWatcher() {
        let dir = Daemon.configFile().deletingLastPathComponent().path
        guard FileManager.default.fileExists(atPath: dir) else { return }
        let watcher = ConfigWatcher(directory: dir) { [weak self] in
            self?.loadConfigFile()
        }
        self.watcher = watcher
        watcher.start()
    }

    // MARK: - Label persistence (by ordinal; sids die on reboot, §5.3)

    static func labelsFile() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/weft/labels.json")
    }

    static func loadLabels() -> [String] {
        guard let data = try? Data(contentsOf: labelsFile()),
              let names = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return names
    }

    private func saveLabels() {
        let sp = readSpaces()
        let names = sp.persistedNames()
        let url = Daemon.labelsFile()
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(names) {
            try? data.write(to: url)
        }
    }

    // MARK: - Layout persistence (by desktop place; SpaceIDs die at logout)
    //
    // `layouts.json` holds, per desktop place (display uuid, position), the
    // layout `space layout` chose — and, for a restart within one boot, the
    // tiling tree and the windows floated by hand, whose ids last as long as
    // the window. A layout from `[[space]] layout` or `default-layout` is
    // already in weft.toml and is not copied here: a second copy would make
    // editing weft.toml stop working. 0.9.21 wrote overrides by number as a
    // bare array; that is read once, on upgrade.

    private struct SavedLayouts: Codable {
        var version = 2
        var boot: Int
        var desktops: [String: SavedDesktop]
        var floating: [WindowID]?
        /// Which window each scratchpad holds. This boot only, like `floating`.
        var scratchpads: [String: Pad]?
        /// Where each was left on screen. Good for any boot.
        var scratchpadPlaces: [String: ScratchpadPlace]?
    }

    static func layoutsFile() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/weft/layouts.json")
    }

    private static func bootTime() -> Int {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int(tv.tv_sec)
    }

    private static func loadLayouts() -> SavedLayouts? {
        guard let data = try? Data(contentsOf: layoutsFile()) else { return nil }
        return try? JSONDecoder().decode(SavedLayouts.self, from: data)
    }

    /// 0.9.21's `layouts.json`: overrides by number, or nil when the file is
    /// not that shape.
    static func loadLegacyOverrides() -> [String]? {
        guard let data = try? Data(contentsOf: layoutsFile()) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    /// Put back which windows were floated by hand, before the first sweep:
    /// that sweep decides what is laid out, and a float it does not know about
    /// is tiled. Only from a file of this boot.
    private func restoreFloating() {
        guard let saved = Self.loadLayouts() else { return }
        core.sync { self.padPlaces = saved.scratchpadPlaces ?? [:] }
        guard saved.boot == Self.bootTime() else { return }
        core.sync {
            self.manualFloat.formUnion(saved.floating ?? [])
            self.pads = saved.scratchpads ?? [:]
        }
    }

    /// Put each desktop's saved layout back, in the first sweep, after the
    /// desktops are numbered: by place, so a logout's new SpaceIDs find them.
    private static func restoreLayouts(_ sp: inout SpaceState) {
        if let saved = loadLayouts() {
            var byKey: [DesktopKey: SavedDesktop] = [:]
            for (k, v) in saved.desktops { if let key = DesktopKey(k) { byKey[key] = v } }
            sp.restore(byKey, trees: saved.boot == bootTime())
        } else if let legacy = loadLegacyOverrides() {
            sp.assignOverrides(kinds: legacy)
        }
    }

    /// Everything `layouts.json` records, taken together so the file never
    /// pairs one moment's trees with another's floats.
    private func layoutsSnapshot() -> LayoutsSnapshot {
        let taken = {
            LayoutsSnapshot(spaces: self.spaces, floating: self.manualFloat, pads: self.pads, places: self.padPlaces)
        }
        return isOnCore() ? taken() : core.sync(execute: taken)
    }

    private struct LayoutsSnapshot {
        var spaces: SpaceState
        var floating: Set<WindowID>
        var pads: [String: Pad]
        var places: [String: ScratchpadPlace]
    }

    private func writeLayouts(_ snapshot: LayoutsSnapshot) {
        let sp = snapshot.spaces
        guard !sp.wsOrder.isEmpty else { return }
        let saved = SavedLayouts(
            boot: Self.bootTime(),
            desktops: Dictionary(uniqueKeysWithValues: sp.persistedLayouts().map { ($0.key.description, $0.value) }),
            floating: snapshot.floating.sorted(),
            scratchpads: snapshot.pads.isEmpty ? nil : snapshot.pads,
            scratchpadPlaces: snapshot.places.isEmpty ? nil : snapshot.places
        )
        let url = Daemon.layoutsFile()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(saved) { try? data.write(to: url, options: .atomic) }
    }

    /// A chosen layout: written now, since it is the user's decision.
    private func saveLayoutOverrides() {
        let snapshot = layoutsSnapshot()
        layoutSaveQueue.async { self.writeLayouts(snapshot) }
    }

    /// Trees and floats: written a second after they last changed, so a burst
    /// of window events is one write and an idle machine writes nothing.
    private func scheduleLayoutSave() {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.pendingLayoutSave?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let snapshot = self.layoutsSnapshot()
                self.layoutSaveQueue.async { self.writeLayouts(snapshot) }
            }
            self.pendingLayoutSave = work
            self.syncQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    // MARK: - 0.9.21's membership.json (read for the migration spread)

    /// The virtual workspaces' windows by number, as 0.9.21 left them. Read,
    /// never written: `weftctl spread` and the first launch move each old
    /// workspace's windows to the desktop with its number (NATIVE.md,
    /// "Migration from 0.9.21").
    struct SavedMembership: Codable {
        var boot: Int
        var workspaces: [[WindowID]]
    }

    static func membershipFile() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/weft/membership.json")
    }

    private func workspaceStatuses(_ sp: SpaceState, _ cfg: ValidatedConfig) -> [SpaceStatus] {
        SpaceStatus.workspaces(
            in: sp,
            declaredLayout: { label in cfg.spaces.first(where: { $0.label == label })?.layout },
            defaultLayout: cfg.general.defaultLayout
        )
    }

    private func handleQuery(_ text: String) -> IPCResponse {
        let parts = text.split(separator: " ").map(String.init)
        // `--no-ax` skips the Accessibility round trip per running app that
        // fills in `bound`. WeftBar fetches the window list on every change
        // and never reads `bound`, so every app on the machine was being woken
        // to answer an AX query on every focus change, for nothing.
        let noAX = parts.count == 3 && parts[2] == "--no-ax"
        guard parts.count == 2 || noAX else {
            return IPCResponse(ok: false, error: "usage: query <displays|spaces|workspaces|windows|world|state|tree|trace|capability|permissions> [--no-ax]")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func emit<T: Encodable>(_ v: T) -> IPCResponse {
            guard let data = try? encoder.encode(v),
                  let str = String(data: data, encoding: .utf8)
            else { return IPCResponse(ok: false, error: "encode failed") }
            return IPCResponse(ok: true, output: str)
        }
        switch parts[1] {
        case "bar-state":
            // WeftBar only needs the daemon's already-authoritative model.
            // Sending it through `query spaces` + `query windows` made every
            // menu refresh perform two complete WindowServer sweeps, including
            // the diagnostic query's AX round trip to every app. The bar polls
            // as a reconnect backstop and also refreshes after events, so that
            // ostensibly harmless UI work could keep WindowServer and several
            // apps busy while the desktop itself was idle.
            let sp = readSpaces()
            let cfg = currentConfig()
            let metadata: (
                pids: [WindowID: Int32],
                apps: [WindowID: String],
                titles: [WindowID: String]
            ) = isOnCore()
                ? (pids, appNames, windowTitles)
                : core.sync { (self.pids, self.appNames, self.windowTitles) }
            var windowSpaces: [WindowID: [SpaceID]] = [:]
            let spaces = workspaceStatuses(sp, cfg)
            for status in spaces {
                for wid in status.windows { windowSpaces[wid, default: []].append(status.id) }
            }
            let windows = windowSpaces.keys.sorted().compactMap { wid -> BarWindowStatus? in
                guard let pid = metadata.pids[wid] else { return nil }
                return BarWindowStatus(
                    id: wid,
                    app: metadata.apps[wid] ?? "?",
                    title: metadata.titles[wid] ?? "",
                    pid: pid,
                    spaces: windowSpaces[wid] ?? []
                )
            }
            // weft's own record of focus, not an Accessibility round trip:
            // this answers every event the bar hears.
            let focused = systemFocusLock.withLock { systemFocusLocked } ?? currentLayout().focus
            let floating = focused.map { wid in
                isOnCore()
                    ? manualFloat.contains(wid) || floatedByVerdict(wid)
                    : core.sync { self.manualFloat.contains(wid) || self.floatedByVerdict(wid) }
            }
            // The glyph: the named desktop's tiles, as fractions of its area.
            var tiles: [BarTile]?
            if let named = BarStateStatus.current(in: spaces, focusedDisplay: focusedDisplayUUID(sp)),
               case .tiling(let tree)? = sp.layout(on: named.id)
            {
                let screen = usableScreen(for: named.id)
                let frames = WeftCore.layout(tree, in: screen, config: tilingConfig())
                let hidden = hiddenStackMembers(in: tree)
                if screen.width > 0, screen.height > 0 {
                    tiles = frames.keys.sorted().compactMap { wid in
                        guard !hidden.contains(wid), let f = frames[wid] else { return nil }
                        return BarTile(
                            id: wid,
                            x: (f.x - screen.x) / screen.width, y: (f.y - screen.y) / screen.height,
                            width: f.width / screen.width, height: f.height / screen.height
                        )
                    }
                }
            }
            return emit(BarStateStatus(
                spaces: spaces, windows: windows,
                focusedDisplay: focusedDisplayUUID(sp), focusedFloating: floating,
                tiles: tiles, focusedWindow: focused, mode: input.currentMode
            ))
        case "trace":
            return emit(Trace.stats())
        case "state":
            let screen = self.usableScreen(for: currentSID())
            let config = tilingConfig()
            switch currentLayout() {
            case .tiling(let tree):
                let frames = layout(tree, in: screen, config: config)
                return emit(StateView(
                    focus: tree.focus,
                    windows: tree.windows.sorted(),
                    screen: screen,
                    frames: frames.sorted(by: { $0.key < $1.key }).map {
                        FrameEntry(id: $0.key, frame: $0.value)
                    }
                ))
            case .float(let fl):
                return emit(StateView(
                    focus: fl.focus,
                    windows: fl.windows.sorted(),
                    screen: screen,
                    frames: fl.remembered.sorted(by: { $0.key < $1.key }).map {
                        FrameEntry(id: $0.key, frame: $0.value)
                    }
                ))
            }
        case "tree":
            switch currentLayout() {
            case .tiling(let tree):
                return emit(TreeView.of(tree.root))
            case .float(let fl):
                return emit(FloatView(order: fl.order, focus: fl.focus))
            }
        case "capability":
            // The private macOS calls this build uses and whether each still
            // does what weft relies on (PrivateAPI.swift).
            return emit(PrivateAPI.report)
        case "workspaces":
            // What Settings draws its display picture from, and what doctor
            // reports: per display, which desktop weft manages, how many
            // others there are, and whether it is paused right now.
            let sp = refreshCurrentDesktops()
            let order = displaysWestToEast()
            let names = Dictionary(uniqueKeysWithValues: SpaceControl.displayIdentities().map { ($0.uuid, $0.name) })
            let displays = order.enumerated().compactMap { i, uuid -> WorkspacesStatus.Display? in
                let desktops = sp.order.filter { sp.displayBySpace[$0] == uuid }
                let current = sp.currentByDisplay[uuid]
                return WorkspacesStatus.Display(
                    uuid: uuid,
                    index: i + 1,
                    managedDesktop: current.flatMap { desktops.firstIndex(of: $0) }.map { $0 + 1 },
                    desktops: desktops.count,
                    paused: sp.isPaused(uuid),
                    showing: current.flatMap { sp.active[$0] }.flatMap { sp.label(of: $0) },
                    name: names[uuid]
                )
            }
            return emit(WorkspacesStatus(workspaces: sp.wsOrder.count, displays: displays))
        case "permissions":
            // The daemon's OWN grants. TCC is per binary, so weftctl and
            // WeftBar asking on their own behalf answer a different question
            // than the one that matters — and both used to, which is how a
            // fully green Setup window sat next to a weftd that could not move
            // a single window.
            //
            // Two separate answers for one pane, deliberately. `ensureTap`,
            // not `tapInstalled`: a query is the one moment we know someone
            // is watching for the answer to change, and the tap only ever
            // changes when something retries it — that is what makes flipping
            // a switch take effect while the Setup window is open. But a live
            // tap does NOT mean the Input Monitoring switch is on: macOS lets
            // an Accessibility-trusted process create an event tap, so
            // reporting the tap AS Input Monitoring told users they had
            // granted something they never touched. The switch gets its own
            // field, read from TCC.
            // The app, not its executable: since 0.9.25 the engine is
            // WeftBar, and the Privacy panes list (and accept) the bundle.
            return emit(DaemonPermissions(
                binary: Bundle.main.bundleIdentifier != nil
                    ? Bundle.main.bundlePath
                    : (Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "weft"),
                accessibility: Permissions.accessibility(),
                inputMonitoring: Permissions.inputMonitoringPreflight(),
                keybindsLive: input.ensureTap(),
                screenRecording: Permissions.screenRecording(),
                stableIdentity: Permissions.hasStableSigningIdentity(),
                needsRestart: !launchedTrusted && Permissions.accessibility()
            ))
        case "displays":
            // Geometry included: "which rect is weft tiling this space into"
            // is the first question a multi-display problem asks, and the raw
            // SLS topology cannot answer it.
            let sp = readSpaces()
            let current = WorldReader.currentSpaces()
            return emit(displaysWestToEast().enumerated().map { i, uuid in
                DisplayStatus(
                    index: i + 1,
                    uuid: uuid,
                    frame: screensLock.withLock { screensByUUID[uuid] } ?? .zero,
                    usable: usableScreen(onDisplay: uuid),
                    spaces: sp.order.filter { sp.displayBySpace[$0] == uuid },
                    currentSpace: current[uuid],
                    focused: sp.focusedDisplay == uuid
                )
            })
        case "windows", "world":
            // Diagnostic path: pays the per-app AX round trip so `bound`
            // reflects the S0 cold-start gap. Never used by the hot paths.
            let world = WorldReader.snapshot(includeAXBinding: !noAX)
            guard parts[1] == "windows" else { return emit(world) }
            // Why each window is or is not tiled, alongside the window. A
            // window weft has quietly decided not to manage is the single
            // hardest thing to debug from outside, and `query windows` was
            // the obvious place to look and the one place that did not say.
            let reasons = core.sync { () -> [WindowID: String] in
                var out: [WindowID: String] = [:]
                for w in world.windows {
                    if self.padName(of: w.id) != nil { out[w.id] = "scratchpad" }
                    else if self.manualFloat.contains(w.id) { out[w.id] = "manual" }
                    else if self.standardWindow[w.id] == false { out[w.id] = "popup" }
                    else if (self.strikes[w.id] ?? 0) >= 2 { out[w.id] = "quirk" }
                    else if self.unmanaged.contains(w.id) { out[w.id] = "rule" }
                }
                return out
            }
            return emit(world.windows.map {
                WindowStatus(
                    id: $0.id, app: $0.app, title: $0.title, pid: $0.pid,
                    spaces: $0.spaces, frame: $0.frame, bound: $0.bound,
                    floating: reasons[$0.id]
                )
            })
        case "spaces":
            // Enriched with labels + our per-space model (daemon only; the
            // local fallback serves raw WindowServer membership). Empty
            // spaces show the DECLARED layout (nothing materialized yet).
            return emit(workspaceStatuses(readSpaces(), currentConfig()))
        default:
            return IPCResponse(ok: false, error: "unknown query \(parts[1])")
        }
    }

    // MARK: - Apply (off-core, ordered)

    /// Dispatch frame writes without waiting for them.
    ///
    /// Frame writes are cross-process AX IPC that can take a second on a
    /// browser or Electron window. Blocking the caller on them made every
    /// keybind pay the slowest app's relayout — a measured 1.2 s
    /// `zoom-fullscreen`. Correctness does not need the wait: writes for one
    /// app go to that app's serial queue, so any raise or later write for the
    /// same window is still ordered behind this one.
    ///
    /// Failure accounting (refuser strikes → auto-float) happens in the
    /// completion, off the caller's thread.
    private func applyFrames(_ frames: [WindowID: Frame], force: Bool = false) {
        dispatchPrecondition(condition: .notOnQueue(core))
        // A window its app keeps taking out of this very slot is left where
        // the app wants it (`settleMoves`); a different slot is written, and
        // ends the truce.
        let frames: [WindowID: Frame] = heldLock.withLock {
            guard !appHeld.isEmpty else { return frames }
            var out = frames
            for (wid, slot) in appHeld {
                guard let f = frames[wid] else { continue }
                if f == slot { out.removeValue(forKey: wid) } else { appHeld.removeValue(forKey: wid) }
            }
            return out
        }
        guard !frames.isEmpty, !missionControlOpen else { return }
        applier.apply(frames: frames, pids: allPids(), force: force) { [weak self] result in
            guard let self else { return }
            self.noteApplyFailures(result)
            // A window would not go as small as its tile: lay its desktop out
            // again around the floor it showed, once, instead of leaving it
            // hanging off the screen or over its neighbour.
            if result.minimumsChanged {
                self.syncQueue.async { self.applyDesktops(showing: Set(frames.keys)) }
            }
        }
    }

    /// The tiling config with every window's learned minimum size in it.
    private func tilingConfig(_ general: GeneralConfig? = nil) -> TilingConfig {
        var config = (general ?? currentConfig().general).asTilingConfig()
        config.minimums = applier.learnedMinimums()
        return config
    }

    /// Drop every strike-based exclusion. Windows the *rules* float
    /// (manage=false) and windows the user floated by hand are untouched —
    /// those are decisions, not verdicts.
    /// `refresh [reset]`: put everything back in order (Shuttle's Refresh
    /// Layout). Forgets closed windows and quirks, re-reads the displays and
    /// every desktop, drops the truce with apps that kept a window out of its
    /// slot, and writes every visible tile again — forced, so an app that
    /// quietly disagrees with the WindowServer is told. `reset` also evens out
    /// every split on the showing desktops and leaves zoom-fullscreen.
    private func refresh(reset: Bool) -> IPCResponse {
        let held = heldLock.withLock { () -> Int in
            defer { appHeld.removeAll(); selfMoves.removeAll() }
            return appHeld.count
        }
        forgiveQuirks()
        refreshScreens()
        syncFromSnapshot()
        let sp = readSpaces()
        let showing = sp.visibleSpaces
        if reset {
            updateSpaces { s in
                for sid in showing {
                    if case .tiling(let was)? = s.layout(on: sid) {
                        var t = was.balanced()
                        t.fullscreen = nil
                        s.setLayout(.tiling(t), on: sid)
                        noteEdit(on: sid, from: was, to: t)
                    }
                }
            }
            scheduleLayoutSave()
        }
        let current = readSpaces().currentSpace
        var windows = 0
        for sid in showing {
            windows += readSpaces().layout(on: sid)?.windows.count ?? 0
            applySpaceLayout(sid, raiseFocus: sid == current, force: true)
        }
        bus.emit(stateChangedEvent())
        var out = "refreshed \(windows) window(s) on \(showing.count) desktop(s)"
        if held > 0 { out += ", \(held) put back that their app had kept elsewhere" }
        if reset { out += ", splits evened out" }
        fputs("weftd: \(out)\n", stderr)
        return IPCResponse(ok: true, output: out)
    }

    private func forgiveQuirks() {
        core.sync {
            let ignored = self.standardWindow.filter { !$0.value }.count
            guard !self.strikes.isEmpty || ignored > 0 else { return }
            fputs("weftd: forgiving \(self.strikes.count) quirked and \(ignored) unrecognised window(s)\n", stderr)
            self.strikes.removeAll()
            // Re-ask about windows judged "not a real window". The judgement is
            // a heuristic over AX visibility; an app that was slow once should
            // not be shut out for the life of the daemon with no way back.
            self.standardWindow = self.standardWindow.filter { $0.value }
            self.unbindableSince.removeAll()
        }
    }

    /// Refuser strikes: two *consecutive* failures → auto-float (quirk).
    ///
    /// Consecutive, not cumulative. Counting failures forever and never
    /// forgiving them made one bad moment permanent: a window that timed out
    /// twice — an app mid-relaunch, or every window at once while
    /// Accessibility was missing — was excluded from the layout for the life
    /// of the daemon. And because excluded windows are never sent frames, they
    /// could never succeed, so nothing could ever clear the count. `space
    /// layout` and `retile` could not rescue them either; only killing weftd
    /// could. A window that takes a frame now is working now.
    private func noteApplyFailures(_ result: AXApplier.ApplyResult) {
        if !result.appliedIDs.isEmpty {
            core.sync {
                for wid in result.appliedIDs { self.strikes.removeValue(forKey: wid) }
            }
        }
        guard !result.failedIDs.isEmpty else { return }
        // With the actual fault, not a guess. "frame-set failed for [238,
        // 1603] (app ignored/timeout)" named a cause it had never checked,
        // and it was the wrong one — every failure looked identical whether
        // the app was fighting back or the WindowServer had refused the move.
        let detail = result.failedIDs.map { wid -> String in
            let why = result.failureReasons[wid].map(String.init(describing:)) ?? "unknown"
            return "\(wid): \(why)"
        }.joined(separator: "; ")
        fputs("weftd: frame-set failed — \(detail)\n", stderr)
        // Without Accessibility EVERY write fails, so strike accounting would
        // auto-float the entire desktop within two sweeps and keep it floated
        // after the grant arrives. A blanket denial is not evidence about any
        // particular app. Seen live on a fresh install, where the grant is on
        // the build path and not yet on the installed binary.
        guard AXIsProcessTrusted() else {
            fputs("weftd: ignoring failures — Accessibility not granted for this binary\n", stderr)
            return
        }
        // A frame that did not land on a hidden desktop is no verdict on the
        // app: some leave a window they are not showing where it is. Every
        // showing desktop is laid out, so the write is made again when it
        // shows. Counted, two of them floated for good a window that was only
        // waiting for its desktop to show.
        let sp = readSpaces()
        let hidden = Set(result.failedIDs.filter { wid in
            sp.workspace(holding: wid).map { sp.showingDisplay(of: $0) == nil } ?? false
        })
        core.sync {
            for wid in result.failedIDs where !hidden.contains(wid) {
                // A window with no AX element is not refusing anything — it is
                // not reachable *yet*. A newborn window spends its first few
                // sweeps like that, and the creation ladder sweeps it several
                // times in that window, so counting these would auto-float a
                // perfectly ordinary new window before it ever had a chance.
                // One that stays unreachable is judged by the unbindable
                // timer in the sweep instead, which is the check built for it.
                if case .noAXElement? = result.failureReasons[wid] { continue }
                let n = (self.strikes[wid] ?? 0) + 1
                self.strikes[wid] = n
                if n == 2 {
                    fputs("weftd: auto-floating \(wid) (frame-set refused twice — quirk)\n", stderr)
                }
            }
        }
    }

    /// Front stack members after frame writes, in order. M3: AX raise
    /// (SLSOrderWindow needs a privileged connection — rc=1000 from here —
    /// so the µs fast path waits for weft-sa in M4). An AX raise is z-order
    /// only (no resize), ~0.12ms p50, and focus follows the member anyway.
    /// Windows with no stack chain hide nothing and are skipped — except
    /// float focus, which is always raised so it stays visible.
    private func raiseFronts(_ wids: [WindowID]) {
        dispatchPrecondition(condition: .notOnQueue(core))
        guard !wids.isEmpty else { return }
        let applier = self.applier
        let pids = allPids()
        let current = currentLayout()
        let targets: [(WindowID, Int32)] = wids.compactMap { wid in
            guard let pid = pids[wid] else { return nil }
            switch current {
            case .tiling(let tree):
                // A window the tree has never heard of is a float, or one a
                // rule unmanaged, sitting over the tiles. It is the one window
                // on a tiled desktop that raising is *for*: tiles do not
                // overlap each other, so they hide nothing and need no raise,
                // while a float focused from a keybind or the switcher came
                // forward in every sense except the visible one — focused,
                // taking key input, and still behind the tile it overlaps.
                if !tree.windows.contains(wid) { return (wid, pid) }
                guard let root = tree.root,
                      stackChain(root: root, containing: wid) != nil
                else { return nil }
                return (wid, pid)
            case .float:
                // No stacking here — the focused window just needs fronting.
                return (wid, pid)
            }
        }
        guard !targets.isEmpty else { return }
        // Async: ordering against pending frame writes is already guaranteed
        // by the per-pid serial queues, and waiting here meant a focus change
        // sat behind the slowest app's relayout.
        for (wid, pid) in targets {
            applier.raise(wid, pid: pid)
        }
    }

    private func stateChangedEvent() -> DaemonEvent {
        let layout = currentLayout()
        let sp = readSpaces()
        func label(_ uuid: String?) -> String? {
            uuid.flatMap { sp.currentByDisplay[$0] }.flatMap { sp.active[$0] }.flatMap { sp.workspaces[$0]?.label }
        }
        return DaemonEvent(
            kind: .stateChanged, focus: layout.focus, windows: layout.windows.sorted(),
            workspace: label(focusedDisplayUUID(sp)), showing: sp.displays.compactMap(label)
        )
    }

    private func describe() -> String {
        let layout = currentLayout()
        return "\(layout.kind.rawValue) focus=\(layout.focus.map(String.init) ?? "none") windows=\(layout.windows.sorted())"
    }

    /// Apply one space's layout. Tiling writes frames + raises; float never
    /// positions — it only fronts the focused window.
    ///
    /// `stealFocus=false` (default, all background/sync paths): raise-only,
    /// no app activation, no mouse warp, no windowFocused emit. Activation is
    /// what yanked Spaces around on every sync — `NSApp.activate` pulls the
    /// target app's space forward. Only explicit user focus verbs pass true.
    ///
    /// `raiseFocus=false` drops even the raise. Needed for a space that is
    /// visible on *another display*: raising a window there hands that
    /// display the active menu bar, which turned `move display` — a move that
    /// is not supposed to follow — into a display switch.
    ///
    /// `force` skips the apply-path diff, for a caller that has been moving
    /// windows with `SLSMoveWindow` and needs each app told where it ended up.
    private func applySpaceLayout(
        _ sid: SpaceID, stealFocus: Bool = false, raiseFocus: Bool = true, force: Bool = false
    ) {
        // A display that is showing another macOS desktop or a fullscreen
        // space gets nothing written to it: its managed desktop's windows are
        // not on screen, and anything that is belongs to macOS.
        if let display = readSpaces().displayBySpace[sid], readSpaces().isPaused(display) { return }
        let screen = self.usableScreen(for: sid)
        let config = tilingConfig()
        guard let spaceLayout = readSpaces().layout(on: sid) else { return }
        switch spaceLayout {
        case .tiling(let tree):
            let frames = Trace.time("layout", detail: "\(tree.windows.count) window(s)") {
                layout(tree, in: screen, config: config)
            }
            applyFrames(frames, force: force)
            // Do not raise the tree's focus over a float the user is actually
            // in. `tree.focus` is the last *tile* that had focus, and it
            // survives focus moving to a window no layout owns — so every
            // background sweep pushed that tile back in front of the float,
            // which is why a floating window would not stay on top however
            // many times it was clicked. An explicit focus verb still raises:
            // that is the user asking for this tile, not a sweep guessing.
            if let focus = tree.focus, raiseFocus, stealFocus || !focusIsUnmanaged() {
                raiseFronts([focus])
                if stealFocus, let pid = pid(of: focus) {
                    focusAndWarp(window: focus, pid: pid)
                }
            }
        case .float(let fl):
            // Never position floats: everything here is the user's own
            // arrangement. Front the focused one so focus changes stay
            // visible, and leave the rest alone.
            if let focus = fl.focus, let pid = pid(of: focus), raiseFocus {
                if stealFocus {
                    focusAndWarp(window: focus, pid: pid)
                } else {
                    applier.raise(focus, pid: pid)
                }
            }
        }
        refreshDividerZones()
    }

    private func applyCurrentSpace() {
        if let sid = currentSID() {
            applySpaceLayout(sid)
        }
    }

    /// Bundle id for a pid, cached (immutable per pid; empty = none).
    /// Reached from the core queue, the sync queue and the bus queue, so the
    /// cache carries its own lock rather than relying on the caller's.
    private func bundleID(for pid: Int32) -> String? {
        if let cached = bundleLock.withLock({ bundleCache[pid] }) {
            return cached.isEmpty ? nil : cached
        }
        let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        bundleLock.withLock { bundleCache[pid] = b }
        return b.isEmpty ? nil : b
    }

    /// Space-placement rule, attempted once per window lifetime: the same
    /// move `space move-window` makes, following only when
    /// `follow-space-rules` says so. Returns whether the window moved.
    @discardableResult
    private func attemptRuleMove(
        wid: WindowID, app: String, targetWsID: WorkspaceID, label: String
    ) -> Bool {
        if readSpaces().workspace(holding: wid) == targetWsID { return true }
        let placed = moveWindow(
            wid, toWorkspace: targetWsID, follow: currentConfig().general.followSpaceRules
        )
        if placed.ok {
            fputs("weftd: rule placed \(app) (\(wid)) on \(label)\n", stderr)
        } else {
            fputs("weftd: rule cannot place \(app) (\(wid)) on \(label): \(placed.error ?? "?")\n", stderr)
        }
        return placed.ok
    }

    /// Put back any managed window that has ended up off every display.
    ///
    /// This used to be scroll's cleanup — the strip hid columns by moving them
    /// to `minX - 5000`, and a crash between hiding one and showing it again
    /// stranded a window its own app believed was on screen. The strip is
    /// gone, and so is the only thing weft did that could strand a window on
    /// purpose. What is left is the case that was always possible: a window
    /// dragged off the side, or left behind by a display that was unplugged
    /// while it was there. Same symptom, same fix — and now it is a recovery
    /// verb rather than a garbage collector, which is why it is in `usage()`.
    private func rescue() -> String {
        let displays = SpaceControl.displayLayout().map { $0.frame }
        guard !displays.isEmpty else { return "rescue: no display" }
        var healed = 0
        var stranded: [WindowID] = []
        let frames = currentVisibleFrames()
        let pids = allPids()
        for wid in pids.keys.sorted() {
            guard let f = WorldReader.frame(of: wid) else { continue }
            // Off *every* display, not merely partly off one: a window the
            // user has deliberately nudged past an edge is not debris.
            guard !displays.contains(where: { $0.intersects(f) }) else { continue }
            guard let target = frames[wid], let pid = pids[wid] else {
                stranded.append(wid)
                continue
            }
            if applier.restore(wid, pid: pid, to: target) {
                healed += 1
            } else {
                stranded.append(wid)
            }
        }
        return "rescue: healed=\(healed) stranded=\(stranded)"
    }

    /// Computed frames for the current space; float shows the remembered
    /// user frames. Uses usableScreen (menu bar/Dock/reserve excluded) — the
    /// raw `screen` rect here previously disagreed with applySpaceLayout by
    /// the reserve height, so rescue/query placed windows under the bar.
    private func currentVisibleFrames() -> [WindowID: Frame] {
        let screen = self.usableScreen(for: currentSID())
        let config = tilingConfig()
        switch currentLayout() {
        case .tiling(let tree):
            return layout(tree, in: screen, config: config)
        case .float(let fl):
            return fl.remembered
        }
    }
}

private struct FrameEntry: Codable, Sendable {
    var id: WindowID
    var frame: Frame
}

private struct StateView: Codable, Sendable {
    var focus: WindowID?
    var windows: [WindowID]
    var screen: Frame
    var frames: [FrameEntry]
}

private struct DaemonPermissions: Codable, Sendable {
    /// The path the user must add in System Settings — not weftctl's, not
    /// WeftBar's. Shown verbatim so it can be pasted or revealed in Finder.
    var binary: String
    var accessibility: Bool
    /// The Input Monitoring switch itself, as TCC has it. Says nothing about
    /// whether keybinds work — see `keybindsLive` for that.
    var inputMonitoring: Bool
    /// The live event tap: what keybinds and mouse gestures actually run on.
    /// It can be up with `inputMonitoring` off (Accessibility covers it), and
    /// down with it on (a tap that failed and has not been retried), so the
    /// two are reported apart and never collapsed into one checkmark.
    var keybindsLive: Bool
    var screenRecording: Bool
    /// Whether a rebuild will keep these grants — see
    /// `Permissions.hasStableSigningIdentity()`. False means any switch that
    /// reads as on in System Settings may be granting nothing.
    var stableIdentity: Bool
    /// Accessibility was granted *after* this process started, so its AX
    /// connections are stale and nothing will work until it is restarted.
    /// The one thing weft cannot fix for itself, and the one thing it can
    /// reliably ask for.
    var needsRestart: Bool
    /// Functional readiness, not a count of switches. Screen Recording is in
    /// here because without it `kCGWindowName` is redacted for every window
    /// weftd does not own — titles come back empty and every title-matching
    /// rule silently stops matching.
    var allGranted: Bool {
        accessibility && keybindsLive && screenRecording && !needsRestart
    }
}

private struct DisplayStatus: Codable, Sendable {
    var index: Int
    var uuid: String
    /// Menu bar and Dock already excluded.
    var frame: Frame
    /// `frame` minus the config reserve — what layouts actually tile into.
    var usable: Frame
    var spaces: [SpaceID]
    var currentSpace: SpaceID?
    var focused: Bool
}

private struct FloatView: Codable, Sendable {
    var order: [WindowID]
    var focus: WindowID?
}

/// Locked box for crossing the apply completion (which is @Sendable) back
/// onto the handler thread.
private final class ApplyResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = AXApplier.ApplyResult(applied: 0, skipped: 0, errors: 0)

    var value: AXApplier.ApplyResult {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// What the held switcher asks of whoever draws it.
public enum SwitcherUpdate: Sendable {
    case begin(SwitcherModel)
    case key(SwitcherInput)
}

// MARK: - Host

/// The engine, hosted inside WeftBar.app.
///
/// weft used to be two programs: `weftd`, a launchd daemon that tiled and ran
/// the keybinds, and WeftBar, the menu-bar app that talked to it over the
/// socket. Since 0.9.25 they are one app, as Shuttle is: the engine runs in
/// WeftBar's process, on WeftBar's run loop, with WeftBar's permissions. The
/// socket stays — `weftctl` and the menu still speak it — but there is one
/// thing to install, one row in each Privacy pane, and one thing to quit.
public final class WeftEngine: @unchecked Sendable {
    private let daemon: Daemon
    private let server: IPCServer
    private var signalSources: [DispatchSourceSignal] = []
    private let stopLock = NSLock()
    private var stopped = false

    /// Where the engine writes its log when it is not attached to a terminal.
    public static var logURL: URL { WeftService.logURL }

    private init(daemon: Daemon, server: IPCServer) {
        self.daemon = daemon
        self.server = server
    }

    /// Start the engine: config, observers, the socket, the first sweep.
    /// Call once, on the main thread, after `NSApplication` exists — the
    /// engine's NSWorkspace notifications and display callbacks arrive on the
    /// main run loop, which the app runs. Nil when there is no display.
    @MainActor
    public static func start() -> WeftEngine? {
        ignoreSIGPIPE()
        redirectLogIfDetached()
        setlinebuf(stderr)

        // First line of every run, so a log someone sends back names the
        // build that produced it.
        fputs("weftd: \(WeftVersion.full) starting in WeftBar (pid \(ProcessInfo.processInfo.processIdentifier))\n", stderr)

        // `WEFT_PUBLIC_ONLY=1`: run as if this macOS had none of the private
        // calls, to exercise every public fallback on purpose.
        if PublicPaths.publicOnlyRequested {
            let n = PublicPaths.disablePrivateSymbols()
            fputs("weftd: WEFT_PUBLIC_ONLY — \(n) private symbols turned off; public paths only\n", stderr)
        }
        let privateAPI = PrivateAPI.report
        fputs("weftd: \(privateAPI.macOS) — \(privateAPI.summary)\n", stderr)
        if let lost = privateAPI.missing.first(where: { PrivateAPI.essential.contains($0) }) {
            fputs("weftd: \(lost) is missing on this macOS — windows cannot be tiled until weft is updated\n", stderr)
        }
        if !Permissions.accessibility() {
            fputs("weftd: accessibility permission missing\n", stderr)
        }

        guard let daemon = Daemon() else { return nil }
        let path = IPCPaths.socketPath()
        fputs("weftd: listening on \(path)\n", stderr)
        let server = IPCServer(path: path) { line, conn in
            daemon.handle(line: line, conn: conn)
        }
        // The accept loop blocks; it gets a thread of its own so the main
        // run loop stays free for the notifications the engine lives on.
        DispatchQueue.global(qos: .userInitiated).async {
            server.run()
        }
        let engine = WeftEngine(daemon: daemon, server: server)
        engine.installSignalHandlers()
        // After the listener is up, so `weftctl` finds a socket rather than
        // a refused connection while the first sweep runs.
        daemon.start()
        return engine
    }

    /// Save the layouts and put back anything weft holds. Idempotent: the
    /// app calls it on quit, and a signal may get there first.
    public func stop() {
        let first: Bool = stopLock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        fputs("weftd: stopping\n", stderr)
        daemon.stop()
    }

    /// Run a command line as if it came from the socket (`weftctl` syntax),
    /// without a round trip. For the menu: the reply is the error, if any.
    public func post(_ command: String) {
        daemon.postCommand(command)
    }

    // MARK: The window switcher (WeftBar draws it)

    /// Take the switcher's keys: called in order, off the main thread.
    public func onSwitcher(_ handler: @escaping @Sendable (SwitcherUpdate) -> Void) {
        daemon.setSwitcherHandler(handler)
    }

    /// Every window, minimised and hidden ones too. Off the main thread.
    public func switcherWindows() -> SwitcherModel {
        let (entries, current) = daemon.switcherWindows(scope: .all, includeAway: true)
        return SwitcherModel(entries: entries, current: current)
    }

    /// The switcher closed without its key being let go.
    public func releaseSwitcherKeys() { daemon.releaseSwitcherKeys() }

    public func switchTo(_ wid: WindowID) { daemon.postSwitch(to: wid) }

    /// SIGTERM is how launchd stops a service (`weftctl service stop`,
    /// logout): save, then go. Through the app, so AppKit tears down too.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                fputs("weftd: caught signal \(sig), exiting\n", stderr)
                self?.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// A Finder- or launchd-started app has nowhere useful for stderr, and
    /// stderr is the engine's log: `weftctl logs` and a bug report read it
    /// from `logURL`. A terminal run (`swift run weft-bar`) keeps it on
    /// screen.
    private static func redirectLogIfDetached() {
        guard isatty(STDERR_FILENO) == 0 else { return }
        try? FileManager.default.createDirectory(at: WeftService.logDirectory, withIntermediateDirectories: true)
        // Keep the file from growing for ever: start a fresh one past 5 MB,
        // keeping the previous run's as `.1`.
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 5_000_000 {
            let old = logURL.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logURL, to: old)
        }
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        dup2(fd, STDERR_FILENO)
        dup2(fd, STDOUT_FILENO)
        close(fd)
    }
}
