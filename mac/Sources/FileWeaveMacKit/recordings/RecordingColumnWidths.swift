import AppKit

/// One measurement for the whole filtered list, including rows outside the viewport.
/// Metadata keeps its intrinsic width; only the subject column consumes spare space.
struct RecordingColumnWidths: Equatable {
    static let metadataFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    static let spacing: CGFloat = 8
    static let action: CGFloat = 20

    let duration: CGFloat
    let date: CGFloat
    let size: CGFloat

    init(recordings: [Recording]) {
        duration = Self.width(of: recordings.map { $0.durationText ?? "—" })
        date = Self.width(of: recordings.map { Fmt.dayTime.string(from: $0.displayTime) })
        size = Self.width(of: recordings.map(\.sizeText))
    }

    private static func width(of values: [String]) -> CGFloat {
        // Round upward once to avoid clipping fractional glyph advances at either display scale.
        Set(values).map { ceil(($0 as NSString).size(withAttributes: [.font: metadataFont]).width) }.max() ?? 0
    }
}
