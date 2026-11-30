import Foundation
import Testing

@testable import RemoraControl

@Test func requestsRejectUnknownOrMalformedFields() throws {
    let decoder = JSONDecoder()
    let request = try decoder.decode(ControlRequest.self, from: Data(#"{"command":"session.list","arguments":{"connection":"x"}}"#.utf8))
    #expect(request.arguments == ["connection": .string("x")])
    for invalid in [
        #"{"command":"session.list","extra":true}"#, #"{"command":""}"#, #"{"command":"session.list","arguments":[]}"#,
        #"{"command":"session.list","session":"x"}"#, #"{"command":"key","agent":"codex"}"#,
    ] {
        #expect(throws: (any Error).self) { try decoder.decode(ControlRequest.self, from: Data(invalid.utf8)) }
    }
}

@Test func failureTakesTheKindsSuggestionThenTheCodes() {
    #expect(ControlFailure(.sessionNotReady, "Not ready.").suggestion == ControlFailure.suggestions["SESSION_NOT_READY"])
    #expect(
        ControlFailure(.sessionNotReady, kind: "not_connected", "Not connected.").suggestion == ControlFailure.suggestions["SESSION_NOT_READY/not_connected"])
    #expect(ControlFailure(.sessionNotReady, kind: "unlisted", "Not ready.").suggestion == ControlFailure.suggestions["SESSION_NOT_READY"])
    #expect(ControlFailure(.sessionNotReady, "Not ready.", suggestion: "Reconnect.").suggestion == "Reconnect.")
    // Every code an agent can act on names a next step. An interrupted command has none.
    #expect(ControlFailure.Code.allCases.filter { ControlFailure($0, "").suggestion.isEmpty } == [.cancelled])
}

@Test func failuresTravelWithKindAndDisposition() throws {
    let failure = ControlFailure(.policyDenied, kind: "taken_over", "Taken over.", details: .object(["client": .string("codex")]), disposition: .notDelivered)
    let response = ControlResponse.failure(failure)
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
    #expect(object["ok"] as? Bool == false)
    #expect(object["result"] == nil)
    #expect(try JSONDecoder().decode(ControlResponse.self, from: JSONEncoder().encode(response)) == response)
    #expect(failure.adding(["since": .string("now")]).details == .object(["client": .string("codex"), "since": .string("now")]))
    #expect(failure.with(.deliveryUncertain).disposition == .deliveryUncertain)
}

@Test func passwordLineEndingIsRemovedExactlyOnce() throws {
    #expect(try PasswordInput.decode(Data(" secret \r\n".utf8)) == " secret ")
    #expect(try PasswordInput.decode(Data("a\n\n".utf8)) == "a\n")
    #expect(throws: ControlFailure.self) { try PasswordInput.decode(Data([0])) }
    #expect(throws: ControlFailure.self) { try PasswordInput.decode(Data([255])) }
}

/// A regular file never reports its end to `FileHandle.readabilityHandler`, so stdin from `< file` or a here-string once hung.
@Test func standardInputReadsAPipeAndARegularFileToTheirEnd() async throws {
    let pipe = Pipe()
    pipe.fileHandleForWriting.write(Data("[]".utf8))
    try pipe.fileHandleForWriting.close()
    #expect(try await StandardInput.read(pipe.fileHandleForReading.fileDescriptor, until: .now + .seconds(60)) == Data("[]".utf8))

    for contents in [Data("[]\n".utf8), Data(), Data(count: 1_048_575)] {
        #expect(try await readToEnd(file(contents)) == contents)
    }
    await #expect(throws: ControlFailure(.invalidArgs, "Stdin exceeds the request size limit.")) {
        try await readToEnd(file(Data(count: 1_048_576)))
    }
}

@Test func standardInputThatNeverEndsFailsAtTheDeadline() async throws {
    let pipe = Pipe()
    let writer = pipe.fileHandleForWriting
    // Closing the writer ends a read that ignores the deadline, so this test fails instead of hanging.
    let watchdog = Task {
        try await Task.sleep(for: .seconds(10))
        try writer.close()
    }
    defer {
        watchdog.cancel()
        try? writer.close()
    }
    let start = ContinuousClock.now
    let failure = await #expect(throws: ControlFailure.self) {
        try await StandardInput.read(pipe.fileHandleForReading.fileDescriptor, until: start + .milliseconds(200))
    }
    #expect(failure?.code == .timeout)
    // The upper bound only catches a read that ignores the deadline; CI runs these tests on few cores.
    let elapsed = start.duration(to: .now)
    #expect(elapsed >= .milliseconds(200) && elapsed < .seconds(10))
}

/// Ready data does not let a read outlive its deadline.
@Test func standardInputPastItsDeadlineReadsNothing() async throws {
    let handle = try file(Data("[]".utf8))
    defer { try? handle.close() }
    let failure = await #expect(throws: ControlFailure.self) { try await StandardInput.read(handle.fileDescriptor, until: .now) }
    #expect(failure?.code == .timeout)
}

/// A program that starts the CLI can hand it a nonblocking pipe, whose read fails with EAGAIN until data arrives.
@Test func nonblockingStandardInputWaitsForData() async throws {
    let pipe = Pipe()
    let input = pipe.fileHandleForReading.fileDescriptor
    #expect(fcntl(input, F_SETFL, fcntl(input, F_GETFL) | O_NONBLOCK) == 0)
    pipe.fileHandleForWriting.write(Data("a".utf8))
    let read = Task { try await StandardInput.read(input, until: .now + .seconds(60)) }
    try await waitUntilDrained(input)
    pipe.fileHandleForWriting.write(Data("b".utf8))
    try pipe.fileHandleForWriting.close()
    #expect(try await read.value == Data("ab".utf8))
}

/// A cancelled read stops reading, so data written after it reaches the next read.
@Test func cancelledStandardInputReadLeavesLaterDataForTheNextRead() async throws {
    let pipe = Pipe()
    let input = pipe.fileHandleForReading.fileDescriptor
    pipe.fileHandleForWriting.write(Data("a".utf8))
    let read = Task { try await StandardInput.read(input, until: .now + .seconds(60)) }
    try await waitUntilDrained(input)
    read.cancel()
    let failure = await #expect(throws: ControlFailure.self) { try await read.value }
    #expect(failure?.code == .cancelled)
    pipe.fileHandleForWriting.write(Data("next".utf8))
    try pipe.fileHandleForWriting.close()
    #expect(try await StandardInput.read(input, until: .now + .seconds(60)) == Data("next".utf8))
}

/// Waits until a reader has taken every byte in the pipe, which shows that the read has started.
private func waitUntilDrained(_ descriptor: Int32) async throws {
    let limit = ContinuousClock.now + .seconds(10)
    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    while poll(&event, 1, 0) > 0, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(1)) }
}

private func readToEnd(_ handle: FileHandle) async throws -> Data {
    defer { try? handle.close() }
    return try await StandardInput.read(handle.fileDescriptor, until: .now + .seconds(60))
}

private func file(_ contents: Data) throws -> FileHandle {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try contents.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try FileHandle(forReadingFrom: url)
}
