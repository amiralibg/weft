import AppKit
import SwiftUI
import WeftCore

/// What the switcher shows. The panel's controller writes it; the view reads.
@MainActor
final class SwitcherState: ObservableObject {
    @Published var model = SwitcherModel(entries: [], current: nil)
    @Published var grid = SwitcherGrid(columns: 1, rows: 1, cardWidth: 248)
    @Published var pictures: [WindowID: CGImage] = [:]
    /// Typing narrows the list and the panel stays until a choice; otherwise
    /// it is up for as long as its key is held.
    @Published var searching = false
    @Published var loading = false
    /// The height the grid may take before it scrolls.
    @Published var maxGridHeight: CGFloat = 700
    var icons: [Int32: NSImage] = [:]
    /// Where the pointer was when the panel came up. A card that opens under a
    /// pointer nobody moved is not being pointed at, and lit up it reads as a
    /// second selection.
    var pointerAtOpen: CGPoint?
    var pointerMoved: Bool { pointerAtOpen.map { $0 != NSEvent.mouseLocation } ?? false }

    var onPick: (WindowID) -> Void = { _ in }
    var onSearch: (String) -> Void = { _ in }

    func icon(_ pid: Int32) -> NSImage? {
        if let known = icons[pid] { return known }
        let icon = NSRunningApplication(processIdentifier: pid)?.icon
        icons[pid] = icon
        return icon
    }
}

struct SwitcherView: View {
    @ObservedObject var state: SwitcherState
    @FocusState private var fieldFocused: Bool

    static let padding: CGFloat = 18
    static let fieldHeight: CGFloat = 46
    static let emptyHeight: CGFloat = 120

    static func size(for state: SwitcherState) -> CGSize {
        let g = state.grid
        let width = CGFloat(Double(g.columns) * (g.cardWidth + SwitcherGrid.spacing) - SwitcherGrid.spacing)
        let height = CGFloat(Double(g.rows) * (SwitcherGrid.cardHeight(g.cardWidth) + SwitcherGrid.spacing) - SwitcherGrid.spacing)
        let grid = state.model.entries.isEmpty ? emptyHeight : min(height, state.maxGridHeight)
        return CGSize(
            width: max(width, state.searching ? 560 : 200) + padding * 2,
            height: grid + padding * 2 + (state.searching ? fieldHeight : 0)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.searching { field }
            if state.model.shown.isEmpty {
                Text(state.loading ? "" : state.model.query.isEmpty ? "No windows open" : "No window matches “\(state.model.query)”")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                cards
            }
        }
        .padding(Self.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The blur alone takes the brightness of what is behind it: in dark
        // mode over a white window, white text on light grey.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.8))
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(
                "Search windows", text: Binding(get: { state.model.query }, set: { state.onSearch($0) })
            )
            .textFieldStyle(.plain)
            .font(.system(size: 18))
            .focused($fieldFocused)
        }
        .padding(.horizontal, 6)
        .frame(height: Self.fieldHeight - 14)
        .padding(.bottom, 14)
        .onAppear { fieldFocused = true }
        .onChange(of: state.searching) { _, on in fieldFocused = on }
    }

    private var cards: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical, showsIndicators: false) {
                // Rows by hand, not a lazy grid: a last row shorter than the
                // others sits in the middle, and there are never enough cards
                // for laziness to pay.
                VStack(spacing: SwitcherGrid.spacing) {
                    ForEach(rows, id: \.first?.id) { row in cardRow(row) }
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: state.model.selected?.id) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    // Views of their own, for Swift 6.2: nested in `cards` they are more than
    // its type checker will work out.
    private func cardRow(_ row: [SwitcherEntry]) -> some View {
        HStack(spacing: SwitcherGrid.spacing) {
            ForEach(row) { entry in card(entry) }
        }
    }

    private func card(_ entry: SwitcherEntry) -> some View {
        SwitcherCard(
            entry: entry, picture: state.pictures[entry.id], icon: state.icon(entry.pid),
            width: state.grid.cardWidth, isSelected: entry.id == state.model.selected?.id,
            pointerMoved: { state.pointerMoved }
        )
        .id(entry.id)
        .onTapGesture { state.onPick(entry.id) }
    }

    private var rows: [[SwitcherEntry]] {
        let shown = state.model.shown, n = max(state.grid.columns, 1)
        return stride(from: 0, to: shown.count, by: n).map { Array(shown[$0..<min($0 + n, shown.count)]) }
    }
}

struct SwitcherCard: View {
    let entry: SwitcherEntry
    let picture: CGImage?
    let icon: NSImage?
    let width: Double
    let isSelected: Bool
    let pointerMoved: () -> Bool
    // Spelled out: WeftCore has a `State` of its own.
    @SwiftUI.State private var hovering = false

    private var title: String { entry.title.isEmpty ? entry.app : entry.title }
    private var place: String {
        switch entry.place {
        case .open: entry.desktop
        case .minimized: "in the Dock"
        case .hidden: "hidden"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let picture {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                        .transition(.opacity)
                } else if let icon {
                    // Also what a window looks like without Screen Recording.
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 52, height: 52)
                }
            }
            .padding(10)
            .frame(width: width, height: SwitcherGrid.pictureHeight(width))

            HStack(spacing: 7) {
                if let icon {
                    Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        if !entry.title.isEmpty, entry.title != entry.app {
                            Text(entry.app).layoutPriority(1)
                            if !place.isEmpty { Text("·") }
                        }
                        Text(place)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: SwitcherGrid.caption, alignment: .top)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2.5 : 0)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 && pointerMoved() }
        .animation(.easeOut(duration: 0.12), value: picture == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(entry.app), \(place)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
