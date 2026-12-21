import AVFoundation
import Foundation
import Speech

// Adapted from Clicky's BuddyAudioConversionSupport. Keep float samples in memory
// for both the wake detector and recognizer, avoiding WAV and PCM16 copies.
final class MonoConverter {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var converter: AVAudioConverter?

    func convert(_ original: AVAudioPCMBuffer) -> [Float] {
        // With echo cancellation on, macOS delivers several channels; the cleaned-up voice is the first.
        var audioBuffer = original
        if original.format.channelCount > 1, let data = original.floatChannelData,
           let single = AVAudioFormat(standardFormatWithSampleRate: original.format.sampleRate, channels: 1),
           let copy = AVAudioPCMBuffer(pcmFormat: single, frameCapacity: original.frameLength) {
            copy.frameLength = original.frameLength
            copy.floatChannelData![0].update(from: data[0], count: Int(original.frameLength))
            audioBuffer = copy
        }
        if converter?.inputFormat != audioBuffer.format {
            converter = AVAudioConverter(from: audioBuffer.format, to: format)
        }
        guard let converter else { return [] }
        let ratio = format.sampleRate / audioBuffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(audioBuffer.frameLength) * ratio).rounded(.up) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return audioBuffer
        }
        guard status != .error, let samples = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: samples[0], count: Int(output.frameLength)))
    }
}

struct TikoError: LocalizedError {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private final class ModelFiles {
    var pointers: [UnsafeMutablePointer<CChar>] = []

    func path(_ file: String) -> UnsafePointer<CChar> {
        let pointer = strdup(Bundle.main.resourceURL!.appendingPathComponent(file).path)!
        pointers.append(pointer)
        return UnsafePointer(pointer)
    }

    func config(_ folder: String) -> SherpaOnnxOnlineModelConfig {
        var model = SherpaOnnxOnlineModelConfig()
        model.transducer.encoder = path("\(folder)/encoder.onnx")
        model.transducer.decoder = path("\(folder)/decoder.onnx")
        model.transducer.joiner = path("\(folder)/joiner.onnx")
        model.tokens = path("\(folder)/tokens.txt")
        model.num_threads = 1
        return model
    }

    deinit { for pointer in pointers { free(pointer) } }
}

// Always-on part: a 3 MB keyword spotter that only knows "Tiko" and "stop".
// After waking, speech goes to Apple's on-device SpeechTranscriber.
@MainActor
final class Listener {
    private let files = ModelFiles()
    private let detector: OpaquePointer
    private var keywords: OpaquePointer
    private var dictation: Dictation?
    private var spare: Dictation?
    private var finishing = false
    private var recent = [Float]()
    private var elapsed = 0
    private var lastChange = 0
    private var lastText = ""
    private var requireName = false
    private var confirmed = false
    private var detectOnly = false
    // Loudness gate: Apple's transcriber only scans for "Tiko" while someone is talking.
    private var scan: Dictation?
    private var scanned = 0
    private var loudAt = 0
    private var floor: Float = 0.005
    var onWake: () -> Void = {}
    var onReject: (String) -> Void = { _ in }
    /// True when heard words are just Tiko's own voice coming back through the speakers.
    var isEcho: (String) -> Bool = { _ in true }
    var onStop: () -> Void = {}
    var onText: (String, Float) -> Void = { _, _ in }
    var onCommand: (String) -> Void = { _ in }
    var onTimeout: () -> Void = {}
    var busy = false
    /// True while Tiko itself is talking: only "stop" is heard, so its own voice can't wake it.
    var muted = false { didSet { if muted { stopScanIfIdle() } } }
    var listening: Bool { dictation != nil }

    private func stopScanIfIdle() {}

    static func stopWords(_ text: String) -> Bool {
        let list = words(text)
        guard !list.isEmpty, list.count <= 4 else { return false }
        let first = list.prefix(2).joined(separator: " ")
        return ["stop", "wait", "hold on", "cancel", "shut up", "be quiet", "pause", "enough", "nevermind", "never mind", "no stop"]
            .contains { first.hasPrefix($0) }
    }

    /// Sensitivity learned from the voice-training step. Lower is more sensitive.
    nonisolated static var savedThreshold: Float {
        UserDefaults.standard.object(forKey: "wakeThreshold") as? Float ?? 0.08
    }

    init(threshold: Float = Listener.savedThreshold, warm: Bool = true) throws {
        var wake = SherpaOnnxKeywordSpotterConfig()
        wake.feat_config.sample_rate = 16000
        wake.feat_config.feature_dim = 80
        wake.model_config = files.config("wake")
        wake.keywords_file = files.path("keywords.txt")
        wake.max_active_paths = 6
        wake.keywords_score = 1.65
        wake.keywords_threshold = threshold
        wake.num_trailing_blanks = 1
        guard let detector = SherpaOnnxCreateKeywordSpotter(&wake) else {
            throw TikoError("Couldn't load the wake detector.")
        }
        self.detector = detector
        keywords = SherpaOnnxCreateKeywordStream(detector)
        if warm { spare = makeDictation() }
    }

    /// Runs only the wake detector over a clip. Used by voice training.
    static func detects(_ clip: [Float], threshold: Float) throws -> Bool {
        let listener = try Listener(threshold: threshold, warm: false)
        listener.detectOnly = true
        var hit = false
        listener.onWake = { hit = true }
        let samples = [Float](repeating: 0, count: 4800) + clip + [Float](repeating: 0, count: 16000)
        for i in stride(from: 0, to: samples.count, by: 800) where !hit {
            listener.accept(Array(samples[i..<min(i + 800, samples.count)]))
        }
        return hit
    }

    // Prepared ahead of time so the first words after "Hey Tiko" aren't delayed by model loading.
    private func makeDictation() -> Dictation {
        let box = DictationBox()
        let made = Dictation { [weak self] text in self?.partial(text, from: box.value) }
        box.value = made
        return made
    }

    private func partial(_ text: String, from source: Dictation?) {
        guard let source else { return }
        if source === scan {
            guard dictation == nil else { return }
            // While Tiko talks, its own voice (which says "Tiko" a lot) must never wake it.
            if muted && isEcho(text) { return }
            if Listener.afterName(text) != nil { promote(text); return }
            // Interrupting: while Tiko talks or works, your voice (not its own echo) takes over.
            if (muted || busy) && Listener.stopWords(text) {
                Debug.log("interrupted by: \(text)")
                stopScan()
                onStop()
                return
            }
            if muted && Listener.words(text).count >= 2 && !isEcho(text) {
                Debug.log("barge-in: \(text)")
                // Start fresh from the last second of audio so Tiko's own words don't leak into your request.
                let lead = Array(recent.suffix(16_000))
                listen(requireName: false)
                onWake()
                dictation?.feed(lead)
                return
            }
            return
        }
        guard source === dictation else { return }
        do {
            guard !self.finishing else { return }
            // Second check, like Siri: the transcript must really contain the name.
            if self.requireName && !self.confirmed {
                if Listener.afterName(text) != nil { self.confirmed = true }
                else if Listener.words(text).count >= 6 { self.reject(text); return }
            }
            let command = self.requireName ? (Listener.afterName(text) ?? "") : Listener.removeName(text)
            if command != self.lastText {
                self.lastText = command
                self.lastChange = self.elapsed
            }
        }
    }

    // Wake by name: Apple's transcriber heard "Tiko" while scanning speech.
    private func promote(_ heard: String, needsName: Bool = true) {
        guard let found = scan else { return }
        scan = nil
        dictation = found
        requireName = needsName
        confirmed = true
        elapsed = scanned
        lastChange = scanned
        lastText = ""
        Debug.log("heard the name: \(heard)")
        onWake()
    }

    private func startScan() {
        scan = spare ?? makeDictation()
        spare = nil
        scanned = recent.count
        loudAt = scanned
        scan?.feed(recent)
    }

    private func stopScan() {
        scan?.cancel()
        scan = nil
        if spare == nil { spare = makeDictation() }
    }

    deinit {
        SherpaOnnxDestroyOnlineStream(keywords)
        SherpaOnnxDestroyKeywordSpotter(detector)
    }

    func reset() {
        scan?.cancel()
        scan = nil
        dictation?.cancel()
        if dictation != nil && spare == nil { spare = makeDictation() }
        dictation = nil
        finishing = false
        SherpaOnnxDestroyOnlineStream(keywords)
        keywords = SherpaOnnxCreateKeywordStream(detector)
        recent.removeAll(keepingCapacity: true)
        lastText = ""
        elapsed = 0
        lastChange = 0
        busy = false
        requireName = false
        confirmed = false
    }

    /// Starts transcribing. After a wake word the name must be confirmed; follow-ups skip that.
    func listen(requireName: Bool = false) {
        reset()
        dictation = spare ?? makeDictation()
        spare = nil
        self.requireName = requireName
    }

    private func reject(_ text: String) {
        reset()
        onReject(text)
    }

    func accept(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        if let dictation {
            guard !finishing else { return }
            elapsed += samples.count
            dictation.feed(samples)
            let level = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
            onText(lastText, min(1, level * 14))
            let quiet = elapsed - lastChange
            if (!lastText.isEmpty && quiet > 18_000) || elapsed >= 35 * 16000 {
                end()
            } else if lastText.isEmpty && elapsed >= 8 * 16000 {
                reset()
                onTimeout()
            }
            return
        }
        recent.append(contentsOf: samples)
        if recent.count > 24000 { recent.removeFirst(recent.count - 24000) }
        SherpaOnnxOnlineStreamAcceptWaveform(keywords, 16000, samples, Int32(samples.count))
        while SherpaOnnxIsKeywordStreamReady(detector, keywords) == 1 {
            SherpaOnnxDecodeKeywordStream(detector, keywords)
            guard let result = SherpaOnnxGetKeywordResult(detector, keywords) else { continue }
            let word = String(cString: result.pointee.keyword)
            SherpaOnnxDestroyKeywordResult(result)
            guard !word.isEmpty else { continue }
            if word == "stop" {
                if busy || muted { onStop() }
                SherpaOnnxResetKeywordStream(detector, keywords)
                return
            }
            if muted {
                SherpaOnnxResetKeywordStream(detector, keywords)
                continue
            }
            if detectOnly {
                onWake()
                SherpaOnnxResetKeywordStream(detector, keywords)
                return
            }
            let lead = recent
            listen(requireName: true)
            onWake()
            dictation?.feed(lead)
            return
        }
        guard !detectOnly else { return }
        let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
        let gate = max(0.006, floor * 2.2)
        if let scan {
            scanned += samples.count
            scan.feed(samples)
            if rms > gate { loudAt = scanned }
            if scanned - loudAt > 20_000 || scanned > 12 * 16000 { stopScan() }
        } else if rms > gate {
            startScan()
        } else {
            floor = floor * 0.97 + rms * 0.03
        }
    }

    private func end() {
        guard let dictation else { return }
        finishing = true
        Task { [weak self] in
            let text = (try? await dictation.finish()) ?? ""
            guard let self, self.dictation === dictation else { return }
            if self.requireName && Listener.afterName(text) == nil { self.reject(text); return }
            let command = self.requireName ? (Listener.afterName(text) ?? "") : Listener.removeName(text)
            self.reset()
            if self.spare == nil { self.spare = self.makeDictation() }
            if command.isEmpty { self.onTimeout() } else { self.onCommand(command) }
        }
    }

    static let names: Set<String> = ["tiko", "tico", "tikko", "teeko", "teeco", "teco", "teko", "tikoh", "chico",
        "kiko", "tco", "tko", "dko", "ftco", "tiku", "tikku", "tyco", "taiko", "tekko",
        "hetiko", "heytiko", "atiko", "teaco"]
    static var learned: Set<String> { Set((UserDefaults.standard.stringArray(forKey: "nameVariants") ?? []).filter(soundsLikeName)) }

    /// Learned spellings must still sound like "Tiko", so a take heard as "Hey Siri" can't teach Tiko to answer to Siri.
    static func soundsLikeName(_ word: String) -> Bool {
        guard word.count >= 3, word.count <= 8 else { return false }
        let ending = word.hasSuffix("ko") || word.hasSuffix("co") || word.hasSuffix("go") || word.hasSuffix("koh")
        return ending || distance(word, "tiko") <= 2
    }

    static func words(_ string: String) -> [String] {
        string.lowercased().replacingOccurrences(of: #"[^a-z0-9' ]"#, with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }

    static func isName(_ word: String) -> Bool {
        if names.contains(word) || learned.contains(word) { return true }
        let d = distance(word, "tiko")
        return (word.count >= 3 && word.count <= 6 && d <= 1) || (word.count >= 4 && word.count <= 6 && d == 2 && word.hasSuffix("o"))
    }

    /// The words after "Tiko" when the name appears near the start, else nil.
    static func afterName(_ string: String) -> String? {
        let list = words(string)
        for index in 0..<min(list.count, 5) {
            let pair = index + 1 < list.count ? list[index] + list[index + 1] : ""
            if isName(list[index]) { return strip(Array(list[(index + 1)...])) }
            if !pair.isEmpty && (names.contains(pair) || learned.contains(pair)) { return strip(Array(list[(index + 2)...])) }
        }
        return nil
    }

    /// The name as this user's voice is transcribed, for learning in voice training.
    static func spokenName(_ string: String) -> String? {
        let list = words(string).filter { !["hey", "hi", "hello", "ok", "okay"].contains($0) }
        guard let first = list.first else { return nil }
        if list.count >= 2 && list[0].count <= 2 { return list[0] + list[1] }
        return first
    }

    static func removeName(_ string: String) -> String {
        var list = words(string)
        while let first = list.first, ["hey", "hi", "hello", "ok", "okay"].contains(first) { list.removeFirst() }
        if let first = list.first, isName(first) { list.removeFirst() }
        else if list.count >= 2, names.contains(list[0] + list[1]) || learned.contains(list[0] + list[1]) { list.removeFirst(2) }
        return strip(list)
    }

    private static func strip(_ list: [String]) -> String {
        var list = list
        while let first = list.first, ["so", "uh", "um", "ah", "and", "oh", "please"].contains(first) { list.removeFirst() }
        return list.joined(separator: " ")
    }
}

final class DictationBox { weak var value: Dictation? }

// Streams 16 kHz mono samples into Apple's on-device transcriber.
@MainActor
final class Dictation {
    private let samples: AsyncStream<[Float]>.Continuation
    private let work: Task<String, Error>

    init(partial: @escaping @MainActor (String) -> Void) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        samples = continuation
        work = Task { try await Dictation.run(stream, partial: partial) }
    }

    func feed(_ chunk: [Float]) { samples.yield(chunk) }
    func cancel() { samples.finish(); work.cancel() }
    func finish() async throws -> String {
        samples.finish()
        return try await work.value
    }

    static func locale() async -> Locale {
        await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en-US")
    }

    static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    /// True when macOS already has the speech model for this language.
    static func ready() async -> Bool {
        let wanted = await locale().identifier(.bcp47)
        return await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == wanted }
    }

    private static func reservedLocale() async throws -> Locale {
        let wanted = await locale()
        if !(await AssetInventory.reservedLocales.contains { $0.identifier(.bcp47) == wanted.identifier(.bcp47) }) {
            _ = try await AssetInventory.reserve(locale: wanted)
        }
        return wanted
    }

    /// Speech recognition assets are separate from the Apple Intelligence model.
    static func install() async throws {
        let module = transcriber(try await reservedLocale())
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
    }

    private static func run(_ stream: AsyncStream<[Float]>, partial: @escaping @MainActor (String) -> Void) async throws -> String {
        let module = transcriber(try await reservedLocale())
        if !(await ready()) { try await install() }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw TikoError("Speech recognition isn’t available on this Mac.")
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.prepareToAnalyze(in: format)
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        let collector = Task { @MainActor in
            var final = "", volatile = ""
            for try await result in module.results {
                let text = String(result.text.characters)
                if result.isFinal { final += text; volatile = "" } else { volatile = text }
                partial(final + volatile)
            }
            return final
        }
        try await analyzer.start(inputSequence: input)
        let source = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let converter = source == format ? nil : AVAudioConverter(from: source, to: format)
        for await chunk in stream {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(chunk.count)) else { continue }
            buffer.frameLength = AVAudioFrameCount(chunk.count)
            chunk.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
            if let converter {
                let ratio = format.sampleRate / source.sampleRate
                guard let output = AVAudioPCMBuffer(pcmFormat: format,
                        frameCapacity: AVAudioFrameCount(Double(chunk.count) * ratio) + 32) else { continue }
                var supplied = false
                var error: NSError?
                converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true
                    status.pointee = .haveData
                    return buffer
                }
                feed.yield(AnalyzerInput(buffer: output))
            } else {
                feed.yield(AnalyzerInput(buffer: buffer))
            }
        }
        feed.finish()
        try Task.checkCancellation()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collector.value
    }
}
