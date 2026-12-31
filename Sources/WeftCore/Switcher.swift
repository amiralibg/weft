// WeftCore/Switcher.swift — the window switcher's decisions: what order the
// windows are in, which one is selected, and how the cards fit (DESIGN.md §37).

/// The windows in the order they last had focus, newest first.
public struct FocusHistory: Sendable, Equatable {
    private var recent: [WindowID] = []
    private static let limit = 200

    public init() {}

    public mutating func note(_ wid: WindowID) {
        if recent.first == wid { return }
        recent.removeAll { $0 == wid }
        recent.insert(wid, at: 0)
        if recent.count > Self.limit { recent.removeLast() }
    }

    /// `wids` with the ones that have had focus first, newest first, and the
    /// rest after them as given.
    public func sorted(_ wids: [WindowID]) -> [WindowID] {
        let present = Set(wids)
        let seen = recent.filter(present.contains)
        let known = Set(seen)
        return seen + wids.filter { !known.contains($0) }
    }
}

public enum SwitcherScope: String, Sendable, Equatable {
    case all
    /// Only the desktop in use.
    case desktop
}

/// One window as the switcher shows it.
public struct SwitcherEntry: Sendable, Equatable, Identifiable {
    public enum Place: Sendable, Equatable {
        case open
        /// In the Dock.
        case minimized
        /// Its app is hidden.
        case hidden
    }

    public var id: WindowID
    public var pid: Int32
    public var app: String
    public var title: String
    /// The label of the desktop it is on.
    public var desktop: String
    public var place: Place
    /// Width over height, for the card's picture before it arrives.
    public var aspect: Double

    public init(
        id: WindowID, pid: Int32, app: String, title: String, desktop: String, place: Place = .open, aspect: Double = 1.6
    ) {
        self.id = id
        self.pid = pid
        self.app = app
        self.title = title
        self.desktop = desktop
        self.place = place
        self.aspect = aspect
    }
}

/// The list and what is selected in it.
public struct SwitcherModel: Sendable, Equatable {
    public private(set) var entries: [SwitcherEntry]
    public private(set) var shown: [SwitcherEntry]
    public private(set) var index = 0
    public private(set) var query = ""

    public var selected: SwitcherEntry? { shown.indices.contains(index) ? shown[index] : nil }

    /// `current` is the window with focus. The first step leaves it: forward
    /// selects the window used before it, back the one used longest ago. With
    /// focus on nothing listed — an empty desktop — forward selects the most
    /// recent.
    public init(entries: [SwitcherEntry], current: WindowID?, step: Int = 1) {
        self.entries = entries
        shown = entries
        guard !entries.isEmpty else { return }
        let onCurrent = entries.first?.id == current
        switch step {
        case 0: index = 0
        case ..<0: index = entries.count - 1
        default: index = onCurrent ? min(1, entries.count - 1) : 0
        }
    }

    public mutating func step(_ by: Int) {
        guard !shown.isEmpty else { return }
        index = ((index + by) % shown.count + shown.count) % shown.count
    }

    /// An arrow key in a grid of `columns`. Sideways runs on through the rows;
    /// up and down stop at the edges, and down onto a short last row takes its
    /// last card.
    public mutating func move(dx: Int, dy: Int, columns: Int) {
        guard !shown.isEmpty, columns > 0 else { return }
        if dx != 0 { return step(dx) }
        let row = index / columns, last = (shown.count - 1) / columns
        let target = row + dy
        guard target >= 0, target <= last else { return }
        index = min(target * columns + index % columns, shown.count - 1)
    }

    public mutating func select(_ id: WindowID) {
        if let i = shown.firstIndex(where: { $0.id == id }) { index = i }
    }

    /// Keep the windows every word of `text` is found in — app, title or
    /// desktop — with the first selected.
    public mutating func search(_ text: String) {
        query = text
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        shown = words.isEmpty ? entries : entries.filter { e in
            let hay = "\(e.app) \(e.title) \(e.desktop)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        index = 0
    }
}

/// How many cards go in a row, and how wide each is.
public struct SwitcherGrid: Sendable, Equatable {
    public var columns: Int
    public var rows: Int
    public var cardWidth: Double

    public static let spacing = 12.0
    /// The two lines of text under the picture.
    public static let caption = 44.0
    static let widths = [248.0, 216, 188, 164]

    public static func pictureHeight(_ cardWidth: Double) -> Double { (cardWidth * 0.625).rounded() }
    public static func cardHeight(_ cardWidth: Double) -> Double { pictureHeight(cardWidth) + caption }

    public init(columns: Int, rows: Int, cardWidth: Double) {
        self.columns = columns
        self.rows = rows
        self.cardWidth = cardWidth
    }

    /// The widest cards that all fit in `width` × `height`; past the smallest,
    /// the grid scrolls. Rows are kept even: five windows are 3 + 2.
    public static func fit(count: Int, width: Double, height: Double) -> SwitcherGrid {
        let n = max(count, 1)
        var best = SwitcherGrid(columns: 1, rows: n, cardWidth: widths.last!)
        for w in widths {
            let room = max(1, Int((width + spacing) / (w + spacing)))
            // One row while it is not a long strip, then as square as looks
            // right on a wide screen.
            var columns = min(room, n)
            if n > 5 {
                let even = Int((Double(n) * 1.9).squareRoot().rounded(.up))
                columns = min(room, max(even, 3), n)
                while columns < min(room, n), Double((n + columns - 1) / columns) * (cardHeight(w) + spacing) - spacing > height {
                    columns += 1
                }
            }
            let rows = (n + columns - 1) / columns
            best = SwitcherGrid(columns: columns, rows: rows, cardWidth: w)
            if Double(rows) * (cardHeight(w) + spacing) - spacing <= height { return best }
        }
        return best
    }
}

/// What the keys do to an open switcher.
public enum SwitcherInput: Sendable, Equatable {
    /// The key went down with its modifiers held: `step` is 1, or -1 for back.
    case begin(step: Int, scope: SwitcherScope)
    case step(Int)
    case move(dx: Int, dy: Int)
    case commit
    case cancel
}
