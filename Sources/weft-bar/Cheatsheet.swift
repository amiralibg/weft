import AppKit
import SwiftUI
import WeftBarConfig

// The keybinding cheatsheet (⌘K).
//
// Rewritten onto TomlDocument, which fixed the bug the old hand-rolled parser
// had: it scanned for `[keys]` and the literal string `[mode.resize]`, so a
// user who named their modal layer anything else — `[mode.window]`, say — had
// a cheatsheet that silently omitted every bind in it.

struct KeybindEntry: Identifiable {
    let id = UUID()
    let chord: String
    let command: String
    let mode: String
    let category: String
    let summary: String

    /// `alt-shift-h` → `⌥ ⇧ H`. Named keys keep their word (`TAB`, `ESCAPE`)
    /// because a glyph for them would be guessing at the user's keyboard.
    var caps: [String] {
        chord.split(separator: "-").map { token in
            switch token.lowercased() {
            case "alt", "opt": return "⌥"
            case "shift": return "⇧"
            case "cmd", "command": return "⌘"
            case "ctrl", "control": return "⌃"
            case "bracketleft": return "["
            case "bracketright": return "]"
            case "backslash": return "\\"
            case "grave": return "`"
            case "minus": return "−"
            case "equal": return "="
            case "comma": return ","
            case "period": return "."
            case "slash": return "/"
            case "semicolon": return ";"
            case "quote": return "'"
            case "space": return "␣"
            case "return": return "↩"
            case "tab": return "⇥"
            case "delete": return "⌫"
            case "escape": return "esc"
            case "left": return "←"
            case "right": return "→"
            case "up": return "↑"
            case "down": return "↓"
            default: return token.uppercased()
            }
        }
    }
}

@MainActor
final class CheatsheetModel: ObservableObject {
    @Published var entries: [KeybindEntry] = []
    @Published var query = ""

    var modes: [String] {
        var seen: [String] = []
        for e in entries where !seen.contains(e.mode) { seen.append(e.mode) }
        return seen
    }

    var filtered: [KeybindEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.chord.lowercased().contains(q)
                || $0.command.lowercased().contains(q)
                || $0.category.lowercased().contains(q)
                || $0.summary.lowercased().contains(q)
                || $0.caps.joined(separator: " ").lowercased().contains(q)
        }
    }

    func grouped(mode: String) -> [(category: String, entries: [KeybindEntry])] {
        let rows = filtered.filter { $0.mode == mode }
        var order: [String] = []
        var buckets: [String: [KeybindEntry]] = [:]
        for row in rows {
            if buckets[row.category] == nil { order.append(row.category) }
            buckets[row.category, default: []].append(row)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    func load() {
        guard let text = try? String(contentsOfFile: ConfigStore.configPath, encoding: .utf8) else {
            entries = []
            return
        }
        var out: [KeybindEntry] = []
        let document = TomlDocument(text)
        // The cheatsheet is its own window and may open before Settings ever
        // has, so it refreshes the vocabulary from the same file rather than
        // trusting that something else already did.
        WorkspaceVocabulary.refresh(from: document)
        for section in document.sections {
            guard let header = section.header else { continue }
            let mode: String
            if header == "[keys]" { mode = "Default" }
            else if header.hasPrefix("[mode.") { mode = String(header.dropFirst(6).dropLast()) }
            else { continue }

            for entry in section.entries {
                guard case .pair(let key, let value) = entry else { continue }
                let steps = TomlValue.steps(value)
                let command = steps.joined(separator: "; ")
                var (category, summary) = Self.describe(steps: steps)
                // `describe` speaks weft's own vocabulary — every command is
                // spelled `space …`. What the user calls it depends on the
                // mode, and this is the single place that translates.
                // Any bucket that describes: Layout and Stacks name the
                // workspace too ("Even out every split on this space"). Not
                // Run or Other, which show the user's own command as written.
                if category == "Spaces" { category = WorkspaceVocabulary.plural }
                if category != "Run" && category != "Other" {
                    summary = WorkspaceVocabulary.rephrase(summary)
                }
                out.append(KeybindEntry(
                    chord: TomlValue.unquote(key),
                    command: command,
                    mode: mode,
                    category: category,
                    summary: summary
                ))
            }
        }
        entries = out
    }

    /// Plain English for a command, and the bucket it belongs in. Falls back to
    /// the command verbatim rather than inventing a description — a wrong
    /// summary is worse than none for a shortcut you are about to press.
    static func describe(_ command: String) -> (String, String) {
        let words = command.split(separator: " ").map(String.init)
        func rest(_ n: Int) -> String { words.dropFirst(n).joined(separator: " ") }
        let direction: [String: String] = [
            "west": "left", "east": "right", "north": "up", "south": "down",
        ]

        switch words.first {
        case "focus" where words.count >= 3 && words[1] == "display":
            return ("Displays", "Focus the display \(direction[words[2]] ?? words[2])")
        case "focus" where words.count >= 2:
            return ("Focus", "Focus the window \(direction[words[1]] ?? words[1])")
        case "move" where words.count >= 3 && words[1] == "display":
            let follow = command.contains("--follow") ? ", and follow it" : ""
            return ("Displays", "Send the window to the display \(direction[words[2]] ?? words[2])\(follow)")
        case "move" where words.count >= 2:
            return ("Move", "Move the window \(direction[words[1]] ?? words[1])")
        case "swap" where words.count >= 2:
            return ("Move", "Trade places with the window \(direction[words[1]] ?? words[1])")
        case "space" where words.count >= 2 && words[1] == "focus":
            return ("Spaces", rest(2) == "recent" ? "Back to the last space" : "Go to space “\(rest(2))”")
        case "space" where words.count >= 2 && words[1] == "move-window":
            let stay = command.contains("--no-follow") || command.contains("no-follow")
            let target = rest(2)
                .replacingOccurrences(of: "--no-follow", with: "")
                .replacingOccurrences(of: "no-follow", with: "")
                .replacingOccurrences(of: "--follow", with: "")
                .trimmingCharacters(in: .whitespaces)
            return (
                "Spaces",
                "Send the window to space “\(target)”\(stay ? " and stay here" : " and go with it")"
            )
        case "space" where words.count >= 2 && words[1] == "layout":
            return ("Layout", "Switch this space to the \(rest(2)) layout")
        case "window":
            if command.contains("zoom-fullscreen") { return ("Layout", "Zoom the window to fill the screen") }
            if command.contains("split") { return ("Layout", "Flip the split under the window") }
            return ("Layout", command)
        case "exec":
            // The command itself, not a description of it. Every other row in
            // the cheatsheet explains a fixed verb; this one is whatever the
            // user wrote, and they wrote it because it is what they wanted to
            // read back.
            return ("Run", String(command.dropFirst("exec".count)).trimmingCharacters(in: .whitespaces))
        case "float":
            return ("Layout", "Float the window, or put it back in the tiling")
        case "split":
            return ("Layout", "Next window opens \(words.count > 1 ? words[1] : "split")")
        case "balance":
            return ("Layout", "Even out every split on this space")
        case "undo":
            return ("Layout", "Undo the last change to the layout")
        case "redo":
            return ("Layout", "Put back the change undo took away")
        case "stack":
            return ("Stacks", stackSummary(words))
        case "resize" where words.count >= 3:
            return ("Resize", "Grow or shrink \(direction[words[1]] ?? words[1]) by \(words[2])px")
        case "app" where words.count >= 3:
            // `com.mitchellh.ghostty` → `Ghostty`. The bundle id is right
            // there in the command column; repeating it in the summary just
            // pushed the readable half off the end of the row.
            let name = Self.appNames[words[2].lowercased()]
                ?? words[2].split(separator: ".").last.map(String.init) ?? words[2]
            return ("Apps", "Open \(name.prefix(1).uppercased() + name.dropFirst()), or hide it when it is in front")
        case "switcher" where words.count >= 2:
            return ("Focus", (words[1] == "prev" ? "Switch windows, backwards" : "Switch windows: hold and tap, let go to switch")
                + (words.last == "desktop" ? ", on this space only" : ""))
        case "scratchpad" where words.count == 3 && words[1] == "assign":
            return ("Apps", "Put the window in scratchpad “\(words[2])”, or take it out")
        case "scratchpad" where words.count >= 2:
            let which = words.last ?? ""
            let name = Self.appNames[which.lowercased()] ?? which.split(separator: ".").last.map(String.init) ?? which
            return ("Apps", "Bring \(name.prefix(1).uppercased() + name.dropFirst()) over anything, or put it away")
        case "mode" where words.count >= 2:
            return ("Modes", words[1] == "default" ? "Leave the current mode" : "Enter “\(words[1])” mode")
        default:
            return ("Other", command)
        }
    }

    /// Built-in apps whose bundle id does not end in their name.
    private static let appNames: [String: String] = [
        "com.apple.ical": "Calendar", "com.apple.mobilesms": "Messages",
        "com.apple.systempreferences": "System Settings", "com.apple.activitymonitor": "Activity Monitor",
    ]

    /// A shortcut that runs several commands: the first one's bucket, and each
    /// one said in turn — "Go to space “3”, then open Mail".
    static func describe(steps: [String]) -> (String, String) {
        guard let first = steps.first else { return ("Other", "") }
        let head = describe(first)
        guard steps.count > 1 else { return head }
        let rest = steps.dropFirst().map { step -> String in
            let said = describe(step).1
            return said.prefix(1).lowercased() + said.dropFirst()
        }
        return (head.0, ([head.1] + rest).joined(separator: ", then "))
    }

    private static func stackSummary(_ words: [String]) -> String {
        switch words.dropFirst().first {
        case "wrap", "toggle": return "Stack the windows here into one slot, or back out"
        case "next": return "Next window in the stack"
        case "prev": return "Previous window in the stack"
        case "unstack": return "Pull the window out of its stack"
        case "all": return "Every window on this space in one stack, or back out"
        case "side" where words.count > 2:
            let side = ActionWords.directions[words[2]] ?? words[2]
            return "Every window on the \(side) in one stack, or back out"
        case "move" where words.count > 2: return "Put this window in the stack to the \(words[2])"
        case "split" where words.count > 2: return "Pull the window to the \(words[2]) into this stack"
        default: return words.joined(separator: " ")
        }
    }
}

// MARK: - View

struct CheatsheetView: View {
    @ObservedObject var model: CheatsheetModel

    var body: some View {
        VStack(spacing: 0) {
            header

            if model.entries.isEmpty {
                empty(
                    "No keybindings in \(ConfigStore.configPath)",
                    "Add some under [keys] — or open Settings › Keybindings and record a chord."
                )
            } else if model.filtered.isEmpty {
                empty("Nothing matches “\(model.query)”", "Try a chord like ⌥H, or a word like “space”.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(model.modes, id: \.self) { mode in
                            let groups = model.grouped(mode: mode)
                            if !groups.isEmpty {
                                ModeSection(mode: mode, groups: groups)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 480)
        .background(CheatsheetBackdrop())
        .tint(.weft)
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "command")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.weft)
                Text("Keybindings")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Text("\(model.entries.count) bound")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("Filter — a chord, a command, or a \(WorkspaceVocabulary.noun) name", text: $model.query)
                    .textFieldStyle(.plain)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 16)
    }

    private func empty(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "keyboard")
                .font(.system(size: 30))
                .foregroundStyle(.quaternary)
            Text(title).font(.system(size: 13, weight: .medium))
            Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct CheatsheetBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct ModeSection: View {
    let mode: String
    let groups: [(category: String, entries: [KeybindEntry])]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(mode == "Default" ? "Always live" : "Mode: \(mode)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mode == "Default" ? Color.secondary : Color.weft)
                    .textCase(.uppercase)
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 1)
            }

            ForEach(groups, id: \.category) { group in
                VStack(alignment: .leading, spacing: 5) {
                    Text(group.category)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                    VStack(spacing: 1) {
                        ForEach(group.entries) { entry in
                            EntryRow(entry: entry)
                        }
                    }
                }
            }
        }
    }
}

private struct EntryRow: View {
    let entry: KeybindEntry
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 3) {
                ForEach(Array(entry.caps.enumerated()), id: \.offset) { _, cap in
                    KeyCap(text: cap)
                }
            }
            .frame(width: 168, alignment: .leading)

            Text(entry.summary)
                .font(.system(size: 12.5))
                .lineLimit(1)

            Spacer(minLength: 12)

            // The raw command, for the moment the summary is not enough — a
            // cheatsheet that hides what a bind actually runs sends people to
            // the config file to find out.
            Text(entry.command)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(hovering ? .secondary : .tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.05 : 0))
        )
        .onHover { hovering = $0 }
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: text.count > 1 ? .default : .monospaced))
            .frame(minWidth: 21, minHeight: 20)
            .padding(.horizontal, text.count > 1 ? 6 : 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10))
            )
    }
}

// MARK: - Window

@MainActor
final class CheatsheetWindowController: NSWindowController {
    static let shared = CheatsheetWindowController()

    private let model = CheatsheetModel()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Weft Keybindings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false
        // A window AppKit keeps alive between showings stays filed under the
        // space it was first ordered into, so reopening it from another space
        // either yanks the user back to the old one or shows nothing at all.
        // `moveToActiveSpace` brings it to whichever space is in front now.
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.setFrameAutosaveName("WeftCheatsheet")
        super.init(window: window)

        window.contentView = NSHostingView(rootView: CheatsheetView(model: model))
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        model.load()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
