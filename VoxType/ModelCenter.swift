import Combine
import Foundation

/// Owns every model file, configures the chosen speech model for on-demand loading,
/// and keeps the VAD file present while VAD is on.
final class ModelCenter: ObservableObject {
    let stores: [String: WhisperModelStore]
    let vad = WhisperModelStore(file: .vad)

    @Published private(set) var loadedID: String?
    @Published private(set) var status = "Model: Not Downloaded"
    @Published private(set) var canRetry = false

    /// Coarse state of the active model, for the menu bar icon, HUD, and setup guide.
    enum Phase: Equatable {
        case missing, downloading(Double), verifying, loading, ready, failed(String)

        var hudMessage: String {
            switch self {
            case .missing: "Model not downloaded"
            case .downloading(let p): "Downloading model… \(Int(p * 100))%"
            case .verifying: "Checking model…"
            case .loading: "Loading model…"
            case .ready: "Ready"
            case .failed: "Model download failed"
            }
        }
    }
    @Published private(set) var phase: Phase = .missing

    /// Called once when a model that was downloaded during this run becomes ready.
    var onReadyAfterDownload: (() -> Void)?
    private var downloadedThisRun = false

    private let recognizer: SpeechRecognizer
    private let settings = AppSettings.shared
    private var bag = Set<AnyCancellable>()

    init(recognizer: SpeechRecognizer) {
        self.recognizer = recognizer
        stores = Dictionary(uniqueKeysWithValues: ModelFile.speechModels.map { ($0.id, WhisperModelStore(file: $0)) })
        for s in stores.values {
            s.onChange = { [weak self] _ in self?.refresh() }
        }
        vad.onChange = { [weak self] _ in self?.refresh() }

        recognizer.onLoadStateChange = { [weak self] url in
            guard let self else { return }
            self.loadedID = url.flatMap { u in self.stores.values.first { $0.fileURL == u }?.file.id }
        }
        recognizer.onLoadFailure = { [weak self] url in
            guard let self, self.active.fileURL == url else { return }
            self.loadedID = nil
            self.active.discardAndRetry()
            self.refresh()
        }

        settings.$modelID.dropFirst().removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.activate() } }
            .store(in: &bag)
        settings.$language.dropFirst().removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
            .store(in: &bag)
        settings.$vad.dropFirst().removeDuplicates()
            .sink { [weak self] on in if on { DispatchQueue.main.async { self?.vad.prepare() } } }
            .store(in: &bag)
        recognizer.setIdleUnloadDelay(settings.idleUnloadSeconds)
        settings.$idleUnloadMinutes.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async { self.recognizer.setIdleUnloadDelay(self.settings.idleUnloadSeconds) }
            }
            .store(in: &bag)
    }

    var active: WhisperModelStore { stores[settings.modelID] ?? stores[ModelFile.turbo.id]! }

    var isReady: Bool { active.state == .ready && recognizer.modelURL == active.fileURL }

    /// VAD path when VAD is on and its file is ready.
    var vadPath: String? { settings.vad && vad.state == .ready ? vad.fileURL.path : nil }

    /// Main thread. Ensures the chosen model is downloaded and configured for on-demand load.
    func activate() {
        if settings.vad { vad.prepare() }
        if active.state == .ready {
            configureActive()
        } else {
            recognizer.configure(modelURL: nil)
            loadedID = nil
            active.prepare()
        }
        refresh()
    }

    func warmUp() {
        guard isReady else { return }
        recognizer.warmUp()
    }

    func unloadIfIdle() {
        recognizer.unloadNow()
    }

    func retry() {
        if case .failed = active.state { active.prepare() }
        if case .failed = vad.state, settings.vad { vad.prepare() }
    }

    /// Deletes a downloaded model. The active model is downloaded again.
    func delete(_ id: String) {
        guard let s = stores[id] else { return }
        if id == settings.modelID {
            recognizer.configure(modelURL: nil)
            loadedID = nil
        }
        s.delete()
        if id == settings.modelID {
            activate()
        }
        refresh()
    }

    private func configureActive() {
        let store = active
        guard store.state == .ready else { return }
        if recognizer.modelURL != store.fileURL {
            recognizer.configure(modelURL: store.fileURL)
        }
        if downloadedThisRun {
            downloadedThisRun = false
            onReadyAfterDownload?()
        }
    }

    private func refresh() {
        let a = active
        if a.state == .ready, recognizer.modelURL != a.fileURL { configureActive() }

        canRetry = false
        switch a.state {
        case .missing: status = "Model: Not Downloaded"
        case .downloading(let p): status = "Downloading \(a.file.title)… \(Int(p * 100))%"
        case .verifying: status = "Verifying Model…"
        case .failed(let reason):
            status = "Model Download Failed (\(reason)) — Retry"
            canRetry = true
        case .ready:
            status = "Model: \(a.file.title) · \(settings.language.title)"
        }
        if case .failed = vad.state, settings.vad {
            status += " · VAD failed"
            canRetry = true
        }

        switch a.state {
        case .missing: phase = .missing
        case .downloading(let p):
            downloadedThisRun = true
            phase = .downloading(p)
        case .verifying: phase = .verifying
        case .failed(let r): phase = .failed(r)
        case .ready: phase = recognizer.modelURL == a.fileURL ? .ready : .loading
        }
    }
}
