import Accelerate
import AVFoundation
import Darwin
import Foundation
import os
import whisper

/// On-device English (India) or Hinglish transcription with whisper.cpp (Metal).
///
/// Performance architecture:
/// - Audio thread never locks Whisper or runs `AVAudioConverter`; it appends mono Float32 into
///   a lightweight unfair-locked staging buffer that is drained and resampled on `whisperQueue`.
/// - Default batch mode runs zero Whisper decodes during short utterances (<18 s), avoiding GPU
///   contention and queue stalls at key release; long monologues commit clauses in the background
///   at natural Silero VAD pauses so only the last clause waits for release.
/// - Speculative final decoding starts immediately on Fn release while blip debounce runs,
///   cutting debounce time out of perceived release-to-land latency.
/// - Tuned Silero VAD pre-gate, pre-tokenized prompt (`<= 224` tokens), greedy final decode
///   (with temperature fallback intact), and phantom/prompt-echo rejection keep output fast and clean.
final class SpeechRecognizer {
    static let sampleRate = 16_000.0
    private static let liveTickInterval: TimeInterval = 1.2
    private static let batchMonitorInterval: TimeInterval = 0.55
    private static let maxLiveWindowSeconds = 20.0
    private static let batchPauseChunkMinSeconds = 18.0
    private static let batchHardChunkMaxSeconds = 26.0
    private static let batchTrailingSilenceSeconds = 0.6
    private static let batchTrailingSilenceRMS: Float = 0.008
    private static let minSpeechSeconds = 0.2
    private static let minDecodeSamples = Int(sampleRate * 1.1)
    private static let silenceRMS: Float = 0.004
    private static let noSpeechProb: Float = 0.6
    private static let language = strdup("en")!
    private static let hindi = strdup("hi")!
    // Whisper reads the prompt as text spoken just before the audio and copies its style.
    private static let basePrompt = "Okay, I've organised the notes from today's meeting. Let's review them on Monday at 5 pm, and I'll share the report with the team."
    private static let beamSize: Int32 = 5
    // Input conditioning: 80 Hz high-pass and gentle boost for quiet speech.
    private static let highPassHz = 80.0
    private static let targetRMS: Float = 0.05
    private static let maxGain: Float = 10
    private static let peakLimit: Float = 0.9
    private static let maxWholeSamples = Int(sampleRate * 60)
    private static let contextWords = 32
    // Devanagari prompt: Latin prompts make Whisper answer in English. `Hinglish.romanize` turns output into Latin letters.
    private static let hinglishPrompt = "हाँ, मैं कल ऑफिस आऊँगा। ठीक है, मीटिंग पाँच बजे रखते हैं। तुम क्या कर रहे हो? बहुत धन्यवाद, भाई!"

    struct Timing: Equatable {
        var encodeMs: Float = 0
        var decodeMs: Float = 0
        var promptMs: Float = 0
        var wallMs: Double = 0
        var audioSeconds: Double = 0
        var speechSeconds: Double = 0
        var usedSpeculative = false
    }

    /// Per-session options, captured when a session starts.
    struct Config: Equatable {
        var language: DictationLanguage = .english
        var vocabulary: [String] = []
        var vadModelPath: String?
        /// Keep the session's audio for `RecordingStore`.
        var saveRecording = false
        /// Live typing inserts agreed words while speaking.
        var stablePartials = false
        /// Show partial transcript updates in the HUD while speaking (off = fastest batch-on-release).
        var livePreview = false
        /// Use beam search (size 5) on the final pass instead of fast greedy (`best_of = 1`).
        var beamSearch = false

        var usesPeriodicPartials: Bool { stablePartials || livePreview }

        var basePrompt: String {
            switch language {
            case .english: SpeechRecognizer.basePrompt
            case .hinglish: SpeechRecognizer.hinglishPrompt
            }
        }

        var prompt: String {
            // Token cap (<= 224) is enforced strictly via `whisper_tokenize`.
            let terms = vocabulary.prefix(80).joined(separator: ", ")
            return terms.isEmpty ? basePrompt : "\(basePrompt) Terms: \(terms)."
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

    private struct Segment {
        let text: String
        let t0: Int64
        let noSpeechProb: Float
    }
    private struct VADSlice { let origStart: Int; let outStart: Int; let count: Int }

    /// Fast unfair-locked abort gate so main can abort partials, speculative decodes, or Esc-cancelled finals.
    private final class AbortGate {
        private struct State {
            var activeSession = 0
            var generation = 0
            var runningSession = 0
            var runningGeneration = 0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        @discardableResult
        func allow(session: Int) -> Int {
            state.withLock { s in
                s.activeSession = session
                s.generation &+= 1
                return s.generation
            }
        }

        func currentGeneration(for session: Int) -> Int? {
            state.withLock { s in
                s.activeSession == session ? s.generation : nil
            }
        }

        func abortCurrent() {
            state.withLock { s in
                s.generation &+= 1
            }
        }

        func abortSession() {
            state.withLock { s in
                s.activeSession = 0
                s.generation &+= 1
            }
        }

        func begin(session: Int, generation: Int) -> Bool {
            state.withLock { s in
                guard s.activeSession == session, s.generation == generation else { return false }
                s.runningSession = session
                s.runningGeneration = generation
                return true
            }
        }

        var shouldAbort: Bool {
            state.withLock { s in
                s.activeSession != s.runningSession || s.generation != s.runningGeneration
            }
        }
    }

    private static let abortCallback: ggml_abort_callback = { ptr in
        guard let ptr else { return false }
        return Unmanaged<AbortGate>.fromOpaque(ptr).takeUnretainedValue().shouldAbort
    }

    /// Raw mono PCM staging inbox between the audio thread and `whisperQueue`.
    private struct RawInbox {
        var accepting = false
        var chunks: [(samples: [Float], sampleRate: Double)] = []
        var current: [Float] = []
        var currentRate: Double = 0
    }

    private struct SpeculativeResult {
        let session: Int
        let sampleCount: Int
        let text: String
        let timing: Timing
    }

    // Whisper queue only.
    private let queue = DispatchQueue(label: "com.nodio.whisper", qos: .userInitiated)
    private var ctx: OpaquePointer?
    private var loadedURL: URL?
    private var vadCtx: OpaquePointer?
    private var loadedVADPath: String?
    private var qSamples: [Float] = []
    private var qWhole: [Float] = []
    private var qWholeLimit = 0
    private var qKeepRecording = false
    private var qConverter: AVAudioConverter?
    private var qConverterRate: Double = 0
    private var committed: [String] = []
    private var prevHyp: [String] = []
    private var qSession = 0
    private var qModelURL: URL?
    private var qConfig = Config()
    private var cachedPromptText = ""
    private var cachedPromptModel: URL?
    private var cachedPromptTokens: [whisper_token] = []
    private var speculativeResult: SpeculativeResult?

    // Shared audio thread <-> whisper queue <-> main.
    private let rawInbox = OSAllocatedUnfairLock(initialState: RawInbox())
    private let abortGate = AbortGate()

    // Main thread only.
    private(set) var modelURL: URL?
    private(set) var isLoaded = false
    private(set) var lastTiming = Timing()
    var idleUnloadDelay: TimeInterval = 600
    var isReady: Bool { modelURL != nil }
    var isSessionBusy: Bool { isSessionActive }
    var onLoadStateChange: ((URL?) -> Void)?
    var onLoadFailure: ((URL) -> Void)?
    private var sessionID = 0
    private var isSessionActive = false
    private var speculativeActive = false
    private var pending = false
    private var currentConfig = Config()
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
        abortGate.abortSession()
        queue.async { [weak self] in
            guard let self else { return }
            self.qModelURL = modelURL
            if self.loadedURL != modelURL {
                self.freeModelsOnQueue()
            }
        }
    }

    /// Updates idle eviction timeout and reschedules if currently idle and loaded.
    func setIdleUnloadDelay(_ seconds: TimeInterval) {
        idleUnloadDelay = max(0, seconds)
        if isLoaded && !isSessionActive {
            scheduleIdleUnload()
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
        abortGate.abortSession()
        rawInbox.withLock { box in
            box.accepting = false
            box.chunks.removeAll(keepingCapacity: false)
            box.current.removeAll(keepingCapacity: false)
            box.currentRate = 0
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.qSamples.removeAll(keepingCapacity: false)
            self.qWhole.removeAll(keepingCapacity: false)
            self.qConverter = nil
            self.qConverterRate = 0
            self.speculativeResult = nil
            self.freeModelsOnQueue()
        }
    }

    private func scheduleIdleUnload() {
        cancelIdleUnload()
        guard isLoaded, !isSessionActive, idleUnloadDelay > 0 else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: idleUnloadDelay, repeats: false) { [weak self] _ in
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
            #if arch(x86_64)
            cp.flash_attn = false
            #else
            cp.flash_attn = true
            #endif
            return url.path.withCString { whisper_init_from_file_with_params($0, cp) }
        }
        ctx = c
        loadedURL = c != nil ? url : nil
        cachedPromptModel = nil
        cachedPromptText = ""
        cachedPromptTokens = []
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
        cachedPromptModel = nil
        cachedPromptText = ""
        cachedPromptTokens = []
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

    /// `onUpdate(text, isFinal)` gets the transcript on main. The last call after
    /// `endLiveSession` has `isFinal = true`.
    func startLiveSession(config: Config, onUpdate: @escaping (String, Bool) -> Void) {
        guard let url = modelURL else { return }
        cancelIdleUnload()
        timer?.invalidate()
        sessionID += 1
        let id = sessionID
        isSessionActive = true
        speculativeActive = false
        currentConfig = config
        self.onUpdate = onUpdate
        pending = false
        _ = abortGate.allow(session: id)

        rawInbox.withLock { box in
            box.chunks.removeAll(keepingCapacity: true)
            box.current.removeAll(keepingCapacity: true)
            if box.current.capacity < 48_000 * 3 { box.current.reserveCapacity(48_000 * 3) }
            box.currentRate = 0
            box.accepting = true
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.qSamples.removeAll(keepingCapacity: true)
            self.qWhole.removeAll(keepingCapacity: true)
            self.qKeepRecording = config.saveRecording
            self.qWholeLimit = config.saveRecording ? .max : (config.usesPeriodicPartials ? Self.maxWholeSamples + 1 : 0)
            self.qConverter?.reset()
            self.committed = []
            self.prevHyp = []
            self.speculativeResult = nil
            self.qSession = id
            self.qModelURL = url
            self.qConfig = config
            _ = self.ensureLoadedOnQueue(url)
            if let vadPath = config.vadModelPath {
                _ = self.ensureVADOnQueue(vadPath)
            }
        }

        if config.usesPeriodicPartials {
            timer = Timer.scheduledTimer(withTimeInterval: Self.liveTickInterval, repeats: true) { [weak self] _ in
                self?.liveTick(id)
            }
        } else {
            timer = Timer.scheduledTimer(withTimeInterval: Self.batchMonitorInterval, repeats: true) { [weak self] _ in
                self?.batchMonitorTick(id)
            }
        }
    }

    /// Safe to call from the real-time CoreAudio thread: no resampling, no Whisper lock.
    func feedRaw(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        guard !samples.isEmpty, sampleRate > 0 else { return }
        rawInbox.withLockUnchecked { box in
            guard box.accepting else { return }
            if box.currentRate != 0 && abs(box.currentRate - sampleRate) > 1.0 && !box.current.isEmpty {
                box.chunks.append((box.current, box.currentRate))
                box.current = []
                box.currentRate = sampleRate
            } else if box.currentRate == 0 {
                box.currentRate = sampleRate
            }
            box.current.append(contentsOf: samples)
        }
    }

    /// Starts a speculative final decode on Fn release while blip debounce runs.
    /// Audio capture stays open; if Fn goes back down, call `cancelSpeculativeFinal()`.
    func beginSpeculativeFinal() {
        guard isSessionActive, !currentConfig.usesPeriodicPartials, !speculativeActive else { return }
        let id = sessionID
        let gen = abortGate.allow(session: id)
        speculativeActive = true
        queue.async { [weak self] in
            guard let self, self.qSession == id else { return }
            self.drainInboxOnQueue()
            let snapCount = self.qSamples.count
            guard snapCount > 0 else { return }
            let wallStart = CFAbsoluteTimeGetCurrent()
            let (text, timing) = self.transcribeBatchFinalOnQueue(
                window: self.qSamples, session: id, generation: gen, wallStart: wallStart
            )
            if !self.abortGate.shouldAbort {
                self.speculativeResult = SpeculativeResult(
                    session: id, sampleCount: snapCount, text: text, timing: timing
                )
            }
        }
    }

    /// Aborts a speculative final decode when Fn returns down during debounce.
    func cancelSpeculativeFinal() {
        guard speculativeActive else { return }
        speculativeActive = false
        let id = sessionID
        abortGate.abortCurrent()
        _ = abortGate.allow(session: id)
        queue.async { [weak self] in
            guard let self, self.qSession == id else { return }
            self.speculativeResult = nil
        }
    }

    /// Immediately aborts an active recording or in-flight transcription (e.g. Escape key).
    func cancelLiveSession() {
        timer?.invalidate()
        timer = nil
        speculativeActive = false
        pending = false
        onUpdate = nil
        abortGate.abortSession()
        rawInbox.withLock { box in
            box.accepting = false
            box.chunks.removeAll(keepingCapacity: false)
            box.current.removeAll(keepingCapacity: false)
            box.currentRate = 0
        }
        isSessionActive = false
        sessionID += 1
        queue.async { [weak self] in
            guard let self else { return }
            self.qSamples.removeAll(keepingCapacity: false)
            self.qWhole.removeAll(keepingCapacity: false)
            self.committed = []
            self.prevHyp = []
            self.speculativeResult = nil
        }
        scheduleIdleUnload()
    }

    /// Runs one final decode (or reuses a completed/in-flight speculative decode), delivers it
    /// through `onUpdate`, then calls `onSettled` on main.
    func endLiveSession(onSettled: (() -> Void)? = nil) {
        timer?.invalidate()
        timer = nil

        let wasSpeculative = speculativeActive
        speculativeActive = false

        let id = sessionID
        let finalGen: Int
        if wasSpeculative, let existingGen = abortGate.currentGeneration(for: id) {
            // Keep the speculative final decode running instead of aborting and redoing it.
            finalGen = existingGen
        } else {
            abortGate.abortCurrent()
            finalGen = abortGate.allow(session: id)
        }

        let wasAccepting = rawInbox.withLock { box -> Bool in
            let was = box.accepting
            box.accepting = false
            return was
        }

        let deliver = onUpdate
        onUpdate = nil
        guard wasAccepting else {
            isSessionActive = false
            scheduleIdleUnload()
            onSettled?()
            return
        }

        let wallStart = CFAbsoluteTimeGetCurrent()
        queue.async { [weak self] in
            var text = ""
            var timing = Timing()
            if let self, self.qSession == id {
                self.drainInboxOnQueue()

                if wasSpeculative, let spec = self.speculativeResult, spec.session == id {
                    let extraCount = self.qSamples.count - spec.sampleCount
                    let extraHasSpeech: Bool
                    if extraCount > 0 {
                        let tail = Array(self.qSamples[spec.sampleCount...])
                        extraHasSpeech = Self.hasSpeech(tail)
                    } else {
                        extraHasSpeech = false
                    }
                    if !extraHasSpeech {
                        text = spec.text
                        timing = spec.timing
                        timing.usedSpeculative = true
                        timing.wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000.0
                        Self.debugLog(String(format: "speculative hit — release->done %.0f ms (enc %.0f / dec %.0f)",
                                             timing.wallMs, timing.encodeMs, timing.decodeMs))
                    } else {
                        let freshGen = self.abortGate.allow(session: id)
                        (text, timing) = self.transcribeBatchFinalOnQueue(
                            window: self.qSamples, session: id, generation: freshGen, wallStart: wallStart
                        )
                    }
                } else if self.qConfig.usesPeriodicPartials {
                    (text, timing) = self.transcribeLiveFinalOnQueue(
                        session: id, generation: finalGen, wallStart: wallStart
                    )
                } else {
                    (text, timing) = self.transcribeBatchFinalOnQueue(
                        window: self.qSamples, session: id, generation: finalGen, wallStart: wallStart
                    )
                }

                if self.qKeepRecording {
                    let rec = !self.qWhole.isEmpty ? self.qWhole : self.qSamples
                    RecordingStore.save(samples: rec, sampleRate: Self.sampleRate, text: text, language: self.qConfig.language)
                }
                self.qSamples.removeAll(keepingCapacity: false)
                self.qWhole.removeAll(keepingCapacity: false)
                self.speculativeResult = nil
            }
            DispatchQueue.main.async {
                if let self, id == self.sessionID {
                    self.isSessionActive = false
                    self.lastTiming = timing
                    deliver?(text, true)
                    self.scheduleIdleUnload()
                }
                onSettled?()
            }
        }
    }

    // MARK: - Benchmark Helper

    /// Synchronous helper for reproducible benchmarks/tests on 16 kHz Float32 audio.
    func transcribeForBenchmark(pcm16k: [Float], config: Config) -> (text: String, timing: Timing) {
        guard let url = modelURL else { return ("", Timing()) }
        return queue.sync {
            self.qModelURL = url
            self.qConfig = config
            self.committed = []
            self.prevHyp = []
            self.qSession += 1
            let id = self.qSession
            let gen = self.abortGate.allow(session: id)
            guard self.ensureLoadedOnQueue(url) else { return ("", Timing()) }
            if let vad = config.vadModelPath { _ = self.ensureVADOnQueue(vad) }
            let start = CFAbsoluteTimeGetCurrent()
            return self.transcribeBatchFinalOnQueue(window: pcm16k, session: id, generation: gen, wallStart: start)
        }
    }

    // MARK: - Periodic / Pause-Triggered Monitoring

    private func liveTick(_ id: Int) {
        guard id == sessionID, !pending else { return }
        pending = true
        let gen = abortGate.currentGeneration(for: id) ?? abortGate.allow(session: id)
        queue.async { [weak self] in
            guard let self else { return }
            let text = self.qSession == id ? self.transcribeLivePartialOnQueue(session: id, generation: gen) : ""
            DispatchQueue.main.async {
                guard id == self.sessionID else { return }
                self.pending = false
                if !text.isEmpty { self.onUpdate?(text, false) }
            }
        }
    }

    /// Lightweight batch monitor: resamples incoming audio incrementally while speaking, and
    /// only invokes Whisper during long monologues (>18 s) at natural speech pauses.
    private func batchMonitorTick(_ id: Int) {
        guard id == sessionID, !pending, !speculativeActive else { return }
        pending = true
        let gen = abortGate.currentGeneration(for: id) ?? abortGate.allow(session: id)
        queue.async { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { [weak self] in
                    guard let self, id == self.sessionID else { return }
                    self.pending = false
                }
            }
            guard self.qSession == id else { return }
            self.drainInboxOnQueue()

            let seconds = Double(self.qSamples.count) / Self.sampleRate
            guard seconds >= Self.batchPauseChunkMinSeconds else { return }

            let hitCeiling = seconds >= Self.batchHardChunkMaxSeconds
            let tailCount = min(self.qSamples.count, Int(Self.sampleRate * Self.batchTrailingSilenceSeconds))
            let tailQuiet = tailCount > 0 && self.qSamples.suffix(tailCount).withUnsafeBufferPointer { buf in
                vDSP.rootMeanSquare(buf) < Self.batchTrailingSilenceRMS
            }
            guard hitCeiling || tailQuiet else { return }

            let window = self.qSamples
            guard Self.hasSpeech(window) else {
                self.qSamples.removeAll(keepingCapacity: true)
                return
            }
            let (segs, _) = self.decodeOnQueue(
                window, final: false, needTimestamps: false, context: self.committed, session: id, generation: gen
            )
            guard !self.abortGate.shouldAbort else { return }
            let chunkWords = Self.words(segs)
            if !chunkWords.isEmpty { self.committed += chunkWords }
            // Keep a tiny 150 ms overlap only on forced ceiling cuts.
            if hitCeiling {
                let keep = min(self.qSamples.count, Int(Self.sampleRate * 0.15))
                self.qSamples.removeFirst(self.qSamples.count - keep)
            } else {
                self.qSamples.removeAll(keepingCapacity: true)
            }
        }
    }

    // MARK: - Worker-Queue Audio Drain & Resampling

    private func drainInboxOnQueue() {
        let (chunks, tail, tailRate) = rawInbox.withLock { box -> ([(samples: [Float], sampleRate: Double)], [Float], Double) in
            let c = box.chunks
            let t = box.current
            let r = box.currentRate
            box.chunks.removeAll(keepingCapacity: true)
            box.current.removeAll(keepingCapacity: true)
            return (c, t, r)
        }
        for (samples, rate) in chunks where !samples.isEmpty && rate > 0 {
            appendResampledOnQueue(samples, sourceRate: rate)
        }
        if !tail.isEmpty && tailRate > 0 {
            appendResampledOnQueue(tail, sourceRate: tailRate)
        }
    }

    private func appendResampledOnQueue(_ input: [Float], sourceRate: Double) {
        let out16k: [Float]
        if abs(sourceRate - Self.sampleRate) < 1.0 {
            out16k = input
        } else {
            out16k = resampleOnQueue(input, from: sourceRate)
        }
        guard !out16k.isEmpty else { return }
        qSamples.append(contentsOf: out16k)
        if qWholeLimit > 0 {
            let room = qWholeLimit - qWhole.count
            if room > 0 { qWhole.append(contentsOf: out16k.prefix(room)) }
        }
    }

    private func resampleOnQueue(_ input: [Float], from sourceRate: Double) -> [Float] {
        guard let srcFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false
        ) else { return [] }

        if qConverter == nil || abs(qConverterRate - sourceRate) > 1.0 {
            qConverter = AVAudioConverter(from: srcFmt, to: Self.targetFormat)
            qConverter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            qConverter?.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
            qConverterRate = sourceRate
        }
        guard let converter = qConverter,
              let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(input.count)),
              let inCh = inBuf.floatChannelData else { return [] }

        inBuf.frameLength = AVAudioFrameCount(input.count)
        input.withUnsafeBufferPointer { inCh[0].update(from: $0.baseAddress!, count: input.count) }

        let expectedOut = AVAudioFrameCount(Double(input.count) * Self.sampleRate / sourceRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: expectedOut) else { return [] }

        var consumed = false
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, inStatus in
            if consumed { inStatus.pointee = .noDataNow; return nil }
            consumed = true
            inStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, let outCh = outBuf.floatChannelData, outBuf.frameLength > 0 else {
            if let err { Self.debugLog("resample error — \(err)") }
            return []
        }
        return Array(UnsafeBufferPointer(start: outCh[0], count: Int(outBuf.frameLength)))
    }

    // MARK: - Decoding Paths (Whisper Queue Only)

    private func transcribeBatchFinalOnQueue(
        window: [Float], session: Int, generation: Int, wallStart: CFAbsoluteTime
    ) -> (String, Timing) {
        if ctx == nil, let url = qModelURL, !ensureLoadedOnQueue(url) { return ("", Timing()) }
        var tailWords: [String] = []
        var timing = Timing()
        if Self.hasSpeech(window) {
            let (segs, t) = decodeOnQueue(
                window, final: true, needTimestamps: false, context: committed, session: session, generation: generation
            )
            tailWords = Self.words(segs)
            timing = t
        }
        timing.wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000.0
        let all = TranscriptRepair.collapseRepeats(committed + tailWords)
        return (all.joined(separator: " "), timing)
    }

    private func transcribeLivePartialOnQueue(session: Int, generation: Int) -> String {
        if ctx == nil, let url = qModelURL, !ensureLoadedOnQueue(url) { return "" }
        drainInboxOnQueue()

        let window = qSamples
        var hyp: [String] = []
        if Self.hasSpeech(window) {
            let needTrim = Double(window.count) / Self.sampleRate > Self.maxLiveWindowSeconds
            let (segs, _) = decodeOnQueue(
                window, final: false, needTimestamps: needTrim, context: committed, session: session, generation: generation
            )
            if needTrim, segs.count > 1, let last = segs.last, last.t0 > 0 {
                let head = Self.words(segs.dropLast())
                committed += head
                let cut = min(window.count, Int(Double(last.t0) / 100 * Self.sampleRate))
                qSamples.removeFirst(min(cut, qSamples.count))
                hyp = Self.words([last])
                prevHyp = Array(prevHyp.dropFirst(head.count))
            } else {
                hyp = Self.words(segs)
            }
        }

        var shown = hyp
        if qConfig.stablePartials {
            shown = Array(hyp.prefix(TranscriptRepair.agreedPrefix(prevHyp, hyp)))
            if !hyp.isEmpty { prevHyp = hyp }
        } else {
            shown = Array(hyp.dropLast())
        }
        return (committed + shown).joined(separator: " ")
    }

    private func transcribeLiveFinalOnQueue(
        session: Int, generation: Int, wallStart: CFAbsoluteTime
    ) -> (String, Timing) {
        if ctx == nil, let url = qModelURL, !ensureLoadedOnQueue(url) { return ("", Timing()) }
        if !qConfig.stablePartials, !committed.isEmpty, qWhole.count <= Self.maxWholeSamples, Self.hasSpeech(qWhole) {
            let (segs, t0) = decodeOnQueue(
                qWhole, final: true, needTimestamps: false, context: [], session: session, generation: generation
            )
            var t = t0
            t.wallMs = (CFAbsoluteTimeGetCurrent() - wallStart) * 1000.0
            let all = Self.words(segs)
            if !all.isEmpty { return (all.joined(separator: " "), t) }
        }
        return transcribeBatchFinalOnQueue(window: qSamples, session: session, generation: generation, wallStart: wallStart)
    }

    private func decodeOnQueue(
        _ window: [Float], final: Bool, needTimestamps: Bool, context: [String], session: Int, generation: Int
    ) -> ([Segment], Timing) {
        guard let ctx else { return ([], Timing()) }
        guard abortGate.begin(session: session, generation: generation) else { return ([], Timing()) }

        var timing = Timing()
        timing.audioSeconds = Double(window.count) / Self.sampleRate

        let rawRMS = vDSP.rootMeanSquare(window)
        let conditioned = Self.condition(window)
        guard let (speech, slices) = extractSpeechOnQueue(conditioned) else { return ([], timing) }
        let speechSeconds = Double(speech.count) / Self.sampleRate
        timing.speechSeconds = speechSeconds

        var pcm = speech
        if pcm.count < Self.minDecodeSamples {
            pcm.append(contentsOf: repeatElement(0, count: Self.minDecodeSamples - pcm.count))
        }

        let useBeam = final && qConfig.beamSearch
        var p = whisper_full_default_params(useBeam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        if useBeam {
            p.beam_search.beam_size = Self.beamSize
        } else if final {
            p.greedy.best_of = 1
            // Keep whisper.cpp default temperature_inc (0.2) active so repetition/entropy fallback still works.
        } else {
            p.greedy.best_of = 1
            p.temperature_inc = 0
        }
        p.abort_callback = Self.abortCallback
        p.abort_callback_user_data = Unmanaged.passUnretained(abortGate).toOpaque()
        p.n_threads = Self.threads
        p.audio_ctx = Self.audioContext(forSampleCount: pcm.count)
        p.language = UnsafePointer(qConfig.language == .english ? Self.language : Self.hindi)
        p.translate = false
        p.no_context = true
        p.no_timestamps = !needTimestamps
        p.single_segment = false
        p.print_special = false
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.suppress_blank = true
        p.suppress_nst = true
        p.no_speech_thold = Self.noSpeechProb

        let tail = qConfig.language == .english ? context.suffix(Self.contextWords).joined(separator: " ") : ""
        let promptStr = tail.isEmpty ? qConfig.prompt : "\(qConfig.prompt) \(tail)"
        let promptTokens = promptTokensOnQueue(ctx: ctx, prompt: promptStr)

        whisper_reset_timings(ctx)
        let rc: Int32 = autoreleasepool {
            promptTokens.withUnsafeBufferPointer { tokBuf in
                p.initial_prompt = nil
                p.prompt_tokens = tokBuf.isEmpty ? nil : tokBuf.baseAddress
                p.prompt_n_tokens = Int32(tokBuf.count)
                return pcm.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
            }
        }
        if let wt = whisper_get_timings(ctx) {
            timing.encodeMs = wt.pointee.encode_ms
            timing.decodeMs = wt.pointee.decode_ms
            timing.promptMs = wt.pointee.prompt_ms
        }
        guard rc == 0 else {
            if !abortGate.shouldAbort { Self.debugLog("whisper_full failed rc=\(rc)") }
            return ([], timing)
        }

        let nSeg = whisper_full_n_segments(ctx)
        var segments: [Segment] = []
        segments.reserveCapacity(Int(nSeg))
        for i in 0..<nSeg {
            let nsp = whisper_full_get_segment_no_speech_prob(ctx, i)
            guard nsp < Self.noSpeechProb,
                  let cstr = whisper_full_get_segment_text(ctx, i) else { continue }
            let raw = String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = qConfig.language == .hinglish ? Hinglish.romanize(raw) : raw
            guard !text.isEmpty, !Self.isNonSpeechTag(text) else { continue }
            if TranscriptRepair.isPhantomHallucination(
                text, speechSeconds: speechSeconds, noSpeechProb: nsp, rawRMS: rawRMS
            ) {
                Self.debugLog("dropped phantom: \(text)")
                continue
            }
            if TranscriptRepair.isPromptEcho(
                text, vocabulary: qConfig.vocabulary, basePrompt: qConfig.basePrompt,
                speechSeconds: speechSeconds, noSpeechProb: nsp
            ) {
                Self.debugLog("dropped prompt echo: \(text)")
                continue
            }
            let rawT0 = needTimestamps ? whisper_full_get_segment_t0(ctx, i) : 0
            let t0 = (!needTimestamps || slices.isEmpty) ? rawT0 : Self.mapToOriginalCentiseconds(rawT0, slices: slices)
            segments.append(Segment(text: text, t0: t0, noSpeechProb: nsp))
        }
        return (segments, timing)
    }

    /// Pre-tokenizes the prompt once per (model, prompt), enforcing whisper's `<= 223` token ceiling.
    private func promptTokensOnQueue(ctx: OpaquePointer, prompt: String) -> [whisper_token] {
        if cachedPromptModel == loadedURL, cachedPromptText == prompt {
            return cachedPromptTokens
        }
        guard !prompt.isEmpty else {
            cachedPromptModel = loadedURL
            cachedPromptText = ""
            cachedPromptTokens = []
            return []
        }
        let maxPromptTokens = max(1, Int(whisper_n_text_ctx(ctx)) / 2 - 1)
        let cap = max(512, prompt.utf8.count + 16)
        var buf = [whisper_token](repeating: 0, count: cap)
        let n = prompt.withCString { cstr in
            whisper_tokenize(ctx, cstr, &buf, Int32(buf.count))
        }
        let tokens: [whisper_token]
        if n > 0 {
            tokens = Array(buf.prefix(min(Int(n), maxPromptTokens)))
        } else if n < 0 {
            var bigger = [whisper_token](repeating: 0, count: Int(-n) + 1)
            let n2 = prompt.withCString { whisper_tokenize(ctx, $0, &bigger, Int32(bigger.count)) }
            tokens = n2 > 0 ? Array(bigger.prefix(min(Int(n2), maxPromptTokens))) : []
        } else {
            tokens = []
        }
        cachedPromptModel = loadedURL
        cachedPromptText = prompt
        cachedPromptTokens = tokens
        return tokens
    }

    /// Runs cached Silero VAD with tuned thresholds and concatenates speech segments with padding.
    /// Returns nil when VAD confirms there is no speech in `pcm`.
    private func extractSpeechOnQueue(_ pcm: [Float]) -> ([Float], [VADSlice])? {
        guard let path = qConfig.vadModelPath, let vctx = ensureVADOnQueue(path) else {
            return (pcm, [])
        }
        var vp = whisper_vad_default_params()
        vp.threshold = 0.35
        vp.min_speech_duration_ms = 200
        vp.min_silence_duration_ms = 500
        vp.speech_pad_ms = 300
        vp.samples_overlap = 0.1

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
    /// speech level without clipping. Loud input is left alone.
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
