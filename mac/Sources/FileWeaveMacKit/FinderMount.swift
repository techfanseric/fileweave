import AppKit
import Darwin
import Foundation

/// Presents the authenticated phone as a native, read-only Finder volume.
@MainActor
public final class FinderMount: ObservableObject {
    public enum Status: Equatable { case idle, connecting, mounted(URL), unavailable }

    private static let preference = "mountPhoneInFinder"
    @Published public private(set) var status: Status = .idle
    public private(set) var isEnabled = UserDefaults.standard.object(forKey: FinderMount.preference) as? Bool ?? true

    private var phoneID: String?
    private var mountTask: Task<Void, Never>?
    private var attempt: FinderMountAttempt?
    private var ejectObserver: NSObjectProtocol?

    public init() {
        FinderMountAttempt.removeStaleLocalVolumes(expectedVolume: "")
        ejectObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self?.didEject(volume) }
        }
    }

    deinit {
        if let ejectObserver { NSWorkspace.shared.notificationCenter.removeObserver(ejectObserver) }
        mountTask?.cancel()
        attempt?.stop()
    }

    public func update(phoneID: String?) {
        guard self.phoneID != phoneID else { return }
        self.phoneID = phoneID
        stopMount()
        startMount()
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        UserDefaults.standard.set(enabled, forKey: Self.preference)
        isEnabled = enabled
        stopMount()
        startMount()
    }

    public func reveal() {
        if case .mounted(let volume) = status { NSWorkspace.shared.open(volume) }
        else if mountTask == nil { startMount() }
    }

    public func shutdown() {
        phoneID = nil
        stopMount()
    }

    private func didEject(_ url: URL) {
        guard case .mounted(let mounted) = status, mounted.path == url.path else { return }
        // Respect a Finder eject until the next connection or explicit request.
        stopMount()
    }

    private func stopMount() {
        mountTask?.cancel()
        mountTask = nil
        attempt?.stop()
        attempt = nil
        status = .idle
    }

    private func startMount() {
        guard isEnabled, let phoneID, mountTask == nil else { return }
        status = .connecting
        mountTask = Task { [weak self] in
            for delay in [0, 2, 5, 12, 30] {
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
                guard let self, !Task.isCancelled else { return }
                let attempt = FinderMountAttempt()
                self.attempt = attempt
                let result = await Task.detached(priority: .utility) { attempt.start(phoneID: phoneID) }.value
                guard !Task.isCancelled else { attempt.stop(); return }
                if let result {
                    self.status = .mounted(result)
                    self.mountTask = nil
                    return
                }
                attempt.stop()
                self.attempt = nil
            }
            self?.status = .unavailable
            self?.mountTask = nil
        }
    }
}

final class FinderMountAttempt: @unchecked Sendable {
    private struct Configuration: Encodable {
        let host: String
        let port: Int
        let pin: String
        let token: String
        let volume: String
        let password: String
        let peersFile: String
    }

    private let lock = NSLock()
    private var cancelled = false
    private var helper: Process?
    private var command: FileHandle?
    private var mount: (path: URL, server: URL)?

    func start(phoneID: String) -> URL? {
        guard !lock.withLock({ cancelled }),
              let source = FileWeaveFolderSource.discoverPaired(deviceHash: phoneID),
              let python = MacPaths.pythonExecutables
                .first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let volume = Self.volumeName(source.deviceName)
        Self.removeStaleLocalVolumes(expectedVolume: volume)
        let password = UUID().uuidString + UUID().uuidString
        let config = Configuration(host: source.host, port: source.port, pin: source.fp, token: source.token,
                                   volume: volume, password: password,
                                   peersFile: MacPaths.state.appendingPathComponent("active-peers.json").path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", MacPaths.runtime.appendingPathComponent("finder_dav.py").path]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            let launched = try lock.withLock {
                guard !cancelled else { return false }
                try process.run()
                helper = process
                command = input.fileHandleForWriting
                return true
            }
            guard launched else { return nil }
            var payload = try JSONEncoder().encode(config)
            payload.append(0x0a)
            try input.fileHandleForWriting.write(contentsOf: payload)
            let output = output.fileHandleForReading.availableData
            guard let port = Int(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...65535).contains(port), !lock.withLock({ cancelled }) else { return nil }
            var address = URLComponents()
            address.scheme = "http"
            address.host = "127.0.0.1"
            address.port = port
            // The Finder mount is rooted at the phone's storage itself.  Keeping the
            // server URL at `/` avoids NetFS treating the device name as a directory
            // when it decides to mount the WebDAV server root.
            address.path = "/"
            guard let server = address.url, let path = Self.mount(server, password: password, volume: volume) else { return nil }
            let keep = lock.withLock {
                guard !cancelled else { return false }
                mount = (path, server)
                return true
            }
            if !keep { Self.unmount(path, server: server); return nil }
            return path
        } catch { return nil }
    }

    func stop() {
        let state = lock.withLock {
            cancelled = true
            let resources = (helper, command, mount)
            helper = nil
            command = nil
            mount = nil
            return resources
        }
        if let mount = state.2 { Self.unmount(mount.path, server: mount.server) }
        try? state.1?.close()
        if let process = state.0, process.isRunning { process.terminate() }
    }

    static func volumeName(_ device: String) -> String {
        let cleaned = String(device.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || "/\\:".unicodeScalars.contains($0) ? " " : Character($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        // Finder already places the volume under Locations.  The device name is the
        // useful identity there, while the app name is redundant and makes the item
        // visually heavier than neighboring volumes.
        return cleaned.isEmpty ? "Android" : String(cleaned.prefix(45))
    }

    private static var mountDirectory: URL {
        MacPaths.state.deletingLastPathComponent().appendingPathComponent("Mounts", isDirectory: true)
    }

    private static func mount(_ server: URL, password: String, volume: String) -> URL? {
        // NetFS can block on system proxy discovery even for a loopback URL.
        // The native WebDAV mounter accepts its credentials on a seekable descriptor.
        guard volume != ".", volume != "..", let credentials = tmpfile() else { return nil }
        defer { fclose(credentials) }
        let input = FileHandle(fileDescriptor: fileno(credentials), closeOnDealloc: false)
        let path = mountDirectory.appendingPathComponent(volume, isDirectory: true)
        do {
            for field in ["fileweave", password, "", "", ""] {
                let bytes = Data(field.utf8)
                var length = UInt32(bytes.count).bigEndian
                try withUnsafeBytes(of: &length) { try input.write(contentsOf: Data($0)) }
                try input.write(contentsOf: bytes)
            }
            try input.seek(toOffset: 0)
            let manager = FileManager.default
            try manager.createDirectory(at: mountDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            if mkdir(path.path, 0o700) != 0 {
                // Only reuse an empty directory from an earlier session.
                var st = stat()
                guard errno == EEXIST, lstat(path.path, &st) == 0,
                      st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(),
                      try manager.contentsOfDirectory(atPath: path.path).isEmpty else { return nil }
            }
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
            command.arguments = ["-S", "-a", "0", "-o", "rdonly", "-v", volume, server.absoluteString, path.path]
            command.standardInput = input
            command.standardOutput = FileHandle.nullDevice
            command.standardError = FileHandle.nullDevice
            try command.run()
            command.waitUntilExit()
            if command.terminationStatus == 0 { return path }
        } catch { }
        _ = rmdir(path.path)
        return nil
    }

    fileprivate static func removeStaleLocalVolumes(expectedVolume: String) {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard let mounts else { return }
        func decoded<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
        for index in 0..<Int(count) {
            let info = mounts[index]
            guard decoded(info.f_fstypename) == "webdav",
                  URL(string: decoded(info.f_mntfromname))?.host == "127.0.0.1" else { continue }
            let path = URL(fileURLWithPath: decoded(info.f_mntonname))
            guard path.deletingLastPathComponent().path == mountDirectory.path,
                  expectedVolume.isEmpty || path.lastPathComponent == expectedVolume else { continue }
            if Darwin.unmount(path.path, MNT_FORCE) == 0 { _ = rmdir(path.path) }
        }
    }

    private static func unmount(_ path: URL, server: URL) {
        path.withUnsafeFileSystemRepresentation { fileSystemPath in
            guard let fileSystemPath else { return }
            var mounts: UnsafeMutablePointer<statfs>?
            let count = getmntinfo(&mounts, MNT_NOWAIT)
            guard let mounts, count > 0 else { return }
            func decoded<T>(_ value: T) -> String {
                withUnsafeBytes(of: value) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            }
            let owned = (0..<Int(count)).contains { index in
                let info = mounts[index]
                return decoded(info.f_mntonname) == path.path && decoded(info.f_fstypename) == "webdav" &&
                    URL(string: decoded(info.f_mntfromname)) == server
            }
            guard owned else { return }
            if Darwin.unmount(fileSystemPath, MNT_FORCE) == 0 { _ = rmdir(fileSystemPath) }
        }
    }
}
