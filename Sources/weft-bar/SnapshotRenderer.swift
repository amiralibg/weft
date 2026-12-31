#if DEBUG
import AppKit
import SwiftUI
import WeftBarConfig
import WeftCore
import WeftEngine
import WeftPlatform

/// `weft-bar --render-snapshots <dir>`: draw every Settings pane and Setup
/// page to PNG, in light and dark, and exit. For looking at the windows while
/// changing them without launching the app for real — it creates no menu-bar
/// item, starts nothing, installs nothing, and writes nothing but the images.
/// Debug builds only.
@MainActor
enum SnapshotRenderer {
    static func run(into directory: String) -> Never {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore()
        store.load()
        let health = EngineHealth()
        health.refresh()
        settle(1.0)

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let tag = appearance == .aqua ? "light" : "dark"
            for section in SettingsSection.allCases where !CommandLine.arguments.contains("--only-switcher") {
                render(
                    SettingsView(store: store, health: health, section: section),
                    size: CGSize(width: 980, height: 720),
                    appearance: appearance,
                    to: dir.appendingPathComponent("settings-\(section.rawValue)-\(tag).png")
                )
            }
            // The whole General pane, with the rows a switch reveals. Set
            // without `bind`, so nothing is saved.
            let width = store.singleWindowMaxWidth
            store.singleWindowMaxWidth = 2000
            render(
                SettingsView(store: store, health: health, section: .general),
                size: CGSize(width: 980, height: 1500), appearance: appearance,
                to: dir.appendingPathComponent("settings-general-tall-\(tag).png")
            )
            store.singleWindowMaxWidth = width
            // Tall enough to show the whole Workspaces pane, inspector and all.
            render(
                SettingsView(store: store, health: health, section: .workspaces),
                size: CGSize(width: 980, height: 1500),
                appearance: appearance,
                to: dir.appendingPathComponent("settings-workspaces-tall-\(tag).png")
            )
            // The narrowest the window goes: the inspector once made the pane
            // wider than this and cut the cards off at both edges.
            render(
                SettingsView(store: store, health: health, section: .workspaces),
                size: CGSize(width: 840, height: 1500),
                appearance: appearance,
                to: dir.appendingPathComponent("settings-workspaces-narrow-\(tag).png")
            )
            for (name, state) in switcherSamples() {
                render(
                    SwitcherView(state: state).background(.regularMaterial),
                    size: SwitcherView.size(for: state), appearance: appearance, settleFor: 0.5,
                    to: dir.appendingPathComponent("switcher-\(name)-\(tag).png")
                )
            }
            if CommandLine.arguments.contains("--only-switcher") { continue }
            // The shortcut builder: a new shortcut, which opens on the list of
            // everything a shortcut can do, and one with two steps.
            let context = ShortcutContext(
                workspaces: store.spaces.map(\.label), modes: ["resize"], displays: DisplayCatalog.current()
            )
            render(
                ShortcutEditor(row: nil, isModeLayer: false, context: context, others: [],
                               onSave: { _, _ in }, onDelete: nil, onCancel: {}),
                size: CGSize(width: 620, height: ShortcutEditor.height), appearance: appearance,
                to: dir.appendingPathComponent("shortcut-new-\(tag).png")
            )
            render(
                ShortcutEditor(
                    row: KeyRow(chord: "alt-shift-m", steps: ["space move-window 3", "app toggle com.apple.mail"]),
                    isModeLayer: false, context: context,
                    others: [KeyRow(chord: "alt-shift-m", steps: ["stack all"])],
                    onSave: { _, _ in }, onDelete: {}, onCancel: {}
                ),
                size: CGSize(width: 620, height: ShortcutEditor.height), appearance: appearance,
                to: dir.appendingPathComponent("shortcut-edit-\(tag).png")
            )
            // Setup is dark either way; once is enough.
            if appearance == .darkAqua {
                for page in [SetupModel.Page.install, .welcome, .workspacesIntro, .keys, .permissions, .done] {
                    let model = SetupModel()
                    model.page = page
                    render(
                        SetupView(model: model) {},
                        size: SetupView.size,
                        appearance: appearance,
                        // Long enough for every headline and card to arrive.
                        settleFor: 2.4,
                        to: dir.appendingPathComponent("setup-\(page).png")
                    )
                }
            }
        }
        exit(0)
    }

    /// `weft-bar --preview-setup`: Setup on screen, on its own, walking
    /// through every page a few seconds apart and then quitting. For watching
    /// what a still cannot show — the stage's motion between pages — without
    /// starting a second WeftBar: no menu-bar item, no hotkeys, no engine.
    /// Prints the window number, so `screencapture -l` can film it.
    static func previewSetup() -> Never {
        let model = SetupModel()
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: SetupView.size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: SetupView(model: model) {})
        window.center()
        window.orderFrontRegardless()
        print("window \(window.windowNumber)")
        fflush(stdout)
        // Under the real event loop, not `settle`: window occlusion — what
        // the stage's animations start and stop on — only arrives through it.
        for (index, page) in SetupModel.Page.steps.dropFirst().enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + 3 * Double(index)) {
                print("page \(page)")
                fflush(stdout)
                withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { model.page = page }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + 3 * Double(SetupModel.Page.steps.count - 1)) {
            exit(0)
        }
        NSApplication.shared.run()
        exit(0)
    }

    /// The switcher with made-up windows: held, searching, many, and as it
    /// looks without Screen Recording.
    private static func switcherSamples() -> [(String, SwitcherState)] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let titles = ["notes.md — weft", "", "Quarterly plan with a rather long title that runs out of room", "Inbox (3)", "~/Code — zsh", "Trip photos"]
        func sample(_ n: Int, searching: Bool, pictures: Bool, query: String = "") -> SwitcherState {
            let entries = (0..<n).map { i in
                let app = apps[i % max(apps.count, 1)]
                return SwitcherEntry(
                    id: UInt32(i + 1), pid: app.processIdentifier, app: app.localizedName ?? "App", title: titles[i % titles.count],
                    desktop: ["main", "code", "web"][i % 3], place: i == 5 && searching ? .minimized : .open
                )
            }
            let state = SwitcherState()
            state.searching = searching
            state.model = SwitcherModel(entries: entries, current: 1)
            if !query.isEmpty { state.model.search(query) }
            state.maxGridHeight = 800
            state.grid = SwitcherGrid.fit(count: n, width: 1430, height: 800)
            if pictures { for e in entries { state.pictures[e.id] = samplePicture(Int(e.id)) } }
            return state
        }
        return [
            ("held", sample(8, searching: false, pictures: true)), ("two", sample(2, searching: false, pictures: true)),
            ("many", sample(26, searching: false, pictures: true)), ("search", sample(8, searching: true, pictures: true)),
            ("filtered", sample(8, searching: true, pictures: true, query: "code")),
            ("nothing", sample(8, searching: true, pictures: true, query: "zzz")),
            ("icons", sample(5, searching: false, pictures: false)),
        ]
    }

    /// `weft-bar --preview-switcher <file>`: the real panel, opened, stepped and
    /// closed as a held key does it, with made-up windows; a picture of it goes
    /// to the file. Then once more with this Mac's windows, not pictured, for
    /// how long their previews take. No engine, so nothing is switched to.
    static func previewSwitcher(to path: String) -> Never {
        let switcher = WindowSwitcher()
        let sample = switcherSamples()[0].1
        var clock = Date()
        func report(_ what: String) {
            print("\(what) (+\(Int(Date().timeIntervalSince(clock) * 1000)) ms): \(switcher.debugState)")
            fflush(stdout)
        }
        switcher.handle(.begin(sample.model))
        report("pressed")
        settle(0.05); report("50 ms, still a tap")
        settle(0.12); report("170 ms, held")
        switcher.handle(.key(.step(1))); switcher.handle(.key(.move(dx: 0, dy: 1)))
        settle(0.2); report("stepped, down")
        // Over white and over black, with both appearances: the panel is
        // see-through, and its text has to read over whatever is there.
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let frame = switcher.debugFrame.insetBy(dx: -24, dy: -24)
        let backdrop = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        backdrop.level = .floating
        for (name, color) in [("white", NSColor.white), ("black", NSColor.black)] {
            backdrop.backgroundColor = color
            backdrop.orderFrontRegardless()
            for look in [NSAppearance.Name.aqua, .darkAqua] {
                NSApp.appearance = NSAppearance(named: look)
                settle(0.25)
                let shot = Process()
                shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                let top = (NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY) - frame.maxY
                shot.arguments = ["-x", "-R", "\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height))",
                                  path + "-\(name)-\(look == .aqua ? "light" : "dark").png"]
                try? shot.run(); shot.waitUntilExit()
            }
        }
        NSApp.appearance = nil
        backdrop.orderOut(nil)
        switcher.handle(.key(.commit)); settle(0.05); report("let go")

        let real = WorldReader.snapshot().windows.map {
            SwitcherEntry(id: $0.id, pid: $0.pid, app: $0.app, title: "", desktop: "")
        }
        let started = Date()
        switcher.handle(.begin(SwitcherModel(entries: real, current: nil)))
        while switcher.debugPictures < real.count, Date().timeIntervalSince(started) < 3 { settle(0.005) }
        print("\(switcher.debugPictures) of \(real.count) real previews in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        switcher.handle(.key(.cancel)); settle(0.05); report("escape")
        // Quick taps, the second opening on: the panel must not appear.
        for _ in 0..<3 {
            clock = Date()
            switcher.handle(.begin(sample.model)); report("again")
            settle(0.05); report("50 ms")
            switcher.handle(.key(.commit)); settle(0.1); report("let go")
        }
        exit(0)
    }

    private static func samplePicture(_ n: Int) -> CGImage? {
        let shapes = [(480, 300), (300, 420), (480, 150), (420, 300)], (w, h) = shapes[n % shapes.count]
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let dark = n % 2 == 0
        c.setFillColor(dark ? CGColor(red: 0.12, green: 0.13, blue: 0.18, alpha: 1) : CGColor(gray: 0.97, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.setFillColor(CGColor(gray: dark ? 0.55 : 0.6, alpha: 1))
        for y in stride(from: 20, to: h - 30, by: 18) { c.fill(CGRect(x: 20, y: y, width: 60 + (y * 37 + n * 53) % max(w - 120, 1), height: 6)) }
        return c.makeImage()
    }

    private static func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func render<V: View>(
        _ view: V, size: CGSize, appearance: NSAppearance.Name, settleFor seconds: TimeInterval = 0.9, to url: URL
    ) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        // Far off every display, so nothing is seen and nothing is tiled.
        let window = NSWindow(
            contentRect: CGRect(x: -30000, y: -30000, width: size.width, height: size.height),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        settle(seconds)
        // Composited by the WindowServer, so SwiftUI's own layers, materials
        // and glass are all in it — `cacheDisplay` captures only the
        // AppKit-drawn half of a SwiftUI view.
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", url.path]
        try? shot.run()
        shot.waitUntilExit()
        window.orderOut(nil)
    }
}
#endif
