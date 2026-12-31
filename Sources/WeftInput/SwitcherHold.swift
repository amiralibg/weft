import CoreGraphics
import WeftCore

/// The switcher's key held down: from the press that opens it to letting go of
/// the modifiers. Lives in the event tap, which is the only place that sees
/// the release, so it is a value and nothing but arithmetic.
struct SwitcherHold: Equatable {
    /// The modifiers whose release switches. Shift is left out: it only turns
    /// the direction around, and comes and goes while the rest stay down.
    let modifiers: CGEventFlags
    /// The key that steps, with Tab.
    let key: Int64

    /// Nil when the chord has no modifier to hold: such a key can only switch
    /// once.
    init?(chord: Chord) {
        let held = CGEventFlags(rawValue: chord.mods).intersection([.maskAlternate, .maskCommand, .maskControl])
        guard !held.isEmpty else { return nil }
        modifiers = held
        key = chord.keycode
    }

    /// A key pressed meanwhile. Every key is the switcher's until it closes.
    func pressed(_ keycode: Int64, flags: CGEventFlags) -> SwitcherInput? {
        switch keycode {
        case key, 48: .step(flags.contains(.maskShift) ? -1 : 1)
        case 123: .move(dx: -1, dy: 0)
        case 124: .move(dx: 1, dy: 0)
        case 125: .move(dx: 0, dy: 1)
        case 126: .move(dx: 0, dy: -1)
        case 36, 76: .commit
        case 53: .cancel
        default: nil
        }
    }

    /// Let go of any of the held modifiers: switch.
    func released(_ flags: CGEventFlags) -> Bool { !flags.isSuperset(of: modifiers) }
}
