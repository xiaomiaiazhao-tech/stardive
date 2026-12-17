import AVFoundation
import SonioxSpeech

/// Keeps the microphone open for a session and delivers its audio as 16 kHz mono PCM16.
final class MicCapture {
    /// The sample rate of the audio handed to `onAudio`.
    static let outputSampleRate: Double = 16_000

    /// Called on the audio thread with each converted chunk.
    var onAudio: ((Data) -> Void)?

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var buffers = 0
    private var latestLevel: Float = 0
    private var running = false

    /// Audio buffers received since start, and the level of the latest one (0...1).
    var stats: (buffers: Int, level: Float) {
        lock.lock(); defer { lock.unlock() }
        return (buffers, latestLevel)
    }

    func start() throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        // Mixing keeps other apps' audio playing while we listen.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
        try session.setActive(true)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // Only the audio thread touches the converter.
        var converter = PCM16Converter(inputSampleRate: format.sampleRate, outputSampleRate: Self.outputSampleRate)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            var sum: Float = 0
            for sample in samples { sum += sample * sample }
            let level = min(1, (sum / Float(samples.count)).squareRoot() * 8)
            self.lock.lock()
            self.buffers += 1
            self.latestLevel = level
            self.lock.unlock()
            self.onAudio?(converter.convert(samples))
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
