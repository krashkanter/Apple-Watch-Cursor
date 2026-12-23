import Foundation

/// Bounded, local connection diagnostics. Never records pairing codes, session tokens, or sensor data.
@MainActor
public final class ConnectionJournal {
    private struct Entry: Codable {
        let time: String
        let uptime: Double
        let component: String
        let event: String
        let detail: String
    }
    private let component: String
    private let url: URL
    private var entries: [Entry] = []
    private let limit: Int
    private var saveScheduled = false
    /// Taps get their own file, so a busy hand can't push out connection events.
    public init(component: String,file: String = "connection-events.json",limit: Int = 100) {
        self.component = component; self.limit = limit
        #if os(watchOS)
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Apple-Watch-Cursor", isDirectory: true)
        #endif
        url = root.appendingPathComponent(file)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Array(saved.suffix(limit))
        }
    }
    /// `soon` saves within a second instead of at once, so sensor handling never waits for the disk.
    public func record(_ event: String, detail: String = "",soon: Bool = false) {
        entries.append(.init(time: ISO8601DateFormatter().string(from: Date()),
                             uptime: ProcessInfo.processInfo.systemUptime, component: component, event: event, detail: detail))
        entries = Array(entries.suffix(limit))
        guard soon else { save(); return }
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.saveScheduled = false; self?.save()
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}
