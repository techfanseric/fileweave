import AppKit
import Foundation

public struct PhoneShareEntry: Decodable, Equatable, Identifiable {
    public let id: String
    public let names: [String]
    public let startedAt: Double
    public let stoppedAt: Double?
    public let url: String?
    public var active: Bool { stoppedAt == nil }
    public var name: String { names.joined(separator: ", ") }
    public var date: Date { Date(timeIntervalSince1970: (stoppedAt ?? startedAt) / 1000) }
    public var timeText: String { DateFormatter.localizedString(from: date, dateStyle: Calendar.current.isDateInToday(date) ? .none : .short, timeStyle: .short) }
}
struct PhoneShareSnapshot: Decodable { let entries: [PhoneShareEntry] }

@MainActor private enum ShareHistoryCache {
    static var devices: [String: [PhoneShareEntry]] = [:]
}

@MainActor final class ShareHistoryNativeMenu: NSMenu, NSMenuDelegate {
    private let source: FileWeaveFolderSource?
    private var entries: [PhoneShareEntry] = []
    private var verified = false
    private var message: String?
    private var task: Task<Void, Never>?
    init(source: FileWeaveFolderSource?) {
        self.source = source
        super.init(title: L("分享历史"))
        autoenablesItems = false; delegate = self
        entries = source.flatMap { ShareHistoryCache.devices[$0.storageIdentity] } ?? []
        rebuild()
    }
    required init(coder: NSCoder) { fatalError() }
    func menuWillOpen(_ menu: NSMenu) {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
    func menuDidClose(_ menu: NSMenu) { task?.cancel(); task = nil }
    private func refresh(action: String? = nil, id: String? = nil) async {
        guard let source else { message = L("连接手机后查看分享历史"); rebuild(); return }
        do {
            let response = try await source.shareHistory(action: action, id: id)
            entries = response.entries
            ShareHistoryCache.devices[source.storageIdentity] = entries
            verified = true; message = nil
        } catch {
            verified = false
            message = L("无法读取分享状态，请检查手机连接或更新手机端。")
        }
        rebuild()
    }
    private func operate(_ action: String, id: String? = nil) {
        // Separate from the polling task, because selecting an action closes the menu.
        Task { await refresh(action: action, id: id) }
    }
    private func rebuild() {
        removeAllItems()
        if let message { addItem(NSMenuItem(title: message, action: nil, keyEquivalent: "")) }
        else if !verified { addItem(NSMenuItem(title: L("正在读取分享历史…"), action: nil, keyEquivalent: "")) }
        let active = entries.filter(\.active), stopped = entries.filter { !$0.active }
        if !active.isEmpty {
            addItem(HistoryMenus.action(L("全部停止分享"), enabled: verified) { [weak self] in self?.operate("stop_all") })
            addItem(.separator())
            addItem(NSMenuItem.sectionHeader(title: L("正在分享")))
            for entry in active {
                let detail = "\(entry.timeText) · \(verified ? L("正在分享") : L("状态待确认"))"
                let copy: (() -> Void)? = verified && entry.url != nil ? {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entry.url!, forType: .string)
                } : nil
                let row = HistoryMenus.row(name: entry.name, detail: detail, symbol: "link", action: copy)
                row.toolTip = L("点击复制分享链接")
                addItem(row)
                let shortName = entry.name.count > 44 ? String(entry.name.prefix(24)) + "…" + String(entry.name.suffix(18)) : entry.name
                let stop = HistoryMenus.action(L("停止分享：{0}", shortName), enabled: verified) { [weak self] in self?.operate("stop", id: entry.id) }
                stop.toolTip = entry.name
                addItem(stop)
            }
        }
        if !stopped.isEmpty {
            addItem(NSMenuItem.sectionHeader(title: L("已停止")))
            for entry in stopped {
                addItem(HistoryMenus.row(name: entry.name, detail: "\(entry.timeText) · \(L("已停止"))", symbol: "link"))
            }
            addItem(.separator())
            addItem(HistoryMenus.action(L("清空已停止的分享记录"), enabled: verified) { [weak self] in self?.operate("clear") })
        }
        if verified && entries.isEmpty { addItem(NSMenuItem(title: L("暂无分享记录"), action: nil, keyEquivalent: "")) }
    }
}
