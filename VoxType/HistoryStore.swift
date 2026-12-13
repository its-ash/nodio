import AppKit
import Combine
import CryptoKit
import Foundation
import IOKit
import Security
import UniformTypeIdentifiers

struct HistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    let date: Date
    let text: String
    let app: String?
    let seconds: Double
}

/// On-device dictation history and usage stats, encrypted with AES-256-GCM at rest.
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()

    private static let maxEntries = 1000
    private static let typingWPM = 40.0
    private static let keyInfo = Data("com.nodio.history.aes256gcm.v1".utf8)

    @Published private(set) var entries: [HistoryEntry] = []

    private let directory: URL
    private let encryptedURL: URL
    private let legacyPlainURL: URL
    private let saltURL: URL
    private let io = DispatchQueue(label: "com.nodio.history", qos: .utility)

    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nodio", isDirectory: true)
    }

    init(directory: URL = HistoryStore.defaultDirectory) {
        self.directory = directory
        encryptedURL = directory.appendingPathComponent("history.enc")
        legacyPlainURL = directory.appendingPathComponent("history.json")
        saltURL = directory.appendingPathComponent(".history.salt")
        loadInitial()
    }

    // MARK: - Mutations (main thread)

    func add(_ text: String, app: String?, seconds: Double) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        entries.insert(HistoryEntry(date: Date(), text: t, app: app, seconds: seconds), at: 0)
        if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
        persist()
    }

    func delete(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        persist()
    }

    func clear() {
        entries.removeAll()
        let encURL = encryptedURL, plainURL = legacyPlainURL
        io.async {
            try? FileManager.default.removeItem(at: encURL)
            try? FileManager.default.removeItem(at: plainURL)
        }
    }

    func flushForTesting() {
        io.sync {}
    }

    private func loadInitial() {
        if let cipher = try? Data(contentsOf: encryptedURL),
           let key = loadKey(createIfMissing: false),
           let box = try? AES.GCM.SealedBox(combined: cipher),
           let plain = try? AES.GCM.open(box, using: key),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: plain) {
            entries = list
            return
        }
        // Migrate legacy plaintext history.json → AES-256-GCM history.enc
        if let data = try? Data(contentsOf: legacyPlainURL),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            entries = list
            persist(removeLegacyAfterWrite: true)
        }
    }

    private func persist(removeLegacyAfterWrite: Bool = false) {
        let snapshot = entries
        let dir = directory, encURL = encryptedURL, plainURL = legacyPlainURL
        io.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let key = self.loadKey(createIfMissing: true),
                  let plain = try? JSONEncoder().encode(snapshot),
                  let sealed = try? AES.GCM.seal(plain, using: key),
                  let combined = sealed.combined else { return }
            do {
                try combined.write(to: encURL, options: [.atomic])
                Self.restrictPermissions(encURL)
                if removeLegacyAfterWrite {
                    try? FileManager.default.removeItem(at: plainURL)
                }
            } catch {}
        }
    }

    private func loadKey(createIfMissing: Bool) -> SymmetricKey? {
        let fm = FileManager.default
        let salt: Data
        if let existing = try? Data(contentsOf: saltURL), existing.count == 32 {
            salt = existing
        } else if createIfMissing {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
            salt = Data(bytes)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard (try? salt.write(to: saltURL, options: [.atomic])) != nil else { return nil }
            Self.restrictPermissions(saltURL)
        } else {
            return nil
        }
        let ikm = SymmetricKey(data: Data(Self.machineKeyMaterial().utf8))
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Self.keyInfo, outputByteCount: 32)
    }

    private static func restrictPermissions(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    private static func machineKeyMaterial() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let prop = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !prop.isEmpty {
                return prop
            }
        }
        return "nodio-local-\(NSUserName())"
    }

    // MARK: - Export

    func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Nodio History.md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .json]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let data: Data?
        if dest.pathExtension.lowercased() == "json" {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            data = try? enc.encode(entries)
        } else {
            let fmt = DateFormatter()
            fmt.dateStyle = .medium
            fmt.timeStyle = .short
            data = entries.map { "## \(fmt.string(from: $0.date))\($0.app.map { " · \($0)" } ?? "")\n\n\($0.text)\n" }
                .joined(separator: "\n").data(using: .utf8)
        }
        do {
            try data?.write(to: dest, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // MARK: - Stats

    struct DayCount: Identifiable {
        let day: Date
        let words: Int
        var id: Date { day }
    }

    struct Stats {
        let totalWords: Int
        let sessions: Int
        let todayWords: Int
        let minutesSaved: Double
        let daily: [DayCount]
    }

    var stats: Stats {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var total = 0, todayWords = 0, spoken = 0.0
        var perDay: [Date: Int] = [:]
        for e in entries {
            let n = Self.wordCount(e.text)
            total += n
            spoken += e.seconds
            let day = cal.startOfDay(for: e.date)
            perDay[day, default: 0] += n
            if day == today { todayWords += n }
        }
        let typingMinutes = Double(total) / Self.typingWPM
        let daily = (0..<14).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: today) }
            .map { DayCount(day: $0, words: perDay[$0] ?? 0) }
        return Stats(
            totalWords: total, sessions: entries.count, todayWords: todayWords,
            minutesSaved: max(0, typingMinutes - spoken / 60), daily: daily
        )
    }

    static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: { $0.isWhitespace }).count
    }
}
