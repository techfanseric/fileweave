import Foundation

public struct FileWeaveBuild: Decodable, Sendable {
    public let version: String
    public let build: String
    public let revision: String
    public let builtAt: String
    public let runtime: String

    public static let current: Self = {
        if let url = MacPaths.bundleResources?.appendingPathComponent("BuildInfo.json"),
           let data = try? Data(contentsOf: url),
           let build = try? JSONDecoder().decode(Self.self, from: data) { return build }
        return Self(version: "0.4.1-dev", build: "source", revision: "unknown", builtAt: "unknown", runtime: "source")
    }()

    public var diagnosticSummary: String {
        "FileWeave \(version) (\(build)) • \(revision) • \(builtAt) • bridge: \(runtime)"
    }
}
