import XCTest
@testable import FileWeaveMacKit

final class MenuBarIconTests: XCTestCase {
    func testConnectionStatesKeepTheirOwnMarkers() {
        let ready = LinkState.ready(SourceInfo(name: "Phone", detail: "test"))
        XCTAssertEqual(MenuBarIcon.status(link: ready, bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: false), .connected)
        XCTAssertEqual(MenuBarIcon.status(link: .noDevice, bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: false), .standby)
        XCTAssertEqual(MenuBarIcon.status(link: .reconnecting, bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: false), .reconnecting)
        XCTAssertEqual(MenuBarIcon.status(link: ready, bridge: .recovering,
                                          awaitingApproval: false, hasActiveTask: false), .reconnecting)
    }

    func testAuthenticatedPhoneStaysConnectedWhenAFeatureFails() {
        XCTAssertEqual(MenuBarIcon.status(link: .noDevice, bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: false, phoneConnected: true), .connected)
        XCTAssertEqual(MenuBarIcon.status(link: .failed("File sharing failed"), bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: false, phoneConnected: true), .connected)
    }

    func testActionAndWorkTakePriorityOverConnection() {
        XCTAssertEqual(MenuBarIcon.status(link: .noDevice, bridge: .ready,
                                          awaitingApproval: false, hasActiveTask: true), .working)
        XCTAssertEqual(MenuBarIcon.status(link: .reconnecting, bridge: .ready,
                                          awaitingApproval: true, hasActiveTask: true), .attention)
        XCTAssertEqual(MenuBarIcon.status(link: .noDevice, bridge: .discoveryFailed,
                                          awaitingApproval: false, hasActiveTask: true), .attention)
    }

    func testEveryStatusKeepsCompactIconSize() {
        for status in MenuBarIcon.Status.allCases {
            XCTAssertEqual(MenuBarIcon.image(status: status).size, NSSize(width: 18, height: 18))
        }
    }

    func testMarkersRenderAsDistinctImages() {
        let statuses = MenuBarIcon.Status.allCases
        let images = statuses.compactMap { MenuBarIcon.image(status: $0).tiffRepresentation }
        XCTAssertEqual(images.count, statuses.count)
        XCTAssertEqual(Set(images).count, statuses.count)
    }

    func testEveryStatusCutsThroughTheFillWithSpaceAroundTheCutout() throws {
        let standby = try bitmap(for: MenuBarIcon.image(status: .standby))
        let scale = max(1, standby.pixelsWide / 18)
        for status in MenuBarIcon.Status.allCases where status != .standby {
            let marker = try bitmap(for: MenuBarIcon.image(status: status))
            var clearPixels = 0
            for y in 0..<standby.pixelsHigh {
                for x in 0..<standby.pixelsWide {
                    let fill = try XCTUnwrap(standby.colorAt(x: x, y: y)).alphaComponent
                    let alpha = try XCTUnwrap(marker.colorAt(x: x, y: y)).alphaComponent
                    XCTAssertLessThanOrEqual(alpha, fill + 0.01)
                    guard fill - alpha > 0.1 else { continue }
                    if alpha < 0.05 { clearPixels += 1 }
                    // At least one point of solid folder surrounds every changed pixel.
                    for (dx, dy) in [(-scale, 0), (scale, 0), (0, -scale), (0, scale)] {
                        XCTAssertGreaterThan(try XCTUnwrap(standby.colorAt(x: x + dx, y: y + dy)).alphaComponent, 0.95)
                    }
                }
            }
            XCTAssertGreaterThan(clearPixels, 0, "Expected a transparent cutout for \(status)")
        }
    }

    private func bitmap(for icon: NSImage) throws -> NSBitmapImageRep {
        let width = Int(icon.size.width * 2)
        let height = Int(icon.size.height * 2)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        icon.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1)
        return bitmap
    }

    func testMotionOnlyRunsWhileConnectingOrWorking() {
        XCTAssertNil(MenuBarIcon.motion(for: .standby, reduceMotion: false))
        XCTAssertNil(MenuBarIcon.motion(for: .attention, reduceMotion: false))
        XCTAssertNil(MenuBarIcon.motion(for: .connected, reduceMotion: false))
        XCTAssertEqual(MenuBarIcon.motion(for: .reconnecting, reduceMotion: false), .connecting)
        XCTAssertEqual(MenuBarIcon.motion(for: .working, reduceMotion: false), .working)
        for status in MenuBarIcon.Status.allCases {
            XCTAssertNil(MenuBarIcon.motion(for: status, reduceMotion: true))
        }
    }

    func testAnimationFramesKeepTheSameTemplateSize() {
        for motion: MenuBarIcon.Motion in [.connecting, .working] {
            let frames = MenuBarIcon.frames(for: motion)
            XCTAssertTrue(frames.allSatisfy { $0.size == NSSize(width: 18, height: 18) && $0.isTemplate })
            XCTAssertNotEqual(frames[0].tiffRepresentation, frames[1].tiffRepresentation)
        }
    }
}
