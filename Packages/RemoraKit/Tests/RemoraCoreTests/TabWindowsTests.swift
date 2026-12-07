import Foundation
import RemoraCore
import Testing

private let a = UUID()
private let b = UUID()
private let c = UUID()
private let main = TabWindows.Window.main

private func opened(_ tabs: UUID...) -> TabWindows {
    var windows = TabWindows()
    for tab in tabs { windows.open(tab) }
    return windows
}

@Test func newTabsOpenInTheMainWindowAndItShowsOnlyATabThatIsSelected() {
    var windows = opened(a, b)
    #expect(windows.tabs(in: main) == [a, b])
    #expect(windows.selection(in: main) == nil)
    windows.select(b)
    #expect(windows.selection(in: main) == b)
    windows.select(nil)
    #expect(windows.selection(in: main) == nil)
}

@Test func aClosedShownTabGivesWayToItsRightNeighborThenItsLeftThenTheConnectionsList() {
    var windows = opened(a, b, c)
    windows.select(b)
    windows.close(b)
    #expect(windows.selection(in: main) == c)
    windows.close(c)
    #expect(windows.selection(in: main) == a)
    windows.close(a)
    #expect(windows.selection(in: main) == nil)
    #expect(windows.tabs(in: main).isEmpty)
}

@Test func closingATabThatIsNotShownKeepsTheShownTab() {
    var windows = opened(a, b)
    windows.select(a)
    windows.close(b)
    #expect(windows.selection(in: main) == a)
}

@Test func aTabMovedToAnotherWindowShowsThereAndItsOldWindowShowsItsNeighbor() {
    var windows = opened(a, b, c)
    windows.select(a)
    let other = TabWindows.Window()
    windows.move(a, to: other)
    #expect(windows.tabs(in: main) == [b, c])
    #expect(windows.selection(in: main) == b)
    #expect(windows.tabs(in: other) == [a])
    #expect(windows.selection(in: other) == a)
    #expect(windows.window(of: a) == other)
}

@Test func movingATabThatIsNotShownKeepsWhatItsOldWindowShows() {
    var windows = opened(a, b)
    windows.select(a)
    windows.move(b, to: TabWindows.Window())
    #expect(windows.selection(in: main) == a)
}

@Test func aMovedTabTakesTheGivenPlaceAmongTheOtherTabsOfItsWindow() {
    var windows = opened(a, b, c)
    windows.move(a, to: main, at: 2)
    #expect(windows.tabs(in: main) == [b, c, a])
    windows.move(a, to: main, at: 1)
    #expect(windows.tabs(in: main) == [b, a, c])
    let other = TabWindows.Window()
    windows.move(c, to: other)
    windows.move(b, to: other, at: 0)
    #expect(windows.tabs(in: other) == [b, c])
    windows.move(a, to: other, at: 9)
    #expect(windows.tabs(in: other) == [b, c, a])
    #expect(windows.tabs(in: main).isEmpty)
}

@Test func aWindowWhoseLastTabLeavesShowsNothing() {
    var windows = opened(a, b)
    let other = TabWindows.Window()
    windows.move(a, to: other)
    windows.move(a, to: main)
    #expect(windows.selection(in: other) == nil)
    #expect(windows.tabs(in: other).isEmpty)
    windows.move(b, to: other)
    windows.close(b)
    #expect(windows.selection(in: other) == nil)
}

@Test func mergingAWindowReturnsItsTabsToTheEndOfTheMainWindowWhichKeepsWhatItShows() {
    var windows = opened(a, b, c)
    let other = TabWindows.Window()
    windows.move(a, to: other)
    windows.move(b, to: other)
    windows.select(nil)
    windows.merge(other)
    #expect(windows.tabs(in: main) == [c, a, b])
    #expect(windows.selection(in: main) == nil)
    #expect(windows.tabs(in: other).isEmpty)
    #expect(windows.selection(in: other) == nil)
}

@Test func theNextAndPreviousTabStayInTheirWindowAndWrapAround() {
    var windows = opened(a, b, c)
    let other = TabWindows.Window()
    windows.move(c, to: other)
    windows.select(b)
    windows.selectAdjacent(forward: true, in: main)
    #expect(windows.selection(in: main) == a)
    windows.selectAdjacent(forward: false, in: main)
    #expect(windows.selection(in: main) == b)
    windows.select(nil)
    windows.selectAdjacent(forward: false, in: main)
    #expect(windows.selection(in: main) == b)
    #expect(windows.selection(in: other) == c)
}
