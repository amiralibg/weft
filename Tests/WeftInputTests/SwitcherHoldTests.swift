import CoreGraphics
import Testing
import WeftCore
@testable import WeftInput

@Test func lettingGoOfTheModifierSwitchesAndShiftDoesNot() throws {
    let h = try #require(SwitcherHold(chord: parseChord("alt-shift-tab")))
    #expect(!h.released([.maskAlternate]))
    #expect(!h.released([.maskAlternate, .maskShift]))
    #expect(h.released([.maskShift]))
    #expect(h.released([]))
}

@Test func withTwoModifiersEitherOneSwitches() throws {
    let h = try #require(SwitcherHold(chord: parseChord("ctrl-alt-tab")))
    #expect(!h.released([.maskAlternate, .maskControl]))
    #expect(h.released([.maskAlternate]))
}

@Test func theKeyAndTabStepArrowsMoveEscapeCancels() throws {
    let h = try #require(SwitcherHold(chord: parseChord("alt-grave")))
    let held: CGEventFlags = [.maskAlternate]
    #expect(h.pressed(50, flags: held) == .step(1))
    #expect(h.pressed(48, flags: held) == .step(1))
    #expect(h.pressed(48, flags: [.maskAlternate, .maskShift]) == .step(-1))
    #expect(h.pressed(125, flags: held) == .move(dx: 0, dy: 1))
    #expect(h.pressed(36, flags: held) == .commit)
    #expect(h.pressed(53, flags: held) == .cancel)
    #expect(h.pressed(0, flags: held) == nil)
}

@Test func aKeyWithNothingToHoldCannotBeHeld() throws {
    #expect(SwitcherHold(chord: try parseChord("shift-tab")) == nil)
    #expect(SwitcherHold(chord: try parseChord("tab")) == nil)
}
