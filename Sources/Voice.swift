import AVFoundation

// Tiko's voice: Kokoro-82M running on this Mac, spoken sentence by sentence so the
// first words start while the rest are still being generated. Falls back to the
// best installed macOS voice if Kokoro can't load.
@MainActor
final class Voice {
    static let shared = Voice()
    static let speakers: [String: Int32] = [
        "af_heart": 3, "af_bella": 2, "af_nicole": 6, "af_sarah": 9, "am_michael": 16, "am_puck": 18,
        "am_adam": 11, "bf_emma": 21, "bf_isabella": 22, "bm_george": 26, "bm_lewis": 27,
    ]

    private let worker = DispatchQueue(label: "io.github.ayushmaninbox.tiko.voice", qos: .userInitiated)
    private let own = AVAudioEngine()
    private var engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private let fallback = AVSpeechSynthesizer()
    private let fallbackDelegate = FallbackDelegate()
    nonisolated(unsafe) private static var generation = 0
    nonisolated(unsafe) private static var model: OpaquePointer?
    nonisolated(unsafe) private static var loadFailed = false
    nonisolated(unsafe) private static var phonemizer: Phonemizer?
    /// What Tiko said most recently (kept a few seconds after it stops), used to recognise its own echo.
    private(set) var recentText = ""
    private(set) var isSpeaking = false { didSet { if oldValue != isSpeaking { onSpeaking(isSpeaking) } } }
    var onSpeaking: (Bool) -> Void = { _ in }

    private init() {
        engine = own
        engine.attach(player)
        fallback.delegate = fallbackDelegate
    }

    /// Warm up while the user speaks. Model access and teardown share one serial queue.
    private var eviction: Task<Void, Never>?

    func prepare() {
        worker.async { _ = Voice.load() }
        warm(rate: 24000)
        releaseWhenIdle()
    }

    private func releaseWhenIdle() {
        eviction?.cancel()
        eviction = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            guard let self, !isSpeaking else { return }
            worker.async { Voice.unload() }
            if engine === own { engine.stop() }
        }
    }

    nonisolated private static func unload() {
        if let model { SherpaOnnxDestroyOfflineTts(model) }
        model = nil
        phonemizer = nil
    }

    #if TIKO_TEST
    func verifyModel() async -> Bool {
        await withCheckedContinuation { result in
            worker.async {
                let first = Voice.render("Hello.", sid: 3, speed: 1)
                Voice.unload()
                let second = Voice.render("Hello.", sid: 3, speed: 1)
                Voice.unload()
                result.resume(returning: [first, second].allSatisfy { $0?.samples.isEmpty == false })
            }
        }
    }
    #endif

    /// Keeps the speaker path running quietly so replies don't lose their first syllable.
    private func warm(rate: Double) {
        guard let clipFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        if format?.sampleRate != rate {
            if engine === own { engine.stop() }
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: clipFormat)
            format = clipFormat
        }
        if !engine.isRunning { try? engine.start() }
    }

    func stop() {
        Voice.generation += 1
        player.stop()
        fallback.stopSpeaking(at: .immediate)
        fallbackDelegate.done = nil
        isSpeaking = false
        releaseWhenIdle()
    }

    /// Called with each sentence as it starts playing, so the caption can follow along.
    var onSentence: (String) -> Void = { _ in }
    private var queued: [String] = []

    nonisolated static func natural(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*(?:\x{2014}|\x{2013}|--+)\s*"#, with: ", ", options: .regularExpression)
            .replacingOccurrences(of: #"([.!?,])[,] "#, with: "$1 ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func speak(_ raw: String, as persona: Persona = .current, done: @escaping () -> Void) {
        stop()
        let text = Voice.natural(raw)
        let pieces = Voice.sentences(text)
        guard !pieces.isEmpty else { done(); return }
        eviction?.cancel()
        isSpeaking = true
        recentText = text
        Voice.generation += 1
        let mine = Voice.generation
        let sid = Voice.speakers[persona.speaker] ?? 3
        let speed = persona.speed * Float(UserDefaults.standard.object(forKey: "voiceSpeed") as? Double ?? 1)
        let started = Date()
        var first = true
        var remaining = pieces.count
        queued = []
        let finish: () -> Void = { [weak self] in
            guard let self, Voice.generation == mine else { return }
            remaining -= 1
            if !self.queued.isEmpty { self.queued.removeFirst() }
            if let next = self.queued.first { self.onSentence(next) }
            if remaining == 0 { self.isSpeaking = false; self.releaseWhenIdle(); done() }
        }
        worker.async {
            for (index, piece) in pieces.enumerated() {
                guard Voice.generation == mine else { return }
                guard let clip = Voice.render(piece, sid: sid, speed: speed) else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard Voice.generation == mine else { return }
                            let rest = pieces[index...].joined(separator: " ")
                            remaining = 1
                            self.speakWithSystem(rest, done: finish)
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard Voice.generation == mine else { return }
                        var samples = clip.samples
                        if first {
                            first = false
                            // A short lead-in so the output device is awake before the first word.
                            samples = [Float](repeating: 0, count: Int(clip.rate * 0.18)) + samples
                            Debug.log("\(persona.name) voice started after \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
                        }
                        self.queued.append(piece)
                        if self.queued.count == 1 { self.onSentence(piece) }
                        self.play(samples, rate: clip.rate, done: finish)
                    }
                }
            }
        }
    }

    private func play(_ samples: [Float], rate: Double, done: @escaping () -> Void) {
        guard let clipFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: clipFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { done(); return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        warm(rate: rate)
        guard engine.isRunning else {
            Debug.log("voice output failed to start")
            done()
            return
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
        if !player.isPlaying { player.play() }
    }

    private func speakWithSystem(_ text: String, done: @escaping () -> Void) {
        let utterance = AVSpeechUtterance(string: text)
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        utterance.voice = english.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "en-US")
        fallbackDelegate.done = done
        fallback.speak(utterance)
    }

    /// Short first sentence = fast start. Tiny fragments are merged so the voice doesn't sound choppy.
    static func sentences(_ text: String) -> [String] {
        var pieces: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty else { return }
            if let last = pieces.last, last.count < 14 { pieces[pieces.count - 1] = last + " " + sentence }
            else { pieces.append(sentence) }
        }
        // Long sentences are split at commas (or spaces) so captions fit and speech starts sooner.
        var chunks: [String] = []
        for piece in pieces {
            var rest = piece
            while rest.count > 140 {
                let window = String(rest.prefix(140))
                let cut = window.lastIndex(of: ",").map { window.index(after: $0) } ?? window.lastIndex(of: " ") ?? window.endIndex
                chunks.append(String(window[..<cut]).trimmingCharacters(in: .whitespaces))
                rest = String(rest.dropFirst(window.distance(from: window.startIndex, to: cut))).trimmingCharacters(in: .whitespaces)
            }
            if !rest.isEmpty { chunks.append(rest) }
        }
        return chunks
    }

    nonisolated private static func load() -> OpaquePointer? {
        if let model { return model }
        if loadFailed { return nil }
        guard let folder = Bundle.main.resourceURL?.appending(path: "voice"),
              let modelFile = ["model.onnx", "model.int8.onnx"].first(where: { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }) else {
            loadFailed = true
            return nil
        }
        var pointers: [UnsafeMutablePointer<CChar>] = []
        defer { for pointer in pointers { free(pointer) } }
        func temporary(_ value: String) -> UnsafePointer<CChar> {
            let pointer = strdup(value)!
            pointers.append(pointer)
            return UnsafePointer(pointer)
        }
        func path(_ name: String) -> UnsafePointer<CChar> { temporary(folder.appending(path: name).path) }
        var config = SherpaOnnxOfflineTtsConfig()
        config.model.kokoro.model = path(modelFile)
        config.model.kokoro.voices = path("voices.bin")
        config.model.kokoro.tokens = path("tokens.txt")
        config.model.kokoro.lexicon = temporary(folder.appending(path: "lexicon-us-en.txt").path + ","
                                                           + folder.appending(path: "tiko-lexicon.txt").path)
        config.model.kokoro.length_scale = 1.0
        config.model.num_threads = 4
        config.model.provider = temporary("cpu")
        config.max_num_sentences = 1
        config.silence_scale = 0.2
        let started = Date()
        let sounds = Phonemizer(folder: folder)
        if sounds.loaded { phonemizer = sounds }
        model = SherpaOnnxCreateOfflineTts(&config)
        if model == nil { loadFailed = true; Debug.log("Kokoro failed to load") }
        else { Debug.log("Kokoro loaded in \(String(format: "%.2f", Date().timeIntervalSince(started)))s") }
        return model
    }

    nonisolated private static func render(_ text: String, sid: Int32, speed: Float) -> (samples: [Float], rate: Double)? {
        guard let model = load() else { return nil }
        var options = SherpaOnnxGenerationConfig()
        options.sid = sid
        options.speed = speed
        options.silence_scale = 0.2
        var codepoints = (phonemizer?.phonemes(text) ?? "").unicodeScalars.map { Int32($0.value) }
        var lengths = [Int32(codepoints.count)]
        let audio: UnsafePointer<SherpaOnnxGeneratedAudio>? = codepoints.isEmpty
            ? SherpaOnnxOfflineTtsGenerateWithConfig(model, text, &options, nil, nil)
            : codepoints.withUnsafeMutableBufferPointer { points in
                lengths.withUnsafeMutableBufferPointer { counts in
                    options.phoneme_codepoints = UnsafePointer(points.baseAddress)
                    options.phoneme_codepoints_lens = UnsafePointer(counts.baseAddress)
                    options.phoneme_codepoints_num_sentences = 1
                    return SherpaOnnxOfflineTtsGenerateWithConfig(model, text, &options, nil, nil)
                }
            }
        guard let audio else { return nil }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio) }
        let result = audio.pointee
        guard result.n > 0 else { return nil }
        return (Array(UnsafeBufferPointer(start: result.samples, count: Int(result.n))), Double(result.sample_rate))
    }
}

private final class FallbackDelegate: NSObject, AVSpeechSynthesizerDelegate {
    var done: (() -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            let callback = self?.done
            self?.done = nil
            callback?()
        }
    }
}
