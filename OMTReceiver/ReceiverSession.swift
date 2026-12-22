import AVFoundation
import Combine
import Foundation
import OSLog
import UIKit

enum ReceiverProgram: Equatable, Sendable {
    enum HoldReason: Equatable, Sendable {
        case connectionLost(String)
        case playbackError(String)
        case audioUnavailable(String)

        var message: String {
            switch self {
            case .connectionLost(let detail), .playbackError(let detail), .audioUnavailable(let detail):
                return detail
            }
        }
    }

    struct SuspendReason: OptionSet, Equatable, Sendable {
        let rawValue: UInt8
        static let background = SuspendReason(rawValue: 1 << 0)
        static let audioInterruption = SuspendReason(rawValue: 1 << 1)
        static let manualResumeRequired = SuspendReason(rawValue: 1 << 2)
    }

    case offAir
    case black
    case connecting(OMTSource)
    case onAir(OMTSource)
    case holding(OMTSource, HoldReason)
    case suspended(OMTSource, SuspendReason)

    var source: OMTSource? {
        switch self {
        case .offAir, .black: return nil
        case .connecting(let source), .onAir(let source), .holding(let source, _), .suspended(let source, _):
            return source
        }
    }

    var isOffAir: Bool {
        if case .offAir = self { return true }
        return false
    }

    var isBlack: Bool {
        if case .black = self { return true }
        return false
    }

    var isOnAir: Bool {
        if case .onAir = self { return true }
        return false
    }

    var keepsIdleTimerDisabled: Bool {
        switch self {
        case .black, .connecting, .onAir, .holding: return true
        case .offAir, .suspended: return false
        }
    }

    var holdReason: HoldReason? {
        if case .holding(_, let reason) = self { return reason }
        return nil
    }

    var holdMessage: String? { holdReason?.message }

    var benchmarkPhase: String {
        switch self {
        case .offAir: return "idle"
        case .black: return "black"
        case .connecting: return "connecting"
        case .onAir: return "playing"
        case .holding: return "reconnecting"
        case .suspended: return "suspended"
        }
    }

    var apiState: String {
        switch self {
        case .offAir: return "offAir"
        case .black: return "black"
        case .connecting: return "connecting"
        case .onAir: return "onAir"
        case .holding: return "holding"
        case .suspended: return "suspended"
        }
    }

    var statusText: String {
        switch self {
        case .offAir: return "Choose an OMT source"
        case .black: return "Black (clean feed)"
        case .connecting: return "Connecting…"
        case .onAir: return "On Air"
        case .holding: return "Holding · reconnecting…"
        case .suspended(_, let reason):
            return reason.contains(.manualResumeRequired)
                ? "Audio was interrupted · choose Reconnect to resume"
                : "Playback suspended"
        }
    }

    func canStartAttempt(for source: OMTSource) -> Bool {
        switch self {
        case .connecting(let current), .holding(let current, _):
            return current.id == source.id
        case .offAir, .black, .onAir, .suspended:
            return false
        }
    }
}

enum ReceiverPresentation: Equatable, Sendable {
    case cleanFeed
    case panel
    case manualEntry
    case information
}

/// A single independently owned receive/playback pipeline representing the
/// clean-feed program bus and its explicit presentation state.
@MainActor
final class ReceiverSession: ObservableObject {
    private enum AttemptState {
        case idle
        case waitingToRetry(attempt: UUID, retryTask: Task<Void, Never>)
        case activating(attempt: UUID, lease: UUID, task: Task<Void, Never>)
        case running(attempt: UUID, lease: UUID, connection: OMTConnection, ingress: ReceiverIngress, metricsTask: Task<Void, Never>)

        var activeConnection: OMTConnection? {
            if case .running(_, _, let connection, _, _) = self { return connection }
            return nil
        }
    }

    @Published private(set) var playback = ReceiverPlayback()
    private let benchmark = ReceiverBenchmark.makeIfRequested()
    private var benchmarkStarted = false
    private let applicationResources: ReceiverApplicationResources
    private let busID = UUID()
    private let logger = Logger(subsystem: "com.suku.OMTReceiver", category: "ReceiverSession")
    private var attemptState: AttemptState = .idle
    private var releaseTask: Task<Void, Never>?
    private var tallyRetirementTask: Task<Void, Never>?

    @Published private(set) var program: ReceiverProgram = .offAir {
        didSet {
            benchmark?.setPhase(program.benchmarkPhase)
            applicationResources.setIdleTimerDisabled(program.keepsIdleTimerDisabled, for: busID)
        }
    }
    /// Explicit UI surface state. Invariant: `.cleanFeed` is only valid when `!program.isOffAir`.
    @Published private(set) var presentation: ReceiverPresentation = .panel
    @Published private(set) var statistics = ""
    @Published private(set) var isInterlaced = false
    @Published var fieldOrder: ReceiverFieldOrder = .topFirst {
        didSet {
            guard fieldOrder != oldValue, program.source != nil else { return }
            reconnect(dismissPanel: false)
        }
    }
    @Published var diagnosticsVisible = false
    @Published var muted = false {
        didSet { playback.setMuted(muted) }
    }
    @Published var quality: OMTQuality = .default {
        didSet { attemptState.activeConnection?.sendQuality(quality) }
    }

    private var retryCount = 0
    private var notificationObservers: [NSObjectProtocol] = []
    private var framesReceived = 0
    private var ingressSkipped = 0
    private var bytesReceived = 0
    private var metricsBegan = Date()
    private var lastInfo: VideoPlaybackInfo?

    init(applicationResources: ReceiverApplicationResources) {
        self.applicationResources = applicationResources
        observeAudioLifecycle()
    }

    func startBenchmarkIfRequested() {
        guard !benchmarkStarted, let benchmark else { return }
        benchmarkStarted = true
        cut(to: benchmark.configuration.source)
    }

    /// Cuts the program bus to `source` and transitions presentation to `.cleanFeed`.
    /// - Re-cutting the source already `.onAir` or `.connecting` leaves transport
    ///   untouched while still dismissing any open panel/modal to `.cleanFeed`.
    /// - Cutting while backgrounded updates the target source and clears any
    ///   stuck audio-interruption latch so foreground resume connects to it.
    /// - All other transitions (including same-source while `.holding`) retire
    ///   the current attempt (clearing tally first) and connect immediately.
    func cut(to source: OMTSource) {
        switch program {
        case .onAir(let current) where current.id == source.id:
            presentation = .cleanFeed
            return
        case .connecting(let current) where current.id == source.id:
            presentation = .cleanFeed
            return
        case .suspended(_, let reason) where reason.contains(.background):
            program = .suspended(source, [.background])
            presentation = .cleanFeed
            return
        default:
            break
        }
        retireAttempt(clearingTally: true)
        retryCount = 0
        isInterlaced = false
        statistics = ""
        program = .connecting(source)
        presentation = .cleanFeed
        beginAttempt()
    }

    func reconnect(dismissPanel: Bool = true) {
        guard let source = program.source else { return }
        if case .suspended(_, let reason) = program, reason.contains(.background) {
            program = .suspended(source, [.background])
            if dismissPanel { presentation = .cleanFeed }
            return
        }
        retireAttempt(clearingTally: true)
        retryCount = 0
        program = .connecting(source)
        if dismissPanel { presentation = .cleanFeed }
        beginAttempt()
    }

    func cutToBlack() {
        if program.isBlack {
            presentation = .cleanFeed
            return
        }
        retireAttempt(clearingTally: true)
        retryCount = 0
        isInterlaced = false
        statistics = ""
        program = .black
        presentation = .cleanFeed
    }

    func disconnect() {
        retireAttempt(clearingTally: true)
        isInterlaced = false
        statistics = ""
        program = .offAir
        presentation = .panel
    }

    func openPanel() {
        guard presentation == .cleanFeed else { return }
        presentation = .panel
    }

    func closePanel() {
        guard !program.isOffAir, presentation == .panel else { return }
        presentation = .cleanFeed
    }

    func openManualEntry() {
        guard presentation == .panel else { return }
        presentation = .manualEntry
    }

    func closeManualEntry() {
        guard presentation == .manualEntry else { return }
        presentation = .panel
    }

    func openInformation() {
        guard presentation == .panel else { return }
        presentation = .information
    }

    func closeInformation() {
        guard presentation == .information else { return }
        presentation = .panel
    }

    func suspend() {
        guard let source = program.source else { return }
        let existingReason: ReceiverProgram.SuspendReason
        if case .suspended(_, let reason) = program { existingReason = reason } else { existingReason = [] }
        retireAttempt(clearingTally: true)
        program = .suspended(source, existingReason.union(.background))
    }

    func resume() {
        guard case .suspended(let source, var reason) = program else { return }
        reason.remove(.background)
        if reason.isEmpty {
            program = .connecting(source)
            beginAttempt()
        } else {
            program = .suspended(source, reason)
        }
    }

    private func isActivating(attempt: UUID, lease: UUID) -> Bool {
        if case .activating(let currentAttempt, let currentLease, _) = attemptState {
            return currentAttempt == attempt && currentLease == lease
        }
        return false
    }

    private func isRunning(attempt: UUID) -> Bool {
        if case .running(let currentAttempt, _, _, _, _) = attemptState {
            return currentAttempt == attempt
        }
        return false
    }

    private func beginAttempt() {
        guard let source = program.source, program.canStartAttempt(for: source) else { return }
        switch attemptState {
        case .idle:
            break
        case .waitingToRetry(_, let retryTask):
            retryTask.cancel()
        case .activating, .running:
            return
        }
        let attempt = UUID()
        let lease = UUID()
        let resources = applicationResources
        let previousRelease = releaseTask
        let previousTally = tallyRetirementTask
        let task = Task { [weak self, resources] in
            if let previousTally { await previousTally.value }
            if let previousRelease { await previousRelease.value }
            guard !Task.isCancelled, self?.isActivating(attempt: attempt, lease: lease) == true,
                  self?.program.canStartAttempt(for: source) == true else {
                return
            }
            do {
                try Task.checkCancellation()
                try await resources.acquire(lease)
            } catch {
                await resources.release(lease)
                guard let self, self.isActivating(attempt: attempt, lease: lease) else { return }
                self.attemptState = .idle
                guard !(error is CancellationError) else { return }
                let reason = ReceiverProgram.HoldReason.audioUnavailable("Audio output could not start: \(error.localizedDescription)")
                self.program = .holding(source, reason)
                self.scheduleRetry(for: source, attempt: attempt)
                return
            }
            guard !Task.isCancelled, let self, self.isActivating(attempt: attempt, lease: lease),
                  self.program.canStartAttempt(for: source) else {
                await resources.release(lease)
                return
            }
            self.startTransport(source: source, attempt: attempt, lease: lease)
        }
        attemptState = .activating(attempt: attempt, lease: lease, task: task)
    }

    private func startTransport(source: OMTSource, attempt: UUID, lease: UUID) {
        // AVFoundation renderers belong to this connection attempt. A fresh
        // graph also recovers a media-services reset or an interrupted timebase.
        playback.onError = nil
        playback.onVideoPresented = nil
        benchmark?.beganAttempt()
        let nextPlayback = ReceiverPlayback(benchmark: benchmark, fieldOrder: fieldOrder)
        nextPlayback.setMuted(muted)
        nextPlayback.onError = { [weak self] error in
            self?.failed(.playbackError(error), attempt: attempt)
        }
        nextPlayback.onVideoPresented = { [weak self] info in
            guard let self, self.isRunning(attempt: attempt),
                  let currentSource = self.program.source else { return }
            self.lastInfo = info
            if self.isInterlaced != info.isInterlaced { self.isInterlaced = info.isInterlaced }
            if !self.program.isOnAir {
                self.program = .onAir(currentSource)
                self.retryCount = 0
            }
        }
        playback = nextPlayback
        framesReceived = 0
        ingressSkipped = 0
        bytesReceived = 0
        lastInfo = nil
        metricsBegan = Date()
        let inbox = ReceiverIngress { [weak self] packets, received, bytes, overflowed in
            guard let self, self.isRunning(attempt: attempt) else { return }
            if overflowed {
                self.failed(.playbackError("The audio receive queue overflowed. Check the source or network connection."), attempt: attempt)
                return
            }
            self.benchmark?.network(videoReceived: received, bytes: bytes, skipped: max(0, received - 1))
            self.framesReceived += received
            self.ingressSkipped += max(0, received - 1)
            self.bytesReceived += bytes
            for packet in packets {
                switch packet {
                case .video(let frame): self.playback.enqueue(video: frame)
                case .audio(let frame): self.playback.enqueue(audio: frame)
                case .metadata: break
                }
            }
        }
        let benchmark = benchmark
        let transport = OMTConnection(endpoint: source.endpoint, benchmark: benchmark, onPacket: { [weak inbox] packet in
            if case .audio(let frame) = packet { benchmark?.audioDelivered(frame.timestamp) }
            inbox?.submit(packet)
        }, onState: { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning(attempt: attempt) else { return }
                switch state {
                case .connecting, .connected: break
                case .failed(let error):
                    self.failed(.connectionLost(error), attempt: attempt)
                case .disconnected:
                    self.failed(.connectionLost("The source closed the connection."), attempt: attempt)
                }
            }
        })
        let metricsTask = makeMetricsTask(attempt: attempt)
        attemptState = .running(attempt: attempt, lease: lease, connection: transport, ingress: inbox, metricsTask: metricsTask)
        transport.sendQuality(quality)
        transport.setTally(program: true)
        transport.start()
    }

    private func failed(_ reason: ReceiverProgram.HoldReason, attempt: UUID) {
        guard isRunning(attempt: attempt), let source = program.source else { return }
        if case .suspended = program { return }
        benchmark?.failed(reason.message)
        logger.error("OMT receive attempt failed: \(reason.message, privacy: .public)")
        let clearingTally: Bool
        if case .playbackError = reason { clearingTally = true } else { clearingTally = false }
        retireAttempt(clearingTally: clearingTally)
        program = .holding(source, reason)
        scheduleRetry(for: source, attempt: UUID())
    }

    private func scheduleRetry(for source: OMTSource, attempt: UUID) {
        if case .waitingToRetry(_, let existing) = attemptState { existing.cancel() }
        retryCount = min(retryCount + 1, 5)
        let delay = min(1 << (retryCount - 1), 10)
        let retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self,
                  case .waitingToRetry(let scheduledAttempt, _) = self.attemptState, scheduledAttempt == attempt,
                  case .holding(let current, _) = self.program, current.id == source.id else { return }
            self.attemptState = .idle
            self.beginAttempt()
        }
        attemptState = .waitingToRetry(attempt: attempt, retryTask: retryTask)
    }

    private func retireAttempt(clearingTally: Bool) {
        let previous = attemptState
        attemptState = .idle
        playback.reset()
        switch previous {
        case .idle:
            break
        case .waitingToRetry(_, let retryTask):
            retryTask.cancel()
        case .activating(_, let lease, let task):
            task.cancel()
            releaseAudioLease(lease)
        case .running(_, let lease, let outgoing, let ingress, let metricsTask):
            metricsTask.cancel()
            ingress.invalidate()
            if clearingTally {
                let previousTally = tallyRetirementTask
                tallyRetirementTask = Task {
                    if let previousTally { await previousTally.value }
                    await outgoing.clearTallyAndStop()
                }
            } else {
                outgoing.stop()
            }
            releaseAudioLease(lease)
        }
    }

    private func releaseAudioLease(_ lease: UUID) {
        let resources = applicationResources
        let previousRelease = releaseTask
        releaseTask = Task {
            if let previousRelease { await previousRelease.value }
            await resources.release(lease)
        }
    }

    private func makeMetricsTask(attempt: UUID) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.isRunning(attempt: attempt) else { return }
                let elapsed = max(Date().timeIntervalSince(self.metricsBegan), 0.001)
                let mbps = Double(self.bytesReceived) * 8 / elapsed / 1_000_000
                if let info = self.lastInfo {
                    self.statistics = String(format: "%d × %d%@ · %.1f fps submitted · %.1f Mbps · %.2f ms decode · %d source frames skipped",
                        info.width, info.height, info.isInterlaced ? " interlaced" : "", Double(info.framesDecoded) / elapsed, mbps,
                        info.decodeMilliseconds, info.framesDropped + UInt64(self.ingressSkipped))
                } else {
                    self.statistics = String(format: "%.1f Mbps received · waiting for a supported video frame", mbps)
                }
            }
        }
    }

    /// An interruption can stop AVSampleBufferRenderSynchronizer without a
    /// background scene transition. Rebuild the same source after it ends rather
    /// than leaving a stopped timebase attached to a live socket.
    func audioInterruptionBegan() {
        guard let source = program.source else { return }
        let existingReason: ReceiverProgram.SuspendReason
        if case .suspended(_, let reason) = program { existingReason = reason } else { existingReason = [] }
        retireAttempt(clearingTally: true)
        program = .suspended(source, existingReason.union(.audioInterruption))
    }

    func audioInterruptionEnded(shouldResume: Bool) {
        guard case .suspended(let source, var reason) = program,
              reason.contains(.audioInterruption) else { return }
        reason.remove(.audioInterruption)
        if !shouldResume { reason.insert(.manualResumeRequired) }
        if reason.isEmpty {
            program = .connecting(source)
            beginAttempt()
        } else {
            program = .suspended(source, reason)
        }
    }

    func audioServicesReset() {
        guard let source = program.source else { return }
        if case .suspended = program { return }
        retireAttempt(clearingTally: true)
        program = .connecting(source)
        beginAttempt()
    }

    private func observeAudioLifecycle() {
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] notification in
                let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
                let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if type == AVAudioSession.InterruptionType.began.rawValue {
                        self.audioInterruptionBegan()
                    } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                        self.audioInterruptionEnded(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
                    }
                }
            })
        notificationObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.audioServicesReset() }
            })
    }

    deinit {
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        var pendingLease: UUID?
        switch attemptState {
        case .idle:
            break
        case .waitingToRetry(_, let retryTask):
            retryTask.cancel()
        case .activating(_, let lease, let task):
            task.cancel()
            pendingLease = lease
        case .running(_, let lease, let connection, let ingress, let metricsTask):
            metricsTask.cancel()
            ingress.invalidate()
            connection.stop()
            pendingLease = lease
        }
        let resources = applicationResources
        let bus = busID
        let lease = pendingLease
        let previousRelease = releaseTask
        Task { @MainActor in
            resources.setIdleTimerDisabled(false, for: bus)
            if let lease {
                if let previousRelease { await previousRelease.value }
                await resources.release(lease)
            }
        }
    }
}

/// Coalesces delivery to the main actor. A busy UI cannot accumulate one Task
/// per network packet. Audio overflow is reported instead of losing samples.
private final class ReceiverIngress: @unchecked Sendable {
    typealias Delivery = @MainActor ([OMTPacket], Int, Int, Bool) -> Void
    private let lock = NSLock()
    private let delivery: Delivery
    private var audio: [OMTPacket] = []
    private var video: OMTPacket?
    private var videoCount = 0
    private var bytes = 0
    private var overflowed = false
    private var scheduled = false
    private var valid = true

    init(delivery: @escaping Delivery) { self.delivery = delivery }

    func submit(_ packet: OMTPacket) {
        lock.lock()
        guard valid else { lock.unlock(); return }
        switch packet {
        case .video(let frame):
            video = packet; videoCount += 1; bytes += frame.payload.count
        case .audio(let frame):
            bytes += frame.payload.count
            if audio.count < 16 { audio.append(packet) } else { overflowed = true }
        case .metadata: break
        }
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if needsSchedule {
            DispatchQueue.main.async { [weak self] in self?.drain() }
        }
    }

    func invalidate() {
        lock.lock(); valid = false; audio.removeAll(); video = nil; lock.unlock()
    }

    @MainActor private func drain() {
        lock.lock()
        guard valid else { scheduled = false; lock.unlock(); return }
        var packets = audio
        if let video { packets.append(video) }
        let count = videoCount, receivedBytes = bytes, overflow = overflowed
        audio.removeAll(keepingCapacity: true); video = nil
        videoCount = 0; bytes = 0; overflowed = false; scheduled = false
        lock.unlock()
        delivery(packets, count, receivedBytes, overflow)
    }
}
