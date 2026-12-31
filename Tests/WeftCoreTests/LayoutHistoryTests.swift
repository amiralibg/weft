import Testing
@testable import WeftCore

private func split(_ l: ContainerLayout, _ c: [Node], _ r: [Double]) -> Node {
    .container(Container(layout: l, children: c, ratios: r))
}
private func w(_ id: WindowID) -> Node { .window(id) }
private func tree(_ root: Node?, focus: WindowID? = nil) -> Tree { Tree(root: root, focus: focus ?? root?.windows.first) }

private let ab = tree(split(.splitV, [w(1), w(2)], [0.5, 0.5]))
private let ab70 = tree(split(.splitV, [w(1), w(2)], [0.7, 0.3]))
private let stacked = tree(split(.stack, [w(1), w(2)], [0.5, 0.5]))

@Test func undoThenRedoGoesThereAndBack() {
    var h = LayoutHistory()
    h.record(from: ab, to: ab70, at: 0)
    h.record(from: ab70, to: stacked, at: 5)
    let one = h.undo(from: stacked)
    #expect(one?.root == ab70.root)
    let two = h.undo(from: one!)
    #expect(two?.root == ab.root)
    let none = h.undo(from: two!)
    #expect(none == nil)
    let again = h.redo(from: two!)
    #expect(again?.root == ab70.root)
    let last = h.redo(from: again!)
    #expect(last?.root?.sameArrangement(as: stacked.root!) == true)
    #expect(!h.canRedo)
}

@Test func aNewEditForgetsWhatWasUndone() {
    var h = LayoutHistory()
    h.record(from: ab, to: ab70, at: 0)
    _ = h.undo(from: ab70)
    #expect(h.canRedo)
    h.record(from: ab, to: stacked, at: 1)
    #expect(!h.canRedo)
}

@Test func focusZoomAndTheFrontMemberAreNotEdits() {
    var h = LayoutHistory()
    h.record(from: ab, to: ab.focusing(2), at: 0)
    h.record(from: ab, to: ab.togglingFullscreen(), at: 1)
    h.record(from: stacked, to: stacked.cyclingStack(by: 1), at: 2)
    #expect(!h.canUndo)
}

/// Every step of a drag, and a held resize key, is one thing to undo.
@Test func oneGestureIsOneStep() {
    var h = LayoutHistory()
    var t = ab
    for i in 1...20 {
        let next = t.resizing(focused: 1, axis: .horizontal, delta: 10, totalSize: 1000)
        h.record(from: t, to: next, run: .init(id: "resize 1", gap: 1), at: Double(i) * 0.1)
        t = next
    }
    let back = h.undo(from: t)
    #expect(back?.root == ab.root)
    #expect(!h.canUndo)
}

@Test func aPauseOrAnotherGestureStartsANewStep() {
    var h = LayoutHistory()
    h.record(from: ab, to: ab70, run: .init(id: "a", gap: 1), at: 0)
    h.record(from: ab70, to: ab, run: .init(id: "a", gap: 1), at: 5)
    h.record(from: ab, to: ab70, run: .init(id: "b", gap: 1), at: 5.1)
    var t: Tree? = ab70
    var steps = 0
    while let now = t, let next = h.undo(from: now) { steps += 1; t = next }
    #expect(steps == 3)
}

@Test func aClosedWindowIsLeftOutOfTheOldArrangement() {
    let abc = split(.splitV, [w(1), split(.splitH, [w(2), w(3)], [0.6, 0.4])], [0.7, 0.3])
    let out = tree(split(.splitH, [w(1), w(3)], [0.5, 0.5]), focus: 3).rearranged(like: abc)
    #expect(out.root == split(.splitV, [w(1), w(3)], [0.7, 0.3]))
    #expect(out.focus == 3)
}

@Test func aWindowOpenedSinceStaysBesideItsNeighbour() {
    // 1|2 was 70/30, evened out, and then 3 opened below 2.
    let now = tree(split(.splitV, [w(1), split(.splitH, [w(2), w(3)], [0.4, 0.6])], [0.5, 0.5]), focus: 3)
    let out = now.rearranged(like: ab70.root!)
    #expect(out.root == split(.splitV, [w(1), split(.splitH, [w(2), w(3)], [0.4, 0.6])], [0.7, 0.3]))
}

/// Opened beside a pair that is a stack in the old arrangement: beside the
/// stack, not lost behind its front member.
@Test func aWindowOpenedSinceIsNotSwallowedByAnOldStack() {
    let now = tree(split(.splitV, [split(.splitH, [w(1), w(2)], [0.5, 0.5]), w(3)], [0.5, 0.5]), focus: 3)
    let out = now.rearranged(like: stacked.root!)
    #expect(out.root?.sameArrangement(as: split(.splitV, [stacked.root!, w(3)], [0.5, 0.5])) == true)
    #expect(hiddenStackMembers(in: out).contains(3) == false)
}

@Test func aMemberAddedToAStackSinceStaysInIt() {
    let now = tree(split(.splitV, [w(9), split(.stack, [w(1), w(2), w(3)], [0.3, 0.3, 0.4])], [0.5, 0.5]))
    let out = now.rearranged(like: split(.splitV, [w(9), stacked.root!], [0.8, 0.2]))
    #expect(out.windows.sorted() == [1, 2, 3, 9])
    #expect(out.root?.sameArrangement(
        as: split(.splitV, [w(9), split(.stack, [w(1), w(2), w(3)], [0.3, 0.3, 0.4])], [0.8, 0.2])) == true)
}

/// A step whose windows have all closed changes nothing now, so one press goes
/// to the step before it instead of appearing to do nothing.
@Test func aStepThatNoLongerChangesAnythingIsPassedOver() {
    var h = LayoutHistory()
    let three = tree(split(.splitV, [w(1), w(2), w(3)], [0.4, 0.4, 0.2]))
    h.record(from: tree(split(.splitH, [w(1), w(2)], [0.5, 0.5])), to: ab, at: 0)
    h.record(from: three, to: tree(split(.splitV, [w(1), w(2), w(3)], [0.3, 0.3, 0.4])), at: 5)
    let back = h.undo(from: ab)
    #expect(back?.root == split(.splitH, [w(1), w(2)], [0.5, 0.5]))
}

/// Whatever happened in between, undo never loses a window or invents one.
@Test func undoAlwaysKeepsExactlyTheWindowsThereAre() {
    var rng = SystemRandomNumberGenerator()
    let screen = Frame(x: 0, y: 0, width: 1600, height: 1000)
    for _ in 0..<300 {
        var h = LayoutHistory()
        var t = Tree()
        var nextID: WindowID = 1
        for step in 0..<40 {
            let before = t
            let wid = t.windows.randomElement(using: &rng)
            switch Int.random(in: 0..<9, using: &rng) {
            case 0, 1, 2: t = t.inserting(nextID, in: screen, config: TilingConfig()); nextID += 1
            case 3: if let wid { t = t.removing(wid) }
            case 4: if let wid { t = t.focusing(wid).togglingStack(); h.record(from: before, to: t, at: Double(step)) }
            case 5: if let wid { t = t.focusing(wid).togglingSplit(); h.record(from: before, to: t, at: Double(step)) }
            case 6: t = t.balanced(); h.record(from: before, to: t, at: Double(step))
            case 7: if let u = h.undo(from: t) { t = u }
            default: if let r = h.redo(from: t) { t = r }
            }
            if [7, 8].contains(step % 9) { continue }
            #expect(Set(t.windows).count == t.windows.count)
        }
        let windows = Set(t.windows)
        while let u = h.undo(from: t) {
            t = u
            #expect(Set(t.windows) == windows && t.windows.count == windows.count)
            #expect(t.focus.map(windows.contains) ?? windows.isEmpty)
            #expect(layout(t, in: screen, config: TilingConfig()).count == windows.count)
        }
    }
}

@Test func theHistoryIsBounded() {
    var h = LayoutHistory()
    for i in 0..<200 { h.record(from: i % 2 == 0 ? ab : ab70, to: i % 2 == 0 ? ab70 : ab, at: Double(i) * 10) }
    var t = ab, n = 0
    while let u = h.undo(from: t) { t = u; n += 1 }
    #expect(n == LayoutHistory.limit)
}

@Test func undoAndRedoParse() throws {
    #expect(try Command.parse("undo") == .undo)
    #expect(try Command.parse("redo") == .redo)
    #expect(throws: (any Error).self) { try Command.parse("undo everything") }
}
