// WeftCore/Newborn.swift — what the creation ladder does about a window or an
// app that has announced itself and is not tiled yet.
//
// Accessibility announces every window an app makes: tooltips, menus,
// autocomplete lists, drag images. None of those is ever in the world weft
// reads (WorldReader drops them), so "is it tiled yet?" was never answered for
// them, and each one walked the whole ladder: eight full sweeps over two
// seconds. Measured on a working day on 0.9.27, more than half of 1,217
// creations ended that way. A cheap look at the one window says whether a
// sweep could achieve anything.

/// What the window list says about one announced window.
public enum NewbornLook: Sendable, Equatable {
    /// Not in the window list: closed already, or not committed yet.
    case absent
    /// Above the normal window level: a menu, a tooltip, a panel.
    case neverTiled
    /// Nothing a sweep would read, but it may become so: still too small
    /// (apps create a window at 1×1 and size it a moment later), or owned by
    /// an app with no Dock icon yet (some start in the background and become
    /// ordinary apps while launching).
    case notYet
    /// A window a sweep would read.
    case window
}

/// What to do about it on this rung.
public enum NewbornStep: Sendable, Equatable {
    /// Done with it: landed, or nothing weft will ever place.
    case settled
    /// Look again on the next rung; a sweep now would find nothing.
    case wait
    /// Worth a sweep.
    case sweep
}

/// - Parameters:
///   - landed: it is in a layout with an element bound, or judged unmanaged.
///   - rung: how many looks came before this one.
///   - patience: rungs an absent window is waited for before it is taken to
///     have closed. A window can be announced a few milliseconds before the
///     WindowServer lists it, never hundreds.
public func newbornStep(look: NewbornLook, landed: Bool, rung: Int, patience: Int = 5) -> NewbornStep {
    if landed { return .settled }
    switch look {
    case .neverTiled: return .settled
    case .absent: return rung >= patience ? .settled : .wait
    case .notYet: return .wait
    case .window: return .sweep
    }
}

/// The same for an app that has launched and shown nothing weft could settle
/// on. `unsettled` is whether it has a window a sweep would read that is
/// neither tiled nor judged unmanaged.
///
/// An app whose only windows are unmanaged keeps waiting without sweeping: a
/// splash screen comes before the real window. So does one with no window, or
/// no Dock icon, yet.
public func newbornAppStep(landed: Bool, unsettled: Bool) -> NewbornStep {
    if landed { return .settled }
    return unsettled ? .sweep : .wait
}
