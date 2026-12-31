import Testing
@testable import WeftCore

private let area = Frame(x: 0, y: 0, width: 1200, height: 800)
private let config = TilingConfig(innerGap: 0, outerGap: .init(top: 0, bottom: 0, left: 0, right: 0))
private func w(_ id: WindowID) -> Node { .window(id) }
private func split(_ l: ContainerLayout, _ c: [Node]) -> Node {
    .container(Container(layout: l, children: c, ratios: Array(repeating: 1 / Double(c.count), count: c.count)))
}
/// 1 | 2 | 3, 400 wide each.
private func three() -> LiveDrag {
    LiveDrag(window: 1, tree: Tree(root: split(.splitV, [w(1), w(2), w(3)]), focus: 1), area: area, config: config)
}

@Test func windowsMakeRoomOnceThePointerRests() {
    var d = three()
    let step1 = d.moved(x: 1000, y: 400, at: 0)
    #expect(!step1)
    #expect(d.isWaiting && d.landing?.x == 0)
    let step2 = d.settle(at: 0.05)
    #expect(!step2)
    let settled = d.settle(at: 0.13)
    #expect(settled)
    // Onto the middle of 3: they trade places.
    #expect(d.landing?.x == 800 && d.others[3]?.x == 0 && d.others[2]?.x == 400)
    #expect(d.others[1] == nil)
}

@Test func crossingATileDoesNotDisturbIt() {
    var d = three()
    for i in 0...10 {
        let changed = d.moved(x: 450 + Double(i) * 30, y: 400, at: Double(i) * 0.008)
        #expect(!changed)
    }
    #expect(d.spot == .home)
}

@Test func backOverItsOwnPlaceNothingChanges() {
    var d = three()
    _ = d.moved(x: 1000, y: 400, at: 0)
    _ = d.settle(at: 0.2)
    // The room made for it is its place now; the pointer inside it is at rest.
    let step3 = d.moved(x: 1100, y: 500, at: 0.3)
    #expect(!step3)
    #expect(!d.isWaiting)
}

/// The bug a live preview is most likely to have.
@Test func aStillPointerNeverSetsWindowsGoingBackAndForth() {
    for x in stride(from: 5.0, to: 1200, by: 23) {
        for y in stride(from: 5.0, to: 800, by: 41) {
            for tree in [split(.splitV, [w(1), w(2), w(3)]), split(.splitV, [w(1), split(.splitH, [w(2), w(3)])]),
                         split(.splitH, [split(.splitV, [w(2), w(1)]), split(.stack, [w(3), w(4)])])] {
                var d = LiveDrag(window: 1, tree: Tree(root: tree, focus: 1), area: area, config: config)
                _ = d.moved(x: x, y: y, at: 0)
                var changes = 0
                for i in 1...40 {
                    // A hand is never perfectly still.
                    if d.moved(x: x + Double(i % 3), y: y - Double(i % 2), at: Double(i) * 0.05) { changes += 1 }
                }
                #expect(changes <= 1, "\(changes) changes at \(x),\(y)")
            }
        }
    }
}

@Test func whatIsShownIsWhatIsKept() {
    var d = three()
    _ = d.moved(x: 460, y: 400, at: 0)
    _ = d.settle(at: 0.2)
    #expect(d.spot == .tile(2, .side(.west)) )
    let released = d.release()
    #expect(!released)
    #expect(d.applied(to: d.start) == d.shown)
}

@Test func aQuickThrowLandsWhereItWasThrown() {
    var d = three()
    _ = d.moved(x: 1000, y: 400, at: 0)
    let released = d.release()
    #expect(released && d.spot == .tile(3, .swap))
}

@Test func theEdgeTakesTheWholeSide() {
    var d = three()
    _ = d.moved(x: 600, y: 795, at: 0)
    _ = d.settle(at: 0.2)
    #expect(d.spot == .edge(.south))
    #expect(d.landing == Frame(x: 0, y: 400, width: 1200, height: 400))
    #expect(d.others[2]?.height == 400 && d.others[2]?.width == 600)
    // With two windows an edge is just the side of the other one.
    var two = LiveDrag(window: 1, tree: Tree(root: split(.splitV, [w(1), w(2)]), focus: 1), area: area, config: config)
    _ = two.moved(x: 1195, y: 400, at: 0)
    _ = two.settle(at: 0.2)
    #expect(two.spot == .tile(2, .side(.east)))
}

/// 3 has moved into 1's old place; going back there means going back.
@Test func draggedBackToWhereItStartedItGoesBack() {
    var d = three()
    _ = d.moved(x: 1000, y: 400, at: 0)
    _ = d.settle(at: 0.2)
    _ = d.moved(x: 200, y: 60, at: 0.4)
    let back = d.settle(at: 0.6)
    #expect(back && d.spot == .home && d.shown == d.start)
}

@Test func offTheDesktopEverythingGoesHome() {
    var d = three()
    _ = d.moved(x: 1000, y: 400, at: 0)
    _ = d.settle(at: 0.2)
    _ = d.moved(x: 1000, y: -900, at: 0.3)
    let back = d.settle(at: 0.5)
    #expect(back && d.shown == d.start)
    let cancelled = d.cancel()
    #expect(!cancelled)
}

/// A window closed while another was being dragged.
@Test func theDropIsMadeOnTheLayoutThereIsNow() {
    var d = three()
    _ = d.moved(x: 1000, y: 400, at: 0)
    _ = d.settle(at: 0.2)
    #expect(d.applied(to: d.start.removing(2)).windows == [3, 1])
    #expect(d.applied(to: d.start.removing(3)) == d.start.removing(3))
}

@Test func noWindowIsEverLost() {
    var rng = SystemRandomNumberGenerator()
    for n in 1...7 {
        var t = Tree()
        for id in 1...WindowID(n) { t = t.inserting(id, in: area, config: config) }
        var d = LiveDrag(window: 1, tree: t, area: area, config: config)
        for i in 0..<400 {
            _ = d.moved(x: .random(in: -50...1250, using: &rng), y: .random(in: -50...850, using: &rng), at: Double(i) * 0.05)
            #expect(Set(d.shown.windows) == Set(t.windows) && d.frames.count == n)
        }
    }
}
