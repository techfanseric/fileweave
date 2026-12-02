import XCTest
@testable import FileWeaveMacKit

final class FileVisibilityTests: XCTestCase {
    private func isolatedSettings() -> (FileVisibilitySettings, UserDefaults, String) {
        let name = "FileWeave.visibility-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (FileVisibilitySettings(defaults: defaults), defaults, name)
    }

    func testDefaultIsOffAndExplicitPreferenceSurvivesRecreation() {
        let (settings, defaults, name) = isolatedSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(settings.showsHiddenFiles)
        settings.showsHiddenFiles = true
        XCTAssertTrue(FileVisibilitySettings(defaults: defaults).showsHiddenFiles)
        settings.showsHiddenFiles = false
        XCTAssertFalse(FileVisibilitySettings(defaults: defaults).showsHiddenFiles)
    }

    func testPhoneFilesFilterBeforeSearchAndPruneHiddenSelection() {
        let (settings, defaults, name) = isolatedSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        let session = SharedFilesSession(visibility: settings)
        session.items = [PhoneFile(name: "Visible.pdf", directory: false, size: 10),
                         PhoneFile(name: ".Secret.pdf", directory: false, size: 20),
                         PhoneFile(name: ".Private", directory: true, size: 0)]
        XCTAssertEqual(session.visibleItems.map(\.name), ["Visible.pdf"])
        session.search = "Secret"
        XCTAssertTrue(session.filteredItems.isEmpty)
        settings.showsHiddenFiles = true
        XCTAssertEqual(session.visibleItems.count, 3)
        XCTAssertEqual(session.filteredItems.map(\.name), [".Secret.pdf"])
        session.selectedIDs = ["Visible.pdf", ".Secret.pdf", ".Private"]
        settings.showsHiddenFiles = false
        XCTAssertEqual(session.selectedIDs, ["Visible.pdf"])
        XCTAssertTrue(session.filteredItems.isEmpty)
        session.path = [".Explicitly opened folder"]
        session.search = ""
        XCTAssertEqual(session.filteredItems.map(\.name), ["Visible.pdf"])
    }

    func testHiddenOnlyDirectoryIsVisiblyEmpty() {
        let (settings, defaults, name) = isolatedSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        let session = SharedFilesSession(visibility: settings)
        session.items = [PhoneFile(name: ".Private", directory: true, size: 0)]
        XCTAssertTrue(session.visibleItems.isEmpty)
        XCTAssertTrue(session.filteredItems.isEmpty)
        settings.showsHiddenFiles = true
        XCTAssertEqual(session.visibleItems.count, 1)
    }

}
