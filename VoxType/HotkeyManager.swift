import AppKit
import ApplicationServices
import Carbon
import CoreGraphics

/// Manages a global Quartz Event Tap for the chosen modifier hotkey.
/// - Hold: `onPress` after hold threshold, `onSpeculativeRelease` immediately on Fn key-up,
///   `onRelease` after blip confirmation.
/// - Hands-free: double tap fires `onToggle`; while recording, single tap fires `onToggle`.
/// - Hardening: Secure-Input-safe tap recovery, wake/session re-registration, 500 ms hardware
///   stuck-key watchdog, chord cancellation, and Escape cancel.
final class HotkeyManager {
    private let onPress: () -> Void
    private let onRelease: () -> Void
    private let onToggle: () -> Void
    private let onCancel: () -> Void
    private let onSpeculativeRelease: () -> Void
    private let onSpeculativeCancel: () -> Void
    private let isSessionActive: () -> Bool
    private let isRecordingActive: () -> Bool
    /// Fresh key down, before the hold threshold. Lets the app open the mic early.
    private let onKeyDown: () -> Void
    /// The key down did not become a hold (tap or chord).
    private let onKeyCancel: () -> Void

    /// Main thread only.
    var hotkey: HotkeyChoice = .fn {
        didSet { if hotkey != oldValue { resetKeyState() } }
    }
    var handsFreeEnabled = true

    private static let doubleTapWindow: TimeInterval = 0.4
    private static let holdThreshold: TimeInterval = 0.30
    /// Tightened Fn blip debounce (overlapped with speculative decode so perceived wait is ~0 ms).
    private static let releaseDebounce: TimeInterval = 0.24
    private static let stuckKeyPollInterval: TimeInterval = 0.50
    private static let escapeKeyCode: Int64 = 53

    private var lastTapAt: Date?
    /// Another key was pressed while the hotkey was down (e.g. Fn+F11, ⌘C).
    private var chorded = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fnDown = false
    private var pendingRelease: DispatchWorkItem?
    private var pendingPress: DispatchWorkItem?
    private var stuckKeyTimer: Timer?
    private var secureInputRetryTimer: Timer?
    /// True once the hold threshold elapsed and `onPress` fired.
    private var pressFired = false

    init(
        onPress: @escaping () -> Void,
        onRelease: @escaping () -> Void,
        onToggle: @escaping () -> Void,
        onCancel: @escaping () -> Void = {},
        onSpeculativeRelease: @escaping () -> Void = {},
        onSpeculativeCancel: @escaping () -> Void = {},
        isSessionActive: @escaping () -> Bool,
        isRecordingActive: @escaping () -> Bool,
        onKeyDown: @escaping () -> Void = {},
        onKeyCancel: @escaping () -> Void = {}
    ) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.onToggle = onToggle
        self.onCancel = onCancel
        self.onSpeculativeRelease = onSpeculativeRelease
        self.onSpeculativeCancel = onSpeculativeCancel
        self.isSessionActive = isSessionActive
        self.isRecordingActive = isRecordingActive
        self.onKeyDown = onKeyDown
        self.onKeyCancel = onKeyCancel
    }

    /// Reads macOS `com.apple.HIToolbox` → `AppleFnUsageType` (0 = Do Nothing).
    static func fnSystemUsageType() -> Int? {
        guard let val = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) else {
            return nil
        }
        return (val as? NSNumber)?.intValue
    }

    /// True when macOS binds a lone Fn/Globe press to Emoji, Input Switching, or Dictation.
    static var hasConflictingFnSystemSetting: Bool {
        (fnSystemUsageType() ?? 1) != 0
    }

    /// True if the chosen trigger key is currently physically held down according to HID hardware state.
    var isTriggerPhysicallyDown: Bool {
        CGEventSource.flagsState(.hidSystemState).contains(hotkey.flag)
    }

    private func resetKeyState() {
        pendingPress?.cancel()
        pendingRelease?.cancel()
        pendingPress = nil
        pendingRelease = nil
        stopStuckKeyWatchdog()
        fnDown = false
        pressFired = false
        chorded = false
        lastTapAt = nil
    }

    deinit { stop() }

    // MARK: - Public

    func checkAccessibilityAndStart() {
        let trusted = AXIsProcessTrusted()
        HotkeyManager.debugLog("checkAccessibilityAndStart: trusted=\(trusted)")
        if trusted {
            start()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.checkAccessibilityAndStart()
            }
        }
    }

    /// Verifies or rebuilds the Quartz Event Tap after display sleep, screen lock, or fast user switch.
    func recoverAfterWakeOrSessionSwitch() {
        if pressFired && !isTriggerPhysicallyDown {
            HotkeyManager.debugLog("wake/session switch found stale hold -> releasing")
            resetKeyState()
            onRelease()
        }
        guard AXIsProcessTrusted() else {
            checkAccessibilityAndStart()
            return
        }
        if let tap = eventTap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) {
                if IsSecureEventInputEnabled() {
                    scheduleSecureInputTapRecovery()
                } else {
                    CGEvent.tapEnable(tap: tap, enable: true)
                    if !CGEvent.tapIsEnabled(tap: tap) {
                        HotkeyManager.debugLog("tapEnable failed on wake, recreating tap")
                        stop()
                        start()
                    }
                }
            }
        } else {
            HotkeyManager.debugLog("tap missing/invalid on wake, recreating")
            stop()
            start()
        }
    }

    static func debugLog(_ message: String) {
        #if DEBUG
        let line = "\(Date()): [Hotkey] \(message)\n"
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

    // MARK: - Private Tap Lifecycle

    private func start() {
        guard eventTap == nil else { return }

        let mask: CGEventTapLocation = .cgSessionEventTap
        let eventsOfInterest: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: mask,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventsOfInterest,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            HotkeyManager.debugLog("tapCreate FAILED, retrying in 2s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.start()
            }
            return
        }

        HotkeyManager.debugLog("tapCreate succeeded, tap installed")
        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        secureInputRetryTimer?.invalidate()
        secureInputRetryTimer = nil
        stopStuckKeyWatchdog()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }

    private func handleTapDisabled() {
        if IsSecureEventInputEnabled() {
            // Avoid spin-looping tapEnable while password/secure input owns the event stream.
            scheduleSecureInputTapRecovery()
            return
        }
        guard let tap = eventTap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        if !CGEvent.tapIsEnabled(tap: tap) {
            DispatchQueue.main.async { [weak self] in
                self?.stop()
                self?.start()
            }
        }
    }

    private func scheduleSecureInputTapRecovery() {
        guard secureInputRetryTimer == nil else { return }
        secureInputRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard !IsSecureEventInputEnabled() else { return }
            timer.invalidate()
            self.secureInputRetryTimer = nil
            self.recoverAfterWakeOrSessionSwitch()
        }
    }

    // MARK: - Stuck-Key Watchdog

    private func startStuckKeyWatchdog() {
        stopStuckKeyWatchdog()
        stuckKeyTimer = Timer.scheduledTimer(withTimeInterval: Self.stuckKeyPollInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.pressFired, self.fnDown else {
                self.stopStuckKeyWatchdog()
                return
            }
            guard self.pendingRelease == nil else { return }
            if !self.isTriggerPhysicallyDown {
                HotkeyManager.debugLog("stuck-key watchdog detected released hardware key")
                if self.hotkey == .fn {
                    self.onSpeculativeRelease()
                    self.confirmReleaseAfterDebounce(confirmationsLeft: 1)
                } else {
                    self.finishHoldRelease()
                }
            }
        }
    }

    private func stopStuckKeyWatchdog() {
        stuckKeyTimer?.invalidate()
        stuckKeyTimer = nil
    }

    private func finishHoldRelease() {
        pendingRelease?.cancel()
        pendingRelease = nil
        stopStuckKeyWatchdog()
        fnDown = false
        pressFired = false
        onRelease()
    }

    // MARK: - C Callback

    private let callback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
        return manager.handleEvent(type: type, event: event)
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            handleTapDisabled()
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Self.escapeKeyCode && isSessionActive() {
                HotkeyManager.debugLog("Escape pressed while session active -> onCancel")
                resetKeyState()
                DispatchQueue.main.async { [weak self] in self?.onCancel() }
                return Unmanaged.passUnretained(event)
            }
            if fnDown && !pressFired && !chorded {
                HotkeyManager.debugLog("key pressed while hotkey held, treating as shortcut")
                chorded = true
                pendingPress?.cancel()
                pendingPress = nil
                onKeyCancel()
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else { return Unmanaged.passUnretained(event) }

        let flags = event.flags
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let hasFlag = flags.contains(hotkey.flag)
        // Fn is the only owner of its flag. Right-side keys share their flag
        // with the left key, so only their own key code may start a press.
        let fnPressed = (hotkey == .fn || hotkey.keyCodes.contains(code)) ? hasFlag : (fnDown && hasFlag)

        if fnPressed && pendingRelease != nil {
            HotkeyManager.debugLog("fn re-pressed within debounce window, cancelling pending release")
            pendingRelease?.cancel()
            pendingRelease = nil
            onSpeculativeCancel()
        } else if fnPressed && !fnDown {
            fnDown = true
            chorded = false
            pressFired = false
            HotkeyManager.debugLog("hotkey pressed, waiting for \(Self.holdThreshold)s hold threshold")
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.fnDown else { return }
                self.pressFired = true
                self.startStuckKeyWatchdog()
                HotkeyManager.debugLog("hotkey held past threshold -> onPress")
                self.onPress()
            }
            pendingPress = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold, execute: work)
            onKeyDown()
        } else if !fnPressed && fnDown && pendingRelease == nil {
            pendingPress?.cancel()
            pendingPress = nil
            if pressFired {
                if hotkey == .fn {
                    HotkeyManager.debugLog("fn flag cleared -> speculative decode + debounce")
                    onSpeculativeRelease()
                    confirmReleaseAfterDebounce(confirmationsLeft: 2)
                } else {
                    HotkeyManager.debugLog("hotkey released -> onRelease")
                    finishHoldRelease()
                }
            } else {
                fnDown = false
                if !chorded {
                    onKeyCancel()
                    handleTap()
                }
                chorded = false
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func handleTap() {
        guard handsFreeEnabled else {
            HotkeyManager.debugLog("tap ignored, hands-free off")
            return
        }
        if isRecordingActive() {
            HotkeyManager.debugLog("tap during recording -> onToggle (stop)")
            lastTapAt = nil
            onToggle()
        } else if let last = lastTapAt, Date().timeIntervalSince(last) < Self.doubleTapWindow {
            HotkeyManager.debugLog("double tap -> onToggle (start)")
            lastTapAt = nil
            onToggle()
        } else {
            lastTapAt = Date()
        }
    }

    /// Confirms Fn release across two spaced HID hardware-state checkpoints while speculative
    /// decoding runs in parallel. If Fn goes back down, `fnPressed && !fnDown` cancels both.
    private func confirmReleaseAfterDebounce(confirmationsLeft: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillUp = !self.isTriggerPhysicallyDown
            guard stillUp else {
                HotkeyManager.debugLog("fn reads down on HID recheck, aborting release")
                self.pendingRelease = nil
                self.onSpeculativeCancel()
                return
            }
            if confirmationsLeft > 1 {
                self.confirmReleaseAfterDebounce(confirmationsLeft: confirmationsLeft - 1)
            } else {
                HotkeyManager.debugLog("fn released -> onRelease")
                self.finishHoldRelease()
            }
        }
        pendingRelease = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseDebounce / 2, execute: work)
    }
}
