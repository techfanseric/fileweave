import AppKit

// The original menu bar folder used launcher_icon_monochrome.xml.
// Copyright (c) 2022 Hai Zhang <dreaming.in.code.zh@gmail.com>. All Rights Reserved.

public enum MenuBarIcon {
    public enum Status: CaseIterable {
        case standby, reconnecting, connected, working, attention

        public var title: String {
            switch self {
            case .standby: return L("待机，等待手机连接")
            case .reconnecting: return L("正在连接")
            case .connected: return L("已连接")
            case .working: return L("任务进行中")
            case .attention: return L("需要处理")
            }
        }

        public var accessibilityLabel: String { "FileWeave · \(title)" }
    }

    public enum Motion: Sendable {
        case connecting, working
    }

    public static func status(link: LinkState, bridge: BridgeAvailability, awaitingApproval: Bool,
                              hasActiveTask: Bool, phoneConnected: Bool = false) -> Status {
        if awaitingApproval || bridge == .discoveryFailed { return .attention }
        if hasActiveTask { return .working }
        if bridge == .starting || bridge == .recovering { return .reconnecting }
        if phoneConnected { return .connected }
        switch link {
        case .checking, .reconnecting: return .reconnecting
        case .ready: return .connected
        case .noDevice: return .standby
        case .failed: return .attention
        }
    }

    public static func motion(for status: Status, reduceMotion: Bool) -> Motion? {
        guard !reduceMotion else { return nil }
        switch status {
        case .reconnecting: return .connecting
        case .working: return .working
        case .standby, .connected, .attention: return nil
        }
    }

    public static func frames(for motion: Motion) -> [NSImage] {
        switch motion {
        case .connecting:
            return (0..<20).map { draw(.reconnecting, phase: CGFloat($0) / 20) }
        case .working:
            return (0..<20).map { draw(.working, phase: CGFloat($0) / 20) }
        }
    }

    public static func image(status: Status) -> NSImage {
        draw(status, phase: 0)
    }

    private static func draw(_ status: Status, phase: CGFloat) -> NSImage {
        let canvasSide: CGFloat = 18
        let artworkScale: CGFloat = 1.08
        let offset = (1 - artworkScale) * canvasSide / 2
        let image = NSImage(size: NSSize(width: canvasSide, height: canvasSide), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: offset, y: offset)
            context.scaleBy(x: artworkScale, y: artworkScale)
            // Erase only this icon's ink so the cutouts show the real menu bar background.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            NSColor.black.set()
            drawFolder()
            context.setBlendMode(.destinationOut)
            drawStatus(status, phase: phase)
            context.endTransparencyLayer()
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = status.accessibilityLabel
        return image
    }

    private static func drawFolder() {
        let folder = NSBezierPath()
        folder.move(to: CGPoint(x: 2.95, y: 2.6))
        folder.line(to: CGPoint(x: 6.4, y: 2.6))
        folder.curve(to: CGPoint(x: 7.88, y: 3.23), controlPoint1: CGPoint(x: 6.95, y: 2.6),
                     controlPoint2: CGPoint(x: 7.48, y: 2.83))
        folder.line(to: CGPoint(x: 9.35, y: 4.7))
        folder.line(to: CGPoint(x: 15.05, y: 4.7))
        folder.curve(to: CGPoint(x: 17.05, y: 6.7), controlPoint1: CGPoint(x: 16.16, y: 4.7),
                     controlPoint2: CGPoint(x: 17.05, y: 5.59))
        folder.line(to: CGPoint(x: 17.05, y: 13.25))
        folder.curve(to: CGPoint(x: 15.05, y: 15.25), controlPoint1: CGPoint(x: 17.05, y: 14.36),
                     controlPoint2: CGPoint(x: 16.16, y: 15.25))
        folder.line(to: CGPoint(x: 2.95, y: 15.25))
        folder.curve(to: CGPoint(x: 0.95, y: 13.25), controlPoint1: CGPoint(x: 1.84, y: 15.25),
                     controlPoint2: CGPoint(x: 0.95, y: 14.36))
        folder.line(to: CGPoint(x: 0.95, y: 4.6))
        folder.curve(to: CGPoint(x: 2.95, y: 2.6), controlPoint1: CGPoint(x: 0.95, y: 3.49),
                     controlPoint2: CGPoint(x: 1.84, y: 2.6))
        folder.close()
        folder.fill()
    }

    private static func drawStatus(_ status: Status, phase: CGFloat) {
        let center = CGPoint(x: 9.0, y: 10.1)
        let mark = stroke(width: 1.45)
        switch status {
        case .standby:
            return
        case .reconnecting:
            let angle = 35 + 360 * phase
            mark.appendArc(withCenter: center, radius: 2.35, startAngle: angle, endAngle: angle + 265)
        case .connected:
            drawAndroidRobot()
            return
        case .working:
            mark.lineWidth = 1.22
            let offset = 0.45 * sin(phase * 2 * .pi)
            addArrow(to: mark, center: CGPoint(x: center.x + offset, y: 8.6), direction: 1)
            addArrow(to: mark, center: CGPoint(x: center.x - offset, y: 11.65), direction: -1)
        case .attention:
            mark.move(to: CGPoint(x: center.x, y: 7.9))
            mark.line(to: CGPoint(x: center.x, y: 10.4))
            NSBezierPath(ovalIn: CGRect(x: center.x - 0.78, y: 11.95, width: 1.56, height: 1.56)).fill()
        }
        mark.stroke()
    }

    private static func drawAndroidRobot() {
        let antennae = stroke(width: 0.85)
        antennae.move(to: CGPoint(x: 6.58, y: 7.03))
        antennae.line(to: CGPoint(x: 7.43, y: 8.55))
        antennae.move(to: CGPoint(x: 11.42, y: 7.03))
        antennae.line(to: CGPoint(x: 10.57, y: 8.55))
        antennae.stroke()

        let head = NSBezierPath()
        head.move(to: CGPoint(x: 5.5, y: 11.2))
        head.curve(to: CGPoint(x: 9, y: 8.0), controlPoint1: CGPoint(x: 5.57, y: 9.36),
                   controlPoint2: CGPoint(x: 7.12, y: 8.0))
        head.curve(to: CGPoint(x: 12.5, y: 11.2), controlPoint1: CGPoint(x: 10.88, y: 8.0),
                   controlPoint2: CGPoint(x: 12.43, y: 9.36))
        head.close()
        // Keep the eye dots in the folder fill while cutting out the robot.
        head.windingRule = .evenOdd
        head.appendOval(in: CGRect(x: 6.91, y: 9.43, width: 1.04, height: 1.04))
        head.appendOval(in: CGRect(x: 10.05, y: 9.43, width: 1.04, height: 1.04))
        head.fill()

        NSBezierPath(roundedRect: CGRect(x: 6.15, y: 11.95, width: 5.7, height: 1.43),
                     xRadius: 0.55, yRadius: 0.55).fill()
    }

    private static func stroke(width: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }

    private static func addArrow(to path: NSBezierPath, center: CGPoint, direction: CGFloat) {
        let tip = center.x + direction * 2.75
        let tail = center.x - direction * 2.75
        let shoulder = tip - direction * 1.35
        path.move(to: CGPoint(x: tail, y: center.y))
        path.line(to: CGPoint(x: tip, y: center.y))
        path.move(to: CGPoint(x: shoulder, y: center.y - 1.15))
        path.line(to: CGPoint(x: tip, y: center.y))
        path.line(to: CGPoint(x: shoulder, y: center.y + 1.15))
    }
}
