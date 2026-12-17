import AVFoundation
import Speech

/// Keeps the microphone open and turns speech into utterances on the phone.
///
/// One audio engine runs for the whole session. Recognition is restarted after each utterance:
/// an utterance ends when the transcript has not changed for `endpointSilence` seconds.
final class SpeechPipeline {
    enum Failure: Error, CustomStringConvertible {
        case microphoneDenied, speechDenied, recognizerUnavailable

        var description: String {
            switch self {
            case .microphoneDenied: "Microphone access was denied."
            case .speechDenied: "Speech recognition access was denied."
            case .recognizerUnavailable: "Speech recognition is not available for this language."
            }
        }
    }

    /// Called on the main queue with the transcript so far of the utterance in progress.
    var onPartial: ((String) -> Void)?
    /// Called on the main queue once per finished utterance.
    var onUtterance: ((String) -> Void)?

    /// Seconds without a transcript change that end an utterance.
    var endpointSilence: TimeInterval = 1.6

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var buffers = 0
    private var latestLevel: Float = 0

    // Main queue only.
    private var task: SFSpeechRecognitionTask?
    private var current = ""
    private var endpoint: DispatchWorkItem?
    private var running = false
    private(set) var onDevice = false
    private(set) var restarts = 0
    private(set) var lastError = ""

    /// Audio buffers received since start, and the level of the latest one (0...1).
    var audioStats: (buffers: Int, level: Float) {
        lock.lock(); defer { lock.unlock() }
        return (buffers, latestLevel)
    }

    static func requestPermissions() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else { throw Failure.speechDenied }
    }

    private var manualEndpoint = false

    func start(manualEndpoint: Bool = false) throws {
        guard !running else { return }
        guard let recognizer, recognizer.isAvailable else { throw Failure.recognizerUnavailable }

        let session = AVAudioSession.sharedInstance()
        // Mixing keeps other apps' audio playing while we listen.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
        try session.setActive(true)

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        engine.prepare()
        try engine.start()

        self.manualEndpoint = manualEndpoint
        running = true
        beginRecognition()
    }

    func stop() {
        guard running else { return }
        running = false
        endpoint?.cancel()
        endpoint = nil
        endRecognition()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        current = ""
    }

    // MARK: - Audio thread

    private func receive(_ buffer: AVAudioPCMBuffer) {
        var level: Float = 0
        if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for index in 0..<Int(buffer.frameLength) {
                sum += samples[index] * samples[index]
            }
            level = min(1, (sum / Float(buffer.frameLength)).squareRoot() * 8)
        }
        lock.lock()
        buffers += 1
        latestLevel = level
        let request = request
        lock.unlock()
        request?.append(buffer)
    }

    // MARK: - Recognition (main queue)

    private func beginRecognition() {
        guard running, let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        onDevice = recognizer.supportsOnDeviceRecognition
        request.requiresOnDeviceRecognition = onDevice

        lock.lock()
        self.request = request
        lock.unlock()

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                self?.handle(result: result, error: error, for: request)
            }
        }
    }

    private func endRecognition() {
        lock.lock()
        let old = request
        request = nil
        lock.unlock()
        old?.endAudio()
        task?.cancel()
        task = nil
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?, for request: SFSpeechAudioBufferRecognitionRequest) {
        lock.lock()
        let isCurrent = request === self.request
        lock.unlock()
        guard running, isCurrent else { return }

        if let result {
            let text = result.bestTranscription.formattedString
            if text != current {
                current = text
                onPartial?(text)
                if !manualEndpoint { scheduleEndpoint() }
            }
            if result.isFinal {
                finishUtterance()
                return
            }
        }
        if let error {
            // Long silences end a task with an error; start a fresh one.
            lastError = (error as NSError).localizedDescription
            finishUtterance(restartAfter: 0.3)
        }
    }

    private func scheduleEndpoint() {
        endpoint?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.finishUtterance() }
        endpoint = item
        DispatchQueue.main.asyncAfter(deadline: .now() + endpointSilence, execute: item)
    }

    private func finishUtterance(restartAfter delay: TimeInterval = 0) {
        endpoint?.cancel()
        endpoint = nil
        let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
        current = ""
        endRecognition()
        if !text.isEmpty {
            onUtterance?(text)
        }
        restarts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, self.task == nil else { return }
            self.beginRecognition()
        }
    }
}
