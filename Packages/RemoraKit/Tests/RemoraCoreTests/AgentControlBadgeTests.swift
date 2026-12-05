import Foundation
import RemoraCore
import Testing

private let start = ContinuousClock.now
private func after(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }
private let first = UUID()
private let second = UUID()
private let claude = UUID()
private let pi = UUID()

private func session(_ control: SessionControl.State, _ owner: UUID? = claude, _ agent: String = "Claude", on id: UUID = first) -> AgentControlBadge.Session {
    AgentControlBadge.Session(id: id, control: control, owner: owner, agent: agent)
}

@Test func anAgentThatTakesControlIsNamedForFourSecondsAndTintsUntilControlEnds() {
    var badge = AgentControlBadge()
    badge.update([session(.idle, nil)], at: start)
    #expect(!badge.isTinted)
    badge.update([session(.active)], at: after(1))
    #expect(badge.isTinted)
    #expect(badge.announcedAgent == "Claude")
    #expect(badge.deadline == after(5))
    badge.advance(to: after(5))
    #expect(badge.announcedAgent == nil)
    #expect(badge.isTinted)
    badge.update([session(.idle, nil)], at: after(9))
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
    badge.update([session(.active), session(.idle, nil, on: second)], at: start)
    badge.advance(to: after(4))
    badge.update([session(.active, pi, "Pi"), session(.idle, nil, on: second)], at: after(5))
    #expect(badge.announcedAgent == "Pi")
    badge.update([session(.active, pi, "Pi"), session(.active, UUID(), "Codex", on: second)], at: after(6))
    #expect(badge.announcedAgent == "Codex")
    #expect(badge.deadline == after(10))
}

/// The idle state between an expired lease and the next grant can fall between two updates.
@Test func aNewGrantUnderTheSameNameIsNamedAgain() {
    var badge = AgentControlBadge()
    badge.update([session(.active)], at: start)
    badge.advance(to: after(4))
    badge.update([session(.active, UUID())], at: after(5))
    #expect(badge.announcedAgent == "Claude")
}

@Test func theNameGoesAwayWhenItsAgentLosesControlWhileAnotherKeepsTheTint() {
    var badge = AgentControlBadge()
    badge.update([session(.active, pi, "Pi", on: second)], at: start)
    badge.advance(to: after(4))
    badge.update([session(.active), session(.active, pi, "Pi", on: second)], at: after(5))
    #expect(badge.announcedAgent == "Claude")
    badge.update([session(.paused), session(.active, pi, "Pi", on: second)], at: after(6))
    #expect(badge.announcedAgent == nil)
    #expect(badge.isTinted)
}

@Test func theBadgeStaysTintedUntilTheLastAgentEnds() {
    var badge = AgentControlBadge()
    badge.update([session(.active), session(.active, pi, "Pi", on: second)], at: start)
    badge.update([session(.stopped, nil), session(.active, pi, "Pi", on: second)], at: after(1))
    #expect(badge.isTinted)
    badge.update([session(.active, pi, "Pi", on: second)], at: after(2))
    #expect(badge.isTinted)
    badge.update([], at: after(3))
    #expect(!badge.isTinted)
    #expect(badge.announcedAgent == nil)
}
