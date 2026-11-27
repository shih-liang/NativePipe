import AppKit
import NativePipeProtocol
import XCTest

@MainActor
final class ApplicationIconRenderingTests: XCTestCase {
    func testAppKitRendersOriginalSVGAndRasterPNG() throws {
        let svg = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 128 128">
          <rect x="32" y="32" width="64" height="64" fill="#ff0000"/>
        </svg>
        """.utf8)
        let application = GuestApplication(id: "vector.desktop", name: "Vector", iconData: svg)
        // VMHost, RemoteHost, manager and launcher all use this AppKit initializer.
        let image = try XCTUnwrap(application.iconData.flatMap(NSImage.init(data:)))
        XCTAssertEqual(image.size, NSSize(width: 64, height: 64))
        let pixels = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        XCTAssertEqual(pixels.pixelsWide, 64)
        XCTAssertEqual(pixels.pixelsHigh, 64)
        let center = try XCTUnwrap(pixels.colorAt(x: 32, y: 32))
        XCTAssertGreaterThan(center.redComponent, 0.95)
        XCTAssertLessThan(center.greenComponent, 0.05)
        XCTAssertLessThan(center.blueComponent, 0.05)
        XCTAssertLessThan(try XCTUnwrap(pixels.colorAt(x: 0, y: 0)).alphaComponent, 0.05)
        let png = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
        XCTAssertNotNil(NSImage(data: png))
        XCTAssertNil(NSImage(data: Data("not an image".utf8)))
    }
}
