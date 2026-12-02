import CryptoKit
import Foundation

/// Shared file views and the recording list use different phone-relative paths.
/// Match only the same audio bytes from the same paired device.
struct AudioTranscriptID: Hashable, Codable {
    let device: String
    let digest: String

    static func identify(_ url: URL, device: String) async throws -> Self {
        let task = Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while true {
                try Task.checkCancellation()
                guard let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty else { break }
                hash.update(data: bytes)
            }
            return Self(device: device, digest: hash.finalize().map { String(format: "%02x", $0) }.joined())
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    // Recording paths are relative. A leading slash reserves this index key for a file preview.
    var libraryKey: String { "/audio/\(device)/\(digest)" }
}

/// One inference process at a time across all windows and recording batch jobs.
@MainActor
final class AudioTranscriptionQueue: ObservableObject {
    @Published private(set) var pending = Set<AudioTranscriptID>()
    @Published private(set) var active: AudioTranscriptID?
    private struct Job: Hashable {
        let id: AudioTranscriptID
        let requestedSpeakers: Int?
    }
    private var jobs: [Job: Task<TranscriptRecord, Error>] = [:]
    private var tail: Task<Void, Never>?

    func run(_ id: AudioTranscriptID, requestedSpeakers: Int? = nil, operation: @escaping @MainActor () async throws -> TranscriptRecord) async throws -> TranscriptRecord {
        let job = Job(id: id, requestedSpeakers: requestedSpeakers)
        if let existing = jobs[job] { return try await existing.value }
        if requestedSpeakers == nil, let existing = jobs.first(where: { $0.key.id == id }) {
            return try await existing.value.value
        }
        let previous = tail
        let task = Task { @MainActor in
            if let previous { await previous.value }
            active = id
            defer {
                jobs[job] = nil
                if !jobs.keys.contains(where: { $0.id == id }) { pending.remove(id) }
                active = nil
                if jobs.isEmpty { tail = nil }
            }
            return try await operation()
        }
        jobs[job] = task
        pending.insert(id)
        tail = Task { _ = await task.result }
        return try await task.value
    }
}
