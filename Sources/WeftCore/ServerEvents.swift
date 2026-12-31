// WeftCore/ServerEvents.swift — what the WindowServer says about windows, and
// whether weft may rely on hearing it (docs/DESIGN.md §34).

/// Not part of `ObserverEvent`: Shuttle switches over that one, and these are
/// a second opinion on the same facts rather than new ones.
public enum ServerEvent: Sendable, Equatable {
    /// A window joined a desktop: it was created, or it moved there.
    case joined(WindowID, desktop: SpaceID)
    /// A window left a desktop: it was destroyed, or it moved away.
    case left(WindowID, desktop: SpaceID)
    /// On screen again. Also sent for every window of every desktop when a
    /// swipe or Mission Control starts.
    case orderedIn(WindowID)
    /// Off screen: closed but kept by its app, hidden, or on a desktop that
    /// stopped showing.
    case orderedOut(WindowID)
    /// Moved while the mouse button was down: by a hand, or making room for
    /// one. Moves are not reported otherwise; weft makes most of them itself.
    case moved(WindowID)
}

/// Whether the event stream has earned the engine's reliance on it.
///
/// These notifications are private, and a private call that reports success
/// may do nothing (spikes/RESULTS.md, S8). So registration proves nothing: the
/// stream is trusted once an event has arrived, and no longer once it has
/// missed several windows in a row that Accessibility announced. Until then,
/// and after, the engine does everything it did without it.
public struct ServerEventTrust: Sendable, Equatable {
    public enum State: Sendable, Equatable { case unproven, trusted, lost }

    public private(set) var state = State.unproven
    private var misses = 0
    private let missLimit: Int
    /// When each recent window was announced, oldest first, bounded.
    private var order: [WindowID] = []
    private var times: [WindowID: Double] = [:]
    private static let remembered = 256

    public init(missLimit: Int = 3) { self.missLimit = missLimit }

    public var trusted: Bool { state == .trusted }

    /// The server announced `wid`. True when this is what earned the trust.
    public mutating func heard(_ wid: WindowID, at time: Double) -> Bool {
        if times.updateValue(time, forKey: wid) == nil { order.append(wid) }
        if order.count > Self.remembered { times.removeValue(forKey: order.removeFirst()) }
        misses = 0
        guard state == .unproven else { return false }
        state = .trusted
        return true
    }

    /// When the server announced `wid`, if it recently did.
    public func heardAt(_ wid: WindowID) -> Double? { times[wid] }

    /// Accessibility announced a real window some time ago; the server should
    /// have by now. True when this miss is what lost the trust.
    public mutating func shouldHaveHeard(_ wid: WindowID) -> Bool {
        guard state == .trusted, times[wid] == nil else { return false }
        misses += 1
        guard misses >= missLimit else { return false }
        state = .lost
        return true
    }
}

/// Of the windows reported ordered out a moment ago, the ones that really left
/// their desktop's layout: still off screen, and filed by macOS on a desktop
/// that is showing. A window on a desktop that was switched away from is off
/// screen because of the switch; one entering full screen is filed on its full
/// screen space.
public func closedButKept(
    orderedOut: Set<WindowID>, onScreen: Set<WindowID>, showing: Set<SpaceID>,
    desktops: (WindowID) -> [SpaceID]
) -> Set<WindowID> {
    orderedOut.filter { wid in
        guard !onScreen.contains(wid) else { return false }
        let on = desktops(wid)
        return !on.isEmpty && on.allSatisfy(showing.contains)
    }
}
