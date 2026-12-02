import XCTest
@testable import FileWeaveMacKit

final class FinderMountTests: XCTestCase {
    func testVolumeNameIsTheDeviceWithoutPathOrControlCharacters() {
        XCTAssertEqual(FinderMountAttempt.volumeName("VER-AN10"), "VER-AN10")
        XCTAssertEqual(FinderMountAttempt.volumeName("Eric's Phone/DCIM:root"), "Eric's Phone DCIM root")
        XCTAssertEqual(FinderMountAttempt.volumeName(" \u{7} "), "Android")
        XCTAssertEqual(FinderMountAttempt.volumeName(String(repeating: "x", count: 60)).count, 45)
    }
}
