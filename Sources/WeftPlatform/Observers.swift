import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkyLightShim
import WeftCore

// MARK: - C-callback trampoline
//
// AXObserver callbacks carry no context pointer for app-level notifications,
// so a single process-wide sink forwards to the live ObserverSet. M2 runs one
// daemon, so one sink is exact — not a shortcut.

private final class SinkHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: ((ObserverEvent) -> Void)?

    func set(_ new: ((ObserverEvent) -> Void)?) {
        lock.withLock { sink = new }
    }

    func fire(_ event: ObserverEvent) {
        lock.withLock { sink }?(event)
    }
}

private let sinkHolder = SinkHolder()

private func axCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    let name = notification as String
    let created = kAXWindowCreatedNotification as String
    let focusedChanged = kAXFocusedWindowChangedNotification as String
    let destroyed = kAXUIElementDestroyedNotification as String
    let mini = kAXWindowMiniaturizedNotification as String
    let demini = kAXWindowDeminiaturizedNotification as String
    let moved = kAXWindowMovedNotification as String
    let resized = kAXWindowResizedNotification as String

    // Window-level notifications registered with the wid as refcon.
    if let refcon, name != created, name != focusedChanged {
        let wid = WindowID(UInt(bitPattern: refcon))
        let event: ObserverEvent?
        switch name {
        case destroyed: event = .windowDestroyed(wid)
        case mini: event = .windowDestroyed(wid)  // minimized tiles out (M2 policy)
        case demini: event = nil  // daemon re-syncs on deminimize via created path below
        case moved: event = .windowMoved(wid)
        case resized: event = .windowResized(wid)
        default: event = nil
        }
        if demini == name {
            // Deminimize: element is valid again — treat like a creation.
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            sinkHolder.fire(.windowCreated(pid: pid, wid: wid))
            return
        }
        if let event {
            sinkHolder.fire(event)
        }
        return
    }

    // App-level notifications: resolve the wid, tolerating 0 (transient).
    switch name {
    case created:
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        // The element *is* the new window. Naming it costs one local call and
        // lets the daemon wait for this window specifically; 0 happens for a
        // window still being assembled, and falls back to a plain sweep.
        sinkHolder.fire(.windowCreated(pid: pid, wid: PublicPaths.windowID(of: element, pid: pid)))
    case focusedChanged:
        sinkHolder.fire(.windowFocused(PublicPaths.windowID(of: element)))
    case _ where missionControlOpened.contains(name):
        sinkHolder.fire(.missionControl(open: true))
    case missionControlClosed:
        sinkHolder.fire(.missionControl(open: false))
    default:
        break
    }
}

/// The Dock's notifications for Mission Control (NATIVE.md, "Which desktop is
/// showing"), the ones Glide and yabai observe: one per way it opens — all
/// windows, the front app's windows, show desktop — and one for closing.
private let missionControlOpened: Set<String> = [
    "AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeShowDesktop",
]
private let missionControlClosed = "AXExposeExit"

private func displayReconfigCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    sinkHolder.fire(.displayChanged)
}

// MARK: - Observer runloop thread
//
// AXObserver sources must live on a thread with a running CFRunLoop. All
// AXObserverCreate/Add/Remove calls happen on this thread via perform().

private final class ObserverLoop: @unchecked Sendable {
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var keepAlive: CFRunLoopSource?
    private let ready = DispatchSemaphore(value: 0)

    init() {
        let box = LoopBox(loop: self)
        let thread = Thread {
            let rl = CFRunLoopGetCurrent()
            // A runloop with no sources or timers exits immediately instead
            // of parking. This never-signalled source keeps it alive.
            var ctx = CFRunLoopSourceContext(
                version: 0, info: nil, retain: nil, release: nil,
                copyDescription: nil, equal: nil, hash: nil,
                schedule: nil, cancel: nil, perform: nil
            )
            let src = CFRunLoopSourceCreate(nil, 0, &ctx)
            CFRunLoopAddSource(rl, src, CFRunLoopMode.defaultMode!)
            box.loop.lock.withLock {
                box.loop.runLoop = rl
                box.loop.keepAlive = src
            }
            box.loop.ready.signal()
            CFRunLoopRun()
        }
        thread.name = "weft.observers"
        thread.qualityOfService = .utility
        thread.start()
        ready.wait()
    }

    func perform(_ block: @escaping @Sendable () -> Void) {
        let rl = lock.withLock { runLoop }
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode!.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    func stop() {
        let rl = lock.withLock { runLoop }
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode!.rawValue) { [weak self] in
            guard let self else { return }
            let mode = CFRunLoopMode.defaultMode!
            let src = self.lock.withLock { () -> CFRunLoopSource? in
                let s = self.keepAlive
                self.keepAlive = nil
                return s
            }
            if let src { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, mode) }
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        CFRunLoopWakeUp(rl)
    }
}

private final class LoopBox: @unchecked Sendable {
    let loop: ObserverLoop
    init(loop: ObserverLoop) { self.loop = loop }
}

// MARK: - ObserverSet

/// M2 event sources. Everything here is read-only observation — no window is
/// ever moved. Callbacks fire on arbitrary threads; the daemon hops to core.
///
/// Without Accessibility permission AXObserverCreate fails per pid and those
/// apps simply produce no AX events (NSWorkspace/display/space events still
/// flow). The daemon then relies on manual `sync` — the M1 behaviour.
public final class ObserverSet: @unchecked Sendable {
    private let loop = ObserverLoop()
    private let lock = NSLock()
    private var appObservers: [Int32: AXObserver] = [:]
    private var appElements: [Int32: AXUIElement] = [:]
    private var windowElements: [WindowID: AXUIElement] = [:]
    private var ncTokens: [NSObjectProtocol] = []
    private var axFailedPids: Set<Int32> = []
    /// App-level notifications an app has not accepted yet, and how often it
    /// has been asked. Observer-thread only.
    private var missingNotes: [Int32: (notes: [String], tries: Int)] = [:]
    /// Times a window's own notifications were refused. Observer-thread only.
    private var windowRefusals: [WindowID: Int] = [:]
    private var started = false
    /// The Dock's observer, for Mission Control. Replaced when the Dock
    /// restarts. Observer-thread only.
    private var dockObserver: (pid: Int32, observer: AXObserver)?

    public var onEvent: ((ObserverEvent) -> Void)? {
        get { lock.withLock { _onEvent } }
        set { lock.withLock { _onEvent = newValue } }
    }

    private var _onEvent: ((ObserverEvent) -> Void)?

    public init() {}

    // MARK: - Lifecycle

    /// Register non-AX sources. Safe to call from any thread.
    public func start() {
        lock.withLock {
            guard !started else { return }
            started = true
        }
        sinkHolder.set { [weak self] event in self?.forward(event) }
        let center = NSWorkspace.shared.notificationCenter
        let queue: OperationQueue? = nil  // deliver on posting thread; daemon hops to core
        ncTokens = [
            center.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil, queue: queue
            ) { [weak self] note in self?.appNote(note, launched: true) },
            center.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil, queue: queue
            ) { [weak self] note in self?.appNote(note, launched: false) },
            center.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil, queue: queue
            ) { [weak self] _ in self?.forward(.spaceChanged) },
            // The click that switches app.
            //
            // AX has no notification for it: `kAXFocusedWindowChanged` fires
            // when an app's own focused window changes, and activating an app
            // does not change which of its windows that is. So every focus
            // change made by clicking on a different app's window arrived
            // here as nothing at all. NSWorkspace does announce it, for every
            // app, whether or not AX is granted for that process.
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil, queue: queue
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication
                else { return }
                self?.forward(.appActivated(pid: app.processIdentifier))
            },
        ]
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, nil)
        loop.perform { [weak self] in self?.watchDockOnLoop() }
    }

    /// Watch the given apps + windows. Idempotent: only new pids/wids are
    /// added. AX work runs on the observer thread.
    public func watch(pids: [Int32], windows: [(WindowID, Int32)]) {
        loop.perform { [weak self] in
            self?.watchOnLoop(pids: pids, windows: windows)
        }
    }

    /// Forget a dead window so its slot can be re-registered if the id is
    /// recycled. `windowElements` used to grow for the life of the daemon and
    /// `watchOnLoop` skips any wid already present — so a recycled id silently
    /// never got move/resize notifications again.
    public func forgetWindow(_ wid: WindowID) {
        loop.perform { [weak self] in
            self?.windowElements.removeValue(forKey: wid)
            self?.windowRefusals.removeValue(forKey: wid)
        }
    }

    /// Tear down the observer for a terminated app. Leaving it registered kept
    /// a run-loop source and an AXUIElement alive per dead process.
    public func forgetApp(pid: Int32) {
        loop.perform { [weak self] in
            guard let self else { return }
            if let observer = self.appObservers.removeValue(forKey: pid) {
                CFRunLoopRemoveSource(
                    CFRunLoopGetCurrent(),
                    AXObserverGetRunLoopSource(observer),
                    CFRunLoopMode.defaultMode!
                )
            }
            self.appElements.removeValue(forKey: pid)
            self.axFailedPids.remove(pid)
            self.missingNotes.removeValue(forKey: pid)
        }
    }

    public func stop() {
        for token in ncTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        ncTokens = []
        CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, nil)
        sinkHolder.set(nil)
        loop.perform { [weak self] in
            guard let self else { return }
            for (_, observer) in self.appObservers {
                CFRunLoopRemoveSource(
                    CFRunLoopGetCurrent(),
                    AXObserverGetRunLoopSource(observer),
                    CFRunLoopMode.defaultMode!
                )
            }
            self.appObservers = [:]
            self.appElements = [:]
            self.windowElements = [:]
            self.missingNotes = [:]
            self.windowRefusals = [:]
            if let dock = self.dockObserver {
                CFRunLoopRemoveSource(
                    CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(dock.observer), CFRunLoopMode.defaultMode!
                )
                self.dockObserver = nil
            }
        }
        loop.stop()
    }

    // MARK: - Private

    private func forward(_ event: ObserverEvent) {
        lock.withLock { _onEvent }?(event)
    }

    private func appNote(_ note: Notification, launched: Bool) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        let pid = app.processIdentifier
        let bundle = app.bundleIdentifier ?? "unknown"
        // A restarted Dock is a new process with nothing observing it.
        if launched, bundle == Self.dockBundleID { loop.perform { [weak self] in self?.watchDockOnLoop() } }
        forward(launched ? .appLaunched(pid: pid, bundleID: bundle) : .appTerminated(pid: pid, bundleID: bundle))
    }

    private static let dockBundleID = "com.apple.dock"

    /// Observe the running Dock's Mission Control notifications. Without
    /// Accessibility this fails quietly: Mission Control then goes unseen, and
    /// the space-change notification still re-reads every desktop after it.
    private func watchDockOnLoop() {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: Self.dockBundleID).first
        else { return }
        let pid = dock.processIdentifier
        if dockObserver?.pid == pid { return }
        if let old = dockObserver {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(old.observer), CFRunLoopMode.defaultMode!)
            dockObserver = nil
        }
        var observer: AXObserver?
        guard AXObserverCreate(pid, axCallback, &observer) == .success, let observer else { return }
        let element = AXUIElementCreateApplication(pid)
        var added = 0
        for note in missionControlOpened.union([missionControlClosed]) {
            if AXObserverAddNotification(observer, element, note as CFString, nil) == .success { added += 1 }
        }
        guard added > 0 else { return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.defaultMode!)
        dockObserver = (pid, observer)
    }

    private func watchOnLoop(pids: [Int32], windows: [(WindowID, Int32)]) {
        // Never this process: an observer on WeftBar's own windows would be
        // served by AppKit on this thread, off the main thread.
        let me = ProcessInfo.processInfo.processIdentifier
        for pid in pids where appObservers[pid] == nil && pid != me {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.15)
            var observer: AXObserver?
            guard AXObserverCreate(pid, axCallback, &observer) == .success,
                  let observer
            else {
                if axFailedPids.insert(pid).inserted {
                    fputs("weftd: AX observe denied for pid \(pid) (grant Accessibility)\n", stderr)
                }
                continue
            }
            CFRunLoopAddSource(
                CFRunLoopGetCurrent(),
                AXObserverGetRunLoopSource(observer),
                CFRunLoopMode.defaultMode!
            )
            appObservers[pid] = observer
            appElements[pid] = appEl
            missingNotes[pid] = ([kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification], 0)
            registerAppNotes(pid: pid)
        }
        for (wid, pid) in windows where windowElements[wid] == nil && pid != me {
            guard let observer = appObservers[pid] else { continue }  // no AX for this app
            guard let el = windowElement(pid: pid, wid: wid) else { continue }
            let refcon = UnsafeMutableRawPointer(bitPattern: UInt(wid))
            var busy = false
            for note in [
                kAXUIElementDestroyedNotification,
                kAXWindowMiniaturizedNotification,
                kAXWindowDeminiaturizedNotification,
                kAXWindowMovedNotification,
                kAXWindowResizedNotification,
            ] as [String] {
                let answer = AXObserverAddNotification(observer, el, note as CFString, refcon)
                // One timeout is enough: the rest would only wait as long.
                if Self.retryable(answer) { busy = true; break }
            }
            // An app too busy to answer is asked again by the next sweep, a
            // few times; recorded as watched, it never was.
            if busy, windowRefusals[wid, default: 0] < Self.windowTries {
                windowRefusals[wid, default: 0] += 1
                continue
            }
            windowRefusals.removeValue(forKey: wid)
            windowElements[wid] = el
        }
    }

    /// Ask an app for the notifications it has not accepted yet, and again a
    /// little later if it still will not.
    ///
    /// weft asks as soon as an app launches, so that its first window's
    /// creation can be heard — which is also when an app is least likely to
    /// answer. The refusal used to be final: the app counted as watched, and
    /// weft heard none of its new windows or focus changes until it was
    /// relaunched (44 apps in two days on one Mac).
    private func registerAppNotes(pid: Int32) {
        guard let observer = appObservers[pid], let appEl = appElements[pid],
              let pending = missingNotes[pid]
        else { return }
        var left: [String] = []
        var refusal = AXError.success
        for note in pending.notes {
            // After one timeout the app is not answering; do not wait again.
            if refusal == .cannotComplete { left.append(note); continue }
            let answer = AXObserverAddNotification(observer, appEl, note as CFString, nil)
            if Self.retryable(answer) {
                left.append(note)
                refusal = answer
            }
        }
        guard !left.isEmpty else {
            missingNotes.removeValue(forKey: pid)
            // It opened windows while nobody was listening: read them now.
            if pending.tries > 0 { forward(.windowCreated(pid: pid, wid: nil)) }
            return
        }
        guard let delay = Self.retryDelay(afterTry: pending.tries) else {
            missingNotes.removeValue(forKey: pid)
            if axFailedPids.insert(pid).inserted {
                let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "an app"
                fputs("weftd: \(name) (pid \(pid)) will not say when its windows change (AX error \(refusal.rawValue))\n", stderr)
            }
            return
        }
        missingNotes[pid] = (left, pending.tries + 1)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.loop.perform { [weak self] in self?.registerAppNotes(pid: pid) }
        }
    }

    /// Whether asking again could get a different answer. An app that has no
    /// such notification, or already sends it, has given its final one.
    static func retryable(_ answer: AXError) -> Bool {
        switch answer {
        case .success, .notificationAlreadyRegistered, .notificationUnsupported: false
        default: true
        }
    }

    /// How long to wait after the given refusal, doubling from a tenth of a
    /// second; nil once it is time to give up, about 25 s in all.
    static func retryDelay(afterTry tries: Int) -> TimeInterval? {
        tries < 8 ? 0.1 * Double(1 << tries) : nil
    }

    private static let windowTries = 5

    /// Find the AX element for a wid by enumerating its app (read-only).
    private func windowElement(pid: Int32, wid: WindowID) -> AXUIElement? {
        guard let appEl = appElements[pid] else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement]
        else { return nil }
        for el in elements {
            if PublicPaths.windowID(of: el) == wid {
                return el
            }
        }
        return nil
    }
}
