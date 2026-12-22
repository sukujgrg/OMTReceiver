import Combine
import Darwin
import Foundation
@preconcurrency import Network
import OSLog

enum ReceiverControlServerState: Equatable, Sendable {
    case stopped
    case starting
    case waiting(String, needsAttention: Bool)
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
        switch self {
        case .failed(let message):
            return message
        case .waiting(let message, needsAttention: true):
            return message
        default:
            return nil
        }
    }

    var isWaitingQuietly: Bool {
        if case .waiting(_, needsAttention: false) = self { return true }
        return false
    }
}

protocol ControlServerListener: AnyObject, Sendable {
    var port: NWEndpoint.Port? { get }
    var stateUpdateHandler: (@Sendable (NWListener.State) -> Void)? { get set }
    var newConnectionHandler: (@Sendable (NWConnection) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

private final class NWControlServerListener: ControlServerListener, @unchecked Sendable {
    private let listener: NWListener

    init(parameters: NWParameters, port: NWEndpoint.Port) throws {
        self.listener = try NWListener(using: parameters, on: port)
    }

    var port: NWEndpoint.Port? { listener.port }

    var stateUpdateHandler: (@Sendable (NWListener.State) -> Void)? {
        get { listener.stateUpdateHandler }
        set { listener.stateUpdateHandler = newValue }
    }

    var newConnectionHandler: (@Sendable (NWConnection) -> Void)? {
        get { listener.newConnectionHandler }
        set { listener.newConnectionHandler = newValue }
    }

    func start(queue: DispatchQueue) {
        listener.start(queue: queue)
    }

    func cancel() {
        listener.cancel()
    }
}

struct NetworkInterfaceAddress: Equatable, Sendable {
    let name: String
    let address: String
    let flags: Int32
}

/// Unauthenticated local HTTP + Server-Sent Events (SSE) control server for
/// Bitfocus Companion and studio automation on the local LAN.
@MainActor
final class ReceiverControlServer: ObservableObject {
    typealias ListenerFactory = @Sendable (NWParameters, NWEndpoint.Port) throws -> any ControlServerListener

    nonisolated static let defaultPort: NWEndpoint.Port = NWEndpoint.Port(rawValue: 6490)!
    nonisolated static let defaultMaxConcurrentConnections = 16
    nonisolated static let defaultRequestTimeout: Duration = .seconds(10)
    nonisolated static let defaultDrainGraceTimeout: Duration = .milliseconds(250)
    nonisolated static let defaultWaitingGraceTimeout: Duration = .seconds(5)
    nonisolated static let defaultCancelFallbackTimeout: Duration = .seconds(1)
    nonisolated static let defaultBindRetryDelays: [Duration] = [
        .milliseconds(150),
        .milliseconds(300),
        .milliseconds(500)
    ]
    private nonisolated static let maxRequestBytes = 8 * 1_024

    @Published private(set) var state: ReceiverControlServerState = .stopped
    var listeningPort: UInt16? { state.listeningPort }
    var localAddress: String? { state.localAddress }
    var bindError: String? { state.bindError }
    var isWaitingQuietly: Bool { state.isWaitingQuietly }
    var closingConnectionCountForTesting: Int { closingConnections.count }

    private let receiver: ReceiverSession
    private let discovery: OMTDiscovery
    private let applicationResources: ReceiverApplicationResources?
    private let idleTimerLeaseID = UUID()
    private let requestedPort: NWEndpoint.Port
    private let maxConcurrentConnections: Int
    private let maxClosingConnections: Int
    private let requestTimeout: Duration
    private let drainGraceTimeout: Duration
    private let waitingGraceTimeout: Duration
    private let cancelFallbackTimeout: Duration
    private let bindRetryDelays: [Duration]
    private let listenerFactory: ListenerFactory
    private let queue = DispatchQueue(label: "com.suku.OMTReceiver.control-server", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.suku.OMTReceiver", category: "ControlServer")

    private var listener: (any ControlServerListener)?
    private var cancellingListener: (any ControlServerListener)?
    private var startAfterCancel = false
    private var pendingBindAttempt = 0
    private var cancelFallbackTask: Task<Void, Never>?
    private var bindRetryTask: Task<Void, Never>?
    private var waitingEscalationTask: Task<Void, Never>?
    private var waitingRecoveryAttempted = false
    private var isSceneActive = true
    private var pathMonitor: NWPathMonitor?

    private var activeConnections: [UUID: NWConnection] = [:]
    private var closingConnections: [UUID: (connection: NWConnection, task: Task<Void, Never>, finished: DrainFlag)] = [:]
    private var requestTimeouts: [UUID: Task<Void, Never>] = [:]
    private var sseClients: [UUID: NWConnection] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var keepaliveTask: Task<Void, Never>?
    private var broadcastScheduled = false
    private var lastBroadcastJSON: String?

    init(receiver: ReceiverSession,
         discovery: OMTDiscovery,
         applicationResources: ReceiverApplicationResources? = nil,
         port: NWEndpoint.Port = ReceiverControlServer.defaultPort,
         maxConcurrentConnections: Int = ReceiverControlServer.defaultMaxConcurrentConnections,
         requestTimeout: Duration = ReceiverControlServer.defaultRequestTimeout,
         drainGraceTimeout: Duration = ReceiverControlServer.defaultDrainGraceTimeout,
         waitingGraceTimeout: Duration = ReceiverControlServer.defaultWaitingGraceTimeout,
         cancelFallbackTimeout: Duration = ReceiverControlServer.defaultCancelFallbackTimeout,
         bindRetryDelays: [Duration] = ReceiverControlServer.defaultBindRetryDelays,
         listenerFactory: @escaping ListenerFactory = { parameters, port in
             try NWControlServerListener(parameters: parameters, port: port)
         }) {
        self.receiver = receiver
        self.discovery = discovery
        self.applicationResources = applicationResources
        self.requestedPort = port
        let clampedMax = max(1, maxConcurrentConnections)
        self.maxConcurrentConnections = clampedMax
        self.maxClosingConnections = max(clampedMax * 2, 8)
        self.requestTimeout = requestTimeout
        self.drainGraceTimeout = drainGraceTimeout
        self.waitingGraceTimeout = waitingGraceTimeout
        self.cancelFallbackTimeout = cancelFallbackTimeout
        self.bindRetryDelays = bindRetryDelays
        self.listenerFactory = listenerFactory
    }

    func setSceneActive(_ active: Bool) {
        guard isSceneActive != active else { return }
        isSceneActive = active
        if !active {
            waitingEscalationTask?.cancel()
            waitingEscalationTask = nil
        } else if case .waiting(_, needsAttention: false) = state {
            armWaitingEscalationTimer()
        }
    }

    func start() {
        switch state {
        case .starting, .listening, .waiting(_, needsAttention: false):
            return
        case .stopped, .failed, .waiting(_, needsAttention: true):
            break
        }
        waitingRecoveryAttempted = false
        beginStartSequence(attempt: 0)
    }

    func stop() {
        startAfterCancel = false
        pendingBindAttempt = 0
        waitingRecoveryAttempted = false
        waitingEscalationTask?.cancel()
        waitingEscalationTask = nil
        cancelFallbackTask?.cancel()
        cancelFallbackTask = nil
        bindRetryTask?.cancel()
        bindRetryTask = nil
        teardownClientsAndMonitor()
        retireActiveListener()
        state = .stopped
    }

    private func beginStartSequence(attempt: Int) {
        waitingEscalationTask?.cancel()
        waitingEscalationTask = nil
        bindRetryTask?.cancel()
        bindRetryTask = nil
        teardownClientsAndMonitor()
        retireActiveListener()
        state = .starting
        if cancellingListener != nil {
            pendingBindAttempt = attempt
            startAfterCancel = true
            armCancelFallbackTimer()
            return
        }
        bindListener(attempt: attempt)
    }

    private func bindListener(attempt: Int) {
        guard state == .starting else { return }
        let newListener: any ControlServerListener
        do {
            let options = NWProtocolTCP.Options()
            options.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: options)
            parameters.allowLocalEndpointReuse = true
            newListener = try listenerFactory(parameters, requestedPort)
        } catch {
            if Self.isAddressInUse(error), attempt < bindRetryDelays.count {
                scheduleBindRetry(nextAttempt: attempt + 1)
                return
            }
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
                    self.waitingEscalationTask?.cancel()
                    self.waitingEscalationTask = nil
                    self.waitingRecoveryAttempted = false
                    if let port = newListener.port?.rawValue {
                        self.state = .listening(address: Self.activeLANAddress(), port: port)
                    } else {
                        self.teardownClientsAndMonitor()
                        self.retireActiveListener()
                        self.state = .failed("Control server bound without a valid port.")
                    }
                case .failed(let error):
                    self.waitingEscalationTask?.cancel()
                    self.waitingEscalationTask = nil
                    self.teardownClientsAndMonitor()
                    self.retireActiveListener()
                    if Self.isAddressInUse(error), attempt < self.bindRetryDelays.count {
                        self.state = .starting
                        self.scheduleBindRetry(nextAttempt: attempt + 1)
                    } else {
                        self.startAfterCancel = false
                        self.state = .failed("Control server failed: \(error.localizedDescription)")
                        self.logger.error("Control server failed: \(error.localizedDescription, privacy: .public)")
                    }
                case .waiting(let error):
                    let message = "Control server waiting for local network: \(error.localizedDescription)"
                    if self.waitingRecoveryAttempted {
                        self.waitingEscalationTask?.cancel()
                        self.waitingEscalationTask = nil
                        self.state = .waiting(message, needsAttention: true)
                    } else {
                        self.state = .waiting(message, needsAttention: false)
                        if self.isSceneActive {
                            self.armWaitingEscalationTimer()
                        }
                    }
                case .cancelled:
                    self.waitingEscalationTask?.cancel()
                    self.waitingEscalationTask = nil
                    self.listener = nil
                    self.teardownClientsAndMonitor()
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
        startPathMonitor()
    }

    private func scheduleBindRetry(nextAttempt: Int) {
        bindRetryTask?.cancel()
        let delay = bindRetryDelays[nextAttempt - 1]
        bindRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.state == .starting else { return }
            self.bindRetryTask = nil
            if self.cancellingListener != nil {
                self.pendingBindAttempt = nextAttempt
                self.startAfterCancel = true
                self.armCancelFallbackTimer()
            } else {
                self.bindListener(attempt: nextAttempt)
            }
        }
    }

    private func armWaitingEscalationTimer() {
        waitingEscalationTask?.cancel()
        let timeout = waitingGraceTimeout
        waitingEscalationTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.isSceneActive else { return }
            guard case .waiting(let message, needsAttention: false) = self.state else { return }
            self.waitingEscalationTask = nil
            if !self.waitingRecoveryAttempted {
                self.waitingRecoveryAttempted = true
                self.beginStartSequence(attempt: 0)
            } else {
                self.state = .waiting(message, needsAttention: true)
            }
        }
    }

    private func retireActiveListener() {
        guard let active = listener else { return }
        listener = nil
        active.newConnectionHandler = nil
        if let previous = cancellingListener {
            previous.newConnectionHandler = nil
            previous.stateUpdateHandler = nil
            previous.cancel()
        }
        cancellingListener = active
        active.stateUpdateHandler = { [weak self, weak active] listenerState in
            guard case .cancelled = listenerState else { return }
            Task { @MainActor [weak self, weak active] in
                guard let self, let active, self.cancellingListener === active else { return }
                self.finishRetiringCancellingListener()
            }
        }
        active.cancel()
    }

    private func finishRetiringCancellingListener() {
        cancellingListener?.newConnectionHandler = nil
        cancellingListener?.stateUpdateHandler = nil
        cancellingListener = nil
        cancelFallbackTask?.cancel()
        cancelFallbackTask = nil
        if startAfterCancel {
            startAfterCancel = false
            let attempt = pendingBindAttempt
            pendingBindAttempt = 0
            bindListener(attempt: attempt)
        }
    }

    private func armCancelFallbackTimer() {
        guard cancelFallbackTask == nil, cancellingListener != nil, startAfterCancel else { return }
        let timeout = cancelFallbackTimeout
        cancelFallbackTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let stuck = self.cancellingListener else { return }
            stuck.cancel()
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let stillStuck = self.cancellingListener, stillStuck === stuck else { return }
            stillStuck.newConnectionHandler = nil
            stillStuck.stateUpdateHandler = nil
            stillStuck.cancel()
            self.cancellingListener = nil
            self.cancelFallbackTask = nil
            if self.startAfterCancel {
                self.startAfterCancel = false
                let attempt = self.pendingBindAttempt
                self.pendingBindAttempt = 0
                self.bindListener(attempt: attempt)
            }
        }
    }

    private func startPathMonitor() {
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                guard case .listening(let currentAddress, let port) = self.state else { return }
                let updatedAddress = Self.activeLANAddress()
                if updatedAddress != currentAddress {
                    self.state = .listening(address: updatedAddress, port: port)
                }
            }
        }
        monitor.start(queue: queue)
    }

    private func syncIdleTimerLease() {
        applicationResources?.setIdleTimerDisabled(!sseClients.isEmpty, for: idleTimerLeaseID)
    }

    private func teardownClientsAndMonitor() {
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        subscriptions.removeAll()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        broadcastScheduled = false
        lastBroadcastJSON = nil
        requestTimeouts.values.forEach { $0.cancel() }
        requestTimeouts.removeAll()
        let closing = Array(closingConnections.values)
        closingConnections.removeAll()
        for entry in closing {
            _ = entry.finished.markFinished()
            entry.task.cancel()
            entry.connection.stateUpdateHandler = nil
            entry.connection.cancel()
        }
        let connections = Array(activeConnections.values) + Array(sseClients.values)
        activeConnections.removeAll()
        sseClients.removeAll()
        syncIdleTimerLease()
        for connection in connections {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }

    private nonisolated static func isAddressInUse(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError, code == .EADDRINUSE {
            return true
        }
        if let posix = error as? POSIXError, posix.code == .EADDRINUSE {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EADDRINUSE)
    }

    deinit {
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        cancellingListener?.newConnectionHandler = nil
        cancellingListener?.stateUpdateHandler = nil
        cancellingListener?.cancel()
        cancelFallbackTask?.cancel()
        bindRetryTask?.cancel()
        waitingEscalationTask?.cancel()
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        keepaliveTask?.cancel()
        requestTimeouts.values.forEach { $0.cancel() }
        for entry in closingConnections.values {
            _ = entry.finished.markFinished()
            entry.task.cancel()
            entry.connection.cancel()
        }
        activeConnections.values.forEach { $0.cancel() }
        sseClients.values.forEach { $0.cancel() }
        let resources = applicationResources
        let leaseID = idleTimerLeaseID
        Task { @MainActor in
            resources?.setIdleTimerDisabled(false, for: leaseID)
        }
    }

    // MARK: - Connection Handling

    private func accept(_ connection: NWConnection) {
        guard activeConnections.count + sseClients.count < maxConcurrentConnections else {
            guard closingConnections.count < maxClosingConnections else {
                connection.cancel()
                return
            }
            connection.start(queue: queue)
            sendAndClose(connection, id: nil, status: "503 Service Unavailable",
                         contentType: "application/json",
                         body: Self.encodeError("Too many active control connections."))
            return
        }
        let id = UUID()
        activeConnections[id] = connection
        let timeout = requestTimeout
        requestTimeouts[id] = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.removeConnection(id)
        }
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
        requestTimeouts.removeValue(forKey: id)?.cancel()
        if let connection = activeConnections.removeValue(forKey: id) {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        if let connection = sseClients.removeValue(forKey: id) {
            syncIdleTimerLease()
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
            case .tooLarge(let message):
                Task { @MainActor in
                    self.sendAndClose(connection, id: id, status: "413 Payload Too Large",
                                      contentType: "application/json",
                                      body: Self.encodeError(message))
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

        case ("POST", "/api/v1/mute"):
            let payload: MuteRequest
            if request.body.isEmpty {
                payload = MuteRequest(muted: nil)
            } else {
                guard let decoded = try? JSONDecoder().decode(MuteRequest.self, from: request.body) else {
                    sendAndClose(connection, id: id, status: "400 Bad Request",
                                 contentType: "application/json",
                                 body: Self.encodeError("Expected JSON body {\"muted\": true|false} or {} to toggle."))
                    return
                }
                payload = decoded
            }
            if let muted = payload.muted {
                receiver.muted = muted
            } else {
                receiver.muted.toggle()
            }
            sendAndClose(connection, id: id, status: "200 OK",
                         contentType: "application/json", body: encodeStatusData())

        case (_, "/api/v1/status"), (_, "/api/v1/events"), (_, "/api/v1/cut"), (_, "/api/v1/black"), (_, "/api/v1/disconnect"), (_, "/api/v1/mute"):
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
        if let id {
            requestTimeouts.removeValue(forKey: id)?.cancel()
            activeConnections.removeValue(forKey: id)
        }
        connection.stateUpdateHandler = nil
        let closeID = id ?? UUID()
        let finished = DrainFlag()
        let sendSafetyTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if finished.markFinished() {
                self?.finishClosing(closeID)
            }
        }
        closingConnections[closeID] = (connection: connection, task: sendSafetyTask, finished: finished)
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if error != nil {
                if finished.markFinished() {
                    Task { @MainActor [weak self] in self?.finishClosing(closeID) }
                }
                return
            }
            // Drain incoming bytes until the peer closes (FIN) or a short grace
            // deadline expires so unread request bytes do not trigger a TCP RST
            // before the client reads the response (e.g. HTTP 413/503).
            Task { @MainActor [weak self] in
                guard let self, self.closingConnections[closeID] != nil, !finished.isFinished else { return }
                self.closingConnections[closeID]?.task.cancel()
                let graceTimeout = self.drainGraceTimeout
                let graceTask = Task { [weak self] in
                    do { try await Task.sleep(for: graceTimeout) } catch { return }
                    if finished.markFinished() {
                        self?.finishClosing(closeID)
                    }
                }
                self.closingConnections[closeID] = (connection: connection, task: graceTask, finished: finished)
                Self.drainUntilClose(connection, finished: finished) { [weak self] in
                    Task { @MainActor [weak self] in self?.finishClosing(closeID) }
                }
            }
        })
    }

    private func finishClosing(_ closeID: UUID) {
        guard let entry = closingConnections.removeValue(forKey: closeID) else { return }
        _ = entry.finished.markFinished()
        entry.task.cancel()
        entry.connection.stateUpdateHandler = nil
        entry.connection.cancel()
    }

    private nonisolated static func drainUntilClose(_ connection: NWConnection, finished: DrainFlag,
                                                    onDone: @escaping @Sendable () -> Void) {
        guard !finished.isFinished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, isComplete, error in
            guard !finished.isFinished else { return }
            if isComplete || error != nil {
                if finished.markFinished() {
                    onDone()
                }
            } else {
                Self.drainUntilClose(connection, finished: finished, onDone: onDone)
            }
        }
    }

    // MARK: - SSE

    private func upgradeToSSE(_ connection: NWConnection, id: UUID) {
        requestTimeouts.removeValue(forKey: id)?.cancel()
        activeConnections.removeValue(forKey: id)
        sseClients[id] = connection
        syncIdleTimerLease()
        let json = encodeStatusJSON()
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

    private struct MuteRequest: Decodable {
        let muted: Bool?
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
        case tooLarge(String)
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
            return .tooLarge("Request exceeds 8 KB limit.")
        }
        guard availableBody >= contentLength else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return .complete(HTTPRequest(method: method, path: path, body: body))
    }

    private final class DrainFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false

        var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        func markFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return false }
            finished = true
            return true
        }
    }

    // MARK: - Local LAN Address Enumeration

    static func activeLANAddress() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }

        var interfaces: [NetworkInterfaceAddress] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                     &hostBuffer, socklen_t(hostBuffer.count),
                                     nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            interfaces.append(NetworkInterfaceAddress(
                name: String(cString: current.pointee.ifa_name),
                address: String(cString: hostBuffer),
                flags: Int32(current.pointee.ifa_flags)
            ))
        }
        return selectLANAddress(from: interfaces)
    }

    static func selectLANAddress(from interfaces: [NetworkInterfaceAddress]) -> String? {
        let excludedPrefixes = ["awdl", "llw", "anpi", "bridge", "lo", "utun", "ipsec"]
        var candidates: [(priority: Int, ip: String)] = []
        for iface in interfaces {
            guard (iface.flags & IFF_UP) != 0,
                  (iface.flags & IFF_RUNNING) != 0,
                  (iface.flags & IFF_LOOPBACK) == 0,
                  (iface.flags & IFF_POINTOPOINT) == 0 else {
                continue
            }
            guard !iface.address.isEmpty,
                  iface.address != "0.0.0.0",
                  !iface.address.hasPrefix("169.254.") else {
                continue
            }
            if excludedPrefixes.contains(where: { iface.name.hasPrefix($0) }) {
                continue
            }
            let priority: Int
            if iface.name == "en0" { priority = 0 }
            else if iface.name == "en1" { priority = 1 }
            else if iface.name.hasPrefix("en") { priority = 2 }
            else { priority = 3 }
            candidates.append((priority, iface.address))
        }
        return candidates.sorted { $0.priority < $1.priority }.first?.ip
    }
}
