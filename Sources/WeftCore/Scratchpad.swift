// WeftCore/Scratchpad.swift — a window one key brings over whatever you are
// doing, and the same key puts away (docs/DESIGN.md §36).
//
// Pure: which window a scratchpad means, what a press does, and where the
// window goes. Hiding is macOS's own (hide the app, or minimise the window),
// so nothing here can strand a window: with weft gone, the Dock brings it back.

/// `[[scratchpad]]`, or what a bare name stands for.
public struct ScratchpadDecl: Sendable, Equatable {
    public var name: String
    /// Which windows may be this scratchpad. No matchers: only one put there
    /// with `scratchpad assign`.
    public var match: Rule
    /// Shell command that opens its window, for one weft cannot open by
    /// bundle id: a terminal with its own title, a web app.
    public var launch: String?
    /// Share of the display's usable area, the first time it shows.
    public var width: Double
    public var height: Double

    public static let defaultWidth = 0.6
    public static let defaultHeight = 0.7

    public init(
        name: String, match: Rule = Rule(), launch: String? = nil,
        width: Double = defaultWidth, height: Double = defaultHeight
    ) {
        self.name = name
        self.match = match
        self.launch = launch
        self.width = width
        self.height = height
    }

    /// What `name` means: the declared scratchpad, else the app with that
    /// bundle id (`scratchpad com.apple.Notes` needs no configuration), else
    /// an empty place to put a window in.
    public static func named(_ name: String, in declared: [ScratchpadDecl]) -> ScratchpadDecl {
        if let d = declared.first(where: { $0.name == name }) { return d }
        return ScratchpadDecl(name: name, match: name.contains(".") ? Rule(bundleID: name) : Rule())
    }

    public func matches(app: String, bundleID: String?, title: String) -> Bool {
        ruleMatches(match, app: app, bundleID: bundleID, title: title)
    }

    /// weft has a way to open its window when there is none.
    public var canLaunch: Bool { launch != nil || match.bundleID != nil }

    /// A new window that matches is this scratchpad's as soon as it opens.
    /// Only with a title to go by: an app alone would claim every window of a
    /// terminal, and the first one opened for work.
    public var claimsNewWindows: Bool { match.title != nil }
}

/// What one press of a scratchpad's key does.
public enum ScratchpadStep: Sendable, Equatable {
    /// It is in front: put it away.
    case hide
    /// It is here, behind something or on this desktop unfocused: focus it.
    case focus
    /// Bring it to this desktop.
    case summon
    /// Nothing to bring yet: open it, and bring it when it appears.
    case launch
    case nothing
}

/// - Parameters:
///   - exists: it has a window.
///   - adopted: that window was only just found, by this press. It is brought
///     even when it has focus: the press asked for a scratchpad, and hiding
///     the window the user is looking at is not one.
///   - here: it is on screen, on the desktop in use.
public func scratchpadStep(
    exists: Bool, adopted: Bool, here: Bool, focused: Bool, canLaunch: Bool
) -> ScratchpadStep {
    guard exists else { return canLaunch ? .launch : .nothing }
    if adopted || !here { return .summon }
    return focused ? .hide : .focus
}

/// A window's place as shares of a display's usable area, so a scratchpad
/// left at the right edge of one display opens at the right edge of another.
public struct ScratchpadPlace: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Centred, at a share of the area.
    public init(width: Double, height: Double) {
        self.init(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }

    /// Where `frame` is in `area`. Nil when it is not really in it: that says
    /// where some other display is, not where the user wants the window.
    public init?(of frame: Frame, in area: Frame) {
        guard area.width > 0, area.height > 0, frame.width > 0, frame.height > 0,
              area.contains(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
        else { return nil }
        self.init(
            x: (frame.x - area.x) / area.width, y: (frame.y - area.y) / area.height,
            width: frame.width / area.width, height: frame.height / area.height
        )
    }

    /// The frame on `area`, whole points, never larger than it or off it.
    public func frame(in area: Frame) -> Frame {
        let w = (min(max(width, 0.05), 1) * area.width).rounded()
        let h = (min(max(height, 0.05), 1) * area.height).rounded()
        let left = min(max(area.x + x * area.width, area.x), area.x + area.width - w)
        let top = min(max(area.y + y * area.height, area.y), area.y + area.height - h)
        return Frame(x: left.rounded(), y: top.rounded(), width: w, height: h)
    }
}
