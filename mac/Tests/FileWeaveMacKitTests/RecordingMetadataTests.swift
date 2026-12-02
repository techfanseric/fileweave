import XCTest
@testable import FileWeaveMacKit

final class RecordingMetadataTests: XCTestCase {
    func testPhoneDurationDecodesWithoutRequiringTranscripts() throws {
        let tree = #"{"ok":true,"items":[{"id":"one","path":"one.m4a","size":10,"mtime":1,"durationMillis":3723000},{"id":"two","path":"two.m4a","size":12,"mtime":1}]}"#
        let recordings = try FileWeaveFolderSource.snapshot(fromTree: Data(tree.utf8)).live
        XCTAssertEqual(recordings[0].durationText, "1:02:03")
        XCTAssertNil(recordings[1].durationText)
        XCTAssertEqual(Recording(remotePath: "short.wav", size: 1, modifiedAt: Date(), durationMillis: 65000)?.durationText, "1:05")
        XCTAssertNil(Recording(remotePath: "bad.wav", size: 1, modifiedAt: Date(), durationMillis: -1)?.durationText)
    }

    @MainActor func testGridSizeRestoresAcrossSessionsAndBoundsInvalidPreferences() {
        let suite = "FileWeave.GridSizeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ScreenshotsSession(defaults: defaults)
        XCTAssertEqual(first.gridSize, 150)
        first.gridSize = 234
        XCTAssertEqual(ScreenshotsSession(defaults: defaults).gridSize, 234)
        defaults.set(9999.0, forKey: "screenshots.gridSize")
        XCTAssertEqual(ScreenshotsSession(defaults: defaults).gridSize, 260)
    }
}
