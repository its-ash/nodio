import Accelerate
import AVFoundation
import Combine
import CoreAudio
import Foundation

struct InputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32

    var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    var isBuiltIn: Bool {
        transportType == kAudioDeviceTransportTypeBuiltIn
    }
}

/// Observes CoreAudio device list and default-input changes using property listener blocks.
final class AudioDeviceObserver {
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock
    private var devicesAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var defaultInputAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    init(queue: DispatchQueue = .main, onChange: @escaping () -> Void) {
        self.queue = queue
        self.block = { _, _ in onChange() }
        let sys = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(sys, &devicesAddr, queue, block)
        AudioObjectAddPropertyListenerBlock(sys, &defaultInputAddr, queue, block)
    }

    deinit {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectRemovePropertyListenerBlock(sys, &devicesAddr, queue, block)
        AudioObjectRemovePropertyListenerBlock(sys, &defaultInputAddr, queue, block)
    }
}

enum AudioDevices {
    /// All devices with at least one input channel.
    static func inputs() -> [InputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            guard inputChannels(id) > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return InputDevice(id: id, uid: uid, name: name, transportType: transportType(id))
        }
    }

    static func device(uid: String) -> InputDevice? {
        uid.isEmpty ? nil : inputs().first { $0.uid == uid }
    }

    static func defaultInputDevice() -> InputDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return inputs().first { $0.id == id }
    }

    /// Resolves the input device to use. When System Default is a Bluetooth headset and
    /// `preferBuiltInOnBluetooth` is enabled, pins the built-in mic so A2DP stereo output
    /// does not drop to muffled mono HFP with a profile-switch stall.
    static func resolveInput(uid: String, preferBuiltInOnBluetooth: Bool) -> (device: InputDevice?, isBluetooth: Bool) {
        if !uid.isEmpty {
            if let dev = device(uid: uid) { return (dev, dev.isBluetooth) }
            // Saved device unplugged — fall back safely to default resolution below.
        }
        let def = defaultInputDevice()
        if preferBuiltInOnBluetooth, def?.isBluetooth == true,
           let builtIn = inputs().first(where: \.isBuiltIn) {
            return (builtIn, false)
        }
        return (nil, def?.isBluetooth ?? false)
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    /// Points an engine's input node at a device. Call before reading formats or starting.
    @discardableResult
    static func select(_ device: InputDevice?, on engine: AVAudioEngine) -> Bool {
        guard let device, let unit = engine.inputNode.audioUnit else { return device == nil }
        var id = device.id
        return AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &id, UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr
    }

    /// RMS level of a buffer mapped from -50…0 dB to 0…1.
    static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let ch = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        return level(mono: UnsafeBufferPointer(start: ch[0], count: Int(buffer.frameLength))).level
    }

    /// RMS level (0…1) and absolute peak for mono Float32 samples.
    static func level(mono: UnsafeBufferPointer<Float>) -> (level: Float, peak: Float) {
        guard !mono.isEmpty else { return (0, 0) }
        let rms = vDSP.rootMeanSquare(mono)
        let peak = vDSP.maximumMagnitude(mono)
        let db = 20 * log10(rms + 1e-8)
        return (max(0, min(1, (db + 50) / 50)), peak)
    }
}

/// Live input level for the Settings window mic test.
final class MicTester: ObservableObject {
    @Published private(set) var level: Float = 0
    @Published private(set) var running = false
    @Published private(set) var error: String?

    private var engine: AVAudioEngine?

    func start(uid: String) {
        stop()
        let e = AVAudioEngine()
        let resolved = AudioDevices.resolveInput(
            uid: uid, preferBuiltInOnBluetooth: AppSettings.shared.preferBuiltInMicOnBluetooth
        )
        AudioDevices.select(resolved.device, on: e)
        let fmt = e.inputNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { error = "No input available"; return }
        e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            let l = AudioDevices.level(buf)
            DispatchQueue.main.async { self?.level = l }
        }
        do {
            try e.start()
            engine = e
            running = true
            error = nil
        } catch {
            e.stop()
            e.inputNode.removeTap(onBus: 0)
            e.reset()
            self.error = error.localizedDescription
        }
    }

    func stop() {
        if let e = engine {
            engine = nil
            e.stop()
            e.inputNode.removeTap(onBus: 0)
            e.reset()
        }
        running = false
        level = 0
    }

    deinit { stop() }
}
