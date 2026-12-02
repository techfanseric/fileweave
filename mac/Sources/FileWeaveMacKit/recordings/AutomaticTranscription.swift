import Foundation

/// Only a small delta after an established scan is eligible, never the initial library.
enum AutomaticTranscription {
    static func candidates(added: [Recording], hasBaseline: Bool,
                           completed: Set<String>, running: Set<String>) -> [Recording] {
        let live = added.filter { !$0.isTrashed }
        guard hasBaseline, (1..<5).contains(live.count) else { return [] }
        return live.filter { !completed.contains($0.id) && !running.contains($0.id) }
    }
}
