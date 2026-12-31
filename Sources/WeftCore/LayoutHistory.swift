// WeftCore/LayoutHistory.swift — undo and redo for one desktop's layout.
//
// What is undone is the arrangement: who is beside whom, how big, stacked or
// not. Not which windows exist, which has focus, or which member of a stack is
// in front — so an old arrangement is put back *around the windows there are
// now* (`Tree.rearranged(like:)`). A window closed since is left out of it, and
// one opened since stays beside the neighbour it has.

public struct LayoutHistory: Sendable, Equatable {
    /// Edits that belong to one gesture and are undone as one: every step of
    /// a drag, or a resize key held down. Edits with the same id within `gap`
    /// seconds of each other make a single step.
    public struct Run: Sendable, Equatable {
        public var id: String
        public var gap: Double

        public init(id: String, gap: Double) {
            self.id = id
            self.gap = gap
        }
    }

    public static let limit = 50

    private var past: [Node] = []
    private var future: [Node] = []
    private var lastRun: (id: String, at: Double)?

    public init() {}

    public static func == (a: LayoutHistory, b: LayoutHistory) -> Bool {
        a.past == b.past && a.future == b.future
    }

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    /// Note that the user changed the layout from `before` to `after` (nil:
    /// to something that is not tiled). A change of focus, zoom or front
    /// member is not an edit.
    public mutating func record(from before: Tree, to after: Tree?, run: Run? = nil, at now: Double) {
        guard let root = before.root else { return }
        if let after, let next = after.root, next.sameArrangement(as: root) { return }
        defer { lastRun = run.map { ($0.id, now) } }
        future.removeAll()
        if let run, let last = lastRun, last.id == run.id, now - last.at <= run.gap, !past.isEmpty { return }
        past.append(root)
        if past.count > Self.limit { past.removeFirst(past.count - Self.limit) }
    }

    /// The layout one step back from `current`, or nil when there is none.
    /// Steps that would change nothing now — every window they moved has
    /// closed — are passed over.
    public mutating func undo(from current: Tree) -> Tree? { step(from: current, taking: \.past, leaving: \.future) }

    /// The layout `undo` took away.
    public mutating func redo(from current: Tree) -> Tree? { step(from: current, taking: \.future, leaving: \.past) }

    private mutating func step(
        from current: Tree, taking: WritableKeyPath<LayoutHistory, [Node]>, leaving: WritableKeyPath<LayoutHistory, [Node]>
    ) -> Tree? {
        lastRun = nil
        guard let root = current.root else { return nil }
        while let target = self[keyPath: taking].popLast() {
            let next = current.rearranged(like: target)
            guard let made = next.root, !made.sameArrangement(as: root) else { continue }
            self[keyPath: leaving].append(root)
            return next
        }
        return nil
    }
}

extension Node {
    /// Same windows in the same slots at the same sizes. Which stack member is
    /// in front does not count, nor does what a stack remembers replacing.
    func sameArrangement(as other: Node) -> Bool {
        switch (self, other) {
        case (.window(let a), .window(let b)):
            return a == b
        case (.container(let a), .container(let b)):
            guard a.layout == b.layout, a.children.count == b.children.count else { return false }
            // Stack members share one frame, so their ratios mean nothing.
            if a.layout != .stack {
                guard a.ratios.count == b.ratios.count,
                      zip(a.ratios, b.ratios).allSatisfy({ abs($0 - $1) < 0.0005 })
                else { return false }
            }
            return zip(a.children, b.children).allSatisfy { $0.sameArrangement(as: $1) }
        default:
            return false
        }
    }
}

extension Tree {
    /// This tree's windows, arranged as in `old`. Windows only `old` has are
    /// dropped; windows only this tree has keep their place beside the
    /// neighbour they have here, at the share they have here. Focus stays
    /// where it is, and zoom ends, or the change could not be seen.
    ///
    /// When none of its windows are in `old`, there is nothing to go by and
    /// the tree is returned as it is.
    public func rearranged(like old: Node) -> Tree {
        guard let root else { return self }
        let mine = root.windows
        var base = Tree(root: old)
        for gone in old.windows where !mine.contains(gone) { base = base.removing(gone) }
        guard var placed = base.root else { return self }
        for wid in mine where !placed.windows.contains(wid) {
            guard let spot = Self.spot(for: wid, in: root, among: Set(placed.windows)) else { return self }
            placed = Self.place(wid, spot, in: placed)
        }
        var out = self
        out.root = placed
        out.fullscreen = nil
        return focus.map(out.focusing) ?? out
    }

    /// Where a window sits, in terms of the windows beside it.
    private struct Spot {
        var beside: Set<WindowID>
        var layout: ContainerLayout
        var first: Bool
        /// Its share of the room it and they have together.
        var share: Double
    }

    /// The nearest neighbours of `wid` that are among `known`: its closest
    /// sibling's windows, or failing that its container's siblings, and so on.
    private static func spot(for wid: WindowID, in root: Node, among known: Set<WindowID>) -> Spot? {
        guard case .container(let c) = root,
              let i = c.children.firstIndex(where: { $0.windows.contains(wid) })
        else { return nil }
        if let inner = spot(for: wid, in: c.children[i], among: known) { return inner }
        // The one before it first: a new window opens after the one it split.
        let others = c.children.indices.filter { $0 != i }.sorted {
            let (a, b) = (abs($0 - i), abs($1 - i))
            return a == b ? $0 < $1 : a < b
        }
        for j in others {
            let beside = Set(c.children[j].windows).intersection(known)
            guard !beside.isEmpty else { continue }
            let own = c.ratios.indices.contains(i) ? c.ratios[i] : 1
            let theirs = c.ratios.indices.contains(j) ? c.ratios[j] : 1
            let share = own + theirs > 0 ? own / (own + theirs) : 0.5
            return Spot(beside: beside, layout: c.layout, first: i < j, share: min(max(share, 0.1), 0.9))
        }
        return nil
    }

    private static func place(_ wid: WindowID, _ spot: Spot, in root: Node) -> Node {
        // Next to exactly those windows when they make up one part of the
        // tree; otherwise next to one of them.
        var path = smallestPart(of: root, holding: spot.beside)
        if let part = part(of: root, at: path), Set(part.windows) != spot.beside,
           let one = root.windows.last(where: spot.beside.contains)
        {
            path = smallestPart(of: root, holding: [one])
        }
        // Beside a stack, never inside one it was not in: it would vanish
        // behind the front member.
        if let stack = path.indices.first(where: { n in
            if case .container(let c)? = part(of: root, at: Array(path.prefix(n))) { return c.layout == .stack }
            return false
        }) {
            path = Array(path.prefix(stack))
        }
        guard let neighbour = part(of: root, at: path) else { return root }
        if spot.layout == .stack, case .container(var c) = neighbour, c.layout == .stack {
            c.children.append(.window(wid))
            c.ratios = Array(repeating: 1 / Double(c.children.count), count: c.children.count)
            return swap(in: root, at: path, for: .container(c))
        }
        let pair = Container(
            layout: spot.layout,
            children: spot.first ? [.window(wid), neighbour] : [neighbour, .window(wid)],
            ratios: spot.first ? [spot.share, 1 - spot.share] : [1 - spot.share, spot.share]
        )
        return swap(in: root, at: path, for: .container(pair))
    }

    private static func smallestPart(of node: Node, holding wids: Set<WindowID>) -> [Int] {
        guard case .container(let c) = node,
              let i = c.children.firstIndex(where: { wids.isSubset(of: $0.windows) })
        else { return [] }
        return [i] + smallestPart(of: c.children[i], holding: wids)
    }

    private static func part(of node: Node, at path: [Int]) -> Node? {
        guard let i = path.first else { return node }
        guard case .container(let c) = node, c.children.indices.contains(i) else { return nil }
        return part(of: c.children[i], at: Array(path.dropFirst()))
    }

    private static func swap(in node: Node, at path: [Int], for replacement: Node) -> Node {
        guard let i = path.first else { return replacement }
        guard case .container(var c) = node, c.children.indices.contains(i) else { return node }
        c.children[i] = swap(in: c.children[i], at: Array(path.dropFirst()), for: replacement)
        return .container(c)
    }
}
