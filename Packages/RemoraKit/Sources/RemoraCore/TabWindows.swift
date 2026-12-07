import Foundation

/// Where each open tab is: in the main window's tab strip, or in a window of its own.
/// The main window shows one of its tabs, or the connections list while it shows none.
public struct TabWindows: Sendable {
    /// The main window's tabs in the order of its strip.
    public private(set) var tabs: [UUID] = []
    /// The tabs that each have a window of their own.
    public private(set) var detached: Set<UUID> = []
    /// The tab the main window shows, or nil while it shows the connections list.
    public private(set) var selection: UUID?

    public init() {}

    /// Adds a tab at the end of the main window without showing it.
    public mutating func open(_ tab: UUID) {
        guard !tabs.contains(tab), !detached.contains(tab) else { return }
        tabs.append(tab)
    }

    /// Shows one of the main window's tabs, or the connections list for nil.
    public mutating func select(_ tab: UUID?) {
        guard tab.map(tabs.contains) ?? true else { return }
        selection = tab
    }

    /// Shows the main window's next or previous tab, wrapping around. From the connections list it shows the first or last tab.
    public mutating func selectAdjacent(forward: Bool) {
        guard !tabs.isEmpty else { return }
        let current = selection.flatMap(tabs.firstIndex)
        let index = current.map { ($0 + (forward ? 1 : -1) + tabs.count) % tabs.count } ?? (forward ? 0 : tabs.count - 1)
        selection = tabs[index]
    }

    public mutating func close(_ tab: UUID) {
        giveWay(tab)
        tabs.removeAll { $0 == tab }
        detached.remove(tab)
    }

    /// Moves one of the main window's tabs to a window of its own.
    public mutating func detach(_ tab: UUID) {
        guard tabs.contains(tab) else { return }
        giveWay(tab)
        tabs.removeAll { $0 == tab }
        detached.insert(tab)
    }

    /// Puts the tab in the main window and shows it there. It takes the place at `index` among the window's
    /// other tabs, or the place after the last of them. A tab with a window of its own returns from it, and one
    /// of the main window's tabs changes place.
    public mutating func attach(_ tab: UUID, at index: Int? = nil) {
        guard tabs.contains(tab) || detached.contains(tab) else { return }
        tabs.removeAll { $0 == tab }
        detached.remove(tab)
        tabs.insert(tab, at: index.map { min(max($0, 0), tabs.count) } ?? tabs.count)
        selection = tab
    }

    /// A shown tab that leaves the main window gives way to its right neighbor, then its left neighbor, then
    /// the connections list.
    private mutating func giveWay(_ tab: UUID) {
        guard selection == tab, let index = tabs.firstIndex(of: tab) else { return }
        selection = tabs.indices.contains(index + 1) ? tabs[index + 1] : index > 0 ? tabs[index - 1] : nil
    }
}
