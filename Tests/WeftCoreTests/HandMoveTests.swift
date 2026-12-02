import Testing
@testable import WeftCore

// A window moved or resized by hand, and a window dropped onto another
// (the mouse paths Shuttle taught weft).

private let hScreen = Frame(x: 0, y: 0, width: 1000, height: 800)
private let hConfig = TilingConfig(
    innerGap: 8, outerGap: .init(top: 8, bottom: 8, left: 8, right: 8), stackOffset: 8
)

private func hTree(_ ids: [WindowID]) -> Tree {
    var t = Tree()
    for id in ids { t = t.inserting(id, in: hScreen, config: hConfig) }
    return t
}

@Test func draggingTheEastEdgeWidensTheWindowAndNarrowsItsNeighbour() {
    let t = hTree([1, 2])
    let before = layout(t, in: hScreen, config: hConfig)
    var actual = before[1]!
    actual.width += 100
    let next = t.absorbingHandResize(of: 1, to: actual, frames: before, innerGap: 8)
    let after = layout(next, in: hScreen, config: hConfig)
    #expect(abs(after[1]!.width - actual.width) < 1)
    #expect(abs(after[2]!.width - (before[2]!.width - 100)) < 1)
}

@Test func draggingTheWestEdgeOfTheEastWindowMovesTheSameBorder() {
    let t = hTree([1, 2])
    let before = layout(t, in: hScreen, config: hConfig)
    var actual = before[2]!
    actual.x -= 60
    actual.width += 60
    let next = t.absorbingHandResize(of: 2, to: actual, frames: before, innerGap: 8)
    let after = layout(next, in: hScreen, config: hConfig)
    #expect(abs(after[2]!.x - actual.x) < 1)
    #expect(abs(after[1]!.width - (before[1]!.width - 60)) < 1)
}

@Test func anEdgeAgainstTheScreenHasNoBorderToMove() {
    let t = hTree([1, 2])
    let before = layout(t, in: hScreen, config: hConfig)
    var actual = before[1]!
    // The west edge of the west window is the screen's edge.
    actual.x += 50
    actual.width -= 50
    #expect(t.absorbingHandResize(of: 1, to: actual, frames: before, innerGap: 8) == t)
}

@Test func aSmallWobbleIsNotAResize() {
    let t = hTree([1, 2])
    let before = layout(t, in: hScreen, config: hConfig)
    var actual = before[1]!
    actual.width += 2
    #expect(t.absorbingHandResize(of: 1, to: actual, frames: before, innerGap: 8) == t)
}

@Test func theMiddleOfATileIsASwapAndItsEdgesAreSides() {
    let f = Frame(x: 0, y: 0, width: 400, height: 200)
    #expect(DropZone.at(x: 200, y: 100, in: f) == .swap)
    #expect(DropZone.at(x: 20, y: 100, in: f) == .side(.west))
    #expect(DropZone.at(x: 390, y: 100, in: f) == .side(.east))
    #expect(DropZone.at(x: 200, y: 10, in: f) == .side(.north))
    #expect(DropZone.at(x: 200, y: 195, in: f) == .side(.south))
}

@Test func droppingInTheMiddleTradesPlaces() {
    let t = hTree([1, 2])
    let next = t.dropping(1, onto: 2, zone: .swap)
    let after = layout(next, in: hScreen, config: hConfig)
    let before = layout(t, in: hScreen, config: hConfig)
    #expect(after[1] == before[2])
    #expect(after[2] == before[1])
}

@Test func droppingOnTheNorthEdgeStacksAboveTheTarget() {
    // Three windows: 1 on the left, 2 and 3 sharing the right.
    let t = hTree([1, 2, 3])
    let next = t.dropping(1, onto: 3, zone: .side(.north))
    let after = layout(next, in: hScreen, config: hConfig)
    // 1 now sits directly above 3, same column.
    #expect(abs(after[1]!.x - after[3]!.x) < 1)
    #expect(after[1]!.y < after[3]!.y)
    #expect(Set(next.windows) == [1, 2, 3])
    #expect(next.focus == 1)
}

@Test func droppingOnTheWestEdgeTakesTheWestHalf() {
    let t = hTree([1, 2, 3])
    let next = t.dropping(3, onto: 1, zone: .side(.west))
    let after = layout(next, in: hScreen, config: hConfig)
    #expect(after[3]!.x < after[1]!.x)
    #expect(abs(after[3]!.y - after[1]!.y) < 1)
}

@Test func droppingOnAStackMemberIsAlwaysASwap() {
    let t = hTree([1, 2, 3]).focusing(2).togglingStack()
    let side = t.dropping(1, onto: 2, zone: .side(.east))
    #expect(side == t.dropping(1, onto: 2, zone: .swap))
}

@Test func droppingOntoItselfChangesNothing() {
    let t = hTree([1, 2])
    #expect(t.dropping(1, onto: 1, zone: .side(.east)) == t)
}
