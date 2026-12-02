import AppKit
import Foundation
import WeftPlatform

/// `weftctl service …`: weft's login service. Since 0.9.25 the engine runs
/// inside WeftBar.app, so the service starts the app (`WeftService`).
public enum ServiceManager {
    public static var label: String { WeftService.label }
    public static var plistURL: URL { WeftService.plistURL }
    public static var logDirectory: URL { WeftService.logDirectory }
    public static var errLogURL: URL { WeftService.logURL }
    public static var legacyLogPaths: [String] { WeftService.legacyLogPaths }

    /// The app to register: `--app <path>` if given, else the usual places.
    static func app(from args: [String]) -> URL? {
        if let i = args.firstIndex(of: "--app"), i + 1 < args.count {
            return URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath)
        }
        return WeftService.locateApp(near: URL(fileURLWithPath: CommandLine.arguments[0]))
    }

    public static func install(args: [String] = []) {
        guard let app = app(from: args) else {
            fputs("weftctl: no WeftBar.app in ~/Applications or /Applications (pass --app <path>)\n", stderr)
            exit(1)
        }
        let (ok, message) = WeftService.install(app: app, start: !args.contains("--no-start"))
        print("weftctl: \(message)")
        if !ok { exit(1) }
    }

    public static func uninstall() {
        WeftService.uninstall()
        terminateRunningApps()
        print("weftctl: service \(label) uninstalled")
    }

    public static func start() {
        if WeftService.bootstrapIfNeeded() {
            print("weftctl: started")
        } else if let app = WeftService.locateApp() {
            // No service registered: open the app itself.
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            print("weftctl: opened \(app.path) (no login service — `weftctl service install` registers one)")
        } else {
            fputs("weftctl: nothing to start. Install weft first.\n", stderr)
        }
    }

    /// Stop weft until it is started again or the next login. The job is
    /// unloaded, and a copy opened by hand is asked to quit as well.
    public static func stop() {
        WeftService.bootout()
        terminateRunningApps()
        print("weftctl: stopped")
    }

    public static func restart() {
        if WeftService.isLoaded(), WeftService.kickstart(restart: true) {
            print("weftctl: restarted")
            return
        }
        stop()
        // Give the quitting copy time to save its layouts and release the socket.
        for _ in 0..<40 where runningApps().isEmpty == false { usleep(50_000) }
        start()
    }

    public static func status() {
        if let pid = WeftService.runningPID() {
            print("weftctl: service is ACTIVE (pid \(pid))")
        } else if WeftService.isLoaded() {
            print("weftctl: service is loaded but weft is not running (quit, or not started yet)")
        } else {
            print("weftctl: service is NOT LOADED")
        }
        if let exe = WeftService.registeredExecutable() { print("  starts: \(exe)") }
        let others = runningApps().filter { $0.processIdentifier != WeftService.runningPID() }
        for app in others {
            print("  also running outside the service: pid \(app.processIdentifier) \(app.bundleURL?.path ?? "")")
        }
        if FileManager.default.fileExists(atPath: WeftService.legacyPlistURL.path) {
            print("  [!] a 0.9.24 weftd service is still registered — `weftctl service install` removes it")
        }
    }

    static func runningApps() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: WeftService.bundleID)
            .filter { !$0.isTerminated }
    }

    private static func terminateRunningApps() {
        for app in runningApps() { app.terminate() }
    }
}
