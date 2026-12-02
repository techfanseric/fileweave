import AppKit
import SwiftUI

/// Observe list gestures without covering row menus, accessibility buttons or the scroll bar.
struct RecentSelectionSurface: NSViewRepresentable {
    static let rowHeight: CGFloat = 56
    let session: RecentFilesSession
    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.session = session
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { view.session = session }

    final class Surface: NSView {
        weak var session: RecentFilesSession?
        private var monitor: Any?
        private var startID: String?
        private var startPoint = NSPoint.zero
        private var base = Set<String>()
        private var modifiers: NSEvent.ModifierFlags = []
        private var pointer = NSPoint.zero
        private var dragging = false
        private var timer: Timer?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            reset()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        private func reset() {
            startID = nil
            dragging = false
            timer?.invalidate()
            timer = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, let session else { return event }
            pointer = event.locationInWindow
            let point = convert(pointer, from: nil)
            switch event.type {
            case .leftMouseDown:
                reset()
                let items = session.visibleItems
                let row = Int(floor(point.y / RecentSelectionSurface.rowHeight))
                guard visibleRect.contains(point), point.x < bounds.maxX - 42,
                      items.indices.contains(row), !event.modifierFlags.contains(.control),
                      let content = window.contentView,
                      let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
                      hit.enclosingScrollView === enclosingScrollView else { return event }
                startID = items[row].id
                startPoint = event.locationInWindow
                modifiers = event.modifierFlags
                base = modifiers.contains(.command) ? session.selection : []
                window.makeFirstResponder(enclosingScrollView)
            case .leftMouseDragged:
                guard startID != nil else { return event }
                let distance = hypot(event.locationInWindow.x - startPoint.x, event.locationInWindow.y - startPoint.y)
                if !dragging && distance >= 3 {
                    dragging = true
                    let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated { self?.updateDrag(scroll: true) }
                    }
                    self.timer = timer
                    RunLoop.main.add(timer, forMode: .common)
                }
                if dragging { updateDrag(scroll: false) }
            case .leftMouseUp:
                guard let startID else { return event }
                if dragging { updateDrag(scroll: false) }
                else { session.click(startID, modifiers: modifiers) }
                reset()
            default: return event
            }
            return nil
        }

        private func updateDrag(scroll: Bool) {
            guard window != nil, let session, let startID, !session.visibleItems.isEmpty else { return }
            let location = pointer
            var point = convert(location, from: nil)
            if scroll, let scrollView = enclosingScrollView {
                let clip = scrollView.contentView
                let mouse = clip.convert(location, from: nil)
                let delta: CGFloat = mouse.y < clip.bounds.minY + 12 ? -14 : mouse.y > clip.bounds.maxY - 12 ? 14 : 0
                if delta != 0 {
                    clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta)).origin)
                    scrollView.reflectScrolledClipView(clip)
                    point = convert(location, from: nil)
                }
            }
            let items = session.visibleItems
            let row = max(0, min(items.count - 1, Int(floor(point.y / RecentSelectionSurface.rowHeight))))
            session.selectRange(from: modifiers.contains(.shift) ? session.anchor ?? startID : startID,
                                through: items[row].id, addingTo: base)
        }
    }
}
