import Testing
@testable import WeftCore

private func e(_ id: WindowID, _ app: String = "App", _ title: String = "", _ desktop: String = "main") -> SwitcherEntry {
    SwitcherEntry(id: id, pid: 1, app: app, title: title, desktop: desktop)
}

@Test func windowsComeInTheOrderTheyWereUsed() {
    var h = FocusHistory()
    for w in [1, 2, 3, 2] as [WindowID] { h.note(w) }
    #expect(h.sorted([1, 2, 3, 9, 8]) == [2, 3, 1, 9, 8])
    #expect(h.sorted([1, 9]) == [1, 9])
}

/// One tap goes to the last window, and another tap comes back.
@Test func oneTapGoesBackAndForth() {
    var h = FocusHistory()
    h.note(1); h.note(2)
    func tap(_ current: WindowID) -> WindowID? {
        SwitcherModel(entries: h.sorted([1, 2, 3]).map { e($0) }, current: current).selected?.id
    }
    #expect(tap(2) == 1)
    h.note(1)
    #expect(tap(1) == 2)
}

@Test func whereTheFirstStepLands() {
    let list = [e(1), e(2), e(3)]
    #expect(SwitcherModel(entries: list, current: 1).selected?.id == 2)
    #expect(SwitcherModel(entries: list, current: 1, step: -1).selected?.id == 3)
    #expect(SwitcherModel(entries: list, current: 1, step: 0).selected?.id == 1)
    // Focus on an empty desktop.
    #expect(SwitcherModel(entries: list, current: nil).selected?.id == 1)
    #expect(SwitcherModel(entries: [e(1)], current: 1).selected?.id == 1)
    #expect(SwitcherModel(entries: [], current: nil).selected == nil)
}

@Test func steppingWrapsBothWays() {
    var m = SwitcherModel(entries: [e(1), e(2), e(3)], current: 1)
    m.step(1); m.step(1)
    #expect(m.selected?.id == 1)
    m.step(-1)
    #expect(m.selected?.id == 3)
}

@Test func arrowsMoveThroughTheGrid() {
    // 1 2 3 / 4 5
    var m = SwitcherModel(entries: (1...5).map { e(WindowID($0)) }, current: nil)
    m.move(dx: 0, dy: -1, columns: 3)
    #expect(m.selected?.id == 1)
    m.step(2)
    m.move(dx: 0, dy: 1, columns: 3)
    #expect(m.selected?.id == 5)
    m.move(dx: 0, dy: 1, columns: 3)
    #expect(m.selected?.id == 5)
    m.move(dx: 1, dy: 0, columns: 3)
    #expect(m.selected?.id == 1)
}

@Test func searchMatchesEveryWordAnywhere() {
    var m = SwitcherModel(entries: [e(1, "Ghostty", "vim notes", "term"), e(2, "Notes", "Shopping", "main")], current: 1)
    m.search("notes")
    #expect(m.shown.map(\.id) == [1, 2] && m.index == 0)
    m.search("Notes MAIN")
    #expect(m.shown.map(\.id) == [2])
    m.search("nothing")
    #expect(m.selected == nil)
    m.step(1)
    m.search("")
    #expect(m.shown.count == 2)
}

@Test func theGridFitsTheScreenAndKeepsRowsEven() {
    for n in 1...60 {
        let g = SwitcherGrid.fit(count: n, width: 1450, height: 850)
        #expect(g.columns * g.rows >= n && g.columns * (g.rows - 1) < n)
        #expect(Double(g.columns) * (g.cardWidth + SwitcherGrid.spacing) - SwitcherGrid.spacing <= 1450)
        if n <= 30 {
            #expect(Double(g.rows) * (SwitcherGrid.cardHeight(g.cardWidth) + SwitcherGrid.spacing) <= 850 + SwitcherGrid.spacing)
        }
    }
    #expect(SwitcherGrid.fit(count: 4, width: 1450, height: 850).rows == 1)
    #expect(SwitcherGrid.fit(count: 8, width: 1450, height: 850).rows == 2)
}

@Test func switcherCommandsParse() throws {
    #expect(try Command.parse("switcher next") == .switcher(step: 1, scope: .all))
    #expect(try Command.parse("switcher prev desktop") == .switcher(step: -1, scope: .desktop))
    for bad in ["switcher", "switcher sideways", "switcher next here now"] {
        #expect(throws: (any Error).self) { try Command.parse(bad) }
    }
}
