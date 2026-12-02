import AppKit
import SwiftUI

/// Use an actual menu row: native SwiftUI Menu labels flatten HStacks into one title.
@MainActor public final class HistoryMenuRow: NSView {
    let name: String
    let detail: String
    private let symbol: String
    private let action: (() -> Void)?
    public init(name: String, detail: String, symbol: String, action: (() -> Void)?) {
        self.name = name; self.detail = detail; self.symbol = symbol; self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 500, height: 28))
        setAccessibilityElement(true)
        setAccessibilityRole(action == nil ? .staticText : .button)
        setAccessibilityLabel("\(name), \(detail)")
        toolTip = "\(name) · \(detail)"
    }
    required init?(coder: NSCoder) { fatalError() }
    public override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted == true && action != nil
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let primary = highlighted ? NSColor.selectedMenuItemTextColor : NSColor.labelColor
        let secondary = highlighted ? primary : NSColor.secondaryLabelColor
        let font = NSFont.menuFont(ofSize: 13)
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: primary, .paragraphStyle: style]
        let detailAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: secondary]
        let detailWidth = min(220, (detail as NSString).size(withAttributes: detailAttributes).width)
        let detailX = bounds.width - 14 - detailWidth
        (name as NSString).draw(in: NSRect(x: 34, y: 6, width: detailX - 48, height: 18), withAttributes: attributes)
        (detail as NSString).draw(in: NSRect(x: detailX, y: 7, width: detailWidth, height: 16), withAttributes: detailAttributes)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            image.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))?.draw(in: NSRect(x: 12, y: 7, width: 15, height: 15))
        }
    }
    public override func mouseUp(with event: NSEvent) { activate() }
    public override func accessibilityPerformPress() -> Bool { activate(); return action != nil }
    private func activate() {
        guard let action else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        action()
    }
}

@MainActor private final class ClosureMenuItem: NSMenuItem {
    let handler: () -> Void
    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func invoke() { handler() }
}

@MainActor public enum HistoryMenus {
    public static func action(_ title: String, enabled: Bool = true, checked: Bool = false, _ handler: @escaping () -> Void) -> NSMenuItem {
        let item = ClosureMenuItem(title, handler: handler)
        item.isEnabled = enabled; item.state = checked ? .on : .off
        return item
    }
    static func row(name: String, detail: String, symbol: String, action: (() -> Void)? = nil) -> NSMenuItem {
        let item = action.map { ClosureMenuItem(name, handler: $0) } ?? NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.view = HistoryMenuRow(name: name, detail: detail, symbol: symbol, action: action)
        item.isEnabled = action != nil
        return item
    }
    public static func transferItem() -> NSMenuItem {
        let history = TransferHistoryStore.shared
        history.reload()
        let item = NSMenuItem(title: L("传送历史"), action: nil, keyEquivalent: "")
        let menu = NSMenu(); menu.autoenablesItems = false
        if history.entries.isEmpty { menu.addItem(NSMenuItem(title: L("暂无传送记录"), action: nil, keyEquivalent: "")) }
        for entry in history.entries.prefix(100) {
            menu.addItem(row(name: entry.name, detail: entry.metadata, symbol: entry.symbol) { history.reveal(entry) })
        }
        if !history.entries.isEmpty {
            menu.addItem(.separator())
            menu.addItem(action(L("清除传送历史")) { history.clear() })
        }
        item.submenu = menu
        return item
    }
    public static func shareItem(source: FileWeaveFolderSource?) -> NSMenuItem {
        let item = NSMenuItem(title: L("分享历史"), action: nil, keyEquivalent: "")
        item.submenu = ShareHistoryNativeMenu(source: source)
        return item
    }
}

/// Builds at click time so selection, sharing status and history never use stale captured state.
@MainActor struct NativeMoreMenu: NSViewRepresentable {
    let build: () -> NSMenu
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: L("更多"))!, target: context.coordinator, action: #selector(Coordinator.open(_:)))
        button.isBordered = false; button.bezelStyle = .regularSquare
        button.setAccessibilityLabel(L("更多")); button.toolTip = L("更多")
        return button
    }
    func updateNSView(_ nsView: NSButton, context: Context) { context.coordinator.build = build }
    func makeCoordinator() -> Coordinator { Coordinator(build: build) }
    final class Coordinator: NSObject {
        var build: () -> NSMenu
        init(build: @escaping () -> NSMenu) { self.build = build }
        @objc func open(_ sender: NSButton) {
            let menu = build(); menu.autoenablesItems = false
            menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: sender.bounds.minY), in: sender)
        }
    }
}
