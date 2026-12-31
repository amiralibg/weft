// WeftCore/LiveDrag.swift — a tile carried by the mouse, and the others making
// room for it before it is dropped (docs/DESIGN.md §38).
//
// The layout is changed for real only on release. Until then this holds what
// the desktop *looks* like: the starting tree with the carried window dropped
// wherever the pointer has rested. What is on screen is always a layout weft
// would really make, so what is seen is what letting go keeps.

public struct LiveDrag: Sendable, Equatable {
    /// Where the carried window would go.
    public enum Spot: Sendable, Equatable {
        /// Back where it came from.
        case home
        /// On another tile: `DropZone` says how.
        case tile(WindowID, DropZone)
        /// The whole side of the desktop, everything else beside it.
        case edge(Direction)
    }

    public let window: WindowID
    /// The layout as it was when the drag began.
    public let start: Tree
    public let area: Frame
    let config: TilingConfig

    /// The spot the desktop is showing.
    public private(set) var spot = Spot.home
    /// The layout on screen, the carried window's room included.
    public private(set) var shown: Tree
    public private(set) var frames: [WindowID: Frame]
    /// Its place when the drag began.
    private let home: Frame?
    private var candidate = Spot.home
    private var since = 0.0
    private var pointer: (x: Double, y: Double)?
    /// Where the pointer was when `spot` last changed.
    private var settledAt: (x: Double, y: Double)?

    /// How long the pointer rests on a new spot before the windows move. Long
    /// enough to cross a tile on the way to another without disturbing it.
    public static let dwell = 0.12
    /// How far the pointer must go after a change before there can be another.
    /// The windows moving puts something else under a pointer that has not
    /// moved, and answering that would set them going back and forth for ever.
    static let slack = 14.0
    /// This close to the edge of the desktop means its whole side.
    static let edge = 22.0

    public init(window: WindowID, tree: Tree, area: Frame, config: TilingConfig) {
        self.window = window
        start = tree
        self.area = area
        self.config = config
        shown = tree
        frames = layout(tree, in: area, config: config)
        home = frames[window]
    }

    public static func == (a: LiveDrag, b: LiveDrag) -> Bool {
        a.window == b.window && a.start == b.start && a.spot == b.spot && a.candidate == b.candidate
    }

    /// Where the carried window will land.
    public var landing: Frame? { frames[window] }

    /// The other windows' frames: what to write to the desktop.
    public var others: [WindowID: Frame] { frames.filter { $0.key != window } }

    /// The pointer moved. True when the desktop should be drawn again.
    public mutating func moved(x: Double, y: Double, at now: Double) -> Bool {
        pointer = (x, y)
        let next = spot(atX: x, y: y)
        if next != candidate {
            candidate = next
            since = now
        }
        return settle(at: now)
    }

    /// Time passed with the pointer still. True as for `moved`.
    public mutating func settle(at now: Double) -> Bool {
        guard candidate != spot, now - since >= Self.dwell - 0.001, hasMovedOn else { return false }
        return show(candidate)
    }

    /// Whether resting here will change something, so that a caller knows to
    /// come back after `dwell`.
    public var isWaiting: Bool { candidate != spot && hasMovedOn }

    /// Let go. Whatever the pointer is on now counts, rested on or not: a
    /// quick throw at a tile means that tile. True when that is not what was
    /// showing.
    public mutating func release() -> Bool {
        guard candidate != spot, hasMovedOn else { return false }
        return show(candidate)
    }

    /// The drag is off: everything back where it was.
    public mutating func cancel() -> Bool {
        candidate = .home
        settledAt = nil
        return spot != .home && show(.home)
    }

    /// `spot` carried out on a tree that may have changed since the drag began
    /// (a window opened or closed meanwhile).
    public func applied(to tree: Tree) -> Tree { Self.arrange(tree, window, spot) }

    private var hasMovedOn: Bool {
        guard let p = pointer, let s = settledAt else { return true }
        return abs(p.x - s.x) + abs(p.y - s.y) >= Self.slack
    }

    private mutating func show(_ next: Spot) -> Bool {
        spot = next
        settledAt = pointer
        let tree = Self.arrange(start, window, next)
        let same = tree.root.flatMap { a in shown.root.map { a.sameArrangement(as: $0) } } ?? (tree.root == nil && shown.root == nil)
        shown = tree
        guard !same else { return false }
        frames = layout(tree, in: area, config: config)
        return true
    }

    private func spot(atX x: Double, y: Double) -> Spot {
        // Over the room already made for it: nothing to change.
        if let landing, landing.contains(x: x, y: y) { return spot }
        // Back where it started from is back, whichever window has moved in.
        if let home, home.contains(x: x, y: y) { return .home }
        guard x >= area.x - Self.edge, x <= area.x + area.width + Self.edge,
              y >= area.y - Self.edge, y <= area.y + area.height + Self.edge
        else { return .home }
        // Only worth something with more than one window to be beside.
        if start.windows.count > 2 {
            let gaps: [(Direction, Double)] = [
                (.west, x - area.x), (.east, area.x + area.width - x),
                (.north, y - area.y), (.south, area.y + area.height - y),
            ]
            if let near = gaps.min(by: { $0.1 < $1.1 }), near.1 <= Self.edge { return .edge(near.0) }
        }
        let behind = hiddenStackMembers(in: shown)
        for (wid, frame) in frames where wid != window && !behind.contains(wid) && frame.contains(x: x, y: y) {
            return .tile(wid, DropZone.at(x: x, y: y, in: frame))
        }
        // In a gap between tiles: on the way somewhere.
        return candidate
    }

    static func arrange(_ tree: Tree, _ window: WindowID, _ spot: Spot) -> Tree {
        switch spot {
        case .home: tree
        case .tile(let target, let zone): tree.dropping(window, onto: target, zone: zone)
        case .edge(let side): tree.dropping(window, atEdge: side)
        }
    }
}

extension Tree {
    /// Give `id` one whole side of the desktop, half of it, with every other
    /// window sharing the rest as they were.
    public func dropping(_ id: WindowID, atEdge side: Direction) -> Tree {
        guard let root, root.windows.contains(id), let rest = removing(id).root else { return self }
        let first = side == .west || side == .north
        var copy = self
        copy.root = .container(Container(
            layout: side == .west || side == .east ? .splitV : .splitH,
            children: first ? [.window(id), rest] : [rest, .window(id)], ratios: [0.5, 0.5]
        ))
        copy.fullscreen = nil
        return copy.focusing(id)
    }
}
