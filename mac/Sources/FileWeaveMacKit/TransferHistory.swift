import AppKit
import Darwin
import Foundation
import SwiftUI

public struct TransferHistoryEntry: Codable, Identifiable, Equatable {
    public let id: String
    public let time: Double
    public let name: String
    public let path: String?
    public let status: String
    public let source: String

    public var date: Date { Date(timeIntervalSince1970: time) }
    public var succeeded: Bool { status == "completed" }
    public var displayTime: String {
        if Calendar.autoupdatingCurrent.isDateInToday(date) {
            return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
        }
        return DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
    }
    public var title: String {
        succeeded ? L("{0} · {1} · 已完成", name, displayTime) : L("{0} · {1} · 失败", name, displayTime)
    }
    public var metadata: String { "\(displayTime) · \(succeeded ? L("已完成") : L("失败"))" }
    public var symbol: String { succeeded ? "arrow.down.circle" : "exclamationmark.circle" }
}

/// A metadata-only transfer log shared with bridge.py. Files remain in Downloads;
/// clearing this log never removes or modifies a transferred file.
@MainActor
public final class TransferHistoryStore: ObservableObject {
    public static let shared = TransferHistoryStore()
    static let file = MacPaths.state.appendingPathComponent("transfer-history.jsonl")

    @Published public private(set) var entries: [TransferHistoryEntry] = []
    @Published public private(set) var recentIncoming: [TransferHistoryEntry] = []
    private var signature = ""
    private var announced = Set<String>()

    private init() { reload() }

    public func reload(announceIncoming: Bool = false) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: Self.file.path)
        let nextSignature = "\(attributes?[.size] ?? 0):\(attributes?[.modificationDate] ?? Date.distantPast)"
        if nextSignature != signature {
            signature = nextSignature
            let decoder = JSONDecoder()
            if let data = try? Data(contentsOf: Self.file), let text = String(data: data, encoding: .utf8) {
                entries = text.split(separator: "\n").suffix(100).compactMap { try? decoder.decode(TransferHistoryEntry.self, from: Data($0.utf8)) }.reversed()
                announced.formIntersection(entries.map(\.id))
            } else {
                entries = []; announced = []
            }
        }
        guard announceIncoming else { return }
        let now = Date().timeIntervalSince1970
        let delivered = entries.filter { $0.source == "phone" && $0.succeeded && !announced.contains($0.id) &&
            (0..<30).contains(now - $0.time) }
        guard !delivered.isEmpty else { return }
        announced.formUnion(delivered.map(\.id))
        recentIncoming = Array((delivered + recentIncoming).filter { now - $0.time < 30 }.prefix(100))
    }

    public func clear() {
        try? FileManager.default.removeItem(at: Self.file)
        signature = ""
        entries = []
        recentIncoming = []
        announced = []
    }

    public func reveal(_ entry: TransferHistoryEntry) {
        guard let path = entry.path, FileManager.default.fileExists(atPath: path) else {
            NSWorkspace.shared.open(MacPaths.downloads); return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    public func revealRecentIncoming() {
        let urls = recentIncoming.compactMap { entry -> URL? in
            guard let path = entry.path, FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        recentIncoming = []
        if urls.isEmpty { NSWorkspace.shared.open(MacPaths.downloads) }
        else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    static func record(name: String, path: String?, succeeded: Bool, source: String = "mac") {
        let entry = TransferHistoryEntry(id: UUID().uuidString, time: Date().timeIntervalSince1970,
            name: name, path: path, status: succeeded ? "completed" : "failed", source: source)
        guard let encoded = try? JSONEncoder().encode(entry) else { return }
        try? FileManager.default.createDirectory(at: MacPaths.state, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        flock(descriptor, LOCK_EX)
        defer { flock(descriptor, LOCK_UN) }
        var line = encoded + Data([0x0A])
        line.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count <= 0 { break }
                offset += count
            }
        }
        DispatchQueue.main.async { TransferHistoryStore.shared.reload() }
    }
}

@MainActor
struct TransferHistoryMenu: View {
    @ObservedObject private var history = TransferHistoryStore.shared

    var body: some View {
        Menu {
            if history.entries.isEmpty {
                Text(L("暂无传送记录"))
            } else {
                ForEach(history.entries.prefix(12)) { entry in
                    Button { history.reveal(entry) } label: {
                        Label(entry.title, systemImage: entry.symbol)
                    }
                    .help(entry.path ?? entry.name)
                }
                Divider()
                Button(L("清除传送历史"), role: .destructive) { history.clear() }
            }
        } label: {
            Label(L("传送历史"), systemImage: "clock.arrow.circlepath")
        }
        .onAppear { history.reload() }
    }
}
