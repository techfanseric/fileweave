import SwiftUI
import AppKit
import Combine

private struct WorkspaceOverviewVisibleKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var fileWeaveOverviewVisible: Bool {
        get { self[WorkspaceOverviewVisibleKey.self] }
        set { self[WorkspaceOverviewVisibleKey.self] = newValue }
    }
}

public extension Notification.Name {
    static let fileWeaveShowDevice = Notification.Name("FileWeave.showDevice")
    static let fileWeaveFind = Notification.Name("FileWeave.find")
    static let fileWeaveRefresh = Notification.Name("FileWeave.refresh")
    static let fileWeaveSelectAll = Notification.Name("FileWeave.selectAll")
}

/// Shared by both hosts: opening a window never creates another directory/selection/task.
@MainActor
public final class WorkspaceSession: ObservableObject {
    private static let lastPageKey = "workspace.lastPage"
    private static let lastPageMigrationKey = "workspace.lastPage.v2"
    /// No selected top destination is the useful overview: recent phone files
    /// beside the latest phone clipboard, rather than an empty preview pane.
    @Published var page: WorkspacePage? {
        didSet {
            if let page { UserDefaults.standard.set(page.rawValue, forKey: Self.lastPageKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.lastPageKey) }
        }
    }
    @Published var showsHistory = false
    let files = SharedFilesSession()
    let screenshots = ScreenshotsSession()
    let clipboard = PhoneClipboardSession()
    let recent = RecentFilesSession()
    public init() {
        // Older builds opened every popover by forcing `.files`, which also
        // persisted that synthetic navigation as if the user had chosen it.
        // Discard that one polluted value once; all subsequent choices are
        // genuine and are remembered normally.
        if !UserDefaults.standard.bool(forKey: Self.lastPageMigrationKey) {
            if UserDefaults.standard.string(forKey: Self.lastPageKey) == WorkspacePage.files.rawValue {
                UserDefaults.standard.removeObject(forKey: Self.lastPageKey)
            }
            UserDefaults.standard.set(true, forKey: Self.lastPageMigrationKey)
        }
        page = UserDefaults.standard.string(forKey: Self.lastPageKey).flatMap(WorkspacePage.init(rawValue:))
        // No top destination is selected by default. Until the phone's real
        // recent-file index is available here, show live phone files rather
        // than mislabeling the empty "Recently Shared" scope as recent files.
        files.selected = false
        Task.detached(priority: .utility) {
            FilePreviewStore.sweep(root: FilePreviewStore.root, before: Date().addingTimeInterval(-3600))
        }
        #if DEBUG
        if DebugPreview.isEnabled, ProcessInfo.processInfo.environment["SNAPSHOT_DEEP_PATH"] == "1" {
            files.rootElided = true
            files.path = ["Internal shared storage", "Documents", "Research notes", "A long current folder name from the research and product planning meeting"]
        }
        #endif
    }
    #if DEBUG
    public var debugSelectedFileCount: Int { files.selectedIDs.count }
    public func setPreviewDestination(_ name: String) {
        switch name {
        case "overview": page = nil
        case "screenshots": page = .screenshots
        case "clipboard": page = .clipboard
        case "recordings", "transcript": page = .recordings
        case "inbox", "transfers": page = .files
        case "device", "storage": page = .device; showsHistory = name == "storage"
        default: page = .files
        }
    }
    #endif
    public func showFiles() { if page != .files { page = .files } }
    public func showOverview() { page = nil }

    public func showHighlightedFiles(id: String, device: String) {
        files.showHighlight(id: id, device: device)
        showFiles()
    }

    func showLocation(of item: PhoneRecentFile) {
        let components = item.path.split(separator: "/").map(String.init)
        files.showLocation(item.directory ? components : Array(components.dropLast()))
        showFiles()
    }
    public func refresh(app: AppState) {
        if app.isWaitingForPhone && page != .clipboard { return }
        switch page {
        case nil: refreshRecentFiles(deviceID: app.connectedPhoneID)
        case .files: files.refreshID = UUID()
        case .screenshots: screenshots.refreshID = UUID()
        case .clipboard: Task { await clipboard.refresh() }
        case .recordings, .device: Task { await app.userRefresh() }
        }
    }
    func refreshRecentFiles(deviceID: String?) {
        Task { await recent.load(deviceID: deviceID) }
    }

    private var lastPhoneID: String?
    public func updatePhone(_ deviceID: String?) {
        if let deviceID {
            if let lastPhoneID, lastPhoneID != deviceID {
                files.showLocation([])
            }
            lastPhoneID = deviceID
        }
        files.clearSource()
        recent.updatePhone(deviceID)
        screenshots.clearSource()
    }
    public func stageFileSelection(cut: Bool) -> Bool {
        let actions = PhoneFileActions.shared
        guard !actions.busy else { return false }
        switch page {
        case nil:
            guard let source = recent.source else { return false }
            let items = recent.selectedItems.map {
                PhoneActionItem(scope: "storage", path: $0.path, directory: $0.directory)
            }
            guard !items.isEmpty else { return false }
            actions.stage(items, source: source, cut: cut)
        case .files:
            guard let source = files.source else { return false }
            let items = files.filteredItems.filter { files.selectedIDs.contains($0.id) }.map {
                PhoneActionItem(scope: "storage", path: (files.path + [$0.name]).joined(separator: "/"),
                                selected: files.selected, directory: $0.directory)
            }
            guard !items.isEmpty else { return false }
            actions.stage(items, source: source, cut: cut)
        default: return false
        }
        return true
    }

    public func pasteIntoPhoneFolder() -> Bool {
        let actions = PhoneFileActions.shared
        guard page == .files, let source = files.source, !actions.busy,
              actions.canPaste(source: source) else { return false }
        var target = files.path
        let selection = files.filteredItems.filter { files.selectedIDs.contains($0.id) }
        if selection.count == 1, let folder = selection.first, folder.directory { target.append(folder.name) }
        guard !target.isEmpty else { return false }
        actions.paste(to: PhoneActionItem(scope: "storage", path: target.joined(separator: "/"),
                                        selected: files.selected, directory: true), source: source)
        return true
    }

    public func selectAll(app: AppState) {
        switch page {
        case nil: recent.selection = Set(recent.visibleItems.map(\.id))
        case .files: files.selectedIDs = Set(files.filteredItems.map(\.id))
        case .recordings: app.selectAll()
        case .screenshots: screenshots.selection = Set(screenshots.visible.map(\.id))
        case .clipboard, .device: break
        }
    }
}

enum WorkspacePage: String, Hashable {
    case files, screenshots, recordings, clipboard, device
    var title: String {
        switch self {
        case .files: return L("手机文件")
        case .screenshots: return L("手机截图")
        case .clipboard: return L("手机剪贴板")
        case .recordings: return L("录音与转录")
        case .device: return L("设备与设置")
        }
    }
}

/// Optional larger window, with the same work session as the menu-bar panel.
public struct FileWeavePanelView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var bridge: BridgeProcess
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject private var workspace: WorkspaceSession
    @ObservedObject private var recent: RecentFilesSession

    public init(bridge: BridgeProcess, workspace: WorkspaceSession? = nil, showsRecordings: Bool = false, showsStorageHistory: Bool = false, showsTransfers: Bool = false, showsScreenshots: Bool = false) {
        self.bridge = bridge
        let model = workspace ?? WorkspaceSession()
        if showsScreenshots { model.page = .screenshots }
        else if showsStorageHistory { model.page = .device; model.showsHistory = true }
        else if showsTransfers { model.page = .files }
        else if showsRecordings { model.page = .recordings }
        _workspace = ObservedObject(wrappedValue: model)
        _recent = ObservedObject(wrappedValue: model.recent)
    }
    public var body: some View {
        NavigationSplitView {
            List(selection: $workspace.page) {
                Section(L("工作区")) {
                    Button { workspace.showOverview() } label: { Label(L("概览"), systemImage: "rectangle.split.2x1") }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(workspace.page == nil ? .isSelected : [])
                    Label(L("手机文件"), systemImage: "folder").tag(WorkspacePage.files)
                    Label(L("手机截图"), systemImage: "photo.on.rectangle").tag(WorkspacePage.screenshots)
                    Label(L("录音"), systemImage: "waveform").tag(WorkspacePage.recordings)
                    Label(L("手机剪贴板"), systemImage: "clipboard").tag(WorkspacePage.clipboard)
                }
                Section(L("连接")) {
                    Label(L("设备与设置"), systemImage: "iphone").tag(WorkspacePage.device)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 280)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(bridge.statusLine, systemImage: bridge.connectedPhoneID == nil ? "iphone.slash" : "iphone")
                        .font(.callout).lineLimit(2)
                    if case .ready(let device) = app.link {
                        Text(device.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        } detail: {
            WorkspaceContentView(bridge: bridge, workspace: workspace)
                .navigationTitle(workspace.page?.title ?? L("概览"))
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        if workspace.page == nil {
                            NativeSearchField(text: $recent.query, placeholder: recent.usesStorageFallback ? L("搜索当前目录") : L("搜索最近文件"))
                                .frame(width: 180, height: 24)
                        }
                        Button { workspace.page = .screenshots } label: { Label(L("手机截图"), systemImage: "photo.on.rectangle") }
                            .help(L("手机截图"))
                        Button { workspace.page = .clipboard } label: { Label(L("手机剪贴板"), systemImage: "clipboard") }
                            .help(L("手机剪贴板"))
                        NativeMoreMenu {
                            let menu = NSMenu()
                            menu.addItem(HistoryMenus.action(L("共享给手机的文件")) { bridge.openShared() })
                            menu.addItem(HistoryMenus.action(L("在访达中打开下载文件夹")) { bridge.openDownloads() })
                            menu.addItem(HistoryMenus.transferItem())
                            menu.addItem(HistoryMenus.shareItem(source: app.fileOperationsSource))
                            menu.addItem(.separator())
                            menu.addItem(HistoryMenus.action(L("查看服务日志")) { bridge.openLog() })
                            return menu
                        }.frame(width: 28, height: 28)
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 780, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, language.locale)
        .onAppear { app.notifyPanelOpened() }
        .id(language.code)
    }
}

/// Left-click is a full work surface. Its bounded content area is filled by the
/// active browser/list; there is no reserved shortcut-only band above or below it.
public struct FileWeavePopoverView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var bridge: BridgeProcess
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject private var workspace: WorkspaceSession
    @ObservedObject private var files: SharedFilesSession
    @ObservedObject private var recent: RecentFilesSession
    @ObservedObject private var screenshots: ScreenshotsSession
    @ObservedObject private var visibility = FileVisibilitySettings.shared
    @ObservedObject private var transfers = TransferHistoryStore.shared
    private let openWindow: () -> Void
    private let panelSize: CGSize?
    public init(bridge: BridgeProcess, workspace: WorkspaceSession, panelSize: CGSize? = nil, openWindow: @escaping () -> Void) {
        self.bridge = bridge; self.workspace = workspace; self.openWindow = openWindow; self.panelSize = panelSize
        _files = ObservedObject(wrappedValue: workspace.files)
        _recent = ObservedObject(wrappedValue: workspace.recent)
        _screenshots = ObservedObject(wrappedValue: workspace.screenshots)
    }
    public var body: some View {
        VStack(spacing: 0) {
            if workspace.page == nil {
                // Keep initial focus out of the search field so arrows can
                // browse recent files as soon as the popover opens.
                Color.clear.frame(width: 1, height: 1).opacity(0)
                    .focusable().focusEffectDisabled().accessibilityHidden(true)
            }
            overview
            Divider()
            if let page = workspace.page, page != .files {
                HStack(spacing: 12) {
                    Button { workspace.showFiles() } label: { Label(L("返回文件"), systemImage: "chevron.left") }
                        .buttonStyle(.borderless).keyboardShortcut("[", modifiers: .command)
                        .fixedSize()
                    if workspace.page != .recordings {
                        Text((workspace.page ?? .files).title).font(.headline).lineLimit(1)
                    }
                    Spacer()
                    if workspace.page == .screenshots {
                        if screenshots.presentation == .grid { ScreenshotGridSizeControl(session: screenshots) }
                        Picker(L("媒体类型"), selection: $screenshots.collection) {
                            ForEach(ScreenshotCollection.allCases) { value in
                                Label(value.title, systemImage: value.icon).tag(value)
                            }
                        }
                        .pickerStyle(.menu).controlSize(.small)
                        Picker(L("显示方式"), selection: $screenshots.presentation) {
                            Label(L("宫格"), systemImage: "square.grid.2x2").tag(ScreenshotPresentation.grid)
                            Label(L("列表"), systemImage: "list.bullet").tag(ScreenshotPresentation.list)
                        }
                        .pickerStyle(.segmented).frame(width: 76).controlSize(.small)
                        Toggle(L("手机回收站"), isOn: $screenshots.showsTrash)
                            .toggleStyle(.checkbox).controlSize(.small)
                    }
                    if workspace.page == .recordings { RecorderCompactControls() }
                    if workspace.page != .recordings && (app.activeTaskTitle != nil || app.errorText != nil || app.infoText != nil || !transfers.recentIncoming.isEmpty) {
                        taskStatus.frame(maxWidth: 240, alignment: .trailing)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 48)
                .padding(.horizontal, 16)
                Divider()
            }
            WorkspaceContentView(bridge: bridge, workspace: workspace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if workspace.page == .screenshots || workspace.page == .clipboard || workspace.page == .device || workspace.page == nil {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: bridge.connectedPhoneID != nil ? "iphone.gen3.radiowaves.left.and.right" : "iphone.slash")
                    .foregroundStyle(bridge.connectedPhoneID != nil ? Color.accentColor : .secondary)
                Text(bridge.statusLine).lineLimit(1)
                if case .ready(let device) = app.link {
                    Text(device.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if workspace.page == nil { PhoneStorageFooter() }
                Button { workspace.page = .device } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless).help(L("设备与设置")).accessibilityLabel(L("设备与设置"))
            }
            .font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .frame(maxWidth: panelSize?.width ?? Metrics.panelWidth)
        .frame(height: panelSize?.height ?? panelContentHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, language.locale)
        .environment(\.fileWeaveOverviewVisible, true)
        .onReceive(NotificationCenter.default.publisher(for: .fileWeaveShowDevice)) { _ in workspace.page = .device }
        .onAppear { app.notifyPanelOpened() }
        .id(language.code)
    }

    /// NSPopover measures the List's intrinsic content size. A maximum alone
    /// permits a zero-height work area; reserve the bounded panel height explicitly.
    private var panelContentHeight: CGFloat {
        #if DEBUG
        if let value = Double(ProcessInfo.processInfo.environment["SNAPSHOT_HEIGHT"] ?? ""), value > 0 {
            return min(CGFloat(value), Metrics.panelHeight)
        }
        #endif
        return Metrics.panelHeight
    }

    private var overview: some View {
        ViewThatFits(in: .horizontal) {
            workspaceToolbar(compactSearch: false, includesActivity: true)
            VStack(alignment: .leading, spacing: 8) {
                workspaceToolbar(compactSearch: false, includesActivity: false)
                activityStrip
            }
            VStack(alignment: .leading, spacing: 8) {
                workspaceToolbar(compactSearch: true, includesActivity: false)
                activityStrip
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var workspaceSearch: Binding<String> {
        Binding(get: {
            switch workspace.page {
            case nil: recent.query
            case .files: workspace.files.search
            case .recordings: app.searchText
            case .screenshots: workspace.screenshots.query
            case .clipboard, .device: ""
            }
        }, set: { value in
            switch workspace.page {
            case nil: recent.query = value
            case .files: workspace.files.search = value
            case .recordings: app.searchText = value
            case .screenshots: workspace.screenshots.query = value
            case .clipboard, .device: break
            }
        })
    }

    private var searchPlaceholder: String {
        switch workspace.page {
        case nil: recent.usesStorageFallback ? L("搜索当前目录") : L("搜索最近文件")
        case .files: L("搜索当前目录")
        case .recordings: L("搜索号码、姓名或转录内容")
        case .screenshots: L("搜索手机截图")
        case .clipboard, .device: ""
        }
    }

    private func workspaceToolbar(compactSearch: Bool, includesActivity: Bool) -> some View {
        HStack(spacing: 8) {
            if workspace.page != .device && workspace.page != .clipboard {
                NativeSearchField(text: workspaceSearch, placeholder: searchPlaceholder, onCommit: {
                    if workspace.page == .recordings { app.commitSearch() }
                })
                .frame(minWidth: compactSearch ? 120 : 140, idealWidth: 200, maxWidth: .infinity)
                .frame(height: 24)
            } else { Spacer(minLength: 0) }
            if includesActivity {
                activityButton(title: L("内置存储"), count: nil, symbol: "internaldrive", detail: L("手机文件"), selected: workspace.page == .files && !files.selected) { selectTopPage(.files) }
                activityButton(title: L("截图"), count: screenshots.count, symbol: "photo.on.rectangle", detail: L("手机截图"), selected: workspace.page == .screenshots) { selectTopPage(.screenshots) }
                activityButton(title: L("录音"), count: app.link.isReady && app.lastScanAt != nil ? app.recordings.count : nil, symbol: "waveform",
                    detail: recordingOverviewDetail, selected: workspace.page == .recordings) { selectTopPage(.recordings) }
            }
            workspaceMenu
        }
        .controlSize(.regular)
    }

    private var workspaceMenu: some View {
        NativeMoreMenu {
            let menu = NSMenu()
            menu.addItem(HistoryMenus.action(L("在独立窗口中打开"), openWindow))
            if workspace.page == .files {
                let scope = NSMenuItem(title: L("文件范围"), action: nil, keyEquivalent: "")
                let scopes = NSMenu(); scopes.autoenablesItems = false
                for (title, selected) in [(L("全部文件"), false), (L("刚刚共享"), true)] {
                    scopes.addItem(HistoryMenus.action(title, checked: files.selected == selected) {
                        if selected { files.showLocation([], selected: true) } else { files.resumeBrowsing() }
                    })
                }
                scope.submenu = scopes; menu.addItem(scope)
                menu.addItem(HistoryMenus.action(L("显示隐藏文件"), checked: visibility.showsHiddenFiles) { visibility.showsHiddenFiles.toggle() })
            }
            menu.addItem(.separator())
            menu.addItem(HistoryMenus.action(L("设备与设置")) { workspace.page = .device })
            menu.addItem(HistoryMenus.action(L("手机截图")) { workspace.page = .screenshots })
            menu.addItem(HistoryMenus.action(L("手机剪贴板")) { workspace.page = .clipboard })
            menu.addItem(HistoryMenus.action(L("录音与转录")) { workspace.page = .recordings })
            menu.addItem(.separator())
            menu.addItem(HistoryMenus.transferItem())
            menu.addItem(HistoryMenus.shareItem(source: app.fileOperationsSource))
            menu.addItem(HistoryMenus.action(L("在访达中打开下载文件夹")) { bridge.openDownloads() })
            menu.addItem(HistoryMenus.action(L("共享给手机的文件")) { bridge.openShared() })
            menu.addItem(HistoryMenus.action(L("查看服务日志")) { bridge.openLog() })
            return menu
        }.frame(width: 28, height: 28)
    }

    private var recordingOverviewDetail: String {
        guard app.lastScanAt != nil else { return app.scanning || app.link.isReady ? L("正在读取录音…") : L("连接后读取录音") }
        let latest = app.recordings.first?.subject ?? L("没有录音")
        return app.link.isReady ? latest : L("上次记录：{0}", latest)
    }

    @ViewBuilder private var taskStatus: some View {
        if let title = app.activeTaskTitle {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text(title).lineLimit(1)
                if app.fileTransferTitle != nil {
                    Button { app.cancelFileTransfer() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).help(L("取消"))
                        .accessibilityLabel(L("取消"))
                }
            }
            .font(.caption).foregroundStyle(.secondary).help(title)
            .frame(maxWidth: 320, alignment: .trailing)
        } else if let error = app.errorText {
            Label(LocalizedText.refresh(error), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.red).lineLimit(1).help(error)
                .frame(maxWidth: 320, alignment: .trailing)
        } else if !transfers.recentIncoming.isEmpty {
            Button { transfers.revealRecentIncoming() } label: {
                Label(L("已收到 {0} 个文件", transfers.recentIncoming.count), systemImage: "arrow.down.circle")
            }.buttonStyle(.borderless).help(L("在访达中显示"))
        } else if let info = app.infoText {
            Text(info).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(info)
                .frame(maxWidth: 320, alignment: .trailing)
        }
    }

    private var activityStrip: some View {
        HStack(spacing: 12) {
            activityButton(title: L("内置存储"), count: nil, symbol: "internaldrive", detail: L("手机文件"), selected: workspace.page == .files && !files.selected) { selectTopPage(.files) }
            activityButton(title: L("截图"), count: screenshots.count, symbol: "photo.on.rectangle", detail: L("手机截图"), selected: workspace.page == .screenshots) { selectTopPage(.screenshots) }
            activityButton(title: L("录音"), count: app.link.isReady && app.lastScanAt != nil ? app.recordings.count : nil, symbol: "waveform",
                detail: recordingOverviewDetail, selected: workspace.page == .recordings) { selectTopPage(.recordings) }
            Spacer(minLength: 0)
        }
    }

    private func activityButton(title: String, count: Int?, symbol: String, detail: String, selected: Bool,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 15)).frame(width: 20, height: 20)
                Text(title)
                if let count { Text("\(count)").monospacedDigit().foregroundStyle(.secondary) }
            }
            .font(.system(size: 12, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .padding(.horizontal, 7)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear))
            .fixedSize().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(title) · \(detail)")
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The unselected state is an intentional destination, not a dead state:
    /// it is the overview with recent phone files and the phone clipboard.
    private func selectTopPage(_ page: WorkspacePage) {
        if page == .files && files.selected {
            files.resumeBrowsing()
            workspace.showFiles()
        } else if workspace.page == page { workspace.showOverview() }
        else { workspace.page = page }
    }

}

/// Both overview panes reserve exactly the same title band, independently of
/// loading/error content and the height proposed by the surrounding window.
private struct OverviewPaneHeader: View {
    let title: String
    var refreshing = false
    var refresh: (() -> Void)?

    var body: some View {
        HStack {
            Text(title).font(.headline).lineLimit(1)
            Spacer(minLength: 0)
            if let refresh {
                Button(action: refresh) { Label(L("立即刷新最近文件"), systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(L("立即刷新最近文件"))
                    .disabled(refreshing)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }
}

private struct WorkspaceContentView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var bridge: BridgeProcess
    @ObservedObject var workspace: WorkspaceSession
    @ObservedObject private var recent: RecentFilesSession

    init(bridge: BridgeProcess, workspace: WorkspaceSession) {
        self.bridge = bridge
        self.workspace = workspace
        _recent = ObservedObject(wrappedValue: workspace.recent)
    }
    var body: some View {
        Group {
            if app.isWaitingForPhone && (workspace.page == nil || workspace.page == .files || workspace.page == .screenshots) {
                ContentUnavailableView(L("等待手机连接"), systemImage: "iphone.slash",
                                       description: Text(L("打开手机上的 FileWeave。两端可连接同一局域网，也可用同一账号连接 Tailscale。")))
            } else {
                pageContent
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { PhoneFileActionBar() }
    }

    @ViewBuilder private var pageContent: some View {
        switch workspace.page {
        case nil:
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    OverviewPaneHeader(title: recent.usesStorageFallback ? L("手机文件") : L("最近文件"),
                                       refreshing: recent.loading, refresh: {
                                           workspace.refreshRecentFiles(deviceID: app.connectedPhoneID)
                                       })
                    Divider()
                    RecentFilesView(session: recent, openFolder: workspace.showLocation)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                Divider()
                VStack(spacing: 0) {
                    if recent.selection.count > 1 {
                        RecentBatchActions(session: recent)
                    } else if let item = recent.selected {
                        RecentFilePreviewView(item: item, source: recent.source) {
                            recent.selection = []
                        }
                    } else {
                        OverviewPaneHeader(title: L("手机剪贴板"))
                        Divider()
                        PhoneClipboardView(session: workspace.clipboard)
                    }
                }.frame(minWidth: 250, idealWidth: 320, maxWidth: 380,
                        maxHeight: .infinity, alignment: .top)
            }
        case .files: SharedFilesView(bridge: bridge, session: workspace.files)
        case .screenshots: ScreenshotsView(session: workspace.screenshots, files: workspace.files)
        case .clipboard: PhoneClipboardView(session: workspace.clipboard)
        case .recordings: RecorderMenuView()
        case .device: DeviceWorkspaceView(bridge: bridge, showsHistory: $workspace.showsHistory)
        }
    }
}

private struct DeviceWorkspaceView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var bridge: BridgeProcess
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject private var login = LoginItem.shared
    @ObservedObject private var visibility = FileVisibilitySettings.shared
    @Binding var showsHistory: Bool
    @State private var showsStorage = false
    private func sharingStatus(_ enabled: Bool?, on: String, off: String, unknown: String) -> String {
        switch enabled {
        case true?: on
        case false?: off
        case nil: unknown
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(bridge.statusLine, systemImage: bridge.connectedPhoneID == nil ? "iphone.slash" : "iphone")
                        .font(.title2.weight(.semibold))
                    if bridge.connectedPhoneID != nil {
                        if case .ready(let device) = app.link {
                            Text(device.name).font(.headline).textSelection(.enabled)
                        }
                        Text(sharingStatus(app.phoneFilesSharing,
                                           on: L("文件共享已开启"), off: L("文件共享已关闭"),
                                           unknown: L("暂未获得文件共享状态")))
                        Text(sharingStatus(app.phoneRecordingsSharing,
                                           on: L("录音共享已开启"), off: L("录音共享已关闭"),
                                           unknown: L("暂未获得录音共享状态")))
                        if app.phoneFilesSharing == false {
                            Text(L("在手机的“共享文件”中开启文件共享。")).foregroundStyle(.secondary)
                        } else if !app.link.isReady, let hint = app.linkHint {
                            Text(hint).foregroundStyle(.secondary)
                        }
                        Button(L("刷新共享状态")) { Task { await app.userRefresh() } }
                    } else {
                        Text(bridge.availability == .ready
                             ? L("在手机上打开 FileWeave。已配对的设备会通过局域网或同一账号的 Tailscale 自动重连。")
                             : (bridge.statusToolTip ?? L("FileWeave 正在恢复本机连接服务。")))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("配对与共享")).font(.headline)
                    Text(L("让两端连上同一局域网，或用同一账号连上 Tailscale。打开手机上的 FileWeave，核对两端的配对码，然后在 Mac 上批准。"))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(L("共享给手机的文件")) { bridge.openShared() }
                        Button(L("在访达中打开下载文件夹")) { bridge.openDownloads() }
                        Button(L("查看服务日志")) { bridge.openLog() }
                    }
                }
                Divider()
                DisclosureGroup(isExpanded: $showsStorage) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 16) {
                            PhoneStorageHeader(showsHistory: $showsHistory).frame(maxWidth: .infinity, alignment: .topLeading)
                            Group {
                                if showsHistory { PhoneStorageHistoryView().frame(minHeight: 300) }
                                else { PhoneStorageDayTrendView().frame(height: 300) }
                            }.frame(maxWidth: .infinity)
                        }
                        VStack(spacing: 16) {
                            PhoneStorageHeader(showsHistory: $showsHistory)
                            if showsHistory { PhoneStorageHistoryView().frame(minHeight: 320) }
                            else { PhoneStorageDayTrendView().frame(height: 330) }
                        }
                    }.padding(.top, 12)
                } label: { Label(L("手机存储与容量历史"), systemImage: "internaldrive").font(.headline) }
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    Text(L("设置")).font(.headline)
                    HStack {
                        Text(L("版本 {0}", FileWeaveBuild.current.version))
                        Text(FileWeaveBuild.current.build).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Spacer()
                        Button(L("复制构建信息")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(FileWeaveBuild.current.diagnosticSummary, forType: .string)
                        }
                    }
                    Picker(L("界面语言"), selection: $language.code) {
                        Text("English").tag("en")
                        Text("简体中文").tag("zh-Hans")
                    }.pickerStyle(.menu).frame(maxWidth: 300, alignment: .leading)
                    Toggle(L("显示隐藏文件"), isOn: $visibility.showsHiddenFiles)
                        .help(L("在手机文件中显示以点开头的项目。"))
                    FinderMountControls(mount: app.finderMount, connected: app.connectedPhoneID != nil)
                    Toggle(L("登录时启动"), isOn: Binding(get: { login.isEnabled }, set: { login.setEnabled($0) }))
                        .disabled(!login.isAvailable)
                    if let error = login.lastError { Label(LocalizedText.refresh(error), systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                    Toggle(L("自动本地转录"), isOn: $app.automaticLocalTranscription)
                    Text(L("录音列表首次同步后，每次发现 1–4 条新录音会自动排队。"))
                        .font(.callout).foregroundStyle(.secondary)
                    if let reason = app.asrUnavailableReason {
                        Label(reason, systemImage: "waveform.badge.exclamationmark").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(24).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        // Capacity is reference information, not a hidden secondary setting.
        // Keep it open and give the summary and trend equal horizontal weight.
        .onAppear { showsStorage = true; login.refresh() }
    }
}

private struct FinderMountControls: View {
    @ObservedObject var mount: FinderMount
    let connected: Bool

    var body: some View {
        Toggle(L("连接手机时自动挂载到访达"), isOn: Binding(get: { mount.isEnabled }, set: { mount.setEnabled($0) }))
        HStack {
            Button(L(mount.status == .unavailable ? "重试挂载手机到访达" : "在访达中显示手机")) { mount.reveal() }
                .disabled(!connected || !mount.isEnabled)
            switch mount.status {
            case .connecting:
                ProgressView().controlSize(.small)
                Text(L("正在挂载手机到访达…")).font(.callout).foregroundStyle(.secondary)
            case .unavailable:
                Label(L("手机未能挂载到访达"), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
        }
        .disabled(!mount.isEnabled)
    }
}
