import Foundation

/// Inspect PCM16 little-endian without retaining microphone audio in diagnostics.
nonisolated struct TranslationPCMStatistics {
    private(set) var bytes = 0
    private(set) var samples = 0
    private(set) var peak = 0
    private var energy = 0.0

    var durationMs: Int { samples * 1_000 / 16_000 }
    var rms: Double { samples > 0 ? sqrt(energy / Double(samples)) : 0 }

    mutating func append(_ pcm: Data) {
        bytes += pcm.count
        pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for index in 0..<(raw.count / 2) {
                let bits = UInt16(raw[index * 2]) | (UInt16(raw[index * 2 + 1]) << 8)
                let sample = Int(Int16(bitPattern: bits))
                peak = max(peak, abs(sample))
                energy += Double(sample) * Double(sample)
                samples += 1
            }
        }
    }

    var detail: String {
        "pcmBytes=\(bytes) durationMs=\(durationMs) peak=\(peak) rms=\(String(format: "%.1f", rms)) sampleRate=16000 channels=1"
    }
}

/// Prevents a permanently unavailable microphone from causing a restart loop.
struct TranslationCaptureRecoveryState {
    private var restarts: [TimeInterval] = []

    mutating func allowRestart(now: TimeInterval) -> Bool {
        restarts.removeAll { now - $0 >= 30 }
        guard restarts.count < 3 else { return false }
        restarts.append(now)
        return true
    }
}

/// Glasses capture must not be muted by phone TTS. Retain speech until local
/// recording (including Gen1 tail draining) ends; text can still update live.
struct TranslationDeferredSpeechQueue {
    enum Disposition: Equatable { case deferred, playNow, discarded, overflow }
    private enum Phase: Equatable { case holding, released, cancelled }
    private var phase: Phase = .cancelled
    private(set) var chunks: [Data] = []
    private(set) var byteCount = 0
    private(set) var overflowed = false
    static let maxBytes = 16_000_000
    static let maxChunks = 4_096

    mutating func begin() {
        cancel()
        phase = .holding
    }

    mutating func receive(_ data: Data) -> Disposition {
        guard !data.isEmpty, data.count.isMultiple(of: 2) else { return .discarded }
        switch phase {
        case .cancelled: return .discarded
        case .released: return overflowed ? .overflow : .playNow
        case .holding:
            // Once full, keep a contiguous prefix; never play gaps or affect PCM upload.
            guard !overflowed, chunks.count < Self.maxChunks,
                  data.count <= Self.maxBytes, byteCount <= Self.maxBytes - data.count else {
                overflowed = true
                return .overflow
            }
            chunks.append(data)
            byteCount += data.count
            return .deferred
        }
    }

    mutating func release() -> [Data] {
        guard phase == .holding else { return [] }
        phase = .released
        let result = chunks
        chunks.removeAll()
        byteCount = 0
        return result
    }

    mutating func cancel() {
        phase = .cancelled
        chunks.removeAll()
        byteCount = 0
        overflowed = false
    }
}

/// Invalidates asynchronous URL lookups and socket callbacks when a session closes.
struct TranslationConnectionAttempt {
    private(set) var current: UInt64 = 0
    private var active = false
    private(set) var isConnecting = false

    mutating func begin() -> UInt64 {
        current &+= 1
        active = true
        isConnecting = true
        return current
    }

    mutating func cancel() {
        current &+= 1
        active = false
        isConnecting = false
    }

    mutating func finishConnecting(_ attempt: UInt64) {
        guard isCurrent(attempt) else { return }
        isConnecting = false
    }

    func isCurrent(_ attempt: UInt64) -> Bool {
        active && current == attempt
    }
}

/// Local recording intent survives repeated server ready/turn-completed events.
struct TranslationAudioInputState {
    private(set) var recording = false
    private var backendProcessing = false
    private var lastStopAt: Date = .distantPast
    private struct Playback {
        let suppressesInput: Bool
        let deadline: Date
    }
    private var playbackBuffers: [UInt64: Playback] = [:]
    private var nextPlaybackID: UInt64 = 0
    private var scheduledPlaybackEnd: Date = .distantPast
    private var playbackSuppressesInput: Bool { playbackBuffers.values.contains { $0.suppressesInput } }
    private var playbackGuardUntil: Date = .distantPast

    var hasScheduledPlayback: Bool { !playbackBuffers.isEmpty }

    func canSendAudio(opened: Bool, ready: Bool, now: Date = Date()) -> Bool {
        opened && ready && recording && !backendProcessing &&
            !playbackSuppressesInput && now >= playbackGuardUntil
    }

    var diagnosticDetail: String {
        "backendBusy=\(backendProcessing) playbackBuffers=\(playbackBuffers.count) playbackSuppressesInput=\(playbackSuppressesInput) playbackGuardMs=\(Int(max(0, playbackGuardUntil.timeIntervalSinceNow) * 1_000))"
    }

    static func shouldSuppressPlayback(phoneMicrophone: Bool, bluetoothOutput: Bool) -> Bool {
        // Phone mic and glasses media output use separate devices. Speaker output
        // can feed its translated speech back into the microphone and stays gated.
        !(phoneMicrophone && bluetoothOutput)
    }

    @discardableResult
    mutating func playbackScheduled(duration: TimeInterval, suppressesInput: Bool = true,
                                   now: Date) -> UInt64 {
        nextPlaybackID &+= 1
        scheduledPlaybackEnd = max(now, scheduledPlaybackEnd).addingTimeInterval(max(0, duration))
        playbackBuffers[nextPlaybackID] = Playback(suppressesInput: suppressesInput,
                                                   deadline: scheduledPlaybackEnd.addingTimeInterval(3))
        return nextPlaybackID
    }

    func hasExpiredPlayback(now: Date) -> Bool {
        playbackBuffers.values.contains { now >= $0.deadline }
    }

    mutating func playbackCompleted(_ id: UInt64, now: Date) {
        guard let finished = playbackBuffers.removeValue(forKey: id) else { return }
        if finished.suppressesInput && !playbackSuppressesInput {
            playbackGuardUntil = now.addingTimeInterval(0.5)
        }
        if playbackBuffers.isEmpty { scheduledPlaybackEnd = .distantPast }
    }

    mutating func playbackCancelled(now: Date) {
        if playbackSuppressesInput { playbackGuardUntil = now.addingTimeInterval(0.5) }
        playbackBuffers.removeAll()
        scheduledPlaybackEnd = .distantPast
    }

    mutating func start(opened: Bool, ready: Bool, now: Date) -> Bool {
        guard opened, ready else { return false }
        if recording { return !backendProcessing }
        guard now.timeIntervalSince(lastStopAt) >= 0.3 else { return false }
        recording = true
        backendProcessing = false
        return true
    }

    mutating func stop(now: Date) {
        recording = false
        backendProcessing = false
        lastStopAt = now
    }

    mutating func serviceReady() {
        backendProcessing = false
    }

    mutating func beginBackendProcessing() {
        backendProcessing = true
    }

    mutating func backendTurnFinished() {
        backendProcessing = false
    }

    mutating func close() {
        let nextID = nextPlaybackID
        self = Self()
        nextPlaybackID = nextID
    }
}

/// End local capture before ending the service task, so VAD and TTS can finish.
/// All clocks use uptime; incoming results cannot extend the absolute deadline.
struct TranslationFinishState {
    enum Action: Equatable { case wait, sendSilence, stop(timedOut: Bool) }
    static let timeout: TimeInterval = 15
    static let silenceChunkBytes = 3_200 // 100ms of PCM16 / 16kHz / mono.
    private(set) var isFinishing = false
    private(set) var stopSent = false
    private var hasInput = false
    private var awaitingSpeech = false
    private var startedAt: TimeInterval = 0
    private var lastResultAt: TimeInterval = 0
    private var lastSilenceAt: TimeInterval = 0
    private var silenceRemaining = 0

    mutating func inputQueued() {
        guard !isFinishing, !stopSent else { return }
        if !hasInput { awaitingSpeech = true }
        hasInput = true
    }

    mutating func speechStarted(now: TimeInterval) {
        awaitingSpeech = true
        resultReceived(now: now)
    }

    mutating func resultReceived(now: TimeInterval) {
        lastResultAt = now
    }

    mutating func speechCompleted(now: TimeInterval) {
        awaitingSpeech = false
        resultReceived(now: now)
    }

    @discardableResult
    mutating func begin(now: TimeInterval) -> Bool {
        guard !isFinishing, !stopSent else { return false }
        isFinishing = true
        startedAt = now
        lastSilenceAt = now - 0.1
        silenceRemaining = hasInput ? 10 : 0
        return true
    }

    mutating func nextAction(now: TimeInterval, sendsPending: Bool) -> Action {
        guard isFinishing else { return .wait }
        if now - startedAt >= Self.timeout { return .stop(timedOut: true) }
        if !hasInput { return .stop(timedOut: false) }
        if silenceRemaining > 0 {
            guard !sendsPending, now - lastSilenceAt >= 0.099 else { return .wait }
            silenceRemaining -= 1
            lastSilenceAt = now
            return .sendSilence
        }
        // Final text may precede speech; only audio completion can end the wait.
        guard !awaitingSpeech, !sendsPending,
              now - max(lastResultAt, lastSilenceAt) >= 0.3 else { return .wait }
        return .stop(timedOut: false)
    }

    @discardableResult
    mutating func markStopSent() -> Bool {
        guard !stopSent else { return false }
        stopSent = true
        isFinishing = false
        silenceRemaining = 0
        return true
    }

    mutating func reset() { self = Self() }
}

/// One transport send at a time keeps stop after its PCM and bounds unsent audio.
/// Timestamps use system uptime, so wall-clock changes cannot mask a stalled send.
struct TranslationSocketSendQueue {
    enum Kind { case pcm, json(String) }
    struct Packet {
        let id: UInt64
        let kind: Kind
        let data: Data
        let queuedAt: TimeInterval
    }

    private(set) var packets: [Packet] = []
    private(set) var byteCount = 0
    private var nextID: UInt64 = 0
    private var sending = false
    static let maxPCMBytes = 160_000 // Five seconds of 16 kHz PCM16 mono.
    static let sendTimeout: TimeInterval = 15

    @discardableResult
    mutating func append(_ data: Data, kind: Kind, now: TimeInterval) -> Bool {
        guard packets.count < 128 else { return false }
        if case .pcm = kind {
            guard data.count <= Self.maxPCMBytes, byteCount <= Self.maxPCMBytes - data.count else { return false }
        }
        nextID &+= 1
        packets.append(Packet(id: nextID, kind: kind, data: data, queuedAt: now))
        byteCount += data.count
        return true
    }

    mutating func takeNext() -> Packet? {
        guard !sending, let packet = packets.first else { return nil }
        sending = true
        return packet
    }

    @discardableResult
    mutating func complete(_ id: UInt64) -> Bool {
        guard sending, packets.first?.id == id else { return false }
        byteCount -= packets.removeFirst().data.count
        sending = false
        return true
    }

    func oldestAge(now: TimeInterval) -> TimeInterval {
        packets.first.map { max(0, now - $0.queuedAt) } ?? 0
    }

    mutating func reset() {
        packets.removeAll()
        byteCount = 0
        sending = false
    }
}

/// A missing classic Bluetooth route must not silently play translation on phone.
struct TranslationGlassesPlaybackQueue {
    private(set) var chunks: [Data] = []
    private(set) var byteCount = 0
    private var waitingSince: TimeInterval?
    static let timeout: TimeInterval = 10

    mutating func append(_ data: Data, now: TimeInterval) -> Bool {
        guard chunks.count < 24, data.count <= 2_000_000,
              byteCount <= 2_000_000 - data.count else { return false }
        if waitingSince == nil { waitingSince = now }
        chunks.append(data)
        byteCount += data.count
        return true
    }

    mutating func removeFirst() {
        guard !chunks.isEmpty else { return }
        byteCount -= chunks.removeFirst().count
        if chunks.isEmpty { waitingSince = nil }
    }

    func timedOut(now: TimeInterval) -> Bool {
        waitingSince.map { now - $0 >= Self.timeout } ?? false
    }

    mutating func reset() { self = Self() }
}

/// Prevents duplicate ready events, stale ACKs and timeout tasks from opening a mic twice.
struct TranslationGlassesRecordingState {
    enum Phase: Equatable { case idle, waitingForSocket, waitingForDevice, recording, draining }
    private(set) var phase: Phase = .idle

    var shouldSendStart: Bool { phase == .waitingForSocket }
    var isWaitingForDevice: Bool { phase == .waitingForDevice }
    var hasSentCommand: Bool { [.waitingForDevice, .recording, .draining].contains(phase) }
    var acceptsAudio: Bool { phase == .recording || phase == .draining }

    mutating func begin() { phase = .waitingForSocket }

    @discardableResult
    mutating func commandSent() -> Bool {
        guard shouldSendStart else { return false }
        phase = .waitingForDevice
        return true
    }

    @discardableResult
    mutating func confirmStarted() -> Bool {
        guard phase == .waitingForDevice else { return false }
        phase = .recording
        return true
    }

    mutating func drain() {
        guard phase == .recording else { return }
        phase = .draining
    }

    mutating func reset() { phase = .idle }
}

/// One monotonic monitor per stop request; DATA extends only the idle deadline.
/// A control ACK confirms the command, never the end of the audio stream.
struct TranslationGlassesStopState {
    enum Action: Equatable { case wait, retryStop, drainedWithoutEnd, timedOut }
    static let idleTimeout: TimeInterval = 5
    static let retryDelay: TimeInterval = 8
    static let hardTimeout: TimeInterval = 45
    private(set) var startedAt: TimeInterval?
    private(set) var lastDataAt: TimeInterval?
    private(set) var acknowledged = false
    private(set) var retried = false

    mutating func begin(now: TimeInterval) {
        self = Self()
        startedAt = now
        lastDataAt = now
    }

    mutating func receivedData(now: TimeInterval) {
        guard startedAt != nil else { return }
        lastDataAt = now
    }

    mutating func acknowledge() {
        guard startedAt != nil else { return }
        acknowledged = true
    }

    mutating func nextAction(now: TimeInterval) -> Action {
        guard let startedAt, let lastDataAt else { return .wait }
        if now - startedAt >= Self.hardTimeout { return .timedOut }
        if now - lastDataAt >= Self.idleTimeout { return .drainedWithoutEnd }
        if !acknowledged, !retried, now - startedAt >= Self.retryDelay {
            retried = true
            return .retryStop
        }
        return .wait
    }

    mutating func reset() { self = Self() }
}

/// Aggregate timing only; no audio or transcripts retained.
nonisolated struct TranslationAudioTiming {
    private(set) var count = 0
    private(set) var firstAt: TimeInterval?
    private(set) var lastAt: TimeInterval?
    private(set) var maxInterval: TimeInterval = 0
    private(set) var maxDelay: TimeInterval = 0
    private(set) var totalDelay: TimeInterval = 0

    mutating func record(at: TimeInterval, delay: TimeInterval) {
        if let lastAt { maxInterval = max(maxInterval, max(0, at - lastAt)) }
        if firstAt == nil { firstAt = at }
        lastAt = at
        count += 1
        let boundedDelay = max(0, delay)
        maxDelay = max(maxDelay, boundedDelay)
        totalDelay += boundedDelay
    }

    var detail: String {
        let span = max(0, (lastAt ?? 0) - (firstAt ?? 0))
        let mean = count > 0 ? totalDelay / Double(count) : 0
        return "count=\(count) spanMs=\(Int(span * 1000)) maxIntervalMs=\(Int(maxInterval * 1000)) meanDelayMs=\(String(format: "%.2f", mean * 1000)) maxDelayMs=\(String(format: "%.2f", maxDelay * 1000))"
    }
}


/// Startup retries are restricted to URL lookup, before a microphone can start.
struct TranslationConnectionStartup {
    enum Stage: String {
        case inactive
        case fetchingURL = "fetching-url"
        case connectingSocket = "connecting-socket"
        case waitingForReady = "waiting-service-ready"
        case ready
    }

    static let totalTimeout: TimeInterval = 30
    static let lookupTimeout: TimeInterval = 8
    static let socketReadyTimeout: TimeInterval = 10
    static let retryDelay: TimeInterval = 0.5
    static let maximumLookups = 2
    private(set) var stage: Stage = .inactive
    private(set) var startedAt: TimeInterval?
    private(set) var socketStartedAt: TimeInterval?
    private(set) var lookupCount = 0

    mutating func begin(now: TimeInterval) {
        self = Self()
        startedAt = now
        stage = .fetchingURL
    }

    mutating func beginLookup() -> Int {
        lookupCount += 1
        stage = .fetchingURL
        return lookupCount
    }

    mutating func socketRequested(now: TimeInterval) {
        socketStartedAt = now
        stage = .connectingSocket
    }

    mutating func serverConnected() {
        guard stage == .connectingSocket else { return }
        stage = .waitingForReady
    }

    mutating func finish() { stage = .ready }
    mutating func reset() { self = Self() }

    func timedOut(now: TimeInterval) -> Bool {
        guard stage != .inactive, stage != .ready, let startedAt else { return false }
        return now - startedAt >= Self.totalTimeout
            || socketStartedAt.map { now - $0 >= Self.socketReadyTimeout } == true
    }

    func shouldRetryLookup(networkErrorCode: Int?, now: TimeInterval) -> Bool {
        guard stage == .fetchingURL, lookupCount < Self.maximumLookups,
              let startedAt,
              Self.totalTimeout - (now - startedAt)
                >= Self.lookupTimeout + Self.retryDelay + Self.socketReadyTimeout else { return false }
        return Self.isRetryableLookupError(networkErrorCode)
    }

    static func isRetryableLookupError(_ code: Int?) -> Bool {
        // URL transport failures only. Cancellation, HTTP/auth/business errors,
        // certificate errors and invalid responses must not be retried here.
        guard let code else { return false }
        return [-1001, -1003, -1004, -1005, -1006, -1009].contains(code)
    }
}

/// Backend closes an application session after 60 seconds without activity.
/// Control-frame pongs do not establish that its application session is alive.
struct TranslationServiceIdlePolicy {
    static let backendIdleTimeout: TimeInterval = 60
    static let reuseWindow: TimeInterval = 50
    private(set) var lastActivityAt: TimeInterval?

    mutating func activity(now: TimeInterval) { lastActivityAt = now }
    mutating func reset() { lastActivityAt = nil }
    func isFresh(now: TimeInterval) -> Bool {
        guard let lastActivityAt else { return false }
        return now - lastActivityAt < Self.reuseWindow
    }
}
