import CameraHub
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FlowLab

/// The copy of a photo that take_photo sends back: the right size, and upright even when the
/// file is stored sideways (portrait photos are, with an orientation tag).
final class PhotoCopyTests: XCTestCase {
    func testPortraitHEICComesBackUprightAtTheAskedWidth() throws {
        // 400×300 pixels stored, tagged "rotate 90°": a 300×400 portrait photo.
        let file = try Self.photo(width: 400, height: 300, orientation: 6, type: .heic)
        let copy = try XCTUnwrap(CameraDevice.resizedJPEG(file, width: 150))
        XCTAssertEqual(copy.fullWidth, 300)
        XCTAssertEqual(copy.fullHeight, 400)
        XCTAssertEqual(copy.width, 150)
        XCTAssertEqual(copy.height, 200)
        XCTAssertEqual(Array(copy.jpeg.prefix(2)), [0xFF, 0xD8], "a JPEG")
    }

    func testNeverUpscales() throws {
        let file = try Self.photo(width: 320, height: 240, orientation: 1, type: .jpeg)
        let copy = try XCTUnwrap(CameraDevice.resizedJPEG(file, width: 2048))
        XCTAssertEqual(copy.width, 320)
        XCTAssertEqual(copy.height, 240)
    }

    private static func photo(width: Int, height: Int, orientation: Int, type: UTType) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}
