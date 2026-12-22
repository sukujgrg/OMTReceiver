import Combine
import Foundation
import Network
import XCTest
@testable import OMTReceiver

@MainActor
final class ReceiverControlServerTests: XCTestCase {
    private var subscriptions: Set<AnyCancellable> = []

    func testStatusCutDisconnectAndUnknownSource404() async throws {
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let cam1 = OMTSource(id: "bonjour:cam1._omt._tcp.local.", name: "Studio Cam 1",
                             endpoint: .hostPort(host: "127.0.0.1", port: 6401))
        let cam2 = OMTSource(id: "bonjour:cam2._omt._tcp.local.", name: "Studio Cam 2",
                             endpoint: .hostPort(host: "127.0.0.1", port: 6402))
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
        let (manualCode, _, manualBody) = try await rawHTTP(port: port, method: "POST", path: "/api/v1/cut",
                                                            body: "{\"source\":\"127.0.0.1:6455\"}")
        XCTAssertEqual(manualCode, 200)
        let manualJSON = try decodeJSON(manualBody)
        XCTAssertEqual((manualJSON["source"] as? [String: Any])?["id"] as? String, "manual:127.0.0.1:6455")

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
        let session = ReceiverSession(applicationResources: ReceiverApplicationResources(idleTimerHandler: { _ in }))
        defer { session.disconnect() }
        let discovery = OMTDiscovery()
        let cam = OMTSource(id: "bonjour:cam._omt._tcp.local.", name: "Main Cam",
                            endpoint: .hostPort(host: "127.0.0.1", port: 6410))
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
        var payload = Data(request.utf8)
        payload.append(bodyData)

        let rawResponse: Data = try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "OMTReceiver.tests.http-client")
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let box = ResponseCollector()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { error in
                        if let error {
                            if box.finish() { conn.cancel(); continuation.resume(throwing: error) }
                            return
                        }
                        func receiveAll() {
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
