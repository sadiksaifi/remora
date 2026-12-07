import Foundation

/// Which window holds each open tab, the order of each window's tabs, and the tab each window shows.
/// A tab opens in the main window, which shows the connections list while it shows no tab.
/// Any other window shows one of its tabs for as long as it has one.
public struct TabWindows: Sendable {
    public struct Window: Hashable, Sendable {
        private let id = UUID()
        public init() {}
        /// The window that also holds the connections list.
        public static let main = Window()
    }

    /// Every open tab. A window's tabs keep their order here.
    private var tabs: [(id: UUID, window: Window)] = []
    /// The tab each window shows. A window that shows no tab has no entry.
    public private(set) var selections: [Window: UUID] = [:]

    public init() {}

    public func tabs(in window: Window) -> [UUID] {
        tabs.filter { $0.window == window }.map(\.id)
    }

    public func window(of tab: UUID) -> Window? {
        tabs.first { $0.id == tab }?.window
    }

    public func selection(in window: Window) -> UUID? {
        selections[window]
    }

    /// Adds a tab at the end of the main window without showing it.
    public mutating func open(_ tab: UUID) {
        guard window(of: tab) == nil else { return }
        tabs.append((tab, .main))
    }

    /// Shows the tab in its window, or the connections list in the main window for nil.
    public mutating func select(_ tab: UUID?) {
        guard let window = tab.map(window(of:)) ?? .main else { return }
        selections[window] = tab
    }

    /// Shows the window's next or previous tab, wrapping around. From the connections list it shows the first or last tab.
    public mutating func selectAdjacent(forward: Bool, in window: Window) {
        let tabs = tabs(in: window)
        guard !tabs.isEmpty else { return }
        let current = selections[window].flatMap(tabs.firstIndex)
        let index = current.map { ($0 + (forward ? 1 : -1) + tabs.count) % tabs.count } ?? (forward ? 0 : tabs.count - 1)
        selections[window] = tabs[index]
    }

    public mutating func close(_ tab: UUID) {
        giveWay(tab)
        tabs.removeAll { $0.id == tab }
    }

    /// Moves the tab to the window and shows it there. It takes the place at `index` among the window's other
    /// tabs, or the place after the last of them.
    public mutating func move(_ tab: UUID, to window: Window, at index: Int? = nil) {
        guard place(tab, in: window, at: index) else { return }
        selections[window] = tab
    }

    /// Returns the window's tabs to the end of the main window, which keeps what it shows.
    public mutating func merge(_ window: Window) {
        guard window != .main else { return }
        for tab in tabs(in: window) { _ = place(tab, in: .main, at: nil) }
    }

    private mutating func place(_ tab: UUID, in window: Window, at index: Int?) -> Bool {
        guard let from = tabs.firstIndex(where: { $0.id == tab }) else { return false }
        if tabs[from].window != window { giveWay(tab) }
        tabs.remove(at: from)
        let others = tabs.indices.filter { tabs[$0].window == window }
        let position = index.flatMap { others.indices.contains($0) ? others[$0] : nil } ?? others.last.map { $0 + 1 } ?? tabs.endIndex
        tabs.insert((tab, window), at: position)
        return true
    }

    /// A shown tab that leaves its window gives way to its right neighbor, then its left neighbor, then nothing.
    private mutating func giveWay(_ tab: UUID) {
        guard let window = window(of: tab), selections[window] == tab else { return }
        let tabs = tabs(in: window)
        guard let index = tabs.firstIndex(of: tab) else { return }
        selections[window] = tabs.indices.contains(index + 1) ? tabs[index + 1] : index > 0 ? tabs[index - 1] : nil
    }
}
