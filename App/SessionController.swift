import ActionModels
import AgentLoop
import AVFoundation
import Combine
import Foundation
import RunnerClient
import SonioxSpeech
import StardiveProtocol

/// One voice session: microphone and speech in, actions on the phone, Dynamic Island out.
@MainActor
final class SessionController: ObservableObject {
    typealias Phase = StardiveActivityAttributes.Phase

    enum Failure: Error, CustomStringConvertible {
        case microphoneDenied
        case noModelKey

        var description: String {
            switch self {
            case .microphoneDenied: "Microphone access was denied."
            case .noModelKey: "No model API key is stored on this iPhone."
            }
        }
    }

    static let shared = SessionController()

    @Published private(set) var isRunning = false
    @Published private(set) var phase: Phase = .listening
    @Published private(set) var label = "Idle"
    @Published private(set) var heard = ""
    @Published private(set) var utterances: [String] = []
    @Published private(set) var problem = ""
    @Published private(set) var level: Float = 0

    private let mic = MicCapture()
    /// Apple's on-device recogniser, used when no Soniox key is stored.
    private let appleSpeech = SpeechPipeline()
    private var usingAppleSpeech = false
    /// A test session takes its instructions from the debug server and recognises no speech.
    private var ignoresSpeech = false
    private let island = IslandController()
    private var recognizer: SonioxSpeechRecognizer?
    private var loop: AgentLoop?
    private var phone: RunnerClient?
    private var work: [Task<Void, Never>] = []
    private var meter: Timer?
    private var isStarting = false
    private var startedAt: Date?
    private var modelName = ""
    private var lastTask: TaskMetrics?
    private var log = SessionLog()

    private init() {
        NotificationCenter.default.addObserver(forName: .stardiveStopRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.stop() }
        }
        NotificationCenter.default.addObserver(forName: .stardiveCancelRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.loop?.cancelPendingConfirmation() }
        }
    }

    // MARK: - Lifecycle

    /// `listening: false` starts a test session: the microphone runs only to keep the app alive
    /// in the background, and nothing it picks up is recognised or sent anywhere.
    func start(listening: Bool = true) async {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        problem = ""
        utterances = []
        lastTask = nil
        log.add("session started")
        phase = .thinking
        label = "Starting"
        heard = ""
        await island.start(.init(phase: .thinking, label: "Starting", heard: ""))

        do {
            guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
            let model = try makeModel()
            let phone = try await connectRunner()
            self.phone = phone
            let loop = AgentLoop(phone: LoggedPhone(phone: phone, log: log), model: model)
            self.loop = loop
            modelName = model.name
            ignoresSpeech = !listening
            if listening {
                try await startListening()
            } else {
                try mic.start()
                log.add("test session: speech is not recognised")
            }
            follow(loop)
        } catch {
            problem = describe(error)
            await teardown()
            await island.end()
            label = "Idle"
            return
        }

        isRunning = true
        startedAt = .now
        if !island.lastError.isEmpty { problem = island.lastError }
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.level = self.audioStats.level
            }
        }
    }

    func stop() async {
        guard isRunning else { return }
        isRunning = false
        await teardown()
        level = 0
        label = "Idle"
        await island.end()
    }

    private func teardown() async {
        meter?.invalidate()
        meter = nil
        work.forEach { $0.cancel() }
        work = []
        mic.onAudio = nil
        mic.stop()
        appleSpeech.stop()
        usingAppleSpeech = false
        ignoresSpeech = false
        await loop?.stop()
        loop = nil
        phone = nil
        await recognizer?.stop()
        recognizer = nil
    }

    // MARK: - Parts

    /// With an OpenRouter key: DeepSeek V4.1 Flash, asked twice if it answers with nothing, then
    /// Terra on OpenAI's priority tier. Without one: Inkling on Cerebras, then Terra on GMI Cloud.
    private func makeModel() throws -> any ActionModel {
        let log = log
        func logged(_ model: ChatCompletionsActionModel) -> LoggedActionModel {
            LoggedActionModel(model: model, log: log)
        }
        let primary: (any ActionModel)?
        let secondary: (any ActionModel)?
        if let openRouter = SecretStore.get(.openrouter) {
            primary = RetryingActionModel(logged(.deepSeekFlash(apiKey: openRouter)))
            secondary = logged(.terraFast(apiKey: openRouter))
        } else {
            primary = SecretStore.get(.cerebras).map { RetryingActionModel(logged(.inkling(apiKey: $0))) }
            secondary = SecretStore.get(.gmi).map { logged(.terra(apiKey: $0)) }
        }
        switch (primary, secondary) {
        case let (primary?, secondary?): return FallbackActionModel(primary: primary, secondary: secondary)
        case let (model?, nil), let (nil, model?): return model
        case (nil, nil): throw Failure.noModelKey
        }
    }

    /// Uses the stored pairing with the on-phone runner, or asks the user to approve a new one.
    private func connectRunner() async throws -> RunnerClient {
        if let stored = SecretStore.get(.runner),
           let credentials = try? JSONDecoder().decode(RunnerCredentials.self, from: Data(stored.utf8)) {
            let client = RunnerClient(credentials: credentials)
            do {
                _ = try await client.call("device_info")
                return client
            } catch RunnerError.unauthorized {
                // The runner no longer knows this key; pair again below.
                SecretStore.remove(.runner)
            }
        }
        show(.confirming, "Pairing", heard: "Allow the pairing request notification from the runner.")
        let client = RunnerClient(credentials: nil)
        let credentials = try await client.pair(clientName: "Stardive")
        SecretStore.set(String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self), for: .runner)
        show(.thinking, "Starting", heard: "")
        return client
    }

    private func startListening() async throws {
        guard let key = SecretStore.get(.soniox) else {
            try await SpeechPipeline.requestPermissions()
            appleSpeech.onPartial = { [weak self] text in
                Task { @MainActor in self?.receive(.partial(text)) }
            }
            appleSpeech.onUtterance = { [weak self] text in
                Task { @MainActor in self?.receive(.utterance(text)) }
            }
            try appleSpeech.start()
            usingAppleSpeech = true
            return
        }
        let recognizer = SonioxSpeechRecognizer(apiKey: key)
        self.recognizer = recognizer
        work.append(Task { [weak self] in
            for await event in recognizer.events {
                self?.receive(event)
            }
        })
        try await recognizer.start(sampleRate: MicCapture.outputSampleRate)
        mic.onAudio = { [recognizer] audio in recognizer.append(pcm16: audio) }
        try mic.start()
    }

    private func follow(_ loop: AgentLoop) {
        work.append(Task { [weak self] in
            for await status in loop.statuses {
                self?.apply(status)
            }
        })
        work.append(Task { [weak self] in
            for await metrics in loop.metrics {
                self?.lastTask = metrics
                let early = metrics.startedEarlyBy > 0
                    ? String(format: ", started %.2f s before the sentence ended (%d early calls)", metrics.startedEarlyBy, metrics.earlyModelCalls)
                    : ""
                self?.log.add("task \(metrics.outcome): \(metrics.actions) actions, \(metrics.modelCalls) model calls, \(String(format: "%.2f", metrics.totalTime)) s after the sentence\(early)")
            }
        })
    }

    // MARK: - Events

    private func receive(_ event: SpeechEvent) {
        guard let loop else { return }
        switch event {
        case .partial(let text):
            if phase == .listening { show(.listening, "Listening", heard: text) }
            Task { await loop.handle(partial: text) }
        case .utterance(let text):
            utterances.append(text)
            log.add("heard: \(text)")
            Task { await loop.handle(utterance: text) }
        case .failed(let reason):
            log.add("speech failed: \(reason)")
            problem = reason
        }
    }

    /// Sends text through the loop as if it had been spoken. For tests.
    func inject(utterance text: String) async {
        guard let loop, !text.isEmpty else { return }
        utterances.append(text)
        log.add("injected: \(text)")
        await loop.handle(utterance: text)
    }

    /// Sends an unfinished transcript through the loop as if the user were still speaking. For tests.
    func inject(partial text: String) async {
        guard let loop, !text.isEmpty else { return }
        if phase == .listening { show(.listening, "Listening", heard: text) }
        await loop.handle(partial: text)
    }

    /// What the session sees on the phone right now: the numbered element list the model would
    /// get, and how long the read took. For tests.
    func look() async -> [String: Any] {
        guard let phone else { return ["error": "no session is running"] }
        let began = Date()
        do {
            let seen = try await phone.observe(includeImage: true)
            return [
                "took_ms": Int(Date().timeIntervalSince(began) * 1000),
                "app": seen.appBundleID,
                "size": [seen.width, seen.height],
                "image_bytes": seen.jpeg?.count ?? 0,
                "elements": seen.elements.map { "\($0.index) \($0.kind) \"\($0.label)\" at \(Int($0.x + $0.width / 2)),\(Int($0.y + $0.height / 2))" },
            ]
        } catch {
            return ["error": String(describing: error)]
        }
    }

    func cancelConfirmation() async {
        await loop?.cancelPendingConfirmation()
    }

    private func apply(_ status: AgentStatus) {
        let phase = Phase(rawValue: status.phase.rawValue) ?? .listening
        let detail = status.detail.isEmpty ? (utterances.last ?? "") : status.detail
        show(phase, status.label, heard: detail, countdown: status.countdown.map { Int($0.rounded(.up)) })
    }

    private func show(_ phase: Phase, _ label: String, heard: String, countdown: Int? = nil) {
        self.phase = phase
        self.label = label
        self.heard = heard
        island.set(.init(phase: phase, label: label, heard: heard, countdown: countdown))
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    // MARK: - Status

    private var audioStats: (buffers: Int, level: Float) {
        usingAppleSpeech ? appleSpeech.audioStats : mic.stats
    }

    /// A snapshot for the debug server and for tests.
    func status() -> [String: Any] {
        let audio = audioStats
        var result: [String: Any] = [
            "running": isRunning,
            "phase": phase.rawValue,
            "label": label,
            "heard": heard,
            "utterances": utterances,
            "problem": problem,
            "audio_buffers": audio.buffers,
            "audio_level": audio.level,
            "model": modelName,
            "speech": ignoresSpeech ? "off" : usingAppleSpeech ? "apple" : "soniox",
            "island_showing": island.isShowing,
            "island_updates": island.updatesSent,
            "island_error": island.lastError,
            "uptime_s": startedAt.map { Date.now.timeIntervalSince($0) } ?? 0,
            "app_state": AppState.current,
            "secrets": SecretStore.present,
            "log": log.recent,
        ]
        if let task = lastTask {
            result["last_task"] = [
                "instruction": task.instruction,
                "outcome": "\(task.outcome)",
                "first_action_emitted_s": task.firstActionEmittedAfter ?? -1,
                "first_action_performed_s": task.firstActionPerformedAfter ?? -1,
                "model_calls": task.modelCalls,
                "early_model_calls": task.earlyModelCalls,
                "started_early_by_s": task.startedEarlyBy,
                "actions": task.actions,
                "total_s": task.totalTime,
                "model_first_action_ms": task.modelTimings.map(\.firstActionMs),
                "model_first_token_ms": task.modelTimings.map(\.firstTokenMs),
            ] as [String: Any]
        }
        return result
    }
}
