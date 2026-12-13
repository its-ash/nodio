import Accelerate
import AVFoundation
import Foundation
import os

/// Captures microphone input via `AVAudioEngine` with:
/// - a fixed-capacity circular pre-roll ring buffer (zero audio-thread allocations),
/// - an adaptive 45 s post-dictation warm window (skipped for Bluetooth inputs so A2DP recovers immediately),
/// - CoreAudio hot-swap & configuration-change recovery,
/// - strict all-zero frame detection for broken/revoked microphone permissions.
final class AudioRecorder {
    /// Covers hotkey hold threshold plus engine wake delay.
    private static let maxPrerollSeconds = 2.0
    /// Unclaimed key-down prime timeout.
    private static let primeTimeout: TimeInterval = 3.0
    /// Post-dictation warm window for instant follow-up dictations before dismissing the macOS mic dot.
    private static let warmWindowTimeout: TimeInterval = 45.0

    typealias PCMHandler = (UnsafeBufferPointer<Float>, Double) -> Void

    /// Fixed-capacity circular ring buffer of mono Float32 samples at the active device sample rate.
    private struct RingBuffer {
        private var storage: [Float] = []
        private var writeIndex = 0
        private var count = 0
        private(set) var sampleRate: Double = 0

        mutating func configure(sampleRate: Double, maxSeconds: Double) {
            let cap = max(1024, Int((sampleRate * maxSeconds).rounded(.up)))
            if storage.count != cap {
                storage = [Float](repeating: 0, count: cap)
            }
            self.sampleRate = sampleRate
            writeIndex = 0
            count = 0
        }

        mutating func reset() {
            writeIndex = 0
            count = 0
        }

        mutating func push(_ samples: UnsafeBufferPointer<Float>) {
            let cap = storage.count
            guard cap > 0, !samples.isEmpty else { return }
            if samples.count >= cap {
                let tail = samples.count - cap
                storage.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: samples.baseAddress! + tail, count: cap)
                }
                writeIndex = 0
                count = cap
                return
            }
            let firstPart = min(samples.count, cap - writeIndex)
            let secondPart = samples.count - firstPart
            storage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: writeIndex).update(from: samples.baseAddress!, count: firstPart)
                if secondPart > 0 {
                    dst.baseAddress!.update(from: samples.baseAddress! + firstPart, count: secondPart)
                }
            }
            writeIndex = (writeIndex + samples.count) % cap
            count = min(cap, count + samples.count)
        }

        mutating func drain() -> ([Float], Double) {
            guard count > 0, !storage.isEmpty else { return ([], sampleRate) }
            let cap = storage.count
            var out = [Float](repeating: 0, count: count)
            let start = (writeIndex - count + cap) % cap
            let firstPart = min(count, cap - start)
            let secondPart = count - firstPart
            storage.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress! + start, count: firstPart)
                    if secondPart > 0 {
                        dst.baseAddress!.advanced(by: firstPart).update(from: src.baseAddress!, count: secondPart)
                    }
                }
            }
            writeIndex = 0
            count = 0
            return (out, sampleRate)
        }
    }

    private struct SharedState {
        var latestLevel: Float = 0
        var attached = false
        var pcmHandler: PCMHandler?
        var ring = RingBuffer()
        var sessionBuffers = 0
        var sessionPeak: Float = 0
    }

    private var engine: AVAudioEngine?
    private var engineDeviceUID = ""
    private var enginePreferBuiltIn = true
    private var activeIsBluetooth = false
    private var activeSampleRate: Double = 0
    private var warmFromSession = false
    private var powerTimer: Timer?
    private var powerHandler: ((Float) -> Void)?
    private var idleWork: DispatchWorkItem?
    private var deviceChangeWork: DispatchWorkItem?
    private var deviceObserver: AudioDeviceObserver?
    private var configObserver: NSObjectProtocol?
    /// Audio-thread-only mono downmix scratch buffer (only accessed serially on the CoreAudio tap).
    private var downmixScratch = [Float](repeating: 0, count: 4096)

    private let state = OSAllocatedUnfairLock(initialState: SharedState())

    private(set) var isRecording = false
    /// True when the last stopped recording received buffers that were all strictly 0.0 (e.g. broken TCC or muted hardware).
    private(set) var lastSessionWasSilentZero = false

    init() {
        deviceObserver = AudioDeviceObserver(queue: .main) { [weak self] in
            self?.scheduleDeviceChangeRecovery()
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleDeviceChangeRecovery()
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        teardown()
    }

    // MARK: - Public

    /// Opens the microphone ahead of a session (or extends a warm window).
    func prime(deviceUID: String, preferBuiltInOnBluetooth: Bool = true) {
        if engine != nil {
            if engineDeviceUID == deviceUID, enginePreferBuiltIn == preferBuiltInOnBluetooth,
               engine?.isRunning == true {
                if !warmFromSession { scheduleIdleTeardown(after: Self.primeTimeout) }
                return
            }
            guard !isRecording else { return }
            teardown()
        }
        warmFromSession = false
        guard startEngine(deviceUID: deviceUID, preferBuiltInOnBluetooth: preferBuiltInOnBluetooth) else { return }
        scheduleIdleTeardown(after: Self.primeTimeout)
    }

    /// Closes a freshly primed microphone that no session claimed; preserves an existing post-dictation warm window.
    func cancelPrime() {
        guard !isRecording else { return }
        if warmFromSession {
            scheduleIdleTeardown(after: Self.warmWindowTimeout)
        } else {
            teardown()
        }
    }

    /// Immediately closes any warm or active audio engine (e.g., before sleep or when changing mic settings).
    func teardownNow() {
        if isRecording {
            isRecording = false
            stopPowerMetering()
        }
        teardown()
    }

    /// Starts capturing into `pcmHandler` with instant pre-roll playback.
    /// `deviceUID` empty uses system default (or built-in mic when Bluetooth protection is enabled).
    @discardableResult
    func start(
        deviceUID: String,
        preferBuiltInOnBluetooth: Bool = true,
        powerHandler: @escaping (Float) -> Void,
        pcmHandler: PCMHandler? = nil
    ) -> Bool {
        guard !isRecording else { return true }
        cancelIdleTeardown()
        lastSessionWasSilentZero = false

        if engine != nil && (engineDeviceUID != deviceUID || enginePreferBuiltIn != preferBuiltInOnBluetooth || engine?.isRunning != true) {
            teardown()
        }
        if engine == nil, !startEngine(deviceUID: deviceUID, preferBuiltInOnBluetooth: preferBuiltInOnBluetooth) {
            return false
        }

        // Drain ring buffer and attach handler atomically under the unfair lock —
        // zero resampling on main thread; pcmHandler only appends raw Float32 slices.
        state.withLock { s in
            let (preroll, sr) = s.ring.drain()
            s.pcmHandler = pcmHandler
            s.attached = true
            s.sessionBuffers = 0
            s.sessionPeak = 0
            if let pcmHandler, !preroll.isEmpty, sr > 0 {
                let (_, peak) = preroll.withUnsafeBufferPointer { AudioDevices.level(mono: $0) }
                s.sessionBuffers = 1
                s.sessionPeak = peak
                preroll.withUnsafeBufferPointer { pcmHandler($0, sr) }
            }
        }

        self.powerHandler = powerHandler
        isRecording = true
        startPowerMetering()
        return true
    }

    /// Ends the active recording. Keeps the engine warm for 45 s on non-Bluetooth mics
    /// for instant follow-up dictations, or tears down immediately when `keepWarm` is false
    /// or when a Bluetooth mic is active (so A2DP stereo restores right away).
    func stop(keepWarm: Bool = true, completion: @escaping () -> Void) {
        if isRecording {
            isRecording = false
            stopPowerMetering()
        }
        let (buffers, peak) = state.withLock { s -> (Int, Float) in
            let stats = (s.sessionBuffers, s.sessionPeak)
            s.attached = false
            s.pcmHandler = nil
            s.latestLevel = 0
            s.ring.reset()
            return stats
        }
        lastSessionWasSilentZero = buffers >= 10 && peak == 0
        powerHandler = nil

        if keepWarm && !activeIsBluetooth && engine?.isRunning == true && !lastSessionWasSilentZero {
            warmFromSession = true
            scheduleIdleTeardown(after: Self.warmWindowTimeout)
        } else {
            warmFromSession = false
            teardown()
        }
        completion()
    }

    // MARK: - Engine Lifecycle

    private func startEngine(deviceUID: String, preferBuiltInOnBluetooth: Bool) -> Bool {
        let e = AVAudioEngine()
        let resolved = AudioDevices.resolveInput(uid: deviceUID, preferBuiltInOnBluetooth: preferBuiltInOnBluetooth)
        if let dev = resolved.device, !AudioDevices.select(dev, on: e) {
            NSLog("AudioRecorder: could not select \(dev.name), using default input")
        }
        let fmt = e.inputNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            NSLog("AudioRecorder: input has no channels")
            return false
        }

        state.withLock { s in
            s.attached = false
            s.pcmHandler = nil
            s.latestLevel = 0
            s.ring.configure(sampleRate: fmt.sampleRate, maxSeconds: Self.maxPrerollSeconds)
        }

        let sr = fmt.sampleRate
        e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            self?.handle(buffer, sampleRate: sr)
        }

        do {
            try e.start()
            engine = e
            engineDeviceUID = deviceUID
            enginePreferBuiltIn = preferBuiltInOnBluetooth
            activeIsBluetooth = resolved.isBluetooth
            activeSampleRate = sr
            return true
        } catch {
            NSLog("AudioRecorder: engine start failed — \(error)")
            e.stop()
            e.inputNode.removeTap(onBus: 0)
            e.reset()
            return false
        }
    }

    private func teardown() {
        cancelIdleTeardown()
        // Stop the engine first, then remove the tap. Removing the tap while
        // the engine is still running lets the CoreAudio IO thread call into a
        // torn-down tap (SIGSEGV in HALC_ProxyIOContext::IOWorkLoop).
        if let e = engine {
            engine = nil
            e.stop()
            e.inputNode.removeTap(onBus: 0)
            e.reset()
        }
        activeIsBluetooth = false
        activeSampleRate = 0
        warmFromSession = false
        powerHandler = nil
        state.withLock { s in
            s.latestLevel = 0
            s.attached = false
            s.pcmHandler = nil
            s.ring.reset()
        }
    }

    private func scheduleIdleTeardown(after delay: TimeInterval) {
        cancelIdleTeardown()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isRecording else { return }
            self.teardown()
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelIdleTeardown() {
        idleWork?.cancel()
        idleWork = nil
    }

    // MARK: - CoreAudio Hot-Swap Recovery

    private func scheduleDeviceChangeRecovery() {
        deviceChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.handleDeviceChange()
        }
        deviceChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func handleDeviceChange() {
        guard engine != nil else { return }
        if !isRecording {
            // In warm/primed standby: tear down cleanly so next press opens the fresh device/format.
            teardown()
            return
        }
        // Active recording: re-open engine onto the current valid device while keeping the session attached.
        let savedUID = engineDeviceUID
        let savedPreferBuiltIn = enginePreferBuiltIn
        let savedHandler = state.withLock { $0.pcmHandler }
        let savedPower = powerHandler
        teardown()
        guard startEngine(deviceUID: savedUID, preferBuiltInOnBluetooth: savedPreferBuiltIn) else {
            isRecording = false
            stopPowerMetering()
            return
        }
        state.withLock { s in
            s.pcmHandler = savedHandler
            s.attached = true
        }
        powerHandler = savedPower
    }

    // MARK: - Audio Thread

    /// Real-time CoreAudio tap callback: zero heap allocations on steady state, no resampling.
    private func handle(_ buffer: AVAudioPCMBuffer, sampleRate: Double) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData else { return }
        let chCount = Int(buffer.format.channelCount)

        if chCount == 1 {
            let mono = UnsafeBufferPointer(start: channels[0], count: frames)
            let (lvl, peak) = AudioDevices.level(mono: mono)
            state.withLockUnchecked { s in
                deliverMono(mono, level: lvl, peak: peak, sampleRate: sampleRate, state: &s)
            }
        } else {
            if downmixScratch.count < frames {
                downmixScratch = [Float](repeating: 0, count: frames)
            }
            downmixScratch.withUnsafeMutableBufferPointer { dst in
                guard let out = dst.baseAddress else { return }
                var gain = 1.0 / Float(chCount)
                vDSP_vsmul(channels[0], 1, &gain, out, 1, vDSP_Length(frames))
                for c in 1..<chCount {
                    vDSP_vsma(channels[c], 1, &gain, out, 1, out, 1, vDSP_Length(frames))
                }
                let mono = UnsafeBufferPointer(start: out, count: frames)
                let (lvl, peak) = AudioDevices.level(mono: mono)
                state.withLockUnchecked { s in
                    deliverMono(mono, level: lvl, peak: peak, sampleRate: sampleRate, state: &s)
                }
            }
        }
    }

    private func deliverMono(
        _ mono: UnsafeBufferPointer<Float>, level: Float, peak: Float, sampleRate: Double, state s: inout SharedState
    ) {
        s.latestLevel = level
        if s.attached {
            s.sessionBuffers += 1
            if peak > s.sessionPeak { s.sessionPeak = peak }
            s.pcmHandler?(mono, sampleRate)
        } else {
            s.ring.push(mono)
        }
    }

    // MARK: - Power Metering

    private func startPowerMetering() {
        powerTimer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in
            guard let self else { return }
            let level = self.state.withLock { $0.latestLevel }
            self.powerHandler?(level)
        }
    }

    private func stopPowerMetering() {
        powerTimer?.invalidate()
        powerTimer = nil
    }
}
