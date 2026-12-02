import AppKit
import Foundation
import WeftEngine
import WeftIPC
import WeftPlatform

/// Runs weft's engine inside this app.
///
/// One app since 0.9.25: the tiling, the keybinds and the socket live in
/// WeftBar's process, so there is one thing to install, one row per Privacy
/// pane, and Quit means quit. The login service starts this executable; a
/// crash brings it back, a clean quit does not (`WeftService`).
@MainActor
enum EngineHost {
    private(set) static var engine: WeftEngine?
    private static var activity: NSObjectProtocol?

    /// Whether launchd started this process as weft's login service.
    nonisolated static var isLaunchdJob: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == WeftService.label
    }

    nonisolated static var ownExecutable: String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().path
    }

    /// The login service starts this very app (not another copy elsewhere).
    nonisolated static var serviceIsOurs: Bool {
        guard let registered = WeftService.registeredExecutable() else { return false }
        return URL(fileURLWithPath: registered).resolvingSymlinksInPath().path == ownExecutable
    }

    /// Another weft is already running — another WeftBar, or an engine still
    /// answering on the socket (a `swift run` build, a 0.9.24 weftd). Two
    /// engines driving the same windows is a fight, so this one steps aside.
    static func anotherInstanceRunning() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .contains(where: {
                   // LaunchServices can list a copy for a moment after it
                   // has exited; the handover starts this one right then.
                   $0.processIdentifier != me && !$0.isTerminated && kill($0.processIdentifier, 0) == 0
               })
        {
            return true
        }
        return IPCClient.sendCommand(path: IPCPaths.socketPath(), command: "query version") != nil
    }

    /// Opened from Finder (or `open`) while the login service is registered
    /// to this app: quit and let launchd start it, so the weft that runs is
    /// always the one that comes back after a crash. Skipped when the launch
    /// asks for a window, which a launchd start would not open.
    nonisolated static func shouldHandOver(arguments: [String]) -> Bool {
        guard !isLaunchdJob, serviceIsOurs else { return false }
        return !arguments.contains(where: windowArgs.contains)
    }

    /// Start launchd's copy once this process has gone, then go.
    static func handOverToLaunchd() -> Never {
        runAfterExit("launchctl bootstrap gui/\(getuid()) '\(WeftService.plistURL.path)' 2>/dev/null"
            + " || launchctl kickstart gui/\(getuid())/\(WeftService.label)")
        exit(0)
    }

    // MARK: Window requests from a second copy

    nonisolated static let showNotification = Notification.Name("com.weft.bar.show-window")
    nonisolated static let windowArgs = ["--settings", "--setup", "--cheatsheet"]

    nonisolated private static var pendingRequestURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/weft/pending-window")
    }

    /// A second copy was opened to show a window (`open -a WeftBar --args
    /// --setup`, the installers): pass the request to the running one. Both
    /// a notification, for a copy already listening, and a file, for one
    /// still starting up — the installers open the app while launchd is
    /// starting it.
    nonisolated static func forwardWindowRequest(_ arguments: [String]) {
        guard let arg = arguments.first(where: windowArgs.contains) else { return }
        try? FileManager.default.createDirectory(
            at: pendingRequestURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? arg.write(to: pendingRequestURL, atomically: true, encoding: .utf8)
        DistributedNotificationCenter.default().postNotificationName(
            showNotification, object: arg, userInfo: nil, deliverImmediately: true
        )
    }

    /// The request a second copy left, if any, consumed.
    static func takePendingWindowRequest() -> String? {
        guard let arg = try? String(contentsOf: pendingRequestURL, encoding: .utf8) else { return nil }
        let written = (try? FileManager.default.attributesOfItem(atPath: pendingRequestURL.path))?[.modificationDate] as? Date
        try? FileManager.default.removeItem(at: pendingRequestURL)
        // Stale after a minute: a request nobody picked up then is not one
        // the user is still waiting on.
        guard let written, Date().timeIntervalSince(written) < 60 else { return nil }
        return arg.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func start() {
        removeSwappedOutCopy()
        // An accessory app with no window on screen is App Nap's first
        // candidate, and a napping window manager answers a keypress late.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "weft tiles windows and runs keybinds"
        )
        engine = WeftEngine.start()
        if engine == nil {
            fputs("weft: the engine did not start (no display)\n", stderr)
        }
    }

    /// app-install.sh renames the unsigned app aside when it swaps in the
    /// signed one; that copy was this process until the relaunch.
    private static func removeSwappedOutCopy() {
        let old = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(".WeftBar.app.old")
        guard FileManager.default.fileExists(atPath: old.path) else { return }
        try? FileManager.default.removeItem(at: old)
    }

    static func stop() {
        engine?.stop()
    }

    /// Restart weft: the whole app, engine included. Needed after a
    /// permission lands mid-run — macOS keeps an untrusted process's AX
    /// connections untrusted for its lifetime.
    static func relaunch() {
        if isLaunchdJob {
            // launchd kills this process (SIGTERM: layouts saved) and starts
            // a fresh one, without the respawn throttle a crash would get.
            runAfterExit("launchctl kickstart -k gui/\(getuid())/\(WeftService.label)", wait: false)
            return
        }
        if serviceIsOurs {
            stop()
            handOverToLaunchd()
        }
        let bundle = Bundle.main.bundleURL.path
        stop()
        runAfterExit("/usr/bin/open '\(bundle)'")
        exit(0)
    }

    /// Run `command` from a detached shell, after this process has exited
    /// when `wait` is set. AbandonProcessGroup in the plist (and the
    /// absence of launchd outside it) lets the shell outlive the app.
    private static func runAfterExit(_ command: String, wait: Bool = true) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = (wait ? "while kill -0 \(pid) 2>/dev/null; do sleep 0.05; done; " : "") + command
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
