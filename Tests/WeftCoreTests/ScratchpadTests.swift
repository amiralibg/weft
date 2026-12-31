import Testing
@testable import WeftCore

private let laptop = Frame(x: 0, y: 38, width: 1710, height: 1074)
private let monitor = Frame(x: -1019, y: -2130, width: 3840, height: 2130)

@Test func aBundleIDNeedsNoConfiguration() {
    let d = ScratchpadDecl.named("com.apple.Notes", in: [])
    #expect(d.canLaunch && !d.claimsNewWindows)
    #expect(d.matches(app: "Notes", bundleID: "com.apple.Notes", title: "Shopping"))
    #expect(!d.matches(app: "Mail", bundleID: "com.apple.mail", title: ""))
}

/// A bare name is a place to put a window, and matches none by itself.
@Test func aBareNameMatchesNothing() {
    let d = ScratchpadDecl.named("1", in: [])
    #expect(!d.canLaunch)
    #expect(!d.matches(app: "Notes", bundleID: "com.apple.Notes", title: "x"))
}

@Test func aDeclaredNameWinsOverABundleID() {
    let mine = ScratchpadDecl(name: "com.apple.Notes", match: Rule(title: "^Todo$"), launch: "x")
    #expect(ScratchpadDecl.named("com.apple.Notes", in: [mine]) == mine)
    #expect(mine.claimsNewWindows)
}

@Test func aPressBringsFocusesOrPutsAway() {
    func step(_ e: Bool, _ a: Bool, _ h: Bool, _ f: Bool, _ l: Bool) -> ScratchpadStep {
        scratchpadStep(exists: e, adopted: a, here: h, focused: f, canLaunch: l)
    }
    #expect(step(true, false, true, true, true) == .hide)
    #expect(step(true, false, true, false, true) == .focus)
    #expect(step(true, false, false, false, true) == .summon)
    #expect(step(true, true, true, true, true) == .summon)
    #expect(step(false, false, false, false, true) == .launch)
    #expect(step(false, false, false, false, false) == .nothing)
}

@Test func itOpensCentredAtItsShare() {
    let f = ScratchpadPlace(width: 0.5, height: 0.5).frame(in: laptop)
    #expect(abs(f.x + f.width / 2 - 855) <= 1 && abs(f.y + f.height / 2 - 575) <= 1)
    #expect(f.width == 855 && f.height == 537)
}

@Test func whereItWasLeftIsWhereItComesBack() {
    let left = Frame(x: 1100, y: 100, width: 600, height: 700)
    let back = ScratchpadPlace(of: left, in: laptop)!.frame(in: laptop)
    #expect(abs(back.x - left.x) <= 1 && abs(back.y - left.y) <= 1)
    #expect(abs(back.width - left.width) <= 1 && abs(back.height - left.height) <= 1)
}

@Test func onAnotherDisplayItKeepsItsSideAndStaysOnScreen() {
    let place = ScratchpadPlace(of: Frame(x: 1300, y: 60, width: 500, height: 900), in: laptop)!
    let f = place.frame(in: monitor)
    #expect(f.x + f.width <= monitor.x + monitor.width && f.x > monitor.x + monitor.width / 2)
    #expect(f.y >= monitor.y && f.y + f.height <= monitor.y + monitor.height)
}

@Test func aFrameOnAnotherDisplayIsNotAPlaceOnThisOne() {
    #expect(ScratchpadPlace(of: Frame(x: 0, y: -1500, width: 500, height: 500), in: laptop) == nil)
}

@Test func scratchpadCommandsParse() throws {
    #expect(try Command.parse("scratchpad com.apple.Notes") == .scratchpad(.toggle("com.apple.Notes")))
    #expect(try Command.parse("scratchpad toggle term") == .scratchpad(.toggle("term")))
    #expect(try Command.parse("scratchpad assign term") == .scratchpad(.assign("term")))
    for bad in ["scratchpad", "scratchpad assign", "scratchpad a b", "scratchpad toggle a b"] {
        #expect(throws: (any Error).self) { try Command.parse(bad) }
    }
}
