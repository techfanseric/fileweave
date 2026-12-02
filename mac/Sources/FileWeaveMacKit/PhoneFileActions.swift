import SwiftUI
import AppKit

struct PhoneActionItem: Codable, Equatable {
    let scope: String
    let path: String
    var selected = false
    var directory = false
    var name: String { (path as NSString).lastPathComponent }
}
struct PhoneActionResult: Decodable {
    let queued: Bool
    let url: String?
}

func localizedPhoneOperationError(_ detail: String) -> String {
    switch detail {
    case "Sharing stopped": return L("手机已停止共享")
    case "Destination already exists": return L("目标文件已存在，未覆盖。")
    case "File no longer exists", "Screenshot no longer exists", "Recording no longer exists": return L("手机文件已不存在，请重新选择。")
    case "Invalid file name": return L("文件名无效，不能包含路径分隔符。")
    case "Invalid destination folder", "Select a destination folder": return L("请选择有效的目标文件夹，不能粘贴到自身或子目录。")
    case "Cannot modify a shared root": return L("不能修改共享根目录。")
    case "Phone is busy": return L("手机正忙，请稍后重试。")
    case "Phone share timed out": return L("手机分享启动超时，请重试。")
    case "File operations unavailable": return L("请更新手机端以使用文件操作。")
    default: return L("手机文件操作失败：{0}", detail)
    }
}

/// Shared by all lists. Presentations live outside Menu, which is destroyed when it closes.
@MainActor final class PhoneFileActions: ObservableObject {
    static let shared = PhoneFileActions()
    struct Target {
        let item: PhoneActionItem
        let source: FileWeaveFolderSource
    }
    enum Prompt { case rename(Target), delete(Target) }
    @Published var prompt: Prompt?
    @Published var name = ""
    @Published var message: String?
    @Published var shareURL: String?
    @Published private(set) var deleting: Target?

    func isDeleting(_ item: PhoneActionItem, source: FileWeaveFolderSource?) -> Bool {
        guard let deleting, let source else { return false }
        return deleting.item == item && deleting.source.storageIdentity == source.storageIdentity
    }

    private func beginDeleting(_ target: Target) {
        deleting = target
        message = L("正在删除“{0}”…", target.item.name)
    }

    @Published var busy = false
    @Published private(set) var clipboard: [Target] = []
    @Published private(set) var savedDownloads: [URL] = []
    @Published private(set) var retryDownload: [PhoneActionItem] = []
    @Published private(set) var isDownloading = false
    private var cutting = false
    private var retrySource: FileWeaveFolderSource?
    private var retryDeviceID: String?
    private var downloadTask: Task<Void, Never>?

    func stage(_ items: [PhoneActionItem], source: FileWeaveFolderSource, cut: Bool) {
        guard !busy, !items.isEmpty else { return }
        clipboard = items.map { Target(item: $0, source: source) }
        cutting = cut
        clearFeedback()
        message = cut ? L("已剪切 {0} 项，粘贴后会从原位置移除。", items.count)
                      : L("已复制 {0} 项，可在手机文件夹粘贴。", items.count)
    }
    func canPaste(source: FileWeaveFolderSource?) -> Bool {
        guard let source, !clipboard.isEmpty else { return false }
        return clipboard.allSatisfy { $0.source.storageIdentity == source.storageIdentity }
    }

    func clearFeedback() {
        message = nil
        shareURL = nil
        savedDownloads = []
        retryDownload = []
        retrySource = nil
        retryDeviceID = nil
    }
    func rename(_ item: PhoneActionItem, source: FileWeaveFolderSource) {
        name = item.name; prompt = .rename(Target(item: item, source: source))
    }
    func delete(_ item: PhoneActionItem, source: FileWeaveFolderSource) { prompt = .delete(Target(item: item, source: source)) }
    func confirm() {
        guard let prompt else { return }
        self.prompt = nil
        switch prompt {
        case .rename(let target): run(target, action: "rename", name: name)
        case .delete(let target): run(target, action: "delete")
        }
    }
    func run(_ target: Target, action: String, name: String? = nil) {
        guard !busy else { return }
        clearFeedback()
        busy = true
        if action == "delete" { beginDeleting(target) }
        else { message = L("正在处理…") }
        Task {
            defer { deleting = nil; busy = false }
            do {
                let result = try await target.source.performFileOperation(action: action, item: target.item, name: name)
                shareURL = result.url
                if result.url != nil { message = L("手机分享已开启，复制链接即可发送。") }
                else if result.queued, action == "delete" { message = L("永久删除已排队，请在手机文件任务中查看结果。") }
                else { message = result.queued ? L("已交给手机处理，可在手机任务中查看进度。") : L("操作完成") }
                NotificationCenter.default.post(name: .phoneFilesChanged, object: nil)
            } catch { message = error.localizedDescription }
        }
    }
    func runBatch(_ items: [PhoneActionItem], source: FileWeaveFolderSource, delete: Bool) {
        guard !busy, items.count > 1 else { return }
        clearFeedback()
        busy = true
        if delete { deleting = Target(item: items[0], source: source) }
        message = delete ? L("正在删除 {0} 项…", items.count) : L("正在分享 {0} 项…", items.count)
        Task {
            defer { deleting = nil; busy = false }
            do {
                let result = try await source.performBatchOperation(action: delete ? "delete" : "share", items: items)
                shareURL = result.url
                if delete {
                    message = L("已提交 {0} 项删除任务。", items.count)
                    NotificationCenter.default.post(name: .phoneFilesChanged, object: nil)
                } else { message = L("手机分享已开启，复制链接即可发送。") }
            } catch { message = error.localizedDescription }
        }
    }
    func paste(to destination: PhoneActionItem, source: FileWeaveFolderSource) {
        guard !busy, !destination.path.isEmpty, canPaste(source: source) else { return }
        let targets = clipboard, move = cutting
        clearFeedback()
        busy = true; message = L("正在处理…")
        Task {
            defer { busy = false }
            var submitted = 0
            do {
                for target in targets {
                    _ = try await source.performFileOperation(action: move ? "move" : "copy", item: target.item, destination: destination)
                    submitted += 1
                    if move { clipboard.removeFirst() }
                }
                message = L("已提交 {0}/{1} 项，可在手机文件任务中查看结果。", submitted, targets.count)
            } catch let error as URLError {
                message = L("已确认提交 {0}/{1} 项。请在手机文件任务中核对结果后重试。", submitted, targets.count)
                if error.code == .cancelled { return }
            } catch {
                message = L("已提交 {0}/{1} 项。{2}", submitted, targets.count, error.localizedDescription)
            }
            if submitted > 0 { NotificationCenter.default.post(name: .phoneFilesChanged, object: nil) }
        }
    }
    /// Copies the image into the Mac pasteboard. When requested, the phone original
    /// is removed only after the pasteboard write succeeds.
    func copyImage(_ item: PhoneActionItem, source: FileWeaveFolderSource, size: Int64,
                   removePhoneOriginal: Bool = false) {
        guard !busy else { return }
        clearFeedback()
        busy = true; message = L("正在处理…")
        Task {
            defer { deleting = nil; busy = false }
            let store = FilePreviewStore()
            defer { store.clear() }
            do {
                let url = try store.destination(for: item.name)
                try await source.downloadPreview(path: item.path, selected: item.selected, to: url, limit: max(size, 1))
                try ImageClipboard.copy(url: url)
                guard removePhoneOriginal else {
                    message = L("图片已复制，可在 Mac 粘贴使用。")
                    return
                }
                beginDeleting(Target(item: item, source: source))
                do {
                    if item.scope == "screenshots" {
                        let collection: ScreenshotCollection = item.path.hasPrefix("DCIM/Camera/")
                            ? .cameraPhotos : .screenshots
                        let screenshot = PhoneScreenshot(id: item.path, path: item.path, size: size,
                                                         mtime: 0, trashPath: nil)
                        try await source.changeScreenshot(screenshot, restore: false, collection: collection)
                        message = L("图片已复制到 Mac，手机原图已移到回收站。")
                    } else {
                        let result = try await source.performFileOperation(action: "delete", item: item)
                        message = result.queued
                            ? L("图片已复制到 Mac，手机原件已排队删除。")
                            : L("图片已复制到 Mac，手机原件已删除。")
                    }
                } catch {
                    message = L("图片已复制到 Mac，但手机原件删除失败：{0}", error.localizedDescription)
                }
            } catch { message = error.localizedDescription }
        }
    }

    /// Executes a previously armed delete without opening the slower bottom prompt.
    func deleteConfirmed(_ item: PhoneActionItem, source: FileWeaveFolderSource) {
        run(Target(item: item, source: source), action: "delete")
    }
    func canRetryDownload(for app: AppState) -> Bool {
        retrySource != nil && retryDeviceID == app.connectedPhoneID && !app.isWaitingForPhone && !retryDownload.isEmpty
    }

    func retryRemaining(app: AppState) {
        guard canRetryDownload(for: app), let source = retrySource else { return }
        let current = app.fileOperationsSource
        let refreshed = current?.storageIdentity == source.storageIdentity ? current : nil
        download(retryDownload, source: refreshed ?? source, app: app, previous: savedDownloads)
    }

    func revealDownloads() {
        guard !savedDownloads.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(savedDownloads)
    }

    func download(_ items: [PhoneActionItem], source: FileWeaveFolderSource, app: AppState, previous: [URL] = []) {
        guard !busy, !items.isEmpty, app.fileTransferTitle == nil else { return }
        clearFeedback()
        savedDownloads = previous
        busy = true
        isDownloading = true
        let total = previous.count + items.count
        let deviceID = app.connectedPhoneID
        let root = MacPaths.downloads
        let staging = root.appendingPathComponent(".fileweave-download-\(UUID().uuidString)", isDirectory: true)
        let updateProgress = {
            let text = L("正在下载，已保存 {0}/{1} 项", self.savedDownloads.count, total)
            self.message = text
            app.updateFileTransfer(text)
        }
        let initial = L("正在下载，已保存 {0}/{1} 项", previous.count, total)
        message = initial
        app.beginFileTransfer(initial, cancel: { [weak self] in self?.downloadTask?.cancel() })
        downloadTask = Task {
            var failed = false
            defer {
                busy = false
                isDownloading = false
                downloadTask = nil
                try? FileManager.default.removeItem(at: staging)
                app.finishFileTransfer(message, failed: failed)
            }
            var currentIndex = 0
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                for (index, item) in items.enumerated() {
                    currentIndex = index
                    let temporary = staging.appendingPathComponent(UUID().uuidString, isDirectory: item.directory)
                    try await downloadTree(item, source: source, to: temporary, depth: 0)
                    try Task.checkCancellation()
                    let output = try moveDownload(temporary, named: item.name, into: root)
                    savedDownloads.append(output)
                    TransferHistoryStore.record(name: output.lastPathComponent, path: output.path, succeeded: true)
                    updateProgress()
                }
                message = L("已保存 {0}/{1} 项到下载文件夹。", savedDownloads.count, total)
                revealDownloads()
            } catch {
                let canceled = Task.isCancelled || error is CancellationError
                if canceled {
                    message = L("已取消，已保存 {0}/{1} 项。", savedDownloads.count, total)
                } else {
                    failed = true
                    retryDownload = Array(items.dropFirst(currentIndex))
                    retrySource = source
                    retryDeviceID = deviceID
                    let name = items[currentIndex].name
                    TransferHistoryStore.record(name: name, path: nil, succeeded: false)
                    let reason = (error as? SourceError)?.localizedDescription ?? L("请检查连接和下载文件夹后重试。")
                    message = L("已保存 {0}/{1} 项，无法下载“{2}”。{3}", savedDownloads.count, total, name, reason)
                }
            }
        }
    }

    private func moveDownload(_ temporary: URL, named name: String, into root: URL) throws -> URL {
        let filename = name as NSString
        var suffix = 1
        while true {
            let candidate = suffix == 1 ? name : filename.deletingPathExtension + " \(suffix)" +
                (filename.pathExtension.isEmpty ? "" : "." + filename.pathExtension)
            let output = root.appendingPathComponent(candidate)
            do {
                try FileManager.default.moveItem(at: temporary, to: output)
                return output
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                suffix += 1
            }
        }
    }

    private func downloadTree(_ item: PhoneActionItem, source: FileWeaveFolderSource, to url: URL, depth: Int) async throws {
        try Task.checkCancellation()
        guard depth < 64 else { throw SourceError.server(L("目录层级过深")) }
        if item.directory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let listing = try await source.listStorage(path: item.path, selected: item.selected)
            guard listing.enabled else { throw SourceError.noSource }
            for child in listing.items {
                try await downloadTree(PhoneActionItem(scope: "storage", path: item.path + "/" + child.name, selected: item.selected, directory: child.directory),
                                       source: source, to: url.appendingPathComponent(child.name), depth: depth + 1)
            }
        } else { try await source.downloadStorage(path: item.path, selected: item.selected, to: url) }
    }
}

extension Notification.Name { static let phoneFilesChanged = Notification.Name("FileWeavePhoneFilesChanged") }

struct PhoneFileOperationMenu: View {
    let item: PhoneActionItem
    let source: FileWeaveFolderSource?
    var imageSize: Int64? = nil
    @ObservedObject private var actions = PhoneFileActions.shared
    var body: some View {
        Group {
            if let imageSize, !item.directory,
               FilePreviewKind.resolve(PhoneFile(name: item.name, directory: false, size: imageSize)) == .image {
                Button(L("复制图片到 Mac")) {
                    if let source {
                        actions.copyImage(item, source: source, size: imageSize,
                                          removePhoneOriginal: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
                    }
                }
            }
            Button(L("复制供手机内粘贴")) {
                if let source {
                    actions.stage([item], source: source,
                                   cut: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
                }
            }
            Button(L("剪切供手机内移动")) { if let source { actions.stage([item], source: source, cut: true) } }
            Button(L("改名…")) { if let source { actions.rename(item, source: source) } }
            Button(L("分享…")) { if let source { actions.run(.init(item: item, source: source), action: "share") } }
            if item.directory {
                Button(L("粘贴到此文件夹")) { if let source { actions.paste(to: item, source: source) } }
                    .disabled(!actions.canPaste(source: source))
            }
        }.disabled(source == nil || actions.busy)
    }
}

struct PhoneFileActionBar: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var actions = PhoneFileActions.shared
    var body: some View {
        if let prompt = actions.prompt {
            switch prompt {
            case .rename(let target):
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("改名：{0}", target.item.name)).font(.headline)
                    TextField(L("文件名"), text: $actions.name).textFieldStyle(.roundedBorder).onSubmit { actions.confirm() }
                    HStack {
                        Spacer()
                        Button(L("取消")) { actions.prompt = nil }
                        Button(L("确认")) { actions.confirm() }.disabled(actions.name.isEmpty)
                    }
                }
                .padding(12).frame(maxWidth: .infinity).background(.regularMaterial)
            case .delete(let target):
                HStack(spacing: 10) {
                    Image(systemName: "trash.fill").foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("永久删除手机上的“{0}”？", target.item.name)).font(.headline)
                        Text(L("此操作会删除手机原件，无法撤销。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 10)
                    Button { actions.prompt = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help(L("取消"))
                        .accessibilityLabel(L("取消删除"))
                    Button(role: .destructive) { actions.confirm() } label: {
                        Image(systemName: "trash.fill").foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                    .help(L("永久删除"))
                    .accessibilityLabel(L("永久删除"))
                }
                .padding(12).frame(maxWidth: .infinity).background(.regularMaterial)
            }
        } else if let message = actions.message {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if actions.busy { ProgressView().controlSize(.small) }
                    Text(message)
                        .font(actions.deleting == nil ? .callout : .headline)
                        .textSelection(.enabled)
                    Spacer()
                    if actions.isDownloading {
                        Button(L("取消")) { app.cancelFileTransfer() }
                    } else if !actions.busy {
                        Button { actions.clearFeedback() } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).help(L("关闭"))
                    }
                }
                if !actions.isDownloading && (!actions.savedDownloads.isEmpty || actions.canRetryDownload(for: app)) {
                    HStack {
                        if !actions.savedDownloads.isEmpty {
                            Button(L("在访达中显示")) { actions.revealDownloads() }
                        }
                        if actions.canRetryDownload(for: app) {
                            Button(L("重试剩余")) { actions.retryRemaining(app: app) }
                        }
                    }
                }
                if let link = actions.shareURL {
                    HStack {
                        Text(link).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button(L("复制链接")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link, forType: .string) }
                    }
                }
            }.padding(12).background(.regularMaterial)
        }
    }
}
