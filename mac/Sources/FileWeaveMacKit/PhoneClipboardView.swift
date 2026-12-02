import SwiftUI
import AppKit

struct ReceivedPhoneClipboard: Decodable, Equatable, Identifiable {
    let id: String
    let time: Double
    let text: String
    let name: String?
}
@MainActor
final class PhoneClipboardSession: ObservableObject {
    @Published private(set) var received: [ReceivedPhoneClipboard] = []
    @Published private(set) var error: String?
    func clear() { received = []; error = nil }
    func refresh() async {
        #if DEBUG
        if DebugPreview.isEnabled {
            let value = DebugPreview.mode == "clipboard-long" ? ReceivedPhoneClipboard(
                id: "layout-preview", time: 1_793_580_000,
                text: Array(repeating: "Clipboard layout preview · 剪贴板排版预览\nA long paragraph copied on the phone stays readable and selectable on this Mac.\nhttps://example.com/" + String(repeating: "long-path-", count: 12), count: 8).joined(separator: "\n\n"),
                name: nil) : nil
            let values = value.map { [$0] } ?? []
            if received != values { received = values }
            error = nil
            return
        }
        #endif
        do {
            let data = try await request(method: "GET")
            struct Response: Decodable {
                let clipboard: ReceivedPhoneClipboard?
                let clipboards: [ReceivedPhoneClipboard]?
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            let result = decoded.clipboards ?? decoded.clipboard.map { [$0] } ?? []
            try Task.checkCancellation()
            if received != result { received = result }
            error = nil
        } catch { if !Task.isCancelled { self.error = L("等待接收手机剪贴板") } }
    }

    func rename(id: String, name: String) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["id": id, "name": name])
            _ = try await request(method: "PATCH", body: body)
            if let index = received.firstIndex(where: { $0.id == id }) {
                let item = received[index]
                let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                received[index] = ReceivedPhoneClipboard(id: item.id, time: item.time, text: item.text,
                                                          name: value.isEmpty ? nil : value)
            }
            error = nil
        } catch { if !Task.isCancelled { self.error = L("无法改名剪贴板记录") } }
    }

    func delete(id: String? = nil) async {
        do {
            _ = try await request(method: "DELETE", query: id.map { ["id": $0] } ?? [:])
            if let id { received.removeAll { $0.id == id } }
            else { received = [] }
            error = nil
        } catch { if !Task.isCancelled { self.error = L("无法删除剪贴板记录") } }
    }

    private func request(method: String, query: [String: String] = [:], body: Data? = nil) async throws -> Data {
        let pairing = try JSONSerialization.jsonObject(with: Data(contentsOf: MacPaths.state.appendingPathComponent("pairing.json"))) as? [String: Any]
        let credentials = try JSONSerialization.jsonObject(with: Data(contentsOf: MacPaths.state.appendingPathComponent("credentials.json"))) as? [String: Any]
        guard let port = pairing?["port"] as? Int, let pin = pairing?["pin"] as? String,
              let token = credentials?["token"] as? String,
              let url = FileWeaveFolderSource.endpointURL(host: "127.0.0.1", port: port,
                                                          path: "/v1/received-clipboard", query: query) else {
            throw SourceError.server(L("等待接收手机剪贴板"))
        }
        let session = URLSession(configuration: .ephemeral, delegate: PinningDelegate(fp: pin), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url); request.timeoutInterval = 3; request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
            throw SourceError.server(L("等待接收手机剪贴板"))
        }
        return data
    }
}
struct PhoneClipboardView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var session: PhoneClipboardSession
    @State private var unlocked = true
    @State private var copiedID: String?
    @State private var showsDetails = false
    @State private var renameTarget: ReceivedPhoneClipboard?
    @State private var renameText = ""
    var body: some View {
        VStack(spacing: 0) {
            if !session.received.isEmpty {
                List(session.received) { value in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(Date(timeIntervalSince1970: value.time), style: .time)
                            Spacer()
                            Menu {
                                Button(L("复制文本")) { copy(value) }
                                Button(L("改名…")) { beginRename(value) }
                                Button(L("分享…")) { share(value) }
                                Divider()
                                Button(L("删除"), role: .destructive) { Task { await session.delete(id: value.id) } }
                            } label: { Image(systemName: "ellipsis") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .help(L("更多")).accessibilityLabel(L("更多操作：{0}", value.name ?? value.text))
                        }.font(.caption).foregroundStyle(.secondary)
                        if let name = value.name, !name.isEmpty {
                            Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                        }
                        Text(verbatim: value.text).lineLimit(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if copiedID == value.id {
                            Text(L("已复制")).font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 6)
                }.listStyle(.plain)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "clipboard").font(.system(size: 32)).foregroundStyle(.secondary)
                    Text(L("等待接收手机剪贴板")).font(.headline)
                    Text(L("在手机复制文本后，回到 FileWeave，或点击通知中的“发送剪贴板”。"))
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 420).padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(L("仅在本次 Mac 会话中保留最近收到的手机文本，不写入磁盘。"))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if !session.received.isEmpty {
                        Button(L("清空"), role: .destructive) { Task { await session.delete() } }
                            .buttonStyle(.borderless)
                    }
                }
                DisclosureGroup(L("剪贴板共享说明"), isExpanded: $showsDetails) {
                    Text(L("Android 限制后台读取剪贴板。回到手机 FileWeave，或点击通知中的“发送剪贴板”。密码等标记为敏感的内容不会自动发送。"))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }
            }.font(.caption).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: [unlocked, app.isWaitingForPhone]) {
            guard unlocked else { session.clear(); return }
            // Refresh memory-only history once on opening; only poll while a phone is connected.
            if app.isWaitingForPhone { await session.refresh(); return }
            while !Task.isCancelled {
                await session.refresh()
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
        .onChange(of: session.received.first?.id) { _, _ in copiedID = nil }
        .safeAreaInset(edge: .bottom) {
            if let target = renameTarget {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("改名剪贴板记录")).font(.headline)
                    TextField(L("名称"), text: $renameText).textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button(L("取消")) { renameTarget = nil }
                        Button(L("保存")) {
                            let name = renameText; renameTarget = nil
                            Task { await session.rename(id: target.id, name: name) }
                        }
                    }
                }.padding(12).background(.regularMaterial)
            }
        }
        .onDisappear { session.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in unlocked = false; session.clear() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in unlocked = true }
    }

    private func copy(_ value: ReceivedPhoneClipboard) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value.text, forType: .string)
        copiedID = value.id
    }

    private func beginRename(_ value: ReceivedPhoneClipboard) {
        renameText = value.name ?? ""
        renameTarget = value
    }

    private func share(_ value: ReceivedPhoneClipboard) {
        guard let view = (NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }))?.contentView else {
            PhoneFileActions.shared.message = L("请打开 FileWeave 面板后重试。")
            return
        }
        NSSharingServicePicker(items: [value.text]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}
