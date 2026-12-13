import AppKit
import ApplicationServices
import AVFoundation
import Combine
import UserNotifications

@main
enum VoxTypeApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

/// Last successfully transcribed text, accessible from the menu bar.
final class TranscriptionStore: ObservableObject {
    @Published var lastTranscription: String?
}

/// Data for one dictation, captured when it starts.
private final class Session {
    let start = Date()
    let live: Bool
    let bundleID: String?
    let appName: String?
    let style: AppStyle
    var finalRaw = ""
    var liveText = ""
    var audioWasAllZero = false

    init(live: Bool, app: NSRunningApplication?, overrides: [String: AppStyle]) {
        self.live = live
        bundleID = app?.bundleIdentifier
        appName = app?.localizedName
        style = AppStyle.for(bundleID: app?.bundleIdentifier, overrides: overrides)
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private enum SessionPhase: Equatable {
        case idle
        case armed
        case recordingHold
        case recordingLocked
        case processing
        case injecting
    }

    private enum PendingStart { case hold, locked }

    private var statusItem: NSStatusItem!
    private var hotkeyManager: HotkeyManager!
    private let audioRecorder = AudioRecorder()
    private let speechRecognizer = SpeechRecognizer()
    private let textInjector = TextInjector()
    private let hudController = HUDWindowController()
    private lazy var models = ModelCenter(recognizer: speechRecognizer)
    private lazy var settingsWindow = SettingsWindowController(models: models)
    private lazy var onboarding = OnboardingWindowController(models: models)
    private let settings = AppSettings.shared
    private let history = HistoryStore.shared
    let transcriptionStore = TranscriptionStore()

    private var phase: SessionPhase = .idle
    private var pendingStart: PendingStart?
    private var session: Session?
    private var bag = Set<AnyCancellable>()
    private var warmUpWork: DispatchWorkItem?
    private var menuBarIcon: NSImage?
    private var workspaceObservers: [NSObjectProtocol] = []

    private static let warmUpDelay: TimeInterval = 0.12

    private var isRecording: Bool { phase == .recordingHold || phase == .recordingLocked }
    private var isBusy: Bool { phase == .recordingHold || phase == .recordingLocked || phase == .processing || phase == .injecting }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UNUserNotificationCenter.current().delegate = self

        AccessibilityTrust.resetIfNewBuild()
        setupMenuBar()
        setupHotkey()
        models.onReadyAfterDownload = { [weak self] in
            guard let self else { return }
            ReadyNotifier.post(hotkey: self.settings.hotkey.title)
        }
        models.activate()
        setupUpdateChecks()
        setupWorkspaceObservers()
        setupAudioSettingsObservers()

        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if !OnboardingWindowController.isDone || !micOK || !AXIsProcessTrusted() {
            onboarding.show()
        } else {
            requestMicrophonePermissionOnLaunch()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    private func setupUpdateChecks() {
        UpdateService.shared.canAutoInstallNow = { [weak self] in
            guard let self else { return false }
            return !self.isBusy && !self.speechRecognizer.isSessionBusy
        }
        UpdateService.shared.start()
    }

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.audioRecorder.teardownNow()
                self?.models.unloadIfIdle()
            }
        })
        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hotkeyManager?.recoverAfterWakeOrSessionSwitch()
            }
        })
        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hotkeyManager?.recoverAfterWakeOrSessionSwitch()
            }
        })
    }

    private func setupAudioSettingsObservers() {
        settings.$micUID.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                guard let self, !self.isRecording else { return }
                self.audioRecorder.teardownNow()
            }
            .store(in: &bag)
        settings.$preferBuiltInMicOnBluetooth.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                guard let self, !self.isRecording else { return }
                self.audioRecorder.teardownNow()
            }
            .store(in: &bag)
    }

    func applicationWillTerminate(_ notification: Notification) {
        audioRecorder.teardownNow()
        UpdateService.shared.stop()
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
    }

    // MARK: - Feedback

    private enum FeedbackEvent { case start, stop, failed }

    private func playFeedback(_ event: FeedbackEvent) {
        guard settings.soundFeedback else { return }
        switch event {
        case .start: NSSound(named: "Tink")?.play()
        case .stop: NSSound(named: "Pop")?.play()
        case .failed: NSSound(named: "Basso")?.play()
        }
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = loadMenuBarIcon()
                ?? NSImage(systemSymbolName: "mic.circle.fill", accessibilityDescription: "Nodio")
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        rebuildMenu(menu)

        models.$phase
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateStatusIcon($0) }
            .store(in: &bag)
    }

    private func updateStatusIcon(_ phase: ModelCenter.Phase) {
        guard let button = statusItem.button else { return }
        let symbol: String? = switch phase {
        case .downloading, .verifying, .loading: "arrow.down.circle"
        case .failed, .missing: "exclamationmark.triangle"
        case .ready: nil
        }
        let image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: phase.hudMessage) }
            ?? loadMenuBarIcon()
            ?? NSImage(systemSymbolName: "mic.circle.fill", accessibilityDescription: "Nodio")
        image?.isTemplate = true
        button.image = image
        button.toolTip = phase == .ready ? "Nodio: ready" : "Nodio: \(phase.hudMessage)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        func add(_ title: String, _ action: Selector?, key: String = "", on: Bool? = nil, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.isEnabled = enabled && action != nil
            if let on { item.state = on ? .on : .off }
        }

        add("Nodio", nil)
        menu.addItem(.separator())
        let key = settings.hotkey.title
        add("Hold \(key) to Record", nil)
        if settings.handsFree { add("Double-Tap \(key) for Hands-Free", nil) }
        menu.addItem(.separator())

        if let last = transcriptionStore.lastTranscription {
            let preview = last.replacingOccurrences(of: "\n", with: " ")
            add("Copy Last Message: \(preview.prefix(30))\(preview.count > 30 ? "…" : "")", #selector(copyLastMessage), key: "c")
        } else {
            add("Copy Last Message", #selector(copyLastMessage), key: "c", enabled: false)
        }

        menu.addItem(.separator())
        add(models.status, models.canRetry ? #selector(retryModel) : nil)
        add("Live Typing", #selector(toggleLiveTyping), on: settings.liveTyping)
        let lang = NSMenu()
        for l in DictationLanguage.allCases {
            let item = lang.addItem(withTitle: l.title, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = l.rawValue
            item.state = settings.language == l ? .on : .off
        }
        menu.addItem(withTitle: "Language: \(settings.language.title)", action: nil, keyEquivalent: "").submenu = lang
        add("Sound Feedback", #selector(toggleSoundFeedback), on: settings.soundFeedback)

        menu.addItem(.separator())
        add("Setup Guide…", #selector(openOnboarding))
        add("History…", #selector(openHistory), key: "y")
        add("Settings…", #selector(openSettings), key: ",")
        switch UpdateService.shared.phase {
        case .downloading(let p):
            add("Downloading Update (\(Int((p * 100).rounded()))%)…", #selector(showUpdateWindow))
        case .installing:
            add("Installing Update & Restarting…", nil)
        default:
            if let rel = UpdateService.shared.availableRelease {
                add("Update to v\(rel.version) & Restart…", #selector(installAvailableUpdate))
            } else {
                add("Check for Updates…", #selector(checkForUpdates))
            }
        }
        menu.addItem(.separator())
        add("Reset App Injection Profiles", #selector(resetInjectionProfiles))
        add("Check Permissions…", #selector(openPermissions))
        menu.addItem(.separator())
        add("Quit Nodio", #selector(quitApp), key: "q")
    }

    @objc private func toggleLiveTyping() { settings.liveTyping.toggle() }
    @objc private func selectLanguage(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String, let l = DictationLanguage(rawValue: raw) { settings.language = l }
    }
    @objc private func toggleSoundFeedback() { settings.soundFeedback.toggle() }
    @objc private func retryModel() { models.retry() }
    @objc private func openSettings() { settingsWindow.show(.general) }
    @objc private func openOnboarding() { onboarding.show() }
    @objc private func openHistory() { settingsWindow.show(.history) }
    @objc private func checkForUpdates() { UpdateService.shared.checkForUpdates(userInitiated: true) }
    @objc private func showUpdateWindow() { UpdateWindowController.shared.show() }
    @objc private func installAvailableUpdate() {
        UpdateWindowController.shared.show()
        UpdateService.shared.installAvailableUpdate()
    }
    @objc private func resetInjectionProfiles() { InjectionProfileStore.shared.reset() }
    @objc private func quitApp() { NSApp.terminate(self) }

    @objc private func copyLastMessage() {
        guard let text = transcriptionStore.lastTranscription else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        NSSound.beep()
    }

    private func loadMenuBarIcon() -> NSImage? {
        if let menuBarIcon { return menuBarIcon }
        guard let url = Bundle.main.url(forResource: "mic", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        menuBarIcon = image
        return image
    }

    @objc private func openPermissions() {
        for pane in ["Privacy_Accessibility", "Privacy_Microphone"] {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Permissions

    private func requestMicPermission(completion: @escaping (Bool) -> Void) {
        if #available(macOS 14, *) {
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }

    private func requestMicrophonePermissionOnLaunch() {
        let denied: Bool
        let undetermined: Bool
        if #available(macOS 14, *) {
            let s = AVAudioApplication.shared.recordPermission
            denied = s == .denied
            undetermined = s == .undetermined
        } else {
            let s = AVCaptureDevice.authorizationStatus(for: .audio)
            denied = s == .denied || s == .restricted
            undetermined = s == .notDetermined
        }
        if denied {
            alertMicPermissionDenied()
        } else if undetermined {
            requestMicPermission { [weak self] granted in
                if !granted { self?.alertMicPermissionDenied() }
            }
        }
    }

    private func alertMicPermissionDenied() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Nodio Needs Microphone Access"
        alert.informativeText = "Nodio requires microphone permission to transcribe your voice to text. Please grant access in System Settings → Privacy → Microphone."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Dismiss")
        if alert.runModal() == .alertFirstButtonReturn { openPermissions() }
    }

    // MARK: - Hotkey

    private func setupHotkey() {
        hotkeyManager = HotkeyManager(
            onPress: { [weak self] in self?.startRecording(mode: .hold) },
            onRelease: { [weak self] in self?.stopRecording() },
            onToggle: { [weak self] in
                guard let self else { return }
                self.isRecording ? self.stopRecording() : self.startRecording(mode: .locked)
            },
            onCancel: { [weak self] in self?.cancelActiveSession() },
            onSpeculativeRelease: { [weak self] in
                guard let self, self.phase == .recordingHold else { return }
                self.speechRecognizer.beginSpeculativeFinal()
            },
            onSpeculativeCancel: { [weak self] in
                self?.speechRecognizer.cancelSpeculativeFinal()
            },
            isSessionActive: { [weak self] in self?.isBusy ?? false },
            isRecordingActive: { [weak self] in self?.isRecording ?? false },
            onKeyDown: { [weak self] in self?.primeMicrophone() },
            onKeyCancel: { [weak self] in self?.cancelPrime() }
        )
        hotkeyManager.hotkey = settings.hotkey
        hotkeyManager.handsFreeEnabled = settings.handsFree

        settings.$hotkeyRaw.removeDuplicates()
            .sink { [weak self] raw in self?.hotkeyManager.hotkey = HotkeyChoice(rawValue: raw) ?? .fn }
            .store(in: &bag)
        settings.$handsFree.removeDuplicates()
            .sink { [weak self] on in self?.hotkeyManager.handsFreeEnabled = on }
            .store(in: &bag)

        hotkeyManager.checkAccessibilityAndStart()
    }

    // MARK: - Push-to-Talk State Machine

    private func primeMicrophone() {
        guard !isRecording, models.isReady, micAuthorized else { return }
        if phase == .idle { phase = .armed }
        audioRecorder.prime(
            deviceUID: settings.micUID,
            preferBuiltInOnBluetooth: settings.preferBuiltInMicOnBluetooth
        )
        warmUpWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.models.warmUp() }
        warmUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.warmUpDelay, execute: work)
    }

    private func cancelPrime() {
        warmUpWork?.cancel()
        warmUpWork = nil
        pendingStart = nil
        if phase == .armed { phase = .idle }
        audioRecorder.cancelPrime()
    }

    private var micAuthorized: Bool {
        if #available(macOS 14, *) {
            return AVAudioApplication.shared.recordPermission == .granted
        }
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func startRecording(mode: PendingStart) {
        guard !isRecording else { return }
        // Re-entry guard: if previous utterance is still finishing decode/injection,
        // queue this dictation cleanly instead of dropping the previous transcript.
        if phase == .processing || phase == .injecting || speechRecognizer.isSessionBusy {
            pendingStart = mode
            audioRecorder.prime(
                deviceUID: settings.micUID,
                preferBuiltInOnBluetooth: settings.preferBuiltInMicOnBluetooth
            )
            debugLog("startRecording deferred — previous session still finishing")
            return
        }
        guard models.isReady else {
            phase = .idle
            debugLog("startRecording ignored — model not ready: \(models.status)")
            hudController.show()
            showFailure(models.phase.hudMessage)
            models.retry()
            if case .failed = models.phase { onboarding.show() }
            return
        }

        phase = mode == .hold ? .recordingHold : .recordingLocked
        pendingStart = nil
        warmUpWork?.cancel()
        warmUpWork = nil
        models.warmUp()
        debugLog("startRecording called (\(mode))")

        requestMicPermission { [weak self] granted in
            guard let self, self.isRecording else { return }
            guard granted else {
                self.phase = .idle
                self.audioRecorder.cancelPrime()
                self.openPermissions()
                return
            }

            let s = Session(
                live: self.settings.liveTyping,
                app: NSWorkspace.shared.frontmostApplication,
                overrides: self.settings.appStyles
            )
            self.session = s
            if s.live { self.textInjector.beginLiveStream() }

            self.hudController.show()
            self.playFeedback(.start)

            let config = SpeechRecognizer.Config(
                language: self.settings.language,
                vocabulary: self.settings.vocabularyTerms,
                vadModelPath: self.models.vadPath,
                saveRecording: self.settings.saveRecordings,
                stablePartials: s.live,
                livePreview: self.settings.livePreview,
                beamSearch: self.settings.beamSearch
            )
            self.speechRecognizer.startLiveSession(config: config) { [weak self] text, isFinal in
                self?.handleTranscript(text, isFinal: isFinal, session: s)
            }

            let recognizer = self.speechRecognizer
            let started = self.audioRecorder.start(
                deviceUID: self.settings.micUID,
                preferBuiltInOnBluetooth: self.settings.preferBuiltInMicOnBluetooth,
                powerHandler: { [weak self] level in self?.hudController.updateAudioLevel(level) },
                pcmHandler: { samples, sr in recognizer.feedRaw(samples, sampleRate: sr) }
            )
            if !started {
                self.phase = .idle
                self.session = nil
                self.speechRecognizer.cancelLiveSession()
                self.showFailure("Microphone unavailable")
            }
        }
    }

    private func stopRecording() {
        if pendingStart != nil {
            pendingStart = nil
            audioRecorder.cancelPrime()
            return
        }
        guard isRecording else { cancelPrime(); return }
        phase = .processing
        debugLog("stopRecording called")
        playFeedback(.stop)
        let s = session

        audioRecorder.stop(keepWarm: true) { [weak self] in
            guard let self else { return }
            s?.audioWasAllZero = self.audioRecorder.lastSessionWasSilentZero
            self.hudController.updateState(.transcribing)
            self.speechRecognizer.endLiveSession { [weak self] in
                guard let self, let s, self.session === s else { return }
                self.finish(s)
                UpdateService.shared.sessionDidEnd()
            }
        }
    }

    /// Instant Escape cancellation during recording or inference.
    private func cancelActiveSession() {
        guard isBusy || phase == .armed else { return }
        debugLog("cancelActiveSession (Escape)")
        pendingStart = nil
        warmUpWork?.cancel()
        warmUpWork = nil
        session = nil
        phase = .idle
        speechRecognizer.cancelLiveSession()
        audioRecorder.stop(keepWarm: true) {}
        hudController.updateState(.done, message: "Cancelled")
        hudController.hide(after: 0.7)
    }

    private func handleTranscript(_ raw: String, isFinal: Bool, session s: Session) {
        if isFinal { s.finalRaw = raw }
        if s.live {
            let text = settings.autoFormat ? TranscriptFormatter.format(raw, style: s.style) : raw
            guard !text.isEmpty else { return }
            s.liveText = text
            transcriptionStore.lastTranscription = text
            textInjector.updateLiveStream(fullText: text)
        }
        if !isFinal, isRecording, session === s {
            hudController.updatePreview(raw)
        }
    }

    private func finish(_ s: Session) {
        let seconds = Date().timeIntervalSince(s.start)
        let ownsHUD = { [weak self] in self.map { !$0.isRecording && $0.session === s } ?? false }

        if s.live {
            phase = .injecting
            textInjector.endLiveStream()
            let text = s.liveText
            completePhaseAndDrainPending(for: s) {
                guard !text.isEmpty else {
                    if ownsHUD() {
                        self.showFailure(s.audioWasAllZero ? "Mic muted or blocked" : nil)
                    }
                    return
                }
                if self.settings.saveHistory {
                    self.history.add(text, app: s.appName, seconds: seconds)
                }
                if ownsHUD() { self.showDone() }
            }
            return
        }

        switch TextPostProcessor.process(s.finalRaw, style: s.style, settings: settings) {
        case .none:
            completePhaseAndDrainPending(for: s) {
                if ownsHUD() {
                    self.showFailure(s.audioWasAllZero ? "Mic muted or blocked" : nil)
                }
            }
        case .deleteLast:
            phase = .injecting
            textInjector.deleteLast { [weak self] ok in
                guard let self else { return }
                self.completePhaseAndDrainPending(for: s) {
                    guard ownsHUD() else { return }
                    ok ? self.showDone() : self.showFailure("Nothing to delete")
                }
            }
        case .undo:
            phase = .injecting
            textInjector.undo { [weak self] in
                guard let self else { return }
                self.completePhaseAndDrainPending(for: s) {
                    if ownsHUD() { self.showDone() }
                }
            }
        case .insert(let text):
            phase = .injecting
            textInjector.insert(text) { [weak self] result in
                guard let self else { return }
                self.transcriptionStore.lastTranscription = text
                if self.settings.saveHistory {
                    self.history.add(text, app: s.appName, seconds: seconds)
                }
                self.completePhaseAndDrainPending(for: s) {
                    guard ownsHUD() else { return }
                    switch result {
                    case .injected: self.showDone()
                    case .copiedSecureField: self.showDone("Password field — copied")
                    case .copiedNoField: self.showDone("Copied to clipboard")
                    case .failed: self.showFailure("Could not insert text")
                    }
                }
            }
        }
    }

    private func completePhaseAndDrainPending(for s: Session, feedback: () -> Void) {
        feedback()
        if session === s {
            session = nil
            phase = .idle
        }
        if let queued = pendingStart {
            pendingStart = nil
            if queued == .locked || hotkeyManager.isTriggerPhysicallyDown {
                startRecording(mode: queued)
            } else {
                audioRecorder.cancelPrime()
            }
        }
    }

    private func showDone(_ message: String? = nil) {
        hudController.updateState(.done, message: message)
        hudController.hide(after: message == nil ? 1.0 : 1.8)
    }

    private func showFailure(_ message: String? = nil) {
        hudController.updateState(.failed, message: message)
        hudController.hide(after: message == nil ? 1.2 : 2.2)
        playFeedback(.failed)
    }

    private func debugLog(_ message: String) {
        #if DEBUG
        let line = "\(Date()): [App] \(message)\n"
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
