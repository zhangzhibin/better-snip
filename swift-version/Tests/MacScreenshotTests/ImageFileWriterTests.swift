import Cocoa
import ImageIO
import XCTest
@testable import MacScreenshot

final class ImageFileWriterTests: XCTestCase {

    private func makeSolidPaletteImage(width: Int = 160, height: Int = 120) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.12, green: 0.24, blue: 0.36, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 0.6)
        ctx.fill(CGRect(x: 20, y: 20, width: 60, height: 40))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeGradientImage(width: Int = 180, height: Int = 140) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                bytes[o] = UInt8((x * 255) / max(width - 1, 1))
                bytes[o + 1] = UInt8((y * 255) / max(height - 1, 1))
                bytes[o + 2] = UInt8(((x + y) * 255) / max(width + height - 2, 1))
                bytes[o + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    func testQuantizedPNGDecodesValidlyForBothSmallPaletteAndGradientImages() throws {
        // <= 256 色带透明通道：走索引 PNG 无损路径
        let uiImage = try makeSolidPaletteImage()
        let uiPNG = try XCTUnwrap(ImageFileWriter.data(for: uiImage, format: .png, quality: 90))
        let uiSource = try XCTUnwrap(CGImageSourceCreateWithData(uiPNG as CFData, nil))
        let uiDecoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(uiSource, 0, nil))
        XCTAssertEqual(uiDecoded.width, uiImage.width)
        XCTAssertEqual(uiDecoded.height, uiImage.height)

        // > 256 色渐变图：走 Median-Cut + 查表 CRC32 + 分块 Adler32
        let gradient = try makeGradientImage()
        let gradPNG = try XCTUnwrap(ImageFileWriter.data(for: gradient, format: .png, quality: 90))
        let gradSource = try XCTUnwrap(CGImageSourceCreateWithData(gradPNG as CFData, nil))
        let gradDecoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gradSource, 0, nil))
        XCTAssertEqual(gradDecoded.width, gradient.width)
        XCTAssertEqual(gradDecoded.height, gradient.height)
    }

    func testLosslessPNGEmbedsRetinaDPIMetadata() throws {
        let image = try makeSolidPaletteImage(width: 200, height: 100)

        let data1x = try XCTUnwrap(ImageFileWriter.losslessPNG(image, scale: 1))
        let props1x = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(
            try XCTUnwrap(CGImageSourceCreateWithData(data1x as CFData, nil)), 0, nil
        ) as? [CFString: Any])
        XCTAssertEqual(props1x[kCGImagePropertyDPIWidth] as? Double ?? 0, 72.0, accuracy: 1.0)
        XCTAssertEqual(props1x[kCGImagePropertyDPIHeight] as? Double ?? 0, 72.0, accuracy: 1.0)

        let data2x = try XCTUnwrap(ImageFileWriter.losslessPNG(image, scale: 2))
        let props2x = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(
            try XCTUnwrap(CGImageSourceCreateWithData(data2x as CFData, nil)), 0, nil
        ) as? [CFString: Any])
        XCTAssertEqual(props2x[kCGImagePropertyDPIWidth] as? Double ?? 0, 144.0, accuracy: 1.0)
        XCTAssertEqual(props2x[kCGImagePropertyDPIHeight] as? Double ?? 0, 144.0, accuracy: 1.0)
    }

    func testJPEGEncodingAndQualityDifference() throws {
        let gradient = try makeGradientImage(width: 300, height: 240)
        let high = try XCTUnwrap(ImageFileWriter.data(for: gradient, format: .jpeg, quality: 95))
        let low = try XCTUnwrap(ImageFileWriter.data(for: gradient, format: .jpeg, quality: 25))

        XCTAssertGreaterThan(high.count, low.count)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(high as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(decoded.width, 300)
        XCTAssertEqual(decoded.height, 240)
    }

    func testWebPEncodingViaClibwebp() throws {
        let gradient = try makeGradientImage(width: 240, height: 180)
        let high = try XCTUnwrap(ImageFileWriter.data(for: gradient, format: .webp, quality: 95))
        let low = try XCTUnwrap(ImageFileWriter.data(for: gradient, format: .webp, quality: 20))

        XCTAssertGreaterThan(high.count, 16)
        XCTAssertEqual(String(data: high.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: high[8..<12], encoding: .ascii), "WEBP")
        XCTAssertGreaterThan(high.count, low.count)
    }

    func testClipboardPayloadSetsLogicalRetinaSize() throws {
        let image = try makeSolidPaletteImage(width: 400, height: 200)
        let payload = try XCTUnwrap(ScreenCapture.encodeClipboardPayload(image, scale: 2, highPrecision: true))

        let tiffData = try XCTUnwrap(payload.tiffData)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        XCTAssertEqual(rep.pixelsWide, 400)
        XCTAssertEqual(rep.pixelsHigh, 200)
        XCTAssertEqual(rep.size.width, 200, accuracy: 0.5)
        XCTAssertEqual(rep.size.height, 100, accuracy: 0.5)
        XCTAssertNotNil(payload.pngData)
    }

    func testClipboardPayloadMatchesFileFormatWhenHighPrecisionOff() throws {
        let image = try makeGradientImage(width: 300, height: 200)
        let highPayload = try XCTUnwrap(ScreenCapture.encodeClipboardPayload(image, scale: 2, highPrecision: true))
        let highTiffSize = try XCTUnwrap(highPayload.tiffData).count

        // PNG（默认减色）模式：不写 TIFF，写减色 PNG，且带 2x pHYs 144 DPI 元数据
        let pngPayload = try XCTUnwrap(ScreenCapture.encodeClipboardPayload(
            image, scale: 2, highPrecision: false, format: .png, quality: 90
        ))
        XCTAssertNil(pngPayload.tiffData)
        let pngData = try XCTUnwrap(pngPayload.pngData)
        XCTAssertLessThan(pngData.count, highTiffSize)
        let pngSrc = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let pngProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(pngSrc, 0, nil) as? [CFString: Any])
        XCTAssertEqual(pngProps[kCGImagePropertyDPIWidth] as? Double ?? 0, 144.0, accuracy: 1.5)

        // JPEG 模式：不写 TIFF，写 public.jpeg 且体积显著小于高精度 TIFF，带 144 DPI
        let jpegPayload = try XCTUnwrap(ScreenCapture.encodeClipboardPayload(
            image, scale: 2, highPrecision: false, format: .jpeg, quality: 80
        ))
        XCTAssertNil(jpegPayload.tiffData)
        let jpegData = try XCTUnwrap(jpegPayload.data(for: ScreenCapture.jpegPasteboardType))
        XCTAssertLessThan(jpegData.count, highTiffSize / 5)
        let jpegSrc = try XCTUnwrap(CGImageSourceCreateWithData(jpegData as CFData, nil))
        let jpegProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(jpegSrc, 0, nil) as? [CFString: Any])
        XCTAssertEqual(jpegProps[kCGImagePropertyDPIWidth] as? Double ?? 0, 144.0, accuracy: 1.5)

        // WebP 模式：不写 TIFF，写 org.webmproject.webp + 同质量 JPEG 兜底
        let webpPayload = try XCTUnwrap(ScreenCapture.encodeClipboardPayload(
            image, scale: 2, highPrecision: false, format: .webp, quality: 80
        ))
        XCTAssertNil(webpPayload.tiffData)
        XCTAssertNotNil(webpPayload.data(for: ScreenCapture.webpPasteboardType))
        XCTAssertNotNil(webpPayload.data(for: ScreenCapture.jpegPasteboardType))
    }
}
