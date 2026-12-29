import CoreGraphics
import EmailCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// 图片翻译契约（译文图源 scheme 编解码与像素尺寸初筛）的单元测试。
///
/// 悬浮胶囊的渲染、真实盒尺寸过滤与原位切换由 `make check-image-badge` 在真实 WebKit 中验证。
final class ImageTranslationOverlayTests: XCTestCase {

    private let cid = "image001.jpg@01DC1234ABCD"
    private let remoteURL = "https://cdn.example/pic.png?w=600&h=400"

    func testOutputURLRoundTripForContentID() throws {
        let encoded = ImageTranslationOverlay.outputURLString(forKey: cid)
        XCTAssertTrue(encoded.hasPrefix("\(ImageTranslationOverlay.outputScheme)://"))
        let url = try XCTUnwrap(URL(string: encoded))
        XCTAssertEqual(ImageTranslationOverlay.contentID(fromOutputURL: url), cid)
    }

    func testOutputURLRoundTripForRemoteURLWithQuery() throws {
        let encoded = ImageTranslationOverlay.outputURLString(forKey: remoteURL)
        XCTAssertEqual(
            encoded,
            "mailingo-imgout://https%3A%2F%2Fcdn.example%2Fpic.png%3Fw%3D600%26h%3D400"
        )
        let url = try XCTUnwrap(URL(string: encoded))
        XCTAssertEqual(ImageTranslationOverlay.contentID(fromOutputURL: url), remoteURL)
    }

    func testContentIDStripsTrailingQueryAndRejectsWrongScheme() throws {
        let withQuery = try XCTUnwrap(URL(string: "mailingo-imgout://banner%40mail?v=2"))
        XCTAssertEqual(ImageTranslationOverlay.contentID(fromOutputURL: withQuery), "banner@mail")

        let wrongScheme = try XCTUnwrap(URL(string: "mailingo-cid://banner%40mail"))
        XCTAssertNil(ImageTranslationOverlay.contentID(fromOutputURL: wrongScheme))

        let emptyHost = try XCTUnwrap(URL(string: "mailingo-imgout://"))
        XCTAssertNil(ImageTranslationOverlay.contentID(fromOutputURL: emptyHost))
    }

    func testIsLikelyTranslatableFiltersSmallIconsAndNarrowLogos() {
        XCTAssertFalse(ImageTranslationOverlay.isLikelyTranslatable(width: 1, height: 1))
        XCTAssertFalse(ImageTranslationOverlay.isLikelyTranslatable(width: 20, height: 20))
        XCTAssertFalse(ImageTranslationOverlay.isLikelyTranslatable(width: 40, height: 40))
        XCTAssertFalse(ImageTranslationOverlay.isLikelyTranslatable(width: 100, height: 10))
        XCTAssertFalse(
            ImageTranslationOverlay.isLikelyTranslatable(width: 202, height: 73),
            "签名 Logo（如 202×73）不应作为可翻译图片"
        )
        XCTAssertTrue(ImageTranslationOverlay.isLikelyTranslatable(width: 180, height: 120))
        XCTAssertTrue(ImageTranslationOverlay.isLikelyTranslatable(width: 800, height: 1200))
    }

    func testIsTranslatableImageInspectsRealImageData() throws {
        let smallIcon = try makePNG(width: 24, height: 24)
        let narrowLogo = try makePNG(width: 200, height: 60)
        let poster = try makePNG(width: 320, height: 200)

        XCTAssertFalse(ImageTranslationOverlay.isTranslatableImage(data: Data()))
        XCTAssertFalse(ImageTranslationOverlay.isTranslatableImage(data: smallIcon))
        XCTAssertFalse(ImageTranslationOverlay.isTranslatableImage(data: narrowLogo))
        XCTAssertTrue(ImageTranslationOverlay.isTranslatableImage(data: poster))
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "ImageTranslationOverlayTests", code: 1)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ImageTranslationOverlayTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ImageTranslationOverlayTests", code: 3)
        }
        return data as Data
    }
}
