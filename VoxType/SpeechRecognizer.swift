import Accelerate
import AVFoundation
import Darwin
import Foundation
import os
import whisper

/// On-device English (India) or Hinglish transcription with whisper.cpp (Metal).
/// Partial results come from re-decoding the growing audio window on a
/// fixed tick; the window is trimmed at segment boundaries so cost stays
/// bounded on long holds. Weights load on demand and unload after idle time.
final class SpeechRecognizer {
    private static let sampleRate = 16_000.0
    private static let tickInterval: TimeInterval = 1.2
    private static let maxWindowSeconds = 20.0
    private static let minSpeechSeconds = 0.3
    private static let minDecodeSamples = Int(sampleRate * 1.1)
    private static let silenceRMS: Float = 0.004
    private static let noSpeechProb: Float = 0.6
    private static let idleUnloadDelay: TimeInterval = 120
    private static let language = strdup("en")!
    private static let hindi = strdup("hi")!
    // Whisper reads the prompt as the text spoken just before the audio and
    // copies its style, so a sample (punctuation, numerals, British
    // spelling) works better than an instruction.
    private static let basePrompt = "Okay, I've organised the notes from today's meeting. Let's review them on Monday at 5 pm, and I'll share the report with the team."
    private static let beamSize: Int32 = 5
    // Input conditioning: high-pass corner, and how far quiet input is raised.
    private static let highPassHz = 80.0
    private static let targetRMS: Float = 0.05
    private static let maxGain: Float = 10
    private static let peakLimit: Float = 0.9
    private static let maxWholeSamples = Int(sampleRate * 60)
    private static let contextWords = 32
    // Devanagari prompt: a Latin prompt makes Whisper answer in English. `Hinglish.romanize` turns the output into Latin letters.
    private static let hinglishPrompt = "हाँ, मैं कल ऑफिस आऊँगा। ठीक है, मीटिंग पाँच बजे रखते हैं। तुम क्या कर रहे हो? बहुत धन्यवाद, भाई!"

    /// Per-session options, captured when a session starts.
    struct Config: Equatable {
        var language: DictationLanguage = .english
        var vocabulary: [String] = []
        var vadModelPath: String?
        /// Keep the session's audio for `RecordingStore`.
        var saveRecording = false
        var stablePartials = false

        var prompt: String {
            let head = switch language {
            case .english: SpeechRecognizer.basePrompt
            case .hinglish: SpeechRecognizer.hinglishPrompt
            }
            // Whisper only reads the last ~224 prompt tokens; keep the list short.
            let terms = vocabulary.prefix(60).joined(separator: ", ")
            return terms.isEmpty ? head : "\(head) Terms: \(terms)."
        }
    }
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
    )!
    private static let threads: Int32 = {
        var perf: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &perf, &size, nil, 0) == 0, perf > 0 {
            return max(1, min(8, perf))
        }
        return Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
    }()

    private struct Segment { let text: String; let t0: Int64 }
    private struct VADSlice { let origStart: Int; let outStart: Int; let count: Int }

    /// Lock-free-fast gate that lets main immediately abort an in-flight partial decode.
    private final class PartialGate {
        private let state = OSAllocatedUnfairLock(initialState: (active: 0, running: 0))
        func allow(_ id: Int) { state.withLock { $0.active = id } }
        func abort() { state.withLock { $0.active = 0 } }
        func begin(_ id: Int) -> Bool {
            state.withLock {
                $0.running = id
                return $0.active == id
            }
        }
        var shouldAbort: Bool {
            state.withLock { $0.active != $0.running }
        }
    }

    private static let abortCallback: ggml_abort_callback = { ptr in
        guard let ptr else { return false }
        return Unmanaged<PartialGate>.fromOpaque(ptr).takeUnretainedValue().shouldAbort
    }

    // Whisper queue only.
    private let queue = DispatchQueue(label: "com.nodio.whisper", qos: .userInitiated)
    private var ctx: OpaquePointer?
    private var loadedURL: URL?
    private var vadCtx: OpaquePointer?
    private var loadedVADPath: String?
    private var committed: [String] = []
    private var prevHyp: [String] = []
    private var qSession = 0
    private var qModelURL: URL?
    private var qPrompt = ""
    private var qVADPath: String?
    private var qLanguage: DictationLanguage = .english
    private var qStable = false
    private let partialGate = PartialGate()

    // Guarded by `lock` (audio thread + whisper queue + main).
    private let lock = NSLock()
    private var samples: [Float] = []
    private var whole: [Float] = []
    private var wholeLimit = 0
    private var keepRecording = false
    private var accepting = false
    private var converter: AVAudioConverter?
    private var convertBuffer: AVAudioPCMBuffer?

    // Main thread only.
    private(set) var modelURL: URL?
    private(set) var isLoaded = false
    var isReady: Bool { modelURL != nil }
    var isSessionBusy: Bool { isSessionActive }
    var onLoadStateChange: ((URL?) -> Void)?
    var onLoadFailure: ((URL) -> Void)?
    private var sessionID = 0
    private var isSessionActive = false
    private var pending = false
    private var timer: Timer?
    private var idleTimer: Timer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var onUpdate: ((String, Bool) -> Void)?

    init() {
        whisper_log_set({ _, _, _ in }, nil)
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in self?.unloadNow() }
        src.resume()
        memoryPressureSource = src
    }

    deinit {
        memoryPressureSource?.cancel()
        if let ctx { whisper_free(ctx) }
        if let vadCtx { whisper_vad_free(vadCtx) }
    }

    /// Sets the model file to load on demand. Unloads any previously loaded different model.
    func configure(modelURL: URL?) {
        let changed = self.modelURL != modelURL
        self.modelURL = modelURL
        cancelIdleUnload()
        guard changed else { return }
        partialGate.abort()
        queue.async { [weak self] in
            guard let self else { return }
            self.qModelURL = modelURL
            if self.loadedURL != modelURL {
                self.freeModelsOnQueue()
            }
        }
    }

    /// Pre-warms the configured model in the background before the first decode.
    func warmUp() {
        guard let url = modelURL else { return }
        cancelIdleUnload()
        queue.async { [weak self] in
            guard let self else { return }
            self.qModelURL = url
            let ok = self.ensureLoadedOnQueue(url)
            DispatchQueue.main.async {
                if ok, !self.isSessionActive { self.scheduleIdleUnload() }
            }
        }
    }

    /// Releases Whisper and VAD memory immediately when idle.
    func unloadNow() {
        guard !isSessionActive else { return }
        cancelIdleUnload()
        partialGate.abort()
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        whole.removeAll(keepingCapacity: false)
        converter = nil
        convertBuffer = nil
        lock.unlock()
        queue.async { [weak self] in
            self?.freeModelsOnQueue()
        }
    }

    private func scheduleIdleUnload() {
        cancelIdleUnload()
        guard isLoaded, !isSessionActive else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleUnloadDelay, repeats: false) { [weak self] _ in
            self?.unloadNow()
        }
    }

    private func cancelIdleUnload() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    /// Whisper queue only.
    private func ensureLoadedOnQueue(_ url: URL) -> Bool {
        if ctx != nil, loadedURL == url { return true }
        freeModelsOnQueue(keepVAD: true)
        let c: OpaquePointer? = autoreleasepool {
            var cp = whisper_context_default_params()
            cp.use_gpu = true
            cp.flash_attn = true
            return url.path.withCString { whisper_init_from_file_with_params($0, cp) }
        }
        ctx = c
        loadedURL = c != nil ? url : nil
        let loaded = c != nil
        Self.debugLog("model load \(loaded ? "ok" : "FAILED") — \(url.lastPathComponent)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isLoaded = loaded
            self.onLoadStateChange?(loaded ? url : nil)
            if !loaded, self.modelURL == url {
                self.modelURL = nil
                self.onLoadFailure?(url)
            }
        }
        return loaded
    }

    /// Whisper queue only.
    private func ensureVADOnQueue(_ path: String) -> OpaquePointer? {
        if let vadCtx, loadedVADPath == path { return vadCtx }
        if let old = vadCtx { whisper_vad_free(old); vadCtx = nil; loadedVADPath = nil }
        var vcp = whisper_vad_default_context_params()
        vcp.use_gpu = false
        vcp.n_threads = 2
        let v = path.withCString { whisper_vad_init_from_file_with_params($0, vcp) }
        vadCtx = v
        loadedVADPath = v != nil ? path : nil
        return v
    }

    /// Whisper queue only.
    private func freeModelsOnQueue(keepVAD: Bool = false) {
        let hadModel = ctx != nil
        autoreleasepool {
            if let old = ctx { whisper_free(old); ctx = nil; loadedURL = nil }
            if !keepVAD, let oldV = vadCtx { whisper_vad_free(oldV); vadCtx = nil; loadedVADPath = nil }
        }
        if hadModel {
            malloc_zone_pressure_relief(nil, 0)
            Self.debugLog("unloaded model on idle")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isLoaded else { return }
                self.isLoaded = false
                self.onLoadStateChange?(nil)
            }
        }
    }

    // MARK: - Live Session

    /// `onUpdate(text, isFinal)` gets the full best-guess transcript so far,
    /// on main. The last call (after `endLiveSession`) has `isFinal = true`.
    func startLiveSession(config: Config, onUpdate: @escaping (String, Bool) -> Void) {
        guard let url = modelURL else { return }
        cancelIdleUnload()
        timer?.invalidate()
        sessionID += 1
        let id = sessionID
        isSessionActive = true
        self.onUpdate = onUpdate
        pending = false
        partialGate.allow(id)

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        whole.removeAll(keepingCapacity: true)
        keepRecording = config.saveRecording
        wholeLimit = config.saveRecording ? .max : Self.maxWholeSamples + 1
        converter = nil
        accepting = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.committed = []
            self.prevHyp = []
            self.qSession = id
            self.qModelURL = url
            self.qPrompt = config.prompt
            self.qVADPath = config.vadModelPath
            self.qLanguage = config.language
            self.qStable = config.stablePartials
            _ = self.ensureLoadedOnQueue(url)
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            self?.tick(id)
        }
    }

    /// Safe to call from the audio render thread.
    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, buffer.frameLength > 0 else { return }

        let fmt = buffer.format
        if converter?.inputFormat != fmt {
            converter = AVAudioConverter(from: fmt, to: Self.targetFormat)
            converter?.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter?.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter?.downmix = true
        }
        guard let converter else { return }

        let cap = AVAudioFrameCount(Double(buffer.frameLength) * Self.sampleRate / fmt.sampleRate) + 64
        if convertBuffer == nil || convertBuffer!.frameCapacity < cap {
            convertBuffer = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: cap)
        }
        guard let out = convertBuffer else { return }
        out.frameLength = 0

        var consumed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, inStatus in
            if consumed { inStatus.pointee = .noDataNow; return nil }
            consumed = true
            inStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let ch = out.floatChannelData, out.frameLength > 0 else {
            if let err { Self.debugLog("convert error — \(err)") }
            return
        }
        let converted = UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))
        samples.append(contentsOf: converted)
        let room = wholeLimit - whole.count
        if room > 0 { whole.append(contentsOf: converted.prefix(room)) }
    }

    /// Runs one last full decode, delivers it through the session's
    /// `onUpdate`, then calls `onSettled` on main.
    func endLiveSession(onSettled: (() -> Void)? = nil) {
        timer?.invalidate()
        timer = nil
        partialGate.abort()

        // Taken here, not on the queue: a new session may reset it before the queue runs.
        lock.lock()
        let wasAccepting = accepting
        accepting = false
        let tail = samples
        let audio = whole
        let save = keepRecording
        samples.removeAll(keepingCapacity: false)
        whole.removeAll(keepingCapacity: false)
        converter = nil
        convertBuffer = nil
        lock.unlock()

        let id = sessionID
        let deliver = onUpdate
        onUpdate = nil
        guard wasAccepting else {
            isSessionActive = false
            scheduleIdleUnload()
            onSettled?()
            return
        }

        queue.async { [weak self] in
            var text = ""
            if let self, self.qSession == id {
                text = self.transcribe(final: true, whole: audio, finalWindow: tail)
                if save {
                    RecordingStore.save(samples: audio, sampleRate: Self.sampleRate, text: text, language: self.qLanguage)
                }
            }
            DispatchQueue.main.async {
                if let self, id == self.sessionID {
                    self.isSessionActive = false
                    deliver?(text, true)
                    self.scheduleIdleUnload()
                }
                onSettled?()
            }
        }
    }

    // MARK: - Decoding

    private func tick(_ id: Int) {
        guard id == sessionID, !pending else { return }
        pending = true
        queue.async { [weak self] in
            guard let self else { return }
            let text = self.qSession == id ? self.transcribe(final: false) : ""
            DispatchQueue.main.async {
                guard id == self.sessionID else { return }
                self.pending = false
                if !text.isEmpty { self.onUpdate?(text, false) }
            }
        }
    }

    /// Whisper queue only.
    private func transcribe(final: Bool, whole: [Float] = [], finalWindow: [Float]? = nil) -> String {
        if ctx == nil, let url = qModelURL, !ensureLoadedOnQueue(url) { return "" }

        if final, !qStable, !committed.isEmpty, whole.count <= Self.maxWholeSamples, Self.hasSpeech(whole) {
            let all = Self.words(decode(whole, final: true, context: []))
            if !all.isEmpty { return all.joined(separator: " ") }
        }

        let window: [Float]
        if let finalWindow {
            window = finalWindow
        } else {
            lock.lock()
            window = samples
            lock.unlock()
        }

        var hyp: [String] = []
        if Self.hasSpeech(window) {
            let segs = decode(window, final: final, context: committed)
            if !final, Double(window.count) / Self.sampleRate > Self.maxWindowSeconds,
               segs.count > 1, let last = segs.last, last.t0 > 0 {
                let head = Self.words(segs.dropLast())
                committed += head
                let cut = min(window.count, Int(Double(last.t0) / 100 * Self.sampleRate))
                lock.lock()
                samples.removeFirst(min(cut, samples.count))
                lock.unlock()
                hyp = Self.words([last])
                prevHyp = Array(prevHyp.dropFirst(head.count))
            } else {
                hyp = Self.words(segs)
            }
        }

        var shown = hyp
        if !final, qStable {
            shown = Array(hyp.prefix(TranscriptRepair.agreedPrefix(prevHyp, hyp)))
            if !hyp.isEmpty { prevHyp = hyp }
        } else if !final {
            // The trailing word of a partial is often cut mid-utterance; hold it back.
            shown = Array(hyp.dropLast())
        }
        return (committed + shown).joined(separator: " ")
    }

    private func decode(_ window: [Float], final: Bool, context: [String]) -> [Segment] {
        guard let ctx else { return [] }
        if !final, !partialGate.begin(qSession) { return [] }

        let conditioned = Self.condition(window)
        guard let (speech, slices) = extractSpeechOnQueue(conditioned) else { return [] }
        var pcm = speech
        if pcm.count < Self.minDecodeSamples {
            pcm.append(contentsOf: repeatElement(0, count: Self.minDecodeSamples - pcm.count))
        }

        // Beam search on the final pass only: more accurate but slower, and
        // partials have to keep up with the tick.
        var p = whisper_full_default_params(final ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        if final {
            p.beam_search.beam_size = Self.beamSize
        } else {
            p.greedy.best_of = 1
            p.temperature_inc = 0
            p.abort_callback = Self.abortCallback
            p.abort_callback_user_data = Unmanaged.passUnretained(partialGate).toOpaque()
        }
        p.n_threads = Self.threads
        p.audio_ctx = Self.audioContext(forSampleCount: pcm.count)
        // "en" makes Whisper translate Hindi speech; "hi" keeps the words as spoken.
        p.language = UnsafePointer(qLanguage == .english ? Self.language : Self.hindi)
        let tail = qLanguage == .english ? context.suffix(Self.contextWords).joined(separator: " ") : ""
        let prompt = tail.isEmpty ? qPrompt : "\(qPrompt) \(tail)"
        p.translate = false
        p.no_context = true
        p.single_segment = false
        p.print_special = false
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.suppress_blank = true
        p.suppress_nst = true
        p.no_speech_thold = Self.noSpeechProb

        let rc: Int32 = autoreleasepool {
            prompt.withCString { cp in
                p.initial_prompt = cp
                return pcm.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard rc == 0 else {
            if final || !partialGate.shouldAbort { Self.debugLog("whisper_full failed rc=\(rc)") }
            return []
        }

        return (0..<whisper_full_n_segments(ctx)).compactMap { i in
            guard whisper_full_get_segment_no_speech_prob(ctx, i) < Self.noSpeechProb,
                  let cstr = whisper_full_get_segment_text(ctx, i) else { return nil }
            let raw = String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = qLanguage == .hinglish ? Hinglish.romanize(raw) : raw
            guard !text.isEmpty, !Self.isNonSpeechTag(text) else { return nil }
            let rawT0 = whisper_full_get_segment_t0(ctx, i)
            let t0 = slices.isEmpty ? rawT0 : Self.mapToOriginalCentiseconds(rawT0, slices: slices)
            return Segment(text: text, t0: t0)
        }
    }

    /// Runs cached Silero VAD and concatenates speech segments with overlap padding.
    /// Returns nil when VAD confirms there is no speech in `pcm`.
    private func extractSpeechOnQueue(_ pcm: [Float]) -> ([Float], [VADSlice])? {
        guard let path = qVADPath, let vctx = ensureVADOnQueue(path) else {
            return (pcm, [])
        }
        let vp = whisper_vad_default_params()
        guard let segs = pcm.withUnsafeBufferPointer({
            whisper_vad_segments_from_samples(vctx, vp, $0.baseAddress, Int32($0.count))
        }) else { return (pcm, []) }
        defer { whisper_vad_free_segments(segs) }

        let nseg = Int(whisper_vad_segments_n_segments(segs))
        guard nseg > 0 else { return nil }

        let overlap = Int(vp.samples_overlap * Float(Self.sampleRate))
        var merged: [(start: Int, end: Int)] = []
        merged.reserveCapacity(nseg)
        for i in 0..<nseg {
            let s0 = max(0, Int(whisper_vad_segments_get_segment_t0(segs, Int32(i)) * 160) - overlap)
            let s1 = min(pcm.count, Int(whisper_vad_segments_get_segment_t1(segs, Int32(i)) * 160) + overlap)
            guard s1 > s0 else { continue }
            if let last = merged.last, s0 <= last.end {
                merged[merged.count - 1].end = max(last.end, s1)
            } else {
                merged.append((s0, s1))
            }
        }
        let total = merged.reduce(0) { $0 + ($1.end - $1.start) }
        guard total > 0 else { return nil }

        var out: [Float] = []
        out.reserveCapacity(max(total, Self.minDecodeSamples))
        var slices: [VADSlice] = []
        slices.reserveCapacity(merged.count)
        for range in merged {
            let count = range.end - range.start
            slices.append(VADSlice(origStart: range.start, outStart: out.count, count: count))
            out.append(contentsOf: pcm[range.start..<range.end])
        }
        return (out, slices)
    }

    private static func mapToOriginalCentiseconds(_ t0: Int64, slices: [VADSlice]) -> Int64 {
        let target = Int(Double(t0) / 100.0 * sampleRate)
        for s in slices where target < s.outStart + s.count {
            let orig = s.origStart + max(0, target - s.outStart)
            return Int64(Double(orig) / sampleRate * 100.0)
        }
        guard let last = slices.last else { return t0 }
        return Int64(Double(last.origStart + last.count) / sampleRate * 100.0)
    }

    /// Smallest 256-aligned encoder context >= 512 covering speech + 3 s headroom.
    /// Alignment to 256 is required by Metal FlashAttention; 0 uses full 30 s (1500).
    private static func audioContext(forSampleCount n: Int) -> Int32 {
        let secs = Double(n) / sampleRate
        let frames = Int(((secs + 3.0) * 50.0).rounded(.up))
        let aligned = max(512, ((frames + 255) / 256) * 256)
        return aligned >= 1500 ? 0 : Int32(aligned)
    }

    // MARK: - Input Conditioning

    /// High-pass (rumble, fan and mains hum), then raise quiet input towards
    /// speech level without clipping. Whisper and Silero VAD both do worse on
    /// very quiet audio. Loud input is left alone.
    private static func condition(_ x: [Float]) -> [Float] {
        guard !x.isEmpty,
              var hp = vDSP.Biquad(coefficients: highPass, channelCount: 1, sectionCount: 1, ofType: Float.self)
        else { return x }
        let y = hp.apply(input: x)
        let rms = vDSP.rootMeanSquare(y)
        let peak = vDSP.maximumMagnitude(y)
        guard rms > 0, peak > 0 else { return y }
        let gain = min(maxGain, targetRMS / rms, peakLimit / peak)
        return gain > 1 ? vDSP.multiply(gain, y) : y
    }

    /// 2nd-order Butterworth high-pass (RBJ cookbook) as [b0, b1, b2, a1, a2] / a0.
    private static let highPass: [Double] = {
        let w0 = 2 * Double.pi * highPassHz / sampleRate
        let alpha = sin(w0) / (2 * 0.5.squareRoot())
        let c = cos(w0)
        let a0 = 1 + alpha
        return [(1 + c) / 2 / a0, -(1 + c) / a0, (1 + c) / 2 / a0, -2 * c / a0, (1 - alpha) / a0]
    }()

    // MARK: - Helpers

    /// Whisper marks noise as e.g. "[BLANK_AUDIO]", "(music)", "*cough*".
    private static func isNonSpeechTag(_ s: String) -> Bool {
        guard let f = s.first, let l = s.last else { return true }
        return ("[(*".contains(f) && "])*".contains(l)) || s.allSatisfy { $0.isPunctuation || $0.isWhitespace }
    }

    private static func words(_ segs: some Sequence<Segment>) -> [String] {
        TranscriptRepair.collapseRepeats(segs.flatMap { $0.text.split(whereSeparator: \.isWhitespace).map(String.init) })
    }

    private static func hasSpeech(_ x: [Float]) -> Bool {
        Double(x.count) / sampleRate >= minSpeechSeconds && vDSP.rootMeanSquare(x) >= silenceRMS
    }

    static func debugLog(_ message: String) {
        #if DEBUG
        let line = "\(Date()): [Whisper] \(message)\n"
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("voxtype_debug.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: path)
        }
        #endif
    }
}
