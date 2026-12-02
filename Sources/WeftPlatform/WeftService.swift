import Foundation

/// weft's login service, shared by `weftctl service` and WeftBar.
///
/// Since 0.9.25 weft is one app: the engine runs inside WeftBar.app, so the
/// launchd agent starts the app's own executable. launchd rather than a login
/// item for one reason, the same one weftd had: a window manager that crashes
/// should come back by itself. `KeepAlive.SuccessfulExit = false` restarts it
/// after a crash and leaves it stopped after Quit Weft, which exits cleanly.
public enum WeftService {
    public static let label = "com.weft.app"
    /// The 0.9.24-and-earlier daemon agent, removed on upgrade.
    public static let legacyLabel = "com.weft.weftd"
    public static let bundleID = "com.weft.bar"

    static var agents: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
    }

    public static var plistURL: URL { agents.appendingPathComponent("\(label).plist") }
    public static var legacyPlistURL: URL { agents.appendingPathComponent("\(legacyLabel).plist") }

    public static var logDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/weft")
    }

    /// The engine's log. The app redirects its own stderr here when it has
    /// no terminal; the plist points launchd at the same file.
    public static var logURL: URL { logDirectory.appendingPathComponent("weft.log") }

    /// Where older installs logged, still read by `weftctl logs` so an
    /// upgrade does not hide the log that has the problem in it.
    public static var legacyLogPaths: [String] {
        [
            logDirectory.appendingPathComponent("weftd.err.log").path,
            logDirectory.appendingPathComponent("weftd.log").path,
            "/tmp/weftd.err.log", "/tmp/weftd.out.log",
        ]
    }

    private static var target: String { "gui/\(getuid())/\(label)" }

    /// The executable inside a WeftBar.app bundle.
    public static func executable(inApp app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS/WeftBar")
    }

    /// The WeftBar.app to register: the bundle holding `near` (a `weftctl`
    /// run from inside the app), else ~/Applications, else /Applications.
    public static func locateApp(near: URL? = nil) -> URL? {
        if let near {
            var url = near.resolvingSymlinksInPath()
            for _ in 0..<4 {
                url.deleteLastPathComponent()
                if url.pathExtension == "app",
                   FileManager.default.isExecutableFile(atPath: executable(inApp: url).path)
                {
                    return url
                }
            }
        }
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/WeftBar.app"),
            URL(fileURLWithPath: "/Applications/WeftBar.app"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: executable(inApp: $0).path) }
    }

    public static func plist(appExecutable: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(appExecutable)</string>
            </array>
            <key>AssociatedBundleIdentifiers</key>
            <array>
                <string>\(bundleID)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>LimitLoadToSessionType</key>
            <string>Aqua</string>
            <key>ProcessType</key>
            <string>Interactive</string>
            <key>AbandonProcessGroup</key>
            <true/>
            <key>StandardOutPath</key>
            <string>\(logURL.path)</string>
            <key>StandardErrorPath</key>
            <string>\(logURL.path)</string>
        </dict>
        </plist>
        """
    }

    /// The executable the installed plist starts, if there is one.
    public static func registeredExecutable() -> String? {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String]
        else { return nil }
        return args.first
    }

    /// Whether launchd has the job loaded (running or not).
    public static func isLoaded() -> Bool {
        launchctl(["print", target]).code == 0
    }

    /// The pid launchd is running the job as, if it is running.
    public static func runningPID() -> Int32? {
        let (code, out) = launchctl(["print", target])
        guard code == 0 else { return nil }
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("pid = "), let pid = Int32(t.dropFirst(6)) { return pid }
        }
        return nil
    }

    /// Write the plist for `app` and load it, which starts it (RunAtLoad).
    /// `start` true restarts a job already loaded; false leaves a loaded job
    /// for this same app alone — for installers that run as the app's child,
    /// which then hands over to launchd as it quits. Also removes the 0.9.24
    /// daemon.
    @discardableResult
    public static func install(app: URL, start: Bool) -> (ok: Bool, message: String) {
        removeLegacy()
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let exe = executable(inApp: app).path
        let previous = registeredExecutable()
        let content = plist(appExecutable: exe)
        do {
            try content.write(to: plistURL, atomically: true, encoding: .utf8)
        } catch {
            return (false, "could not write \(plistURL.path): \(error)")
        }
        if isLoaded() {
            if start {
                // Bootout first: `bootstrap` over a loaded job fails and
                // changes nothing, which left the previous build running
                // after every update.
                _ = launchctl(["bootout", target])
            } else if previous != exe {
                // Loaded for another copy of the app: reload it, or a
                // kickstart would start that one.
                _ = launchctl(["bootout", target])
            } else {
                // Already registered to this app, and the caller (the app's
                // own installer, a child of the running app) does not want it
                // restarted: nothing to do.
                return (true, "\(label) already starts \(app.path)")
            }
        }
        // RunAtLoad starts it as it loads. When the app registers itself,
        // that second copy finds the first running and steps aside; the app
        // hands over to launchd as it quits.
        let (code, out) = launchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
        if code != 0 { return (false, "launchctl bootstrap: \(out)") }
        return (true, "registered \(label) → \(app.path)")
    }

    /// Stop and unregister, the current agent and the legacy one.
    public static func uninstall() {
        _ = launchctl(["bootout", target])
        try? FileManager.default.removeItem(at: plistURL)
        removeLegacy()
    }

    /// The 0.9.24 `weftd` agent and binary. Two engines driving the same
    /// windows is a fight, so this goes before the app's own starts.
    public static func removeLegacy() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(legacyLabel)"])
        try? FileManager.default.removeItem(at: legacyPlistURL)
        let bins = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/weftd"),
        ]
        for b in bins where FileManager.default.fileExists(atPath: b.path) {
            try? FileManager.default.removeItem(at: b)
        }
    }

    /// Start the job (it must be loaded). `restart` kills a running one first.
    @discardableResult
    public static func kickstart(restart: Bool = false) -> Bool {
        launchctl(["kickstart"] + (restart ? ["-k"] : []) + [target]).code == 0
    }

    /// Unload the job: stops it now, and it comes back at the next login.
    public static func bootout() {
        _ = launchctl(["bootout", target])
    }

    /// Load the plist if it is not loaded (which also starts it).
    public static func bootstrapIfNeeded() -> Bool {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return false }
        if isLoaded() { return kickstart() }
        return launchctl(["bootstrap", "gui/\(getuid())", plistURL.path]).code == 0
    }

    @discardableResult
    public static func launchctl(_ arguments: [String]) -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
