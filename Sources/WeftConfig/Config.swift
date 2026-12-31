import Foundation
import WeftCore
import WeftInput

// MARK: - Typed schema

public struct ScreenReserve: Sendable, Equatable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double

    public init(top: Double = 0, bottom: Double = 0, left: Double = 0, right: Double = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }
}

public struct GeneralConfig: Sendable, Equatable {
    public var innerGap: Double
    /// How far each window in a stack is inset from the one behind it, so the
    /// pile is visible rather than looking like one window. 0 = flat.
    public var stackOffset: Double
    /// `TilingConfig.loneMaxWidth`; 0 lets a single window fill the screen.
    public var singleWindowMaxWidth: Double
    /// Whether to ask GitHub, once a day, if a newer weft has been released.
    ///
    /// weft installs from a curl script or a clone, so nothing else will ever
    /// tell a user a fix exists. The check sends no identifying information
    /// beyond a `weft/<version>` user agent, downloads nothing and installs
    /// nothing — it surfaces a version number and the command to run.
    public var checkForUpdates: Bool
    /// Whether to manage windows belonging to menu-bar-only apps.
    ///
    /// Off by default: their windows are dropdown panels, and tiling one takes
    /// a slot in the layout and steals the focus that clicking away would
    /// otherwise use to dismiss it. On for anyone running a real app as an
    /// agent who wants it tiled anyway.
    public var manageMenubarApps: Bool
    public var outerGap: TilingConfig.OuterGap
    public var defaultLayout: LayoutKind
    public var mouseModifier: String
    /// Whether a plain click-and-drag on the border between two tiled windows
    /// resizes them.
    ///
    /// On, because it is what every other tiling window manager does and the
    /// alternative — hold a modifier, or enter a resize mode — is something
    /// you have to be told about. weft claims a bare click only when it lands
    /// inside a border's grab strip, so with this on every other click still
    /// reaches the app untouched.
    public var mouseBorderResize: Bool
    /// Whether dragging a tiled window by its title bar rearranges it, the
    /// others making room. Off, it goes back to its tile when let go. The
    /// modifier drag rearranges either way.
    public var dragToRearrange: Bool
    public var mouseFollowsFocus: Bool
    public var focusFollowsMouse: Bool
    /// Whether a rule's `space = "…"` also switches to that desktop.
    ///
    /// A rule always places the window, with a move nobody sees: the window
    /// opens and is on its desktop. On by default (NATIVE.md, "Moving
    /// windows"), so the app the user just opened is in front of them; off
    /// leaves them where they were.
    public var followSpaceRules: Bool
    /// Where an exiting fullscreen window goes (`FullscreenReturnPolicy`):
    /// back to the desktop it was a member of — the user's own act, the
    /// workspace they were on, arrangement restored — or handed to the
    /// matching `[[rule]] space` half as if the window were opening now.
    public var fullscreenReturn: FullscreenReturnPolicy
    /// Bundle ids whose `AXEnhancedUserInterface` weft must leave alone.
    ///
    /// Chromium and Electron apps switch that attribute on the moment any
    /// accessibility client looks at their windows, and with it on every
    /// resize goes through a slow, animated relayout. weft turns it off for
    /// the instant of each frame write and back on after. An app whose
    /// assistive tooling misbehaves with that goes here.
    public var enhancedUIExempt: [String]
    /// Whether placed windows glide into their slots instead of teleporting
    /// (`LiveAnimator` in WeftPlatform): the real windows follow a spring at
    /// the display's refresh rate, newest frame first for a slow app, and
    /// land on the exact frame. On by default; Reduce Motion makes every
    /// move instant.
    public var placementAnimation: Bool
    /// The glide's spring: its natural frequency in rad/s. Higher arrives
    /// sooner and snappier; 26 (Shuttle's) is about a quarter of a second.
    public static let stiffnessRange = 10...60
    public var placementStiffness: Double
    public var reserve: ScreenReserve

    public init(
        innerGap: Double = 8,
        stackOffset: Double = 8,
        singleWindowMaxWidth: Double = 0,
        manageMenubarApps: Bool = false,
        checkForUpdates: Bool = true,
        outerGap: TilingConfig.OuterGap = TilingConfig.OuterGap(top: 8, bottom: 8, left: 8, right: 8),
        defaultLayout: LayoutKind = .bsp,
        mouseModifier: String = "alt",
        mouseBorderResize: Bool = true,
        dragToRearrange: Bool = true,
        mouseFollowsFocus: Bool = true,
        focusFollowsMouse: Bool = false,
        followSpaceRules: Bool = true,
        enhancedUIExempt: [String] = [],
        fullscreenReturn: FullscreenReturnPolicy = .last,
        placementAnimation: Bool = true,
        placementStiffness: Double = 26,
        reserve: ScreenReserve = ScreenReserve()
    ) {
        self.innerGap = innerGap
        self.stackOffset = stackOffset
        self.singleWindowMaxWidth = singleWindowMaxWidth
        self.manageMenubarApps = manageMenubarApps
        self.checkForUpdates = checkForUpdates
        self.outerGap = outerGap
        self.defaultLayout = defaultLayout
        self.mouseModifier = mouseModifier
        self.mouseBorderResize = mouseBorderResize
        self.dragToRearrange = dragToRearrange
        self.mouseFollowsFocus = mouseFollowsFocus
        self.focusFollowsMouse = focusFollowsMouse
        self.followSpaceRules = followSpaceRules
        self.enhancedUIExempt = enhancedUIExempt
        self.fullscreenReturn = fullscreenReturn
        self.placementAnimation = placementAnimation
        self.placementStiffness = placementStiffness
        self.reserve = reserve
    }

    public func asTilingConfig() -> TilingConfig {
        TilingConfig(
            innerGap: innerGap, outerGap: outerGap, stackOffset: stackOffset, loneMaxWidth: singleWindowMaxWidth
        )
    }
}

public struct SpaceDecl: Sendable, Equatable {
    public var label: String
    public var layout: LayoutKind
    /// `display = "main" | "secondary" | N | "name"`: the display this
    /// workspace shows on. Nil shows it on whichever display you are on.
    public var display: DisplayPin?

    public init(label: String, layout: LayoutKind, display: DisplayPin? = nil) {
        self.label = label
        self.layout = layout
        self.display = display
    }
}

public struct SketchybarIntegrationConfig: Sendable, Equatable {
    public var enabled: Bool
    public var barName: String
    public var reserve: ScreenReserve?
    public var coalesceMs: Int
    public var events: [String]

    public init(
        enabled: Bool = false,
        barName: String = "sketchybar",
        reserve: ScreenReserve? = nil,
        coalesceMs: Int = 16,
        events: [String] = []
    ) {
        self.enabled = enabled
        self.barName = barName
        self.reserve = reserve
        self.coalesceMs = coalesceMs
        self.events = events
    }
}

/// Window borders, drawn by JankyBorders. weft starts and supervises
/// `borders`, and passes it these settings; it draws nothing itself.
public struct BordersIntegrationConfig: Sendable, Equatable {
    public var enabled: Bool
    public var args: [String]
    public var supervise: Bool
    public var activeColor: [String: String]
    public var modeColor: [String: String]
    /// Nil means "take it from `args`". Set, these seed the JankyBorders
    /// arguments, so a config written for weft's old renderer keeps
    /// producing the same border without being rewritten.
    public var width: Double?
    /// Corner shape: `round`, `square` or `uniform`, straight from
    /// JankyBorders' `style=`.
    public var style: String?
    /// weft's old renderer's corner radius, in points. JankyBorders has
    /// no equivalent — it only knows round vs square — so this is kept for
    /// back-compat and read as a *shape* by `resolvedStyle`, never emitted.
    /// It used to be passed through as `radius=`, which is not an argument
    /// JankyBorders accepts: it rejected the whole invocation and exited 1.
    public var radius: Double?
    public var inactiveColor: String?
    public var showInactive: Bool

    public init(
        enabled: Bool = false,
        args: [String] = [],
        supervise: Bool = true,
        activeColor: [String: String] = [:],
        modeColor: [String: String] = [:],
        width: Double? = nil,
        style: String? = nil,
        radius: Double? = nil,
        inactiveColor: String? = nil,
        showInactive: Bool = true
    ) {
        self.enabled = enabled
        self.args = args
        self.supervise = supervise
        self.activeColor = activeColor
        self.modeColor = modeColor
        self.width = width
        self.style = style
        self.radius = radius
        self.inactiveColor = inactiveColor
        self.showInactive = showInactive
    }

    /// A `key=value` from JankyBorders' argument list, so `args = ["width=5.0"]`
    /// keeps meaning what it meant.
    public func arg(_ key: String) -> String? {
        for a in args where a.hasPrefix("\(key)=") {
            return String(a.dropFirst(key.count + 1))
        }
        return nil
    }

    /// Stroke width to pass to JankyBorders.
    public var resolvedWidth: Double {
        width ?? arg("width").flatMap(Double.init) ?? 2
    }

    /// Colour for everything that is not focused.
    public var resolvedInactiveColor: String {
        inactiveColor ?? arg("inactive_color") ?? "0x40414868"
    }

    /// Fallback active colour, for a layout with no entry in `active-color`.
    ///
    /// `active-color` is a per-layout table, so the bare fallback is whatever
    /// `args` says, then weft's own blue. `bsp` is read first because that is
    /// the layout all but a float space is in, and it is what the Settings
    /// window's one colour well writes.
    public var resolvedActiveColor: String {
        activeColor["bsp"] ?? arg("active_color") ?? "0xff7aa2f7"
    }

    /// Corner shape, as JankyBorders spells it.
    ///
    /// weft's old renderer took a numeric `radius`; JankyBorders only
    /// knows round, square and uniform, so a radius survives as the shape it
    /// implied — zero meant square corners, anything else meant rounded.
    /// `round` follows each window's own corners, which is what the Settings
    /// window's "Match each window's corners" always meant.
    public var resolvedStyle: String {
        if let style { return style }
        if let s = arg("style") { return s }
        if let radius { return radius <= 0 ? "square" : "round" }
        return "round"
    }

    /// The argument list to hand JankyBorders.
    ///
    /// `args` is passed through as written and always wins — it is the escape
    /// hatch for anything the Settings window does not model (`blacklist`,
    /// `background_color`, a `gradient(...)` colour) — and every key weft owns
    /// is folded in for whatever `args` leaves unset.
    ///
    /// Every key here is one `man borders` lists. It matters more than it
    /// looks: JankyBorders rejects an *invocation* containing an argument it
    /// does not know ("Invalid argument", exit 1), so a single stray key does
    /// not degrade — it takes the whole border with it, on launch and on
    /// every live update.
    public var resolvedArgs: [String] {
        var out = args
        func addIfAbsent(_ key: String, _ value: String?) {
            guard let value, arg(key) == nil else { return }
            out.append("\(key)=\(value)")
        }
        addIfAbsent("width", String(resolvedWidth))
        addIfAbsent("style", resolvedStyle)
        // Off is the JankyBorders default, and off on a Retina display means
        // the border is drawn at 1x and scaled up: a 2-point ring of the
        // chosen colour arrives as a soft, washed-out version of it. Nobody
        // picking a colour in Settings is asking for that.
        addIfAbsent("hidpi", "on")
        addIfAbsent("active_color", resolvedActiveColor)
        // `show-inactive = false` has no JankyBorders equivalent; a fully
        // transparent inactive colour is the same picture.
        addIfAbsent("inactive_color", showInactive ? resolvedInactiveColor : "0x00000000")
        return out
    }
}

/// Parse a border colour as written in weft.toml — `0xAARRGGBB`, `#rrggbb`
/// or bare hex — into 0xAARRGGBB. `#rrggbb` with no alpha is opaque.
public func parseBorderColor(_ text: String) -> UInt32? {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("0x") { s.removeFirst(2) }
    else if s.hasPrefix("#") { s.removeFirst(1) }
    guard let value = UInt32(s, radix: 16) else { return nil }
    if s.count == 6 { return 0xff00_0000 | value }
    if s.count == 8 { return value }
    return nil
}

public struct IntegrationsConfig: Sendable, Equatable {
    public var sketchybar: SketchybarIntegrationConfig
    public var borders: BordersIntegrationConfig

    public init(
        sketchybar: SketchybarIntegrationConfig = SketchybarIntegrationConfig(),
        borders: BordersIntegrationConfig = BordersIntegrationConfig()
    ) {
        self.sketchybar = sketchybar
        self.borders = borders
    }
}

public struct ValidatedConfig: Sendable, Equatable {
    public var general: GeneralConfig
    public var spaces: [SpaceDecl]
    public var rules: [Rule]
    public var scratchpads: [ScratchpadDecl]
    public var keymap: Keymap
    public var integrations: IntegrationsConfig
    /// Settings this build no longer honours. Loaded anyway; reported by
    /// `weftctl doctor`, the daemon log and the settings window.
    public var warnings: [ConfigWarning]

    public init(
        general: GeneralConfig,
        spaces: [SpaceDecl],
        rules: [Rule],
        scratchpads: [ScratchpadDecl] = [],
        keymap: Keymap,
        integrations: IntegrationsConfig = IntegrationsConfig(),
        warnings: [ConfigWarning] = []
    ) {
        self.general = general
        self.spaces = spaces
        self.rules = rules
        self.scratchpads = scratchpads
        self.keymap = keymap
        self.integrations = integrations
        self.warnings = warnings
    }

    public static var `default`: ValidatedConfig {
        ValidatedConfig(
            general: GeneralConfig(
                innerGap: 8,
                stackOffset: 8,
                manageMenubarApps: false,
                checkForUpdates: true,
                outerGap: TilingConfig.OuterGap(top: 8, bottom: 8, left: 8, right: 8),
                defaultLayout: .bsp,
                mouseModifier: "alt",
                mouseFollowsFocus: true,
                focusFollowsMouse: false,
                reserve: ScreenReserve()
            ),
            spaces: [],
            rules: [],
            keymap: .default,
            integrations: IntegrationsConfig()
        )
    }
}

public struct ConfigError: Error, Sendable, Equatable {
    public var line: Int
    public var message: String
}

/// Something the config asked for that weft no longer does, but which is not
/// worth refusing to start over.
///
/// The parser is otherwise strict — an unknown key is an error with a line
/// number, because a silently ignored typo is a setting that mysteriously
/// does nothing. A key that *used* to work is a different case: the user did
/// not make a mistake, weft changed under them, and failing to load their
/// whole config over it would take their desktop away to make a point.
public struct ConfigWarning: Sendable, Equatable, Codable {
    public var line: Int
    public var message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }
}

// MARK: - Loader (strict: typos fail loudly with line numbers)

/// Load + validate weft.toml. Unknown sections/keys are errors — except
/// [integrations.*], which parses now and activates in M6.5 (warned, kept so
/// copy-pasted DESIGN examples don't break).
/// "'sticky', which was removed (…)" for a command weft no longer has, else nil.
func removedCommand(_ text: String) -> String? {
    do {
        _ = try Command.parse(text)
    } catch CommandParseError.removed(let name, let instead) {
        return "'\(name)', which was removed (\(instead))"
    } catch {}
    return nil
}

public func loadConfig(_ input: String) throws -> ValidatedConfig {
    // Retired settings land here rather than throwing. See `ConfigWarning`.
    var warnings: [ConfigWarning] = []
    let doc: TomlDocument
    do {
        doc = try parseTOML(input)
    } catch let e as TomlError {
        throw ConfigError(line: e.line, message: e.message)
    }
    func err(_ path: String, _ message: String) -> ConfigError {
        ConfigError(line: doc.lines[path] ?? 0, message: "\(path): \(message)")
    }

    // Unknown sections check.
    for name in doc.tables.keys {
        if name == "general" || name == "keys" || name.hasPrefix("mode.") { continue }
        if name == "integrations" || name == "integrations.sketchybar" || name == "integrations.borders" {
            continue
        }
        throw ConfigError(line: doc.lines[name] ?? 0, message: "unknown section [\(name)]")
    }
    for name in doc.arrays.keys where name != "space" && name != "rule" && name != "scratchpad" {
        throw ConfigError(line: doc.lines["\(name)#0"] ?? 0, message: "unknown [[\(name)]]")
    }

    // [general]
    var general = ValidatedConfig.default.general
    if let g = doc.tables["general"] {
        for (k, v) in g {
            let path = "general.\(k)"
            switch k {
            case "inner-gap":
                guard case .int(let n) = v, n >= 0 else {
                    throw err(path, "expected non-negative int")
                }
                general.innerGap = Double(n)
            case "stack-offset":
                guard case .int(let n) = v, n >= 0 else {
                    throw err(path, "expected non-negative int")
                }
                general.stackOffset = Double(n)
            case "single-window-max-width":
                guard case .int(let n) = v, n == 0 || n >= 400 else {
                    throw err(path, "expected a width in points, 400 or more (0 fills the screen)")
                }
                general.singleWindowMaxWidth = Double(n)
            case "check-for-updates":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.checkForUpdates = b
            case "manage-menubar-apps":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.manageMenubarApps = b
            case "outer-gap":
                general.outerGap = try parseOuterGap(v, path: path, lines: doc.lines)
            case "default-layout":
                guard case .string(let s) = v else { throw err(path, "expected bsp|float") }
                if s == "scroll" {
                    warnings.append(ConfigWarning(
                        line: doc.lines[path] ?? 0,
                        message: "the scroll layout was removed — using bsp"
                    ))
                    general.defaultLayout = .bsp
                    break
                }
                guard let kind = LayoutKind(rawValue: s) else {
                    throw err(path, "expected bsp|float")
                }
                general.defaultLayout = kind
            case "mouse-modifier":
                guard case .string(let s) = v else { throw err(path, "expected string") }
                general.mouseModifier = s
            case "mouse-border-resize":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.mouseBorderResize = b
            case "drag-to-rearrange":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.dragToRearrange = b
            case "follow-space-rules":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.followSpaceRules = b
            case "placement-animation":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.placementAnimation = b
            case "placement-stiffness":
                guard case .int(let n) = v, (GeneralConfig.stiffnessRange).contains(n) else {
                    throw err(path, "expected a whole number from \(GeneralConfig.stiffnessRange.lowerBound) to \(GeneralConfig.stiffnessRange.upperBound)")
                }
                general.placementStiffness = Double(n)
            case "fullscreen-return":
                guard case .string(let s) = v else { throw err(path, "expected last|rule") }
                guard let policy = FullscreenReturnPolicy(rawValue: s) else {
                    throw err(path, "expected last|rule")
                }
                general.fullscreenReturn = policy
            case "mouse-follows-focus":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.mouseFollowsFocus = b
            case "focus-follows-mouse":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                general.focusFollowsMouse = b
            case "workspace-swipe-fingers":
                // weft's own swipe between virtual workspaces. Workspaces are
                // macOS desktops now, and macOS's own swipe moves between them.
                warnings.append(ConfigWarning(
                    line: doc.lines[path] ?? 0,
                    message: "workspace-swipe-fingers was removed — macOS's own swipe switches desktops; "
                        + "`weftctl config tidy` removes it"
                ))
            case "scroll-animation-ms":
                warnings.append(ConfigWarning(
                    line: doc.lines[path] ?? 0,
                    message: "scroll-animation-ms was removed with the scroll layout — ignored"
                ))
            case "enhanced-ui-exempt":
                guard case .array(let arr) = v else { throw err(path, "expected array of bundle ids") }
                var ids: [String] = []
                for item in arr {
                    guard case .string(let id) = item else { throw err(path, "expected string in array") }
                    ids.append(id)
                }
                general.enhancedUIExempt = ids
            case "workspaces", "workspace-anchor":
                // 0.9.11–0.9.14 chose between workspaces on native desktops
                // and workspaces on an anchor desktop. There is one model now
                // — weft's workspaces on one desktop per display — so both
                // keys are read and ignored rather than failing a config that
                // was valid yesterday. `weftctl config migrate` removes them.
                warnings.append(ConfigWarning(
                    line: doc.lines[path] ?? 0,
                    message: "\(k) is no longer a setting — weft keeps its workspaces on one "
                        + "desktop per display — ignored"
                ))
            case "reserve":
                general.reserve = try parseReserve(v, path: path, lines: doc.lines)
            default:
                throw err(path, "unknown general key")
            }
        }
    }

    // [[space]]
    var spaces: [SpaceDecl] = []
    var seenLabels = Set<String>()
    var pinned: [(label: String, line: Int)] = []
    for (i, elem) in (doc.arrays["space"] ?? []).enumerated() {
        let at = { (k: String) in doc.lines["space#\(i).\(k)"] ?? 0 }
        guard case .string(let label) = elem["label"], !label.isEmpty else {
            throw ConfigError(line: at("label"), message: "space#\(i): label is required")
        }
        guard seenLabels.insert(label).inserted else {
            throw ConfigError(line: at("label"), message: "duplicate space label '\(label)'")
        }
        var layout = general.defaultLayout
        if let lv = elem["layout"] {
            guard case .string(let s) = lv else {
                throw ConfigError(line: at("layout"), message: "expected bsp|float")
            }
            if s == "scroll" {
                warnings.append(ConfigWarning(
                    line: at("layout"),
                    message: "space '\(label)': the scroll layout was removed — using bsp"
                ))
                layout = .bsp
            } else if let kind = LayoutKind(rawValue: s) {
                layout = kind
            } else {
                throw ConfigError(line: at("layout"), message: "expected bsp|float")
            }
        }
        if elem["scroll"] != nil {
            warnings.append(ConfigWarning(
                line: at("scroll"),
                message: "space '\(label)': scroll settings were removed with the layout — ignored"
            ))
        }
        // A desktop's display is macOS's to decide (NATIVE.md, "Numbering
        // and labels"): read, ignored, warned about once for all of them.
        let display: DisplayPin? = nil
        if elem["display"] != nil {
            pinned.append((label, at("display")))
        }
        for k in elem.keys where !["label", "layout", "scroll", "display"].contains(k) {
            throw ConfigError(line: at(k), message: "unknown space key '\(k)'")
        }
        spaces.append(SpaceDecl(label: label, layout: layout, display: display))
    }
    if let first = pinned.first {
        let names = pinned.map { "'\($0.label)'" }.joined(separator: ", ")
        warnings.append(ConfigWarning(
            line: first.line,
            message: "display is ignored on \(pinned.count == 1 ? "space" : "spaces") \(names) — macOS decides "
                + "which display a desktop is on; `weftctl config tidy` removes it"
        ))
    }

    // [[rule]]
    var rules: [Rule] = []
    for (i, elem) in (doc.arrays["rule"] ?? []).enumerated() {
        let at = { (k: String) in doc.lines["rule#\(i).\(k)"] ?? 0 }
        func str(_ k: String) throws -> String? {
            guard let v = elem[k] else { return nil }
            guard case .string(let s) = v else {
                throw ConfigError(line: at(k), message: "expected string")
            }
            return s
        }
        let rule = Rule(
            bundleID: try str("bundle-id"),
            app: try str("app"),
            title: try str("title"),
            space: try str("space"),
            manage: try {
                guard let v = elem["manage"] else { return nil }
                guard case .bool(let b) = v else {
                    throw ConfigError(line: at("manage"), message: "expected bool")
                }
                return b
            }()
        )
        guard rule.bundleID != nil || rule.app != nil || rule.title != nil else {
            throw ConfigError(
                line: doc.lines["rule#\(i)"] ?? 0,
                message: "rule#\(i): at least one of bundle-id/app/title is required"
            )
        }
        for pattern in [rule.app, rule.title].compactMap({ $0 }) {
            guard (try? NSRegularExpression(pattern: pattern)) != nil else {
                throw ConfigError(line: at("app"), message: "bad regex: \(pattern)")
            }
        }
        for k in elem.keys
            where k != "bundle-id" && k != "app" && k != "title" && k != "space" && k != "manage"
        {
            throw ConfigError(line: at(k), message: "unknown rule key '\(k)'")
        }
        rules.append(rule)
    }

    // [[scratchpad]]
    var scratchpads: [ScratchpadDecl] = []
    for (i, elem) in (doc.arrays["scratchpad"] ?? []).enumerated() {
        func fail(_ key: String?, _ message: String) -> ConfigError {
            let path = key.map { "scratchpad#\(i).\($0)" } ?? "scratchpad#\(i)"
            return ConfigError(line: doc.lines[path] ?? 0, message: "[[scratchpad]] \(message)")
        }
        func str(_ k: String) throws -> String? {
            guard let v = elem[k] else { return nil }
            guard case .string(let s) = v, !s.isEmpty else { throw fail(k, "\(k): expected a string") }
            return s
        }
        func share(_ k: String, _ usual: Double) throws -> Double {
            let n: Double
            switch elem[k] {
            case nil: return usual
            case .int(let v)?: n = Double(v)
            case .float(let v)?: n = v
            default: throw fail(k, "\(k): expected a share of the screen, 0.1 to 1")
            }
            guard n >= 0.1, n <= 1 else { throw fail(k, "\(k): expected a share of the screen, 0.1 to 1") }
            return n
        }
        guard let name = try str("name") else { throw fail(nil, "needs a name") }
        guard !name.contains(where: \.isWhitespace), name != "assign", name != "toggle" else {
            throw fail("name", "name '\(name)': one word, and not assign or toggle")
        }
        guard !scratchpads.contains(where: { $0.name == name }) else {
            throw fail("name", "'\(name)' is declared twice")
        }
        let match = Rule(bundleID: try str("bundle-id"), app: try str("app"), title: try str("title"))
        for (key, pattern) in [("app", match.app), ("title", match.title)] {
            if let pattern, (try? NSRegularExpression(pattern: pattern)) == nil { throw fail(key, "bad regex: \(pattern)") }
        }
        let known: Set = ["name", "bundle-id", "app", "title", "launch", "width", "height"]
        for k in elem.keys.sorted() where !known.contains(k) { throw fail(k, "unknown key '\(k)'") }
        let launch = try str("launch")
        // Without one, weft could not tell which window the command opened.
        guard launch == nil || match != Rule() else {
            throw fail("launch", "'\(name)': launch needs a title, app or bundle-id to know its window by")
        }
        scratchpads.append(ScratchpadDecl(
            name: name, match: match, launch: launch,
            width: try share("width", ScratchpadDecl.defaultWidth), height: try share("height", ScratchpadDecl.defaultHeight)
        ))
    }

    // [keys] + [mode.*] — values use the shared command grammar (§7), so
    // typos fail here with line numbers instead of silently never firing.
    var modes: [String: [Chord: KeyAction]] = [:]
    /// Deferred `mode <name>` targets: (target, chord, line). Checked once every
    /// section has been parsed.
    var modeTargets: [(target: String, chord: String, line: Int)] = []
    var keyTables: [(mode: String, table: [String: TomlValue], prefix: String)] = []
    if let keys = doc.tables["keys"] {
        keyTables.append(("default", keys, "keys"))
    }
    for name in doc.tables.keys where name.hasPrefix("mode.") {
        keyTables.append((String(name.dropFirst(5)), doc.tables[name]!, name))
    }
    for (mode, table, prefix) in keyTables {
        guard !mode.isEmpty else { throw ConfigError(line: 0, message: "empty mode name") }
        var binds: [Chord: KeyAction] = [:]
        for (chordText, cmdValue) in table {
            let path = "\(prefix).\(chordText)"
            let line = doc.lines[path] ?? 0
            let chord: Chord
            do {
                chord = try parseChord(chordText)
            } catch {
                throw ConfigError(line: line, message: "bad chord '\(chordText)': \(error)")
            }
            // One command, or several run in order: `["space focus 3", "app toggle …"]`.
            let texts: [String]
            switch cmdValue {
            case .string(let text):
                texts = [text]
            case .array(let items):
                texts = try items.map { item in
                    guard case .string(let text) = item else {
                        throw ConfigError(line: line, message: "'\(chordText)': every step of a list must be a quoted command")
                    }
                    return text
                }
                guard !texts.isEmpty else {
                    throw ConfigError(line: line, message: "'\(chordText)' is bound to an empty list")
                }
            default:
                throw ConfigError(line: line, message: "keybind value must be a command in quotes, or a list of them")
            }
            var steps: [KeyAction] = []
            var retired = false
            for cmdText in texts {
                if cmdText.split(separator: " ").first == "mode" {
                    // Mode switches resolve locally in the input layer.
                    let parts = cmdText.split(separator: " ").map(String.init)
                    guard parts.count == 2 else {
                        throw ConfigError(line: line, message: "bad mode command: \(cmdText)")
                    }
                    steps.append(.mode(parts[1]))
                    modeTargets.append((target: parts[1], chord: chordText, line: line))
                } else if let removed = removedCommand(cmdText) {
                    // weft dropped this command (NATIVE.md). As with scroll:
                    // the bind goes, named, and the keymap keeps working.
                    warnings.append(ConfigWarning(
                        line: line, message: "'\(chordText)' is bound to \(removed) — unbound"
                    ))
                    retired = true
                } else if cmdText.split(separator: " ").first == "scroll" {
                    // A binding for the retired scroll layout. Every other
                    // unparseable command is a typo and fails the load; this one
                    // is weft changing under the user, so the bind is dropped
                    // and named, and the rest of their keymap keeps working.
                    warnings.append(ConfigWarning(
                        line: line,
                        message: "'\(chordText)' is bound to '\(cmdText)', which was removed with the scroll layout — unbound"
                    ))
                    retired = true
                } else {
                    do {
                        _ = try Command.parse(cmdText)
                    } catch {
                        throw ConfigError(line: line, message: "bad command '\(cmdText)': \(error)")
                    }
                    steps.append(.send(cmdText))
                }
            }
            if retired { continue }
            let action: KeyAction = steps.count == 1 ? steps[0] : .sequence(steps)
            if binds[chord] != nil {
                throw ConfigError(line: line, message: "duplicate chord '\(chordText)'")
            }
            binds[chord] = action
        }
        modes[mode] = binds
    }
    // Mode targets, now that every [mode.*] section has been seen. This cannot
    // be checked inline above: `[keys]` may bind `mode resize` several sections
    // before `[mode.resize]` is parsed.
    //
    // The input layer already ignores a switch to an undefined mode, so without
    // this the symptom of a typo is a key that does nothing at all, with no
    // error anywhere — the config loads, weftd runs, the bind is simply inert.
    for pending in modeTargets where pending.target != "default" && modes[pending.target] == nil {
        let known = modes.keys.sorted().filter { $0 != "default" }.joined(separator: ", ")
        throw ConfigError(
            line: pending.line,
            message: "'\(pending.chord)' switches to mode '\(pending.target)', which has no "
                + "[mode.\(pending.target)] section (defined: \(known.isEmpty ? "none" : known))"
        )
    }

    let keymap = modes.isEmpty ? Keymap.default : Keymap(
        modes: modes,
        initialMode: modes["default"] != nil ? "default" : modes.keys.sorted().first!
    )

    var integrations = ValidatedConfig.default.integrations
    if let sb = doc.tables["integrations.sketchybar"] {
        for (k, v) in sb {
            let path = "integrations.sketchybar.\(k)"
            switch k {
            case "enabled":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                integrations.sketchybar.enabled = b
            case "bar-name":
                guard case .string(let s) = v else { throw err(path, "expected string") }
                integrations.sketchybar.barName = s
            case "reserve":
                let res = try parseReserve(v, path: path, lines: doc.lines)
                integrations.sketchybar.reserve = res
                if general.reserve == ScreenReserve() {
                    general.reserve = res
                }
            case "coalesce-ms":
                guard case .int(let n) = v, n >= 0 else { throw err(path, "expected non-negative int") }
                integrations.sketchybar.coalesceMs = n
            case "events":
                guard case .array(let arr) = v else { throw err(path, "expected array of strings") }
                var evs: [String] = []
                for item in arr {
                    guard case .string(let s) = item else { throw err(path, "expected string in array") }
                    evs.append(s)
                }
                integrations.sketchybar.events = evs
            default:
                throw err(path, "unknown key")
            }
        }
    }
    if let bd = doc.tables["integrations.borders"] {
        for (k, v) in bd {
            let path = "integrations.borders.\(k)"
            switch k {
            case "enabled":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                integrations.borders.enabled = b
            case "supervise":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                integrations.borders.supervise = b
            case "backend":
                // Retired: weft drew its own borders until 0.9.22, and
                // `backend` chose between that and JankyBorders. JankyBorders
                // is the only one now. "janky" already says so; "native" is
                // read as the same thing and said once, not refused, so a
                // file written for the old renderer keeps its borders.
                guard case .string(let sv) = v, ["native", "janky"].contains(sv) else {
                    throw err(path, "expected janky")
                }
                if sv == "native" {
                    warnings.append(ConfigWarning(
                        line: doc.lines[path] ?? 0,
                        message: "[integrations.borders] backend = \"native\" is retired: weft no longer "
                            + "draws borders, JankyBorders does. Remove the line."
                    ))
                }
            case "width":
                guard let d = v.asDouble else { throw err(path, "expected number") }
                integrations.borders.width = d
            case "style":
                guard case .string(let sv) = v else { throw err(path, "expected string") }
                guard ["round", "square", "uniform"].contains(sv) else {
                    throw err(path, "expected round|square|uniform")
                }
                integrations.borders.style = sv
            case "radius":
                // JankyBorders has no numeric radius — passing one made it
                // reject the whole invocation — so it is read as `style`
                // instead, and the warning below says so.
                guard let d = v.asDouble else { throw err(path, "expected number") }
                integrations.borders.radius = d
            case "inactive-color":
                guard case .string(let sv) = v else { throw err(path, "expected string hex") }
                integrations.borders.inactiveColor = sv
            case "show-inactive":
                guard case .bool(let b) = v else { throw err(path, "expected bool") }
                integrations.borders.showInactive = b
            case "args":
                guard case .array(let arr) = v else { throw err(path, "expected array of strings") }
                var args: [String] = []
                for item in arr {
                    guard case .string(let s) = item else { throw err(path, "expected string in array") }
                    args.append(s)
                }
                integrations.borders.args = args
            case "active-color":
                guard case .table(let t) = v else { throw err(path, "expected table") }
                var map: [String: String] = [:]
                for (ck, cv) in t {
                    guard case .string(let cs) = cv else { throw err("\(path).\(ck)", "expected string hex") }
                    map[ck] = cs
                }
                integrations.borders.activeColor = map
            case "mode-color":
                guard case .table(let t) = v else { throw err(path, "expected table") }
                var map: [String: String] = [:]
                for (ck, cv) in t {
                    guard case .string(let cs) = cv else { throw err("\(path).\(ck)", "expected string hex") }
                    map[ck] = cs
                }
                integrations.borders.modeColor = map
            default:
                throw err(path, "unknown key")
            }
        }
        if let radius = integrations.borders.radius {
            let path = "integrations.borders.radius"
            warnings.append(ConfigWarning(
                line: doc.lines[path] ?? 0,
                message: "[integrations.borders] radius is not something JankyBorders can draw — "
                    + "using style = \"\(radius <= 0 ? "square" : "round")\". Set `style` instead."
            ))
        }
    }

    return ValidatedConfig(
        general: general, spaces: spaces, rules: rules, scratchpads: scratchpads, keymap: keymap,
        integrations: integrations, warnings: warnings.sorted { $0.line < $1.line }
    )
}

private func parseOuterGap(_ v: TomlValue, path: String, lines: [String: Int]) throws -> TilingConfig.OuterGap {
    func err(_ message: String) -> ConfigError {
        ConfigError(line: lines[path] ?? 0, message: "\(path): \(message)")
    }
    switch v {
    case .int(let n):
        guard n >= 0 else { throw err("expected non-negative int") }
        let d = Double(n)
        return TilingConfig.OuterGap(top: d, bottom: d, left: d, right: d)
    case .table(let t):
        func side(_ k: String) throws -> Double {
            guard let sv = t[k] else {
                throw err("outer-gap missing '\(k)' (or use a single int)")
            }
            guard case .int(let n) = sv, n >= 0 else {
                throw err("outer-gap.\(k): expected non-negative int")
            }
            return Double(n)
        }
        return TilingConfig.OuterGap(
            top: try side("top"), bottom: try side("bottom"),
            left: try side("left"), right: try side("right")
        )
    default:
        throw err("expected int or { top, bottom, left, right }")
    }
}

private func parseReserve(_ v: TomlValue, path: String, lines: [String: Int]) throws -> ScreenReserve {
    func err(_ message: String) -> ConfigError {
        ConfigError(line: lines[path] ?? 0, message: "\(path): \(message)")
    }
    switch v {
    case .table(let tbl):
        func side(_ name: String) throws -> Double {
            guard let val = tbl[name] else { return 0 }
            switch val {
            case .int(let n):
                guard n >= 0 else { throw err("\(name) must be non-negative") }
                return Double(n)
            case .float(let f):
                guard f >= 0 else { throw err("\(name) must be non-negative") }
                return f
            default:
                throw err("\(name) must be a number")
            }
        }
        for k in tbl.keys where k != "top" && k != "bottom" && k != "left" && k != "right" {
            throw err("unknown reserve key '" + k + "'")
        }
        return ScreenReserve(
            top: try side("top"),
            bottom: try side("bottom"),
            left: try side("left"),
            right: try side("right")
        )
    case .int(let n):
        guard n >= 0 else { throw err("expected non-negative int") }
        let d = Double(n)
        return ScreenReserve(top: d, bottom: d, left: d, right: d)
    default:
        throw err("expected int or inline table { top = ..., bottom = ..., left = ..., right = ... }")
    }
}
