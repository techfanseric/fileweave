import XCTest
@testable import FileWeaveMacKit

final class ShareHistoryTests: XCTestCase {
    func testLiveAndStoppedEntriesUsePhoneTimes() throws {
        let data = Data(#"{"entries":[{"id":"a","names":["one.txt"],"startedAt":100000,"stoppedAt":null,"url":"http://example/"},{"id":"b","names":["two","three"],"startedAt":100000,"stoppedAt":200000}]}"#.utf8)
        let entries = try JSONDecoder().decode(PhoneShareSnapshot.self, from: data).entries
        XCTAssertTrue(entries[0].active)
        XCTAssertEqual(entries[0].date.timeIntervalSince1970, 100)
        XCTAssertFalse(entries[1].active)
        XCTAssertEqual(entries[1].date.timeIntervalSince1970, 200)
        XCTAssertNil(entries[1].url)
        XCTAssertEqual(entries[1].name, "two, three")
    }
    func testTransferMetadataIsIndependentOfFilename() {
        let entry = TransferHistoryEntry(id: "a", time: 100, name: "a very long filename", path: nil, status: "completed", source: "mac")
        XCTAssertFalse(entry.metadata.contains(entry.name))
        XCTAssertTrue(entry.metadata.contains(entry.displayTime))
    }
}
