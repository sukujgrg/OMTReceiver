import Combine
import Foundation
import Network
import XCTest
@testable import OMTReceiver

@MainActor
final class ReceiverControlServerTests: XCTestCase {
    private var subscriptions: Set<AnyCancellable> = []

    func testStatusCutDisconnectAndUnknownSource404() async throws {
        let omtServer1 = try await startOMTFixture()
        let omtServer2 = try await startOMTFixture()
        defer { omtServer1.stop(); omtServer2.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let cam1 = OMTSource(id: "bonjour:cam1._omt._tcp.local.", name: "Studio Cam 1",
                             endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: omtServer1.port)!))
        let cam2 = OMTSource(id: "bonjour:cam2._omt._tcp.local.", name: "Studio Cam 2",
                             endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: omtServer2.port)!))
        discovery.replaceDiscoveredSourcesForTesting([cam1, cam2])

        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        // 1. Initial GET /api/v1/status
        let (statusCode, statusHeaders, statusBody) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(statusCode, 200)
        XCTAssertEqual(statusHeaders["connection"]?.lowercased(), "close")
        let initial = try decodeJSON(statusBody)
        XCTAssertEqual(initial["state"] as? String, "offAir")
        XCTAssertTrue(initial["source"] is NSNull)
        let sources = try XCTUnwrap(initial["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.count, 2)

        // 2. POST /api/v1/cut by exact ID
        let (cutIDCode, _, cutIDBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                          body: "{\"source\":\"\(cam1.id)\"}")
        XCTAssertEqual(cutIDCode, 200)
        let cutIDJSON = try decodeJSON(cutIDBody)
        XCTAssertEqual(cutIDJSON["state"] as? String, "connecting")
        XCTAssertEqual((cutIDJSON["source"] as? [String: Any])?["name"] as? String, "Studio Cam 1")
        XCTAssertEqual(session.program, .connecting(cam1))

        // 3. POST /api/v1/cut by case-insensitive name
        let (cutNameCode, _, cutNameBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                              body: "{\"source\":\"studio cam 2\"}")
        XCTAssertEqual(cutNameCode, 200)
        let cutNameJSON = try decodeJSON(cutNameBody)
        XCTAssertEqual(cutNameJSON["state"] as? String, "connecting")
        XCTAssertEqual((cutNameJSON["source"] as? [String: Any])?["id"] as? String, cam2.id)
        XCTAssertEqual(session.program, .connecting(cam2))

        // 4. POST /api/v1/cut with unknown source name -> 404, bus untouched
        let (notFoundCode, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                     body: "{\"source\":\"Nonexistent Camera\"}")
        XCTAssertEqual(notFoundCode, 404)
        XCTAssertEqual(session.program, .connecting(cam2), "Unknown source cut must not disturb the program bus.")

        // 5. POST /api/v1/cut with manual host:port address
        let manualServer = try await startOMTFixture()
        defer { manualServer.stop() }
        let manualAddress = "127.0.0.1:\(manualServer.port)"
        let (manualCode, _, manualBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                            body: "{\"source\":\"\(manualAddress)\"}")
        XCTAssertEqual(manualCode, 200)
        let manualJSON = try decodeJSON(manualBody)
        XCTAssertEqual((manualJSON["source"] as? [String: Any])?["id"] as? String, "manual:\(manualAddress)")

        // 6. GET /api/v1/black -> 405 Method Not Allowed
        let (blackMethodCode, _, _) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/black")
        XCTAssertEqual(blackMethodCode, 405)

        // 7. POST /api/v1/black -> 200 OK, state == "black", source == null, reason == null
        let (blackCode, _, blackBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/black", body: "{}")
        XCTAssertEqual(blackCode, 200)
        let blackJSON = try decodeJSON(blackBody)
        XCTAssertEqual(blackJSON["state"] as? String, "black")
        XCTAssertTrue(blackJSON["source"] is NSNull)
        XCTAssertTrue(blackJSON["reason"] is NSNull)
        XCTAssertEqual(session.program, .black)

        // 8. POST /api/v1/disconnect
        let (discCode, _, discBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/disconnect", body: "{}")
        XCTAssertEqual(discCode, 200)
        let discJSON = try decodeJSON(discBody)
        XCTAssertEqual(discJSON["state"] as? String, "offAir")
        XCTAssertEqual(session.program, .offAir)
    }

    func testSSEEventsStreamDeliversInitialSnapshotAndLiveUpdates() async throws {
        let omtServer = try await startOMTFixture()
        defer { omtServer.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let cam = OMTSource(id: "bonjour:cam._omt._tcp.local.", name: "Main Cam",
                            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: omtServer.port)!))
        discovery.replaceDiscoveredSourcesForTesting([cam])

        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        let sseClient = try await SSETestClient.connect(port: port)
        defer { sseClient.close() }

        let firstEvent = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(firstEvent["state"] as? String, "offAir")

        session.cut(to: cam)
        let cutEvent = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(cutEvent["state"] as? String, "connecting")
        XCTAssertEqual((cutEvent["source"] as? [String: Any])?["name"] as? String, "Main Cam")

        session.cutToBlack()
        let blackEvent = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(blackEvent["state"] as? String, "black")
        XCTAssertTrue(blackEvent["source"] is NSNull)

        session.disconnect()
        let offAirEvent = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(offAirEvent["state"] as? String, "offAir")
    }

    func testServerStateTransitionsCleanlyAcrossStartStopAndRestart() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { server.stop() }

        XCTAssertEqual(server.state, .stopped)
        let firstPort = try await startAndAwaitPort(server)
        XCTAssertEqual(server.listeningPort, firstPort)
        XCTAssertNil(server.bindError)

        server.stop()
        XCTAssertEqual(server.state, .stopped)
        XCTAssertNil(server.listeningPort)

        let secondPort = try await startAndAwaitPort(server)
        XCTAssertEqual(server.listeningPort, secondPort)
        let (code, _, _) = try await rawHTTP(port: secondPort, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(code, 200)
    }

    func testMultiClientSSEFanOutDeliversUpdatesToAllClients() async throws {
        let omtServer = try await startOMTFixture()
        defer { omtServer.stop() }
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let cam = OMTSource(id: "bonjour:cam._omt._tcp.local.", name: "Main Cam",
                            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: omtServer.port)!))
        discovery.replaceDiscoveredSourcesForTesting([cam])

        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        let client1 = try await SSETestClient.connect(port: port)
        defer { client1.close() }
        let initial1 = try await client1.nextStatusEvent(timeout: 5)
        XCTAssertEqual(initial1["state"] as? String, "offAir")

        let client2 = try await SSETestClient.connect(port: port)
        defer { client2.close() }
        let initial2 = try await client2.nextStatusEvent(timeout: 5)
        XCTAssertEqual(initial2["state"] as? String, "offAir")

        session.cut(to: cam)
        let cut1 = try await client1.nextStatusEvent(timeout: 5)
        let cut2 = try await client2.nextStatusEvent(timeout: 5)
        XCTAssertEqual(cut1["state"] as? String, "connecting")
        XCTAssertEqual(cut2["state"] as? String, "connecting")

        session.cutToBlack()
        let black1 = try await client1.nextStatusEvent(timeout: 5)
        let black2 = try await client2.nextStatusEvent(timeout: 5)
        XCTAssertEqual(black1["state"] as? String, "black")
        XCTAssertEqual(black2["state"] as? String, "black")
    }

    func testHoldingStateSerializesReasonOverHTTPAndSSE() async throws {
        let initialLanes = expectation(description: "Initial OMT lanes accepted")
        let omtServer = try await startOMTFixture(accepted: { count in
            if count == 2 { initialLanes.fulfill() }
        })
        defer { omtServer.stop() }

        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let source = try OMTSource.manual(address: "127.0.0.1:\(omtServer.port)")

        let controlServer = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { controlServer.stop() }
        let port = try await startAndAwaitPort(controlServer)

        let sseClient = try await SSETestClient.connect(port: port)
        defer { sseClient.close() }
        let initial = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(initial["state"] as? String, "offAir")

        session.cut(to: source)
        await fulfillment(of: [initialLanes], timeout: 5)

        let holdingReached = expectation(description: "Session entered holding")
        session.$program.filter {
            if case .holding = $0 { return true }
            return false
        }.first().sink { _ in holdingReached.fulfill() }.store(in: &subscriptions)

        omtServer.dropAllClients()
        await fulfillment(of: [holdingReached], timeout: 5)

        // Immediately verify HTTP status and SSE event within the 1 s retry window.
        let (code, _, body) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(code, 200)
        let statusJSON = try decodeJSON(body)
        XCTAssertEqual(statusJSON["state"] as? String, "holding")
        XCTAssertEqual((statusJSON["source"] as? [String: Any])?["id"] as? String, source.id)
        let httpReason = statusJSON["reason"] as? String
        XCTAssertNotNil(httpReason)
        XCTAssertFalse(httpReason?.isEmpty ?? true)

        // Drain any earlier connecting/onAir SSE events until holding arrives.
        var holdingEvent: [String: Any]?
        for _ in 0..<5 {
            let event = try await sseClient.nextStatusEvent(timeout: 5)
            if event["state"] as? String == "holding" {
                holdingEvent = event
                break
            }
        }
        let unwrappedEvent = try XCTUnwrap(holdingEvent, "SSE must deliver a holding status event.")
        XCTAssertEqual((unwrappedEvent["source"] as? [String: Any])?["id"] as? String, source.id)
        let sseReason = unwrappedEvent["reason"] as? String
        XCTAssertNotNil(sseReason)
        XCTAssertFalse(sseReason?.isEmpty ?? true)
    }

    func testHTTPErrorResponses400_404_413_And_503() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any,
                                           maxConcurrentConnections: 1)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        // 400 Bad Request: malformed JSON
        let (badJSONCode, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut", body: "{not-json")
        XCTAssertEqual(badJSONCode, 400)

        // 400 Bad Request: empty source
        let (emptySourceCode, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                        body: "{\"source\":\"   \"}")
        XCTAssertEqual(emptySourceCode, 400)

        // 404 Not Found: unknown path
        let (unknownPathCode, _, _) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/unknown")
        XCTAssertEqual(unknownPathCode, 404)

        // 413 Payload Too Large: declared Content-Length > 8 KB
        let declaredTooLarge = "POST /api/v1/cut HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 9000\r\n\r\n"
        let (declared413Code, _, _) = try await sendRawBytes(port: port, payload: Data(declaredTooLarge.utf8))
        XCTAssertEqual(declared413Code, 413)

        // 413 Payload Too Large: streamed payload > 8 KB (also exercises drain-after-send without TCP RST)
        let oversizedBody = String(repeating: "a", count: 32_000)
        let (streamed413Code, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                        body: oversizedBody)
        XCTAssertEqual(streamed413Code, 413)

        // 503 Service Unavailable: hold the 1 allowed slot with an SSE client, then send another request.
        let sseClient = try await SSETestClient.connect(port: port)
        defer { sseClient.close() }
        _ = try await sseClient.nextStatusEvent(timeout: 5)

        let (busyCode, _, _) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(busyCode, 503)
    }

    func testOversizedBodyDrainDoesNotResetAndStopCancelsDrainingConnections() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        // Use a 5 s drain grace so the teardown check below can only pass if
        // server.stop() actively cancels the draining socket (1 s timeout < 5 s).
        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any,
                                           drainGraceTimeout: .seconds(5))
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        // Repeatedly send a 32 KB body so unread bytes remain in the server's
        // socket buffer when it replies 413; draining must avoid TCP RSTs.
        let oversizedBody = String(repeating: "x", count: 32_000)
        for _ in 0..<5 {
            let (code, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                 body: oversizedBody)
            XCTAssertEqual(code, 413)
        }

        // Open a client that reads the 200 response but never closes its write half,
        // leaving the server socket actively draining (5 s grace timeout).
        let queue = DispatchQueue(label: "OMTReceiver.tests.drain-teardown")
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { conn.cancel() }
        let gotResponse = expectation(description: "Received HTTP 200 response")
        let responseGate = DrainTestGate()
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                let req = "GET /api/v1/status HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { _ in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                        if let data, !data.isEmpty, responseGate.enter() {
                            gotResponse.fulfill()
                        }
                    }
                })
            }
        }
        conn.start(queue: queue)
        await fulfillment(of: [gotResponse], timeout: 5)

        // Confirm the server is still tracking the open draining socket, then
        // verify server.stop() cancels and clears it immediately (well before 5 s).
        XCTAssertEqual(server.closingConnectionCountForTesting, 1)
        server.stop()
        XCTAssertEqual(server.closingConnectionCountForTesting, 0)
    }

    func testIdleHTTPConnectionTimesOutWhileSSEClientSurvivesPastTimeout() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any,
                                           maxConcurrentConnections: 1,
                                           requestTimeout: .milliseconds(250))
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        // Open a stalled connection that never finishes HTTP headers, occupying the single slot.
        let stalledConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let stalledQueue = DispatchQueue(label: "OMTReceiver.tests.stalled-http")
        let stalledSent = expectation(description: "Partial HTTP headers sent")
        stalledConn.stateUpdateHandler = { state in
            if case .ready = state {
                stalledConn.send(content: Data("GET /api/v1/status HTTP/1.1\r\nHost: localhost\r\n".utf8),
                                 completion: .contentProcessed { _ in stalledSent.fulfill() })
            }
        }
        stalledConn.start(queue: stalledQueue)
        defer { stalledConn.cancel() }
        await fulfillment(of: [stalledSent], timeout: 5)

        // Wait past the 250 ms idle timeout; the stalled slot must be reclaimed.
        try await Task.sleep(for: .milliseconds(450))
        let (recoveredCode, _, _) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(recoveredCode, 200)

        // Now connect an SSE client and verify it survives past the 250 ms HTTP request timeout.
        let sseClient = try await SSETestClient.connect(port: port)
        defer { sseClient.close() }
        let initial = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(initial["state"] as? String, "offAir")

        try await Task.sleep(for: .milliseconds(450))
        session.cutToBlack()
        let blackEvent = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual(blackEvent["state"] as? String, "black")
    }

    func testMuteEndpointSetsTogglesAndBroadcastsOverSSE() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery, port: .any)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        let sseClient = try await SSETestClient.connect(port: port)
        defer { sseClient.close() }
        let initial = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual((initial["settings"] as? [String: Any])?["muted"] as? Bool, false)

        // GET /api/v1/mute -> 405
        let (methodCode, _, _) = try await rawHTTP(port: port, method: "GET", path: "/api/v1/mute")
        XCTAssertEqual(methodCode, 405)

        // Malformed JSON -> 400
        let (badCode, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/mute", body: "{bad")
        XCTAssertEqual(badCode, 400)

        // Explicit mute: true
        let (muteCode, _, muteBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/mute",
                                                        body: "{\"muted\":true}")
        XCTAssertEqual(muteCode, 200)
        let muteJSON = try decodeJSON(muteBody)
        XCTAssertEqual((muteJSON["settings"] as? [String: Any])?["muted"] as? Bool, true)
        XCTAssertTrue(session.muted)
        let sseMuted = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual((sseMuted["settings"] as? [String: Any])?["muted"] as? Bool, true)

        // Toggle with {} -> false
        let (toggleCode, _, toggleBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/mute",
                                                            body: "{}")
        XCTAssertEqual(toggleCode, 200)
        let toggleJSON = try decodeJSON(toggleBody)
        XCTAssertEqual((toggleJSON["settings"] as? [String: Any])?["muted"] as? Bool, false)
        XCTAssertFalse(session.muted)
        let sseUnmuted = try await sseClient.nextStatusEvent(timeout: 5)
        XCTAssertEqual((sseUnmuted["settings"] as? [String: Any])?["muted"] as? Bool, false)

        // Explicit mute: false (no-op) then mute: true
        let (unmuteCode, _, _) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/mute",
                                                   body: "{\"muted\":false}")
        XCTAssertEqual(unmuteCode, 200)
        XCTAssertFalse(session.muted)
    }

    private func startOMTFixture(accepted: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> IdleOMTServer {
        let server = try IdleOMTServer(accepted: accepted)
        let ready = expectation(description: "OMT TCP fixture ready")
        server.start { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        return server
    }

    private func sendRawBytes(port: UInt16, payload: Data) async throws -> (Int, [String: String], Data) {
        let rawResponse: Data = try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "OMTReceiver.tests.raw-http-client")
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let box = ResponseCollector()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, contentContext: .finalMessage, isComplete: true,
                              completion: .contentProcessed { error in
                        if let error {
                            if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                            return
                        }
                        @Sendable func receiveAll() {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                                if let data { box.buffer.append(data) }
                                if let error {
                                    if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                                } else if isComplete {
                                    if box.finish() { conn.cancel(); continuation.resume(returning: box.buffer) }
                                } else {
                                    receiveAll()
                                }
                            }
                        }
                        receiveAll()
                    })
                case .failed(let error):
                    if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                default: break
                }
            }
            conn.start(queue: queue)
        }
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let range = try XCTUnwrap(rawResponse.range(of: separator))
        let headerString = try XCTUnwrap(String(data: rawResponse[..<range.lowerBound], encoding: .utf8))
        let lines = headerString.components(separatedBy: "\r\n")
        let statusLine = try XCTUnwrap(lines.first)
        let statusCode = try XCTUnwrap(Int(statusLine.split(separator: " ")[1]))
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        return (statusCode, headers, Data(rawResponse[range.upperBound...]))
    }

    func testIdleTimerLeaseCoordinatesBetweenSSEClientsAndSession() async throws {
        var idleTimerDisabled = false
        let resources = ReceiverApplicationResources(idleTimerHandler: { idleTimerDisabled = $0 })
        let session = ReceiverSession(applicationResources: resources)
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery,
                                           applicationResources: resources, port: .any)
        defer { server.stop() }
        let port = try await startAndAwaitPort(server)

        XCTAssertFalse(idleTimerDisabled, "Idle timer should stay enabled when offAir with no SSE client.")

        let sseClient1 = try await SSETestClient.connect(port: port)
        _ = try await sseClient1.nextStatusEvent(timeout: 5)
        XCTAssertTrue(idleTimerDisabled, "Active SSE client must disable idle timer even while offAir.")

        // Cut to black, then disconnect SSE: session lease keeps idle timer disabled.
        session.cutToBlack()
        sseClient1.close()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(idleTimerDisabled, "Active black bus must keep idle timer disabled after SSE disconnects.")

        // Disconnect bus: no leases remain, idle timer re-enables.
        session.disconnect()
        XCTAssertFalse(idleTimerDisabled, "Idle timer must re-enable once both bus and SSE leases are released.")

        // Reconnect SSE while offAir, then stop server: teardown releases lease.
        let sseClient2 = try await SSETestClient.connect(port: port)
        defer { sseClient2.close() }
        _ = try await sseClient2.nextStatusEvent(timeout: 5)
        XCTAssertTrue(idleTimerDisabled)

        server.stop()
        XCTAssertFalse(idleTimerDisabled, "Stopping the control server must release its idle-timer lease.")
    }

    func testFixedPortRapidStopAndStartRebindsWithoutAddressInUse() async throws {
        let freePort = try await probeFreeTCPPort()
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: discovery,
                                           port: NWEndpoint.Port(rawValue: freePort)!)
        defer { server.stop() }

        let boundPort1 = try await startAndAwaitPort(server)
        XCTAssertEqual(boundPort1, freePort)
        let (code1, _, _) = try await rawHTTP(port: freePort, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(code1, 200)

        // Rapid stop() -> start() on the exact same fixed port.
        let rebound = expectation(description: "Control server rebound to same fixed port")
        server.$state.dropFirst().compactMap(\.listeningPort).first().sink { _ in rebound.fulfill() }.store(in: &subscriptions)
        server.stop()
        server.start()
        await fulfillment(of: [rebound], timeout: 5)

        XCTAssertEqual(server.listeningPort, freePort)
        XCTAssertNil(server.bindError)
        let (code2, _, _) = try await rawHTTP(port: freePort, method: "GET", path: "/api/v1/status")
        XCTAssertEqual(code2, 200)
    }

    func testCancelBeforeRebindHandlesStopDuringCancelDuplicateStartAndLateCancelled() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let store = MockListenerStore()

        let server = ReceiverControlServer(
            receiver: session,
            discovery: discovery,
            port: NWEndpoint.Port(rawValue: 6490)!,
            cancelFallbackTimeout: .seconds(5),
            listenerFactory: { _, port in store.makeListener(port: port) }
        )
        defer { server.stop() }

        server.start()
        let first = try XCTUnwrap(store.listeners.first)
        first.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }

        // stop() -> start() while first listener has not yet emitted .cancelled.
        server.stop()
        XCTAssertEqual(first.cancelCallCount, 1)
        server.start()
        XCTAssertEqual(server.state, .starting)
        XCTAssertEqual(store.listeners.count, 1, "Must wait for .cancelled before creating second listener.")

        // Duplicate start() during cancel must not queue a second bind.
        server.start()
        XCTAssertEqual(store.listeners.count, 1)

        // stop() while startAfterCancel is true must clear the flag.
        server.stop()
        XCTAssertEqual(server.state, .stopped)
        first.emit(.cancelled)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.listeners.count, 1, "Cancelled after stop() must not bind a new listener.")
        XCTAssertEqual(server.state, .stopped)

        // Fresh start -> .failed retires via cancellingListener so next start() waits for .cancelled.
        server.start()
        XCTAssertEqual(store.listeners.count, 2)
        let second = store.listeners[1]
        second.emit(.failed(.posix(.ENETDOWN)))
        try await awaitState(server) { $0.bindError != nil }
        XCTAssertEqual(second.cancelCallCount, 1)

        server.start()
        XCTAssertEqual(server.state, .starting)
        XCTAssertEqual(store.listeners.count, 2, "start() after .failed must wait for old listener .cancelled.")
        second.emit(.cancelled)
        try await awaitCondition { store.listeners.count == 3 }
        let third = store.listeners[2]
        third.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }

        // Late .cancelled from an already-retired listener must not affect the active listener.
        second.emit(.cancelled)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(server.listeningPort, 6490)
    }

    func testCancelFallbackReCancelsDetachesAndRetriesAddressInUse() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let store = MockListenerStore()
        let factoryCalls = AtomicCounter()

        let server = ReceiverControlServer(
            receiver: session,
            discovery: discovery,
            port: NWEndpoint.Port(rawValue: 6490)!,
            cancelFallbackTimeout: .milliseconds(40),
            bindRetryDelays: [.milliseconds(30), .milliseconds(30)],
            listenerFactory: { _, port in
                if factoryCalls.increment() == 2 {
                    throw POSIXError(.EADDRINUSE)
                }
                return store.makeListener(port: port)
            }
        )
        defer { server.stop() }

        server.start()
        let stuck = try XCTUnwrap(store.listeners.first)
        stuck.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }

        // Stop and immediately start without ever delivering .cancelled on `stuck`.
        server.stop()
        server.start()

        // Fallback re-cancels, detaches, hits EADDRINUSE on attempt 0 (factoryCalls == 2), then retries and binds on call 3.
        try await awaitCondition { store.listeners.count == 2 }
        XCTAssertGreaterThanOrEqual(stuck.cancelCallCount, 2, "Fallback must retry cancel before detaching.")
        XCTAssertNil(stuck.newConnectionHandler, "Detached listener must not accept connections.")
        XCTAssertNil(stuck.stateUpdateHandler, "Detached listener must not deliver late state updates.")

        let recovered = store.listeners[1]
        recovered.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }
    }

    func testWaitingLifecyclePausesWhileInactiveAutoRebindsOnceAndEscalates() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let store = MockListenerStore()

        let server = ReceiverControlServer(
            receiver: session,
            discovery: discovery,
            port: NWEndpoint.Port(rawValue: 6490)!,
            waitingGraceTimeout: .milliseconds(80),
            cancelFallbackTimeout: .milliseconds(40),
            listenerFactory: { _, port in store.makeListener(port: port) }
        )
        defer { server.stop() }

        // Start while active, enter .waiting, then immediately go inactive (Local Network dialog appears).
        server.start()
        let first = try XCTUnwrap(store.listeners.first)
        first.emit(.waiting(.posix(.EACCES)))
        try await awaitState(server) { $0.isWaitingQuietly }
        XCTAssertNil(server.bindError)

        // start() must be a no-op while unescalated .waiting.
        server.start()
        XCTAssertEqual(store.listeners.count, 1)

        // Going inactive cancels the already-armed escalation timer.
        server.setSceneActive(false)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(server.isWaitingQuietly, "Waiting must remain quiet indefinitely while scene is inactive.")
        XCTAssertEqual(store.listeners.count, 1)

        // Becoming active arms the grace timer -> triggers one automatic rebind attempt.
        server.setSceneActive(true)
        try await awaitCondition { first.cancelCallCount == 1 }
        first.emit(.cancelled)
        try await awaitCondition { store.listeners.count == 2 }

        // If the rebound listener enters .waiting again, escalate immediately without looping.
        let second = store.listeners[1]
        second.emit(.waiting(.posix(.EACCES)))
        try await awaitState(server) { $0.bindError != nil }
        XCTAssertFalse(server.isWaitingQuietly)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(store.listeners.count, 2, "Must not loop rebinding after escalating.")

        // Explicit start() from escalated .waiting rebinds cleanly.
        server.start()
        second.emit(.cancelled)
        try await awaitCondition { store.listeners.count == 3 }
        let third = store.listeners[2]
        third.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }

        // Path drop after .listening -> .waiting -> .ready restores .listening.
        third.emit(.waiting(.posix(.ENETDOWN)))
        try await awaitState(server) { $0.isWaitingQuietly }
        third.emit(.ready)
        try await awaitState(server) { $0.listeningPort == 6490 }

        // .waiting -> .failed transitions cleanly to .failed.
        third.emit(.waiting(.posix(.ENETDOWN)))
        try await awaitState(server) { $0.isWaitingQuietly }
        third.emit(.failed(.posix(.ENETDOWN)))
        try await awaitState(server) {
            if case .failed = $0 { return true }
            return false
        }
    }

    func testSelectLANAddressFiltersInvalidAndRanksInterfaces() {
        let upRunning = Int32(IFF_UP | IFF_RUNNING)
        let interfaces: [NetworkInterfaceAddress] = [
            NetworkInterfaceAddress(name: "lo0", address: "127.0.0.1", flags: upRunning | Int32(IFF_LOOPBACK)),
            NetworkInterfaceAddress(name: "utun0", address: "10.8.0.2", flags: upRunning | Int32(IFF_POINTOPOINT)),
            NetworkInterfaceAddress(name: "awdl0", address: "192.168.50.1", flags: upRunning),
            NetworkInterfaceAddress(name: "llw0", address: "192.168.50.2", flags: upRunning),
            NetworkInterfaceAddress(name: "en0", address: "169.254.12.34", flags: upRunning),
            NetworkInterfaceAddress(name: "en0", address: "0.0.0.0", flags: upRunning),
            NetworkInterfaceAddress(name: "en1", address: "192.168.1.42", flags: upRunning),
            NetworkInterfaceAddress(name: "en2", address: "192.168.1.99", flags: upRunning),
        ]
        XCTAssertEqual(ReceiverControlServer.selectLANAddress(from: interfaces), "192.168.1.42")

        // When en0 has a real LAN IP, en0 wins over en1.
        let withEn0 = interfaces + [NetworkInterfaceAddress(name: "en0", address: "10.0.1.25", flags: upRunning)]
        XCTAssertEqual(ReceiverControlServer.selectLANAddress(from: withEn0), "10.0.1.25")

        // When every candidate is filtered out, returns nil (UI falls back to "this Apple TV").
        let invalidOnly: [NetworkInterfaceAddress] = [
            NetworkInterfaceAddress(name: "lo0", address: "127.0.0.1", flags: upRunning | Int32(IFF_LOOPBACK)),
            NetworkInterfaceAddress(name: "en0", address: "169.254.1.1", flags: upRunning),
            NetworkInterfaceAddress(name: "en1", address: "0.0.0.0", flags: upRunning),
            NetworkInterfaceAddress(name: "utun1", address: "10.9.0.1", flags: upRunning | Int32(IFF_POINTOPOINT)),
            NetworkInterfaceAddress(name: "en0", address: "192.168.1.50", flags: Int32(IFF_UP)), // not running
        ]
        XCTAssertNil(ReceiverControlServer.selectLANAddress(from: invalidOnly))
    }

    private func probeFreeTCPPort() async throws -> UInt16 {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "OMTReceiver.tests.port-probe")
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = DrainTestGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let raw = listener.port?.rawValue, gate.enter() {
                        continuation.resume(returning: raw)
                    }
                case .failed(let error):
                    if gate.enter() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = DrainTestGate()
            listener.stateUpdateHandler = { state in
                if case .cancelled = state, gate.enter() {
                    continuation.resume()
                }
            }
            listener.cancel()
        }
        return port
    }

    private func awaitState(_ server: ReceiverControlServer,
                            timeout: TimeInterval = 3,
                            predicate: @escaping (ReceiverControlServerState) -> Bool) async throws {
        if predicate(server.state) { return }
        let matched = expectation(description: "Control server state matched predicate")
        let cancellable = server.$state
            .filter(predicate)
            .first()
            .sink { _ in matched.fulfill() }
        cancellable.store(in: &subscriptions)
        await fulfillment(of: [matched], timeout: timeout)
    }

    private func awaitCondition(timeout: TimeInterval = 3, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func startAndAwaitPort(_ server: ReceiverControlServer) async throws -> UInt16 {
        let ready = expectation(description: "Control server bound to ephemeral port")
        server.$state.compactMap(\.listeningPort).first().sink { _ in ready.fulfill() }.store(in: &subscriptions)
        server.start()
        await fulfillment(of: [ready], timeout: 5)
        return try XCTUnwrap(server.listeningPort)
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func rawHTTP(port: UInt16, method: String, path: String, body: String? = nil) async throws -> (Int, [String: String], Data) {
        let bodyData = body.map { Data($0.utf8) } ?? Data()
        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        if body != nil {
            request += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        request += "\r\n"
        let payload = Data(request.utf8) + bodyData

        let rawResponse: Data = try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "OMTReceiver.tests.http-client")
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let box = ResponseCollector()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, contentContext: .finalMessage, isComplete: true,
                              completion: .contentProcessed { error in
                        if let error {
                            if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                            return
                        }
                        @Sendable func receiveAll() {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                                if let data { box.buffer.append(data) }
                                if let error {
                                    if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                                } else if isComplete {
                                    if box.finish() { conn.cancel(); continuation.resume(returning: box.buffer) }
                                } else {
                                    receiveAll()
                                }
                            }
                        }
                        receiveAll()
                    })
                case .failed(let error):
                    if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                default: break
                }
            }
            conn.start(queue: queue)
        }

        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let range = try XCTUnwrap(rawResponse.range(of: separator))
        let headerString = try XCTUnwrap(String(data: rawResponse[..<range.lowerBound], encoding: .utf8))
        let lines = headerString.components(separatedBy: "\r\n")
        let statusLine = try XCTUnwrap(lines.first)
        let statusCode = try XCTUnwrap(Int(statusLine.split(separator: " ")[1]))
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        return (statusCode, headers, Data(rawResponse[range.upperBound...]))
    }
}

private final class MockControlServerListener: ControlServerListener, @unchecked Sendable {
    let port: NWEndpoint.Port?
    private let lock = NSLock()
    private var _stateUpdateHandler: (@Sendable (NWListener.State) -> Void)?
    private var _newConnectionHandler: (@Sendable (NWConnection) -> Void)?
    private var _cancelCallCount = 0

    init(port: NWEndpoint.Port?) {
        self.port = port
    }

    var stateUpdateHandler: (@Sendable (NWListener.State) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _stateUpdateHandler }
        set { lock.lock(); _stateUpdateHandler = newValue; lock.unlock() }
    }

    var newConnectionHandler: (@Sendable (NWConnection) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _newConnectionHandler }
        set { lock.lock(); _newConnectionHandler = newValue; lock.unlock() }
    }

    var cancelCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cancelCallCount
    }

    func start(queue: DispatchQueue) {}

    func cancel() {
        lock.lock()
        _cancelCallCount += 1
        lock.unlock()
    }

    func emit(_ state: NWListener.State) {
        stateUpdateHandler?(state)
    }
}

private final class MockListenerStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _listeners: [MockControlServerListener] = []

    var listeners: [MockControlServerListener] {
        lock.lock()
        defer { lock.unlock() }
        return _listeners
    }

    func makeListener(port: NWEndpoint.Port) -> MockControlServerListener {
        let listener = MockControlServerListener(port: port)
        lock.lock()
        _listeners.append(listener)
        lock.unlock()
        return listener
    }
}

private final class DrainTestGate: @unchecked Sendable {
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

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class ResponseCollector: @unchecked Sendable {
    var buffer = Data()
    private var completed = false
    func finish() -> Bool {
        guard !completed else { return false }
        completed = true
        return true
    }
}

private final class SSETestClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "OMTReceiver.tests.sse-client")
    private let lock = NSLock()
    private var buffer = ""
    private var headersStripped = false
    private var queuedEvents: [[String: Any]] = []
    private var waiter: CheckedContinuation<[String: Any], Error>?

    private init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(port: UInt16) async throws -> SSETestClient {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let client = SSETestClient(connection: conn)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let done = ResponseCollector()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let req = "GET /api/v1/events HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAccept: text/event-stream\r\n\r\n"
                    conn.send(content: Data(req.utf8), completion: .contentProcessed { error in
                        if let error {
                            if done.finish() { continuation.resume(throwing: error) }
                        } else if done.finish() {
                            client.startReading()
                            continuation.resume()
                        }
                    })
                case .failed(let error):
                    if done.finish() { continuation.resume(throwing: error) }
                default: break
                }
            }
            conn.start(queue: client.queue)
        }
        return client
    }

    func nextStatusEvent(timeout: TimeInterval) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queuedEvents.isEmpty {
                let first = queuedEvents.removeFirst()
                lock.unlock()
                continuation.resume(returning: first)
                return
            }
            waiter = continuation
            lock.unlock()
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if let pending = self.waiter {
                    self.waiter = nil
                    self.lock.unlock()
                    pending.resume(throwing: NSError(domain: "SSETestClient", code: 1,
                                                     userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SSE event"]))
                } else {
                    self.lock.unlock()
                }
            }
        }
    }

    func close() {
        connection.cancel()
    }

    private func startReading() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, let chunk = String(data: data, encoding: .utf8) {
                self.ingest(chunk)
            }
            if error == nil && !isComplete {
                self.startReading()
            }
        }
    }

    private func ingest(_ chunk: String) {
        lock.lock()
        buffer += chunk
        if !headersStripped, let range = buffer.range(of: "\r\n\r\n") {
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            headersStripped = true
        }
        if headersStripped {
            while let boundary = buffer.range(of: "\n\n") {
                let block = String(buffer[..<boundary.lowerBound])
                buffer.removeSubrange(buffer.startIndex..<boundary.upperBound)
                var eventName = ""
                var dataLine = ""
                for line in block.split(separator: "\n") {
                    if line.hasPrefix("event:") {
                        eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:") {
                        dataLine = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    }
                }
                if eventName == "status", let jsonData = dataLine.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                    if let pending = waiter {
                        waiter = nil
                        lock.unlock()
                        pending.resume(returning: obj)
                        lock.lock()
                    } else {
                        queuedEvents.append(obj)
                    }
                }
            }
        }
        lock.unlock()
    }
}
