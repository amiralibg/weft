import Testing
@testable import WeftCore

private let wide = Frame(x: -1019, y: -2130, width: 3840, height: 2130)
private let laptop = Frame(x: 0, y: 38, width: 1710, height: 1074)
private func config(_ max: Double, minimums: [WindowID: WindowMinimum] = [:]) -> TilingConfig {
    TilingConfig(minimums: minimums, loneMaxWidth: max)
}
private func stack(_ ids: [WindowID]) -> Node {
    .container(Container(layout: .stack, children: ids.map { .window($0) }))
}

@Test func aLoneWindowStandsInTheMiddleOfAWideScreen() {
    let f = layout(Tree(root: .window(1)), in: wide, config: config(2000))[1]!
    #expect(f.width == 2000 && f.height == 2114 && f.y == -2122)
    #expect(abs((f.x + f.width / 2) - (wide.x + wide.width / 2)) <= 1)
}

@Test func aNarrowerScreenAndNoLimitAreFilled() {
    #expect(layout(Tree(root: .window(1)), in: laptop, config: config(2000))[1]?.width == 1694)
    #expect(layout(Tree(root: .window(1)), in: wide, config: config(0))[1]?.width == 3824)
}

@Test func aSecondWindowTakesTheWholeScreenAgain() {
    let two = layout(Tree().inserting(1).inserting(2), in: wide, config: config(2000))
    #expect(two[1]!.x == wide.x + 8 && two[2]!.x + two[2]!.width == wide.x + wide.width - 8)
}

@Test func oneStackIsOneWindowHere() {
    let f = layout(Tree(root: stack([1, 2, 3]), focus: 1), in: wide, config: config(2000))
    #expect(f.values.allSatisfy { $0.width == 2000 })
}

@Test func zoomFillsAndAWindowsOwnMinimumWins() {
    #expect(layout(Tree(root: .window(1), fullscreen: 1), in: wide, config: config(2000))[1]?.width == 3824)
    let big = config(800, minimums: [1: WindowMinimum(width: 1200, height: 0)])
    #expect(layout(Tree(root: .window(1)), in: wide, config: big)[1]?.width == 1200)
}
