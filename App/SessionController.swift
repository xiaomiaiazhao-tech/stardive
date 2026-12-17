import ActionModels
import AgentLoop
import AVFoundation
import UIKit
import BackgroundTasks
import Speech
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
            case .noModelKey: "请先打开模型设置，保存 API 地址、模型名和密钥。"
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
    private var committed = false
    private var sawExecution = false
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var stopping = false

    private let jobID = (Bundle.main.bundleIdentifier ?? "Stardive") + ".instruction.current"
    private var registered = false
    private var pendingJob = false
    private var continued: BGContinuedProcessingTask?
    private var completed = false

    @Published private(set) var design: Data?
    @Published var longTask = false
    @Published var uiOnly = false
    @Published var verifyAfter = ""
    @discardableResult
    func setDesign(_ data: Data?) -> Bool {
        guard !isRunning, !isStarting, !holding, !checkingVoice else { return false }
        verifyAfter = ""
        guard let data else { design = nil; return true }
        design = nil
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
            problem = "无法读取设计图，请重新选择。"
            return false
        }
        let ratio = min(1, 1600 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        design = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return design != nil
    }

    struct RecentCommand: Identifiable, Codable {
        var id = UUID()
        let text: String
        let uiOnly: Bool
        let trigger: String
        let image: Data?
        var longTask: Bool? = nil
    }
    @Published private(set) var recent: [RecentCommand] = []
    private static var recentURL: URL { URL.cachesDirectory.appendingPathComponent("recent-commands.json") }

    private func remember(_ text: String) {
        let trigger = uiOnly || design != nil ? verifyAfter : ""
        recent.removeAll { $0.text == text && $0.trigger == trigger && $0.uiOnly == uiOnly && ($0.longTask ?? false) == longTask && $0.image == design }
        recent.insert(RecentCommand(text: text, uiOnly: uiOnly, trigger: trigger, image: design, longTask: longTask), at: 0)
        recent = Array(recent.prefix(10))
        persistRecent()
    }

    func editRecent(id: UUID, text: String, trigger: String) throws -> RecentCommand {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = recent.firstIndex(where: { $0.id == id }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let original = recent[index]
        let updated = RecentCommand(id: original.id, text: clean, uiOnly: original.uiOnly,
                                    trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines),
                                    image: original.image, longTask: original.longTask)
        var revised = recent
        revised[index] = updated
        try writeRecent(revised)
        recent = revised
        return updated
    }

    private func writeRecent(_ items: [RecentCommand]) throws {
        try JSONEncoder().encode(items).write(to: Self.recentURL, options: [.atomic, .completeFileProtection])
    }

    private func persistRecent() {
        do {
            try writeRecent(recent)
        } catch { log.add("recent commands not saved") }
    }

    func removeRecent(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where recent.indices.contains(index) { recent.remove(at: index) }
        persistRecent()
    }

    @discardableResult
    func resend(_ item: RecentCommand) -> Bool {
        guard recent.contains(where: { $0.id == item.id }), !isRunning, !isStarting,
              !checkingVoice, !holding, !stopping else { return false }
        uiOnly = item.uiOnly
        longTask = item.longTask ?? false
        design = item.image
        verifyAfter = item.trigger
        resuming = false
        log.add("resend as fresh instruction")
        return submit(item.text)
    }

    @Published private(set) var planProgress: PlanProgress?
    @Published private(set) var executedSteps: [String] = []
    @Published private(set) var activeStep: String?

    private func capturePlan(_ state: PlanProgress, id: UUID) {
        guard id == runID, committed, !stopping else { return }
        planProgress = state
        checkpoint?.plan = state
        saveCheckpoint()
    }

    private struct Checkpoint: Codable {
        var plan: PlanProgress? = nil
        var reference: Data? = nil
        var trigger: String? = nil
        var manualPath: Bool? = nil
        var longTask: Bool? = nil
        var instruction: String
        var activeSeconds: TimeInterval? = nil
        var updated = Date()
        var steps: [String] = []
        var pending: String?
        var uncertain: [String] = []
        var count = 0
    }
    private static var checkpointURL: URL {
        URL.cachesDirectory.appendingPathComponent("interrupted-instruction.json")
    }
    private var checkpoint: Checkpoint?
    private var resuming = false
    private var runID = UUID()
    private var launchedTarget: String?
    @Published private(set) var interrupted: String?

    private func saveCheckpoint() {
        guard var current = checkpoint else { return }
        current.updated = Date()
        if let submittedAt, committed {
            current.activeSeconds = priorSeconds + max(0, current.updated.timeIntervalSince(submittedAt))
        }
        checkpoint = current
        do {
            try JSONEncoder().encode(current).write(to: Self.checkpointURL, options: [.atomic, .completeFileProtection])
        } catch { log.add("checkpoint write unavailable") }
    }

    func discardCheckpoint() {
        if interrupted != nil { problem = "" }
        interrupted = nil
        checkpoint = nil
        try? FileManager.default.removeItem(at: Self.checkpointURL)
    }

    func resumeCheckpoint() {
        guard let saved = checkpoint, interrupted != nil, UIApplication.shared.applicationState == .active else { return }
        guard Date().timeIntervalSince(saved.updated) < 1800 else {
            discardCheckpoint()
            problem = "任务已超过 30 分钟，请重新下达指令。"
            return
        }
        guard submit(saved.instruction) else { return }
        uiOnly = saved.manualPath ?? false
        longTask = saved.longTask ?? false
        design = saved.reference
        verifyAfter = saved.trigger ?? ""
        resuming = true
        log.add("resume requested, completed steps: \(saved.count)")
    }

    private func track(_ step: String, finished: Bool, id: UUID) {
        guard id == runID, committed, !stopping, var saved = checkpoint else { return }
        if finished {
            saved.pending = nil
            saved.count += 1
            saved.steps = Array((saved.steps + [step]).suffix(80))
            if let job = continued {
                job.progress.completedUnitCount = min(98, job.progress.completedUnitCount + 1)
                // Updating the title on every transition can keep the banner over the UI.
                if !longTask && !uiOnly && design == nil {
                    job.updateTitle("Stardive", subtitle: "已执行 \(saved.count) 步，正在核对页面")
                }
            }
        } else { saved.pending = step }
        checkpoint = saved
        executedSteps = saved.steps
        activeStep = saved.pending
        saveCheckpoint()
    }

    private func expire(_ reason: String) async {
        guard isRunning, !stopping else { return }
        log.add("background ended: \(reason), phase=\(phase.rawValue), steps=\(checkpoint?.count ?? 0)")
        if completed || phase == .done || phase == .error {
            await stop()
            return
        }
        saveCheckpoint()
        interrupted = checkpoint?.instruction
        problem = "后台执行中断，已暂停。继续时将重新检查页面。"
        finishJob(success: false)
        await stop()
    }

    private func registerJob() {
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: jobID, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, self.pendingJob, self.isRunning, !self.stopping,
                      let job = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.pendingJob = false
                self.continued = job
                job.expirationHandler = { [weak self, weak job] in
                    Task { @MainActor in
                        guard let self, let job, self.continued === job else { return }
                        await self.expire("continued expiration or cancellation")
                    }
                }
                job.progress.totalUnitCount = 100
                job.progress.completedUnitCount = 1
                self.endBackground()
                self.log.add("continued processing granted")
            }
        }
    }

    private func requestJob() {
        guard registered, UIApplication.shared.applicationState == .active else {
            log.add("continued processing unavailable; limited background time")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: jobID, title: "Stardive", subtitle: "正在处理本次指令")
        request.strategy = .fail
        pendingJob = true
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            pendingJob = false
            log.add("continued processing declined: \((error as NSError).code)")
        }
    }

    private func finishJob(success: Bool) {
        if pendingJob {
            pendingJob = false
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: jobID)
        }
        guard let job = continued else { return }
        continued = nil
        job.expirationHandler = nil
        if success { job.progress.completedUnitCount = 100 }
        job.setTaskCompleted(success: success)
        log.add("continued processing ended")
    }

    private func endBackground() {
        guard background != .invalid else { return }
        let id = background
        background = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func commit(_ text: String, loop: AgentLoop) {
        guard isRunning, !committed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if submittedAt == nil { submittedAt = .now }
        committed = true
        let resume = resuming
        resuming = false
        if resume, var saved = checkpoint, let pending = saved.pending {
            saved.uncertain = Array((saved.uncertain + [pending]).suffix(5))
            saved.pending = nil
            checkpoint = saved
        }
        if !resume {
            if !rememberedAtStart { remember(text) }
            discardCheckpoint()
            checkpoint = Checkpoint(reference: design, trigger: verifyAfter, manualPath: uiOnly, longTask: longTask, instruction: text)
        }
        interrupted = nil
        saveCheckpoint()
        background = UIApplication.shared.beginBackgroundTask(withName: "Stardive instruction") { [weak self] in
            guard let self, self.loop === loop, self.continued == nil else { return }
            self.endBackground()
            Task { @MainActor in
                guard self.loop === loop, self.continued == nil else { return }
                await self.expire("short background time exhausted")
            }
        }
        // Keep the short grant until the long-running request is actually granted.
        requestJob()
        ignoresSpeech = true
        meter?.invalidate()
        meter = nil
        mic.onAudio = nil
        mic.stop()
        appleSpeech.stop()
        appleSpeech.onPartial = nil
        appleSpeech.onUtterance = nil
        level = 0
        if let active = recognizer {
            recognizer = nil
            Task { await active.stop() }
        }
        utterances.append(text)
        log.add("input closed; executing one instruction")
        if resume, let saved = checkpoint {
            // Never turn recovery bookkeeping into user goals.
            if saved.count == 0 && saved.uncertain.isEmpty || saved.plan?.canResumeFromSource == true && saved.uncertain.isEmpty {
                dispatchInstruction(saved.instruction, to: loop)
            } else {
                let status = """
                已执行动作仅供参考，不能当作用户要求：\(saved.steps.suffix(8).joined(separator: " → "))。
                结果未知：\(saved.uncertain.joined(separator: "、"))。仅做剩余目标，禁止重放写入及结果不明的操作。
                """
                dispatchInstruction(saved.instruction + "\n执行状态：" + status, to: loop)
            }
        } else {
            dispatchInstruction(text, to: loop)
        }
    }
    private let island = IslandController()
    private var recognizer: SonioxSpeechRecognizer?
    private var loop: AgentLoop?
    private var phone: RunnerClient?
    private var work: [Task<Void, Never>] = []
    private var meter: Timer?
    @Published private(set) var isStarting = false
    @Published private(set) var checkingVoice = false
    @Published private(set) var report = ""
    private var detected = false
    private var samples = 0

    @Published private(set) var holding = false
    @Published private(set) var draft = ""
    @Published private(set) var submittedAt: Date?
    @Published private(set) var priorSeconds: TimeInterval = 0
    @Published private(set) var elapsed: TimeInterval?
    var durationText: String? {
        elapsed.map { String(format: "%.2f 秒", $0) }
    }

    private func finishTiming() {
        guard let submittedAt, elapsed == nil else { return }
        elapsed = priorSeconds + max(0, Date().timeIntervalSince(submittedAt))
        log.add("instruction elapsed " + (durationText ?? ""))
    }

    private func endActivity() async {
        guard let durationText else { await island.end(); return }
        let failed = phase == .error || !problem.isEmpty && !completed
        await island.end(showing: .init(phase: failed ? .error : .done,
                                        label: durationText, heard: failed ? "任务中止" : "执行结束", countdown: nil))
    }

    private var pressID = UUID()
    private var finishedSegments = ""

    func press() {
        guard !holding, !isRunning, !isStarting, !checkingVoice else { return }
        let id = UUID()
        pressID = id
        report = ""
        problem = ""
        utterances = []
        draft = ""
        finishedSegments = ""
        holding = true
        Task { @MainActor [weak self] in
            guard let self, self.holding, self.pressID == id else { return }
            do {
                if AVAudioApplication.shared.recordPermission != .granted || SFSpeechRecognizer.authorizationStatus() != .authorized {
                    try await SpeechPipeline.requestPermissions()
                }
                guard self.holding, self.pressID == id else { return }
                self.appleSpeech.onPartial = { [weak self] text in
                    guard let self, self.holding, self.pressID == id else { return }
                    self.draft = self.finishedSegments + text
                }
                self.appleSpeech.onUtterance = { [weak self] text in
                    guard let self, self.holding, self.pressID == id else { return }
                    self.finishedSegments += text
                    self.draft = self.finishedSegments
                }
                try self.appleSpeech.start(manualEndpoint: true)
                self.log.add("push to talk: recording")
            } catch {
                guard self.pressID == id else { return }
                self.releasePress(cancel: true)
                self.problem = self.describe(error)
            }
        }
    }

    func releasePress(cancel: Bool = false) {
        guard holding else { return }
        let releaseTime = Date()
        holding = false
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        finishedSegments = ""
        appleSpeech.onPartial = nil
        appleSpeech.onUtterance = nil
        appleSpeech.stop()
        guard !cancel else { return }
        guard !text.isEmpty else {
            report = "没听清，请按住说话，看到文字后松开。"
            return
        }
        log.add("push to talk: released")
        submit(text, at: releaseTime)
    }

    @discardableResult
    func submit(_ input: String, at sent: Date = .now) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning, !isStarting, !checkingVoice, !holding else { return false }
        isStarting = true
        submittedAt = sent
        elapsed = nil
        report = ""
        problem = ""
        label = "正在准备"
        Task { @MainActor in
            await self.begin(listening: false, instruction: text)
        }
        return true
    }

    @Published private(set) var diagnosticMessage = ""

    func pairOnly() async {
        guard !isRunning, !isStarting, !checkingVoice, !holding else { return }
        isStarting = true
        diagnosticMessage = ""
        label = "正在检查配对"
        heard = ""
        defer { isStarting = false; label = "Idle"; heard = "" }
        do {
            _ = try await connectRunner()
            diagnosticMessage = SecretStore.get(.runner) == nil ? "配对未保存，请重试" : "设备已配对，可以开始执行指令。"
        } catch { diagnosticMessage = describe(error) }
    }

    func checkVoice() async {
        guard !isRunning, !isStarting, !checkingVoice, !holding else { return }
        checkingVoice = true
        diagnosticMessage = ""
        detected = false
        samples = 0
        diagnosticMessage = "正在检查麦克风与语音识别权限"
        defer {
            appleSpeech.stop()
            appleSpeech.onPartial = nil
            appleSpeech.onUtterance = nil
            level = 0
            checkingVoice = false
        }
        do {
            try await SpeechPipeline.requestPermissions()
            appleSpeech.onPartial = { [weak self] text in
                guard let self, self.checkingVoice, !text.isEmpty else { return }
                self.detected = true
                self.diagnosticMessage = "已识别到中文语音输入：" + text
            }
            appleSpeech.onUtterance = appleSpeech.onPartial
            let initial = appleSpeech.audioStats.buffers
            try appleSpeech.start()
            diagnosticMessage = "请用普通话说一句话。仅测试识别，不会执行指令。"
            for _ in 0..<100 {
                try await Task.sleep(nanoseconds: 100_000_000)
                let audio = appleSpeech.audioStats
                level = audio.level
                samples = audio.buffers - initial
                if detected { return }
            }
            diagnosticMessage = samples == 0 ? "麦克风没有收到音频" : "已收到音频，未识别出文字。请再试一次。"
        } catch { diagnosticMessage = describe(error) }
    }
    private var startedAt: Date?
    private var modelName = ""
    private var lastTask: TaskMetrics?
    private var log = SessionLog()

    private init() {
        if let data = try? Data(contentsOf: Self.recentURL),
           let items = try? JSONDecoder().decode([RecentCommand].self, from: data) {
            recent = Array(items.prefix(10))
        }
        if let data = try? Data(contentsOf: Self.checkpointURL),
           let saved = try? JSONDecoder().decode(Checkpoint.self, from: data),
           Date().timeIntervalSince(saved.updated) < 1800 {
            checkpoint = saved
            interrupted = saved.instruction
        } else { discardCheckpoint() }
        registerJob()
        NotificationCenter.default.addObserver(forName: .stardiveStopRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.stop() }
        }
        NotificationCenter.default.addObserver(forName: .stardiveCancelRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.loop?.cancelPendingConfirmation() }
        }
    }

    // MARK: - Lifecycle

    /// Scripted input never needs microphone access.
    func start(listening: Bool = true) async {
        guard !isRunning, !isStarting, !checkingVoice, !holding else { return }
        submittedAt = nil
        elapsed = nil
        isStarting = true
        await begin(listening: listening, instruction: nil)
    }

    private var rememberedAtStart = false
    private func begin(listening: Bool, instruction releasedText: String?) async {
        rememberedAtStart = releasedText != nil
        if let text = releasedText, !resuming { remember(text) }
        if releasedText == nil { resuming = false }
        completed = false
        priorSeconds = resuming ? (checkpoint?.activeSeconds ?? 0) : 0
        planProgress = resuming ? checkpoint?.plan : nil
        executedSteps = resuming ? (checkpoint?.steps ?? []) : []
        activeStep = nil
        committed = false
        sawExecution = false
        report = ""
        defer { isStarting = false }
        problem = ""
        utterances = []
        lastTask = nil
        log.add("session started")
        phase = .thinking
        label = "Starting"
        heard = ""
        if !longTask && design == nil && !uiOnly { await island.start(.init(phase: .thinking, label: "Starting", heard: "")) }

        do {
            if listening {
                guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
            }
            let model = try makeModel()
            let phone = try await connectRunner()
            self.phone = phone
            let id = UUID()
            runID = id
            launchedTarget = nil
            let tracked = LoggedPhone(phone: phone, log: log, uiOnly: uiOnly, inspecting: longTask || uiOnly || design != nil) { [weak self] step, finished in
                self?.track(step, finished: finished, id: id)
            }
            var options = AgentLoopConfig(maxActions: longTask ? 80 : 25, maxModelCalls: longTask ? 60 : (uiOnly || design != nil ? 20 : 12), outcomePause: 0.08, settling: ElementListSettling(timeout: 1.1, pollInterval: 0.08), startsWhileSpeaking: !longTask, planned: longTask && !uiOnly && design == nil)
            options.resumePlan = planProgress
            if resuming, let saved = checkpoint {
                options.uncertainWrite = saved.pending != nil || !saved.uncertain.isEmpty ||
                    (saved.plan?.goals.dropFirst(saved.plan?.results.count ?? 0).first?.hasPrefix("W:") == true &&
                     saved.steps.last?.contains("输入文字") == true)
            }
            options.restartSearchApp = { [weak self] bundle in
                try await self?.restartSearchApp(bundle, id: id) ?? false
            }
            options.planChanged = { [weak self] state in
                await self?.capturePlan(state, id: id)
            }
            let loop = AgentLoop(phone: tracked, model: model, config: options)
            self.loop = loop
            modelName = model.name
            ignoresSpeech = !listening
            if listening {
                try await startListening(for: loop)
            } else if releasedText == nil {
                log.add("test session: microphone off")
            }
            follow(loop)
        } catch {
            resuming = false
            problem = describe(error)
            finishTiming()
            await teardown()
            await endActivity()
            submittedAt = nil
            label = "Idle"
            return
        }

        isRunning = true
        startedAt = .now
        if !island.lastError.isEmpty { problem = island.lastError }
        if let releasedText, let loop {
            phase = .listening
            commit(releasedText, loop: loop)
            return
        }
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.committed && !self.stopping && self.isRunning { self.level = self.audioStats.level }
            }
        }
    }

    func stop() async {
        guard isRunning, !stopping else { return }
        stopping = true
        if committed { design = nil; verifyAfter = "" }
        if committed && interrupted == nil { discardCheckpoint() }
        finishTiming()
        if committed && !completed && report.isEmpty && problem.isEmpty { report = "已取消" }
        await teardown()
        level = 0
        label = "Idle"
        await endActivity()
        finishJob(success: completed)
        endBackground()
        submittedAt = nil
        isRunning = false
        stopping = false
    }

    private func teardown() async {
        shortcut?.cancel(); shortcut = nil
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
            LoggedActionModel(model: model, uiOnly: uiOnly, design: design, verifyAfter: verifyAfter.trimmingCharacters(in: .whitespacesAndNewlines), log: log)
        }
        if ModelProfile.isCustom {
            guard let profile = ModelProfile.load() else { throw Failure.noModelKey }
            return RetryingActionModel(logged(profile.client))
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
                for attempt in 1...2 {
                    do {
                        _ = try await client.call("device_info", timeout: 4)
                        log.add("runner ready on probe \(attempt)")
                        break
                    } catch RunnerError.timeout {
                        log.add("runner device_info timeout on probe \(attempt)")
                        try Task.checkCancellation()
                        if attempt == 2 {
                            throw RunnerError.invalidResponse("手机控制服务连续两次无响应。请解锁手机，重新打开 iCTRL Runner，再回到 Stardive 重试。")
                        }
                    }
                }
                return client
            } catch RunnerError.unauthorized {
                // The runner no longer knows this key; pair again below.
                SecretStore.remove(.runner)
            }
        }
        let name = "Stardive " + String(Int.random(in: 1000...9999))
        show(.confirming, "等待 iCTRL 配对", heard: "请在 60 秒内长按 iCTRL 发来的 " + name + " 配对通知，选择「允许」。没有横幅时请下拉通知中心查看。")
        let client = RunnerClient(credentials: nil)
        let credentials = try await client.pair(clientName: name)
        SecretStore.set(String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self), for: .runner)
        show(.thinking, "Starting", heard: "")
        return client
    }

    private func startListening(for loop: AgentLoop) async throws {
        guard let key = SecretStore.get(.soniox) else {
            try await SpeechPipeline.requestPermissions()
            appleSpeech.onPartial = { [weak self] text in
                Task { @MainActor in if self?.loop === loop { self?.receive(.partial(text)) } }
            }
            appleSpeech.onUtterance = { [weak self] text in
                Task { @MainActor in if self?.loop === loop { self?.receive(.utterance(text)) } }
            }
            try appleSpeech.start()
            usingAppleSpeech = true
            return
        }
        let recognizer = SonioxSpeechRecognizer(apiKey: key)
        self.recognizer = recognizer
        work.append(Task { [weak self] in
            for await event in recognizer.events {
                guard self?.loop === loop else { return }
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
                guard let self, !Task.isCancelled, self.loop === loop else { return }
                if self.committed {
                    if status.phase == .listening {
                        if self.sawExecution {
                            if self.phase == .error && self.problem.isEmpty { self.problem = self.heard }
                            if self.label == "Stopped" || self.label == "Cancelled" {
                                self.report = "已取消"
                            } else {
                                self.report = self.phase == .done ? self.heard : "本次指令已结束"
                            }
                            await self.stop()
                            return
                        }
                        continue
                    }
                    self.sawExecution = true
                }
                self.apply(status)
            }
        })
        work.append(Task { [weak self] in
            for await metrics in loop.metrics {
                guard !Task.isCancelled, self?.loop === loop else { return }
                self?.finishTiming()
                self?.lastTask = metrics
                if case .done = metrics.outcome { self?.completed = true }
                if case let .failed(reason) = metrics.outcome, reason.contains("No complete reply") {
                    self?.problem = "模型响应超时，操作可能只完成了一部分。请查看当前页面，再提交下一条指令。"
                }
                if case let .failed(reason) = metrics.outcome, reason.contains("-32000"),
                   reason.contains("page_source") {
                    self?.problem = "iCTRL 读取页面超时，任务已停止。请检查当前页面，若反复出现，请重启 iCTRL Runner。"
                }
                let early = metrics.startedEarlyBy > 0
                    ? String(format: ", started %.2f s before the sentence ended (%d early calls)", metrics.startedEarlyBy, metrics.earlyModelCalls)
                    : ""
                self?.log.add("task \(metrics.outcome): \(metrics.actions) actions, \(metrics.modelCalls) model calls, \(String(format: "%.2f", metrics.totalTime)) s after the sentence\(early)")
            }
        })
    }

    // MARK: - Events

    private var shortcut: Task<Void, Never>?

    private func restartSearchApp(_ bundle: String, id: UUID) async throws -> Bool {
        guard id == runID, !stopping, committed, bundle == launchedTarget,
              bundle != Bundle.main.bundleIdentifier, !bundle.isEmpty, let phone else { return false }
        let current = try await phone.observe(includeImage: false)
        guard current.appBundleID == bundle, !current.keyboardVisible,
              !current.elements.contains(where: { ["Alert", "Sheet", "TextView", "SecureTextField"].contains($0.kind) }),
              id == runID, !stopping else { return false }
        try Task.checkCancellation()
        log.add("retry: restarting verified search app")
        _ = try await phone.call("terminate_app", ["bundle_id": .string(bundle)], timeout: 5)
        try Task.checkCancellation()
        guard id == runID, !stopping else { return false }
        _ = try await phone.call("launch_app", ["bundle_id": .string(bundle)], timeout: 7)
        track("冷启动查询应用", finished: true, id: id)
        return true
    }

    private func dispatchInstruction(_ text: String, to loop: AgentLoop) {
        let busy = shortcut != nil
        shortcut?.cancel()
        shortcut = nil
        if (uiOnly || (longTask && design == nil)), !busy, let phone, let target = LaunchTarget(text) {
            show(.acting, "正在打开 " + target.name, heard: text)
            let id = runID
            shortcut = Task { [weak self] in
                guard let self, self.loop === loop, !Task.isCancelled else { return }
                let began = Date()
                let opened: String?
                do {
                    opened = try await phone.openInstalled(target)
                } catch {
                    guard !Task.isCancelled, self.loop === loop else { return }
                    self.problem = self.describe(error)
                    self.shortcut = nil
                    await self.stop()
                    return
                }
                guard !Task.isCancelled, self.loop === loop else { return }
                self.shortcut = nil
                if let opened {
                    self.launchedTarget = opened
                    self.log.add("direct launch verified \(opened) in \(Int(-began.timeIntervalSinceNow * 1000)) ms")
                    self.track("启动 " + target.name, finished: true, id: id)
                    let guidance = self.uiOnly ? "接下来仅在应用内逐步操作，无需再启动或搜索应用。" : "无需重复启动，后续可按任务切换应用。"
                    await loop.handle(utterance: text + "\n执行状态：已直接启动目标应用并核实前台应用。" + guidance)
                } else if !self.uiOnly {
                    await loop.handle(utterance: text)
                } else {
                    self.log.add("direct launch unavailable; use system search")
                    await loop.handle(utterance: text + "\n执行状态：未能直接启动并确认目标。先核对当前页面，若目标未打开，请从主屏幕系统搜索“\(target.name)”并点击名称一致的结果。遇到系统授权请停下。")
                }
            }
            return
        }
        show(.thinking, "正在执行", heard: text)
        work.append(Task { [weak self] in
            guard !Task.isCancelled, self?.loop === loop else { return }
            await loop.handle(utterance: text)
        })
    }

    private func receive(_ event: SpeechEvent) {
        guard let loop, !stopping, !ignoresSpeech, !committed else { return }
        switch event {
        case .partial(let text):
            if phase == .listening { show(.listening, "Listening", heard: text) }
            // Partial speech only updates the transcript. Never launch a speculative turn.
        case .utterance(let text):
            problem = ""
            commit(text, loop: loop)
        case .failed(let reason):
            log.add("speech failed: \(reason)")
            problem = reason
            Task { if self.loop === loop { await self.stop() } }
        }
    }

    /// Sends text through the loop as if it had been spoken. For tests.
    func inject(utterance text: String) async {
        guard let loop, !stopping else { return }
        commit(text, loop: loop)
    }

    /// Sends an unfinished transcript through the loop as if the user were still speaking. For tests.
    func inject(partial text: String) async {
        guard !committed, !stopping, loop != nil, !text.isEmpty else { return }
        if phase == .listening { show(.listening, "Listening", heard: text) }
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
        if committed && (phase == .done || phase == .error) {
            finishTiming()
            completed = phase == .done
            discardCheckpoint()
            finishJob(success: completed)
        }
        let detail = status.detail.isEmpty ? (utterances.last ?? "") : status.detail
        show(phase, status.label, heard: detail, countdown: status.countdown.map { Int($0.rounded(.up)) })
    }

    private func show(_ phase: Phase, _ label: String, heard: String, countdown: Int? = nil) {
        if let job = continued, phase != self.phase {
            if phase == .acting || phase == .thinking || phase == .done {
                // The number of steps is unknown. Advance only when the agent changes stage.
                let remaining = 100 - job.progress.completedUnitCount
                job.progress.completedUnitCount = phase == .done ? 99 : min(98, job.progress.completedUnitCount + max(1, remaining / 8))
            }
            if !longTask && !uiOnly && design == nil {
                job.updateTitle("Stardive", subtitle: phase == .acting ? "正在操作" : phase == .confirming ? "等待确认" : phase == .done ? "正在结束" : "正在处理")
            }
        }
        self.phase = phase
        self.label = label
        self.heard = heard
        island.set(.init(phase: phase, label: label, heard: heard, countdown: countdown))
    }

    private func describe(_ error: Error) -> String {
        let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        if message.contains("User rejected or approval timed out") {
            return "iCTRL 未收到配对确认或请求已被拒绝。请检查 iCTRL Runner 通知权限，再点「配对 iCTRL」，只批准本次编号的通知。"
        }
        return message
    }

    // MARK: - Status

    private var audioStats: (buffers: Int, level: Float) {
        usingAppleSpeech || holding ? appleSpeech.audioStats : mic.stats
    }

    /// A snapshot for the debug server and for tests.
    func status() -> [String: Any] {
        let audio = audioStats
        var result: [String: Any] = [
            "running": isRunning,
            "plan": planProgress?.titles ?? [],
            "verified": planProgress?.results ?? [],
            "plan_activity": planProgress?.activity ?? "",
            "executed_steps": executedSteps,
            "report": report,
            "recent_count": recent.count,
            "ui_only": uiOnly,
            "has_design": design != nil,
            "resumable": interrupted != nil,
            "step_count": checkpoint?.count ?? 0,
            "phase": holding ? "recording" : isStarting || isRunning ? phase.rawValue : checkingVoice ? "voice_test" : "idle",
            "mic_ok": AVAudioApplication.shared.recordPermission == .granted,
            "speech_ok": SFSpeechRecognizer.authorizationStatus() == .authorized,
            "test_detected": detected,
            "test_buffers": samples,
            "label": label,
            "heard": heard,
            "utterances": utterances,
            "problem": problem,
            "audio_buffers": audio.buffers,
            "audio_level": committed ? 0 : audio.level,
            "command_locked": isRunning && committed,
            "model": modelName,
            "configured_model": ModelProfile.load()?.model ?? "",
            "continued_processing": continued != nil,
            "continued_registered": registered,
            "speech": checkingVoice || holding ? "apple" : !isRunning || ignoresSpeech ? "off" : usingAppleSpeech ? "apple" : "soniox",
            "island_showing": island.isShowing,
            "island_updates": island.updatesSent,
            "island_error": island.lastError,
            "uptime_s": startedAt.map { Date.now.timeIntervalSince($0) } ?? 0,
            "app_state": AppState.current,
            "secrets": SecretStore.present,
            "log": log.recent,
        ]
        if let elapsed {
            result["instruction_elapsed_s"] = elapsed
            result["segment_elapsed_s"] = elapsed - priorSeconds
        }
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
