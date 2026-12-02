import CryptoKit
import Foundation
import XCTest
@testable import FileWeaveMacKit

final class BridgeStandbyTests: XCTestCase {
    @MainActor
    func testPairedLANRequestWakesListenerAndSilenceReturnsItToStandby() async throws {
        let host = try privateLANAddress()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let token = String(repeating: "A", count: 43)
        let deviceID = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let pairing = ["fixture": ["name": "Test phone", "token": token]]
        try JSONEncoder().encode(pairing).write(to: root.appendingPathComponent("paired-devices.json"))
        let staleActivity: [[String: Any]] = [["device": deviceID, "host": host, "seen": Date().timeIntervalSince1970 - 1]]
        try JSONSerialization.data(withJSONObject: staleActivity).write(to: root.appendingPathComponent("active-peers.json"))

        let bridge = BridgeProcess(state: root, downloads: root.appendingPathComponent("Downloads"), port: 0, phoneTimeout: 2)
        bridge.start()
        defer { bridge.shutdown() }
        let info = try await listenerInfo(in: root)
        let unknown = FileWeaveFolderSource(host: host, port: info.port, fp: info.pin,
                                            token: String(repeating: "B", count: 43), deviceName: "Unknown")
        let unauthenticated = await Task.detached { unknown.probe() }.value
        XCTAssertFalse(unauthenticated)
        XCTAssertNil(bridge.connectedPhoneID)

        let phone = FileWeaveFolderSource(host: host, port: info.port, fp: info.pin, token: token, deviceName: "Test phone")
        let authenticated = await Task.detached { phone.probe() }.value
        XCTAssertTrue(authenticated)
        try await waitUntil { bridge.connectedPhoneID == deviceID }
        try await waitUntil { bridge.connectedPhoneID == nil }

        // The helper rate-limits peer snapshots to once per five seconds.
        try await Task.sleep(for: .milliseconds(3_200))
        let reconnected = await Task.detached { phone.probe() }.value
        XCTAssertTrue(reconnected)
        try await waitUntil { bridge.connectedPhoneID == deviceID }
    }

    private struct ListenerInfo: Decodable { let port: Int; let pin: String }

    @MainActor
    private func listenerInfo(in root: URL) async throws -> ListenerInfo {
        let path = root.appendingPathComponent("pairing.json")
        try await waitUntil { FileManager.default.fileExists(atPath: path.path) }
        return try JSONDecoder().decode(ListenerInfo.self, from: Data(contentsOf: path))
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(condition())
    }

    private func privateLANAddress() throws -> String {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
        task.arguments = ["getifaddr", "en0"]
        task.standardOutput = output
        try task.run()
        task.waitUntilExit()
        let host = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets[0] == 10 || octets.starts(with: [192, 168]) ||
                (octets[0] == 172 && (16...31).contains(octets[1])) else {
            throw XCTSkip("Requires a private address on en0 for the non-loopback connection test.")
        }
        return host
    }
}
