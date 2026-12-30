import Carbon
import Cocoa
import XCTest
@testable import MacScreenshot

final class PreferencesAndCaptureMathTests: XCTestCase {

    override func tearDown() {
        AppPreferences.restoreDefaults()
        super.tearDown()
    }

    func testSaveDestinationOptionSwap() {
        XCTAssertEqual(SaveDestination.clipboard.resolving(optionHeld: false), .clipboard)
        XCTAssertEqual(SaveDestination.clipboard.resolving(optionHeld: true), .file)
        XCTAssertEqual(SaveDestination.file.resolving(optionHeld: false), .file)
        XCTAssertEqual(SaveDestination.file.resolving(optionHeld: true), .clipboard)
        XCTAssertEqual(SaveDestination.both.resolving(optionHeld: false), .both)
        XCTAssertEqual(SaveDestination.both.resolving(optionHeld: true), .both)
    }

    func testImageFileFormatMetadata() {
        XCTAssertFalse(ImageFileFormat.png.usesQuality)
        XCTAssertFalse(ImageFileFormat.losslessPng.usesQuality)
        XCTAssertTrue(ImageFileFormat.jpeg.usesQuality)
        XCTAssertTrue(ImageFileFormat.webp.usesQuality)

        XCTAssertEqual(ImageFileFormat.png.fileExtension, "png")
        XCTAssertEqual(ImageFileFormat.losslessPng.fileExtension, "png")
        XCTAssertEqual(ImageFileFormat.jpeg.fileExtension, "jpg")
        XCTAssertEqual(ImageFileFormat.webp.fileExtension, "webp")
    }

    func testPreferencesQualityClampingAndShortcutDisplay() {
        AppPreferences.restoreDefaults()
        XCTAssertEqual(AppPreferences.imageQuality, 90)
        XCTAssertEqual(AppPreferences.shortcutDisplay(), "⌥⌘C")

        AppPreferences.imageQuality = 150
        XCTAssertEqual(AppPreferences.imageQuality, 100)
        AppPreferences.imageQuality = -5
        XCTAssertEqual(AppPreferences.imageQuality, 1)

        AppPreferences.hotkeyModifiers = [.control, .shift, .option, .command]
        AppPreferences.hotkeyCharacter = "a"
        XCTAssertEqual(AppPreferences.shortcutDisplay(), "⌃⌥⇧⌘A")
        let carbon = AppPreferences.carbonHotkeyModifiers
        XCTAssertNotEqual(carbon & UInt32(cmdKey), 0)
        XCTAssertNotEqual(carbon & UInt32(shiftKey), 0)
        XCTAssertNotEqual(carbon & UInt32(optionKey), 0)
        XCTAssertNotEqual(carbon & UInt32(controlKey), 0)

        AppPreferences.clearHotkey()
        XCTAssertFalse(AppPreferences.isHotkeyEnabled)
        XCTAssertEqual(AppPreferences.shortcutDisplay(), "None")

        // 剪贴板高精度选项默认关闭，开启后可持久化，恢复默认后回到关闭
        XCTAssertFalse(AppPreferences.clipboardHighPrecision)
        AppPreferences.clipboardHighPrecision = true
        XCTAssertTrue(AppPreferences.clipboardHighPrecision)
        AppPreferences.restoreDefaults()
        XCTAssertFalse(AppPreferences.clipboardHighPrecision)
    }

    func testScreenCaptureCropImageRetinaAndMinimumGuard() throws {
        let width = 400, height = 300
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let full = try XCTUnwrap(ctx.makeImage())

        // 2x Retina 下 50x40pt 裁剪为 100x80px
        let cropped = try XCTUnwrap(ScreenCapture.cropImage(
            full,
            rect: CGRect(x: 10, y: 20, width: 50, height: 40),
            scale: 2
        ))
        XCTAssertEqual(cropped.width, 100)
        XCTAssertEqual(cropped.height, 80)

        // 小于 2px 的无效选区返回 nil
        XCTAssertNil(ScreenCapture.cropImage(full, rect: CGRect(x: 10, y: 10, width: 0.5, height: 0.5), scale: 2))
    }

    func testWindowPickerQuartzAppKitCoordinateRoundTrip() {
        guard !NSScreen.screens.isEmpty else { return }
        let original = CGRect(x: 120, y: 80, width: 640, height: 480)
        let appKit = WindowPicker.quartzToAppKit(rect: original)
        let topLeftQuartz = WindowPicker.appKitToQuartz(point: NSPoint(x: appKit.minX, y: appKit.maxY))

        XCTAssertEqual(topLeftQuartz.x, original.origin.x, accuracy: 0.01)
        XCTAssertEqual(topLeftQuartz.y, original.origin.y, accuracy: 0.01)
        XCTAssertEqual(appKit.width, original.width, accuracy: 0.01)
        XCTAssertEqual(appKit.height, original.height, accuracy: 0.01)
    }

    func testSaveImageWritesUniqueFilesForSameTimestamp() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimpleSnipTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        AppPreferences.restoreDefaults()
        AppPreferences.imageFormat = .png

        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 320,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        let img = try XCTUnwrap(ctx.makeImage())

        let first = try XCTUnwrap(ScreenCapture.saveImage(img, to: tempDir))
        let second = try XCTUnwrap(ScreenCapture.saveImage(img, to: tempDir))
        XCTAssertNotEqual(first.path, second.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(first.pathExtension, "png")
    }
}
