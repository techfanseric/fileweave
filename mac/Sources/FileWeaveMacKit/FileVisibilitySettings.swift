import Foundation
import Combine

/// A display preference shared by both file browsers. It never changes scanning,
/// transfer, encryption or the underlying file contents.
public final class FileVisibilitySettings: ObservableObject {
    public static let shared = FileVisibilitySettings()
    private static let key = "FileWeave.showHiddenFiles"
    private let defaults: UserDefaults

    @Published public var showsHiddenFiles: Bool {
        didSet {
            if showsHiddenFiles != oldValue { defaults.set(showsHiddenFiles, forKey: Self.key) }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsHiddenFiles = defaults.bool(forKey: Self.key)
    }

    static func isVisible(name: String, showsHiddenFiles: Bool) -> Bool {
        name != "." && name != ".." && (showsHiddenFiles || !name.hasPrefix("."))
    }
}
