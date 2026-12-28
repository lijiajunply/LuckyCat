import Foundation
import Observation

nonisolated struct AIControlAuditEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let source: AIControlSource
    let clientInfo: String?
    let tool: String
    let riskLevel: AIToolRiskLevel
    let argumentsSummary: String
    let succeeded: Bool
    let message: String
    let durationMs: Int
    let snapshotId: UUID?
}

@Observable
@MainActor
final class AIControlAuditLog {
    static let maximumEntries = 200

    private(set) var entries: [AIControlAuditEntry] = []
    @ObservationIgnored private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? PlatformEnvironment.applicationSupportDirectory
            .appending(path: "ai-control-audit.json")
        load()
    }

    func record(_ entry: AIControlAuditEntry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.maximumEntries {
            entries = Array(entries.prefix(Self.maximumEntries))
        }
        save()
    }

    func clear() {
        entries = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([AIControlAuditEntry].self, from: data) else {
            return
        }
        entries = Array(decoded.prefix(Self.maximumEntries))
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? PlatformEnvironment.write(data, to: fileURL)
    }
}
