import SwiftUI
import AppKit

enum ScreenshotCollection: String, CaseIterable, Identifiable {
    case screenshots, cameraPhotos, cameraVideos
    var id: String { rawValue }
    var endpoint: String {
        switch self {
        case .screenshots: return "/v1/screenshots"
        case .cameraPhotos: return "/v1/camera/photos"
        case .cameraVideos: return "/v1/camera/videos"
        }
    }
    var title: String {
        switch self {
        case .screenshots: return L("截图")
        case .cameraPhotos: return L("相机照片")
        case .cameraVideos: return L("相机视频")
        }
    }
    var icon: String {
        switch self {
        case .screenshots: return "photo.on.rectangle"
        case .cameraPhotos: return "camera"
        case .cameraVideos: return "video"
        }
    }
}

enum ScreenshotPresentation: String, CaseIterable, Identifiable {
    case grid, list
    var id: String { rawValue }
}

struct ScreenshotGridSizeControl: View {
    @ObservedObject var session: ScreenshotsSession
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "photo").font(.system(size: 10)).accessibilityHidden(true)
            Slider(value: $session.gridSize, in: 120...260)
                .frame(width: 88).controlSize(.small)
                .accessibilityLabel(L("缩略图大小"))
            Image(systemName: "photo").font(.system(size: 15)).accessibilityHidden(true)
        }.foregroundStyle(.secondary).help(L("缩略图大小"))
    }
}

/// The phone bridge has a deliberately small worker pool.  Keep speculative
/// thumbnail traffic below it so status, trash and recording requests always
/// retain capacity.
actor PhoneThumbnailGate {
    static let shared = PhoneThumbnailGate()
    private var permits = 2
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if permits > 0 { permits -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { permits += 1 }
        else { waiters.removeFirst().resume() }
    }
}

struct PhoneScreenshot: Decodable, Identifiable, Hashable {
    let id: String
    let path: String
    let size: Int64
    let mtime: Double
    let trashPath: String?
    var name: String { (path as NSString).lastPathComponent }
    var currentPath: String { trashPath ?? path }
    var file: PhoneFile { PhoneFile(name: name, directory: false, size: size) }
    static func isSafe(_ path: String, trash: Bool) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let prefixes = [["Pictures", "Screenshots"], ["DCIM", "Screenshots"], ["Screenshots"], ["DCIM", "Camera"]]
        guard !path.contains("\\"), !path.contains("\0"),
              let prefix = prefixes.first(where: { Array(parts.prefix($0.count)) == $0 }), parts.count > prefix.count else { return false }
        let rest = Array(parts.dropFirst(prefix.count))
        return rest.enumerated().allSatisfy { index, value in
            !value.isEmpty && value != "." && value != ".." && (!value.hasPrefix(".") || (trash && index == 0 && value == ".Trash"))
        }
    }
    static func decodeListing(_ data: Data) throws -> [Self] {
        struct Listing: Decodable { let ok: Bool; let items: [PhoneScreenshot] }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        guard listing.ok, Set(listing.items.map(\.id)).count == listing.items.count, listing.items.allSatisfy({
            $0.size >= 0 && isSafe($0.path, trash: false) && isSafe($0.id, trash: $0.trashPath != nil)
                && ($0.trashPath.map { isSafe($0, trash: true) } ?? true)
        }) else { throw SourceError.server(L("手机返回了无效截图列表")) }
        return listing.items.sorted { $0.mtime > $1.mtime }
    }
}

struct ScreenshotSyncStatus: Decodable, Equatable {
    struct Item: Decodable, Equatable {
        enum Result: String, Decodable { case sending, sent, failed }
        let name: String
        let time: Double
        let result: Result
    }
    let enabled: Bool
    let canRetry: Bool
    let items: [Item]
    var failedCount: Int { items.count { $0.result == .failed } }
}

/// A grid is only useful when it exposes actual image content.  Keep these
/// previews intentionally bounded; opening/copying still uses the original.
private struct ScreenshotThumbnail: View {
    let item: PhoneScreenshot
    let source: FileWeaveFolderSource?
    @State private var image: NSImage?
    @State private var loading = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().padding(4)
            } else if loading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
            }
        }
        .task(id: "\(item.currentPath)-\(item.mtime)-\(source?.storageIdentity ?? "")") {
            guard let source else { return }
            loading = true
            await PhoneThumbnailGate.shared.acquire()
            defer { Task { await PhoneThumbnailGate.shared.release() } }
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent("fileweave-thumbnail-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: destination); loading = false }
            guard !Task.isCancelled else { return }
            do {
                try await source.downloadScreenshotThumbnail(path: item.currentPath, to: destination)
                try Task.checkCancellation()
                image = NSImage(contentsOf: destination)
            } catch { if !Task.isCancelled { image = nil } }
        }
    }
}

@MainActor
final class ScreenshotsSession: ObservableObject {
    private let defaults: UserDefaults
    @Published var gridSize: Double {
        didSet { defaults.set(gridSize, forKey: "screenshots.gridSize") }
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.object(forKey: "screenshots.gridSize") as? Double ?? 150
        gridSize = saved.isFinite ? min(260, max(120, saved)) : 150
    }
    @Published var items: [PhoneScreenshot] = []
    @Published var selection: Set<String> = []
    @Published var query = ""
    // Keep the established screenshots list as the first view. The grid remains
    // available for quickly scanning camera media and larger collections.
    @Published var presentation: ScreenshotPresentation = .list
    @Published var showsTrash = false
    @Published var collection: ScreenshotCollection = .screenshots
    @Published var loading = false
    @Published var changing = false
    @Published var error: String?
    @Published var message: String?
    var downloadTask: Task<Void, Never>?
    @Published private(set) var syncStatus: ScreenshotSyncStatus?
    @Published var refreshID = UUID()
    @Published private(set) var source: FileWeaveFolderSource?
    private(set) var hasLoaded = false
    private var refreshing = false
    var visible: [PhoneScreenshot] { items.filter { ($0.trashPath != nil) == showsTrash && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) } }
    var selected: PhoneScreenshot? { selection.count == 1 ? visible.first { selection.contains($0.id) } : nil }
    var count: Int? { hasLoaded && error == nil ? items.filter { $0.trashPath == nil }.count : nil }
    func clearSource() {
        source = nil
        items = []; selection = []; syncStatus = nil; hasLoaded = false; refreshID = UUID()
    }

    func load(fallback: FileWeaveFolderSource?) async {
        guard !refreshing, !changing else { return }
        refreshing = true
        if !hasLoaded { loading = true }
        defer { refreshing = false; if loading { loading = false } }
        do {
            let phone: FileWeaveFolderSource?
            if let source { phone = source }
            else if let fallback { phone = fallback }
            else { phone = await Task.detached { FileWeaveFolderSource.discoverPaired() }.value }
            try Task.checkCancellation()
            guard let phone else { throw SourceError.server(L("等待手机连接")) }
            let status = collection == .screenshots ? try? await phone.screenshotSyncStatus() : nil
            try Task.checkCancellation()
            if source !== phone { source = phone }
            if syncStatus != status { syncStatus = status }
            let list = try await phone.listScreenshots(collection: collection)
            try Task.checkCancellation()
            if items != list { items = list }
            let valid = selection.intersection(Set(visible.map(\.id)))
            if selection != valid { selection = valid }
            hasLoaded = true
            if error != nil { error = nil }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription; items = []; selection = []
            if syncStatus == nil { source = nil }
        }
    }

    func retrySync() async {
        guard let source else { return }
        do {
            let status = try await source.screenshotSyncStatus(retry: true)
            if self.source === source { syncStatus = status; refreshID = UUID() }
        } catch { message = L("无法重试截图同步。") }
    }
    func change(_ item: PhoneScreenshot, restore: Bool, expectedIdentity: String?) async {
        guard let source, expectedIdentity == source.storageIdentity, !changing else {
            message = L("手机连接已变化，请重新选择截图。")
            return
        }
        changing = true; message = nil
        defer { changing = false; refreshID = UUID() }
        do {
            try await source.changeScreenshot(item, restore: restore, collection: collection)
            selection = []; items.removeAll { $0.id == item.id }
            message = restore ? L("已还原手机截图") : L("已移到手机回收站，可在截图页还原。")
        } catch { self.message = error.localizedDescription }
    }
}

enum ImageClipboard {
    /// Materialize original-size image bytes. Preview thumbnails must never be copied.
    static func copy(url: URL, to board: NSPasteboard = .general) throws {
        let data = try Data(contentsOf: url)
        guard let image = NSImage(data: data), let tiff = image.tiffRepresentation else {
            throw SourceError.server(L("无法复制这张图片"))
        }
        let item = NSPasteboardItem()
        item.setData(tiff, forType: .tiff)
        if url.pathExtension.lowercased() == "png" { item.setData(data, forType: .png) }
        board.clearContents()
        guard board.writeObjects([item]) else { throw SourceError.server(L("无法复制这张图片")) }
    }
}

struct ScreenshotsView: View {
    @Environment(\.fileWeaveOverviewVisible) private var overviewVisible
    @EnvironmentObject private var app: AppState
    @ObservedObject var session: ScreenshotsSession
    @ObservedObject var files: SharedFilesSession
    @StateObject private var preview = FilePreviewModel(downloader: { source, path, _, destination, limit in
        try await source.downloadScreenshot(path: path, to: destination, limit: limit)
    })
    @State private var revision = UUID()
    @State private var confirmsTrash = false
    @State private var pendingTrash: PhoneScreenshot?
    @State private var pendingTrashIdentity: String?
    @State private var unlocked = true
    private var selected: PhoneScreenshot? { session.selected }
    private var previewRequest: FilePreviewRequest {
        FilePreviewRequest(files: selected.map { [$0.file] } ?? [], path: [selected?.currentPath ?? ""], selected: false,
                           source: session.source.map(ObjectIdentifier.init), enabled: unlocked && session.error == nil, revision: revision)
    }
    var body: some View {
        VStack(spacing: 0) {
            if !overviewVisible {
                HStack(spacing: 12) {
                    NativeSearchField(text: $session.query, placeholder: L("搜索手机截图")).frame(height: 24)
                    Picker(L("媒体类型"), selection: $session.collection) {
                        ForEach(ScreenshotCollection.allCases) { value in
                            Label(value.title, systemImage: value.icon).tag(value)
                        }
                    }
                    .pickerStyle(.menu).controlSize(.small)
                    Toggle(L("手机回收站"), isOn: $session.showsTrash).toggleStyle(.checkbox)
                    Spacer(minLength: 0)
                    if session.presentation == .grid { ScreenshotGridSizeControl(session: session) }
                    Picker(L("显示方式"), selection: $session.presentation) {
                        Label(L("宫格"), systemImage: "square.grid.2x2").tag(ScreenshotPresentation.grid)
                        Label(L("列表"), systemImage: "list.bullet").tag(ScreenshotPresentation.list)
                    }
                    .pickerStyle(.segmented).frame(width: 76)
                    if let item = selected {
                        Button { copySelected() } label: { Label(L("复制图片"), systemImage: "doc.on.doc") }
                            .disabled(preview.fileURL == nil || preview.loading)
                        if session.collection == .screenshots, item.trashPath != nil {
                            Button(L("还原到手机")) {
                                let identity = session.source?.storageIdentity
                                Task { await session.change(item, restore: true, expectedIdentity: identity) }
                            }
                            .disabled(session.changing)
                        } else if session.collection == .screenshots {
                            Button(L("删除手机原图"), role: .destructive) { pendingTrash = item; pendingTrashIdentity = session.source?.storageIdentity; confirmsTrash = true }
                                .disabled(session.changing)
                        }
                    }
                }
                .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                if let status = session.syncStatus { screenshotSyncRow(status); Divider() }
            }
            GeometryReader { geometry in
                if session.presentation == .grid {
                    screenshotGrid.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    HStack(spacing: 0) {
                    Group {
                        if let error = session.error {
                            ContentUnavailableView { Label(L("手机截图暂不可用"), systemImage: "iphone.slash") }
                            description: { Text(LocalizedText.refresh(error)) }
                            actions: { Button(L("重试")) { session.refreshID = UUID() } }
                        } else if session.visible.isEmpty {
                            ContentUnavailableView { Label(session.showsTrash ? L("手机回收站暂无截图") : L("暂无{0}", session.collection.title), systemImage: session.collection.icon) }
                            description: { Text(L("手机上的新截图会自动出现在这里。")) }
                        } else {
                            List(selection: $session.selection) {
                                ForEach(session.visible) { item in
                                    HStack(spacing: 10) {
                                        Image(systemName: "photo").frame(width: 22).foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.name).lineLimit(1).truncationMode(.middle)
                                            Text(Date(timeIntervalSince1970: item.mtime / 1000), style: .date).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                        Text(FileWeaveFormat.bytes(item.size)).font(.caption).foregroundStyle(.secondary).fixedSize()
                                        Menu {
                                            screenshotMenu(item)
                                        } label: { Image(systemName: "ellipsis") }
                                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                            .help(L("更多")).accessibilityLabel(L("更多操作：{0}", item.name))
                                    }.padding(.vertical, 5).tag(item.id)
                                    .fileWeaveListRow(isSelected: session.selection.contains(item.id))
                                }
                            }.listStyle(.plain)
                            .background(SelectionToggleObserver(ids: session.visible.map(\.id), selected: session.selection) { session.selection = [] })
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    FilePreviewPane(model: preview, files: session.visible.filter { session.selection.contains($0.id) }.map(\.file),
                                    path: selected?.path ?? "", emptyContext: .screenshots, reload: { revision = UUID() })
                        .frame(width: min(340, max(220, geometry.size.width / 3)))
                    }
                }
            }
            if !overviewVisible {
                Divider()
                HStack {
                    Text(session.message.map(LocalizedText.refresh) ?? L("{0} 项", session.visible.count)).lineLimit(2)
                    Spacer()
                    if session.loading && !session.hasLoaded { ProgressView().controlSize(.small) }
                }.font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
        .task(id: session.refreshID) {
            while !Task.isCancelled {
                await session.load(fallback: files.source)
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
        .task(id: previewRequest) {
            guard previewRequest.enabled, let item = selected else { preview.clear(); return }
            await preview.load(file: item.file, path: item.currentPath, source: session.source, selected: false)
        }
        .onChange(of: session.showsTrash) { _, _ in session.selection = []; preview.clear() }
        .onChange(of: session.collection) { _, _ in session.selection = []; preview.clear(); session.refreshID = UUID() }
        .onDisappear { preview.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in unlocked = false; preview.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in unlocked = true }
        .confirmationDialog(L("将这张手机截图移到回收站？"), isPresented: $confirmsTrash, titleVisibility: .visible) {
            Button(L("删除手机原图"), role: .destructive) {
                guard let item = pendingTrash else { return }
                let identity = pendingTrashIdentity
                Task { await session.change(item, restore: false, expectedIdentity: identity) }
            }
            Button(L("取消"), role: .cancel) { pendingTrash = nil }
        } message: { Text(L("只移动手机原图，下载文件夹中已有的副本不会删除。可在手机回收站中还原。")) }
    }

    private func screenshotSyncRow(_ status: ScreenshotSyncStatus) -> some View {
        HStack(spacing: 8) {
            Text(status.enabled ? L("截图与录屏自动发送至下载文件夹") : L("截图与录屏自动发送已关闭"))
                .help(L("自动发送覆盖 Pictures/Screenshots、DCIM/Screenshots 和 Screenshots。下方列表显示图片。"))
            Spacer(minLength: 0)
            if status.failedCount > 0 {
                Text(L("{0} 项同步失败", status.failedCount))
                Button(L("重试")) { Task { await session.retrySync() } }.disabled(!status.canRetry)
            } else if status.items.contains(where: { $0.result == .sending }) {
                Text(L("正在同步截图…"))
            } else if let latest = status.items.first(where: { $0.result == .sent }) {
                Text(L("已收到 {0}", latest.name)).truncationMode(.middle).help(latest.name)
            }
        }
        .font(.caption).lineLimit(1).foregroundStyle(.secondary)
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 5)
    }

    private var screenshotGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: session.gridSize, maximum: session.gridSize * 1.3), spacing: 14)], spacing: 16) {
                ForEach(session.visible) { item in
                    Button {
                        session.selection = [item.id]
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            ScreenshotThumbnail(item: item, source: session.source)
                                .frame(height: session.gridSize * 0.8)
                                .frame(maxWidth: .infinity)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(item.name).font(.callout).lineLimit(1).truncationMode(.middle)
                            HStack {
                                Text(Date(timeIntervalSince1970: item.mtime / 1000), style: .date)
                                Spacer(minLength: 0)
                                Text(FileWeaveFormat.bytes(item.size))
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .background(session.selection.contains(item.id) ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .topTrailing) {
                        Menu { screenshotMenu(item) } label: { Image(systemName: "ellipsis.circle.fill").font(.title3) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .padding(10).help(L("更多")).accessibilityLabel(L("更多操作：{0}", item.name))
                    }
                    .contextMenu { screenshotMenu(item) }
                }
            }.padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SelectionToggleObserver(ids: session.visible.map(\.id), selected: session.selection) { session.selection = [] })
    }

    @ViewBuilder private func screenshotMenu(_ item: PhoneScreenshot) -> some View {
        if session.collection == .screenshots {
            Button(L("复制 CLI 命令")) { copyCLI(item) }
            Divider()
            PhoneFileOperationMenu(item: PhoneActionItem(scope: "screenshots", path: item.currentPath), source: session.source)
        }
        Button(L("复制图片")) { Task { await copyOriginal(item) } }
        Button(L("下载到 Mac")) { startDownload(item) }.disabled(app.fileTransferTitle != nil)
        Divider()
        if session.collection == .screenshots, item.trashPath != nil {
            Button(L("还原到手机")) { let identity = session.source?.storageIdentity; Task { await session.change(item, restore: true, expectedIdentity: identity) } }
        } else if session.collection == .screenshots {
            Button(L("删除手机原图…"), role: .destructive) { pendingTrash = item; pendingTrashIdentity = session.source?.storageIdentity; confirmsTrash = true }
        }
    }
    private func copySelected() {
        guard let url = preview.fileURL else { return }
        do { try ImageClipboard.copy(url: url); session.message = L("图片已复制，可在 Mac 粘贴使用。") }
        catch { session.message = error.localizedDescription }
    }

    private func copyCLI(_ item: PhoneScreenshot) {
        let id = shellQuote(item.id)
        let output = "\"$HOME/Downloads/\"" + shellQuote(item.name)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(session.source?.cliPrefix ?? "fileweave") screenshots get --id \(id) --output \(output)", forType: .string)
        session.message = L("已复制 CLI 命令，可交给 AI 读取。")
    }

    @MainActor private func copyOriginal(_ item: PhoneScreenshot) async {
        guard let source = session.source else { return }
        let store = FilePreviewStore()
        do {
            let temporary = try store.destination(for: item.name)
            try await source.downloadScreenshot(path: item.currentPath, to: temporary, limit: max(item.size, 1))
            try ImageClipboard.copy(url: temporary)
            session.message = L("图片已复制，可在 Mac 粘贴使用。")
        } catch { session.message = error.localizedDescription }
    }

    @MainActor private func startDownload(_ item: PhoneScreenshot) {
        guard session.downloadTask == nil, app.fileTransferTitle == nil, let source = session.source else { return }
        app.beginFileTransfer(L("正在下载截图…"), cancel: { session.downloadTask?.cancel() })
        session.downloadTask = Task { await download(item, from: source) }
    }

    @MainActor private func download(_ item: PhoneScreenshot, from source: FileWeaveFolderSource) async {
        let root = MacPaths.downloads
        let temporary = root.appendingPathComponent(".fileweave-screenshot-\(UUID().uuidString)")
        var failed = false
        defer {
            try? FileManager.default.removeItem(at: temporary)
            session.downloadTask = nil
            app.finishFileTransfer(session.message, failed: failed)
        }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try await source.downloadScreenshot(path: item.currentPath, to: temporary, limit: max(item.size, 1))
            try Task.checkCancellation()
            let destination = uniqueDestination(named: item.name, in: root)
            try FileManager.default.moveItem(at: temporary, to: destination)
            TransferHistoryStore.record(name: destination.lastPathComponent, path: destination.path, succeeded: true, source: "screenshot")
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            session.message = L("已保存到下载文件夹")
        } catch {
            failed = !Task.isCancelled
            if failed { TransferHistoryStore.record(name: item.name, path: nil, succeeded: false, source: "screenshot") }
            session.message = failed ? error.localizedDescription : L("已取消下载")
        }
    }

    private func uniqueDestination(named name: String, in directory: URL) -> URL {
        let original = directory.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: original.path) else {
            let value = name as NSString
            let ext = value.pathExtension, stem = value.deletingPathExtension
            var number = 2
            while true {
                let candidate = directory.appendingPathComponent(ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
                if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
                number += 1
            }
        }
        return original
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
