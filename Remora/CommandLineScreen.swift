import AppKit
import RemoraControl
import RemoraCore

extension CommandLineController {
    /// Screenshots without --output. The folder keeps the newest 32, as many as the receipts that map their coordinates.
    static let screenshotFolder = AppIdentity.current.supportDirectory.appending(path: "Screenshots", directoryHint: .isDirectory)
    static let retainedScreenshots = 32

    func recordingInfo(_ session: SessionViewController) -> ControlValue {
        let capture = session.capture
        let state: String
        var failure: ControlValue = .null
        switch capture.recordingState {
        case .idle: state = "idle"
        case .recording: state = "recording"
        case .finishing: state = "finishing"
        case .failed(let error):
            state = "failed"
            failure = .string(error.localizedDescription)
        }
        let saved = try? capture.lastRecordingResult?.get()
        return .object([
            "state": .string(state), "path": (capture.recordingURL ?? saved).map { .string($0.path) } ?? .null,
            "elapsed_ms": capture.recordingState.elapsed().map { .number(($0 * 1000).rounded()) } ?? .null, "error": failure,
        ])
    }

    func handleScreen(_ request: ControlRequest) async throws -> ControlValue {
        let deadline = ProcessInfo.processInfo.systemUptime + (request.timeout ?? 10)
        do {
            switch request.command {
            case "screenshot":
                try request.validateArguments(["connection", "output", "region", "max_size"])
                let session = try resolveSession(request)
                try requireConnected(session)
                return try await screenshot(
                    session, output: request.string("output"), region: request.string("region"), maxSize: request.string("max_size"), deadline: deadline)
            case "recording.start":
                try request.validateArguments(["connection", "output"])
                let session = try resolveSession(request)
                try requireConnected(session)
                if session.capture.recordingState.isWriting {
                    throw ControlFailure(.actionFailed, kind: "recording_busy", "A recording is already active or finishing.", disposition: .notDelivered)
                }
                let output = try request.string("output").map { URL(fileURLWithPath: $0) }
                session.addFrameDemand()
                defer { session.removeFrameDemand() }
                try await waitForSettledFrame(session, id: session.attemptID, until: deadline)
                try requireDisplayReady(session)
                try session.capture.startRecording(connectionName: session.connection.name, output: output)
                return .object(["recording": recordingInfo(session)])
            case "recording.status":
                try request.validateArguments(["connection"])
                return .object(["recording": recordingInfo(try resolveSession(request))])
            case "recording.stop":
                try request.validateArguments(["connection"])
                let session = try resolveSession(request)
                if case .failure(let failure) = await session.stopRecording() { throw failure }
                return .object(["recording": recordingInfo(session)])
            default:
                throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
            }
        } catch let failure as CaptureFailure {
            throw Self.failure(failure)
        }
    }

    static func failure(_ failure: CaptureFailure) -> ControlFailure {
        switch failure {
        case .busy: ControlFailure(.actionFailed, kind: "recording_busy", failure.localizedDescription)
        case .noFrame: ControlFailure(.sessionNotReady, kind: "no_frame", failure.localizedDescription)
        case .destinationExists:
            ControlFailure(.invalidArgs, kind: "destination_exists", failure.localizedDescription, suggestion: "Choose a path that does not exist yet.")
        case .file: ControlFailure(.internal, kind: "io_failed", failure.localizedDescription)
        default: ControlFailure(.actionFailed, kind: "capture_failed", failure.localizedDescription)
        }
    }

    /// Waits for the recording that is running or finishing to finish its file.
    func waitForRecording(_ session: SessionViewController, deadline: TimeInterval) async throws -> ControlValue {
        guard session.capture.recordingState.isWriting else {
            throw ControlFailure(.actionFailed, kind: "no_recording", "Nothing is recording or finishing in this session.")
        }
        // Only the recording that is writing now counts. One that starts after it finishes is another recording.
        let current = session.capture.recordingURL
        try await waitFor(session, id: session.attemptID, until: deadline, disconnected: true) {
            !session.capture.recordingState.isWriting || session.capture.recordingURL != current
        }
        if let next = session.capture.recordingURL, next != current {
            // The next recording already started, so the state now describes it. Only a saved file proves the followed one finished.
            guard let current, session.capture.lastSavedURL == current else {
                throw ControlFailure(.actionFailed, kind: "capture_failed", "The recording did not finish saving.")
            }
            return .object([
                "recording": .object(["state": .string("idle"), "path": .string(current.path), "elapsed_ms": .null, "error": .null])
            ])
        }
        if case .failure(let failure) = session.capture.lastRecordingResult { throw Self.failure(failure) }
        return .object(["recording": recordingInfo(session)])
    }

    /// Captures the selected display and records a receipt that maps its pixels back to the remote desktop.
    /// With `after`, it waits for a frame newer than that revision and falls back to the current frame at the deadline.
    func screenshot(
        _ session: SessionViewController, output: String?, region: String?, maxSize: String?, deadline: TimeInterval, after: Int? = nil,
        geometry pinned: Int? = nil
    ) async throws -> ControlValue {
        let id = session.attemptID
        let region = try region.map { text -> ScreenshotRegion in
            let values = try Self.integers(text, separator: ",", count: 4)
            guard values[0] >= 0, values[1] >= 0, values[2] > 0, values[3] > 0 else {
                throw ControlFailure(.invalidArgs, "--region takes x,y,w,h with x and y from 0 and positive w and h.")
            }
            return ScreenshotRegion(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        let maxSize = try maxSize.map(Self.maxSize)
        session.addFrameDemand()
        defer { session.removeFrameDemand() }
        var newFrame = true
        do {
            try await waitForSettledFrame(session, id: id, until: deadline, after: after)
        } catch let failure as ControlFailure where failure.code == .timeout && after != nil && hasFrame(session) {
            newFrame = false
        }
        if let size = session.frameSize {
            do { _ = try ScreenshotGeometry(desktop: size, region: region, maxSize: maxSize) } catch {
                throw ControlFailure(.invalidArgs, error.localizedDescription)
            }
        }
        let baseline = session.captureFrameBaseline
        // An after-action capture keeps the geometry of its input. A take over or display switch since then changes it.
        let geometryRevision = pinned ?? session.inputGeometryRevision
        try requireDisplayReady(session)
        let displays = session.inputBackend?.displays
        let (png, geometry, revision) = try await session.capture.screenshot(region: region, maxSize: maxSize)
        try requireSameAttempt(session, id)
        func requireUnchanged() throws {
            guard session.inputGeometryRevision == geometryRevision, geometry.desktop == session.desktopSize,
                session.inputBackend?.displays == displays, displayIsReady(session)
            else {
                throw ControlFailure(.staleScreenshot, kind: "display_changed", "The display changed during capture. Take another screenshot.")
            }
        }
        try requireUnchanged()
        try Task.checkCancellation()
        let receipt = ScreenshotReceipt(session: id, geometry: geometry, frame: revision - baseline, geometryRevision: geometryRevision)
        let destination: URL
        if let output {
            destination = URL(fileURLWithPath: output)
        } else {
            try FileManager.default.createDirectory(at: Self.screenshotFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            destination = Self.screenshotFolder.appending(path: "\(receipt.id.uuidString).png")
        }
        let path = try await session.capture.saveScreenshot(png, connectionName: session.connection.name, output: destination).path
        if output == nil { pruneScreenshots() }
        do { try requireUnchanged() } catch {
            // A rejected capture leaves no file, so a retry with the same --output works.
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
        session.observedForAgent()
        screenshotReceipts.append(receipt)
        if screenshotReceipts.count > Self.retainedScreenshots { screenshotReceipts.removeFirst(screenshotReceipts.count - Self.retainedScreenshots) }
        let selected = session.inputBackend?.displays.selectedID
        return .object([
            "image_id": .string(receipt.id.uuidString), "path": .string(path),
            "width": .number(Double(geometry.encoded.width)), "height": .number(Double(geometry.encoded.height)),
            "region": .object([
                "x": .number(Double(geometry.region.x)), "y": .number(Double(geometry.region.y)),
                "width": .number(Double(geometry.region.width)), "height": .number(Double(geometry.region.height)),
            ]),
            "scale": .number(Double(geometry.encoded.width) / Double(geometry.region.width)),
            "display_id": .number(Double(selected ?? 0)),
            "frame": .string("\(id.uuidString):\(receipt.frame)"), "new_frame": .bool(newFrame),
        ])
    }

    /// Keeps the newest screenshots in the private folder. Files of other ages stay, and a failed removal is retried next time.
    private func pruneScreenshots() {
        let keys: Set<URLResourceKey> = [.creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: Self.screenshotFolder, includingPropertiesForKeys: Array(keys)) else { return }
        let sorted = files.filter { $0.pathExtension == "png" }.sorted {
            let first = (try? $0.resourceValues(forKeys: keys).creationDate) ?? .distantPast
            let second = (try? $1.resourceValues(forKeys: keys).creationDate) ?? .distantPast
            return first > second
        }
        for file in sorted.dropFirst(Self.retainedScreenshots) { try? FileManager.default.removeItem(at: file) }
    }

    static func maxSize(_ text: String) throws -> DesktopSize {
        let values = try integers(text.lowercased(), separator: "x", count: 2)
        guard values.allSatisfy({ $0 > 0 }) else { throw ControlFailure(.invalidArgs, "--max-size takes positive WxH dimensions.") }
        return DesktopSize(width: values[0], height: values[1])
    }

    private static func integers(_ text: String, separator: Character, count: Int) throws -> [Int] {
        let components = text.split(separator: separator, omittingEmptySubsequences: false)
        let values = components.compactMap { Int($0) }
        guard values.count == count, components.count == count else { throw ControlFailure(.invalidArgs, "Invalid pixel geometry '\(text)'.") }
        return values
    }
}
