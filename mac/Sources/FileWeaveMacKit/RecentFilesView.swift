import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum RecentFileType: String, CaseIterable {
    case all = "所有类型", image = "图片", video = "视频", audio = "音频"
    case document = "文档", archive = "压缩包", other = "其他"

    static func classify(_ file: PhoneFile) -> Self {
        guard !file.directory else { return .other }
        let ext = (file.name as NSString).pathExtension.lowercased()
        switch FilePreviewKind.resolve(file) {
        case .image: return .image
        case .media: return FilePreviewKind.isAudio(file) ? .audio : .video
        case .pdf, .text: return .document
        case .properties:
            switch ext {
            case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "rtf", "epub": return .document
            case "zip", "rar", "7z", "gz", "tgz", "tar", "bz2", "xz", "zst": return .archive
            case "mkv", "webm", "avi", "3gp", "flv", "m4v": return .video
            case "avif", "webp", "heif", "heic": return .image
            default: return UTType(filenameExtension: ext)?.conforms(to: .archive) == true ? .archive : .other
            }
        }
    }
}

extension PhoneRecentFile {
    var folderPath: String {
        let parent = path.split(separator: "/").dropLast()
        return (parent.first == "Phone storage" ? parent.dropFirst() : parent).joined(separator: "/")
    }
    var file: PhoneFile { PhoneFile(name: name, directory: directory, size: size) }

    private static let cacheDirectories: Set<String> = [".cache", ".thumbnail", ".thumbnails"]
    private static let temporaryExtensions: Set<String> = ["cache", "tmp", "crdownload", "download", "part", "partial"]
    private static let metadataNames: Set<String> = [".ds_store", ".nomedia", "thumbs.db", "desktop.ini"]

    var isRecentArtifact: Bool {
        let filename = name.lowercased()
        if Self.metadataNames.contains(filename) { return true }
        if let dot = filename.lastIndex(of: "."),
           Self.temporaryExtensions.contains(String(filename[filename.index(after: dot)...])) { return true }
        return path.split(separator: "/").dropLast().contains { Self.cacheDirectories.contains($0.lowercased()) }
    }
}

@MainActor
final class RecentFilesSession: ObservableObject {
    @Published private(set) var items: [PhoneRecentFile] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var usesStorageFallback = false
    @Published var typeFilter: RecentFileType = .all { didSet { pruneSelection() } }
    @Published var query = "" {
        didSet { pruneSelection() }
    }
    @Published var selection: Set<String> = []
    @Published private(set) var source: FileWeaveFolderSource?
    private var deviceID: String?
    private var generation = 0

    var visibleItems: [PhoneRecentFile] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typeFilter != .all || !query.isEmpty else { return items }
        return items.filter {
            (query.isEmpty || $0.name.localizedStandardContains(query) || $0.folderPath.localizedStandardContains(query))
                && (typeFilter == .all || RecentFileType.classify($0.file) == typeFilter)
        }
    }

    var selected: PhoneRecentFile? {
        selection.count == 1 ? visibleItems.first { selection.contains($0.id) } : nil
    }

    var selectedItems: [PhoneRecentFile] {
        visibleItems.filter { selection.contains($0.id) }
    }

    func toggleSelection(_ id: String) {
        selection = selection == [id] ? [] : [id]
    }

    @Published private(set) var keyboardFocus: String?
    private(set) var anchor: String?

    func click(_ id: String, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift), let anchor {
            selectRange(from: anchor, through: id, addingTo: modifiers.contains(.command) ? selection : [])
        } else if modifiers.contains(.command) {
            if selection.remove(id) == nil { selection.insert(id) }
            anchor = id
        } else {
            toggleSelection(id)
            anchor = id
        }
    }

    func selectRange(from first: String, through last: String, addingTo base: Set<String>) {
        let ids = visibleItems.map(\.id)
        guard let start = ids.firstIndex(of: first), let end = ids.firstIndex(of: last) else { return }
        anchor = first
        selection = base.union(ids[min(start, end)...max(start, end)])
    }

    func moveSelection(by step: Int) -> Bool {
        let visibleItems = self.visibleItems
        guard !visibleItems.isEmpty else { return false }
        let index: Int
        if let current = visibleItems.firstIndex(where: { selection.contains($0.id) }) {
            index = min(max(current + step, 0), visibleItems.count - 1)
        } else {
            index = step > 0 ? 0 : visibleItems.count - 1
        }
        keyboardFocus = visibleItems[index].id
        anchor = visibleItems[index].id
        selection = [visibleItems[index].id]
        return true
    }

    func updateItems(_ result: [PhoneRecentFile], isRecentIndex: Bool = true) {
        items = isRecentIndex ? result.filter { $0.size > 0 && !$0.isRecentArtifact } : result
        pruneSelection()
    }

    private func pruneSelection() {
        let ids = Set(visibleItems.map(\.id))
        selection.formIntersection(ids)
        if let anchor, !ids.contains(anchor) { self.anchor = nil }
    }

    func updatePhone(_ deviceID: String?) {
        guard self.deviceID != deviceID else { return }
        self.deviceID = deviceID
        clearSource()
    }

    private func clearSource() {
        generation += 1
        source = nil
        loading = false
        error = nil
        usesStorageFallback = false
        updateItems([])
    }

    func load(deviceID: String?) async {
        #if DEBUG
        if DebugPreview.isEnabled {
            updateItems([])
            source = nil
            usesStorageFallback = false
            loading = DebugPreview.mode == "recent-loading"
            error = ["offline", "failure"].contains(DebugPreview.mode ?? "")
                ? SourceError.noSource.localizedDescription : nil
            return
        }
        #endif
        guard let deviceID, self.deviceID == deviceID, !loading else { return }
        let generation = self.generation
        loading = true
        defer { if self.generation == generation { loading = false } }
        do {
            let resolved: FileWeaveFolderSource
            if let source {
                resolved = source
            } else {
                let discovered = await Task.detached(priority: .utility) {
                    FileWeaveFolderSource.discoverPaired(deviceHash: deviceID)
                }.value
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                guard let discovered else { throw SourceError.noSource }
                resolved = discovered
            }
            let result: [PhoneRecentFile]
            let isRecentIndex: Bool
            do {
                result = try await resolved.listRecentFiles()
                isRecentIndex = true
            } catch PhoneRecentError.unsupported {
                let root = try await resolved.listStorage(path: "", selected: false)
                guard root.enabled else { throw PhoneRecentError.sharingDisabled }
                if root.items.count == 1, let only = root.items.first, only.directory {
                    let children = try await resolved.listStorage(path: only.name, selected: false)
                    guard children.enabled else { throw PhoneRecentError.sharingDisabled }
                    result = children.items.map {
                        PhoneRecentFile(name: $0.name, path: only.name + "/" + $0.name,
                                        size: $0.size, added: 0, directory: $0.directory)
                    }
                } else {
                    result = root.items.map {
                        PhoneRecentFile(name: $0.name, path: $0.name, size: $0.size, added: 0, directory: $0.directory)
                    }
                }
                isRecentIndex = false
            }
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            source = resolved
            usesStorageFallback = !isRecentIndex
            updateItems(result, isRecentIndex: isRecentIndex)
            error = nil
        } catch {
            guard !Task.isCancelled, self.generation == generation else { return }
            source = nil
            usesStorageFallback = false
            updateItems([])
            self.error = (error as? PhoneRecentError)?.localizedDescription
                ?? L("无法读取最近文件，请检查手机连接后重试。")
        }
    }
}

struct RecentFilesView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var session: RecentFilesSession
    var openFolder: (PhoneRecentFile) -> Void

    var body: some View {
        Group {
            if session.loading && session.items.isEmpty {
                ProgressView(L("正在读取最近文件…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = session.error, session.items.isEmpty {
                ContentUnavailableView {
                    Label(L("最近文件暂不可用"), systemImage: "clock.badge.exclamationmark")
                } description: {
                    Text(LocalizedText.refresh(error))
                } actions: {
                    Button(L("重试")) { Task { await session.load(deviceID: app.connectedPhoneID) } }
                }
            } else if session.items.isEmpty {
                if session.usesStorageFallback {
                    ContentUnavailableView(L("这个目录还没有文件"), systemImage: "folder")
                } else {
                    ContentUnavailableView(L("暂无最近文件"), systemImage: "clock", description: Text(L("手机最近文件索引中暂无可读取项目。")))
                }
            } else if session.visibleItems.isEmpty {
                ContentUnavailableView {
                    Label(L("没有匹配的文件"), systemImage: "magnifyingglass")
                } description: {
                    if !session.query.isEmpty { Text(L("最近文件中没有与“{0}”匹配的项目", session.query)) }
                } actions: {
                    if session.typeFilter != .all { Button(L("所有类型")) { session.typeFilter = .all } }
                    if !session.query.isEmpty { Button(L("清除搜索")) { session.query = "" } }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(session.visibleItems) { item in
                                row(item).frame(height: RecentSelectionSurface.rowHeight).id(item.id)
                            }
                        }
                        .background(RecentSelectionSurface(session: session))
                    }
                    .onChange(of: session.keyboardFocus) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .background(RecentFilesKeyboardNavigation(session: session))
                }
            }
        }
        .task(id: app.isPanelVisible ? app.connectedPhoneID : nil) {
            guard app.isPanelVisible || DebugPreview.isEnabled else { return }
            let deviceID = app.connectedPhoneID
            while !Task.isCancelled {
                await session.load(deviceID: deviceID)
                try? await Task.sleep(for: .seconds(6))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .phoneFilesChanged)) { _ in
            guard app.isPanelVisible else { return }
            Task { await session.load(deviceID: app.connectedPhoneID) }
        }
    }

    private func row(_ item: PhoneRecentFile) -> some View {
        let selected = session.selection.contains(item.id)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { session.toggleSelection(item.id) } label: {
                    HStack(spacing: 10) {
                        RecentFileThumbnail(item: item, source: session.source)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                            if !item.folderPath.isEmpty {
                                Text(verbatim: item.folderPath)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                            }
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 3) {
                            if !item.directory { Text(FileWeaveFormat.bytes(item.size)) }
                            if item.added > 0 { Text(Date(timeIntervalSince1970: item.added), style: .date) }
                        }.font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                Menu {
                    RecentFileActions(item: item, source: session.source)
                    Button(L("在所在文件夹显示")) { openFolder(item) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(L("更多")).accessibilityLabel(L("更多操作：{0}", item.name))
            }
            .padding(.horizontal, 16)
            .background(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            Divider().padding(.leading, 16)
        }
    }
}

struct RecentBatchActions: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var session: RecentFilesSession
    @ObservedObject private var actions = PhoneFileActions.shared
    @State private var confirmDelete = false

    private var items: [PhoneActionItem] {
        session.selectedItems.map {
            PhoneActionItem(scope: "storage", path: $0.path, directory: $0.directory)
        }
    }

    private var selectedFiles: [PhoneRecentFile] { session.selectedItems }
    private var fileCount: Int { selectedFiles.filter { !$0.directory }.count }
    private var folderCount: Int { selectedFiles.filter(\.directory).count }
    private var combinedSize: Int64 {
        selectedFiles.filter { !$0.directory }.reduce(Int64(0)) { value, file in
            let (sum, overflow) = value.addingReportingOverflow(max(0, file.size))
            return overflow ? Int64.max : sum
        }
    }

    private func copyText(_ text: String, success: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        actions.message = pasteboard.setString(text, forType: .string) ? L(success) : L("无法复制到 Mac 剪贴板")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("已选 {0}", session.selection.count)).font(.headline)
            Text(L("{0} 个文件，{1} 个文件夹 · {2}", fileCount, folderCount, FileWeaveFormat.bytes(combinedSize)))
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(selectedFiles) { item in
                        HStack(spacing: 6) {
                            Label(item.name, systemImage: item.directory ? "folder" : "doc")
                                .lineLimit(1).truncationMode(.middle).help(item.path)
                            Spacer(minLength: 4)
                            Button { session.selection.remove(item.id) } label: {
                                Image(systemName: "xmark")
                            }
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L("取消选择“{0}”", item.name))
                            .help(L("取消选择“{0}”", item.name))
                        }.font(.caption)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 150)
            Divider()
            HStack {
                Button(L("清空选择")) { session.selection.removeAll() }
                Button(L("反选当前筛选结果")) {
                    let visible = Set(session.visibleItems.map(\.id))
                    session.selection = session.selection.symmetricDifference(visible)
                }
            }.controlSize(.small)
            Button {
                guard let source = session.source else { return }
                actions.download(items, source: source, app: app)
            } label: { Label(L("下载到 Mac"), systemImage: "arrow.down.circle") }
            .disabled(app.fileTransferTitle != nil)
            Button {
                guard let source = session.source else { return }
                actions.stage(items, source: source, cut: false)
            } label: { Label(L("复制供手机内粘贴"), systemImage: "doc.on.doc") }
            Button {
                guard let source = session.source else { return }
                actions.stage(items, source: source, cut: true)
            } label: { Label(L("剪切供手机内移动"), systemImage: "scissors") }
            Button {
                copyText(selectedFiles.map(\.name).joined(separator: "\n"), success: "已复制所选文件名")
            } label: { Label(L("复制文件名"), systemImage: "text.append") }
            Button {
                copyText(selectedFiles.map(\.path).joined(separator: "\n"), success: "已复制所选路径")
            } label: { Label(L("复制文件路径"), systemImage: "link") }
            Button {
                if let source = session.source { actions.runBatch(items, source: source, delete: false) }
            } label: { Label(L("分享所选文件"), systemImage: "square.and.arrow.up") }
            Button {
                if confirmDelete, let source = session.source {
                    confirmDelete = false
                    actions.runBatch(items, source: source, delete: true)
                } else { confirmDelete = true }
            } label: {
                HStack {
                    if actions.deleting != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: confirmDelete ? "trash.fill" : "trash") }
                    Text(L("删除所选文件"))
                }.foregroundStyle(confirmDelete ? Color.red : Color.primary)
            }
            .task(id: confirmDelete) {
                guard confirmDelete else { return }
                do { try await Task.sleep(for: .seconds(4)); confirmDelete = false } catch {}
            }
            if confirmDelete {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.up").foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(L("再点一次永久删除 {0} 项。", session.selection.count))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { confirmDelete = false } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(L("取消"))
                        .help(L("取消"))
                }
                .font(.caption)
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.borderless)
        .onChange(of: session.selection) { _, _ in confirmDelete = false }
        .disabled(actions.busy || session.source == nil)
        .padding().frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A transient, bounded thumbnail for image rows.  The original never lands in the
/// preview cache, and the temporary JPEG is removed as soon as AppKit has decoded it.
private struct RecentFileThumbnail: View {
    let item: PhoneRecentFile
    let source: FileWeaveFolderSource?
    @State private var image: NSImage?
    @State private var loading = false

    private var isImage: Bool { FilePreviewKind.resolve(item.file) == .image }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: isImage ? "photo" : (item.directory ? "folder" : "doc"))
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                if loading { ProgressView().controlSize(.mini) }
            }
        }
        .frame(width: 34, height: 34)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .clipped()
        .task(id: "\(item.path)-\(item.size)-\(item.added)-\(source?.storageIdentity ?? "")") {
            guard isImage, let source else { return }
            loading = true
            await PhoneThumbnailGate.shared.acquire()
            defer { Task { await PhoneThumbnailGate.shared.release() } }
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("fileweave-recent-thumbnail-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: temporary); loading = false }
            guard !Task.isCancelled else { return }
            do {
                try await source.downloadStorageThumbnail(path: item.path, to: temporary)
                try Task.checkCancellation()
                image = NSImage(contentsOf: temporary)
            } catch {
                if !Task.isCancelled { image = nil }
            }
        }
    }
}

/// The popover and main window both have native search fields. Leave their
/// editing keys alone, and handle arrows even before the list has been clicked.
private struct RecentFilesKeyboardNavigation: NSViewRepresentable {
    let session: RecentFilesSession

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak session] event in
            guard let window = view?.window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
                  event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            else { return event }

            let step: Int
            switch event.specialKey {
            case .upArrow: step = -1
            case .downArrow: step = 1
            default: return event
            }
            return session?.moveSelection(by: step) == true ? nil : event
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
    final class Coordinator { var monitor: Any? }
}

private enum RecentFileActionsPresentation { case toolbar, menu }

private struct RecentFileActions: View {
    @EnvironmentObject private var app: AppState
    let item: PhoneRecentFile
    let source: FileWeaveFolderSource?
    var presentation: RecentFileActionsPresentation = .menu
    @ObservedObject private var actions = PhoneFileActions.shared
    @State private var deleteArmed = false
    @State private var deleteTimer: Task<Void, Never>?

    private var target: PhoneActionItem { PhoneActionItem(scope: "storage", path: item.path, directory: item.directory) }
    private var isImage: Bool { FilePreviewKind.resolve(item.file) == .image }
    private var commandClick: Bool { NSApp.currentEvent?.modifierFlags.contains(.command) == true }

    var body: some View {
        Group {
            if isImage {
                Button {
                    if let source {
                        actions.copyImage(target, source: source, size: item.size,
                                          removePhoneOriginal: commandClick)
                    }
                } label: {
                    Label { Text(L("复制图片到 Mac")) } icon: { CopyActionIcon(kind: .imageToMac) }
                }
                .help(L("复制图片到 Mac · 按住 ⌘ 可复制后删除手机原件"))
                .accessibilityLabel(L("复制图片到 Mac"))
                .accessibilityHint(L("按住 Command 可在复制成功后删除手机原件。"))
            }
            Button {
                if let source { actions.stage([target], source: source, cut: commandClick) }
            } label: {
                Label { Text(L("复制供手机内粘贴")) } icon: { CopyActionIcon(kind: .fileToPhone) }
            }
            .help(L("复制供手机内粘贴 · 按住 ⌘ 可粘贴后删除原文件"))
            .accessibilityLabel(L("复制供手机内粘贴"))
            .accessibilityHint(L("按住 Command 可在手机粘贴后删除原文件。"))
            action(L("改名…"), icon: "pencil") {
                if let source { actions.rename(target, source: source) }
            }
            action(L("分享…"), icon: "square.and.arrow.up") {
                if let source { actions.run(.init(item: target, source: source), action: "share") }
            }
            action(L("下载到 Mac"), icon: "arrow.down.circle") {
                if let source { actions.download([target], source: source, app: app) }
            }
            if item.directory {
                action(L("粘贴到此文件夹"), icon: "doc.on.clipboard") {
                    if let source { actions.paste(to: target, source: source) }
                }.disabled(!actions.canPaste(source: source))
            }
        }.disabled(source == nil || actions.busy)
        if !item.directory {
            action(L("复制 CLI 命令"), icon: "terminal", perform: copyCLI)
        }
        if presentation == .toolbar {
            deleteButton
                .onDisappear { disarmDelete() }
        } else {
            action(L("永久删除…"), icon: "trash", role: .destructive) {
                if let source { actions.delete(target, source: source) }
            }.disabled(source == nil || actions.busy)
        }
    }

    @ViewBuilder private var deleteButton: some View {
        if actions.isDeleting(target, source: source) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 16, height: 16)
                .accessibilityLabel(L("正在删除“{0}”…", item.name))
                .help(L("正在删除“{0}”…", item.name))
        } else {
            confirmDeleteButton
        }
    }

    private var confirmDeleteButton: some View {
        Button {
            guard source != nil, !actions.busy else { return }
            if deleteArmed {
                disarmDelete()
                if let source { actions.deleteConfirmed(target, source: source) }
            } else {
                armDelete()
            }
        } label: {
            Label(L("永久删除…"), systemImage: deleteArmed ? "trash.fill" : "trash")
                .foregroundStyle(deleteArmed ? Color.red : Color.primary)
        }
        .disabled(source == nil || actions.busy)
        .help(deleteArmed ? L("再点一次红色删除图标确认，或点 X 取消") : L("永久删除…"))
        .popover(isPresented: $deleteArmed, attachmentAnchor: .point(.bottom), arrowEdge: .top) {
            HStack(spacing: 8) {
                Image(systemName: "trash.fill").foregroundStyle(.red)
                Text(L("再点一次红色删除图标确认，或点 X 取消。"))
                    .fixedSize(horizontal: false, vertical: true)
                Button { disarmDelete() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help(L("取消"))
                .accessibilityLabel(L("取消删除"))
            }
            .padding(10)
            .frame(width: 250)
        }
    }

    private func armDelete() {
        deleteTimer?.cancel()
        deleteArmed = true
        deleteTimer = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            deleteArmed = false
        }
    }

    private func disarmDelete() {
        deleteTimer?.cancel()
        deleteTimer = nil
        deleteArmed = false
    }

    private func action(_ title: String, icon: String, role: ButtonRole? = nil,
                        perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) { Label(title, systemImage: icon) }.help(title)
    }

    private func copyCLI() {
        func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "\(source?.cliPrefix ?? "fileweave") files get --path \(shellQuote(item.path)) --output \"$HOME/Downloads/\"\(shellQuote(item.name))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }
}

private struct CopyActionIcon: View {
    enum Kind { case imageToMac, fileToPhone }
    let kind: Kind

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: kind == .imageToMac ? "photo" : "doc.on.doc")
            Image(systemName: kind == .imageToMac ? "desktopcomputer" : "iphone")
                .font(.system(size: 8, weight: .semibold))
                .padding(1.5)
                .background(.regularMaterial, in: Circle())
                .offset(x: 3, y: 3)
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

struct RecentFilePreviewView: View {
    let item: PhoneRecentFile
    let source: FileWeaveFolderSource?
    let close: () -> Void
    @StateObject private var preview = FilePreviewModel()
    @State private var revision = UUID()
    @EnvironmentObject private var app: AppState
    @State private var sessionActive = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L("预览")).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                RecentFileActions(item: item, source: source, presentation: .toolbar)
                Button(action: close) { Label(L("返回剪贴板"), systemImage: "xmark") }
                    .help(L("返回剪贴板"))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .frame(height: 34)
            Divider()
            FilePreviewPane(model: preview, files: [item.file],
                            path: item.folderPath.isEmpty ? L("内置存储") : item.folderPath,
                            reload: { revision = UUID() }, showsHeader: false,
                            audioLocation: source.map { PreviewAudioLocation(device: $0.storageIdentity, path: item.path, selected: false) })
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .task(id: FilePreviewRequest(files: [item.file], path: [item.path], selected: false,
                                     source: source.map(ObjectIdentifier.init), enabled: source != nil && sessionActive && app.isPanelVisible, revision: revision)) {
            guard sessionActive, app.isPanelVisible, let source else { preview.clear(); return }
            await preview.load(file: item.file, path: item.path, source: source, selected: false)
        }
        .onDisappear { preview.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in
            sessionActive = false; preview.clear()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in sessionActive = true }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
            sessionActive = false; preview.clear()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)) { _ in sessionActive = true }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            sessionActive = false; preview.clear()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in sessionActive = true }
    }
}
