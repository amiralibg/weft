import AppKit
import WeftCore

/// The highlight that shows where a dragged window will land.
///
/// A borderless, click-through panel over the target part of the tile under
/// the pointer: the whole tile for a swap, half of it for a join. It can be
/// drawn here because the engine runs inside WeftBar since 0.9.25 — weftd had
/// no windows of its own to draw with. Its own windows are never tiled (the
/// world reader skips this process).
///
/// Every call hops to the main thread; callers are on the engine's queues.
final class DropPreview: @unchecked Sendable {
    private var panel: NSPanel?
    private var shown: Frame?

    func show(_ frame: Frame) {
        DispatchQueue.main.async { [self] in
            guard shown != frame else { return }
            let first = shown == nil
            shown = frame
            let panel = self.panel ?? makePanel()
            self.panel = panel
            let rect = Self.cocoaRect(frame)
            if first {
                panel.setFrame(rect, display: true)
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.1
                    panel.animator().alphaValue = 1
                }
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(rect, display: true)
                }
            }
        }
    }

    func hide() {
        DispatchQueue.main.async { [self] in
            guard shown != nil, let panel else { return }
            shown = nil
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.1
                panel.animator().alphaValue = 0
            }, completionHandler: {
                // A drag that started again meanwhile has shown it anew.
                if self.shown == nil { panel.orderOut(nil) }
            })
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        let view = NSView()
        view.wantsLayer = true
        if let layer = view.layer {
            let accent = NSColor(srgbRed: 0.478, green: 0.635, blue: 0.968, alpha: 1)
            layer.backgroundColor = accent.withAlphaComponent(0.22).cgColor
            layer.borderColor = accent.withAlphaComponent(0.9).cgColor
            layer.borderWidth = 2
            layer.cornerRadius = 10
        }
        panel.contentView = view
        return panel
    }

    /// weft's frames are top-left origin across every display; AppKit's are
    /// bottom-left, measured from the primary display.
    private static func cocoaRect(_ f: Frame) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let inset = 6.0
        return NSRect(
            x: f.x + inset, y: primaryHeight - f.y - f.height + inset,
            width: max(f.width - 2 * inset, 1), height: max(f.height - 2 * inset, 1)
        )
    }
}
