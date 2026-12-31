import AppKit
import SwiftUI
import WeftCore
import WeftEngine
import WeftPlatform

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The window switcher: every window as a card, most recently used first.
///
/// Two ways in, one panel. Held open by a key (`switcher next`), it is up only
/// while the key's modifier is down and never takes focus: the event tap has
/// the keys, and the window underneath keeps its own. Opened with ⌃⌥Space it
/// stays, takes typing to narrow the list, and goes when a choice is made.
@MainActor
final class WindowSwitcher: NSObject, NSWindowDelegate {
    private let panel = KeyPanel(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
    )
    private let state = SwitcherState()
    private var pendingShow: DispatchWorkItem?
    private var pendingForget: DispatchWorkItem?
    private var keys: Any?
    /// The key is down: between its press and its release.
    private var held = false
    /// Goes up with every opening, so pictures asked for by an earlier one
    /// are dropped.
    private var generation = 0
    private let pictures = DispatchQueue(label: "weft.switcher.pictures", qos: .userInitiated, attributes: .concurrent)

    /// A tap shorter than this switches without the panel: a flash of cards on
    /// the way to the last window is noise.
    private static let showDelay = 0.11
    /// Pictures are kept this long after closing, for the next opening to
    /// start from.
    private static let keepPictures = 20.0

    override init() {
        super.init()
        // Over everything, a fullscreen app included, and on whichever desktop
        // is in front.
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hasShadow = true
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.delegate = self

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        // A mask rather than a layer's corner radius: the window's shadow
        // follows it, where the other left square corners in the shadow.
        blur.maskImage = Self.mask(radius: 22)
        blur.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        let host = NSHostingView(rootView: SwitcherView(state: state))
        host.frame = blur.bounds
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        blur.addSubview(host)
        panel.contentView = blur

        state.onPick = { [weak self] in self?.pick($0) }
        state.onSearch = { [weak self] text in
            guard let self else { return }
            state.model.search(text)
            // The panel keeps its size while typing; cards leaving is enough
            // movement.
        }
    }

    private static func mask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // MARK: Held

    /// The engine's keys, in order.
    func handle(_ update: SwitcherUpdate) {
        switch update {
        case .begin(let model):
            close()
            held = true
            state.searching = false
            present(model)
            let show = DispatchWorkItem { [weak self] in self?.bringUp() }
            pendingShow = show
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: show)
        case .key(let key):
            guard held else { return }
            switch key {
            case .step(let n):
                state.model.step(n)
                bringUp()
            case .move(let dx, let dy):
                state.model.move(dx: dx, dy: dy, columns: state.grid.columns)
                bringUp()
            case .commit:
                let target = state.model.selected?.id
                close()
                if let target { EngineHost.engine?.switchTo(target) }
            case .cancel:
                close()
            case .begin:
                break
            }
        }
    }

    // MARK: Searching

    func toggle() {
        panel.isVisible ? close() : search()
    }

    private func search() {
        close()
        guard let engine = EngineHost.engine else { return }
        state.searching = true
        state.loading = true
        present(SwitcherModel(entries: [], current: nil))
        bringUp()
        panel.makeKey()
        let opened = generation
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, panel.isKeyWindow else { return event }
            return typed(event) ? nil : event
        }
        // The panel first, the windows into it: asking apps which of their
        // windows are in the Dock can take a moment.
        Task.detached(priority: .userInitiated) {
            let model = engine.switcherWindows()
            await MainActor.run { [weak self] in
                guard let self, generation == opened, panel.isVisible else { return }
                let typed = state.model.query
                state.loading = false
                present(model)
                if !typed.isEmpty { state.model.search(typed) }
                bringUp()
            }
        }
    }

    /// The keys that are not text. True when one was.
    private func typed(_ event: NSEvent) -> Bool {
        let back = event.modifierFlags.contains(.shift)
        switch Int(event.keyCode) {
        case 53: close()
        case 36, 76: if let id = state.model.selected?.id { pick(id) }
        case 48: state.model.step(back ? -1 : 1)
        case 125: state.model.move(dx: 0, dy: 1, columns: state.grid.columns)
        case 126: state.model.move(dx: 0, dy: -1, columns: state.grid.columns)
        // Sideways moves through the cards until there is text to move in.
        case 123 where state.model.query.isEmpty: state.model.step(-1)
        case 124 where state.model.query.isEmpty: state.model.step(1)
        default: return false
        }
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        if state.searching { close() }
    }

    // MARK: Panel

    private func pick(_ id: WindowID) {
        if held { EngineHost.engine?.releaseSwitcherKeys() }
        close()
        EngineHost.engine?.switchTo(id)
    }

    private func present(_ model: SwitcherModel) {
        pendingForget?.cancel()
        state.model = model
        let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let width = area.width * 0.86 - SwitcherView.padding * 2
        let height = area.height * 0.82 - SwitcherView.padding * 2 - (state.searching ? SwitcherView.fieldHeight : 0)
        state.maxGridHeight = height
        state.grid = SwitcherGrid.fit(count: model.entries.count, width: width, height: height)
        loadPictures(model)
    }

    private func bringUp() {
        pendingShow?.cancel()
        pendingShow = nil
        let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let size = SwitcherView.size(for: state)
        let frame = NSRect(
            x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(),
            width: size.width, height: size.height
        )
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        if !panel.isVisible {
            state.pointerAtOpen = NSEvent.mouseLocation
            panel.orderFrontRegardless()
        }
    }

    private func close() {
        pendingShow?.cancel()
        pendingShow = nil
        held = false
        generation += 1
        if let keys { NSEvent.removeMonitor(keys) }
        keys = nil
        if panel.isVisible { panel.orderOut(nil) }
        state.searching = false
        state.loading = false
        pendingForget?.cancel()
        let forget = DispatchWorkItem { [weak self] in
            guard let self, !panel.isVisible, !held else { return }
            state.pictures = [:]
            state.icons = [:]
        }
        pendingForget = forget
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepPictures, execute: forget)
    }

    /// Pictures arrive as they are taken, the selected window's and its
    /// neighbours' first — the list is already in that order.
    private func loadPictures(_ model: SwitcherModel) {
        let wanted = generation
        let present = Set(model.entries.map(\.id))
        state.pictures = state.pictures.filter { present.contains($0.key) }
        let pixels = Int(state.grid.cardWidth * 2)
        let queue = pictures
        let ids = model.entries.map(\.id)
        // A few at a time: the WindowServer takes them one by one anyway, and
        // it has a desktop to draw.
        DispatchQueue.global(qos: .userInitiated).async {
            let slots = DispatchSemaphore(value: 3)
            for id in ids {
                slots.wait()
                queue.async {
                    defer { slots.signal() }
                    guard let image = WindowPictures.picture(of: id, maxPixels: pixels) else { return }
                    let box = PictureBox(image: image)
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == wanted else { return }
                            self.state.pictures[id] = box.image
                        }
                    }
                }
            }
        }
    }
}

#if DEBUG
extension WindowSwitcher {
    var debugFrame: NSRect { panel.frame }
    var debugPictures: Int { state.pictures.count }
    var debugState: String {
        "visible \(panel.isVisible), key \(panel.isKeyWindow), \(Int(panel.frame.width))x\(Int(panel.frame.height)), "
            + "selected \(state.model.selected.map { "\($0.id)" } ?? "none") of \(state.model.shown.count)"
    }
}
#endif

/// A CGImage is immutable, and not marked as safe to hand between threads.
private struct PictureBox: @unchecked Sendable { let image: CGImage }
