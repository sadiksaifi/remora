import Foundation
import Testing

@testable import RemoraCore

private let start = Date(timeIntervalSinceReferenceDate: 1_000)

private func held(_ client: String = "codex") throws -> (SessionControl, SessionControl.Owner) {
    var control = SessionControl()
    let owner = try control.grant(client: client, now: start)
    return (control, owner)
}

@Test func grantGivesOneHolderAndClosesHumanInput() throws {
    var (control, owner) = try held()
    #expect(control.state == .active)
    #expect(!control.allowsHumanInput)
    #expect(control.owner == owner)
    #expect(owner.client == "codex")
    #expect(owner.expiresAt == start.addingTimeInterval(600))
    #expect(control.lastChange == .init(event: .started, source: .cli, at: start))
    #expect(throws: SessionControl.Refusal.held) { try control.grant(client: "claude", now: start) }
    try control.checkInput(owner.id)
    #expect(throws: SessionControl.Refusal.unknown) { try control.checkInput(UUID()) }
}

@Test func releaseFreesTheSessionAndEndsTheControlID() throws {
    var (control, owner) = try held()
    let drains = control.beginHandover(.release, frame: 3, now: start)
    #expect(drains)
    #expect(control.owner == nil)
    #expect(!control.allowsHumanInput)
    control.completeHandover()
    #expect(control.state == .idle)
    #expect(control.allowsHumanInput)
    #expect(control.lastChange?.event == .released)
    #expect(throws: SessionControl.Refusal.ended(.released)) { try control.checkInput(owner.id) }
    let next = try control.grant(client: "claude", now: start)
    try control.checkInput(next.id)
}

@Test func takeOverKeepsTheHolderAndResumeReturnsControlAfterANewObservation() throws {
    var (control, owner) = try held()
    let drains = control.beginHandover(.takeOver, frame: 10, now: start)
    #expect(drains)
    #expect(throws: SessionControl.Refusal.userActive) { try control.checkInput(owner.id) }
    control.completeHandover()
    #expect(control.state == .paused)
    #expect(control.owner == owner)
    #expect(control.allowsHumanInput)
    #expect(throws: SessionControl.Refusal.userActive) { try control.grant(client: "claude", now: start) }
    control.record(.click)
    control.record(.key)
    control.record(.scroll)
    control.observed()  // A screenshot during the pause cannot satisfy Resume.
    let summary = control.resume(frame: 11, now: start.addingTimeInterval(300))
    #expect(summary?.counts == .init(clicks: 1, keys: 1, scrolls: 1))
    #expect(summary?.screenChanged == true)
    #expect(control.state == .active)
    #expect(control.lastChange == .init(event: .resumed, source: .app, at: start.addingTimeInterval(300)))
    #expect(throws: SessionControl.Refusal.observationRequired) { try control.checkInput(owner.id) }
    control.observed()
    try control.checkInput(owner.id)
    #expect(control.owner?.expiresAt == start.addingTimeInterval(600))
}

@Test func resumeAfterTheLeaseRanOutFreesTheSession() throws {
    var (control, owner) = try held()
    control.beginHandover(.takeOver, frame: 1, now: start)
    control.completeHandover()
    _ = control.resume(frame: 1, now: start.addingTimeInterval(600))
    #expect(control.state == .idle)
    #expect(control.owner == nil)
    #expect(throws: SessionControl.Refusal.ended(.expired)) { try control.checkInput(owner.id) }
}

@Test func stopEndsTheHolderAndResumeFreesTheSession() throws {
    var (control, owner) = try held()
    let drains = control.beginHandover(.stop, frame: 3, now: start)
    #expect(drains)
    control.completeHandover()
    #expect(control.state == .stopped)
    #expect(control.owner == nil)
    #expect(control.lastChange?.event == .stopped)
    #expect(throws: SessionControl.Refusal.ended(.stopped)) { try control.checkInput(owner.id) }
    #expect(throws: SessionControl.Refusal.agentStopped) { try control.grant(client: "claude", now: start) }
    control.record(.click)
    #expect(control.resume(frame: 4, now: start)?.counts.clicks == 1)
    #expect(control.state == .idle)
    #expect(control.allowsHumanInput)
    _ = try control.grant(client: "claude", now: start)
}

@Test func releaseDuringTakeOverLeavesThePersonsHold() throws {
    var (control, owner) = try held()
    control.beginHandover(.takeOver, frame: 1, now: start)
    control.completeHandover()
    let drains = control.beginHandover(.release, frame: 2, now: start)
    #expect(!drains)
    #expect(control.state == .paused)
    #expect(control.owner == nil)
    #expect(throws: SessionControl.Refusal.ended(.released)) { try control.checkInput(owner.id) }
    #expect(control.canResume)
    _ = control.resume(frame: 2, now: start)
    #expect(control.state == .idle)
}

@Test func controlExpiresTenMinutesAfterTheLastRenewal() throws {
    var (control, owner) = try held()
    #expect(!control.isExpired(at: start.addingTimeInterval(599)))
    control.renew(owner.id, now: start.addingTimeInterval(300))
    #expect(!control.isExpired(at: start.addingTimeInterval(899)))
    #expect(control.isExpired(at: start.addingTimeInterval(900)))
    let drains = control.beginHandover(.expire, frame: 1, now: start.addingTimeInterval(900))
    #expect(drains)
    control.completeHandover()
    #expect(control.state == .idle)
    #expect(control.lastChange == .init(event: .expired, source: .app, at: start.addingTimeInterval(900)))
    #expect(throws: SessionControl.Refusal.ended(.expired)) { try control.checkInput(owner.id) }
}

@Test func controlExpiresDuringATakeOverUnlessRenewedAndResumeThenFreesTheSession() throws {
    var (control, owner) = try held()
    control.beginHandover(.takeOver, frame: 1, now: start)
    control.completeHandover()
    control.renew(owner.id, now: start.addingTimeInterval(300))
    #expect(!control.isExpired(at: start.addingTimeInterval(899)))
    #expect(control.isExpired(at: start.addingTimeInterval(900)))
    let drains = control.beginHandover(.expire, frame: 1, now: start.addingTimeInterval(900))
    #expect(!drains)
    #expect(control.state == .paused)
    #expect(throws: SessionControl.Refusal.ended(.expired)) { try control.checkInput(owner.id) }
    _ = control.resume(frame: 1, now: start.addingTimeInterval(1_000))
    #expect(control.state == .idle)
}

@Test func endingASessionEndsTheHolderAndKeepsThePersonsHold() throws {
    var (paused, pausedOwner) = try held()
    paused.beginHandover(.takeOver, frame: 2, now: start)
    paused.ended(now: start)
    #expect(paused.state == .paused)
    #expect(!paused.isTransferring)
    #expect(paused.owner == nil)
    #expect(paused.lastChange?.event == .disconnected)
    #expect(throws: SessionControl.Refusal.ended(.disconnected)) { try paused.checkInput(pausedOwner.id) }
    var (stopped, _) = try held()
    stopped.beginHandover(.stop, frame: 2, now: start)
    stopped.ended(now: start)
    #expect(stopped.state == .stopped)
    #expect(stopped.lastChange?.event == .stopped)
    var (active, _) = try held()
    active.ended(now: start)
    #expect(active.state == .idle)
    #expect(!active.needsFrames)
    _ = try active.grant(client: "claude", now: start)
}

@Test func onlyHumanInputDuringAHoldIsCounted() throws {
    var control = SessionControl()
    control.record(.key)
    _ = try control.grant(client: "codex", now: start)
    control.record(.click)
    control.beginHandover(.takeOver, frame: 8, now: start)
    control.completeHandover()
    #expect(control.resume(frame: 8, now: start)?.counts == .init())
    #expect(control.resume(frame: 8, now: start) == nil)
}

@Test func resumeTreatsAReplacedFrameCounterAsChanged() throws {
    var (control, _) = try held()
    control.beginHandover(.takeOver, frame: 1, now: start)
    control.completeHandover()
    control.invalidateObservation()
    // A new session attempt can reach the same frame number with different pixels.
    #expect(control.resume(frame: 1, now: start)?.screenChanged == true)
}

@Test func stopAllSkipsFreeTabsAndStopsTakenOverOnes() throws {
    var free = SessionControl()
    let stoppedFree = free.beginHandover(.stop, frame: 0, now: start)
    #expect(!stoppedFree)
    var (paused, _) = try held()
    paused.beginHandover(.takeOver, frame: 4, now: start)
    paused.completeHandover()
    paused.record(.key)
    let stoppedPaused = paused.beginHandover(.stop, frame: 5, now: start)
    #expect(stoppedPaused)
    paused.completeHandover()
    #expect(paused.state == .stopped)
    let stoppedAgain = paused.beginHandover(.stop, frame: 6, now: start)
    #expect(!stoppedAgain)
    #expect(paused.resume(frame: 6, now: start)?.counts.keys == 1)
}

@Test func changesWaitForTakeOverCleanupButNotForAnObservation() throws {
    var (control, owner) = try held()
    control.beginHandover(.takeOver, frame: 1, now: start)
    #expect(control.state == .active)
    #expect(throws: SessionControl.Refusal.userActive) { try control.checkChange(owner.id) }
    control.completeHandover()
    #expect(throws: SessionControl.Refusal.userActive) { try control.checkChange(owner.id) }
    _ = control.resume(frame: 2, now: start)
    try control.checkChange(owner.id)
    #expect(throws: SessionControl.Refusal.observationRequired) { try control.checkInput(owner.id) }
}
