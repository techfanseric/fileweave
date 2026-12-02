import AppKit

public enum BridgeAvailability: Equatable {
    case starting
    case ready
    case recovering
    case discoveryFailed
}

/// Installed programs and their CLI use the same bundle resources and user state.
enum MacPaths {
    static let base = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static let bundleResources: URL? = {
        if let resourceURL = Bundle.main.resourceURL, hasRuntime(at: resourceURL) {
            return resourceURL
        }
        guard let executable = Bundle.main.executableURL else { return nil }
        let candidate = executable.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        return hasRuntime(at: candidate) ? candidate : nil
    }()

    private static func hasRuntime(at resourceURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: resourceURL.appendingPathComponent("BridgeRuntime/bridge.py").path)
    }

    static var runtime: URL {
        bundleResources?.appendingPathComponent("BridgeRuntime", isDirectory: true) ?? base
    }

    static var pythonExecutables: [String] {
        let bundled = runtime.appendingPathComponent("python/bin/python3").path
        if bundleResources != nil { return [bundled] }
        return ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
    }

    static let legacyState = base.appendingPathComponent(".state", isDirectory: true)
    static let state: URL = {
        guard bundleResources != nil else { return legacyState }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("FileWeave/Bridge", isDirectory: true)
    }()

    static func migrateBridgeState(from legacy: URL, to destination: URL) throws {
        let manager = FileManager.default
        guard legacy != destination,
              manager.fileExists(atPath: legacy.path),
              !manager.fileExists(atPath: destination.path) else { return }

        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".bridge-migration-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temporary) }
        let items = try manager.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)
        let transient: Set<String> = [
            ".DS_Store", "active-peers.json", "highlight.json", "highlight-ack.json",
            "pairing-requests.json", "pairing-decisions", "pairing.json"
        ]
        for item in items where !transient.contains(item.lastPathComponent) {
            try manager.copyItem(at: item, to: temporary.appendingPathComponent(item.lastPathComponent))
        }
        do {
            try manager.moveItem(at: temporary, to: destination)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // Another bundle process completed the atomic migration first.
        }
    }

    static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    static var pairedDevices: URL { state.appendingPathComponent("paired-devices.json") }
}

/// Supervises the TLS listener and publishes Bonjour. The helper signals changes over a pipe,
/// so there is no file polling while waiting for a phone.
@MainActor
public final class BridgeProcess: NSObject, ObservableObject, NetServiceDelegate {
    @Published public private(set) var highlightID = ""
    public private(set) var highlightDevice: String?
    @Published public private(set) var statusLine = L("FileWeave · 正在自动连接手机")
    @Published public private(set) var statusToolTip: String?
    @Published public private(set) var availability: BridgeAvailability = .starting
    @Published public private(set) var showingApproval = false
    @Published public private(set) var connectedPhoneID: String?

    // Android's connected loop contacts this server every five seconds. Allow missed ticks
    // without keeping Mac-side polling alive after the phone has stopped or left the network.
    private let phoneTimeout: TimeInterval

    private let state: URL
    private let downloads: URL
    private let port: UInt16
    private let legacyState: URL?
    private var languageObserver: NSObjectProtocol?
    private var process: Process?
    private var events: FileHandle?
    private var discovery: NetService?
    private var shownRequests = Set<String>()
    private var shuttingDown = false
    private var restartDelay: TimeInterval = 1
    private var startedAt = Date.distantPast
    private var restartTask: Task<Void, Never>?
    private var publicationTask: Task<Void, Never>?
    private var phoneExpiry: Task<Void, Never>?
    private var acknowledgedHighlightID: String?

    public override convenience init() {
        self.init(state: MacPaths.state, downloads: MacPaths.downloads, port: 8787,
                  legacyState: MacPaths.bundleResources == nil ? nil : MacPaths.legacyState)
    }

    init(state: URL, downloads: URL, port: UInt16, phoneTimeout: TimeInterval = 20, legacyState: URL? = nil) {
        self.state = state
        self.downloads = downloads
        self.port = port
        self.legacyState = legacyState
        self.phoneTimeout = phoneTimeout
        super.init()
        if DebugPreview.isEnabled {
            statusLine = L("FileWeave · 自动连接已就绪")
            statusToolTip = L("打开手机上的 FileWeave。两端可连接同一局域网，也可用同一账号连接 Tailscale。")
            availability = .ready
        }
        languageObserver = NotificationCenter.default.addObserver(forName: .fileWeaveLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusLine = LocalizedText.refresh(self.statusLine)
                self.statusToolTip = self.statusToolTip.map(LocalizedText.refresh)
            }
        }
    }

    public func start() {
        guard !shuttingDown, process == nil, restartTask == nil else { return }
        startServer()
    }

    public func shutdown() {
        shuttingDown = true
        restartTask?.cancel()
        let child = process
        resetServerState()
        if child?.isRunning == true { child?.terminate(); child?.waitUntilExit() }
    }

    private func startServer() {
        do {
            if let legacyState { try MacPaths.migrateBridgeState(from: legacyState, to: state) }
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard let executable = MacPaths.pythonExecutables.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: executable)
            child.arguments = ["-B", "-E", MacPaths.runtime.appendingPathComponent("bridge.py").path,
                               "--state", state.path, "--downloads", downloads.path,
                               "--port", String(port), "--notify-parent"]
            let logURL = state.appendingPathComponent("server.log")
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            let log = try FileHandle(forWritingTo: logURL)
            try log.seekToEnd()
            child.standardError = log
            child.standardInput = Pipe()
            let pipe = Pipe()
            child.standardOutput = pipe
            let reader = pipe.fileHandleForReading
            reader.readabilityHandler = { [weak self, weak child] handle in
                let message = handle.availableData
                if message.isEmpty { handle.readabilityHandler = nil; return }
                DispatchQueue.main.async {
                    guard let self, let child, self.process === child else { return }
                    self.handleEvents(message)
                }
            }
            child.terminationHandler = { [weak self] child in
                DispatchQueue.main.async {
                    guard let self, self.process === child else { return }
                    if Date().timeIntervalSince(self.startedAt) >= 30 { self.restartDelay = 1 }
                    self.resetServerState()
                    self.scheduleRestart()
                }
            }
            startedAt = Date()
            do { try child.run() } catch {
                reader.readabilityHandler = nil
                throw error
            }
            process = child
            events = reader
        } catch {
            scheduleRestart()
        }
    }

    private func resetServerState() {
        events?.readabilityHandler = nil
        events = nil
        process = nil
        publicationTask?.cancel(); publicationTask = nil
        discovery?.stop(); discovery = nil
        shownRequests.removeAll()
        phoneExpiry?.cancel(); phoneExpiry = nil
        if connectedPhoneID != nil { connectedPhoneID = nil }
    }

    private func scheduleRestart() {
        guard !shuttingDown else { return }
        statusLine = L("FileWeave · 连接恢复中")
        statusToolTip = nil
        availability = .recovering
        discoveryLog("Bridge stopped; automatic restart scheduled")
        let delay = restartDelay
        restartDelay = min(delay * 2, 30)
        restartTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            restartTask = nil
            startServer()
        }
    }

    private func handleEvents(_ message: Data) {
        // The helper writes atomic one-byte events after publishing the corresponding state.
        if port != 0, message.contains(UInt8(ascii: "r")) { publishBonjour() }
        if message.contains(UInt8(ascii: "a")) { readPhoneActivity() }
        if message.contains(UInt8(ascii: "t")) { TransferHistoryStore.shared.reload(announceIncoming: true) }
        if message.contains(UInt8(ascii: "h")) { readHighlight() }
        if message.contains(UInt8(ascii: "p")) { readPairingRequests() }
    }

    private struct PhoneActivity: Decodable {
        let device: String
        let seen: TimeInterval
    }

    private func readPhoneActivity() {
        let data = try? Data(contentsOf: state.appendingPathComponent("active-peers.json"))
        let peers = data.flatMap { try? JSONDecoder().decode([PhoneActivity].self, from: $0) } ?? []
        let now = Date().timeIntervalSince1970
        let active = peers.filter {
            $0.seen >= startedAt.timeIntervalSince1970 && (0..<phoneTimeout).contains(now - $0.seen)
        }
        let phone = active.first { $0.device == connectedPhoneID } ?? active.max { $0.seen < $1.seen }
        if connectedPhoneID != phone?.device {
            connectedPhoneID = phone?.device
            if availability == .ready { showReadyStatus() }
        }
        phoneExpiry?.cancel()
        guard let phone else { phoneExpiry = nil; return }
        let remaining = phoneTimeout - (now - phone.seen)
        phoneExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            self?.readPhoneActivity()
        }
    }

    private func publishBonjour() {
        guard discovery == nil, process?.isRunning == true,
              let data = try? Data(contentsOf: state.appendingPathComponent("pairing.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = info["port"] as? Int32, let pin = info["pin"] as? String else { return }
        availability = .starting
        let service = NetService(domain: "local.", type: "_fileweave._tcp.",
                                 name: Host.current().localizedName ?? "FileWeave Mac", port: port)
        service.setTXTRecord(NetService.data(fromTXTRecord: ["v": Data("1".utf8), "pin": Data(pin.utf8)]))
        service.delegate = self
        discovery = service
        discoveryLog("Starting Bonjour publication")
        service.publish()
    }

    private func readHighlight() {
        guard let data = try? Data(contentsOf: state.appendingPathComponent("highlight.json")),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = event["id"] as? String, id != highlightID,
              let time = event["time"] as? Double, Date().timeIntervalSince1970 - time < 120 else { return }
        highlightDevice = event["device"] as? String
        highlightID = id
    }

    func acknowledgeHighlight(id: String, device: String) {
        guard id == highlightID, device == highlightDevice, acknowledgedHighlightID != id else { return }
        let destination = state.appendingPathComponent("highlight-ack.json")
        do {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": id, "device": device, "time": Date().timeIntervalSince1970
            ])
            try data.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            acknowledgedHighlightID = id
        } catch {
            discoveryLog("Could not acknowledge displayed phone selection")
        }
    }

    private func readPairingRequests() {
        guard !showingApproval,
              let data = try? Data(contentsOf: state.appendingPathComponent("pairing-requests.json")),
              let requests = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { return }
        shownRequests.formIntersection(Set(requests.compactMap { $0["id"] }))
        guard let request = requests.first(where: { !shownRequests.contains($0["id"] ?? "") }),
              let id = request["id"], id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              let code = request["code"], let name = request["name"], let address = request["address"] else { return }
        shownRequests.insert(id)
        let dialog = NSAlert()
        dialog.messageText = L("允许 {0} 与 FileWeave 配对？", name)
        dialog.informativeText = L("手机地址：{0}\n配对码：{1}\n\n请核对手机上显示的配对码完全一致，再点击允许。批准后此手机可访问共享文件夹并主动操作剪贴板，之后会自动连接。请求 2 分钟后过期。", address, code)
        dialog.addButton(withTitle: L("配对码一致，允许"))
        dialog.addButton(withTitle: L("拒绝"))
        NSApp.activate(ignoringOtherApps: true)
        showingApproval = true
        let approved = dialog.runModal() == .alertFirstButtonReturn
        showingApproval = false
        let destination = state.appendingPathComponent("pairing-decisions/\(id).json")
        do {
            let value = try JSONSerialization.data(withJSONObject: ["approved": approved])
            try value.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch { alert(L("无法保存连接批准"), L("连接会自动重试，请稍候。")) }
        // A second request can arrive while the first approval dialog is open.
        readPairingRequests()
    }

    // NetServiceDelegate 的方法在协议里是 nonisolated 的；publish() 是从主线程
    // 起的，回调也就落在主线程，assumeIsolated 进来改状态最省事。
    public nonisolated func netServiceDidPublish(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard sender === self.discovery else { return }
            self.availability = .ready
            self.showReadyStatus()
            self.discoveryLog("Bonjour published")
        }
    }

    public nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            guard sender === self.discovery else { return }
            self.statusLine = L("FileWeave · 局域网发现暂不可用")
            self.statusToolTip = L("请检查 Mac 的局域网访问权限。两端也可用同一账号通过 Tailscale 连接。")
            self.availability = .discoveryFailed
            self.discovery?.stop(); self.discovery = nil
            self.publicationTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.publishBonjour()
            }
            self.discoveryLog("Bonjour publish failed: \(errorDict)")
        }
    }

    private func showReadyStatus() {
        statusLine = connectedPhoneID == nil ? L("FileWeave · 待机，等待手机连接") : L("FileWeave · 手机已连接")
        statusToolTip = L("打开手机上的 FileWeave。两端可连接同一局域网，也可用同一账号连接 Tailscale。")
    }

    private func discoveryLog(_ message: String) {
        let path = state.appendingPathComponent("discovery.log")
        if !FileManager.default.fileExists(atPath: path.path) {
            FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let file = try? FileHandle(forWritingTo: path) {
            file.seekToEndOfFile(); file.write(Data((message + "\n").utf8)); try? file.close()
        }
    }

    // MARK: 面板/菜单共用入口

    public func openShared() { openFolder("shared") }
    public func openDownloads() {
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        NSWorkspace.shared.open(downloads)
    }
    private func openFolder(_ name: String) {
        let folder = state.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
    public func openLog() { NSWorkspace.shared.open(state.appendingPathComponent("server.log")) }

    private func alert(_ title: String, _ text: String) {
        let dialog = NSAlert(); dialog.messageText = title; dialog.informativeText = text; dialog.addButton(withTitle: L("好")); dialog.runModal()
    }
}
