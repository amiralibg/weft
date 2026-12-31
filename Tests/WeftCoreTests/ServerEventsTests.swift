import Testing
@testable import WeftCore

@Test func registrationAloneEarnsNoTrust() {
    var t = ServerEventTrust()
    #expect(!t.trusted)
    let r1 = t.heard(10, at: 1)
    #expect(r1)
    #expect(t.trusted)
    let r2 = t.heard(11, at: 2)
    #expect(!r2)
    #expect(t.heardAt(10) == 1)
}

@Test func missingSeveralWindowsInARowLosesItForGood() {
    var t = ServerEventTrust(missLimit: 3)
    _ = t.heard(1, at: 0)
    let r3 = t.shouldHaveHeard(20)
    #expect(!r3)
    let r4 = t.shouldHaveHeard(21)
    #expect(!r4)
    let r5 = t.shouldHaveHeard(22)
    #expect(r5)
    #expect(!t.trusted)
    let r6 = t.heard(23, at: 1)
    #expect(!r6)
    #expect(t.state == .lost)
}

@Test func oneMissIsForgivenByTheNextEvent() {
    var t = ServerEventTrust(missLimit: 2)
    _ = t.heard(1, at: 0)
    let r7 = t.shouldHaveHeard(20)
    #expect(!r7)
    _ = t.heard(2, at: 1)
    let r8 = t.shouldHaveHeard(21)
    #expect(!r8)
    let r9 = t.shouldHaveHeard(1)
    #expect(!r9)
    #expect(t.trusted)
}

/// Before any event, a window only Accessibility announced is no miss: the
/// stream was never relied on.
@Test func anUnprovenStreamCannotLoseTrust() {
    var t = ServerEventTrust(missLimit: 1)
    let r10 = t.shouldHaveHeard(5)
    #expect(!r10)
    #expect(t.state == .unproven)
}

@Test func whatItRemembersIsBounded() {
    var t = ServerEventTrust()
    for wid in 1...1000 as ClosedRange<WindowID> { _ = t.heard(wid, at: 0) }
    #expect(t.heardAt(1) == nil)
    #expect(t.heardAt(1000) == 0)
}

@Test func aWindowClosedButKeptLeavesTheLayout() {
    #expect(closedButKept(orderedOut: [1], onScreen: [2], showing: [7], desktops: { _ in [7] }) == [1])
}

/// A swipe orders out every window of the desktop it leaves.
@Test func aDesktopSwitchClosesNothing() {
    #expect(closedButKept(orderedOut: [1, 2], onScreen: [3], showing: [8], desktops: { _ in [7] }).isEmpty)
}

@Test func aWindowEnteringFullScreenOrBackOnScreenIsNotClosed() {
    #expect(closedButKept(orderedOut: [1], onScreen: [], showing: [7], desktops: { _ in [90] }).isEmpty)
    #expect(closedButKept(orderedOut: [1], onScreen: [1], showing: [7], desktops: { _ in [7] }).isEmpty)
    #expect(closedButKept(orderedOut: [1], onScreen: [], showing: [7], desktops: { _ in [] }).isEmpty)
}
