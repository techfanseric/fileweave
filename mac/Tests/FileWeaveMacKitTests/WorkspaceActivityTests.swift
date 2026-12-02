import XCTest
@testable import FileWeaveMacKit

final class WorkspaceActivityTests: XCTestCase {
    @MainActor
    func testRecentTypesCombineWithSearchAndPruneBatchSelection() {
        let session = RecentFilesSession()
        let names = ["phone.JPG", "clip.mp4", "call.amr", "plan.docx", "notes.md", "backup.7z", "data.unknown"]
        let files = names.map { PhoneRecentFile(name: $0, path: "Download/" + $0, size: 1, added: 1) }
        session.updateItems(files)
        XCTAssertEqual(files.map { RecentFileType.classify($0.file) }, [.image, .video, .audio, .document, .document, .archive, .other])
        session.selection = Set(files.map(\.id))
        session.typeFilter = .document
        XCTAssertEqual(session.selectedItems.map(\.name), ["plan.docx", "notes.md"])
        session.query = "plan"
        XCTAssertEqual(session.selectedItems.map(\.name), ["plan.docx"])
        session.typeFilter = .audio
        XCTAssertTrue(session.visibleItems.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        session.typeFilter = .all
        XCTAssertEqual(session.visibleItems.map(\.name), ["plan.docx"])
    }

    @MainActor
    func testRecentDragExtendsContractsAndAddsToTheSelection() {
        let session = RecentFilesSession()
        let files = ["a", "b", "c", "d", "e"].map {
            PhoneRecentFile(name: $0, path: "Phone storage/" + $0, size: 1, added: 1)
        }
        session.updateItems(files)
        let ids = files.map(\.id)
        session.selectRange(from: ids[3], through: ids[1], addingTo: [])
        XCTAssertEqual(session.selection, Set(ids[1...3]))
        session.selectRange(from: ids[3], through: ids[2], addingTo: [])
        XCTAssertEqual(session.selection, Set(ids[2...3]))
        session.selectRange(from: ids[0], through: ids[1], addingTo: [ids[4]])
        XCTAssertEqual(session.selection, [ids[0], ids[1], ids[4]])
        session.click(ids[0], modifiers: .command)
        XCTAssertEqual(session.selection, [ids[1], ids[4]])
        session.click(ids[2], modifiers: .shift)
        XCTAssertEqual(session.selection, Set(ids[0...2]))
    }

    @MainActor
    func testRecentFileSelectionTogglesBackToOverviewClipboard() {
        let session = RecentFilesSession()
        session.toggleSelection("first")
        XCTAssertEqual(session.selection, ["first"])
        session.toggleSelection("first")
        XCTAssertTrue(session.selection.isEmpty)
        session.toggleSelection("second")
        XCTAssertEqual(session.selection, ["second"])
    }

    @MainActor
    func testRecentFileArrowsFollowVisibleOrderAndStopAtListEnds() {
        let session = RecentFilesSession()
        let first = PhoneRecentFile(name: "same.jpg", path: "Phone storage/A/same.jpg", size: 1, added: 2)
        let last = PhoneRecentFile(name: "same.jpg", path: "Phone storage/B/same.jpg", size: 1, added: 1)
        XCTAssertFalse(session.moveSelection(by: 1))
        session.updateItems([first, last])
        XCTAssertTrue(session.moveSelection(by: 1))
        XCTAssertEqual(session.selected, first)
        XCTAssertTrue(session.moveSelection(by: -1))
        XCTAssertEqual(session.selected, first)
        XCTAssertTrue(session.moveSelection(by: 1))
        XCTAssertEqual(session.selected, last)
        XCTAssertTrue(session.moveSelection(by: 1))
        XCTAssertEqual(session.selected, last)
        session.updateItems([first])
        XCTAssertNil(session.selected)
        XCTAssertTrue(session.moveSelection(by: -1))
        XCTAssertEqual(session.selected, first)
    }

    @MainActor
    func testRecentFileListHidesArtifactsButKeepsStorageBrowsingAndUserFiles() {
        let session = RecentFilesSession()
        let paths = ["Downloads/Photo.jpg", "Honor/CloudDrive/.thumbnail/category/preview.jpg",
                     "Downloads/2b3f.CACHE", "Downloads/complete.cache.zip", "Cache/notes.md",
                     "Downloads/video.mp4.crdownload", "Pictures/Thumbs.db", "Reports/session.log"]
        let files = paths.map {
            PhoneRecentFile(name: String($0.split(separator: "/").last!), path: "Phone storage/" + $0,
                            size: 1, added: 1)
        }
        session.selection = [files[2].id]
        session.updateItems(files)
        XCTAssertEqual(session.items.map(\.name), ["Photo.jpg", "complete.cache.zip", "notes.md", "session.log"])
        XCTAssertTrue(session.selection.isEmpty)
        session.updateItems(files, isRecentIndex: false)
        XCTAssertEqual(session.items, files)
    }

    @MainActor
    func testRecentSearchUsesVisibleRowsForSelectionAndNavigation() {
        let session = RecentFilesSession()
        let selected = PhoneRecentFile(name: "Report.pdf", path: "Phone storage/Work/Report.pdf", size: 8, added: 2)
        let other = PhoneRecentFile(name: "Image.jpg", path: "Phone storage/Photos/Image.jpg", size: 2, added: 1)
        let empty = PhoneRecentFile(name: "Empty.pdf", path: "Phone storage/Work/Empty.pdf", size: 0, added: 3)
        session.updateItems([empty, selected, other])
        XCTAssertEqual(session.items, [selected, other])
        session.selection = [other.id]
        session.query = " work "
        XCTAssertEqual(session.visibleItems, [selected])
        XCTAssertTrue(session.selection.isEmpty)
        XCTAssertTrue(session.moveSelection(by: 1))
        XCTAssertEqual(session.selected, selected)
        session.query = "image"
        XCTAssertEqual(session.visibleItems, [other])
        XCTAssertNil(session.selected)
    }

    @MainActor
    func testPhoneHighlightClearsFiltersAndInvalidatesInFlightFolders() {
        let session = SharedFilesSession()
        session.path = ["Phone storage", "Work"]
        session.search = "old filter"
        session.selectedIDs = ["report"]
        let old = session.beginLoad()
        session.showHighlight(id: "new", device: "paired-phone")
        XCTAssertEqual(session.highlight, .init(id: "new", device: "paired-phone"))
        XCTAssertTrue(session.selected)
        XCTAssertTrue(session.path.isEmpty)
        XCTAssertTrue(session.search.isEmpty)
        XCTAssertTrue(session.selectedIDs.isEmpty)
        XCTAssertFalse(session.accepts(old))
    }

    func testBridgeStateMigrationPreservesPairingAndNeverOverwritesNewState() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let legacy = folder.appendingPathComponent("source")
        let destination = folder.appendingPathComponent("Support/Bridge")
        let manager = FileManager.default
        try manager.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let pairing = legacy.appendingPathComponent("paired-devices.json")
        try Data("existing pairing".utf8).write(to: pairing)
        try Data("active before migration".utf8).write(to: legacy.appendingPathComponent("active-peers.json"))
        try MacPaths.migrateBridgeState(from: legacy, to: destination)
        let migrated = destination.appendingPathComponent(pairing.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: migrated), Data("existing pairing".utf8))
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("active-peers.json").path))
        XCTAssertEqual(try Data(contentsOf: pairing), Data("existing pairing".utf8))
        try Data("changed on previous runtime".utf8).write(to: pairing)
        try MacPaths.migrateBridgeState(from: legacy, to: destination)
        XCTAssertEqual(try Data(contentsOf: migrated), Data("existing pairing".utf8))
    }

    func testRecentFileShowsParentPathAndRetainsOriginalForOperations() throws {
        let jpeg = try JSONDecoder().decode(PhoneRecentFile.self, from: Data(
            #"{"name":"手机.jpg","path":"Phone storage/Pictures/Screenshots/手机.jpg","size":30,"added":3}"#.utf8
        ))
        XCTAssertEqual(jpeg.folderPath, "Pictures/Screenshots")
        XCTAssertEqual(jpeg.id, "Phone storage/Pictures/Screenshots/手机.jpg")
        XCTAssertFalse(jpeg.file.directory)
        let rootFile = PhoneRecentFile(name: "file.txt", path: "Phone storage/file.txt", size: 1, added: 1)
        XCTAssertTrue(rootFile.folderPath.isEmpty)
        let fallbackFolder = PhoneRecentFile(name: "Reports", path: "Card/Documents/Reports", size: 0, added: 0,
                                             directory: true)
        XCTAssertEqual(fallbackFolder.folderPath, "Card/Documents")
        XCTAssertTrue(fallbackFolder.file.directory)
    }

    @MainActor
    func testSharedFileDownloadIsVisibleAndExplicitlyCancelable() {
        let app = AppState(previewOnly: true)
        var canceled = false
        app.beginFileTransfer(L("正在下载 {0} 项…", 3), cancel: { canceled = true })
        XCTAssertTrue(app.hasActiveTask)
        XCTAssertEqual(app.activeTaskTitle, L("正在下载 {0} 项…", 3))
        // Visibility changes and sidebar navigation do not cancel an explicit task.
        app.isPanelVisible = true
        app.isPanelVisible = false
        XCTAssertFalse(canceled)
        app.cancelFileTransfer()
        XCTAssertTrue(canceled)
        app.finishFileTransfer(L("已取消下载"), failed: false)
        XCTAssertFalse(app.hasActiveTask)
        XCTAssertNil(app.fileTransferTitle)
        XCTAssertEqual(app.infoText, L("已取消下载"))
        XCTAssertNil(app.errorText)
        app.stop()
    }

    @MainActor
    func testFileDownloadFailureRemainsAnErrorAfterActivityEnds() {
        let app = AppState(previewOnly: true)
        app.beginFileTransfer(L("正在下载 {0} 项…", 1), cancel: {})
        app.finishFileTransfer(L("文件传输不完整，请重试"), failed: true)
        XCTAssertFalse(app.hasActiveTask)
        XCTAssertEqual(app.errorText, L("文件传输不完整，请重试"))
        app.stop()
    }

    @MainActor
    func testDelayedRootResponseCannotReplaceANewerDirectoryOrScope() async {
        let session = SharedFilesSession()
        let root = session.beginLoad()
        let slowRoot = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            return session.commit(root, items: [PhoneFile(name: "Old root", directory: true, size: 0)], effectivePath: ["Old root"], rootElided: true, enabled: true)
        }
        session.path = ["Documents"]
        let child = session.beginLoad()
        let fastChild = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000)
            return session.commit(child, items: [PhoneFile(name: "Current.pdf", directory: false, size: 12)], effectivePath: ["Documents"], rootElided: false, enabled: true)
        }
        let childAccepted = await fastChild.value
        let rootAccepted = await slowRoot.value
        XCTAssertTrue(childAccepted)
        XCTAssertFalse(rootAccepted)
        XCTAssertEqual(session.path, ["Documents"])
        XCTAssertEqual(session.items.map(\.name), ["Current.pdf"])
        let oldScope = session.beginLoad()
        session.selected = true
        XCTAssertFalse(session.commit(oldScope, items: [], effectivePath: [], rootElided: false, enabled: true))
    }

    func testEnglishAndLegacyChineseTranscriptMetadataBothParse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (headers, speaker) in [
            ("Duration: 00:03:00\nModel: Paraformer\nSentences: 1\n", "Speaker"),
            ("时长：00:03:00\n模型：Paraformer\n句子：1 句\n", "说话人")
        ] {
            let file = folder.appendingPathComponent("transcript.txt")
            let body = headers + "\n────────────────\n\n[00:00 → 00:12] \(speaker) 1\n原文保持原样 {0}\n"
            try body.write(to: file, atomically: true, encoding: .utf8)
            let doc = try XCTUnwrap(TranscriptDocument.parse(remotePath: "recording.m4a", title: "会议录音", txtURL: file))
            XCTAssertEqual(doc.duration, "00:03:00")
            XCTAssertEqual(doc.model, "Paraformer")
            XCTAssertEqual(doc.segments.first?.speaker, "1")
            XCTAssertEqual(doc.segments.first?.text, "原文保持原样 {0}")
            XCTAssertEqual(doc.title, "会议录音")
        }
    }
}
