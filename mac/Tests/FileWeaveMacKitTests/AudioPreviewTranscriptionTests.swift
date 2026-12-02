import XCTest
@testable import FileWeaveMacKit

final class AudioPreviewTranscriptionTests: XCTestCase {
    private func record(_ url: URL, id: AudioTranscriptID) -> TranscriptRecord {
        var result = TranscriptRecord(txtPath: url.path, sentenceCount: 1, speakerCount: 1, model: "fixture",
                                      audioDuration: 3, inferSeconds: 1, createdAt: Date())
        result.audioID = id
        return result
    }

    func testSameNameReplacementAndOtherDeviceNeverMatchAndOldIndexStillDecodes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        let one = try await AudioTranscriptID.identify(url, device: "one")
        XCTAssertEqual(one.digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let two = try await AudioTranscriptID.identify(url, device: "two")
        try Data("xyz".utf8).write(to: url)
        let replacement = try await AudioTranscriptID.identify(url, device: "one")
        var library = Library()
        let found = record(url, id: one)
        library.transcripts["Calls/sample.wav"] = found
        var old = found
        old.audioID = nil
        library.transcripts["Meetings/sample.wav"] = old
        let saved = try JSONEncoder().encode(library)
        let restored = try JSONDecoder().decode(Library.self, from: saved)
        XCTAssertEqual(restored.audioTranscript(for: one), found)
        XCTAssertNil(restored.audioTranscript(for: two))
        XCTAssertNil(restored.audioTranscript(for: replacement))
        XCTAssertNil(restored.transcript(for: "Meetings/sample.wav")?.audioID)
    }

    @MainActor
    func testQueuedAndDuplicateJobsUseOneInferenceAtATime() async throws {
        let a = AudioTranscriptID(device: "device", digest: "a")
        let b = AudioTranscriptID(device: "device", digest: "b")
        let result = record(URL(fileURLWithPath: "/unused"), id: a)
        let queue = AudioTranscriptionQueue()
        var order: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let first = Task { try await queue.run(a) {
            order.append("a")
            await withCheckedContinuation { release = $0 }
            return result
        } }
        while release == nil { await Task.yield() }
        let second = Task { try await queue.run(b) { order.append("b"); return result } }
        let duplicate = Task { try await queue.run(a) { XCTFail("duplicate inference"); return result } }
        while !queue.pending.contains(b) { await Task.yield() }
        await Task.yield()
        XCTAssertEqual(queue.active, a)
        XCTAssertEqual(order, ["a"])
        release?.resume()
        _ = try await (first.value, second.value, duplicate.value)
        XCTAssertEqual(order, ["a", "b"])
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertNil(queue.active)
    }

    @MainActor
    func testPreviewTranscribesAfterSelectionClearsAndReopensFromDiskInIsolatedHome() async throws {
        let fm = FileManager.default
        guard let temporaryHome = ProcessInfo.processInfo.environment["FILEWEAVE_AUDIO_TEST_HOME"],
              Library.directory.standardizedFileURL == URL(fileURLWithPath: temporaryHome, isDirectory: true)
                .appendingPathComponent("Library/Application Support/FileWeave", isDirectory: true).standardizedFileURL,
              ASR.isInstalled else { throw XCTSkip("Requires an isolated application support directory and public model sample") }
        let sample = ASR.supportDir.appendingPathComponent("models/sherpa-onnx-paraformer-zh-2023-03-28/test_wavs/0.wav")
        let size = try sample.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        let file = PhoneFile(name: "sample.wav", directory: false, size: Int64(size))
        let source = FileWeaveFolderSource(host: "127.0.0.1", port: 1, fp: "fixture-device", token: "unused", deviceName: "Test")
        var downloads = 0
        let preview = FilePreviewModel { _, _, _, destination, _ in
            downloads += 1
            try fm.copyItem(at: sample, to: destination)
        }
        let app = AppState(waitForPhone: true)
        app.showLocalWorkspace()
        await preview.load(file: file, path: "Phone storage/External/sample.wav", source: source, selected: false)
        let audio = try XCTUnwrap(preview.audio)
        XCTAssertNotNil(preview.player)
        XCTAssertNil(app.audioTranscript(for: audio.id))
        XCTAssertTrue(app.audioQueue.pending.isEmpty)
        let work = Task { try await app.transcribePreview(audio) }
        while app.audioQueue.pending.isEmpty && !work.isCancelled { await Task.yield() }
        preview.clear()
        XCTAssertFalse(fm.fileExists(atPath: audio.url.path))
        try await work.value
        XCTAssertEqual(downloads, 1)
        XCTAssertFalse(app.hasActiveTask)
        let reopened = AppState(waitForPhone: true)
        reopened.showLocalWorkspace()
        let record = try XCTUnwrap(reopened.audioTranscript(for: audio.id))
        XCTAssertNil(record.phoneSynced)
        let document = try XCTUnwrap(TranscriptDocument.parse(remotePath: audio.location.path, title: file.name,
                                                              txtURL: URL(fileURLWithPath: record.txtPath)))
        XCTAssertFalse(document.segments.isEmpty)
        XCTAssertTrue(document.segments.contains { !$0.text.isEmpty && !$0.start.isEmpty })
        // Reopening the same bytes in another file view reuses the complete persisted result.
        await preview.load(file: file, path: "Selected/sample.wav", source: source, selected: true, version: 7)
        let again = try XCTUnwrap(preview.audio)
        XCTAssertEqual(audio.id, again.id)
        try await reopened.transcribePreview(again)
        XCTAssertEqual(reopened.audioTranscript(for: again.id)?.txtPath, record.txtPath)
        XCTAssertTrue(reopened.audioQueue.pending.isEmpty)
        preview.clear()
    }
}
