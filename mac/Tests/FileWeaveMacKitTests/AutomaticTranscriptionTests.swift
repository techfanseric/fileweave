import XCTest
@testable import FileWeaveMacKit

final class AutomaticTranscriptionTests: XCTestCase {
    private func recordings(_ count: Int) -> [Recording] {
        (0..<count).map { Recording(remotePath: "CallRecord/test-\($0).m4a", size: 10, modifiedAt: Date())! }
    }
    func testInitialScanNeverStartsAutomaticTranscription() {
        XCTAssertTrue(AutomaticTranscription.candidates(added: recordings(2), hasBaseline: false,
            completed: [], running: []).isEmpty)
    }
    func testOnlyOneThroughFourNewRecordingsAreEligible() {
        for count in [0, 1, 4, 5, 6] {
            XCTAssertEqual(AutomaticTranscription.candidates(added: recordings(count), hasBaseline: true,
                completed: [], running: []).count, (1..<5).contains(count) ? count : 0)
        }
    }
    func testThresholdCountsWholeDeltaBeforeExcludingCompletedItems() {
        let rows = recordings(5)
        XCTAssertTrue(AutomaticTranscription.candidates(added: rows, hasBaseline: true,
            completed: [rows[0].id], running: []).isEmpty)
    }
    func testCompletedAndRunningAreSkipped() {
        let rows = recordings(4)
        XCTAssertEqual(AutomaticTranscription.candidates(added: rows, hasBaseline: true,
            completed: [rows[0].id], running: [rows[1].id]).map(\.id), Array(rows.suffix(2)).map(\.id))
    }
}
