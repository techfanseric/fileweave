import XCTest
@testable import FileWeaveMacKit

final class DeleteFeedbackTests: XCTestCase {
    @MainActor func testConfirmationShowsProgressOnlyForTheTargetUntilTheRequestEnds() async throws {
        // A closed loopback port exercises the error path without touching any phone.
        let phone = FileWeaveFolderSource(host: "127.0.0.1", port: 1, fp: String(repeating: "a", count: 64),
                                         token: "test", deviceName: "Fixture")
        let other = FileWeaveFolderSource(host: "127.0.0.1", port: 1, fp: String(repeating: "b", count: 64),
                                         token: "test", deviceName: "Other")
        let actions = PhoneFileActions()
        let item = PhoneActionItem(scope: "storage", path: "Download/test.txt")
        actions.delete(item, source: phone)
        XCTAssertFalse(actions.isDeleting(item, source: phone))
        actions.confirm()
        XCTAssertTrue(actions.busy)
        XCTAssertTrue(actions.isDeleting(item, source: phone))
        XCTAssertFalse(actions.isDeleting(item, source: other))
        XCTAssertFalse(actions.isDeleting(PhoneActionItem(scope: "storage", path: "Pictures/test.txt"), source: phone))
        XCTAssertEqual(actions.message, L("正在删除“{0}”…", item.name))
        let deadline = Date().addingTimeInterval(5)
        while actions.busy && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(actions.busy)
        XCTAssertNil(actions.deleting)
        XCTAssertNotEqual(actions.message, L("正在删除“{0}”…", item.name))
    }
}
