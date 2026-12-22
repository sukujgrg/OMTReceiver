import AVFoundation
import Combine
import Network
import XCTest
@testable import OMTReceiver

@MainActor
final class ReceiverSessionTests: XCTestCase {
    private var subscriptions: Set<AnyCancellable> = []

    func testCuttingToSourceAlreadyOnAirLeavesPlaybackAndConnectionsUntouched() async throws {
        let lanes = expectation(description: "Initial video and audio lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { lanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        XCTAssertEqual(session.program, .connecting(source))
        await fulfillment(of: [lanes], timeout: 5)
        // Simulate first video frame admission reaching the display renderer.
        session.playback.onVideoPresented?(VideoPlaybackInfo(width: 1920, height: 1080, fps: 30,
                                                             decodeMilliseconds: 1.0, framesDecoded: 1, framesDropped: 0))
        XCTAssertEqual(session.program, .onAir(source))
        let playback = session.playback
        let connections = server.acceptedConnectionCount
        for _ in 0..<20 {
            session.cut(to: source)
            await Task.yield()
        }
        XCTAssertTrue(session.playback === playback)
        XCTAssertEqual(server.acceptedConnectionCount, connections)
        XCTAssertEqual(session.program, .onAir(source))
        XCTAssertEqual(session.presentation, .cleanFeed)
    }

    func testExplicitPresentationTransitionsAndInvariants() async throws {
        let lanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { lanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")

        // Invariant: .offAir can never enter .cleanFeed.
        XCTAssertEqual(session.program, .offAir)
        XCTAssertEqual(session.presentation, .panel)
        session.closePanel()
        XCTAssertEqual(session.presentation, .panel)

        // Modal transitions from .panel.
        session.openManualEntry()
        XCTAssertEqual(session.presentation, .manualEntry)
        session.closeManualEntry()
        XCTAssertEqual(session.presentation, .panel)
        session.openInformation()
        XCTAssertEqual(session.presentation, .information)

        // External cut (e.g. Companion) while a modal/panel is open enters .cleanFeed atomically.
        session.cut(to: source)
        XCTAssertEqual(session.program, .connecting(source))
        XCTAssertEqual(session.presentation, .cleanFeed)
        await fulfillment(of: [lanes], timeout: 5)
        session.playback.onVideoPresented?(VideoPlaybackInfo(width: 1920, height: 1080, fps: 30,
                                                             decodeMilliseconds: 1.0, framesDecoded: 1, framesDropped: 0))
        XCTAssertEqual(session.program, .onAir(source))

        // Opening the panel then re-cutting the same on-air source dismisses to .cleanFeed without reconnecting.
        let playback = session.playback
        let connections = server.acceptedConnectionCount
        session.openPanel()
        XCTAssertEqual(session.presentation, .panel)
        session.cut(to: source)
        XCTAssertEqual(session.presentation, .cleanFeed)
        XCTAssertTrue(session.playback === playback)
        XCTAssertEqual(server.acceptedConnectionCount, connections)

        // Changing fieldOrder while in .panel keeps the panel open.
        session.openPanel()
        session.fieldOrder = .bottomFirst
        XCTAssertEqual(session.presentation, .panel)

        // cutToBlack from .panel (and again while already .black with panel open) enters .cleanFeed.
        session.cutToBlack()
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(session.presentation, .cleanFeed)
        session.openPanel()
        XCTAssertEqual(session.presentation, .panel)
        session.cutToBlack()
        XCTAssertEqual(session.presentation, .cleanFeed)

        // disconnect always returns to .offAir + .panel.
        session.disconnect()
        XCTAssertEqual(session.program, .offAir)
        XCTAssertEqual(session.presentation, .panel)
    }

    func testCutClearsProgramTallyOnSourceABeforeSettingTallyOnSourceB() async throws {
        let log = OrderedMetadataLog()
        let tallyAOn = expectation(description: "Source A received Program==true")
        let tallyAOff = expectation(description: "Source A received Program==false")
        let tallyBOn = expectation(description: "Source B received Program==true")
        let serverA = try await makeServer(onMetadata: { xml in
            log.record(source: "A", xml: xml)
            if xml == OMTCommands.tally(program: true) { tallyAOn.fulfill() }
            if xml == OMTCommands.tally(program: false) { tallyAOff.fulfill() }
        })
        let serverB = try await makeServer(onMetadata: { xml in
            log.record(source: "B", xml: xml)
            if xml == OMTCommands.tally(program: true) { tallyBOn.fulfill() }
        })
        defer { serverA.stop(); serverB.stop() }

        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let sourceA = try OMTSource.manual(address: "127.0.0.1:\(serverA.port)")
        let sourceB = try OMTSource.manual(address: "127.0.0.1:\(serverB.port)")

        session.cut(to: sourceA)
        await fulfillment(of: [tallyAOn], timeout: 5)

        session.cut(to: sourceB)
        await fulfillment(of: [tallyAOff, tallyBOn], timeout: 5)

        let events = log.entries
        let offIndex = try XCTUnwrap(events.firstIndex(where: { $0.source == "A" && $0.xml == OMTCommands.tally(program: false) }))
        let onIndex = try XCTUnwrap(events.firstIndex(where: { $0.source == "B" && $0.xml == OMTCommands.tally(program: true) }))
        XCTAssertLessThan(offIndex, onIndex, "Source A program tally must clear before Source B program tally lights.")
    }

    func testRapidSourceSwitchCannotBeOverwrittenByLatePreviousActivation() async throws {
        let first = expectation(description: "First source activation")
        let second = expectation(description: "Replacement source activation")
        let released = expectation(description: "Old source late activation released")
        let audio = ControlledReceiverAudioSession(requested: { count in
            if count == 1 { first.fulfill() }
            if count == 2 { second.fulfill() }
        }, firstReleased: { released.fulfill() })
        let oldServer = try await makeServer()
        let newLanes = expectation(description: "Replacement server accepted lanes")
        let newServer = try await makeServer(accepted: { count in if count == 2 { newLanes.fulfill() } })
        defer { oldServer.stop(); newServer.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let oldSource = try OMTSource.manual(address: "127.0.0.1:\(oldServer.port)")
        let newSource = try OMTSource.manual(address: "127.0.0.1:\(newServer.port)")
        session.cut(to: oldSource)
        await fulfillment(of: [first], timeout: 3)
        session.cut(to: newSource)
        await fulfillment(of: [second], timeout: 3)
        let leases = await audio.requestedIDs
        let old = try XCTUnwrap(leases.first), replacement = try XCTUnwrap(leases.last)
        await audio.complete(replacement)
        await fulfillment(of: [newLanes], timeout: 5)
        let playback = session.playback
        await audio.complete(old)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertEqual(session.program, .connecting(newSource))
        XCTAssertTrue(session.playback === playback)
        XCTAssertEqual(oldServer.acceptedConnectionCount, 0)
        XCTAssertGreaterThan(newServer.acceptedConnectionCount, 0)
        let active = await audio.activeIDs
        XCTAssertEqual(active, [replacement])
    }

    func testSourceLossHoldsBlackKeepsIdleTimerDisabledAndRetriesSameSource() async throws {
        var idleTimerValues: [Bool] = []
        let resources = ReceiverApplicationResources(idleTimerHandler: { idleTimerValues.append($0) })
        let initialLanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { initialLanes.fulfill() } })
        defer { server.stop() }

        let session = ReceiverSession(applicationResources: resources)
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.playback.onVideoPresented?(VideoPlaybackInfo(width: 1920, height: 1080, fps: 30,
                                                             decodeMilliseconds: 1.0, framesDecoded: 1, framesDropped: 0))
        XCTAssertEqual(session.program, .onAir(source))
        XCTAssertEqual(idleTimerValues.last, true)

        let holding = nextProgram(matching: { if case .holding = $0 { return true }; return false }, session: session)
        let retryAccepted = expectation(description: "Retry connected to same source")
        server.onNextAccept = { retryAccepted.fulfill() }
        server.dropAllClients()
        await fulfillment(of: [holding], timeout: 5)

        XCTAssertEqual(session.program.source, source)
        XCTAssertNotNil(session.program.holdMessage)
        XCTAssertEqual(idleTimerValues.last, true, "Idle timer must stay disabled while holding on blank black.")
        await fulfillment(of: [retryAccepted], timeout: 5)
        XCTAssertEqual(idleTimerValues.last, true)

        session.disconnect()
        XCTAssertEqual(session.program, .offAir)
        XCTAssertEqual(idleTimerValues.last, false, "Idle timer must be re-enabled when off air.")
    }

    func testCutToBlackClearsTallyKeepsIdleTimerDisabledAndTransitionsCleanly() async throws {
        var idleTimerValues: [Bool] = []
        let tallyOn = expectation(description: "Program tally set on")
        let tallyOff = expectation(description: "Program tally cleared on cut to black")
        let resumedLanes = expectation(description: "Re-cutting from black opens new lanes")
        let tallyOnGate = OneShotGate()
        let tallyOffGate = OneShotGate()
        let server = try await makeServer(accepted: { count in
            if count == 4 { resumedLanes.fulfill() }
        }, onMetadata: { xml in
            if xml == OMTCommands.tally(program: true), tallyOnGate.enter() { tallyOn.fulfill() }
            if xml == OMTCommands.tally(program: false), tallyOffGate.enter() { tallyOff.fulfill() }
        })
        defer { server.stop() }

        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { idleTimerValues.append($0) }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [tallyOn], timeout: 5)
        session.playback.onVideoPresented?(VideoPlaybackInfo(width: 1920, height: 1080, fps: 30,
                                                             decodeMilliseconds: 1.0, framesDecoded: 1, framesDropped: 0))
        XCTAssertEqual(session.program, .onAir(source))
        XCTAssertEqual(idleTimerValues.last, true)

        session.cutToBlack()
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(idleTimerValues.last, true, "Idle timer must remain disabled while parked on clean black.")
        await fulfillment(of: [tallyOff], timeout: 5)

        // Background/foreground while sourceless .black is a clean no-op.
        session.suspend()
        session.resume()
        XCTAssertEqual(session.program, .black)

        // Cutting back to a source transitions cleanly from .black.
        session.cut(to: source)
        XCTAssertEqual(session.program, .connecting(source))
        await fulfillment(of: [resumedLanes], timeout: 5)

        session.cutToBlack()
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(idleTimerValues.last, true)

        // Disconnect from .black transitions to .offAir and re-enables sleep.
        session.disconnect()
        XCTAssertEqual(session.program, .offAir)
        XCTAssertEqual(idleTimerValues.last, false)
    }

    func testCutToBlackWhileHoldingCancelsRetry() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { initialLanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)

        let holding = nextProgram(matching: { if case .holding = $0 { return true }; return false }, session: session)
        server.dropAllClients()
        await fulfillment(of: [holding], timeout: 5)

        let acceptsBeforeBlack = server.acceptedConnectionCount
        session.cutToBlack()
        XCTAssertEqual(session.program, .black)
        // Wait past the 1 s backoff deadline: the cancelled retry must not reconnect.
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(server.acceptedConnectionCount, acceptsBeforeBlack)
    }

    func testCutToBlackWhileActivationIsPendingCannotReviveTransport() async throws {
        let requested = expectation(description: "Pending activation")
        let released = expectation(description: "Cancelled lease cleaned up after native completion")
        let audio = ControlledReceiverAudioSession(requested: { _ in requested.fulfill() }, firstReleased: { released.fulfill() })
        let server = try await makeServer()
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        session.cut(to: try OMTSource.manual(address: "127.0.0.1:\(server.port)"))
        await fulfillment(of: [requested], timeout: 3)
        let requestedIDs = await audio.requestedIDs
        let lease = try XCTUnwrap(requestedIDs.first)
        session.cutToBlack()
        await audio.complete(lease)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(server.acceptedConnectionCount, 0)
        let active = await audio.activeIDs
        XCTAssertTrue(active.isEmpty)
    }

    func testCutToBlackFromSuspendedIgnoresLaterResumeAndInterruptionEnded() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { initialLanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        session.cut(to: try OMTSource.manual(address: "127.0.0.1:\(server.port)"))
        await fulfillment(of: [initialLanes], timeout: 5)
        let acceptsBeforeSuspend = server.acceptedConnectionCount
        session.audioInterruptionBegan()
        session.suspend()
        session.cutToBlack()
        XCTAssertEqual(session.program, .black)
        session.audioInterruptionEnded(shouldResume: true)
        session.audioServicesReset()
        session.resume()
        XCTAssertEqual(session.program, .black)
        XCTAssertEqual(server.acceptedConnectionCount, acceptsBeforeSuspend)
    }

    func testCuttingSameSourceWhileHoldingRetiresRetrySocketAndConnectsImmediately() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let retryLanes = expectation(description: "Backoff retry accepted")
        let immediateCutLanes = expectation(description: "Immediate cut accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { retryLanes.fulfill() }
            if count == 6 { immediateCutLanes.fulfill() }
        })
        defer { server.stop() }

        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)

        let holding = nextProgram(matching: { if case .holding = $0 { return true }; return false }, session: session)
        server.dropAllClients()
        await fulfillment(of: [holding], timeout: 5)
        // Wait until backoff retry has already opened a socket while still in .holding.
        await fulfillment(of: [retryLanes], timeout: 5)
        XCTAssertNotNil(session.program.holdReason)

        let previousPlayback = session.playback
        session.cut(to: source)
        XCTAssertEqual(session.program, .connecting(source))
        await fulfillment(of: [immediateCutLanes], timeout: 5)
        XCTAssertFalse(session.playback === previousPlayback)
    }

    func testSwitchingSourceDuringRetryCancelsOldSourceAndDisconnectStaysOffAir() async throws {
        let oldLanes = expectation(description: "Old lanes accepted")
        let newLanes = expectation(description: "New lanes accepted")
        let oldServer = try await makeServer(accepted: { count in if count == 2 { oldLanes.fulfill() } })
        let newServer = try await makeServer(accepted: { count in if count == 2 { newLanes.fulfill() } })
        defer { oldServer.stop(); newServer.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let oldSource = try OMTSource.manual(address: "127.0.0.1:\(oldServer.port)")
        let newSource = try OMTSource.manual(address: "127.0.0.1:\(newServer.port)")
        session.cut(to: oldSource)
        await fulfillment(of: [oldLanes], timeout: 5)
        let failed = nextProgram(matching: { if case .holding = $0 { return true }; return false }, session: session)
        oldServer.stop()
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertNotNil(session.program.holdMessage)
        session.cut(to: newSource)
        XCTAssertNil(session.program.holdMessage, "A new source must not retain the previous source's failure.")
        await fulfillment(of: [newLanes], timeout: 5)
        let playback = session.playback
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(session.program, .connecting(newSource))
        XCTAssertTrue(session.playback === playback)
        session.disconnect()
        XCTAssertEqual(session.program, .offAir)
    }

    func testAudioAcquireFailureHoldsKeepsIdleTimerDisabledAndRetries() async throws {
        var idleTimerValues: [Bool] = []
        let firstAttempt = expectation(description: "First audio acquire failed")
        let secondAttempt = expectation(description: "Retry audio acquire requested")
        let audio = FailingOnceAudioSession(onFirstFailure: { firstAttempt.fulfill() },
                                            onSecondAcquire: { secondAttempt.fulfill() })
        let server = try await makeServer()
        defer { server.stop() }
        let resources = ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { idleTimerValues.append($0) })
        let session = ReceiverSession(applicationResources: resources)
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")

        let holding = nextProgram(matching: {
            if case .holding(let current, .audioUnavailable) = $0 { return current.id == source.id }
            return false
        }, session: session)
        session.cut(to: source)
        await fulfillment(of: [firstAttempt, holding], timeout: 5)
        XCTAssertEqual(idleTimerValues.last, true, "Idle timer must stay disabled while holding after audio-acquire failure.")
        await fulfillment(of: [secondAttempt], timeout: 5)
    }

    func testFieldOrderChangeRebuildsSameSourceAndDoesNotRestartAfterDisconnect() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let rebuiltLanes = expectation(description: "Rebuilt lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { rebuiltLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        session.fieldOrder = .bottomFirst
        XCTAssertEqual(session.program, .offAir)
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        let old = session.playback
        session.fieldOrder = .topFirst
        await fulfillment(of: [rebuiltLanes], timeout: 5)
        XCTAssertEqual(session.program.source, source)
        XCTAssertFalse(session.playback === old, "The old field pipeline must be retired before applying a new order.")
        let current = session.playback
        session.fieldOrder = .topFirst
        XCTAssertTrue(session.playback === current, "An unchanged order must not restart playback.")
        session.disconnect()
        session.fieldOrder = .bottomFirst
        XCTAssertEqual(session.program, .offAir)
    }

    func testAudioInterruptionClosesAndRebuildsTheSelectedSource() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let resumedLanes = expectation(description: "Resumed lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { resumedLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        let previousGraph = session.playback
        let interrupted = nextProgram(matching: {
            if case .suspended(_, let reason) = $0 { return reason.contains(.audioInterruption) }
            return false
        }, session: session)
        postInterruption(.began)
        await fulfillment(of: [interrupted], timeout: 3)
        postInterruption(.ended, resume: true)
        await fulfillment(of: [resumedLanes], timeout: 5)
        XCTAssertEqual(session.program, .connecting(source))
        XCTAssertFalse(session.playback === previousGraph, "A stopped AVFoundation graph must be replaced on interruption recovery.")
    }

    func testAudioInterruptionEndedWithoutShouldResumeRequiresManualResume() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { initialLanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        session.audioInterruptionEnded(shouldResume: false)
        XCTAssertEqual(session.program, .suspended(source, [.manualResumeRequired]))
    }

    func testForegroundDoesNotRestartDuringAnAudioInterruption() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let resumedLanes = expectation(description: "Resumed lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { resumedLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        session.suspend()
        XCTAssertEqual(session.program, .suspended(source, [.audioInterruption, .background]))
        session.resume()
        XCTAssertEqual(session.program, .suspended(source, [.audioInterruption]))
        session.audioInterruptionEnded(shouldResume: true)
        await fulfillment(of: [resumedLanes], timeout: 5)
        XCTAssertEqual(session.program, .connecting(source))
    }

    func testUserReconnectClearsAStuckAudioInterruptionLatch() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let resumedLanes = expectation(description: "Resumed lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { resumedLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        XCTAssertEqual(session.program, .suspended(source, [.audioInterruption]))
        session.reconnect()
        await fulfillment(of: [resumedLanes], timeout: 5)
        XCTAssertEqual(session.program, .connecting(source))
    }

    func testCuttingClearsAStuckAudioInterruptionLatch() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let resumedLanes = expectation(description: "Resumed lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { resumedLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        XCTAssertEqual(session.program, .suspended(source, [.audioInterruption]))
        session.cut(to: source)
        await fulfillment(of: [resumedLanes], timeout: 5)
        XCTAssertEqual(session.program, .connecting(source))
    }

    func testBackgroundReconnectAndCutAfterStuckInterruptionResumeWhenForegroundReturns() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let resumedLanes = expectation(description: "Resumed lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { resumedLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        session.suspend()
        session.reconnect()
        XCTAssertEqual(session.program, .suspended(source, [.background]))
        session.resume()
        await fulfillment(of: [resumedLanes], timeout: 5)
        XCTAssertEqual(session.program, .connecting(source))
    }

    func testDisconnectDuringInterruptionPreventsResumeAndServiceResetRevival() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { initialLanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        session.cut(to: try OMTSource.manual(address: "127.0.0.1:\(server.port)"))
        await fulfillment(of: [initialLanes], timeout: 5)
        session.audioInterruptionBegan()
        session.disconnect()
        session.audioInterruptionEnded(shouldResume: true)
        session.audioServicesReset()
        session.resume()
        XCTAssertEqual(session.program, .offAir)
    }

    func testMediaServicesResetReplacesRenderersWithoutChangingSource() async throws {
        let initialLanes = expectation(description: "Initial lanes accepted")
        let recoveredLanes = expectation(description: "Recovered lanes accepted")
        let server = try await makeServer(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
            if count == 4 { recoveredLanes.fulfill() }
        })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)
        let old = session.playback
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await fulfillment(of: [recoveredLanes], timeout: 5)
        XCTAssertFalse(session.playback === old)
        XCTAssertEqual(session.program, .connecting(source))
    }

    func testNativeAudioLeaseOperationsRunOffMainAndCancelCleanly() async throws {
        let entered = expectation(description: "Audio activation entered its worker")
        let probe = AudioOperationProbe(entered: entered, blocksFirstActivation: true)
        let resources = ReceiverApplicationResources(audioSession: ReceiverAudioSessionWorker(operation: { probe.perform($0) }),
                                                     idleTimerHandler: { _ in })
        let lease = UUID()
        let activation = Task { try await resources.acquire(lease) }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(probe.events.contains { $0.onMain })
        let responsive = expectation(description: "Main actor remains responsive")
        Task { @MainActor in responsive.fulfill() }
        await fulfillment(of: [responsive], timeout: 1)
        activation.cancel()
        probe.unblock()
        do { try await activation.value; XCTFail("Cancelled activation must not return a lease") }
        catch { XCTAssertTrue(error is CancellationError) }
        await resources.release(lease)
        XCTAssertEqual(probe.events.map(\.active), [true, false])
        XCTAssertFalse(probe.events.contains { $0.onMain })
    }

    func testStoppingOneAudioLeasePreservesAnotherReceiver() async throws {
        let probe = AudioOperationProbe()
        let resources = ReceiverApplicationResources(audioSession: ReceiverAudioSessionWorker(operation: { probe.perform($0) }),
                                                     idleTimerHandler: { _ in })
        let first = UUID(), second = UUID()
        try await resources.acquire(first)
        try await resources.acquire(second)
        await resources.release(first)
        XCTAssertEqual(probe.events.map(\.active), [true], "Another receiver still owns the device audio session")
        await resources.release(second)
        XCTAssertEqual(probe.events.map(\.active), [true, false])
    }

    func testLateCancelledActivationCannotReleaseTheReplacementAttempt() async throws {
        let first = expectation(description: "First lease requested")
        let second = expectation(description: "Replacement lease requested")
        let oldReleased = expectation(description: "Late old activation released its own lease")
        let audio = ControlledReceiverAudioSession(requested: { count in
            if count == 1 { first.fulfill() }
            if count == 2 { second.fulfill() }
        }, firstReleased: { oldReleased.fulfill() })
        let resources = ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { _ in })
        let connectedLanes = expectation(description: "Replacement lanes accepted")
        let server = try await makeServer(accepted: { count in if count == 2 { connectedLanes.fulfill() } })
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: resources)
        defer { session.disconnect() }
        let source = try OMTSource.manual(address: "127.0.0.1:\(server.port)")
        session.cut(to: source)
        await fulfillment(of: [first], timeout: 3)
        session.reconnect()
        await fulfillment(of: [second], timeout: 3)
        let leases = await audio.requestedIDs
        XCTAssertEqual(leases.count, 2)
        let old = try XCTUnwrap(leases.first), replacement = try XCTUnwrap(leases.last)
        XCTAssertNotEqual(old, replacement)
        await audio.complete(replacement)
        await fulfillment(of: [connectedLanes], timeout: 5)
        let graph = session.playback
        await audio.complete(old)
        await fulfillment(of: [oldReleased], timeout: 3)
        let active = await audio.activeIDs
        XCTAssertEqual(active, [replacement])
        XCTAssertEqual(session.program, .connecting(source))
        session.audioInterruptionEnded(shouldResume: true)
        session.audioInterruptionEnded(shouldResume: true)
        XCTAssertTrue(session.playback === graph)
        let afterEnded = await audio.requestedIDs
        XCTAssertEqual(afterEnded, leases)
    }

    func testDisconnectWhileActivationIsPendingCannotReviveTransport() async throws {
        let requested = expectation(description: "Pending activation")
        let released = expectation(description: "Cancelled lease cleaned up after native completion")
        let audio = ControlledReceiverAudioSession(requested: { _ in requested.fulfill() }, firstReleased: { released.fulfill() })
        let server = try await makeServer()
        defer { server.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { _ in }))
        session.cut(to: try OMTSource.manual(address: "127.0.0.1:\(server.port)"))
        await fulfillment(of: [requested], timeout: 3)
        let requestedIDs = await audio.requestedIDs
        let lease = try XCTUnwrap(requestedIDs.first)
        session.disconnect()
        await audio.complete(lease)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertEqual(session.program, .offAir)
        XCTAssertEqual(server.acceptedConnectionCount, 0)
        let active = await audio.activeIDs
        XCTAssertTrue(active.isEmpty)
    }

    func testSessionDeinitDoesNotWaitForPendingAudioActivation() async throws {
        let requested = expectation(description: "Pending activation before deinit")
        let released = expectation(description: "Deinitialized session's late lease cleaned up")
        let audio = ControlledReceiverAudioSession(requested: { _ in requested.fulfill() }, firstReleased: { released.fulfill() })
        let resources = ReceiverApplicationResources(audioSession: audio, idleTimerHandler: { _ in })
        var session: ReceiverSession? = ReceiverSession(applicationResources: resources)
        let isSessionReleased = { [weak session] in session == nil }
        session?.cut(to: try OMTSource.manual(address: "127.0.0.1:6400"))
        await fulfillment(of: [requested], timeout: 3)
        let requestedIDs = await audio.requestedIDs
        let lease = try XCTUnwrap(requestedIDs.first)
        session = nil
        XCTAssertTrue(isSessionReleased(), "The suspended activation task must not retain its session")
        await audio.complete(lease)
        await fulfillment(of: [released], timeout: 3)
        let active = await audio.activeIDs
        XCTAssertTrue(active.isEmpty)
    }

    private func nextProgram(matching predicate: @escaping (ReceiverProgram) -> Bool, session: ReceiverSession) -> XCTestExpectation {
        let expectation = expectation(description: "Session program matched predicate")
        session.$program.dropFirst().filter(predicate).first().sink { _ in expectation.fulfill() }
            .store(in: &subscriptions)
        return expectation
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType, resume: Bool = false) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: NSNumber(value: type.rawValue),
            AVAudioSessionInterruptionOptionKey: NSNumber(value: resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0)
        ])
    }

    private func makeServer(accepted: @escaping @Sendable (Int) -> Void = { _ in },
                            onMetadata: @escaping @Sendable (String) -> Void = { _ in }) async throws -> IdleOMTServer {
        let server = try IdleOMTServer(accepted: accepted, onMetadata: onMetadata)
        let ready = expectation(description: "Isolated TCP fixture ready")
        server.start { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        return server
    }
}

private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false

    func enter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !entered else { return false }
        entered = true
        return true
    }
}

private final class OrderedMetadataLog: @unchecked Sendable {
    struct Entry { let source: String; let xml: String }
    private let lock = NSLock()
    private var recorded: [Entry] = []
    var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return recorded }
    func record(source: String, xml: String) {
        lock.lock()
        recorded.append(Entry(source: source, xml: xml))
        lock.unlock()
    }
}

/// Holds accepted TCP lanes and parses incoming OMT metadata frames (e.g. tally).
internal final class IdleOMTServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "OMTReceiver.tests.listener")
    private var clients: [NWConnection] = []
    private let lock = NSLock()
    private let accepted: @Sendable (Int) -> Void
    private let onMetadata: @Sendable (String) -> Void
    private var acceptedCount = 0
    private var nextAcceptHandler: (@Sendable () -> Void)?
    private var stopped = false
    var port: UInt16 { listener.port!.rawValue }
    var acceptedConnectionCount: Int { lock.lock(); defer { lock.unlock() }; return acceptedCount }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var onNextAccept: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return nextAcceptHandler }
        set { lock.lock(); nextAcceptHandler = newValue; lock.unlock() }
    }

    init(accepted: @escaping @Sendable (Int) -> Void = { _ in },
         onMetadata: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.accepted = accepted
        self.onMetadata = onMetadata
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start(ready: @escaping @Sendable () -> Void) {
        listener.stateUpdateHandler = { state in if case .ready = state { ready() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.lock()
            guard !self.stopped else {
                self.lock.unlock()
                connection.cancel()
                return
            }
            self.acceptedCount += 1
            let count = self.acceptedCount
            let next = self.nextAcceptHandler
            self.nextAcceptHandler = nil
            self.clients.append(connection)
            self.lock.unlock()
            self.accepted(count)
            next?()
            connection.start(queue: self.queue)
            self.readLoop(connection, parser: OMTProtocolParser())
        }
        listener.start(queue: queue)
    }

    private func readLoop(_ connection: NWConnection, parser: OMTProtocolParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped else { connection.cancel(); return }
            var currentParser = parser
            if let data, !data.isEmpty {
                try? currentParser.append(data) { packet in
                    if case .metadata(let xml) = packet, !self.isStopped {
                        self.onMetadata(xml)
                    }
                }
            }
            if error == nil && !isComplete && !self.isStopped {
                self.readLoop(connection, parser: currentParser)
            } else {
                connection.cancel()
            }
        }
    }

    func dropAllClients() {
        lock.lock()
        let active = clients
        clients.removeAll()
        lock.unlock()
        active.forEach { $0.cancel() }
    }

    func stop() {
        lock.lock()
        stopped = true
        nextAcceptHandler = nil
        let active = clients
        clients.removeAll()
        lock.unlock()
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        active.forEach { $0.cancel() }
    }
}

private actor ControlledReceiverAudioSession: ReceiverAudioSessionManaging {
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
    private(set) var requestedIDs: [UUID] = []
    private(set) var activeIDs: Set<UUID> = []
    private let requested: @Sendable (Int) -> Void
    private let firstReleased: @Sendable () -> Void
    private var reportedFirstRelease = false

    init(requested: @escaping @Sendable (Int) -> Void, firstReleased: @escaping @Sendable () -> Void) {
        self.requested = requested; self.firstReleased = firstReleased
    }
    func acquire(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation { pending[id] = $0; requestedIDs.append(id); requested(requestedIDs.count) }
    }
    func complete(_ id: UUID) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        activeIDs.insert(id)
        continuation.resume()
    }
    func release(_ id: UUID) async {
        if activeIDs.remove(id) != nil, id == requestedIDs.first, !reportedFirstRelease {
            reportedFirstRelease = true; firstReleased()
        }
    }
}

private actor FailingOnceAudioSession: ReceiverAudioSessionManaging {
    private enum TestError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Simulated audio unavailability" }
    }
    private var calls = 0
    private let onFirstFailure: @Sendable () -> Void
    private let onSecondAcquire: @Sendable () -> Void

    init(onFirstFailure: @escaping @Sendable () -> Void, onSecondAcquire: @escaping @Sendable () -> Void) {
        self.onFirstFailure = onFirstFailure
        self.onSecondAcquire = onSecondAcquire
    }

    func acquire(_ id: UUID) async throws {
        calls += 1
        if calls == 1 {
            onFirstFailure()
            throw TestError.unavailable
        }
        onSecondAcquire()
    }

    func release(_ id: UUID) async {}
}

private final class AudioOperationProbe: @unchecked Sendable {
    struct Event { let active: Bool; let onMain: Bool }
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let entered: XCTestExpectation?
    private let blocksFirstActivation: Bool
    private var recorded: [Event] = []
    var events: [Event] { lock.lock(); defer { lock.unlock() }; return recorded }

    init(entered: XCTestExpectation? = nil, blocksFirstActivation: Bool = false) {
        self.entered = entered; self.blocksFirstActivation = blocksFirstActivation
    }
    func perform(_ active: Bool) {
        let onMain = Thread.isMainThread
        lock.lock()
        let first = recorded.isEmpty
        recorded.append(.init(active: active, onMain: onMain))
        lock.unlock()
        if first && active {
            entered?.fulfill()
            if blocksFirstActivation && !onMain { gate.wait() }
        }
    }
    func unblock() { gate.signal() }
}
