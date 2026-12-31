import Foundation
import Testing
@testable import WeftConfig
@testable import WeftCore
@testable import WeftInput

@Test func parsesFullExample() throws {
    let doc = try parseTOML("""
        # comment
        [general]
        inner-gap = 8
        outer-gap = { top = 8, bottom = 8, left = 8, right = 8 }
        default-layout = "bsp"

        [[space]]
        label = "code"
        layout = "bsp"

        [[space]]
        label = "web"
        layout = "float"

        [[rule]]
        bundle-id = "com.apple.finder"
        manage = false

        [keys]
        "alt-h" = "focus west"
        "alt-shift-r" = "mode resize"

        [mode.resize]
        "h" = "resize left -60"
        "escape" = "mode default"
        """)
    #expect(doc.tables["general"]?["inner-gap"] == .int(8))
    #expect(doc.arrays["space"]?.count == 2)
    #expect(doc.arrays["rule"]?.count == 1)
    #expect(doc.tables["keys"]?.count == 2)
    #expect(doc.tables["mode.resize"]?.count == 2)
    // Line numbers tracked for error messages.
    #expect((doc.lines["general.inner-gap"] ?? 0) > 0)
    #expect((doc.lines["space#0.label"] ?? 0) > 0)
}

@Test func rejectsBadSyntax() {
    #expect(throws: TomlError.self) { try parseTOML("[general\ninner-gap = 8\n") }
    #expect(throws: TomlError.self) { try parseTOML("[general]\ninner-gap = 8\ninner-gap = 9\n") }
    #expect(throws: TomlError.self) { try parseTOML("inner-gap = 8\n") }
    #expect(throws: TomlError.self) { try parseTOML("[general]\na.b = 1\n") }
}

@Test func validatesFullConfig() throws {
    let cfg = try loadConfig("""
        [general]
        inner-gap = 4
        outer-gap = 10
        default-layout = "float"

        [[space]]
        label = "web"

        [[rule]]
        app = "^Ghostty$"
        space = "term"

        [keys]
        "alt-h" = "focus west"
        """)
    #expect(cfg.general.innerGap == 4)
    #expect(cfg.general.outerGap == TilingConfig.OuterGap(top: 10, bottom: 10, left: 10, right: 10))
    #expect(cfg.general.defaultLayout == .float)
    #expect(cfg.spaces == [SpaceDecl(label: "web", layout: .float)])
    #expect(cfg.rules.count == 1)
    #expect(cfg.keymap.modes["default"]?.count == 1)
}

@Test func rejectsBadConfig() {
    // Unknown layout.
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\ndefault-layout = \"waterfall\"\n")
    }
    // Bad chord.
    #expect(throws: ConfigError.self) {
        try loadConfig("[keys]\n\"alt-hyper-h\" = \"focus west\"\n")
    }
    // Bad command.
    #expect(throws: ConfigError.self) {
        try loadConfig("[keys]\n\"alt-h\" = \"frobnicate west\"\n")
    }
    // Rule without matchers.
    #expect(throws: ConfigError.self) {
        try loadConfig("[[rule]]\nmanage = false\n")
    }
    // Bad regex.
    #expect(throws: ConfigError.self) {
        try loadConfig("[[rule]]\napp = \"([\"\n")
    }
    // Duplicate space label.
    #expect(throws: ConfigError.self) {
        try loadConfig("[[space]]\nlabel = \"a\"\n[[space]]\nlabel = \"a\"\n")
    }
    // Unknown section.
    #expect(throws: ConfigError.self) {
        try loadConfig("[teleportation]\nspeed = 9\n")
    }
}

@Test func ruleMatching() {
    let rules = [
        Rule(bundleID: "com.apple.finder", manage: false),
        Rule(app: "^Ghostty$", space: "term"),
        Rule(app: "Brave", title: "Picture.in.Picture", manage: false),
    ]
    #expect(matchRules(rules, app: "Finder", bundleID: "com.apple.finder", title: "x") == RuleOutcome(space: nil, manage: false))
    #expect(matchRules(rules, app: "Ghostty", bundleID: "com.mitchellh.ghostty", title: "") == RuleOutcome(space: "term", manage: true))
    #expect(matchRules(rules, app: "Brave Browser", bundleID: "com.brave.browser", title: "Picture.in.Picture")?.manage == false)
    #expect(matchRules(rules, app: "Zen", bundleID: "app.zen", title: "") == nil)
    // First match wins.
    let ordered = [Rule(app: "^G", space: "first"), Rule(app: "^Ghostty$", space: "second")]
    #expect(matchRules(ordered, app: "Ghostty", bundleID: nil, title: "")?.space == "first")
}

@Test func aFloatRuleStillPlacesItsWindow() {
    // `manage = false` and `space = "main"` on one rule are two instructions,
    // not one. The space half used to be dropped on the floor: the window was
    // marked unmanaged and the sweep moved on before the move was considered,
    // so a floating window declared onto a desktop stayed wherever it opened
    // and could not be sent anywhere either.
    let outcome = matchRules(
        [Rule(app: "^WireGuard$", space: "main", manage: false)],
        app: "WireGuard", bundleID: nil, title: ""
    )
    #expect(outcome == RuleOutcome(space: "main", manage: false))
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: true, alreadyAttempted: false)
            == .move("main")
    )
}

@Test func anUnclassifiedWindowIsNotCarriedBetweenDesktops() {
    let outcome = RuleOutcome(space: "web", manage: true)
    // AX has not answered yet: wait for it rather than guess. Guessing "yes"
    // is how an app's sheet or popover gets moved to a desktop its parent is
    // not on, which leaves the parent rendering but deaf to clicks and
    // scrolls — the tiling path can afford that guess, this one cannot.
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: nil, alreadyAttempted: false)
            == .wait
    )
    // A panel or popover is never carried anywhere.
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: false, alreadyAttempted: false)
            == .skip
    )
    // A real window is.
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: true, alreadyAttempted: false)
            == .move("web")
    )
}

@Test func waitingDoesNotBurnTheOneMoveAWindowGets() {
    // `.wait` must not record an attempt, or the reclassify sweep that exists
    // to answer the question would find the window already spent.
    let outcome = RuleOutcome(space: "web", manage: true)
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: nil, alreadyAttempted: true)
            == .skip
    )
    #expect(
        spaceMoveDecision(outcome: outcome, isStandardWindow: true, alreadyAttempted: true)
            == .skip
    )
    // No space in the rule is nothing to decide.
    #expect(
        spaceMoveDecision(
            outcome: RuleOutcome(space: nil, manage: true),
            isStandardWindow: true, alreadyAttempted: false
        ) == .skip
    )
    #expect(
        spaceMoveDecision(outcome: nil, isStandardWindow: true, alreadyAttempted: false) == .skip
    )
}

@Test func parsesSpaceLayoutAndReserve() throws {
    let cfg = try loadConfig("""
        [general]
        reserve = { top = 34 }

        [[space]]
        label = "web"
        layout = "float"
        """)
    #expect(cfg.general.reserve == ScreenReserve(top: 34, bottom: 0, left: 0, right: 0))
    #expect(cfg.spaces.count == 1)
    #expect(cfg.spaces[0].layout == .float)
}

@Test func parsesIntegrationsConfig() throws {
    let cfg = try loadConfig("""
        [integrations.sketchybar]
        enabled = true
        bar-name = "sketchybar"
        reserve = { top = 34 }
        coalesce-ms = 20
        events = ["space_changed", "window_focused"]

        [integrations.borders]
        enabled = true
        args = ["style=round", "width=5.0", "hidpi=on"]
        supervise = true
        active-color = { bsp = "0xffe1e3e4", float = "0xfff5a97f" }
        mode-color = { resize = "0xffed8796" }
        """)
    #expect(cfg.integrations.sketchybar.enabled == true)
    #expect(cfg.integrations.sketchybar.barName == "sketchybar")
    #expect(cfg.integrations.sketchybar.reserve == ScreenReserve(top: 34, bottom: 0, left: 0, right: 0))
    #expect(cfg.integrations.sketchybar.coalesceMs == 20)
    #expect(cfg.integrations.sketchybar.events == ["space_changed", "window_focused"])
    #expect(cfg.general.reserve == ScreenReserve(top: 34, bottom: 0, left: 0, right: 0))

    #expect(cfg.integrations.borders.enabled == true)
    #expect(cfg.integrations.borders.args == ["style=round", "width=5.0", "hidpi=on"])
    #expect(cfg.integrations.borders.supervise == true)
    #expect(cfg.integrations.borders.activeColor["bsp"] == "0xffe1e3e4")
    #expect(cfg.integrations.borders.activeColor["float"] == "0xfff5a97f")
    #expect(cfg.integrations.borders.modeColor["resize"] == "0xffed8796")
}

/// `borders` rejects an invocation containing a key it does not know — it
/// prints "Invalid argument" and exits 1, taking every *other* setting in the
/// same invocation with it. So the argument list weft builds may only contain
/// keys `man borders` lists. `radius` is the one that got in: the Settings
/// window's corner-radius slider wrote it, and a border with a radius set
/// never drew at all.
@Test func resolvedArgsOnlyUseKeysJankyBordersKnows() throws {
    let known: Set<String> = [
        "style", "active_color", "inactive_color", "background_color",
        "width", "hidpi", "ax_focus", "blacklist", "whitelist",
    ]
    let cfg = try loadConfig("""
        [integrations.borders]
        enabled = true
        width = 3.0
        radius = 12.0
        inactive-color = "0x40414868"
        active-color = { bsp = "0xffff0000" }
        """)
    let keys: Set<String> = Set(
        cfg.integrations.borders.resolvedArgs.map { String($0.split(separator: "=")[0]) }
    )
    let unknown = keys.subtracting(known)
    #expect(unknown.isEmpty, "borders would reject: \(unknown.sorted())")
}

/// A config written entirely from the Settings window has an empty `args`, so
/// everything the border looks like has to come from the typed keys. Colour,
/// width and shape all reaching JankyBorders is the whole point; `hidpi` is
/// there because its default is off, and off on a Retina display renders the
/// border at 1x — the chosen colour arrives visibly washed out.
@Test func resolvedArgsCarryEverythingSettingsCanChange() throws {
    let cfg = try loadConfig("""
        [integrations.borders]
        enabled = true
        width = 3.0
        style = "square"
        show-inactive = true
        inactive-color = "0x40414868"
        active-color = { bsp = "0xffff0000", float = "0xff00ff00" }
        """)
    let args = Set(cfg.integrations.borders.resolvedArgs)
    #expect(args.contains("width=3.0"))
    #expect(args.contains("style=square"))
    #expect(args.contains("hidpi=on"))
    #expect(args.contains("active_color=0xffff0000"))
    #expect(args.contains("inactive_color=0x40414868"))
}

/// `args` stays the escape hatch for anything the Settings window does not
/// model, so a key written there wins over the one weft would have folded in.
@Test func explicitArgsWinOverTheTypedKeys() throws {
    let cfg = try loadConfig("""
        [integrations.borders]
        enabled = true
        width = 3.0
        args = ["width=9.0", "hidpi=off", "background_color=0x30000000"]
        """)
    let args = cfg.integrations.borders.resolvedArgs
    #expect(args.contains("width=9.0"))
    #expect(!args.contains("width=3.0"))
    #expect(args.contains("hidpi=off"))
    #expect(args.filter { $0.hasPrefix("hidpi=") }.count == 1)
    #expect(args.contains("background_color=0x30000000"))
}

/// JankyBorders has no numeric radius, so it survives as the shape it implied,
/// with a warning naming the key that replaced it.
@Test func aNumericRadiusBecomesAStyleAndSaysSo() throws {
    let square = try loadConfig("""
        [integrations.borders]
        enabled = true
        radius = 0
        """)
    #expect(square.integrations.borders.resolvedStyle == "square")
    #expect(square.warnings.contains { $0.message.contains("radius") })

    let round = try loadConfig("""
        [integrations.borders]
        enabled = true
        radius = 12.0
        """)
    #expect(round.integrations.borders.resolvedStyle == "round")
    #expect(round.warnings.contains { $0.message.contains("radius") })
}

/// weft no longer draws borders. `backend = "janky"` is what every file now
/// means and passes quietly; `"native"` keeps its borders, through JankyBorders,
/// and says so once rather than refusing the file.
@Test func theRetiredBackendKeyIsReadNotRefused() throws {
    #expect(try loadConfig("[integrations.borders]\nbackend = \"janky\"").warnings.isEmpty)
    let native = try loadConfig("[integrations.borders]\nenabled = true\nbackend = \"native\"")
    #expect(native.integrations.borders.enabled)
    #expect(native.warnings.contains { $0.message.contains("retired") })
    #expect(throws: ConfigError.self) { try loadConfig("[integrations.borders]\nbackend = \"quartz\"") }
}

/// A rule places its window either way, with an invisible move; following is
/// on unless refused (NATIVE.md, "Moving windows").
@Test func followSpaceRulesIsOnUnlessRefused() throws {
    #expect(try loadConfig("[keys]\n\"alt-h\" = \"focus west\"\n").general.followSpaceRules)
    #expect(try loadConfig("").general.followSpaceRules)
    #expect(try loadConfig("[general]\nfollow-space-rules = false").general.followSpaceRules == false)
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\nfollow-space-rules = \"yes\"")
    }
}

/// A fullscreen exit goes home unless the user handed it to the rule
/// (NATIVE.md, "Fullscreen"): the sweep restores the desktop the window was
/// a member of, by default.
@Test func fullscreenReturnIsLastUnlessAskedForTheRule() throws {
    #expect(try loadConfig("").general.fullscreenReturn == .last)
    #expect(try loadConfig("[general]\nfullscreen-return = \"rule\"").general.fullscreenReturn == .rule)
    #expect(try loadConfig("[general]\nfullscreen-return = \"last\"").general.fullscreenReturn == .last)
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\nfullscreen-return = \"home\"")
    }
}

/// Windows glide into their slots by default, behind Screen Recording
/// (REDESIGN roadmap 7); `placement-animation = false` is instant.
@Test func placementAnimationIsOnUnlessRefused() throws {
    #expect(try loadConfig("").general.placementAnimation)
    #expect(try loadConfig("[general]\nplacement-animation = false").general.placementAnimation == false)
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\nplacement-animation = \"yes\"")
    }
}

/// `show-inactive = false` has no JankyBorders equivalent, so it is drawn as
/// a fully transparent inactive colour rather than silently ignored.
@Test func hidingInactiveBordersMakesThemTransparent() throws {
    let cfg = try loadConfig("""
        [integrations.borders]
        enabled = true
        show-inactive = false
        inactive-color = "0x40414868"
        """)
    #expect(cfg.integrations.borders.resolvedArgs.contains("inactive_color=0x00000000"))
}

@Test func parsesMigratedConfig() throws {
    guard let text = try? String(contentsOfFile: "/tmp/migrated_clean.toml", encoding: .utf8) else { return }
    let validated = try loadConfig(text)
    #expect(validated.general.innerGap == 8)
    #expect(validated.general.outerGap.top == 8)
    #expect(validated.general.mouseFollowsFocus == true)
    #expect(validated.general.mouseModifier == "alt")
    #expect(validated.spaces.count >= 7)
    #expect(validated.rules.count >= 10)
    #expect(validated.keymap.modes["default"]?.count ?? 0 >= 20)
}

// examples/weft.toml is copied verbatim into ~/.config/weft on a fresh
// install, so it is not just a sample — it is what a first-time user's weft
// actually does. These tests are about it being a *reasonable default for a
// stranger*, not about it containing any particular binding.

/// `loadConfig` is strict — it rejects a bad chord, an unparseable command and
/// (since the mode check below) an undefined mode target — so simply loading
/// the shipped file covers every binding in it.
@Test func exampleConfigParses() throws {
    let validated = try loadConfig(try exampleText())
    #expect(validated.general.innerGap == 8)
    #expect(validated.general.defaultLayout == .bsp)
    #expect(validated.keymap.modes["default"]?.count ?? 0 > 20)
}


/// A mode captures bare keys, so a mode with no way out is a keyboard that has
/// stopped working as far as the user is concerned.
@Test func everyExampleModeHasAnExit() throws {
    let validated = try loadConfig(try exampleText())
    for (mode, binds) in validated.keymap.modes where mode != "default" {
        let exits = binds.values.contains { action in
            if case .mode("default") = action { return true }
            return false
        }
        #expect(exits, "mode '\(mode)' has no binding back to default")
    }
}

/// Both integrations drive a binary weft does not install. On by default they
/// are a silent no-op on any machine without Homebrew — which is the state the
/// old example shipped in.
@Test func exampleDoesNotEnableToolsItCannotInstall() throws {
    let validated = try loadConfig(try exampleText())
    #expect(validated.integrations.borders.enabled == false)
    #expect(validated.integrations.sketchybar.enabled == false)
}

/// The shipped file labels desktops 1–8 by number, so ⌥N and the label agree,
/// and pins none of them: macOS decides a desktop's display.
@Test func exampleLabelsDesktopsByNumber() throws {
    let validated = try loadConfig(try exampleText())
    #expect(validated.spaces.map(\.label) == (1...8).map(String.init))
    #expect(validated.spaces.allSatisfy { $0.display == nil })
    #expect(validated.warnings.isEmpty)

    let declared = Set(validated.spaces.map(\.label))
    for binds in validated.keymap.modes.values {
        for command in binds.values.flatMap(\.commands) {
            let parts = command.split(separator: " ").map(String.init)
            guard parts.count >= 3, parts[0] == "space",
                  parts[1] == "focus" || parts[1] == "move-window"
            else { continue }
            #expect(
                declared.contains(parts[2]) || parts[2] == "recent",
                "'\(command)' names a workspace the shipped config does not declare"
            )
        }
    }
}

/// weftd rejects a rule that matches nothing, so this is really a check that
/// the file still loads — but it fails with a useful name when someone
/// comments out an `app` line and leaves the block behind.
@Test func exampleRulesAllMatchSomething() throws {
    let validated = try loadConfig(try exampleText())
    #expect(!validated.rules.isEmpty)
    for rule in validated.rules {
        #expect(
            rule.app != nil || rule.title != nil || rule.bundleID != nil,
            "a [[rule]] block has no matcher"
        )
    }
}

@Test func rejectsSwitchToUndefinedMode() throws {
    // The symptom without this check is the worst kind: the config loads, weftd
    // starts, and one key is simply inert with nothing logged anywhere.
    let config = """
        [keys]
        "alt-r" = "mode reisze"

        [mode.resize]
        "escape" = "mode default"
        """
    do {
        _ = try loadConfig(config)
        Issue.record("expected a ConfigError for the undefined mode 'reisze'")
    } catch let error as ConfigError {
        // The message has to carry enough to fix it without opening the docs:
        // which bind, which mode is missing, and what does exist to compare to.
        #expect(error.line == 2)
        #expect(error.message.contains("alt-r"))
        #expect(error.message.contains("reisze"))
        #expect(error.message.contains("defined: resize"))
    }
}

@Test func acceptsModeTargetDefinedLaterInTheFile() throws {
    // `[keys]` binds the mode several sections before `[mode.*]` is parsed, so
    // the check has to be deferred rather than done inline.
    let cfg = try loadConfig("""
        [keys]
        "alt-r" = "mode resize"

        [mode.resize]
        "escape" = "mode default"
        """)
    #expect(cfg.keymap.modes["resize"]?.count == 1)
}

@Test func modeDefaultIsAlwaysAValidTarget() throws {
    #expect(throws: Never.self) {
        try loadConfig("""
            [mode.resize]
            "escape" = "mode default"
            """)
    }
}

/// Located relative to this source file rather than the working directory.
/// The old version read a bare relative path and silently returned when it
/// missed, so running the suite from anywhere but the package root turned
/// every assertion about the shipped config into a no-op that still passed.
private func exampleText() throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // WeftConfigTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
    return try String(
        contentsOf: root.appendingPathComponent("examples/weft.toml"), encoding: .utf8
    )
}

/// A config written for the scroll layout still loads.
///
/// The parser is otherwise strict — an unknown key is an error with a line
/// number — but refusing to start over a setting weft itself retired would
/// take the user's desktop away to make a point. Every retired key comes back
/// as a warning naming its line, and the space tiles bsp.
@Test func aScrollConfigLoadsWithWarningsAndTilesBsp() throws {
    let cfg = try loadConfig("""
        [general]
        default-layout = "scroll"
        scroll-animation-ms = 220

        [[space]]
        label = "web"
        layout = "scroll"
        scroll = { preset-column-widths = [0.5, 1.0], center-focused-column = "on-overflow" }
        """)
    #expect(cfg.general.defaultLayout == .bsp)
    #expect(cfg.spaces == [SpaceDecl(label: "web", layout: .bsp)])
    #expect(cfg.warnings.count == 4)
    // Every warning names the line it is about, or it is not actionable.
    #expect(cfg.warnings.allSatisfy { $0.line > 0 })
    #expect(cfg.warnings.map(\.line) == cfg.warnings.map(\.line).sorted())
}

/// A clean config warns about nothing. The warning list is only useful if it
/// is normally empty.
@Test func aCurrentConfigProducesNoWarnings() throws {
    #expect(try loadConfig(try exampleText()).warnings.isEmpty)
}

/// `space layout scroll` still parses, so a stale keybind gets an explanation
/// from the daemon rather than a syntax error from the parser.
@Test func spaceLayoutScrollStillParses() throws {
    #expect(try Command.parse("space layout scroll") == .space(.layout("scroll")))
}

/// A keybind for a scroll command is dropped with a warning, not a load
/// failure — and only that bind. Every other bind in the table still works,
/// and a genuinely bad command is still an error.
@Test func aStaleScrollKeybindIsUnboundWithAWarning() throws {
    let cfg = try loadConfig("""
        [keys]
        "alt-h" = "focus west"
        "alt-n" = "scroll focus next-column"
        """)
    #expect(cfg.warnings.count == 1)
    #expect(cfg.warnings[0].line == 3)
    let binds = cfg.keymap.modes["default"] ?? [:]
    #expect(binds.count == 1)
    #expect(binds[try parseChord("alt-h")] == .send("focus west"))
    #expect(binds[try parseChord("alt-n")] == nil)

    #expect(throws: ConfigError.self) {
        try loadConfig("[keys]\n\"alt-n\" = \"scrol focus next-column\"\n")
    }
}

@Test func enhancedUIExemptionsParse() throws {
    let cfg = try loadConfig("[general]\nenhanced-ui-exempt = [\"com.example.reader\"]\n")
    #expect(cfg.general.enhancedUIExempt == ["com.example.reader"])
    // Absent means nobody is exempt: the toggle is on for every app.
    #expect(try loadConfig("[general]\ninner-gap = 8\n").general.enhancedUIExempt.isEmpty)
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\nenhanced-ui-exempt = \"com.example.reader\"\n")
    }
}

/// 0.9.11–0.9.14 chose a workspace model with these two keys. There is one
/// model now: a config that still carries them loads, with a warning on the
/// line, instead of failing.
@Test func retiredWorkspaceKeysWarnAndAreIgnored() throws {
    let cfg = try loadConfig("""
        [general]
        workspaces = "native"
        workspace-anchor = 2
        inner-gap = 8
        """)
    #expect(cfg.warnings.filter { $0.message.contains("no longer a setting") }.count == 2)
    #expect(cfg.warnings.allSatisfy { $0.line > 0 })
    #expect(cfg.general.innerGap == 8)
    // Even a value no build ever accepted: it is ignored, not validated.
    #expect(try loadConfig("[general]\nworkspaces = \"magic\"\n").warnings.count == 1)
}

/// `[[space]] display` meant something only for virtual workspaces. It is read,
/// ignored and warned about, never an error: a config valid in 0.9.21 loads.
@Test func aSpaceDisplayIsIgnoredWithAWarning() throws {
    let cfg = try loadConfig("""
        [[space]]
        label = "code"
        display = "secondary"

        [[space]]
        label = "term"
        """)
    #expect(cfg.spaces.map(\.display) == [nil, nil])
    #expect(cfg.warnings.count == 1)
    let two = try loadConfig("[[space]]\nlabel = \"a\"\ndisplay = 1\n\n[[space]]\nlabel = \"b\"\ndisplay = 2\n")
    #expect(two.warnings.count == 1, "one warning for every pinned space")
    #expect(two.warnings.first?.message.contains("'a', 'b'") == true)
    #expect(cfg.warnings.first?.message.contains("macOS decides") == true)
    #expect(try loadConfig("[[space]]\nlabel = \"x\"\ndisplay = 0\n").warnings.count == 1)
}

// MARK: - Several commands on one key

/// A list runs its commands in order, from one chord.
@Test func aListOfCommandsIsOneShortcut() throws {
    let validated = try loadConfig("""
        [keys]
        "alt-m" = ["space focus 3", "app toggle com.apple.mail"]
        "alt-shift-r" = ["balance", "mode resize"]

        [mode.resize]
        "escape" = "mode default"
        """)
    let binds = try #require(validated.keymap.modes["default"])
    #expect(binds[try parseChord("alt-m")] == .sequence([.send("space focus 3"), .send("app toggle com.apple.mail")]))
    #expect(binds[try parseChord("alt-shift-r")] == .sequence([.send("balance"), .mode("resize")]))
    #expect(binds[try parseChord("alt-m")]?.commands == ["space focus 3", "app toggle com.apple.mail"])
}

/// One command in a list is just that command.
@Test func aListOfOneIsAPlainShortcut() throws {
    let validated = try loadConfig("""
        [keys]
        "alt-m" = ["balance"]
        """)
    #expect(validated.keymap.modes["default"]?[try parseChord("alt-m")] == .send("balance"))
}

/// Every step is checked the way a single command is, with the line number.
@Test func aBadStepInAListFailsTheLoad() {
    #expect(throws: ConfigError.self) {
        try loadConfig("""
            [keys]
            "alt-m" = ["balance", "fly to the moon"]
            """)
    }
    #expect(throws: ConfigError.self) {
        try loadConfig("""
            [keys]
            "alt-m" = []
            """)
    }
}

/// weft's own workspace swipe is gone; macOS's swipe moves between desktops.
@Test func workspaceSwipeFingersIsIgnoredWithAWarning() throws {
    let cfg = try loadConfig("[general]\nworkspace-swipe-fingers = 3\n")
    #expect(cfg.warnings.count == 1)
    #expect(try loadConfig("[general]\nworkspace-swipe-fingers = true\n").warnings.count == 1)
}

/// A keybind for a removed command is dropped and named; the rest of the
/// keymap loads.
@Test func aKeybindForARemovedCommandIsDropped() throws {
    let cfg = try loadConfig("""
        [keys]
        "alt-shift-p" = "sticky"
        "alt-x" = "move space display next"
        "alt-h" = "focus west"
        """)
    #expect(cfg.warnings.count == 2)
    #expect(cfg.warnings.contains { $0.message.contains("All Desktops") })
    let binds = cfg.keymap.modes.values.flatMap(\.values).flatMap(\.commands)
    #expect(binds == ["focus west"])
}

@Test func stackSideIsAValidKeybind() throws {
    let cfg = try loadConfig("[keys]\n\"alt-s\" = \"stack side east\"\n")
    #expect(!cfg.keymap.modes.isEmpty)
}

@Test func placementStiffnessDefaultsToShuttlesSpringAndIsBounded() throws {
    #expect(try loadConfig("").general.placementStiffness == 26)
    #expect(try loadConfig("[general]\nplacement-stiffness = 40\n").general.placementStiffness == 40)
    #expect(throws: ConfigError.self) {
        try loadConfig("[general]\nplacement-stiffness = 500\n")
    }
}

@Test func refreshCanBeBoundToAKey() throws {
    let cfg = try loadConfig("[keys]\n\"alt-shift-0\" = \"refresh\"\n\"alt-shift-9\" = \"refresh reset\"\n")
    #expect(!cfg.keymap.modes.isEmpty)
    #expect(try Command.parse("refresh") == .refresh(reset: false))
    #expect(try Command.parse("refresh reset") == .refresh(reset: true))
    #expect(throws: (any Error).self) { try Command.parse("refresh everything") }
}

@Test func scratchpadsLoadWithTheirDefaults() throws {
    let cfg = try loadConfig("""
    [[scratchpad]]
    name = "term"
    title = "^scratch$"
    launch = "open -na Ghostty --args --title=scratch"
    width = 0.8

    [[scratchpad]]
    name = "notes"
    bundle-id = "com.apple.Notes"

    [keys]
    "alt-t" = "scratchpad term"
    """)
    #expect(cfg.scratchpads.map(\.name) == ["term", "notes"])
    #expect(cfg.scratchpads[0].width == 0.8 && cfg.scratchpads[0].height == ScratchpadDecl.defaultHeight)
    #expect(cfg.scratchpads[1].match.bundleID == "com.apple.Notes")
}

@Test func aScratchpadThatCannotWorkIsRefusedWithItsLine() {
    for bad in [
        "[[scratchpad]]\ntitle = \"x\"\n",
        "[[scratchpad]]\nname = \"a b\"\n",
        "[[scratchpad]]\nname = \"assign\"\n",
        "[[scratchpad]]\nname = \"a\"\nwidth = 3\n",
        "[[scratchpad]]\nname = \"a\"\napp = \"(\"\n",
        "[[scratchpad]]\nname = \"a\"\nsize = 1\n",
        "[[scratchpad]]\nname = \"a\"\nlaunch = \"open x\"\n",
        "[[scratchpad]]\nname = \"a\"\n[[scratchpad]]\nname = \"a\"\n",
    ] {
        #expect(throws: ConfigError.self, "\(bad)") { try loadConfig(bad) }
    }
}

@Test func draggingRearrangesUnlessTurnedOff() throws {
    #expect(try loadConfig("[general]\n").general.dragToRearrange)
    #expect(try !loadConfig("[general]\ndrag-to-rearrange = false\n").general.dragToRearrange)
}

@Test func aSingleWindowFillsTheScreenUnlessGivenAWidth() throws {
    #expect(try loadConfig("[general]\n").general.asTilingConfig().loneMaxWidth == 0)
    #expect(try loadConfig("[general]\nsingle-window-max-width = 2000\n").general.asTilingConfig().loneMaxWidth == 2000)
    #expect(throws: ConfigError.self) { try loadConfig("[general]\nsingle-window-max-width = 70\n") }
}
