import Foundation
import RemoraCore
import Testing

private let start = ContinuousClock.now
private func after(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }
private let first = UUID()
private let second = UUID()

private func session(_ control: SessionControl.State, _ agent: String = "Claude", on id: UUID = first) -> AgentControlBadge.Session {
    AgentControlBadge.Session(id: id, control: control, agent: agent)
}

@Test func anAgentThatTakesControlIsNamedForFourSecondsAndTintsUntilControlEnds() {
    var badge = AgentControlBadge()
    badge.update([session(.idle)], at: start)
    #expect(!badge.isTinted)
    badge.update([session(.active)], at: after(1))
    #expect(badge.isTinted)
    #expect(badge.announcedAgent == "Claude")
    #expect(badge.deadline == after(5))
    badge.advance(to: after(5))
    #expect(badge.announcedAgent == nil)
    #expect(badge.isTinted)
    badge.update([session(.idle)], at: after(9))
    #expect(!badge.isTinted)
}

@Test func aPersonInControlLeavesTheBadgePlainAndResumeTintsItWithoutTheName() {
    var badge = AgentControlBadge()
    badge.update([session(.active)], at: start)
    badge.update([session(.paused)], at: after(1))
    #expect(!badge.isTinted)
    #expect(badge.announcedAgent == nil)
    badge.update([session(.active)], at: after(2))
    #expect(badge.isTinted)
    #expect(badge.announcedAgent == nil)
}

@Test func aSecondAgentIsNamedAgainOnTheSameSessionOrAnother() {
    var badge = AgentControlBadge()
    badge.update([session(.active), session(.idle, on: second)], at: start)
    badge.advance(to: after(4))
    badge.update([session(.active, "Pi"), session(.idle, on: second)], at: after(5))
    #expect(badge.announcedAgent == "Pi")
    badge.update([session(.active, "Pi"), session(.active, "Codex", on: second)], at: after(6))
    #expect(badge.announcedAgent == "Codex")
    #expect(badge.deadline == after(10))
}

@Test func theBadgeStaysTintedUntilTheLastAgentEnds() {
    var badge = AgentControlBadge()
    badge.update([session(.active), session(.active, on: second)], at: start)
    badge.update([session(.stopped), session(.active, on: second)], at: after(1))
    #expect(badge.isTinted)
    #expect(badge.announcedAgent == "Claude")
    badge.update([session(.active, on: second)], at: after(2))
    #expect(badge.isTinted)
    badge.update([], at: after(3))
    #expect(!badge.isTinted)
    #expect(badge.announcedAgent == nil)
}
