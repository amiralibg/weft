// WeftIPC/Status.swift — the shapes `query spaces` and `query bar-state` put
// on the socket.
//
// In a library rather than inside weftd for the same reason WeftBarConfig is:
// an executable target cannot have tests, and this is code other programs
// parse. weft-bar decodes it on every menu refresh and weftctl's doctor reads
// it, so a field that changes name or meaning breaks them silently — JSON
// decoding does not complain about a number that is the wrong number.

import WeftCore

/// One native desktop, as the wire describes it.
///
/// **`id` is the DESKTOP's space id and never a workspace's.** weft-bar
/// decodes it as a `UInt64` and hands it straight back to `space focus`, so a
/// workspace id here would deserialise perfectly and name a different desktop,
/// with nothing anywhere to notice. `WorkspaceID` is deliberately not Codable
/// so that putting one here is a build error, and `of(desktop:in:…)` below is
/// the only thing that fills this in.
public struct SpaceStatus: Codable, Sendable, Equatable {
    public var id: SpaceID
    public var label: String
    public var layout: String
    public var windows: [WindowID]
    public var current: Bool
    public var display: String

    public init(
        id: SpaceID,
        label: String,
        layout: String,
        windows: [WindowID],
        current: Bool,
        display: String
    ) {
        self.id = id
        self.label = label
        self.layout = layout
        self.windows = windows
        self.current = current
        self.display = display
    }
}

extension SpaceStatus {
    /// Every workspace — one per desktop — in the order `space focus N`
    /// counts, as the socket reports it to `query spaces` and `query
    /// bar-state`.
    ///
    /// `id` is the desktop's space id, what weft-bar and weftctl have always
    /// decoded as `UInt64`. `current` means its display is showing it right
    /// now. A workspace holding nothing reports the kind it *would* get: its
    /// override, else its `[[space]] layout`, else the default — an empty
    /// tree's kind is `bsp`, which told Settings `bsp` for a desktop the file
    /// declares `float`.
    public static func workspaces(
        in sp: SpaceState,
        declaredLayout: (String) -> LayoutKind?,
        defaultLayout: LayoutKind
    ) -> [SpaceStatus] {
        sp.wsOrder.compactMap { wsid -> SpaceStatus? in
            guard let ws = sp.workspaces[wsid], let display = sp.displayBySpace[ws.desktop] else {
                return nil
            }
            let layout = ws.layout.windows.isEmpty
                ? (ws.overrideKind ?? declaredLayout(ws.label) ?? defaultLayout)
                : ws.layout.kind
            return SpaceStatus(
                id: ws.desktop,
                label: ws.label,
                layout: layout.rawValue,
                windows: ws.members.sorted(),
                current: sp.showingDisplay(of: wsid) != nil,
                display: display
            )
        }
    }
}

/// One window, as the menu bar needs it. `spaces` lists the desktops weft has
/// it filed under, so it is space ids here too.
public struct BarWindowStatus: Codable, Sendable, Equatable {
    public var id: WindowID
    public var app: String
    public var title: String
    public var pid: Int32
    public var spaces: [SpaceID]

    public init(id: WindowID, app: String, title: String, pid: Int32, spaces: [SpaceID]) {
        self.id = id
        self.app = app
        self.title = title
        self.pid = pid
        self.spaces = spaces
    }
}

/// One tile of the showing desktop, for the menu-bar glyph: its frame as a
/// fraction of the desktop's usable area (0…1 each way, top-left origin).
public struct BarTile: Codable, Sendable, Equatable {
    public var id: WindowID
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(id: WindowID, x: Double, y: Double, width: Double, height: Double) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// `query bar-state`: everything the menu bar redraws from, in one answer.
public struct BarStateStatus: Codable, Sendable, Equatable {
    public var spaces: [SpaceStatus]
    public var windows: [BarWindowStatus]
    /// The tiles of the desktop the menu bar names, for a glyph of its
    /// layout (Shuttle draws its columns the same way). Nil for a floating
    /// desktop, or from an older daemon.
    public var tiles: [BarTile]?
    /// The window weft has as focused, to fill in on the glyph.
    public var focusedWindow: WindowID?
    /// The key table in use; anything but "default" shows in the menu bar.
    public var mode: String?
    /// The display keyboard focus is on. Optional: a daemon from before it
    /// existed leaves it out.
    public var focusedDisplay: String?
    /// Whether the focused window is out of the layout — what `float toggle`
    /// would undo — so the menu can say which way it goes. Nil with nothing
    /// focused, or from an older daemon.
    public var focusedFloating: Bool?

    public init(
        spaces: [SpaceStatus], windows: [BarWindowStatus],
        focusedDisplay: String? = nil, focusedFloating: Bool? = nil,
        tiles: [BarTile]? = nil, focusedWindow: WindowID? = nil, mode: String? = nil
    ) {
        self.spaces = spaces
        self.windows = windows
        self.focusedDisplay = focusedDisplay
        self.focusedFloating = focusedFloating
        self.tiles = tiles
        self.focusedWindow = focusedWindow
        self.mode = mode
    }

    /// The workspace the menu bar names: the one showing on the focused
    /// display. With a workspace showing on every display, the first one
    /// showing was always the first display's, and switching workspaces on
    /// the second display never changed the menu bar.
    public static func current(in spaces: [SpaceStatus], focusedDisplay: String?) -> SpaceStatus? {
        spaces.first { $0.current && $0.display == focusedDisplay } ?? spaces.first(where: \.current)
    }
}

/// `query windows`: a WindowInfo plus weft's verdict on it. `floating` is nil
/// for a window in a layout, and otherwise names why it is not — "manual"
/// (the user floated it), "popup" (not a tileable window), "quirk" (refused
/// its frame twice), "scratchpad" (it belongs to one), "rule" (a `manage = false` rule matched).
///
/// `spaces` is desktop ids, like everything else out here.
public struct WindowStatus: Codable, Sendable, Equatable {
    public var id: WindowID
    public var app: String
    public var title: String
    public var pid: Int32
    public var spaces: [SpaceID]
    public var frame: Frame
    public var bound: Bool
    public var floating: String?

    public init(
        id: WindowID,
        app: String,
        title: String,
        pid: Int32,
        spaces: [SpaceID],
        frame: Frame,
        bound: Bool,
        floating: String? = nil
    ) {
        self.id = id
        self.app = app
        self.title = title
        self.pid = pid
        self.spaces = spaces
        self.frame = frame
        self.bound = bound
        self.floating = floating
    }
}

/// `query workspaces`: how weft's workspaces sit on this Mac's displays, from
/// the daemon's point of view. Settings draws its display picture from this
/// and `weftctl doctor` reports it.
public struct WorkspacesStatus: Codable, Sendable, Equatable {
    public struct Display: Codable, Sendable, Equatable {
        public var uuid: String
        /// 1-based, west to east — what `focus display N` counts.
        public var index: Int
        /// Which of this display's macOS desktops weft manages, 1-based in
        /// Mission Control order. Nil when it could not be placed.
        public var managedDesktop: Int?
        /// How many macOS desktops this display has. More than one is fine;
        /// weft pauses on the others.
        public var desktops: Int
        /// Showing another desktop or a fullscreen app right now.
        public var paused: Bool
        /// Label of the workspace this display shows (or would, once back).
        public var showing: String?
        /// The display's name, as System Settings shows it.
        public var name: String?
        /// Where this display's hidden windows go (`Corner.rawValue`). Nil
        /// when every corner has a neighbour: they are parked at another
        /// display's corner instead.
        public var parkCorner: String?

        public init(
            uuid: String, index: Int, managedDesktop: Int?, desktops: Int,
            paused: Bool, showing: String?, name: String? = nil, parkCorner: String? = nil
        ) {
            self.uuid = uuid
            self.index = index
            self.managedDesktop = managedDesktop
            self.desktops = desktops
            self.paused = paused
            self.showing = showing
            self.name = name
            self.parkCorner = parkCorner
        }
    }

    /// How many workspaces exist.
    public var workspaces: Int
    public var displays: [Display]

    public init(workspaces: Int, displays: [Display]) {
        self.workspaces = workspaces
        self.displays = displays
    }

    /// Displays with desktops weft pauses on.
    public var displaysWithExtraDesktops: [Display] { displays.filter { $0.desktops > 1 } }
}
