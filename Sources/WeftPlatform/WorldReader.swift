import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkyLightShim
import WeftCore

/// M1: read-only snapshot of the WindowServer world. Mutates nothing.
///
/// Discovery is WindowServer-first (S0): `CGWindowListCopyWindowInfo` sees
/// every space, AX only tells us whether a window is currently *bound*
/// (reachable). Frames come from `SLSGetWindowBounds`, never AX (§5.1).
///
/// **Nothing here may perform AX IPC on a hot path.** `snapshot()` runs on the
/// core queue via observer events; an AX round-trip per app (0.15 s timeout
/// each) stalled every keybind behind it. `bound` is therefore opt-in
/// (`snapshot(includeAXBinding: true)`, used only by `weftctl query windows`)
/// and defaults to `false`, which no layout decision reads.
public enum WorldReader {
    /// The main connection id never changes for the life of the process, and
    /// `SLSMainConnectionID()` was previously called once per window frame read.
    static let cid: SLConnectionID = SLSMainConnectionID()

    public static func snapshot(includeAXBinding: Bool = false) -> World {
        let (displays, baseSpaces) = readDisplaysAndSpaces(cid: cid)
        // Fullscreen / system spaces are skipped entirely (§11 risk 6). Leaving
        // them in shifted every ordinal, so `space focus 6` landed on the wrong
        // desktop as soon as anything was full-screened.
        let usableSpaces = baseSpaces.filter { !$0.isFullscreen }
        let usableSids = Set(usableSpaces.map { $0.id })
        // The other side of the §11 risk 6 filter: a window that dropped out
        // of `windows` because every space it is on is a native-fullscreen or
        // Split View one. Noted so a sweep can tell "went fullscreen" from
        // "closed" without reading anything else.
        let fullscreenSids = baseSpaces.filter { $0.isFullscreen }.map { $0.id }
        var fullscreenWindows: Set<WindowID> = []
        var windows: [WindowInfo] = []
        for w in readWindows(cid: cid, includeAXBinding: includeAXBinding) {
            if !fullscreenSids.isEmpty, w.spaces.contains(where: fullscreenSids.contains) {
                fullscreenWindows.insert(w.id)
            }
            let usable = w.spaces.filter { usableSids.contains($0) }
            guard !usable.isEmpty else { continue }
            var copy = w
            copy.spaces = usable
            windows.append(copy)
        }
        // SLSCopyManagedDisplaySpaces space dicts carry no window list
        // (keys are ManagedSpaceID/id64/type/uuid). Invert window→spaces.
        var bySpace: [SpaceID: [WindowID]] = [:]
        for w in windows {
            for sid in w.spaces { bySpace[sid, default: []].append(w.id) }
        }
        let spaces = usableSpaces.map { s in
            var copy = s
            copy.windows = (bySpace[s.id] ?? []).sorted()
            return copy
        }
        let usableDisplays = displays.map { d -> Display in
            var copy = d
            copy.spaces = d.spaces.filter { usableSids.contains($0) }
            return copy
        }
        return World(displays: usableDisplays, spaces: spaces, windows: windows, fullscreen: fullscreenWindows)
    }

    // MARK: - Displays + spaces

    static func readDisplaysAndSpaces(cid: SLConnectionID) -> ([Display], [Space]) {
        guard let raw = SLSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else {
            return PublicPaths.isMissing("SLSCopyManagedDisplaySpaces") ? syntheticTopology() : ([], [])
        }
        var displays: [Display] = []
        var spaces: [Space] = []

        for displayDict in raw {
            guard let uuid = displayDict["Display Identifier"] as? String else { continue }
            var current = SLSpaceID(SLSManagedDisplayGetCurrentSpace(cid, uuid as CFString))
            var spaceIDs: [SpaceID] = []

            let spaceDicts = displayDict["Spaces"] as? [[String: Any]] ?? []
            for spaceDict in spaceDicts {
                let rawID: UInt64
                if let n = spaceDict["id64"] as? NSNumber {
                    rawID = n.uint64Value
                } else if let i = spaceDict["id"] as? NSNumber {
                    rawID = i.uint64Value
                } else {
                    continue
                }
                spaceIDs.append(rawID)
                let type = SLSSpaceGetType(cid, rawID)
                // No per-space window list in this dict (verified on 26.5.2);
                // filled by inversion in snapshot(). Keep empty here.
                let windowIDs: [WindowID] = []
                spaces.append(Space(
                    id: rawID,
                    type: type,
                    displayUUID: uuid,
                    isCurrent: rawID == current,
                    windows: windowIDs
                ))
            }

            // No answer for which desktop is showing (the call is gone): the
            // first. Pausing on another desktop needs the real answer; tiling
            // does not.
            if current == 0, let first = spaceIDs.first {
                current = first
                for i in spaces.indices where spaces[i].displayUUID == uuid { spaces[i].isCurrent = spaces[i].id == first }
            }
            displays.append(Display(uuid: uuid, spaces: spaceIDs, currentSpace: current))
        }
        return (displays, spaces)
    }

    /// Displays and desktops from public CoreGraphics alone: one desktop per
    /// display, always showing. See `PublicPaths.syntheticDesktop`.
    static func syntheticTopology() -> ([Display], [Space]) {
        var displays: [Display] = []
        var spaces: [Space] = []
        for d in SpaceControl.displayLayout() {
            let sid = PublicPaths.syntheticDesktop(for: d.uuid)
            displays.append(Display(uuid: d.uuid, spaces: [sid], currentSpace: sid))
            spaces.append(Space(id: sid, type: 0, displayUUID: d.uuid, isCurrent: true, windows: []))
        }
        return (displays, spaces)
    }

    /// Displays + their spaces without enumerating a single window. The space
    /// verbs only need topology, and paying for a full window sweep on the
    /// `space focus` critical path is latency for nothing.
    public static func displaysOnly() -> [Display] {
        let (displays, spaces) = readDisplaysAndSpaces(cid: cid)
        let usable = Set(spaces.filter { !$0.isFullscreen }.map { $0.id })
        return displays.map { d in
            var copy = d
            copy.spaces = d.spaces.filter(usable.contains)
            return copy
        }
    }

    /// Current space per display, without building a whole world. Used by the
    /// space-focus verification loop, which must not pay for a window sweep.
    public static func currentSpaces() -> [String: SpaceID] {
        guard let raw = SLSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else {
            return SpaceControl.currentSpaceByDisplay()
        }
        var out: [String: SpaceID] = [:]
        for displayDict in raw {
            guard let uuid = displayDict["Display Identifier"] as? String else { continue }
            out[uuid] = SLSpaceID(SLSManagedDisplayGetCurrentSpace(cid, uuid as CFString))
        }
        return out
    }

    // MARK: - Windows

    struct Candidate {
        let wid: WindowID
        let app: String
        let title: String
        let pid: Int32
        let onScreen: Bool
    }

    private static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// WeftBar's focus sink (see `FocusSink`), if `pid` has one on screen.
    /// One window-list read, no AX; only asked when a workspace empties.
    public static func focusSink(ownedBy pid: Int32) -> WindowID? {
        guard let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        for w in info where (w[kCGWindowOwnerPID as String] as? Int).map(Int32.init) == pid {
            let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            guard (bounds["Width"] as? Double) == FocusSink.side,
                  (bounds["Height"] as? Double) == FocusSink.side,
                  let wid = w[kCGWindowNumber as String] as? Int, wid != 0
            else { continue }
            return WindowID(wid)
        }
        return nil
    }

    static func readWindows(cid: SLConnectionID, includeAXBinding: Bool = false) -> [WindowInfo] {
        guard let info = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        // Same filter that reduced 55 raw entries to 8 real windows (S0):
        // layer == 0, both dims > 100, skip borders overlays.
        var candidates: [Candidate] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0 else { continue }
            let boundsDict = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            guard (boundsDict["Width"] as? Double ?? 0) > minimumSide,
                  (boundsDict["Height"] as? Double ?? 0) > minimumSide
            else { continue }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            guard owner != "borders" && owner != "WeftBar" && owner != "weft-bar" else { continue }
            let wid = WindowID(w[kCGWindowNumber as String] as? Int ?? 0)
            guard wid != 0 else { continue }
            let pid = Int32(w[kCGWindowOwnerPID as String] as? Int ?? 0)
            // Our own windows. Anything weftd puts on screen that is layer 0
            // and larger than 100×100 passes every filter above, and weft
            // would tile it. By pid rather than by owner name so it holds
            // however the binary is named or installed.
            guard pid != ownPID else { continue }
            // Menu-bar extras. A Stats or Ice panel is layer 0 and larger than
            // 100×100, so the geometry filter waves it straight through and
            // weft tiles it: it takes a slot in the layout, and because weft
            // then focuses and raises it, the click-outside that would
            // normally dismiss it never reaches it — the panel can only be
            // closed by clicking its menu bar icon again.
            //
            // Every one of these belongs to an agent app: LSUIElement, no Dock
            // icon, `.accessory` activation policy. That is the whole test,
            // and it costs a cached lookup rather than the AX subrole round
            // trip this path is not allowed to make.
            guard manages(pid: pid) else { continue }
            candidates.append(Candidate(
                wid: wid,
                app: owner,
                title: w[kCGWindowName as String] as? String ?? "",
                pid: pid,
                onScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? false
            ))
        }

        // AX reachability is diagnostic only and costs one cross-process round
        // trip per app, so it is computed solely for `query windows`.
        let boundWids: Set<WindowID> = includeAXBinding
            ? axBoundWindowIDs(pids: Set(candidates.map { $0.pid }))
            : []

        // Without SkyLight's window-to-desktop map, a window is on the
        // synthetic desktop of the display it is on.
        let publicSpaces = PublicPaths.isMissing("SLSCopySpacesForWindows")
        let layout = publicSpaces ? SpaceControl.displayLayout() : []
        var out: [WindowInfo] = []
        for c in candidates {
            let spaceIDs = publicSpaces
                ? windowBounds(cid: cid, wid: c.wid)
                    .flatMap { r in PublicPaths.display(of: Frame(x: r.minX, y: r.minY, width: r.width, height: r.height), among: layout) }
                    .map { [PublicPaths.syntheticDesktop(for: $0)] } ?? []
                : spacesForWindow(cid: cid, wid: c.wid)
            guard !spaceIDs.isEmpty else { continue }
            guard let frame = windowBounds(cid: cid, wid: c.wid) else { continue }
            out.append(WindowInfo(
                id: c.wid,
                app: c.app,
                title: c.title,
                pid: c.pid,
                spaces: spaceIDs,
                frame: Frame(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
                bound: boundWids.contains(c.wid),
                onScreen: c.onScreen
            ))
        }
        return out.sorted { $0.id < $1.id }
    }

    /// Owners whose windows weft manages: apps with a Dock icon.
    ///
    /// Cached per pid because this runs for every window on every snapshot. A
    /// "yes" is kept; a "no" is asked again after `backgroundRecheck`, because
    /// an app can start in the background and become an ordinary one a moment
    /// later — read in between, its windows used to stay invisible to weft
    /// until it was relaunched. The cache is bounded by dropping pids that
    /// are no longer running.
    private static let ownerPolicyLock = NSLock()
    private nonisolated(unsafe) static var ownerIsRegular: [Int32: (regular: Bool, asked: TimeInterval)] = [:]
    private static let backgroundRecheck: TimeInterval = 10

    /// Set from config. Opt-in, for the rare agent app with a real window.
    private nonisolated(unsafe) static var _manageMenubarApps = false
    public static var manageMenubarApps: Bool {
        get { ownerPolicyLock.withLock { _manageMenubarApps } }
        set { ownerPolicyLock.withLock { _manageMenubarApps = newValue } }
    }

    static func isManageableOwner(pid: Int32, fresh: Bool = false) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let known = ownerPolicyLock.withLock({ ownerIsRegular[pid] }) {
            if known.regular { return true }
            if !fresh, now - known.asked < backgroundRecheck { return false }
        }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let regular = app.activationPolicy == .regular
        ownerPolicyLock.withLock {
            if ownerIsRegular.count > 512 { ownerIsRegular.removeAll() }
            ownerIsRegular[pid] = (regular, now)
        }
        return regular
    }

    /// Drop a terminated app's cached verdict, so a pid reused by a different
    /// app is classified afresh.
    public static func forgetOwner(pid: Int32) {
        ownerPolicyLock.withLock { _ = ownerIsRegular.removeValue(forKey: pid) }
    }

    static func spacesForWindow(cid: SLConnectionID, wid: WindowID) -> [SpaceID] {
        let arr = [NSNumber(value: wid)] as CFArray
        guard let result = SLSCopySpacesForWindows(cid, 0x7, arr) as? [NSNumber] else {
            return []
        }
        return result.map { $0.uint64Value }
    }

    static func windowBounds(cid: SLConnectionID, wid: WindowID) -> CGRect? {
        var rect = CGRect.zero
        let rc = SLSGetWindowBounds(cid, wid, &rect)
        if rc == 0 { return rect }
        // The public window list has the same bounds; it is only slower.
        guard rc == Int32(CGError.notImplemented.rawValue), let f = PublicPaths.frame(of: wid) else { return nil }
        return CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
    }

    /// Every window the WindowServer has ordered in, on any display. One
    /// call, no app IPC — cheap enough to run on every focus change, which is
    /// the one event a window that is closed-but-kept reliably produces.
    /// Ids only (`WindowListShim.h`): no caller reads anything else.
    public static func onScreenWindowIDs() -> Set<WindowID> {
        var capacity = 256
        while true {
            var ids = [UInt32](repeating: 0, count: capacity)
            let count = Int(weft_on_screen_windows(&ids, Int32(capacity)))
            guard count >= 0 else { return [] }
            guard count > capacity else {
                return Set(ids.prefix(count).lazy.filter { $0 != 0 }.map { WindowID($0) })
            }
            capacity = count + 64
        }
    }

    /// What the window list says about one window an app just announced, by
    /// the same tests `readWindows` applies. One entry read, no sweep.
    public static func look(at wid: WindowID) -> NewbornLook {
        // The window list leaves out a window that is not on screen; its
        // bounds still answer, and it may be about to show.
        guard let w = PublicPaths.info(of: wid) else { return frame(of: wid) == nil ? .absent : .notYet }
        guard (w[kCGWindowLayer as String] as? Int) == 0 else { return .neverTiled }
        let pid = Int32(w[kCGWindowOwnerPID as String] as? Int ?? 0)
        guard pid != ownPID else { return .neverTiled }
        guard manages(pid: pid, fresh: true) else { return isLaunching(pid: pid) ? .notYet : .neverTiled }
        guard let f = PublicPaths.bounds(w), f.width > minimumSide, f.height > minimumSide
        else { return .notYet }
        return .window
    }

    /// Whether an app started recently enough to still turn from a background
    /// app into an ordinary one.
    private static func isLaunching(pid: Int32) -> Bool {
        guard let started = NSRunningApplication(processIdentifier: pid)?.launchDate else { return false }
        return Date().timeIntervalSince(started) < 30
    }

    /// The windows `pid` owns that a sweep would read. One window-list read.
    public static func readableWindows(ownedBy pids: Set<Int32>) -> [Int32: [WindowID]] {
        guard !pids.isEmpty, let info = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [:] }
        var out: [Int32: [WindowID]] = [:]
        for w in info {
            guard let pid = (w[kCGWindowOwnerPID as String] as? Int).map(Int32.init), pids.contains(pid),
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let f = PublicPaths.bounds(w), f.width > minimumSide, f.height > minimumSide,
                  let wid = w[kCGWindowNumber as String] as? Int, wid != 0
            else { continue }
            out[pid, default: []].append(WindowID(wid))
        }
        return out
    }

    /// Whether weft manages this app's windows at all. `fresh` asks again
    /// about an app the cache has as a background one.
    public static func manages(pid: Int32, fresh: Bool = false) -> Bool {
        manageMenubarApps || isManageableOwner(pid: pid, fresh: fresh)
    }

    /// A window no bigger than this either way is a widget, not a window (S0).
    private static let minimumSide = 100.0

    /// Which process owns a window. One window-list read, no app IPC.
    ///
    /// For callers that need the owner without holding the daemon's `pids`
    /// map — `DragMove` runs in the platform layer and has no view of core
    /// state.
    public static func pid(of wid: WindowID) -> Int32? {
        guard let info = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], CGWindowID(wid)
        ) as? [[String: Any]], let first = info.first,
            let owner = first[kCGWindowOwnerPID as String] as? Int
        else { return nil }
        return Int32(owner)
    }

    /// Single-window SLS frame read for echo-suppression checks (µs, no app IPC).
    public static func frame(of wid: WindowID) -> Frame? {
        guard let r = windowBounds(cid: cid, wid: wid) else { return nil }
        return Frame(x: r.minX, y: r.minY, width: r.width, height: r.height)
    }

    /// Per-pid AX enumeration. Read-only: never sets anything, 0.15s timeout
    /// per app so a wedged app can't stall the snapshot (§5.2).
    ///
    /// Diagnostic path only — see the type comment. Do not call from the core
    /// queue or from any code an observer event can reach.
    static func axBoundWindowIDs(pids: Set<Int32>) -> Set<WindowID> {
        var out = Set<WindowID>()
        for pid in pids where pid != ownPID {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.15)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                appEl, kAXWindowsAttribute as CFString, &value
            ) == .success, let elements = value as? [AXUIElement] {
                for el in elements {
                    if let wid = PublicPaths.windowID(of: el) {
                        out.insert(wid)
                    }
                }
            }
            for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                var singleVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, attr as CFString, &singleVal) == .success,
                   let el = singleVal as! AXUIElement? {
                    if let wid = PublicPaths.windowID(of: el) {
                        out.insert(wid)
                    }
                }
            }
        }
        return out
    }
}
