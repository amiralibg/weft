import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkyLightShim
import WeftCore

/// M2: AX apply path. Every rule from DESIGN §5.2 lives here:
///
/// - 0.15s messaging timeout on every app element at creation.
/// - One serial queue per pid: a hung app stalls only its own queue.
/// - Frame-set protocol: setPosition → setSize → verify POSITION with
///   SLSGetWindowBounds (0.03ms, no app IPC) → correction setPosition if off
///   by >1pt. Position is the verdict; size drift inside `sizeSlop` is app
///   constraint (cell-snapping terminals), recorded as-settled, never a
///   failure. S1 showed corrections fire ~53% of the time.
/// - Diff before write; sub-pixel position deltas + size drift dropped.
/// - Echo suppression: every write records the expected frame + epoch so the
///   observers (M2b) can drop our own AXWindowMoved/Resized notifications.
///
/// Never called on the core queue — the daemon fans mutations out here and the
/// per-pid queues do the blocking IPC.
public final class AXApplier: @unchecked Sendable {
    private let lock = NSLock()
    private var queues: [Int32: DispatchQueue] = [:]
    private var appElements: [Int32: AXUIElement] = [:]
    private var windowElements: [WindowID: AXUIElement] = [:]
    private var lastApplied: [WindowID: Frame] = [:]
    /// The frame last asked of each window and accepted (position landed),
    /// whatever size it settled at — what `isSettled` needs to tell an app
    /// that snapped from a change nobody has written yet.
    private var lastTarget: [WindowID: Frame] = [:]
    private var expectedFrame: [WindowID: Frame] = [:]
    private var expectedAt: [WindowID: Date] = [:]
    private var epoch: [WindowID: UInt64] = [:]
    private var epochCounter: UInt64 = 0
    /// pid → process name, for trace output only.
    private var appNameCache: [Int32: String] = [:]
    /// pid → bundle id, for the enhanced-UI exemption only.
    private var bundleIDCache: [Int32: String] = [:]
    /// Bundle ids whose `AXEnhancedUserInterface` is left alone (config).
    private var enhancedUIExempt: Set<String> = []
    /// The newest write claimed for each window, and the frame it targets.
    ///
    /// A close fires an apply straight away and then two sweeps behind it,
    /// each of which recomputes the same frames. While the first write is
    /// still queued behind a slow app, the WindowServer does not yet show the
    /// new size, so the entry diff cannot tell the sweeps' writes are
    /// redundant — and every one of them was another full relayout of a
    /// Chromium window. An identical target already in flight is dropped at
    /// entry; a different one supersedes it, and the stale write is skipped
    /// when its turn comes rather than performed and immediately undone.
    private var inFlight: [WindowID: (gen: UInt64, frame: Frame)] = [:]
    /// The smallest size each window has settled at when asked for less
    /// (`noteMinimum`), and whether that changed since the last apply
    /// finished — the layout around it is then out of date.
    private var minimums: [WindowID: WindowMinimum] = [:]
    private var minimumsChanged = false
    private var writeGenCounter: UInt64 = 0
    /// How long our own writes suppress observer echoes. After this the
    /// expected frame expires so a later user drag that lands near an old
    /// target is NOT mistaken for our echo (previous code never expired).
    private let echoTTL: TimeInterval = 2.0
    /// Max position deviation that still counts as "frame-set succeeded".
    /// Position is the verdict: SLS read-back is ground truth.
    private let verifyTolerance: Double = 2.0
    /// Size slop for grid-snapping apps (Ghostty/Alacritty/kitty snap to cell
    /// multiples and can legally land a few px off the request). Size drift
    /// inside this is app constraint, NOT refusal — never a failure, never a
    /// strike. Only position failure fails.
    private let sizeSlop: Double = 8.0
    /// How long an Accessibility write may take to show before it counts as
    /// refused (see the verify step of `setFrameOnQueue`).
    private let lateApplyWait: TimeInterval = 0.15
    private let cid: SLConnectionID
    /// App activation only. Separate from the per-pid AX queues so a slow
    /// `activate()` never delays that app's frame writes (see `focusWindow`).
    private let activateQueue = DispatchQueue(label: "weft.ax.activate", qos: .userInitiated)
    /// Latest-wins backpressure for the AX size writes of a drag.
    private let resizeLock = NSLock()
    private var pendingResizes: [(wid: WindowID, frame: Frame, pid: Int32)]?
    private var resizeInFlight = false
    private let dragQueue = DispatchQueue(label: "weft.ax.drag", qos: .userInteractive)
    /// Placement animations (LiveAnimator's doc is the whole story): the real
    /// windows glide into their slots. Default off — config turns it on.
    public let liveAnimator = LiveAnimator()
    /// The newest in-between frame of a glide waiting to be written, per
    /// window, and the windows whose app queue is already draining them.
    private var liveFrames: [WindowID: (pid: Int32, frame: Frame)] = [:]
    private var liveDraining: Set<WindowID> = []
    /// Until when a gliding window's moved/resized notifications are ours.
    /// Each in-between frame arrives late and is already stale by the time
    /// the observer reads the window, so matching it against one expected
    /// frame would read our own glide back as the user dragging.
    private var gliding: [WindowID: Date] = [:]
    private let glideEchoTail: TimeInterval = 0.35

    public init() {
        self.cid = SLSMainConnectionID()
        liveAnimator.post = { [unowned self] wid, pid, frame in self.postLiveFrame(wid, pid: pid, frame) }
    }

    // MARK: - Binding

    /// Capture AX elements for the given windows. Must be called while the
    /// windows are on the active space (S0) — typically right after discovery
    /// or on window-created events. Rebinds are cheap and idempotent.
    public func bind(windows: [(wid: WindowID, pid: Int32)]) {
        // Only apps with something still unbound.
        //
        // This runs at the end of every world sweep, and sweeps fire on every
        // window creation, focus change and space switch. Enumerating AX
        // windows is a cross-process round trip per app with a 0.15s timeout
        // each, taken synchronously on the queue that also applies frames —
        // so re-binding fifteen already-bound apps was, on every event, the
        // single most expensive thing weft did, for nothing. A window's AX
        // element does not change under us while the window lives; the only
        // ones worth asking about are the ones we have never resolved, and
        // the ones `forgetElement` dropped because the app replaced them.
        let unbound: [(wid: WindowID, pid: Int32)] = lock.withLock {
            windows.filter { windowElements[$0.wid] == nil }
        }
        let pids = Set(unbound.map { $0.pid })
        guard !pids.isEmpty else { return }
        lock.withLock {
            for pid in pids where queues[pid] == nil {
                queues[pid] = DispatchQueue(label: "weft.ax.\(pid)")
            }
        }
        // Fan out, do not walk. Each app's enumeration is a cross-process
        // round trip with a 0.15 s ceiling, and this used to take them one
        // after another on the caller's thread: fifteen apps that each spend
        // 40 ms is 600 ms of nothing happening, and on a cold start — where
        // every app is unbound at once — it is the largest single component
        // of "weft takes ages to come up". Apps are independent, the queues
        // are already per-pid, so the only reason it was serial was the
        // `.sync`. Wait for the whole set, not for each one in turn.
        let group = DispatchGroup()
        for pid in pids {
            let appEl = appElement(for: pid)
            // Enumerate windows on a per-pid queue so a wedged app can't
            // stall binding for everyone else.
            queue(for: pid).async(group: group) {
                var found: [(WindowID, AXUIElement)] = []
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(
                    appEl, kAXWindowsAttribute as CFString, &value
                ) == .success, let elements = value as? [AXUIElement] {
                    for el in elements {
                        if let wid = PublicPaths.windowID(of: el) {
                            found.append((wid, el))
                        }
                    }
                }
                for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                    var singleVal: CFTypeRef?
                    if AXUIElementCopyAttributeValue(appEl, attr as CFString, &singleVal) == .success,
                       let el = singleVal as! AXUIElement? {
                        if let wid = PublicPaths.windowID(of: el) {
                            found.append((wid, el))
                        }
                    }
                }
                self.lock.withLock {
                    for (wid, el) in found {
                        self.windowElements[wid] = el
                    }
                }
            }
        }
        // Bounded, so a single wedged app cannot hold up a sweep for longer
        // than one app's timeout: the ones that answered are bound, and the
        // one that did not is asked again on the next sweep (this is
        // idempotent, and `unbound` above means the cost is only ever paid
        // for windows still missing an element).
        _ = group.wait(timeout: .now() + 0.4)
        // Windows whose pid wasn't enumerable keep their old binding, if any.
    }

    /// Why a window is not tileable. `nil` from `classify` means "cannot
    /// tell"; a value here means "asked, and the answer is no".
    public enum NotTileable: String, Error, Sendable {
        /// AX subrole is a dialog, a sheet, a popover, a system panel —
        /// anything that is not `AXStandardWindow`.
        case subrole
        /// In the Dock. True only for now, so never an answer to keep.
        case minimized
        /// The app refuses to resize this window. A fixed-size window cannot
        /// take a tile: it keeps its own size, sits in the middle of a slot
        /// the layout reserved for it, and pushes every real window aside for
        /// nothing. Mattermost's in-call widget is exactly this.
        case fixedSize
        /// No title-bar buttons at all — no close, no minimise, no
        /// full-screen: a panel wearing a standard subrole. Only trusted for
        /// small windows, where a false positive costs little and a false
        /// negative is very visible.
        case panelChrome
        /// `AXModal`: a sign-in, passkey or permission prompt.
        case modal
        /// Small, and neither minimisable nor able to go full screen — a
        /// dialog's title bar on a window reporting the standard subrole.
        case dialogChrome
    }

    /// Is this a real, tileable window?
    ///
    /// The CGWindowList filter (layer 0, both dimensions over 100px) is not
    /// enough on its own, and neither is the subrole alone:
    ///
    /// - A menu-bar extra's panel — Stats, iStat, a Now Playing popover — is
    ///   a layer-0 window bigger than 100x100, so weft tiled it and pushed
    ///   the user's real windows aside. Its subrole is `AXSystemDialog`,
    ///   `AXUnknown` or similar, so the subrole test catches it.
    /// - An Electron popup — Mattermost's floating call widget, a Slack huddle
    ///   window — reports `AXStandardWindow` and is caught by nothing. It is
    ///   fixed-size, though, and a window that will not resize cannot be
    ///   tiled: given a slot it keeps its own 470x180, ignores the frame, and
    ///   the layout has silently given a quarter of the screen to a badge.
    ///
    /// So: standard subrole AND resizable AND (for small windows) real window
    /// chrome. Anything else floats.
    ///
    /// nil means "cannot tell" — the app is not AX-enumerable right now (the
    /// window may be on another space, S0). Callers must treat nil as "not
    /// yet classified" and ask again, never as "not tileable": answering no
    /// on a cold read would silently unmanage every window on an unvisited
    /// space.
    ///
    /// One batch of AX reads on the app's own queue, and the caller is
    /// expected to cache the answer for the window's lifetime. Never call
    /// this from the core queue.
    public func classify(wid: WindowID, pid: Int32) -> Result<Void, NotTileable>? {
        if deadElement(wid) { forgetElement(wid) }
        var element: AXUIElement? = lock.withLock { windowElements[wid] }
        if element == nil {
            bind(windows: [(wid: wid, pid: pid)])
            element = lock.withLock { windowElements[wid] }
        }
        guard let el = element else { return nil }
        return onQueue(for: pid) { self.classifyOnQueue(el: el, wid: wid) }
    }

    /// The AX reads behind `classify`. Caller must already be on `wid`'s app
    /// queue.
    private func classifyOnQueue(el: AXUIElement, wid: WindowID) -> Result<Void, NotTileable>? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                el, kAXSubroleAttribute as CFString, &value
            ) == .success, let subrole = value as? String else { return nil }
            guard subrole == (kAXStandardWindowSubrole as String) else {
                // Every window in the Dock says it is a dialog.
                var minimized: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXMinimizedAttribute as CFString, &minimized) == .success,
                   (minimized as? NSNumber)?.boolValue == true
                { return .failure(.minimized) }
                return .failure(.subrole)
            }
            // A window the app will not let us resize cannot hold a tile.
            var sizeSettable: DarwinBoolean = false
            guard AXUIElementIsAttributeSettable(
                el, kAXSizeAttribute as CFString, &sizeSettable
            ) == .success else { return nil }
            guard sizeSettable.boolValue else { return .failure(.fixedSize) }
            // Chrome check (`WindowChrome`). A real document window can be
            // minimised, can go full screen, or both. A sign-in or passkey
            // prompt, a permission dialog, a floating widget that has talked
            // its way past the two tests above can do neither, and a modal
            // window says so outright. Size-bounded, because a legitimately
            // chromeless window (a game, a kiosk view) is always large.
            var bounds = CGRect.zero
            guard Self.readBounds(wid, &bounds) == 0 else { return .success(()) }
            func element(_ attr: String) -> AXUIElement? {
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
                      let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
                else { return nil }
                return (ref as! AXUIElement)
            }
            func bool(_ e: AXUIElement, _ attr: String) -> Bool? {
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, attr as CFString, &ref) == .success else { return nil }
                return (ref as? NSNumber)?.boolValue
            }
            let minimize = element(kAXMinimizeButtonAttribute)
            let chrome = WindowChrome(
                width: bounds.width, height: bounds.height,
                hasClose: element(kAXCloseButtonAttribute) != nil,
                // A button AX cannot say is enabled counts as working.
                canMinimize: minimize.map { bool($0, kAXEnabledAttribute) ?? true } ?? false,
                hasFullScreen: element(kAXFullScreenButtonAttribute) != nil,
                modal: bool(el, kAXModalAttribute) ?? false
            )
            switch chrome.verdict {
            case .window: return .success(())
            case .modal: return .failure(.modal)
            case .dialog: return .failure(.dialogChrome)
            case .panel: return .failure(.panelChrome)
            }
    }

    /// `classify` for a whole sweep at once, one pass per app instead of one
    /// per window.
    ///
    /// Cold start asks this about every window on the desktop, and the
    /// single-window version answers them strictly in turn: each answer is a
    /// handful of AX round trips, so thirty windows across a dozen apps spent
    /// most of a second in a loop before a single tile was written. Grouping
    /// by pid keeps the per-app serialisation that protects a wedged app's
    /// neighbours, and runs the apps against each other.
    ///
    /// Same contract as `classify`: a missing key means "cannot tell yet".
    public func classifyBatch(
        _ windows: [(wid: WindowID, pid: Int32)]
    ) -> [WindowID: Result<Void, NotTileable>] {
        guard !windows.isEmpty else { return [:] }
        bind(windows: windows)
        let grouped = Dictionary(grouping: windows, by: { $0.pid })
        let sink = VerdictSink()
        let group = DispatchGroup()
        for (pid, items) in grouped {
            queue(for: pid).async(group: group) {
                for item in items {
                    guard let el = self.lock.withLock({ self.windowElements[item.wid] })
                        ?? self.resolveElement(for: item.wid, pid: pid)
                    else { continue }
                    if let verdict = self.classifyOnQueue(el: el, wid: item.wid) {
                        sink.put(item.wid, verdict)
                    }
                }
            }
        }
        // One app's whole ceiling, not one per window. Anything still
        // unanswered stays unclassified and is asked again next sweep, which
        // is exactly what a nil from `classify` already meant.
        _ = group.wait(timeout: .now() + 0.5)
        return sink.all()
    }

    /// Drop every cached entry for windows that no longer exist. Without this
    /// `windowElements`, `lastApplied`, `expectedFrame` and `epoch` grew for
    /// the life of the daemon, and a recycled window id inherited a dead
    /// element plus a stale "expected" frame that silently suppressed the new
    /// window's move notifications.
    public func forget(keeping live: Set<WindowID>) {
        lock.withLock {
            windowElements = windowElements.filter { live.contains($0.key) }
            lastApplied = lastApplied.filter { live.contains($0.key) }
            lastTarget = lastTarget.filter { live.contains($0.key) }
            expectedFrame = expectedFrame.filter { live.contains($0.key) }
            expectedAt = expectedAt.filter { live.contains($0.key) }
            epoch = epoch.filter { live.contains($0.key) }
            minimums = minimums.filter { live.contains($0.key) }
        }
    }

    /// Drop what is held for one window whose AX element went away while
    /// its window number lives on. An app that keeps a closed window to show
    /// again — Linear, closed with the red button — hands the reopened
    /// window a new element; writes to the old one fail, and two failures
    /// floated the window for good.
    public func forgetElement(_ wid: WindowID) {
        lock.withLock {
            windowElements.removeValue(forKey: wid)
            lastApplied.removeValue(forKey: wid)
            lastTarget.removeValue(forKey: wid)
            expectedFrame.removeValue(forKey: wid)
            expectedAt.removeValue(forKey: wid)
        }
    }

    /// The held element for `wid`, if its app has since destroyed it.
    private func deadElement(_ wid: WindowID) -> Bool {
        guard let el = lock.withLock({ windowElements[wid] }) else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    /// Drop the frame writes still waiting on an app's queue for these
    /// windows. Each one is skipped when its turn comes, as a superseded write
    /// is (see `inFlight`).
    ///
    /// For windows about to be hidden. A write queued behind a slow app lands
    /// after the park and puts the window back on screen, in a workspace that
    /// is no longer showing. A write the app is already handling cannot be
    /// taken back; the daemon's re-hide pass catches that one.
    public func cancelWrites(for wids: [WindowID]) {
        lock.withLock { for wid in wids { inFlight.removeValue(forKey: wid) } }
    }

    /// Release the per-pid queue and app element for a terminated process.
    public func forgetApp(pid: Int32) {
        lock.withLock {
            queues.removeValue(forKey: pid)
            appElements.removeValue(forKey: pid)
            appNameCache.removeValue(forKey: pid)
            bundleIDCache.removeValue(forKey: pid)
        }
    }

    // MARK: - Apply

    /// Why one window refused its frame.
    ///
    /// The log line used to guess — every failure was reported as "app
    /// ignored/timeout", which is one of four quite different faults and was
    /// the wrong one often enough to send a diagnosis down the wrong path.
    /// The frame-set protocol knows exactly which step it failed at; it just
    /// was not saying.
    public enum FailureReason: Sendable, CustomStringConvertible {
        /// `SLSMoveWindow` refused. The window is another app's and the
        /// WindowServer connection was not allowed to move it.
        case windowServerRefused(Int32)
        /// No AX element for the window, and the SLS-only path did not land.
        case noAXElement
        /// The bounds read back after the move failed outright.
        case boundsUnreadable
        /// The move was accepted, the window is not where it was put — an app
        /// enforcing its own geometry, or one that ignored the message.
        case positionRejected(want: CGPoint, got: CGPoint)

        public var description: String {
            switch self {
            case .windowServerRefused(let status):
                return "WindowServer refused the move (SLSMoveWindow \(status))"
            case .noAXElement:
                return "no AX element and the WindowServer move did not land"
            case .boundsUnreadable:
                return "could not read the window's bounds back"
            case .positionRejected(let want, let got):
                return String(
                    format: "app kept its own position (wanted %.0f,%.0f — got %.0f,%.0f)",
                    want.x, want.y, got.x, got.y
                )
            }
        }
    }

    public struct ApplyResult: Sendable {
        public var applied: Int
        public var skipped: Int
        public var errors: Int
        /// Windows whose frame-set failed (even after one retry) — the
        /// screen disagrees with computed layout for these. Callers log them.
        public var failedIDs: [WindowID]
        /// Windows that took the frame. Needed so a caller keeping failure
        /// counts can forgive a window that starts cooperating again — a
        /// count that only ever rises turns one bad moment into a permanent
        /// verdict.
        public var appliedIDs: [WindowID]
        /// Why each entry in `failedIDs` failed, from the last attempt.
        public var failureReasons: [WindowID: FailureReason]
        /// A window's learned minimum size changed during this apply: the
        /// frames just written were laid out without it.
        public var minimumsChanged = false

        public init(
            applied: Int, skipped: Int, errors: Int,
            failedIDs: [WindowID] = [], appliedIDs: [WindowID] = [],
            failureReasons: [WindowID: FailureReason] = [:]
        ) {
            self.applied = applied
            self.skipped = skipped
            self.errors = errors
            self.failedIDs = failedIDs
            self.appliedIDs = appliedIDs
            self.failureReasons = failureReasons
        }
    }

    /// Apply target frames. Calls completion off the core queue when every
    /// per-pid queue has drained. Reads geometry only via SLS, never AX.
    /// `force` skips the "already there" diff.
    ///
    /// Needed by anything that has been moving windows with `SLSMoveWindow`
    /// — a border drag. Those leave every window physically at
    /// its target and the app still believing the position it had before the
    /// gesture started (S2), so the diff sees nothing to do, the AX write
    /// that would resync the app never happens, and the desync the SLS fast
    /// path is only supposed to hold for the length of a gesture becomes
    /// permanent: popovers, sheets and drag origins anchor to a stale origin
    /// for the life of the window.
    public func apply(
        frames: [WindowID: Frame],
        pids: [WindowID: Int32],
        force: Bool = false,
        completion: (@Sendable (ApplyResult) -> Void)? = nil
    ) {
        // Diff against actual physical frame on entry so we do not skip
        // out-of-sync windows. Position must match tightly; size gets slop
        // for cell-snapping terminals (else every sync rewrites a settled
        // 5px-snapped window — churn that looked like "moving by itself").
        // Read geometry first, take the lock second. These are SLS calls —
        // cheap, but there is one per window, and doing them inside the lock
        // meant a drag's diff pass blocked every per-pid queue that wanted to
        // record a result at the same time.
        let tTotal = Trace.start("apply.total")
        let tDiff = Trace.start("apply.diff")
        var settled: [WindowID: Frame] = [:]
        var todo: [(wid: WindowID, frame: Frame, pid: Int32)] = []
        let (asked, pending) = lock.withLock { (lastTarget, inFlight) }
        for (wid, frame) in frames {
            guard let pid = pids[wid] else { continue }
            // A window already where this asks is settled — unless an older
            // write for somewhere else is still queued for it. That write
            // would run after this pass and carry the window off to a slot
            // it no longer has (swap twice quickly: the second swap found
            // the window still home, skipped it, and the first swap's write
            // landed anyway). Claiming it below supersedes the stale write.
            let staleWrite = pending[wid].map { !framesEqual($0.frame, frame, tolerance: 0.5) } ?? false
            if !force, !staleWrite,
               let actual = WorldReader.frame(of: wid),
               isSettled(actual, at: frame, lastTarget: asked[wid], sizeSlop: sizeSlop)
            {
                settled[wid] = actual
                continue
            }
            todo.append((wid, frame, pid))
        }
        tDiff.end()
        if !settled.isEmpty {
            lock.withLock { for (wid, f) in settled { lastApplied[wid] = f } }
        }
        // Claim each write; drop the ones whose identical target is already
        // on its way (see `inFlight`).
        let requested = todo.count
        var claimed: [WindowID: UInt64] = [:]
        lock.withLock {
            todo = todo.filter { item in
                if let pending = inFlight[item.wid],
                   framesEqual(pending.frame, item.frame, tolerance: 0.5)
                {
                    return false
                }
                writeGenCounter += 1
                inFlight[item.wid] = (writeGenCounter, item.frame)
                claimed[item.wid] = writeGenCounter
                return true
            }
        }
        let gens = claimed
        let alreadyQueued = requested - todo.count
        let written = todo.count
        let detail = alreadyQueued > 0
            ? "\(written) window(s), \(alreadyQueued) already in flight"
            : "\(written) window(s)"
        guard !todo.isEmpty else {
            tTotal.end(detail: alreadyQueued > 0 ? "\(alreadyQueued) already in flight" : "all settled")
            completion?(ApplyResult(applied: 0, skipped: frames.count, errors: 0))
            return
        }
        // Which writes glide (`LiveAnimator`): the windows that are on screen
        // and really moving within one display, plus any already mid-glide,
        // whose springs are retargeted. Everything else is written at once.
        let glides = glidePlan(todo)
        let instant = todo.filter { glides[$0.wid] == nil }
        Trace.time("apply.commit") { commitPositions(instant) }
        let group = DispatchGroup()
        let counter = Counter()
        // The full frame-set protocol for one window, on its app's queue.
        let land: @Sendable ((wid: WindowID, frame: Frame, pid: Int32)) -> Void = { item in
            let gen = gens[item.wid]
            // Superseded while it waited: a newer apply claimed this window,
            // and its write is behind this one on the same serial queue (or
            // waits on the same spring). Performing this one would be a
            // relayout the app throws away a moment later.
            guard self.lock.withLock({ self.inFlight[item.wid]?.gen == gen }) else { return }
            // One immediate retry: transient timeouts (Gecko relayout,
            // JetBrains) are the common failure, not dead apps — the 0.15s
            // messaging timeout bounds both.
            var reason = self.setFrameOnQueue(item.frame, wid: item.wid, pid: item.pid)
            if reason != nil {
                // The app may have replaced the window's element (closed and
                // reopened it): the retry resolves the new one instead of
                // writing to the dead one again.
                if self.deadElement(item.wid) { self.forgetElement(item.wid) }
                reason = self.setFrameOnQueue(item.frame, wid: item.wid, pid: item.pid)
            }
            counter.add(reason: reason, wid: item.wid)
            self.lock.withLock {
                if self.inFlight[item.wid]?.gen == gen {
                    self.inFlight.removeValue(forKey: item.wid)
                }
            }
        }
        for (pid, items) in Dictionary(grouping: instant, by: { $0.pid }) {
            group.enter()
            queue(for: pid).async {
                self.withEnhancedUIOff(pid: pid) { for item in items { land(item) } }
                group.leave()
            }
        }
        for item in todo {
            guard let from = glides[item.wid] else { continue }
            group.enter()
            let settle: @Sendable () -> Void = {
                self.queue(for: item.pid).async {
                    self.withEnhancedUIOff(pid: item.pid) { land(item) }
                    group.leave()
                }
            }
            if !liveAnimator.animate(item.wid, pid: item.pid, from: from, to: Self.rect(item.frame), onSettle: settle) {
                settle()
            }
        }
        group.notify(queue: .global(qos: .utility)) {
            let (a, e, failed, ok, reasons) = counter.snapshot()
            tTotal.end(detail: detail)
            var result = ApplyResult(
                applied: a,
                skipped: frames.count - written,
                errors: e,
                failedIDs: failed.sorted(),
                appliedIDs: ok.sorted(),
                failureReasons: reasons
            )
            result.minimumsChanged = self.lock.withLock {
                defer { self.minimumsChanged = false }
                return self.minimumsChanged
            }
            completion?(result)
        }
    }

    /// Position-only apply, for the frames of an interactive drag.
    ///
    /// The full frame-set protocol is the right thing for a settled layout and
    /// the wrong thing for a gesture. Per window it costs an SLS move, an AX
    /// position write, an AX size write, an SLS read-back and — about half the
    /// time — a correction write, all of it serialised behind the app. A mouse
    /// reports every 8 ms; two or three apps' worth of that does not fit, so
    /// the drag falls behind the cursor and keeps going after the button
    /// comes up.
    ///
    /// During a drag almost nothing actually changes size. Moving a bsp
    /// divider *translates* the windows on the far side of it — the same
    /// size, a different origin. So: every target position goes out in one
    /// WindowServer transaction (atomic, no app IPC, and all the windows land
    /// on the same compositor frame instead of arriving one by one), and only
    /// the windows whose size genuinely changed pay for an AX write. No
    /// read-back, no correction: the settle pass at the end of the drag runs
    /// the full protocol and fixes anything that drifted.
    public func applyDragFrames(frames: [WindowID: Frame], pids: [WindowID: Int32]) {
        guard !frames.isEmpty else { return }
        // A drag moves the windows under the cursor; a glide still running
        // from the placement before it would fight the hand. Its landing
        // writes are dropped too (they would put the window back in its old
        // slot mid-drag): the settle at the end of the drag lands everything.
        if frames.keys.contains(where: liveAnimator.isAnimating) {
            lock.withLock { for wid in frames.keys { inFlight.removeValue(forKey: wid) } }
            liveAnimator.finishAll()
        }
        var resizes: [(wid: WindowID, frame: Frame, pid: Int32)] = []
        // Without a WindowServer move that lands, positions go the slow way
        // with the sizes, through Accessibility.
        let slsMoves = PrivateAPI.otherAppsMovesProven
        let transaction = slsMoves ? SLSTransactionCreate(cid) : nil
        var moved = false
        for (wid, frame) in frames {
            var pre = CGRect.zero
            let readable = Self.readBounds(wid, &pre) == 0
            let needsMove = !readable
                || abs(pre.minX - frame.x) > 0.5 || abs(pre.minY - frame.y) > 0.5
            let needsResize = !readable
                || abs(pre.width - frame.width) > 0.5 || abs(pre.height - frame.height) > 0.5
            if needsMove, let transaction {
                SLSTransactionMoveWindowWithGroup(
                    transaction, wid, CGPoint(x: frame.x, y: frame.y)
                )
                moved = true
            }
            if needsResize || (needsMove && !slsMoves), let pid = pids[wid] {
                resizes.append((wid, frame, pid))
            }
        }
        // `SLSTransactionCreate` is annotated CF_RETURNS_RETAINED in the shim,
        // so ARC releases it — which matters here, where one leak is one leak
        // per mouse event.
        if let transaction, moved { SLSTransactionCommit(transaction, 0) }
        // Record the expectation for every window we touched, so the observer
        // does not read our own drag back as the user moving windows.
        lock.withLock {
            for (wid, frame) in frames {
                epochCounter += 1
                epoch[wid] = epochCounter
                expectedFrame[wid] = frame
                expectedAt[wid] = Date()
                lastApplied[wid] = frame
                lastTarget[wid] = frame
            }
        }
        // Resizes are the expensive half and get their own backpressure: the
        // positions above go out on every single mouse event, because they
        // cost nothing, while at most one batch of AX size writes is ever in
        // flight and the newest batch replaces any that were waiting. Holding
        // the *positions* back behind a slow app — which a single coalescer
        // over the whole frame set does — is what made a drag lag behind the
        // cursor even when only one window was actually changing size.
        guard !resizes.isEmpty else { return }
        let start: Bool = resizeLock.withLock {
            pendingResizes = resizes
            guard !resizeInFlight else { return false }
            resizeInFlight = true
            return true
        }
        if start { drainResizes() }
    }

    private func drainResizes() {
        let batch: [(wid: WindowID, frame: Frame, pid: Int32)]? = resizeLock.withLock {
            let next = pendingResizes
            pendingResizes = nil
            if next == nil { resizeInFlight = false }
            return next
        }
        guard let batch else { return }
        let group = DispatchGroup()
        for (pid, items) in Dictionary(grouping: batch, by: { $0.pid }) {
            queue(for: pid).async(group: group) {
                self.withEnhancedUIOff(pid: pid) {
                    for item in items {
                        guard let el = self.resolveElement(for: item.wid, pid: pid) else { continue }
                        var size = CGSize(width: item.frame.width, height: item.frame.height)
                        // A move-only item (no WindowServer move) is already
                        // the right size; a size write would relayout it.
                        var pre = CGRect.zero
                        let sameSize = Self.readBounds(item.wid, &pre) == 0
                            && abs(pre.width - size.width) <= 0.5 && abs(pre.height - size.height) <= 0.5
                        if !sameSize, let v = AXValueCreate(.cgSize, &size) {
                            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
                        }
                        // An app that grows from its top-left corner ends up
                        // in the right place already; one that does not needs
                        // the origin restating, and that is WindowServer-local
                        // when the WindowServer move lands.
                        var origin = CGPoint(x: item.frame.x, y: item.frame.y)
                        if PrivateAPI.otherAppsMovesProven {
                            SLSMoveWindow(self.cid, item.wid, &origin)
                        } else if let v = AXValueCreate(.cgPoint, &origin) {
                            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
                        }
                    }
                }
            }
        }
        group.notify(queue: dragQueue) { [weak self] in self?.drainResizes() }
    }

    /// Where each gliding write starts from, keyed by window: the ones on
    /// screen that move at least 2pt and stay on their display, and any window
    /// already gliding (its spring is retargeted, `from` unused). Empty with
    /// animations off or under Reduce Motion. A window on another desktop is
    /// not seen moving, and a cross-display move through Accessibility in
    /// small steps would be clamped by every display edge it meets.
    private func glidePlan(_ todo: [(wid: WindowID, frame: Frame, pid: Int32)]) -> [WindowID: CGRect] {
        guard liveAnimator.enabled, !todo.isEmpty,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else { return [:] }
        let onScreen = WorldReader.onScreenWindowIDs()
        let displays = Self.activeDisplays()
        var out: [WindowID: CGRect] = [:]
        for item in todo {
            var pre = CGRect.zero
            guard onScreen.contains(item.wid), Self.readBounds(item.wid, &pre) == 0 else { continue }
            if liveAnimator.isAnimating(item.wid) {
                out[item.wid] = pre
                continue
            }
            let to = Self.rect(item.frame)
            guard LiveAnimator.distance(pre, to) >= 2,
                  let d = Self.display(of: pre, in: displays), Self.display(of: to, in: displays) == d
            else { continue }
            out[item.wid] = pre
        }
        return out
    }

    static func rect(_ f: Frame) -> CGRect {
        CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
    }

    static func activeDisplays() -> [CGRect] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    /// Index of the display holding `r`'s centre, else the first it touches.
    static func display(of r: CGRect, in displays: [CGRect]) -> Int? {
        let centre = CGPoint(x: r.midX, y: r.midY)
        return displays.firstIndex { $0.contains(centre) } ?? displays.firstIndex { $0.intersects(r) }
    }

    /// One in-between frame of a glide (`LiveAnimator`). It replaces any frame
    /// still waiting for the window, and the app's queue starts draining if it
    /// is not already: a slow app gets fewer, newer frames, never a backlog.
    private func postLiveFrame(_ wid: WindowID, pid: Int32, _ frame: Frame) {
        let start: Bool = lock.withLock {
            liveFrames[wid] = (pid, frame)
            gliding[wid] = Date().addingTimeInterval(glideEchoTail)
            return liveDraining.insert(wid).inserted
        }
        guard start else { return }
        queue(for: pid).async { self.drainLive(wid, pid: pid) }
    }

    /// Runs on the app's queue until no in-between frame waits for `wid`. No
    /// read-back and no correction: the protocol write when the spring
    /// settles does that once, for the frame that matters.
    private func drainLive(_ wid: WindowID, pid: Int32) {
        guard let el = resolveElement(for: wid, pid: pid) else {
            lock.withLock {
                liveFrames.removeValue(forKey: wid)
                liveDraining.remove(wid)
            }
            return
        }
        withEnhancedUIOff(pid: pid) {
            while true {
                let next: Frame? = lock.withLock {
                    let f = liveFrames.removeValue(forKey: wid)?.frame
                    if f == nil { liveDraining.remove(wid) }
                    return f
                }
                guard let frame = next else { return }
                var pre = CGRect.zero
                let readable = Self.readBounds(wid, &pre) == 0
                let resize = !readable
                    || abs(pre.width - frame.width) > 0.5 || abs(pre.height - frame.height) > 0.5
                let order: AXWriteOrder = readable && resize
                    ? axWriteOrder(from: Frame(x: pre.minX, y: pre.minY, width: pre.width, height: pre.height), to: frame)
                    : .positionThenSize
                func size() {
                    guard resize else { return }
                    var s = CGSize(width: frame.width, height: frame.height)
                    if let v = AXValueCreate(.cgSize, &s) {
                        AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
                    }
                }
                func position() {
                    var p = CGPoint(x: frame.x, y: frame.y)
                    // Until a move is proven this is also the check, which the
                    // first step long enough to show anything settles.
                    if PrivateAPI.moveOtherAppsWindow(cid, wid, to: p) == 0, PrivateAPI.otherAppsMovesProven { return }
                    if let v = AXValueCreate(.cgPoint, &p) {
                        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
                    }
                }
                switch order {
                case .positionThenSize: position(); size()
                case .sizeThenPosition: size(); position()
                }
            }
        }
    }

    /// Put every window at its target position in one WindowServer commit.
    ///
    /// Called before the per-app AX writes of a normal apply so a retile
    /// reads as one movement rather than a ripple: without it each window
    /// moves on whatever frame its app's queue got to, and a four-window
    /// space visibly rearranges in stages.
    private func commitPositions(_ items: [(wid: WindowID, frame: Frame, pid: Int32)]) {
        guard items.count > 1, PrivateAPI.otherAppsMovesProven,
              let transaction = SLSTransactionCreate(cid)
        else { return }
        for item in items {
            SLSTransactionMoveWindowWithGroup(
                transaction, item.wid, CGPoint(x: item.frame.x, y: item.frame.y)
            )
        }
        SLSTransactionCommit(transaction, 0)
    }

    /// Raise a window (focus) via AX + app activation.
    ///
    /// Activation runs on its own queue, never the app's AX queue.
    /// `NSRunningApplication.activate()` blocks inside
    /// `_yieldToApplication` for as long as the target app takes to come
    /// forward, and parking that on the per-pid AX queue put it at the head of
    /// the line in front of every subsequent frame write for that app —
    /// measured as a 1.2 s `zoom-fullscreen`.
    /// Bring an app forward without naming a window: macOS gives key status
    /// to the app's own choice, or none. On the activation queue, for the
    /// reason `focusWindow` gives.
    public func activate(pid: Int32) {
        activateQueue.async {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
    }

    public func focusWindow(_ wid: WindowID, pid: Int32) {
        queue(for: pid).async {
            // Resolve, do not merely look up. The cache is populated as a side
            // effect of writing a frame, so a window that has never been laid
            // out — a brand new one, or one whose frame-set failed — had no
            // entry, and focusing it did nothing whatsoever: no raise, no
            // attribute write, silently.
            let el: AXUIElement? = self.resolveElement(for: wid, pid: pid)
            if let el {
                Self.makeFocused(el)
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
            // Activate AFTER the attribute writes, not alongside them.
            //
            // These used to go out on two independent queues, so `activate()`
            // routinely won the race — and activating an app makes macOS
            // restore that app's *own* idea of its key window, undoing the
            // AXMain write that had just named a different one. Focusing the
            // second of two windows in the same app therefore left the app
            // focused on the first, which is what anything tracking real focus
            // (JankyBorders, sketchybar) then drew.
            self.activateQueue.async {
                NSRunningApplication(processIdentifier: pid)?.activate()
            }
        }
    }

    /// Tell the *app* which of its windows is now the focused one.
    ///
    /// `AXRaise` changes z-order and `activate()` brings the app forward, but
    /// neither tells the application anything: its `AXFocusedWindow` stays
    /// whatever it was. Focusing the second of two Ghostty windows therefore
    /// raised the right window and then activated the app onto the *old* one —
    /// weft's own focus and the system's disagreed, `mouse-follows-focus`
    /// warped to a window that was not focused, and anything tracking the real
    /// focused window (JankyBorders, sketchybar) drew its highlight around the
    /// previous window and stayed there. It looked like a borders bug. It was
    /// two missing attribute writes.
    ///
    /// `AXMain` is the one that moves the app's notion of its front window;
    /// `AXFocused` moves keyboard focus. Both, in that order, before the raise.
    private static func makeFocused(_ el: AXUIElement) {
        AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    /// AX raise: z-order only, and nothing else.
    ///
    /// It used to write `AXMain`/`AXFocused` and activate the app as well,
    /// which made it a focus change wearing the name of a z-order change —
    /// and this is what every background sweep calls. `applySpaceLayout`
    /// raises the focused tile of the visible space on each sweep, so weft
    /// re-asserted its own idea of focus several times a second. While that
    /// idea was right it was invisible; the moment it was stale — a click on
    /// another app's window, which produces no AX focus notification — the
    /// sweep yanked focus back off the window the user had just clicked, over
    /// to the one weft still believed in, often on the other display.
    ///
    /// Callers that mean "focus this" call `focusWindow`, which does all
    /// three. Every path that wants the window merely in front now gets
    /// exactly that.
    ///
    /// Ordering is still exact: frame writes and raises for one window go to
    /// the same per-pid serial queue, so a raise enqueued after an apply runs
    /// after it. The previous version was `q.sync` wrapped in another
    /// `applyQueue.sync`, which made every focus change wait out the slowest
    /// pending frame write.
    public func raise(_ wid: WindowID, pid: Int32) {
        queue(for: pid).async {
            guard let el = self.resolveElement(for: wid, pid: pid) else { return }
            AXUIElementPerformAction(el, kAXRaiseAction as CFString)
        }
    }

    /// Blocking raise. Only for callers that must observe the new z-order
    /// before returning; the command path uses `raise` instead.
    public func raiseSync(_ wid: WindowID, pid: Int32) {
        onQueue(for: pid) {
            let el: AXUIElement? = self.lock.withLock { self.windowElements[wid] }
            if let el {
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
        }
        activateQueue.async {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
    }

    // MARK: - Rescue

    /// A window's bounds, as `SLSGetWindowBounds` returns them — 0 on success
    /// — falling back to the public window list when that call is gone, so
    /// the verify step works on the public path too.
    static func readBounds(_ wid: WindowID, _ out: inout CGRect) -> Int32 {
        guard let r = WorldReader.windowBounds(cid: WorldReader.cid, wid: wid) else { return 1 }
        out = r
        return 0
    }

    /// Put a window at `frame` through Accessibility and wait for the answer.
    /// The public way to park one, when the WindowServer move is not there.
    @discardableResult
    public func placeSynchronously(_ wid: WindowID, pid: Int32, at frame: Frame) -> Bool {
        guard resolveElement(for: wid, pid: pid) != nil else { return false }
        var ok = false
        onQueue(for: pid) { ok = self.setFrameOnQueue(frame, wid: wid, pid: pid) == nil }
        return ok
    }

    /// Minimise a window to the Dock, or bring it back out. Waits for the app.
    @discardableResult
    public func setMinimized(_ wid: WindowID, pid: Int32, _ minimized: Bool) -> Bool {
        guard let el = resolveElement(for: wid, pid: pid) else { return false }
        var ok = false
        onQueue(for: pid) {
            ok = AXUIElementSetAttributeValue(
                el, kAXMinimizedAttribute as CFString, minimized ? kCFBooleanTrue : kCFBooleanFalse
            ) == .success
        }
        return ok
    }

    /// A window's frame as its app has it. The WindowServer's lags a write
    /// just made through Accessibility, and reads as the app refusing it.
    public func appFrame(_ wid: WindowID, pid: Int32) -> Frame? {
        guard let el = resolveElement(for: wid, pid: pid) else { return nil }
        return onQueue(for: pid) { PublicPaths.axFrame(el) }
    }

    /// Whether a window is in the Dock.
    public func isMinimized(_ wid: WindowID, pid: Int32) -> Bool {
        guard let el = resolveElement(for: wid, pid: pid) else { return false }
        var value: CFTypeRef?
        onQueue(for: pid) { AXUIElementCopyAttributeValue(el, kAXMinimizedAttribute as CFString, &value) }
        return (value as? NSNumber)?.boolValue == true
    }

    /// Bring a window that is off every display back to a real frame.
    ///
    /// The nudge protocol (S4). An SLS move puts the window back where the
    /// WindowServer is concerned, but the app still believes the position it
    /// had before it went missing — so writing that same position through AX
    /// is a no-op, and the window stays where it is. Writing a *different*
    /// position first, then the real target, is what makes the app move.
    ///
    /// Synchronous on the app's queue, because the only caller is `rescue`
    /// and it reports what it managed to fix.
    @discardableResult
    public func restore(_ wid: WindowID, pid: Int32, to frame: Frame) -> Bool {
        // Without a WindowServer move that lands, the nudge below does the
        // whole job.
        if PrivateAPI.canMoveOtherAppsWindows {
            var p = CGPoint(x: frame.x, y: frame.y)
            guard SLSMoveWindow(cid, wid, &p) == 0 else { return false }
        }
        // Resolve, do not merely look up — the same trap `focusWindow`
        // documents. The cache is filled as a side effect of writing a frame,
        // and a window that has been off screen is by definition one nothing
        // has written a frame for lately, so a cache miss here failed the
        // rescue outright and left the window exactly where it was.
        guard resolveElement(for: wid, pid: pid) != nil else { return false }
        var ok = false
        onQueue(for: pid) {
            let nudge = Frame(x: frame.x + 5, y: frame.y + 5, width: frame.width, height: frame.height)
            _ = self.setFrameOnQueue(nudge, wid: wid, pid: pid)
            ok = self.setFrameOnQueue(frame, wid: wid, pid: pid) == nil
        }
        return ok
    }

    // MARK: - Echo suppression (for observers, M2b)

    /// True if this notification frame matches what we just wrote — drop it.
    /// Expires after `echoTTL` so stale targets never suppress real user moves.
    public func isEcho(wid: WindowID, frame: Frame) -> Bool {
        lock.withLock {
            if let until = gliding[wid] {
                if Date() < until { return true }
                gliding.removeValue(forKey: wid)
            }
            guard let exp = expectedFrame[wid], let at = expectedAt[wid] else { return false }
            guard Date().timeIntervalSince(at) <= echoTTL else {
                expectedFrame.removeValue(forKey: wid)
                expectedAt.removeValue(forKey: wid)
                return false
            }
            return framesEqual(exp, frame, tolerance: 1.0)
        }
    }

    public func currentEpoch(wid: WindowID) -> UInt64? {
        lock.withLock { epoch[wid] }
    }

    private func resolveElement(for wid: WindowID, pid: Int32) -> AXUIElement? {
        if let el = lock.withLock({ windowElements[wid] }) {
            return el
        }
        let appEl = appElement(for: pid)
        // 1. Standard windows attribute
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
           let elements = value as? [AXUIElement] {
            for el in elements {
                if let w = PublicPaths.windowID(of: el) {
                    lock.withLock { windowElements[WindowID(w)] = el }
                    if WindowID(w) == wid {
                        return el
                    }
                }
            }
        }
        // 2. Fallbacks for apps (like Ghostty/Electron) that expose windows via MainWindow/FocusedWindow
        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var singleVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, attr as CFString, &singleVal) == .success,
               let el = singleVal as! AXUIElement? {
                if let w = PublicPaths.windowID(of: el) {
                    lock.withLock { windowElements[WindowID(w)] = el }
                    if WindowID(w) == wid {
                        return el
                    }
                }
            }
        }
        return nil
    }

    /// Process name for a pid, cached. Only ever used as trace `detail`, so
    /// a miss is cosmetic — but the lookup is a `NSRunningApplication`
    /// round trip and this runs on the write path, so it happens once per app.
    private func appName(for pid: Int32) -> String {
        if let cached = lock.withLock({ appNameCache[pid] }) { return cached }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        lock.withLock { appNameCache[pid] = name }
        return name
    }

    /// Whether weft holds an AX element for this window — i.e. whether a
    /// frame write to it can be more than a WindowServer-only move.
    public func isBound(_ wid: WindowID) -> Bool {
        lock.withLock { windowElements[wid] != nil }
    }

    /// A window's title, read through Accessibility.
    ///
    /// The window list's `kCGWindowName` is redacted to an empty string for
    /// every other process unless Screen Recording is granted — and macOS does
    /// not list an unbundled binary like weftd under Screen Recording at all,
    /// so on a normal install that grant has to be added by hand or not at
    /// all. AX has the same string and asks a permission weft already needs.
    ///
    /// Only ever called for a window whose title came back empty, so the
    /// round trip is paid for the windows that need it and no others.
    public func title(of wid: WindowID) -> String? {
        guard let el = lock.withLock({ windowElements[wid] }) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &value) == .success,
              let title = value as? String, !title.isEmpty
        else { return nil }
        return title
    }

    /// The app's AX element, created once per pid with the 0.15 s ceiling
    /// every cross-process call here relies on.
    private func appElement(for pid: Int32) -> AXUIElement {
        lock.withLock {
            if let el = appElements[pid] { return el }
            let el = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(el, 0.15)
            appElements[pid] = el
            return el
        }
    }

    /// Config: bundle ids whose `AXEnhancedUserInterface` is left alone.
    public func setEnhancedUIExempt(_ ids: Set<String>) {
        lock.withLock { enhancedUIExempt = ids }
    }

    private func isEnhancedUIExempt(pid: Int32) -> Bool {
        let (exempt, cached) = lock.withLock { (enhancedUIExempt, bundleIDCache[pid]) }
        guard !exempt.isEmpty else { return false }
        if let cached { return exempt.contains(cached) }
        let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        lock.withLock { bundleIDCache[pid] = id }
        return exempt.contains(id)
    }

    /// Run a batch of frame writes with the app's `AXEnhancedUserInterface`
    /// switched off, and put it back afterwards.
    ///
    /// Chromium and Electron turn that attribute on the moment an
    /// accessibility client enumerates their windows — which weft does at
    /// bind — and with it on, a size write goes through the app's animated
    /// relayout path. That is the single largest term in `ax.size` for those
    /// apps, and it is why yabai does the same. The attribute is per app, so
    /// the toggle wraps a whole per-pid batch: one read, and two writes only
    /// when it was actually on.
    ///
    /// It is always restored — an assistive tool that relies on it gets it
    /// back as soon as the batch lands — and `enhanced-ui-exempt` skips the
    /// toggle entirely for an app that cannot tolerate even that.
    private func withEnhancedUIOff(pid: Int32, _ body: () -> Void) {
        guard !isEnhancedUIExempt(pid: pid) else { return body() }
        let appEl = appElement(for: pid)
        let attr = "AXEnhancedUserInterface" as CFString
        var value: CFTypeRef?
        let wasOn = AXUIElementCopyAttributeValue(appEl, attr, &value) == .success
            && (value as? NSNumber)?.boolValue == true
        guard wasOn else { return body() }
        AXUIElementSetAttributeValue(appEl, attr, kCFBooleanFalse)
        defer { AXUIElementSetAttributeValue(appEl, attr, kCFBooleanTrue) }
        body()
    }

    // MARK: - Frame-set protocol (runs on a per-pid queue)

    /// nil on success, otherwise why it failed.
    @discardableResult
    private func setFrameOnQueue(_ frame: Frame, wid: WindowID, pid: Int32) -> FailureReason? {
        let target = CGPoint(x: frame.x, y: frame.y)
        // 1. Instant compositor positioning via SkyLight — while this launch
        // still trusts it with another app's window (PrivateAPI).
        let slsStatus = PrivateAPI.moveOtherAppsWindow(cid, wid, to: target)
        let slsOK = (slsStatus == 0)

        // 2. Resolve AX element for size + positioning notifications
        guard let el = resolveElement(for: wid, pid: pid) else {
            // SLS-only placement: success iff WindowServer accepted it AND
            // a follow-up read shows the window actually there (position
            // verdict; size drift is app constraint, not refusal).
            if !slsOK { return .noAXElement }
            var rect = CGRect.zero
            guard Self.readBounds(wid, &rect) == 0 else { return .boundsUnreadable }
            let posOK = abs(rect.minX - target.x) <= verifyTolerance
                && abs(rect.minY - target.y) <= verifyTolerance
            lock.withLock {
                epochCounter += 1
                epoch[wid] = epochCounter
                if posOK {
                    let settled = Frame(x: target.x, y: target.y, width: rect.width, height: rect.height)
                    lastApplied[wid] = settled
                    lastTarget[wid] = frame
                    expectedFrame[wid] = settled
                    expectedAt[wid] = Date()
                }
            }
            return posOK ? nil : .positionRejected(want: target, got: rect.origin)
        }

        // How the result is read back. Normally the WindowServer's bounds; on
        // the public path the app's own answer through the element just
        // written, because the public window list reports a move late and a
        // correct write read too early looks refused.
        //
        // The same when the WindowServer move is off for this launch: every
        // move is then an Accessibility one, and the WindowServer's bounds
        // lag it just the same — a tile that landed read as refused, twice,
        // and was floated as a quirk.
        let publicBounds = slsStatus == Int32(CGError.notImplemented.rawValue)
            || slsStatus == PrivateAPI.moveUntrusted
        func readBack(_ out: inout CGRect) -> Int32 {
            if publicBounds, let f = PublicPaths.axFrame(el) {
                out = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
                return 0
            }
            return Self.readBounds(wid, &out)
        }

        // Is the size already right? An AX size write is the expensive half of
        // this — it forces the app through a full relayout, and a browser or
        // an Electron window can spend tens of milliseconds there. Moving a
        // bsp divider only translates the windows on the far side of it, so
        // most windows in a drag are the same size they already were and were
        // being asked to relayout for nothing.
        //
        // The tolerance is tight on purpose. `sizeSlop` is 8pt — the room a
        // cell-snapping terminal is allowed — and reusing it here would have
        // swallowed the 2pt steps a slow drag is made of, so a resize would
        // simply not happen until the cursor moved far enough in one event.
        var pre = CGRect.zero
        let preReadable = readBack(&pre) == 0
        let sizeAlreadyRight = preReadable
            && abs(pre.width - frame.width) <= 0.5
            && abs(pre.height - frame.height) <= 0.5
        // Direction decides the order (`axWriteOrder`): a shrinking window
        // resized after it moves overhangs the screen edge in between, and
        // the app pulls it back — which is the correction write below, and on
        // a Chromium window a second full relayout.
        let order: AXWriteOrder = (preReadable && !sizeAlreadyRight)
            ? axWriteOrder(
                from: Frame(x: pre.minX, y: pre.minY, width: pre.width, height: pre.height),
                to: frame
            )
            : .positionThenSize

        let who = appName(for: pid)
        func writePosition() {
            var p = target
            guard let v = AXValueCreate(.cgPoint, &p) else { return }
            Trace.time("ax.position", detail: who) {
                AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
            }
        }
        func writeSize() {
            guard !sizeAlreadyRight else { return }
            var s = CGSize(width: frame.width, height: frame.height)
            guard let v = AXValueCreate(.cgSize, &s) else { return }
            Trace.time("ax.size", detail: who) {
                AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
            }
        }
        switch order {
        case .positionThenSize:
            writePosition()
            writeSize()
        case .sizeThenPosition:
            writeSize()
            writePosition()
        }
        let tVerify = Trace.start("ax.verify")
        // Verify POSITION with SLS (cheap, no app IPC). Correction fires
        // ~half the time depending on grow-vs-shrink direction (S1). Size is
        // read back and recorded as-settled so echoes match and the diff
        // above doesn't rewrite a happily-snapped terminal every sync.
        var rect = CGRect.zero
        var posOK = false
        var haveRect = false
        if readBack(&rect) == 0 {
            haveRect = true
            posOK = abs(rect.minX - target.x) <= verifyTolerance
                && abs(rect.minY - target.y) <= verifyTolerance
            if !posOK {
                var p2 = target
                if let v = AXValueCreate(.cgPoint, &p2) {
                    Trace.time("ax.correction", detail: "\(who) \(order)") {
                        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
                    }
                    if readBack(&rect) == 0 {
                        posOK = abs(rect.minX - target.x) <= verifyTolerance
                            && abs(rect.minY - target.y) <= verifyTolerance
                    } else { haveRect = false }
                }
                // Through Accessibility an app may take the frame and apply it
                // a moment later: Gecko (Zen, Firefox) answers the write at
                // once and moves on its next layout pass. Read straight away,
                // that is the old position twice — a "refusal" — and two of
                // those floated a window that tiles perfectly well as a quirk,
                // for good. Give it a few frames before judging; only this
                // app's own queue waits.
                if publicBounds, haveRect, !posOK {
                    let deadline = Date().addingTimeInterval(lateApplyWait)
                    while !posOK, Date() < deadline {
                        usleep(10_000)
                        guard readBack(&rect) == 0 else { haveRect = false; break }
                        posOK = abs(rect.minX - target.x) <= verifyTolerance
                            && abs(rect.minY - target.y) <= verifyTolerance
                    }
                }
            }
            // One more size write when the first fell well short. An app
            // keeps a window on the display it was on for the size write that
            // immediately follows a move to another display: TextEdit sent to
            // a wider display above stopped exactly at the old display's right
            // edge, and the same write a moment later lands. Nothing wrote it
            // again — the layout was settled as far as weft knew — so the
            // tile stayed short until something else changed. An app with a
            // real size limit gives the same answer twice; that costs one
            // write, only when the size misses.
            if haveRect, posOK, !sizeAlreadyRight,
               abs(rect.width - frame.width) > sizeSlop || abs(rect.height - frame.height) > sizeSlop
            {
                writeSize()
                if readBack(&rect) != 0 { haveRect = false }
            }
        }
        // Larger than asked, and still so after asking again and giving the
        // app a moment: that is the window's floor, not a slow relayout.
        if haveRect, posOK, !sizeAlreadyRight,
           rect.width > frame.width + sizeSlop || rect.height > frame.height + sizeSlop
        {
            writeSize()
            usleep(60_000)
            if readBack(&rect) != 0 { haveRect = false }
        }
        if haveRect, posOK { noteMinimum(wid, asked: frame, got: rect) }
        tVerify.end(detail: who)
        // Where the window is decides it, not which route got it there. The
        // WindowServer move is the fast half, and it is gone on the public
        // path; requiring it failed every frame write there, and a window whose
        // writes all fail is struck out as a quirk and floated.
        let ok = haveRect && posOK
        let reason: FailureReason? = ok ? nil
            : !haveRect ? .boundsUnreadable
            : !slsOK && !publicBounds ? .windowServerRefused(slsStatus)
            : .positionRejected(want: target, got: rect.origin)
        // Record echo suppression only on real success; on failure leave any
        // prior expectation alone so observer Moved/Resized events are treated
        // as genuine (and can trigger strikes upstream via failedIDs).
        lock.withLock {
            epochCounter += 1
            epoch[wid] = epochCounter
            if ok {
                let settled = Frame(x: target.x, y: target.y, width: rect.width, height: rect.height)
                lastApplied[wid] = settled
                lastTarget[wid] = frame
                expectedFrame[wid] = settled
                expectedAt[wid] = Date()
            }
        }
        return reason
    }

    // MARK: - Minimum sizes

    /// Record, raise or lower `wid`'s floor from one settled write. Only a
    /// dimension that came out bigger than asked by more than `sizeSlop`
    /// raises it; a window seen smaller than its floor lowers it, so a floor
    /// that was wrong, or that the app has since dropped, does not stick.
    private func noteMinimum(_ wid: WindowID, asked: Frame, got: CGRect) {
        lock.withLock {
            var m = minimums[wid] ?? WindowMinimum(width: 0, height: 0)
            let before = m
            if got.width > asked.width + sizeSlop { m.width = max(m.width, got.width) }
            else if got.width < m.width - sizeSlop { m.width = got.width }
            if got.height > asked.height + sizeSlop { m.height = max(m.height, got.height) }
            else if got.height < m.height - sizeSlop { m.height = got.height }
            guard m != before else { return }
            if m.width <= 0, m.height <= 0 { minimums.removeValue(forKey: wid) } else { minimums[wid] = m }
            minimumsChanged = true
        }
    }

    /// Every window's learned floor, for the layout.
    public func learnedMinimums() -> [WindowID: WindowMinimum] {
        lock.withLock { minimums }
    }

    /// This process. Since 0.9.25 the engine runs inside WeftBar, so some
    /// windows weft focuses (the focus sink) are its own — and an
    /// Accessibility call into your own process is not IPC: AppKit answers it
    /// on the calling thread, touching main-thread-only windows. Off the main
    /// thread that is a crash (Swift's isolation check traps), so this
    /// process's "app queue" is the main queue.
    private static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// `queue(for: pid).sync`, safe for this process's own pid when already on
    /// the main thread (where `.sync` onto main would deadlock).
    private func onQueue<T>(for pid: Int32, _ body: () -> T) -> T {
        if pid == Self.ownPID && Thread.isMainThread { return body() }
        return queue(for: pid).sync(execute: body)
    }

    private func queue(for pid: Int32) -> DispatchQueue {
        if pid == Self.ownPID { return .main }
        return lock.withLock {
            if let q = queues[pid] { return q }
            let q = DispatchQueue(label: "weft.ax.\(pid)")
            queues[pid] = q
            return q
        }
    }
}

private func framesEqual(_ a: Frame, _ b: Frame, tolerance: Double) -> Bool {
    abs(a.x - b.x) < tolerance && abs(a.y - b.y) < tolerance
        && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
}

/// Simple locked counter for fan-out completion.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var applied = 0
    private var errors = 0
    private var failed: [WindowID] = []
    private var succeeded: [WindowID] = []
    private var reasons: [WindowID: AXApplier.FailureReason] = [:]

    func add(reason: AXApplier.FailureReason?, wid: WindowID) {
        lock.withLock {
            if let reason {
                errors += 1
                failed.append(wid)
                reasons[wid] = reason
            } else {
                applied += 1
                succeeded.append(wid)
            }
        }
    }

    func snapshot() -> (Int, Int, [WindowID], [WindowID], [WindowID: AXApplier.FailureReason]) {
        lock.withLock { (applied, errors, failed, succeeded, reasons) }
    }
}

/// Locked collector for `classifyBatch`, which writes from every app queue.
private final class VerdictSink: @unchecked Sendable {
    private let lock = NSLock()
    private var verdicts: [WindowID: Result<Void, AXApplier.NotTileable>] = [:]

    func put(_ wid: WindowID, _ verdict: Result<Void, AXApplier.NotTileable>) {
        lock.withLock { verdicts[wid] = verdict }
    }

    func all() -> [WindowID: Result<Void, AXApplier.NotTileable>] {
        lock.withLock { verdicts }
    }
}

/// The window the user is actually looking at, whether or not weft manages it.
///
/// Every command that acts on "the focused window" reads the layout's focus,
/// which only ever names a window in a layout. A window a rule unmanaged is in
/// no layout, so it is never the layout's focus: commands aimed at it either
/// said "nothing focused" or quietly acted on some tiled window elsewhere on
/// the desktop. Asking the system instead costs one AX round trip and is only
/// reached on that fallback, never on the tiling path.
public enum FocusedWindow {
    public static func current() -> WindowID? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return of(pid: app.processIdentifier)
    }

    /// The window one application considers focused.
    ///
    /// Named rather than inferred from "whoever is frontmost", because the
    /// caller that needs this most is the app-activation path: the
    /// notification says which app came forward, and by the time the daemon
    /// gets round to asking, a second app may have.
    public static func of(pid: Int32) -> WindowID? {
        // This process (WeftBar, since the engine lives in it): AppKit
        // answers on the calling thread, and its windows are main-thread
        // only. Ask on the main thread.
        if pid == ProcessInfo.processInfo.processIdentifier && !Thread.isMainThread {
            return DispatchQueue.main.sync { of(pid: pid) }
        }
        let appEl = AXUIElementCreateApplication(pid)
        // A wedged app must not hold up focus tracking; the fallbacks below
        // and the next event both cover a miss.
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, attr as CFString, &value) == .success,
                  let el = value as! AXUIElement?
            else { continue }
            if let wid = PublicPaths.windowID(of: el) {
                return WindowID(wid)
            }
        }
        return nil
    }
}
