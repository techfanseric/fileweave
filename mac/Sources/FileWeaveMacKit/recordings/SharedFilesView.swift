import SwiftUI
import AppKit
import Combine

struct SharedFilesLoadToken: Equatable {
    let generation: UUID
    let path: [String]
    let selected: Bool
}

/// Owned by the controller's workspace so both hosts share directory and selection.
/// Only the latest request for the unchanged path/scope may commit a result.
final class SharedFilesSession: ObservableObject {
    let visibility: FileVisibilitySettings
    private var visibilityObserver: AnyCancellable?

    init(visibility: FileVisibilitySettings = .shared) {
        self.visibility = visibility
        visibilityObserver = visibility.$showsHiddenFiles.dropFirst().sink { [weak self] showsHidden in
            guard let self else { return }
            let visibleIDs = Set(self.items.filter {
                self.selected || FileVisibilitySettings.isVisible(name: $0.name, showsHiddenFiles: showsHidden)
            }.map(\.id))
            self.selectedIDs.formIntersection(visibleIDs)
        }
    }

    var visibleItems: [PhoneFile] {
        selected ? items : items.filter {
            FileVisibilitySettings.isVisible(name: $0.name, showsHiddenFiles: visibility.showsHiddenFiles)
        }
    }
    var filteredItems: [PhoneFile] {
        visibleItems.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    struct Highlight: Equatable { let id: String; let device: String }
    private var browsingLocation: (path: [String], rootElided: Bool)?
    private(set) var highlight: Highlight?
    private(set) var latestLoad: SharedFilesLoadToken?
    func clearSource() {
        latestLoad = nil
        source = nil
        items = []
        selectedIDs = []
        refreshID = UUID()
    }

    func showLocation(_ path: [String], selected: Bool = false) {
        highlight = nil
        openLocation(path, selected: selected)
    }

    func showHighlight(id: String, device: String) {
        highlight = Highlight(id: id, device: device)
        openLocation([], selected: true)
    }

    func resumeBrowsing() {
        let previous = browsingLocation
        showLocation(previous?.path ?? [])
        rootElided = previous?.rootElided ?? false
    }

    private func openLocation(_ path: [String], selected: Bool) {
        if selected && !self.selected {
            browsingLocation = (self.path, self.rootElided)
        } else if !selected {
            browsingLocation = nil
        }
        self.path = path
        self.selected = selected
        rootElided = false
        search = ""
        clearSource()
    }

    func beginLoad() -> SharedFilesLoadToken {
        let token = SharedFilesLoadToken(generation: UUID(), path: path, selected: selected)
        latestLoad = token
        return token
    }
    func accepts(_ token: SharedFilesLoadToken) -> Bool {
        latestLoad == token && path == token.path && selected == token.selected
    }
    @discardableResult
    func commit(_ token: SharedFilesLoadToken, items: [PhoneFile], effectivePath: [String], rootElided: Bool, enabled: Bool, version: Int64 = 0) -> Bool {
        guard accepts(token) else { return false }
        self.version = version
        self.items = items.sorted { a, b in a.directory != b.directory ? a.directory : a.name.localizedStandardCompare(b.name) == .orderedAscending }
        self.path = effectivePath; self.rootElided = rootElided; self.enabled = enabled
        selectedIDs.formIntersection(Set(visibleItems.map(\.id)))
        return true
    }
    @Published var version: Int64 = 0
    @Published var source: FileWeaveFolderSource?
    @Published var items: [PhoneFile] = []
    @Published var path: [String] = []
    @Published var rootElided = false
    @Published var selected = false
    @Published var selectedIDs: Set<String> = []
    @Published var enabled = true
    @Published var loading = false
    @Published var message: String?
    @Published var search = ""
    @Published var refreshID = UUID()
}

struct SharedFilesView: View {
    @Environment(\.fileWeaveOverviewVisible) private var overviewVisible
    @ObservedObject var bridge: BridgeProcess
    @EnvironmentObject private var app: AppState
    private enum FocusTarget: Hashable { case idle, search }
    @FocusState private var focus: FocusTarget?
    @ObservedObject var session: SharedFilesSession
    /// The home workspace pairs recent files with the phone clipboard.  In
    /// that context its sibling supplies the secondary pane instead of the
    /// generic empty preview.
    var showsPreview = true
    var showsFooter = true
    @ObservedObject private var visibility = FileVisibilitySettings.shared
    @StateObject private var preview = FilePreviewModel()
    @State private var previewAllowed = true
    @State private var previewRevision = UUID()
    @ObservedObject private var actions = PhoneFileActions.shared
    private var previewFiles: [PhoneFile] { filteredItems.filter { selectedIDs.contains($0.id) } }
    private var previewRequest: FilePreviewRequest {
        FilePreviewRequest(files: previewFiles, path: path, selected: selected,
                           source: source.map(ObjectIdentifier.init), enabled: enabled && previewAllowed, version: session.version, revision: previewRevision)
    }
    private var previewAudioLocation: PreviewAudioLocation? {
        guard let source, previewFiles.count == 1 else { return nil }
        return PreviewAudioLocation(device: source.storageIdentity, path: (path + [previewFiles[0].name]).joined(separator: "/"),
                                    selected: selected, version: session.version)
    }
    private var source: FileWeaveFolderSource? { get { session.source } nonmutating set { session.source = newValue } }
    private var items: [PhoneFile] { get { session.items } nonmutating set { session.items = newValue } }
    private var path: [String] { get { session.path } nonmutating set { session.path = newValue } }
    private var rootElided: Bool { get { session.rootElided } nonmutating set { session.rootElided = newValue } }
    private var selected: Bool { get { session.selected } nonmutating set { session.selected = newValue } }
    private var selectedIDs: Set<String> { get { session.selectedIDs } nonmutating set { session.selectedIDs = newValue } }
    private var enabled: Bool { get { session.enabled } nonmutating set { session.enabled = newValue } }
    private var loading: Bool { get { session.loading } nonmutating set { session.loading = newValue } }
    private var message: String? { get { session.message } nonmutating set { session.message = newValue } }
    private var search: String { get { session.search } nonmutating set { session.search = newValue } }
    private var transferring: Bool { actions.isDownloading }
    private var refreshID: UUID { get { session.refreshID } nonmutating set { session.refreshID = newValue } }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(width: 1, height: 1).focusable().focusEffectDisabled()
                .focused($focus, equals: .idle).accessibilityHidden(true)
            if !overviewVisible { HStack(spacing: 8) {
                NativeSearchField(text: $session.search, placeholder: L("搜索当前目录"))
                    .frame(height: 24)
                Menu {
                Picker(L("文件范围"), selection: Binding(get: { selected }, set: { value in
                    if value { session.showLocation([], selected: true) } else { session.resumeBrowsing() }
                })) {
                    Text(L("全部文件")).tag(false)
                    Text(L("刚刚共享")).tag(true)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)
                    Divider()
                    Toggle(L("显示隐藏文件"), isOn: $visibility.showsHiddenFiles)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(L("显示"))
            }
            .font(.system(size: 12))
            .controlSize(.regular)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            }
            if selected || path.count > (rootElided ? 1 : 0) { breadcrumbs }
            if !overviewVisible || selected || path.count > (rootElided ? 1 : 0) { Divider() }
            GeometryReader { geometry in
            HStack(spacing: 0) {
            Group {
                if loading {
                    // 发现（秒级广播 + 逐台探测）和读取是两件事：
                    // 找不到手机时一直说「正在读取」会让人以为下一秒就出结果。
                    ProgressView(source == nil ? L("正在寻找手机…") : L("正在读取手机文件…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if session.visibleItems.isEmpty {
                    if source == nil {
                        disconnectedState
                    } else {
                        emptyDirectoryState
                    }
                } else {
                    if filteredItems.isEmpty {
                        ContentUnavailableView {
                            Label(L("没有匹配的文件"), systemImage: "magnifyingglass")
                        } description: {
                            Text(L("当前目录没有名称包含“{0}”的项目", search))
                        }
                    } else {
                        // Retain native List selection and keyboard navigation.
                        List(selection: $session.selectedIDs) {
                            ForEach(filteredItems) { item in
                            fileRow(item)
                                .tag(item.id)
                                .onAppear { acknowledgeVisibleSelection() }
                                .fileWeaveListRow(isSelected: selectedIDs.contains(item.id))
                                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                            }
                        }
                        .contextMenu(forSelectionType: String.self) { ids in
                            let targets = filteredItems.filter { ids.contains($0.id) }
                            if let item = targets.first, targets.count == 1, item.directory {
                                Button(L("打开文件夹")) { navigate(to: path + [item.name]) }.disabled(transferring)
                            }
                            if !targets.isEmpty {
                                Button(L("复制 CLI 命令")) { copyCLI(for: targets) }
                                Divider()
                                if targets.count == 1, let item = targets.first {
                                    PhoneFileOperationMenu(item: actionItem(item), source: source, imageSize: item.size)
                                    Button(L("永久删除…"), role: .destructive) { if let source { actions.delete(actionItem(item), source: source) } }
                                } else {
                                    Button(L("复制供手机内粘贴")) { if let source { actions.stage(targets.map(actionItem), source: source, cut: false) } }
                                    Button(L("剪切供手机内移动")) { if let source { actions.stage(targets.map(actionItem), source: source, cut: true) } }
                                }
                                Button(L("下载到 Mac")) { saveItems(targets) }.disabled(transferring)
                            }
                            Button(L("粘贴到此文件夹")) { pasteHere() }.disabled(!actions.canPaste(source: source))
                        } primaryAction: { ids in
                            guard !transferring else { return }
                            let targets = filteredItems.filter { ids.contains($0.id) }
                            if let item = targets.first, targets.count == 1, item.directory {
                                navigate(to: path + [item.name])
                            } else { saveItems(targets) }
                        }
                        .listStyle(.plain)
                        .background(SelectionToggleObserver(ids: filteredItems.map(\.id), selected: selectedIDs, excludingTrailing: 32) { selectedIDs = [] })
                        .scrollContentBackground(.hidden)
                        .environment(\.defaultMinListRowHeight, 30)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsPreview {
                Divider()
                FilePreviewPane(model: preview, files: previewFiles,
                                path: "/" + (path + (previewFiles.count == 1 ? [previewFiles[0].name] : [])).joined(separator: "/"),
                                reload: { previewRevision = UUID() }, audioLocation: previewAudioLocation)
                    .frame(width: min(340, max(180, geometry.size.width / 3)))
            }
            }
            }.frame(maxHeight: .infinity)
            if showsFooter && (!session.visibleItems.isEmpty || transferring || overviewVisible) {
                Divider()
                HStack(spacing: 8) {
                    if overviewVisible {
                        Button { NotificationCenter.default.post(name: .fileWeaveShowDevice, object: nil) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: bridge.connectedPhoneID != nil ? "iphone.gen3.radiowaves.left.and.right" : "iphone.slash")
                                    .foregroundStyle(bridge.connectedPhoneID != nil ? Color.accentColor : .secondary)
                                Text(bridge.statusLine).lineLimit(1).truncationMode(.middle)
                            }
                        }.buttonStyle(.borderless).help(L("设备与设置"))
                        if case .ready(let device) = app.link {
                            Text(device.name).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    if overviewVisible {
                        overviewStatus
                    } else {
                        Text(message ?? (selected ? L("{0} 项 · {1}", filteredItems.count, L("刚刚共享")) : L("{0} 项", filteredItems.count)))
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    PhoneStorageFooter()
                    if !selectedIDs.isEmpty && !transferring {
                        Text(L("已选 {0}", selectedIDs.count)).font(.caption).foregroundStyle(.secondary)
                        Button(L("下载所选…")) { saveItems(filteredItems.filter { selectedIDs.contains($0.id) }) }
                    }
                }.padding(.horizontal, 12).padding(.vertical, 10)
            }
        }
        .task(id: previewRequest) {
            let request = previewRequest
            #if DEBUG
            if DebugPreview.isEnabled, let fixture = ProcessInfo.processInfo.environment["SNAPSHOT_PREVIEW_FILE"] {
                await preview.load(file: request.files.count == 1 ? request.files.first : nil, path: fixture, source: nil,
                                   selected: false, localURL: URL(fileURLWithPath: fixture))
                return
            }
            #endif
            await preview.load(file: request.enabled && request.files.count == 1 ? request.files.first : nil,
                               path: (request.path + (request.files.count == 1 ? [request.files[0].name] : [])).joined(separator: "/"),
                               source: source, selected: request.selected, version: request.version)
        }
        .onDisappear { preview.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in
            previewAllowed = false; preview.clear()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in
            previewAllowed = true; refreshID = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
            previewAllowed = false; preview.clear()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)) { _ in
            previewAllowed = true; refreshID = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            previewAllowed = false; preview.clear()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            previewAllowed = true; refreshID = UUID()
        }
        .task(id: refreshID) {
            guard app.isPanelVisible || DebugPreview.isEnabled else { return }
            await load()
            while app.isPanelVisible && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: source == nil ? 5_000_000_000 : 10_000_000_000)
                if app.isPanelVisible && !Task.isCancelled { await load(showProgress: false) }
            }
        }
        .onAppear { focus = .idle }
        .onChange(of: path) { _, _ in selectedIDs = [] }
        .defaultFocus($focus, .idle)
        .onChange(of: app.isPanelVisible) { _, visible in
            if visible { focus = .idle; previewAllowed = true; refreshID = UUID() }
            else { previewAllowed = false; preview.clear() }
        }
        .onExitCommand { focus = .idle }
        .onReceive(NotificationCenter.default.publisher(for: .fileWeaveFind)) { _ in focus = .search }
        .onReceive(NotificationCenter.default.publisher(for: .phoneFilesChanged)) { _ in refreshID = UUID() }

    }

    @ViewBuilder private var overviewStatus: some View {
        if let title = app.activeTaskTitle {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text(title).lineLimit(1)
                if app.fileTransferTitle != nil {
                    Button { app.cancelFileTransfer() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).help(L("取消"))
                        .accessibilityLabel(L("取消"))
                }
            }.help(title)
        } else if let error = app.errorText {
            Label(LocalizedText.refresh(error), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red).lineLimit(1).help(error)
        } else if let info = app.infoText {
            Text(info).lineLimit(1).help(info)
        } else {
            Text(selected ? L("{0} 项 · {1}", filteredItems.count, L("刚刚共享")) : L("{0} 项", filteredItems.count))
                .lineLimit(1)
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 8) {
            if selected {
                Button { session.resumeBrowsing() } label: {
                    Label(L("返回内置存储"), systemImage: "arrow.backward")
                }
                .fixedSize().foregroundStyle(Color.accentColor)
                Divider().frame(height: 12)
            }
            if path.count > (rootElided ? 1 : 0) {
                Button { path.removeLast(); search = ""; refreshID = UUID() } label: {
                    Image(systemName: "chevron.left")
                }
                .help(L("上一级目录")).accessibilityLabel(L("上一级目录"))
            }
            ViewThatFits(in: .horizontal) {
                breadcrumbTrail(compact: false).fixedSize(horizontal: true, vertical: false)
                breadcrumbTrail(compact: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if actions.canPaste(source: source) {
                Button(L("粘贴到此文件夹")) { pasteHere() }
                    .disabled(actions.busy).fixedSize()
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .help(path.joined(separator: "/"))
        .padding(.horizontal, 16).padding(.top, overviewVisible ? 8 : 0).padding(.bottom, 8)
    }

    private func breadcrumbTrail(compact: Bool) -> some View {
        let first = rootElided ? 1 : 0
        let ancestors = Array(first..<max(first, path.count - 1))
        return HStack(spacing: 6) {
            Button(selected ? L("刚刚共享") : (rootElided ? path[0] : L("手机存储"))) {
                navigate(to: rootElided ? Array(path.prefix(1)) : [])
            }
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: compact ? 120 : nil, alignment: .leading)
            if compact && !ancestors.isEmpty {
                Image(systemName: "chevron.right").font(.system(size: 9))
                Menu {
                    ForEach(ancestors, id: \.self) { index in
                        Button(path[index]) { navigate(to: Array(path.prefix(index + 1))) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(L("上一级目录"))
            }
            ForEach(compact ? Array(path.indices.suffix(path.count > first ? 1 : 0)) : Array(first..<path.count), id: \.self) { index in
                Image(systemName: "chevron.right").font(.system(size: 9))
                if index == path.count - 1 {
                    Text(path[index]).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                        .layoutPriority(1)
                } else {
                    Button(path[index]) { navigate(to: Array(path.prefix(index + 1))) }
                        .lineLimit(1).truncationMode(.middle).help(L("跳到 {0}", path[index]))
                }
            }
        }
    }

    private func navigate(to destination: [String]) {
        path = destination; search = ""; refreshID = UUID()
    }

    private var filteredItems: [PhoneFile] {
        session.filteredItems
    }

    /// 没找到手机：说明真话（是没配对、手机不在线还是配对失效），
    /// 给一句能照着做的指引，再给一个当场重试的入口。
    /// 底栏的连接状态来自录音通道的轮询，这一页自己的发现结果独立，
    /// 但「连没连上手机」是同一件事，所以标题和指引复用同一份。
    private var disconnectedState: some View {
        VStack(spacing: 10) {
            Image(systemName: "iphone.slash")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message ?? (bridge.connectedPhoneID == nil ? L("等待手机连接") : L("手机共享暂不可用")))
                .font(.system(size: 13))
                .multilineTextAlignment(.center)
            if !app.link.isReady, let hint = app.linkHint {
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Button(L("重新寻找手机")) { refreshID = UUID() }
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 找到了手机、但这个目录是空的（或共享已全局关闭）。
    private var emptyDirectoryState: some View {
        VStack(spacing: 12) {
            Image(systemName: enabled ? "folder" : "folder.badge.minus").font(.system(size: 24)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(message ?? (enabled ? L("这个目录还没有文件") : selected ? L("在手机上选择文件，点“共享到 Mac”") : L("手机已关闭全局文件共享")))
                .font(.system(size: 13)).multilineTextAlignment(.center)
            if !enabled && !selected { Text(L("主动共享的项目仍可在“刚刚共享”中使用")).font(.system(size: 12)).foregroundStyle(.secondary) }
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileRow(_ item: PhoneFile) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                Group {
                    if selectedIDs.contains(item.id) {
                        Image(systemName: item.directory ? "folder.fill" : "doc")
                    } else {
                        Image(systemName: item.directory ? "folder.fill" : "doc")
                            .foregroundStyle(item.directory ? Color.accentColor : Color.secondary)
                    }
                }.frame(width: 22)
                Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                Spacer(minLength: 8)
                Text(item.directory ? L("文件夹") : FileWeaveFormat.bytes(item.size))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            .contentShape(Rectangle())
            Menu {
                if item.directory { Button(L("打开文件夹")) { navigate(to: path + [item.name]) } }
                Button(L("复制 CLI 命令")) { copyCLI(for: [item]) }
                Divider()
                PhoneFileOperationMenu(item: actionItem(item), source: source, imageSize: item.size)
                Button(L("下载到 Mac")) { saveItems([item]) }
                Divider()
                Button(L("永久删除…"), role: .destructive) { if let source { actions.delete(actionItem(item), source: source) } }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(L("更多")).accessibilityLabel(L("更多操作：{0}", item.name))
        }
        .font(.system(size: 13))
        .padding(.vertical, 7)
        .disabled(transferring)
    }

    private func actionItem(_ item: PhoneFile) -> PhoneActionItem {
        PhoneActionItem(scope: "storage", path: (path + [item.name]).joined(separator: "/"), selected: selected, directory: item.directory)
    }
    private func pasteHere() {
        if let source { actions.paste(to: PhoneActionItem(scope: "storage", path: path.joined(separator: "/"), selected: selected, directory: true), source: source) }
    }
    @MainActor private func load(showProgress: Bool = true) async {
        if DebugPreview.isEnabled {
            loading = false; message = nil
            enabled = true
            items = DebugPreview.mode == "offline" || DebugPreview.mode == "empty" ? [] : [
                PhoneFile(name: "Documents", directory: true, size: 0),
                PhoneFile(name: "Recordings", directory: true, size: 0),
                PhoneFile(name: "会议记录 — 项目计划.pdf", directory: false, size: 2_480_000),
                PhoneFile(name: "A long filename that keeps the important beginning and extension readable on a smaller Mac window.zip", directory: false, size: 120_000_000),
                PhoneFile(name: "Prototype.png", directory: false, size: 854_000),
                PhoneFile(name: "Readme.md", directory: false, size: 120),
                PhoneFile(name: "Sample.html", directory: false, size: 256),
                PhoneFile(name: "Sample.wav", directory: false, size: 32_044),
                PhoneFile(name: ".Hidden notes.txt", directory: false, size: 128),
                PhoneFile(name: ".Private folder", directory: true, size: 0)
            ]
            if let n = Int(ProcessInfo.processInfo.environment["SNAPSHOT_SELECT"] ?? "") { selectedIDs = Set(items.prefix(n).map(\.id)) }
            if let name = ProcessInfo.processInfo.environment["SNAPSHOT_SELECTED_FILE"] { selectedIDs = [name] }
            return
        }
        let token = session.beginLoad()
        let originalSource = source
        let highlight = token.selected ? session.highlight : nil
        let deviceHash = highlight?.device ?? app.connectedPhoneID
        loading = showProgress; message = nil
        defer { if session.latestLoad == token { loading = false } }
        do {
            let resolved: FileWeaveFolderSource?
            if let originalSource { resolved = originalSource }
            else { resolved = await Task.detached { FileWeaveFolderSource.discoverPaired(deviceHash: deviceHash) }.value }
            try Task.checkCancellation()
            guard let resolved else { throw SourceError.server(L("等待手机连接，连接后点刷新即可浏览")) }
            var effectivePath = token.path
            var elided = rootElided
            var result = try await resolved.listStorage(path: effectivePath.joined(separator: "/"), selected: token.selected)
            // Work only from this request's captured path. A late root response must
            // never navigate another host back out of a directory the user opened.
            if effectivePath.isEmpty {
                elided = !token.selected && result.items.count == 1 && result.items[0].directory
                if elided {
                    effectivePath = [result.items[0].name]
                    result = try await resolved.listStorage(path: effectivePath.joined(separator: "/"), selected: token.selected)
                }
            }
            try Task.checkCancellation()
            if session.commit(token, items: result.items, effectivePath: effectivePath, rootElided: elided, enabled: result.enabled, version: result.version) {
                source = resolved
            }
        } catch is CancellationError { }
        catch {
            guard session.accepts(token) else { return }
            items = []; message = error.localizedDescription; source = nil
        }
    }

    private func acknowledgeVisibleSelection() {
        guard selected, path.isEmpty, enabled, app.isPanelVisible, let highlight = session.highlight else { return }
        bridge.acknowledgeHighlight(id: highlight.id, device: highlight.device)
    }

    @MainActor private func saveItems(_ targets: [PhoneFile]) {
        guard let source else { return }
        actions.download(targets.map(actionItem), source: source, app: app)
    }

    private func copyCLI(for targets: [PhoneFile]) {
        let commands = targets.map { item -> String in
            let remote = (path + [item.name]).joined(separator: "/")
            let quoted = "'" + remote.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let output = "'" + item.name.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "\(source?.cliPrefix ?? "fileweave") files \(item.directory ? "list" : "get") --path \(quoted)\(selected ? " --selected" : "")" + (item.directory ? "" : " --output \"$HOME/Downloads/\"\(output)")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commands.joined(separator: "\n"), forType: .string)
        message = L("已复制 CLI 命令，可交给 AI 读取。")
    }

}
