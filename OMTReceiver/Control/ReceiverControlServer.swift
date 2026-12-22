import Combine
import Darwin
import Foundation
@preconcurrency import Network
import OSLog

enum ReceiverControlServerState: Equatable, Sendable {
    case stopped
    case starting
    case listening(address: String?, port: UInt16)
    case failed(String)

    var listeningPort: UInt16? {
        if case .listening(_, let port) = self { return port }
        return nil
    }

    var localAddress: String? {
        if case .listening(let address, _) = self { return address }
        return nil
    }

    var bindError: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// Unauthenticated local HTTP + Server-Sent Events (SSE) control server for
/// Bitfocus Companion and studio automation on the local LAN.
@MainActor
final class ReceiverControlServer: ObservableObject {
    nonisolated static let defaultPort: NWEndpoint.Port = NWEndpoint.Port(rawValue: 6490)!
    private nonisolated static let maxConcurrentConnections = 16
    private nonisolated static let maxRequestBytes = 8 * 1_024

    @Published private(set) var state: ReceiverControlServerState = .stopped
    var listeningPort: UInt16? { state.listeningPort }
    var localAddress: String? { state.localAddress }
    var bindError: String? { state.bindError }

    private let receiver: ReceiverSession
    private let discovery: OMTDiscovery
    private let requestedPort: NWEndpoint.Port
    private let queue = DispatchQueue(label: "com.suku.OMTReceiver.control-server", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.suku.OMTReceiver", category: "ControlServer")

    private var listener: NWListener?
    private var activeConnections: [UUID: NWConnection] = [:]
    private var sseClients: [UUID: NWConnection] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var keepaliveTask: Task<Void, Never>?
    private var broadcastScheduled = false
    private var lastBroadcastJSON: String?

    init(receiver: ReceiverSession, discovery: OMTDiscovery, port: NWEndpoint.Port = ReceiverControlServer.defaultPort) {
        self.receiver = receiver
        self.discovery = discovery
        self.requestedPort = port
    }

    func start() {
        switch state {
        case .starting, .listening:
            return
        case .stopped, .failed:
            break
        }
        teardownListenerAndClients()
        state = .starting
        let newListener: NWListener
        do {
            let options = NWProtocolTCP.Options()
            options.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: options)
            parameters.allowLocalEndpointReuse = true
            newListener = try NWListener(using: parameters, on: requestedPort)
        } catch {
            state = .failed("Control server could not bind: \(error.localizedDescription)")
            logger.error("Control server bind failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        listener = newListener
        newListener.stateUpdateHandler = { [weak self, weak newListener] listenerState in
            Task { @MainActor [weak self, weak newListener] in
                guard let self, let newListener, self.listener === newListener else { return }
                switch listenerState {
                case .ready:
                    if let port = newListener.port?.rawValue {
                        self.state = .listening(address: Self.activeLANAddress(), port: port)
                    } else {
                        self.teardownListenerAndClients()
                        self.state = .failed("Control server bound without a valid port.")
                    }
                case .failed(let error):
                    self.teardownListenerAndClients()
                    self.state = .failed("Control server failed: \(error.localizedDescription)")
                    self.logger.error("Control server failed: \(error.localizedDescription, privacy: .public)")
                case .waiting(let error):
                    self.state = .failed("Control server waiting: \(error.localizedDescription)")
                case .cancelled:
                    self.teardownListenerAndClients()
                    self.state = .stopped
                default: break
                }
            }
        }
        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            Task { @MainActor [weak self, weak newListener] in
                guard let self, let newListener, self.listener === newListener else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        newListener.start(queue: queue)
        observeStateChanges()
        startKeepalive()
    }

    func stop() {
        teardownListenerAndClients()
        state = .stopped
    }

    private func teardownListenerAndClients() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        subscriptions.removeAll()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        broadcastScheduled = false
        lastBroadcastJSON = nil
        let connections = Array(activeConnections.values) + Array(sseClients.values)
        activeConnections.removeAll()
        sseClients.removeAll()
        for connection in connections {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }

    deinit {
        listener?.cancel()
        keepaliveTask?.cancel()
    }

    // MARK: - Connection Handling

    private func accept(_ connection: NWConnection) {
        guard activeConnections.count + sseClients.count < Self.maxConcurrentConnections else {
            sendAndClose(connection, id: nil, status: "503 Service Unavailable",
                         contentType: "application/json",
                         body: Self.encodeError("Too many active control connections."))
            return
        }
        let id = UUID()
        activeConnections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor [weak self] in self?.removeConnection(id) }
            default: break
            }
        }
        connection.start(queue: queue)
        readRequest(connection: connection, id: id, buffer: Data())
    }

    private func removeConnection(_ id: UUID) {
        if let connection = activeConnections.removeValue(forKey: id) {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        if let connection = sseClients.removeValue(forKey: id) {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }

    private nonisolated func readRequest(connection: NWConnection, id: UUID, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                Task { @MainActor in self.removeConnection(id) }
                return
            }
            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }
            if accumulated.count > Self.maxRequestBytes {
                Task { @MainActor in
                    self.sendAndClose(connection, id: id, status: "413 Payload Too Large",
                                      contentType: "application/json",
                                      body: Self.encodeError("Request exceeds 8 KB limit."))
                }
                return
            }
            switch Self.parseHTTPRequest(accumulated) {
            case .complete(let request):
                Task { @MainActor in self.handle(request, on: connection, id: id) }
            case .incomplete:
                if isComplete {
                    Task { @MainActor in self.removeConnection(id) }
                } else {
                    self.readRequest(connection: connection, id: id, buffer: accumulated)
                }
            case .invalid(let message):
                Task { @MainActor in
                    self.sendAndClose(connection, id: id, status: "400 Bad Request",
                                      contentType: "application/json",
                                      body: Self.encodeError(message))
                }
            }
        }
    }

    // MARK: - Routing

    private func handle(_ request: HTTPRequest, on connection: NWConnection, id: UUID) {
        guard activeConnections[id] != nil else { return }
        switch (request.method, request.path) {
        case ("GET", "/api/v1/status"):
            sendAndClose(connection, id: id, status: "200 OK",
                         contentType: "application/json", body: encodeStatusData())

        case ("GET", "/api/v1/events"):
            upgradeToSSE(connection, id: id)

        case ("POST", "/api/v1/cut"):
            guard let payload = try? JSONDecoder().decode(CutRequest.self, from: request.body) else {
                sendAndClose(connection, id: id, status: "400 Bad Request",
                             contentType: "application/json",
                             body: Self.encodeError("Expected JSON body {\"source\": \"...\"}."))
                return
            }
            let query = payload.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                sendAndClose(connection, id: id, status: "400 Bad Request",
                             contentType: "application/json",
                             body: Self.encodeError("Source must not be empty."))
                return
            }
            guard let resolved = discovery.resolve(named: query, current: receiver.program.source) else {
                sendAndClose(connection, id: id, status: "404 Not Found",
                             contentType: "application/json",
                             body: Self.encodeError("Source not found: \(query)"))
                return
            }
            receiver.cut(to: resolved)
            sendAndClose(connection, id: id, status: "200 OK",
                         contentType: "application/json", body: encodeStatusData())

        case ("POST", "/api/v1/black"):
            receiver.cutToBlack()
            sendAndClose(connection, id: id, status: "200 OK",
                         contentType: "application/json", body: encodeStatusData())

        case ("POST", "/api/v1/disconnect"):
            receiver.disconnect()
            sendAndClose(connection, id: id, status: "200 OK",
                         contentType: "application/json", body: encodeStatusData())

        case (_, "/api/v1/status"), (_, "/api/v1/events"), (_, "/api/v1/cut"), (_, "/api/v1/black"), (_, "/api/v1/disconnect"):
            sendAndClose(connection, id: id, status: "405 Method Not Allowed",
                         contentType: "application/json",
                         body: Self.encodeError("Method not allowed."))

        default:
            sendAndClose(connection, id: id, status: "404 Not Found",
                         contentType: "application/json",
                         body: Self.encodeError("Not found."))
        }
    }

    private func sendAndClose(_ connection: NWConnection, id: UUID?, status: String, contentType: String, body: Data) {
        if let id { activeConnections.removeValue(forKey: id) }
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in
            connection.stateUpdateHandler = nil
            connection.cancel()
        })
    }

    // MARK: - SSE

    private func upgradeToSSE(_ connection: NWConnection, id: UUID) {
        activeConnections.removeValue(forKey: id)
        sseClients[id] = connection
        let json = encodeStatusJSON()
        lastBroadcastJSON = json
        var initial = "HTTP/1.1 200 OK\r\n"
        initial += "Content-Type: text/event-stream\r\n"
        initial += "Cache-Control: no-cache\r\n"
        initial += "Connection: keep-alive\r\n\r\n"
        initial += "event: status\ndata: \(json)\n\n"
        connection.send(content: Data(initial.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil {
                Task { @MainActor [weak self] in self?.removeConnection(id) }
            }
        })
        monitorSSEDisconnect(connection, id: id)
    }

    private nonisolated func monitorSSEDisconnect(_ connection: NWConnection, id: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil || isComplete {
                Task { @MainActor in self.removeConnection(id) }
            } else {
                self.monitorSSEDisconnect(connection, id: id)
            }
        }
    }

    private func observeStateChanges() {
        subscriptions.removeAll()
        let schedule: () -> Void = { [weak self] in
            self?.scheduleBroadcast()
        }
        receiver.$program.dropFirst().sink { _ in schedule() }.store(in: &subscriptions)
        receiver.$muted.dropFirst().sink { _ in schedule() }.store(in: &subscriptions)
        receiver.$quality.dropFirst().sink { _ in schedule() }.store(in: &subscriptions)
        receiver.$fieldOrder.dropFirst().sink { _ in schedule() }.store(in: &subscriptions)
        discovery.$sources.dropFirst().sink { _ in schedule() }.store(in: &subscriptions)
    }

    private func scheduleBroadcast() {
        guard !sseClients.isEmpty, !broadcastScheduled else { return }
        broadcastScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.broadcastScheduled = false
            self.broadcastStatus()
        }
    }

    private func broadcastStatus() {
        guard !sseClients.isEmpty else { return }
        let json = encodeStatusJSON()
        guard json != lastBroadcastJSON else { return }
        lastBroadcastJSON = json
        let payload = Data("event: status\ndata: \(json)\n\n".utf8)
        for (id, connection) in sseClients {
            connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    Task { @MainActor [weak self] in self?.removeConnection(id) }
                }
            })
        }
    }

    private func startKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                let payload = Data(": keepalive\n\n".utf8)
                for (id, connection) in self.sseClients {
                    connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                        if error != nil {
                            Task { @MainActor [weak self] in self?.removeConnection(id) }
                        }
                    })
                }
            }
        }
    }

    // MARK: - JSON Serialization

    private struct SourceDTO: Encodable {
        let id: String
        let name: String
    }

    private struct SettingsDTO: Encodable {
        let muted: Bool
        let quality: String
        let fieldOrder: String
    }

    private struct StatusDTO: Encodable {
        let state: String
        let source: SourceDTO?
        let reason: String?
        let sources: [SourceDTO]
        let settings: SettingsDTO

        enum CodingKeys: String, CodingKey {
            case state, source, reason, sources, settings
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(state, forKey: .state)
            try container.encode(source, forKey: .source)
            try container.encode(reason, forKey: .reason)
            try container.encode(sources, forKey: .sources)
            try container.encode(settings, forKey: .settings)
        }
    }

    private struct CutRequest: Decodable {
        let source: String
    }

    private struct ErrorDTO: Encodable {
        let error: String
    }

    private func makeStatusDTO() -> StatusDTO {
        let currentSource = receiver.program.source.map { SourceDTO(id: $0.id, name: $0.name) }
        let reason: String?
        switch receiver.program {
        case .holding(_, let holdReason):
            reason = holdReason.message
        case .suspended:
            reason = receiver.program.statusText
        case .offAir, .black, .connecting, .onAir:
            reason = nil
        }
        let fieldOrderString = receiver.fieldOrder == .topFirst ? "topFirst" : "bottomFirst"
        return StatusDTO(
            state: receiver.program.apiState,
            source: currentSource,
            reason: reason,
            sources: discovery.sources.map { SourceDTO(id: $0.id, name: $0.name) },
            settings: SettingsDTO(muted: receiver.muted, quality: receiver.quality.rawValue, fieldOrder: fieldOrderString)
        )
    }

    private func encodeStatusData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(makeStatusDTO())) ?? Data("{}".utf8)
    }

    private func encodeStatusJSON() -> String {
        String(data: encodeStatusData(), encoding: .utf8) ?? "{}"
    }

    private nonisolated static func encodeError(_ message: String) -> Data {
        (try? JSONEncoder().encode(ErrorDTO(error: message))) ?? Data("{\"error\":\"Internal error\"}".utf8)
    }

    // MARK: - Minimal HTTP/1.1 Parser

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let body: Data
    }

    private enum ParseResult: Sendable {
        case complete(HTTPRequest)
        case incomplete
        case invalid(String)
    }

    private nonisolated static func parseHTTPRequest(_ data: Data) -> ParseResult {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerRange = data.range(of: separator) else { return .incomplete }
        let headerData = data[data.startIndex..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid("Invalid UTF-8 in HTTP headers.")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid("Empty HTTP request.") }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .invalid("Malformed HTTP request line.") }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var contentLength = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(value), parsed >= 0 else {
                    return .invalid("Invalid Content-Length header.")
                }
                contentLength = parsed
            }
        }
        let bodyStart = headerRange.upperBound
        let availableBody = data.endIndex - bodyStart
        if contentLength > maxRequestBytes || (bodyStart - data.startIndex) + contentLength > maxRequestBytes {
            return .invalid("Request exceeds 8 KB limit.")
        }
        guard availableBody >= contentLength else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return .complete(HTTPRequest(method: method, path: path, body: body))
    }

    // MARK: - Local LAN Address Enumeration

    static func activeLANAddress() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }

        var candidates: [(priority: Int, ip: String)] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                     &hostBuffer, socklen_t(hostBuffer.count),
                                     nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            let name = String(cString: current.pointee.ifa_name)
            let priority: Int
            if name == "en0" { priority = 0 }
            else if name == "en1" { priority = 1 }
            else { priority = 2 }
            candidates.append((priority, ip))
        }
        return candidates.sorted { $0.priority < $1.priority }.first?.ip
    }
}
