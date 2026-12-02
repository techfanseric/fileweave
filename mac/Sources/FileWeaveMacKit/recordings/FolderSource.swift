import Foundation
import CryptoKit
import Network

// MARK: - 数据源契约

/// 一次实扫的结果：在位录音 + 回收站里的录音。
///
/// /v1/tree 一次返回全部，所以不存在「这一轮只扫到一半」的中间态：
/// 扫描失败就整体抛错，调用方沿用上一轮；分开返回只是因为界面要把
/// 在位列表和回收站分开渲染。
public struct SourceSnapshot {
    public var live: [Recording]
    public var trash: [Recording]
    public var recordingsEnabled: Bool = true

    public init(live: [Recording], trash: [Recording]) {
        self.live = live
        self.trash = trash
    }
}

/// 通往手机的通道。上层（列表、回收站、下载、转录）不关心底下走的是
/// 配对发现 + 证书固定的 HTTPS，将来加别的实现时语义必须完全一致。
public protocol RecordingSource {
    /// 菜单栏上显示的名字
    var displayName: String { get }
    /// 走的是哪条通道、连的哪里，用于诊断
    var detail: String { get }
    /// 这条通道背后那台手机的稳定身份 = 配对记录里的设备名。
    ///
    /// 配对是用户亲手批准过的，记录里必有名字，所以不是 Optional。
    var identity: String { get }
    var storageIdentity: String { get }
    func storageCapacity() throws -> PhoneStorageCapacity?

    /// 最轻量的连通性探测（GET /v1/status），重连判定用
    func uploadTranscript(path: String, text: String) throws
    func uploadTranscript(path: String, text: String, audioSHA256: String?) throws
    func probe() -> Bool
    func scan() throws -> SourceSnapshot
    /// 移入回收站，返回它在回收站里的新路径
    func trash(_ rec: Recording) throws -> String
    /// 从回收站还原回原位
    func restore(_ rec: Recording) throws
    /// 把当前所在位置的文件拉到本机
    func download(_ rec: Recording, to: URL) throws -> URL
}

public extension RecordingSource {
    func uploadTranscript(path: String, text: String, audioSHA256: String?) throws {
        try uploadTranscript(path: path, text: text)
    }
    var storageIdentity: String { identity }
    func storageCapacity() throws -> PhoneStorageCapacity? { nil }
    func uploadTranscript(path: String, text: String) throws {
        throw SourceError.server(L("设备不支持转录同步"))
    }
}

public enum SourceError: LocalizedError {
    case noSource
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .noSource: return L("没有可用的配对设备")
        case .server(let m): return m
        }
    }
}

// MARK: - 已配对设备记录

/// 一条配对记录，来自 bridge 的 `.state/paired-devices.json`。
/// `folderFp` 是那台手机文件夹共享服务自签证书的 sha256 指纹（hex），
/// 手机端没开过文件夹共享时没有这个字段。
public struct PairedDeviceRecord: Equatable {
    public let id: String
    public let name: String
    public let token: String
    public let folderFp: String?
}

/// 读 `paired-devices.json` 的小读取器：一次读全量 JSON、
/// 按文件（大小 + 修改时间）变化才重读、读失败沿用上一次的结果。
///
/// bridge.py 会原子替换这个文件，所以按 inode 级属性判变化即可，
/// 不需要 FSEvent 之类的 watcher —— 每轮重连前多一次 stat 而已。
public final class PairedDeviceStore: @unchecked Sendable {

    public static let shared = PairedDeviceStore(url: MacPaths.pairedDevices)

    private let url: URL
    private let lock = NSLock()
    private var cached: [PairedDeviceRecord] = []
    private var stamp: (size: Int, mtime: TimeInterval)?

    public init(url: URL) {
        self.url = url
    }

    /// 当前全部配对记录。文件缺失 / 解析失败时返回缓存（首次为空数组）。
    public func devices() -> [PairedDeviceRecord] {
        lock.lock()
        defer { lock.unlock() }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        if let s = stamp, s.size == size, s.mtime == mtime {
            return cached
        }
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // 文件还没生成（一台都没配对过）或正在被原子替换：
            // 不算错误，沿用缓存，下次变了自然会重读。
            stamp = (size, mtime)
            return cached
        }
        var out: [PairedDeviceRecord] = []
        for (id, value) in obj {
            guard let dict = value as? [String: Any],
                  let name = dict["name"] as? String,
                  let token = dict["token"] as? String else { continue }
            out.append(PairedDeviceRecord(
                id: id, name: name, token: token,
                folderFp: (dict["folderFp"] as? String)?.lowercased()))
        }
        cached = out
        stamp = (size, mtime)
        return out
    }

    /// 解析一份 paired-devices JSON（纯函数，测试用）
    public static func parse(_ data: Data) -> [PairedDeviceRecord] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var out: [PairedDeviceRecord] = []
        for (id, value) in obj {
            guard let dict = value as? [String: Any],
                  let name = dict["name"] as? String,
                  let token = dict["token"] as? String else { continue }
            out.append(PairedDeviceRecord(
                id: id, name: name, token: token,
                folderFp: (dict["folderFp"] as? String)?.lowercased()))
        }
        return out
    }
}

// MARK: - Bonjour 发现

/// 浏览 `_fileweave-folder._tcp.`，拿 TXT 里的 `v=1`、`fp=<hex>`。
///
/// 一次性同步搜索：开一条自己的线程跑 runloop，到点收工。
/// 调用方（AppState）本来就在把它扔进后台 Task，这里不必再做异步包装。
public enum FolderDiscovery {

    public struct Candidate: Equatable {
        public let name: String
        public let host: String
        public let port: Int
        /// 证书指纹，hex（小写）
        public let fp: String
    }

    public static let serviceType = "_fileweave-folder._tcp."

    /// TXT 记录 → 字典。抽成纯函数是为了单测。
    public static func parseTXT(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in NetService.dictionary(fromTXTRecord: data) {
            out[key] = String(data: value, encoding: .utf8) ?? ""
        }
        return out
    }

    /// 搜一轮局域网。返回的每个候选都带 TXT 且 v=1、fp 非空 ——
    /// 别的服务就算在广播也不关我们的事，一律不进结果。
    public static func browse(timeout: TimeInterval = 2.0) -> [Candidate] {
        final class Collector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
            let lock = NSLock()
            var services: [NetService] = []
            var candidates: [Candidate] = []

            func netServiceBrowser(_ browser: NetServiceBrowser,
                                   didFind service: NetService,
                                   moreComing: Bool) {
                lock.lock(); services.append(service); lock.unlock()
                service.delegate = self
                // 不 resolve 拿不到 host/port/TXT —— TXT 是 resolve 完才给的
                service.resolve(withTimeout: 5)
            }

            func netServiceDidResolveAddress(_ sender: NetService) {
                guard let host = sender.hostName,
                      sender.port > 0,
                      let txt = sender.txtRecordData() else { return }
                let dict = FolderDiscovery.parseTXT(txt)
                guard dict["v"] == "1", let fp = dict["fp"], !fp.isEmpty else { return }
                lock.lock()
                candidates.append(Candidate(name: sender.name, host: host,
                                            port: sender.port, fp: fp.lowercased()))
                lock.unlock()
            }
        }

        let collector = Collector()
        let browser = NetServiceBrowser()
        browser.delegate = collector
        let done = DispatchSemaphore(value: 0)

        let thread = Thread {
            browser.schedule(in: .current, forMode: .default)
            browser.searchForServices(ofType: serviceType, inDomain: "local.")
            // run(mode:before:) 处理一次输入源就可能返回；发现服务和解析地址是
            // 不同回调，必须持续运行到截止时间，不能在 didFind 后提前停掉。
            runDiscoveryLoop(until: Date().addingTimeInterval(timeout))
            browser.stop()
            done.signal()
        }
        thread.name = "fileweave-folder-browse"
        thread.start()
        // resolve 超时给到 5 秒，最坏等 browse 时长 + 5 秒，别把调用方吊死
        _ = done.wait(timeout: .now() + timeout + 6)

        collector.lock.lock()
        var seen = Set<String>()
        let unique = collector.candidates.filter { seen.insert($0.fp).inserted }
        collector.lock.unlock()
        return unique
    }

    static func runDiscoveryLoop(until deadline: Date) {
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: deadline)
        }
    }
}

// MARK: - 连接诊断

/// 一轮「发现 + 配对匹配」没连上时的原因。给提示区当文案用：
/// 每一档对应用户的一个不同动作，不能合并成一句「未连接」。
public enum FolderLinkDiagnosis: Equatable, Sendable {
    /// 一条带 folderFp 的配对记录都没有：从没配对过，或配对了没开过共享。
    case notPaired
    /// 有配对记录，但局域网里没有任何广播：手机不在、锁屏断流或共享关了。
    case phoneOffline
    /// 有广播，但指纹对不上任何配对记录：手机重装 / 重置过共享密钥。
    case pairingMismatch
    /// 广播里有配对过的那台，但探测连不通：刚切网、休眠刚醒等暂时状态。
    case unreachable

    /// 没能连上时，给用户一句能照着做的话。
    public var hint: String {
        switch self {
        case .notPaired:
            return L("还没和手机配对：在手机 FileWeave 里与这台 Mac 配对，并打开共享文件夹")
        case .phoneOffline:
            return L("手机未连接。请打开手机 FileWeave 和文件夹共享，并确认两端在同一局域网内或已用同一账号连接 Tailscale。")
        case .pairingMismatch:
            return L("发现了手机，但共享密钥已更换（手机重装或重新配对过）：手机 FileWeave 开着时会自动重新配对，稍等片刻；一直不恢复就在手机上重开共享文件夹")
        case .unreachable:
            return L("手机就在网络里，但暂时连不上：稍后会自动重试；一直失败就在手机上重开共享文件夹")
        }
    }
}

/// `discoverPairedWithDiagnosis` 的返回值。连上时 diagnosis 为 nil。
public struct FolderDiscoveryOutcome: Sendable {
    public let source: FileWeaveFolderSource?
    public let diagnosis: FolderLinkDiagnosis?

    public init(source: FileWeaveFolderSource?, diagnosis: FolderLinkDiagnosis?) {
        self.source = source
        self.diagnosis = diagnosis
    }
}

// MARK: - 文件夹共享通道

/// 走手机 FileWeave 的「共享文件夹」服务：HTTPS + 证书固定 + Bearer。
///
/// 安全模型与 Android 端 BridgeClient.kt 一致：
/// - 只信 leaf 证书 DER sha256 == 配对记录里的 folderFp，不看 CA / 主机名；
/// - 每个请求都带 `Authorization: Bearer <配对时发的 token>`；
/// - 禁止跟随重定向（重定向既可能是攻击也可能是配置错，直接当失败处理）。
public final class FileWeaveFolderSource: RecordingSource, @unchecked Sendable {

    public let host: String
    public let port: Int
    /// 期望的证书指纹（hex 小写）
    public let fp: String
    public let token: String
    public let deviceName: String

    public var displayName: String { deviceName }
    public var detail: String { "FileWeave \(host):\(port)" }
    public var identity: String { deviceName }
    public var storageIdentity: String { fp }
    var cliPrefix: String {
        guard let device = PairedDeviceStore.shared.devices().first(where: { $0.token == token && $0.folderFp?.lowercased() == fp }) else { return "fileweave" }
        return "fileweave --device '" + device.id.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private let session: URLSession

    public init(host: String, port: Int, fp: String, token: String, deviceName: String) {
        self.host = host
        self.port = port
        self.fp = fp.lowercased()
        self.token = token
        self.deviceName = deviceName
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        // 列表要 SAF 逐级下钻，手机上可能要好几秒
        cfg.timeoutIntervalForResource = 3600
        session = URLSession(configuration: cfg,
                             delegate: PinningDelegate(fp: self.fp),
                             delegateQueue: nil)
    }

    deinit {
        // 每次重连都会造一个新的 source；不 invalidate 的话系统会连着 delegate
        // 一起强持有旧 session，断连重连几轮就是几份泄漏。
        session.finishTasksAndInvalidate()
    }

    // MARK: 端点响应模型

    struct StatusResponse: Decodable {
        let proto: Int?
        let model: String?
        let files: Int?
        let root: String?
        let storage: PhoneStorageCapacity?
        let filesSharing: Bool?
        let recordingsSharing: Bool?

        private enum CodingKeys: String, CodingKey {
            case proto, model, files, root, storage, filesSharing, recordingsSharing
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            proto = try values.decodeIfPresent(Int.self, forKey: .proto)
            model = try values.decodeIfPresent(String.self, forKey: .model)
            files = try values.decodeIfPresent(Int.self, forKey: .files)
            root = try values.decodeIfPresent(String.self, forKey: .root)
            // A future/malformed optional capacity field must not break the connectivity probe.
            storage = try? values.decode(PhoneStorageCapacity.self, forKey: .storage)
            filesSharing = try? values.decode(Bool.self, forKey: .filesSharing)
            recordingsSharing = try? values.decode(Bool.self, forKey: .recordingsSharing)
        }
    }

    struct TreeItem: Decodable {
        let id: String
        let path: String
        let size: Int64
        /// 毫秒时间戳（契约：mtime(ms)）
        let mtime: Double
        let trashPath: String?
        let movedAt: Double?
        let durationMillis: Int64?
    }

    struct TreeResponse: Decodable {
        let ok: Bool
        let items: [TreeItem]
        let enabled: Bool?
    }

    struct ActionResponse: Decodable {
        let ok: Bool
        let trashPath: String?
    }

    // MARK: RecordingSource

    public func uploadTranscript(path: String, text: String) throws {
        try uploadTranscript(path: path, text: text, audioSHA256: nil)
    }

    public func uploadTranscript(path: String, text: String, audioSHA256: String?) throws {
        var query = ["path": path]
        if let audioSHA256 { query["sha256"] = audioSHA256 }
        let data = Data(text.utf8)
        guard data.count <= 1024 * 1024,
              let url = Self.endpointURL(host: host, port: port, path: "/v1/transcript", query: query) else {
            throw SourceError.server(L("转录文本过大或路径无效"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (body, response) = try session.dataTaskSync(request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let result = try? JSONDecoder().decode(ActionResponse.self, from: body), result.ok else {
            throw SourceError.server(L("转录已保存在 Mac，等待同步到手机"))
        }
    }

    public func probe() -> Bool {
        guard let url = Self.endpointURL(host: host, port: port, path: "/v1/status") else {
            return false
        }
        var req = URLRequest(url: url)
        // Establishing a relayed Tailnet path can take several round trips.
        // Keep the short Bonjour/LAN timeout for a phone that just left Wi-Fi.
        if let ip = IPv4Address(host)?.rawValue, ip[0] == 100, (64...127).contains(ip[1]) {
            req.timeoutInterval = 8
        } else {
            req.timeoutInterval = 2.5
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? session.dataTaskSync(req) else {
            return false
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
        return (try? JSONDecoder().decode(StatusResponse.self, from: data)) != nil
    }

    public func scan() throws -> SourceSnapshot {
        let data = try get("/v1/tree", timeout: 45)
        return try Self.snapshot(fromTree: data)
    }

    public func storageCapacity() throws -> PhoneStorageCapacity? {
        try Self.capacity(fromStatus: get("/v1/status", timeout: 5))
    }

    func refreshSnapshot() async throws -> SourceSnapshot {
        try Self.snapshot(fromTree: await get("/v1/tree", timeout: 45))
    }

    func refreshStatus() async throws -> StatusResponse {
        try JSONDecoder().decode(StatusResponse.self, from: await get("/v1/status", timeout: 5))
    }

    static func capacity(fromStatus data: Data) throws -> PhoneStorageCapacity? {
        let capacity = try JSONDecoder().decode(StatusResponse.self, from: data).storage
        return capacity?.isValid == true ? capacity : nil
    }

    /// `/v1/tree` JSON → 快照。抽成纯函数是为了单测（毫秒→Date、回收站拆分）。
    static func snapshot(fromTree data: Data) throws -> SourceSnapshot {
        let decoded = try JSONDecoder().decode(TreeResponse.self, from: data)
        guard decoded.ok else { throw SourceError.server(L("手机端返回了失败")) }

        var live: [Recording] = []
        var trash: [Recording] = []
        for it in decoded.items {
            guard let rec = Recording(remotePath: it.path,
                                      size: it.size,
                                      modifiedAt: Date(timeIntervalSince1970: it.mtime / 1000),
                                      trashPath: it.trashPath,
                                      // 0 或缺失都按「不知道删除时间」处理；0 不是 1970 年。
                                      movedAt: it.movedAt.flatMap { $0 > 0
                                          ? Date(timeIntervalSince1970: $0 / 1000) : nil },
                                      remoteId: it.id, durationMillis: it.durationMillis)
            else { continue }
            if rec.isTrashed { trash.append(rec) } else { live.append(rec) }
        }
        var snapshot = SourceSnapshot(live: live, trash: trash)
        snapshot.recordingsEnabled = decoded.enabled ?? true
        return snapshot
    }

    public func trash(_ rec: Recording) throws -> String {
        // 必须带 id：手机端写操作靠 documentId 定位，不按路径回找
        guard let rid = rec.remoteId else {
            throw SourceError.server(L("这条记录没有手机端标识，先刷新一次"))
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["id": rid, "path": rec.filePath])
        let data = try post("/v1/trash", body: body)
        let decoded = try JSONDecoder().decode(ActionResponse.self, from: data)
        guard decoded.ok, let dest = decoded.trashPath else {
            throw SourceError.server(L("移入回收站失败"))
        }
        return dest
    }

    public func restore(_ rec: Recording) throws {
        guard let from = rec.trashPath else {
            throw SourceError.server(L("这条已经不在手机回收站里了"))
        }
        guard let rid = rec.remoteId else {
            throw SourceError.server(L("这条记录没有手机端标识，先刷新一次"))
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["id": rid, "path": from, "to": rec.remotePath])
        let data = try post("/v1/restore", body: body)
        let decoded = try JSONDecoder().decode(ActionResponse.self, from: data)
        guard decoded.ok else { throw SourceError.server(L("还原失败")) }
    }

    public func download(_ rec: Recording, to url: URL) throws -> URL {
        guard let target = Self.endpointURL(host: host, port: port, path: "/v1/file",
                                            query: ["path": rec.filePath]) else {
            throw SourceError.server(L("下载地址拼不出来"))
        }
        var req = URLRequest(url: target)
        req.timeoutInterval = 300
        // 契约：每个请求都带 Bearer，下载也不例外
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try session.dataTaskSync(req)
        // 契约：200 全量 / 206 Range。这里从不发 Range，所以 206 只在服务端异常时出现，
        // 且必须证明它恰好是「整份文件」才接受，否则宁可失败也不写半份。
        guard let http = resp as? HTTPURLResponse else {
            throw SourceError.server(L("拉取音频失败：手机未返回 HTTP 响应"))
        }
        if http.statusCode == 206 {
            let header = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            guard let range = Self.parseContentRange(header),
                  range.start == 0, range.end + 1 == range.total,
                  Int64(data.count) == range.total else {
                throw SourceError.server(L("Range 响应不完整（收到 {0} 字节）", data.count))
            }
        } else if http.statusCode != 200 {
            throw SourceError.server(L("拉取音频失败：手机返回 HTTP {0}，请刷新后重试", http.statusCode))
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: 发现 + 配对匹配

    /// 广播里的 fp 只有和某条配对记录的 folderFp 对上才连 ——
    /// 广播是任何人都能发的，配对记录才是用户亲手批准过的那一份信任。
    ///
    /// 返回第一个探测存活的通道；一台都没有时返回 nil（不抛，
    /// 让上层按「未连接」走退避，而不是把发现失败当错误刷屏）。
    public static func discoverPaired(store: PairedDeviceStore = .shared, deviceHash: String? = nil,
                                      browse: (TimeInterval) -> [FolderDiscovery.Candidate] =
                                          { FolderDiscovery.browse(timeout: $0) }) -> FileWeaveFolderSource? {
        discoverPairedWithDiagnosis(store: store, deviceHash: deviceHash, browse: browse).source
    }

    /// 同 `discoverPaired`，但把「为什么没连上」也带回来。
    ///
    /// 「手机不在线」和「手机在广播、但配对失效」对用户的下一步动作完全不同
    /// （前者去开手机，后者必须在手机上重新配对）—— 合并成一个 nil
    /// 就只能给一句含糊的「未连接」，界面便只能说「正在重新连接」骗人。
    public static func discoverPairedWithDiagnosis(
        store: PairedDeviceStore = .shared, deviceHash: String? = nil,
        browse: (TimeInterval) -> [FolderDiscovery.Candidate] =
            { FolderDiscovery.browse(timeout: $0) }) -> FolderDiscoveryOutcome {
        let records = store.devices().filter { record in
            deviceHash == nil || SHA256.hash(data: Data(record.token.utf8)).map { String(format: "%02x", $0) }.joined() == deviceHash
        }
        let byFp = Dictionary(grouping: records.filter { fp in fp.folderFp != nil },
                              by: { $0.folderFp! })
        guard !byFp.isEmpty else { return FolderDiscoveryOutcome(source: nil, diagnosis: .notPaired) }

        let peers: [FolderDiscovery.Candidate]
        if store === PairedDeviceStore.shared,
           let data = try? Data(contentsOf: MacPaths.state.appendingPathComponent("active-peers.json")) {
            peers = FolderDiscovery.recentPeers(data: data, records: records)
        } else { peers = [] }
        var matchedAny = false
        func probe(_ candidates: [FolderDiscovery.Candidate]) -> FileWeaveFolderSource? {
            for c in candidates {
                guard let record = byFp[c.fp]?.first else { continue }
                matchedAny = true
                let source = FileWeaveFolderSource(host: c.host, port: c.port, fp: c.fp,
                                                   token: record.token, deviceName: record.name)
                if source.probe() { return source }
            }
            return nil
        }
        // A recent, authenticated phone address can spare a second Bonjour search.
        if let source = probe(peers) { return FolderDiscoveryOutcome(source: source, diagnosis: nil) }
        let candidates = browse(2.0).filter { candidate in
            !peers.contains { $0.host == candidate.host && $0.port == candidate.port && $0.fp == candidate.fp }
        }
        if let source = probe(candidates) { return FolderDiscoveryOutcome(source: source, diagnosis: nil) }
        if !matchedAny && candidates.isEmpty { return FolderDiscoveryOutcome(source: nil, diagnosis: .phoneOffline) }
        // 广播里有配对过的那台但探测失败（锁屏断网、刚切 Wi-Fi），和
        // 广播的指纹全都对不上（手机重装 / 重置过共享密钥），必须分开报。
        let diagnosis: FolderLinkDiagnosis = matchedAny ? .unreachable : .pairingMismatch
        return FolderDiscoveryOutcome(source: nil, diagnosis: diagnosis)
    }

    // MARK: HTTP

    /// 端点 URL 构造。契约路径（/v1/status、/v1/tree、/v1/file、
    /// POST /v1/trash、/v1/restore）全从这里过，抽成纯函数便于单测钉住。
    static func endpointURL(host: String, port: Int, path: String,
                            query: [String: String] = [:]) -> URL? {
        var comps = URLComponents(string: "https://\(host):\(port)\(path)")
        if !query.isEmpty {
            // 按名排序让生成稳定，断言才好写
            comps?.queryItems = query.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comps?.url
    }

    /// 解析 `Content-Range: bytes 0-99/1000`（契约允许 206 响应）。
    /// 认不出的格式返回 nil，由调用方决定要不要较真。
    static func parseContentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64)? {
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let pieces = parts[1].split(separator: "/")
        guard pieces.count == 2 else { return nil }
        let bounds = pieces[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              let total = Int64(pieces[1]), start <= end, end < total else { return nil }
        return (start, end, total)
    }

    private func get(_ path: String, timeout: TimeInterval) throws -> Data {
        let (data, response) = try session.dataTaskSync(readRequest(path, timeout: timeout))
        return try checkedRead(data, response, path: path)
    }

    private func get(_ path: String, timeout: TimeInterval) async throws -> Data {
        let (data, response) = try await session.data(for: readRequest(path, timeout: timeout))
        return try checkedRead(data, response, path: path)
    }

    private func readRequest(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard let url = Self.endpointURL(host: host, port: port, path: path) else {
            throw SourceError.server(L("请求 {0} 失败", path))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func checkedRead(_ data: Data, _ response: URLResponse, path: String) throws -> Data {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SourceError.server(L("请求 {0} 失败", path))
        }
        return data
    }

    private func post(_ path: String, body: Data) throws -> Data {
        guard let url = Self.endpointURL(host: host, port: port, path: path) else {
            throw SourceError.server(L("请求 {0} 失败", path))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try session.dataTaskSync(req)
        // 非 2xx 时优先把 body 里的 error 透出来，而不是让调用方拿到一句解码错误
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let detail = object?["error"] as? String
            if path == "/v1/operations" { throw SourceError.server(localizedPhoneOperationError(detail ?? String(http.statusCode))) }
            throw SourceError.server(L("请求 {0} 失败：{1}", path, detail ?? String(http.statusCode)))
        }
        return data
    }
}

// MARK: - 证书固定 + 禁止重定向

/// 与 Android 端 BridgeClient.kt 同思路的信任判定：
/// 拿 leaf 证书 DER 算 sha256，和配对指纹逐字节比对；不一致直接拒绝。
/// 主机名不参与判定 —— 自签证书的 CN 什么都不是，指纹才是身份。
class PinningDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let fp: String

    init(fp: String) {
        self.fp = fp
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if digest == fp {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            // 证书变了 = 那不是配对过的手机。必须拒绝，绝不能落回系统信任链
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// 禁止重定向：被指向别处的「共享文件夹」不是用户批准过的那个
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - URLSession 同步桥

extension URLSession {
    /// AppKit 主线程上不想引入一层 async 的话用它。
    /// 内部跑在自己的线程上，不占调用方。
    func dataTaskSync(_ request: URLRequest) throws -> (Data, URLResponse) {
        let box = SyncBox()
        let task = self.dataTask(with: request) { data, resp, err in
            box.data = data
            box.response = resp
            box.error = err
            box.sem.signal()
        }
        task.resume()
        box.sem.wait()
        if let err = box.error { throw err }
        guard let data = box.data, let resp = box.response else {
            throw SourceError.server(L("没有拿到响应"))
        }
        return (data, resp)
    }

    final class SyncBox: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var data: Data?
        var response: URLResponse?
        var error: Error?
    }
}

struct PhoneFile: Decodable, Identifiable, Hashable {
    let name: String
    let directory: Bool
    let size: Int64
    var id: String { name }
}
struct PhoneFileListing: Decodable {
    let enabled: Bool
    let version: Int64
    let items: [PhoneFile]
}
struct PhoneRecentFile: Decodable, Identifiable, Hashable {
    let name: String
    let path: String
    let size: Int64
    let added: Double
    var directory = false
    var id: String { path }

    // The recent-file index returns files. Only the older storage fallback can contain folders.
    private enum CodingKeys: String, CodingKey { case name, path, size, added }
}
enum PhoneRecentError: LocalizedError {
    case unsupported
    case sharingDisabled
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unsupported: L("请更新手机端以查看最近文件。")
        case .sharingDisabled: L("手机已关闭文件共享。可在手机的“共享文件”中开启。")
        case .invalidResponse: L("无法读取最近文件，请重试。")
        }
    }
}

private struct PhoneRecentListing: Decodable {
    let enabled: Bool
    let items: [PhoneRecentFile]
}
extension FileWeaveFolderSource {
    private func cameraEndpoint(for path: String, base: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        let videos = ["mp4", "mkv", "webm", "3gp", "mov"]
        return videos.contains(ext) ? "/v1/camera/videos\(base)" : "/v1/camera/photos\(base)"
    }
    func shareHistory(action: String? = nil, id: String? = nil) async throws -> PhoneShareSnapshot {
        try await Task.detached {
            let data: Data
            if let action {
                var request = ["action": action]
                if let id { request["id"] = id }
                data = try self.post("/v1/shares", body: JSONEncoder().encode(request))
            } else { data = try self.get("/v1/shares", timeout: 8) }
            return try JSONDecoder().decode(PhoneShareSnapshot.self, from: data)
        }.value
    }
    func performFileOperation(action: String, item: PhoneActionItem, name: String? = nil,
                              destination: PhoneActionItem? = nil) async throws -> PhoneActionResult {
        struct Request: Encodable {
            let action: String
            let item: PhoneActionItem
            let name: String?
            let destination: PhoneActionItem?
        }
        let body = try JSONEncoder().encode(Request(action: action, item: item, name: name, destination: destination))
        return try await Task.detached {
            try JSONDecoder().decode(PhoneActionResult.self, from: self.post("/v1/operations", body: body))
        }.value
    }
    func performBatchOperation(action: String, items: [PhoneActionItem]) async throws -> PhoneActionResult {
        struct Request: Encodable { let action: String; let items: [PhoneActionItem] }
        let body = try JSONEncoder().encode(Request(action: action, items: items))
        return try await Task.detached {
            try JSONDecoder().decode(PhoneActionResult.self, from: self.post("/v1/operations", body: body))
        }.value
    }
    private func storageRequest(path: String, selected: Bool, file: Bool) throws -> URLRequest {
        guard let url = Self.endpointURL(host: host, port: port, path: file ? "/v1/storage/file" : "/v1/storage",
                                        query: ["path": path, "selected": selected ? "1" : "0"]) else { throw SourceError.server(L("文件地址无效")) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = file ? 300 : 20
        return request
    }
    func sendClipboard(_ text: String) async throws {
        guard let url = Self.endpointURL(host: host, port: port, path: "/v1/clipboard") else { throw SourceError.server(L("剪贴板地址无效")) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(text.utf8)
        let (_, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SourceError.server(L("等待手机剪贴板连接")) }
    }
    func listStorage(path: String, selected: Bool) async throws -> PhoneFileListing {
        let (data, response) = try await session.data(for: storageRequest(path: path, selected: selected, file: false))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SourceError.server(L("无法读取手机目录，请检查共享开关和文件访问权限")) }
        let listing = try JSONDecoder().decode(PhoneFileListing.self, from: data)
        guard listing.items.allSatisfy({ !$0.name.isEmpty && $0.name != "." && $0.name != ".." && !$0.name.contains("/") && !$0.name.contains("\\") && !$0.name.contains("\0") }) else { throw SourceError.server(L("手机返回了无效文件名")) }
        return listing
    }
    func listRecentFiles() async throws -> [PhoneRecentFile] {
        guard let url = Self.endpointURL(host: host, port: port, path: "/v1/recent") else {
            throw SourceError.server(L("文件地址无效"))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 || status == 501 { throw PhoneRecentError.unsupported }
        guard status == 200 else { throw PhoneRecentError.invalidResponse }
        let listing = try JSONDecoder().decode(PhoneRecentListing.self, from: data)
        guard listing.enabled else { throw PhoneRecentError.sharingDisabled }
        guard listing.items.allSatisfy({
            !$0.name.isEmpty && !$0.path.isEmpty && !$0.path.contains("\\") && !$0.path.contains("\0") &&
                $0.path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }) else { throw PhoneRecentError.invalidResponse }
        return listing.items
    }
    func downloadStorage(path: String, selected: Bool, to destination: URL) async throws {
        let (temporary, response) = try await session.download(for: storageRequest(path: path, selected: selected, file: true))
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream" else { throw SourceError.server(L("下载未完成，文件可能已取消共享")) }
        let size = (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.int64Value
        guard size == http.expectedContentLength else { throw SourceError.server(L("文件传输不完整，请重试")) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

// A separate ephemeral download keeps speculative preview traffic out of explicit
// transfer tasks, with the same pin and redirect policy and a hard disk budget.
private final class PreviewDownloadDelegate: PinningDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    let limit: Int64
    init(fp: String, limit: Int64) { self.limit = limit; super.init(fp: fp) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
extension FileWeaveFolderSource {
    func downloadPreview(path: String, selected: Bool, to destination: URL, limit: Int64) async throws {
        try await downloadPinnedPreview(request: storageRequest(path: path, selected: selected, file: true), to: destination, limit: limit)
    }
    func downloadStorageThumbnail(path: String, to destination: URL) async throws {
        guard let url = Self.endpointURL(host: host, port: port, path: "/v1/storage/thumbnail", query: ["path": path]) else {
            throw SourceError.server(L("文件地址无效"))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        try await downloadPinnedPreview(request: request, to: destination, limit: 512 * 1024,
                                        expectedContentType: "image/jpeg")
    }
    func downloadScreenshot(path: String, to destination: URL, limit: Int64) async throws {
        let endpoint = path.hasPrefix("DCIM/Camera/") ? cameraEndpoint(for: path, base: "/file") : "/v1/screenshots/file"
        try await downloadPinnedPreview(request: screenshotRequest(endpoint: endpoint, query: ["path": path]), to: destination, limit: limit)
    }
    func downloadScreenshotThumbnail(path: String, to destination: URL) async throws {
        let endpoint = path.hasPrefix("DCIM/Camera/") ? cameraEndpoint(for: path, base: "/thumbnail") : "/v1/screenshots/thumbnail"
        try await downloadPinnedPreview(request: screenshotRequest(endpoint: endpoint, query: ["path": path]),
                                        to: destination, limit: 512 * 1024, expectedContentType: "image/jpeg")
    }
    private func downloadPinnedPreview(request: URLRequest, to destination: URL, limit: Int64,
                                       expectedContentType: String = "application/octet-stream") async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 90
        let previewSession = URLSession(configuration: configuration, delegate: PreviewDownloadDelegate(fp: fp, limit: limit), delegateQueue: nil)
        defer { previewSession.invalidateAndCancel() }
        let (temporary, response) = try await previewSession.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Type") == expectedContentType else { throw SourceError.server(L("手机已停止共享")) }
        let size = (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.int64Value
        guard let size, size <= limit, size == http.expectedContentLength else { throw SourceError.server(L("文件传输不完整，请重试")) }
        try FileManager.default.moveItem(at: temporary, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }
}

extension FileWeaveFolderSource {
    private func screenshotRequest(endpoint: String, query: [String: String] = [:]) throws -> URLRequest {
        guard let url = Self.endpointURL(host: host, port: port, path: endpoint, query: query) else { throw SourceError.server(L("文件地址无效")) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
    func listScreenshots(collection: ScreenshotCollection = .screenshots) async throws -> [PhoneScreenshot] {
        let (data, response) = try await session.data(for: screenshotRequest(endpoint: collection.endpoint))
        guard let http = response as? HTTPURLResponse else { throw SourceError.server(L("等待手机连接")) }
        if http.statusCode == 404 { throw SourceError.server(L("请更新手机端 FileWeave 以使用截图管理。")) }
        guard http.statusCode == 200 else { throw SourceError.server(L("手机截图不可用，请检查文件共享与所有文件访问权限。")) }
        return try PhoneScreenshot.decodeListing(data)
    }
    func screenshotSyncStatus(retry: Bool = false) async throws -> ScreenshotSyncStatus? {
        var request = try screenshotRequest(endpoint: "/v1/screenshots/sync")
        if retry { request.httpMethod = "POST"; request.httpBody = Data() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.server(L("等待手机连接")) }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw SourceError.server(L("无法读取手机截图同步状态。")) }
        return try JSONDecoder().decode(ScreenshotSyncStatus.self, from: data)
    }
    func changeScreenshot(_ item: PhoneScreenshot, restore: Bool, collection: ScreenshotCollection = .screenshots) async throws {
        var request = try screenshotRequest(endpoint: restore ? collection.endpoint + "/restore" : collection.endpoint + "/trash")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["id": item.id, "path": item.path]
        if restore { body["to"] = item.path }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              (try? JSONDecoder().decode(ActionResponse.self, from: data).ok) == true else {
            throw SourceError.server(restore ? L("还原手机截图失败，原位置可能已有同名文件。") : L("移入手机回收站失败，原图仍保留在手机。"))
        }
    }
}

extension FolderDiscovery {
    static func recentPeers(data: Data, records: [PairedDeviceRecord], now: Date = Date()) -> [Candidate] {
        struct Peer: Decodable { let device: String; let host: String; let seen: Double }
        guard let peers = try? JSONDecoder().decode([Peer].self, from: data) else { return [] }
        let identities = Dictionary(grouping: records, by: { SHA256.hash(data: Data($0.token.utf8)).map { String(format: "%02x", $0) }.joined() })
        return peers.compactMap { peer in
            let age = now.timeIntervalSince1970 - peer.seen
            guard age >= 0, age < 120, let record = identities[peer.device]?.first, let fp = record.folderFp,
                  !peer.host.isEmpty, !peer.host.contains("/"), !peer.host.contains("\\") else { return nil }
            return Candidate(name: record.name, host: peer.host, port: 8791, fp: fp)
        }
    }
}
