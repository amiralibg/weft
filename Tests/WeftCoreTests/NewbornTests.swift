import Testing
@testable import WeftCore

// The creation ladder: which announced windows are worth a sweep.

@Test func aTooltipOrMenuSettlesAtOnceWithoutASweep() {
    #expect(newbornStep(look: .neverTiled, landed: false, rung: 0) == .settled)
}

@Test func aRealWindowIsSweptUntilItLands() {
    for rung in 0..<8 { #expect(newbornStep(look: .window, landed: false, rung: rung) == .sweep) }
    #expect(newbornStep(look: .window, landed: true, rung: 1) == .settled)
}

/// Created at 1×1 and sized a moment later: still waited for, never swept for.
@Test func aWindowStillBeingSizedIsWaitedForAcrossTheWholeLadder() {
    for rung in 0..<8 { #expect(newbornStep(look: .notYet, landed: false, rung: rung) == .wait) }
}

/// Announced before the WindowServer lists it, so one empty look is not a
/// close; a quarter of a second of them is.
@Test func anAbsentWindowIsGivenAMomentThenTakenAsClosed() {
    #expect(newbornStep(look: .absent, landed: false, rung: 0) == .wait)
    #expect(newbornStep(look: .absent, landed: false, rung: 4) == .wait)
    #expect(newbornStep(look: .absent, landed: false, rung: 5) == .settled)
}

@Test func aLaunchingAppIsSweptOnlyOnceItHasAWindowToSettle() {
    #expect(newbornAppStep(landed: false, unsettled: false) == .wait)
    #expect(newbornAppStep(landed: false, unsettled: true) == .sweep)
    #expect(newbornAppStep(landed: true, unsettled: true) == .settled)
}
