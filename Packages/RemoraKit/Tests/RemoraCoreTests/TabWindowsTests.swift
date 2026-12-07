import Foundation
import RemoraCore
import Testing

private let a = UUID()
private let b = UUID()
private let c = UUID()

private func opened(_ tabs: UUID...) -> TabWindows {
    var windows = TabWindows()
    for tab in tabs { windows.open(tab) }
    return windows
}

@Test func newTabsOpenInTheMainWindowAndItShowsOnlyATabThatIsSelected() {
    var windows = opened(a, b)
    #expect(windows.tabs == [a, b])
    #expect(windows.selection == nil)
    windows.select(b)
    #expect(windows.selection == b)
    windows.select(nil)
    #expect(windows.selection == nil)
}

@Test func aClosedShownTabGivesWayToItsRightNeighborThenItsLeftThenTheConnectionsList() {
    var windows = opened(a, b, c)
    windows.select(b)
    windows.close(b)
    #expect(windows.selection == c)
    windows.close(c)
    #expect(windows.selection == a)
    windows.close(a)
    #expect(windows.selection == nil)
    #expect(windows.tabs.isEmpty)
}

@Test func closingATabThatIsNotShownKeepsTheShownTab() {
    var windows = opened(a, b)
    windows.select(a)
    windows.close(b)
    #expect(windows.selection == a)
}

@Test func aDetachedShownTabLeavesTheStripAndGivesWayToItsNeighbor() {
    var windows = opened(a, b, c)
    windows.select(a)
    windows.detach(a)
    #expect(windows.tabs == [b, c])
    #expect(windows.detached == [a])
    #expect(windows.selection == b)
}

@Test func detachingATabThatIsNotShownKeepsWhatTheMainWindowShows() {
    var windows = opened(a, b)
    windows.select(a)
    windows.detach(b)
    #expect(windows.selection == a)
    windows.select(nil)
    windows.detach(a)
    #expect(windows.selection == nil)
    #expect(windows.tabs.isEmpty)
}

@Test func theMainWindowDoesNotShowADetachedTab() {
    var windows = opened(a, b)
    windows.detach(a)
    windows.select(a)
    #expect(windows.selection == nil)
    windows.selectAdjacent(forward: true)
    #expect(windows.selection == b)
    windows.selectAdjacent(forward: true)
    #expect(windows.selection == b)
}

@Test func anAttachedTabReturnsToTheEndOfTheStripAndShows() {
    var windows = opened(a, b, c)
    windows.select(c)
    windows.detach(a)
    windows.attach(a)
    #expect(windows.tabs == [b, c, a])
    #expect(windows.detached.isEmpty)
    #expect(windows.selection == a)
}

@Test func anAttachedTabTakesTheGivenPlaceAmongTheOtherTabs() {
    var windows = opened(a, b, c)
    windows.attach(a, at: 2)
    #expect(windows.tabs == [b, c, a])
    windows.attach(a, at: 1)
    #expect(windows.tabs == [b, a, c])
    windows.detach(c)
    windows.attach(c, at: 0)
    #expect(windows.tabs == [c, b, a])
    windows.attach(c, at: 9)
    #expect(windows.tabs == [b, a, c])
}

@Test func aClosedDetachedTabIsGoneAndTheMainWindowKeepsWhatItShows() {
    var windows = opened(a, b)
    windows.select(b)
    windows.detach(a)
    windows.close(a)
    #expect(windows.detached.isEmpty)
    #expect(windows.tabs == [b])
    #expect(windows.selection == b)
    windows.attach(a)
    #expect(windows.tabs == [b])
}

@Test func theNextAndPreviousTabWrapAround() {
    var windows = opened(a, b, c)
    windows.select(c)
    windows.selectAdjacent(forward: true)
    #expect(windows.selection == a)
    windows.selectAdjacent(forward: false)
    #expect(windows.selection == c)
    windows.select(nil)
    windows.selectAdjacent(forward: false)
    #expect(windows.selection == c)
}
