import Cocoa
import XCTest
@testable import MacScreenshot

final class AnnotationCanvasTests: XCTestCase {

    private func makeTestImage(width: Int = 400, height: Int = 300) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // 四个象限涂不同颜色，方便验证马赛克没有错位或拉伸
        ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0.2, green: 0.8, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: width / 2, y: height / 2, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0.2, green: 0.3, blue: 0.9, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0.95, green: 0.85, blue: 0.1, alpha: 1)
        ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height / 2))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testMosaicClampsToEdgesWithoutStretching() throws {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        canvas.backgroundImage = try makeTestImage(width: 400, height: 300)

        // 从左上角 (0, 0) 涂抹，brushWidth/2 会超出图像左上边界 [-14, -14]
        let topLeftMosaic = Annotation(tool: .mosaic, color: .black, lineWidth: 2.5)
        topLeftMosaic.brushWidth = 28
        topLeftMosaic.points = [NSPoint(x: 0, y: 0), NSPoint(x: 30, y: 20)]
        canvas.generateMosaicImage(for: topLeftMosaic)

        let generated = try XCTUnwrap(topLeftMosaic.mosaicImage)
        // 生成图的像素宽高应与 annotation.frame * scale(2x) 匹配
        XCTAssertEqual(generated.width, Int((topLeftMosaic.frame.width * 2).rounded()), accuracy: 2)
        XCTAssertEqual(generated.height, Int((topLeftMosaic.frame.height * 2).rounded()), accuracy: 2)

        // 贴右下角涂抹同样不应越界崩溃或拉伸
        let bottomRightMosaic = Annotation(tool: .mosaic, color: .black, lineWidth: 2.5)
        bottomRightMosaic.brushWidth = 28
        bottomRightMosaic.points = [NSPoint(x: 180, y: 140), NSPoint(x: 200, y: 150)]
        canvas.generateMosaicImage(for: bottomRightMosaic)
        XCTAssertNotNil(bottomRightMosaic.mosaicImage)
    }

    func testResizedFrameClampsLeftAndTopHandlesWithoutPushingOppositeEdge() {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let original = NSRect(x: 100, y: 100, width: 80, height: 60)

        // 拖左上角手柄越过右下角 (250, 250)，右边界 maxX=180 和底边界 maxY=160 不得被向右/向下推动
        let clampedTopLeft = canvas.resizedFrame(original: original, handle: .topLeft, currentPoint: NSPoint(x: 250, y: 250))
        XCTAssertEqual(clampedTopLeft.maxX, original.maxX, accuracy: 0.01)
        XCTAssertEqual(clampedTopLeft.maxY, original.maxY, accuracy: 0.01)
        XCTAssertEqual(clampedTopLeft.width, 10, accuracy: 0.01)
        XCTAssertEqual(clampedTopLeft.height, 10, accuracy: 0.01)

        // 拖左侧中间手柄越过右边界
        let clampedLeft = canvas.resizedFrame(original: original, handle: .middleLeft, currentPoint: NSPoint(x: 300, y: 120))
        XCTAssertEqual(clampedLeft.maxX, original.maxX, accuracy: 0.01)
        XCTAssertEqual(clampedLeft.width, 10, accuracy: 0.01)
    }

    func testPerPropertyStyleUpdateDoesNotOverwriteOtherProperties() {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let existing = Annotation(tool: .rect, color: .systemBlue, lineWidth: 5)
        existing.dashPattern = [8, 4]
        canvas.annotations = [existing]

        // 画布当前默认值不同
        canvas.currentColor = .systemRed
        canvas.currentLineWidth = 1
        canvas.currentDashPattern = []

        canvas.selectAnnotation(existing)

        // 仅修改颜色时，原有线宽 5 和虚线 [8, 4] 必须保持不变
        canvas.applyColor(.systemYellow)
        XCTAssertEqual(existing.color, .systemYellow)
        XCTAssertEqual(existing.lineWidth, 5)
        XCTAssertEqual(existing.dashPattern, [8, 4])

        // 仅修改线宽时，颜色与虚线保持不变
        canvas.applyLineWidth(2.5)
        XCTAssertEqual(existing.color, .systemYellow)
        XCTAssertEqual(existing.lineWidth, 2.5)
        XCTAssertEqual(existing.dashPattern, [8, 4])

        // 仅修改虚线时，颜色与线宽保持不变
        canvas.applyDashPattern([2, 4])
        XCTAssertEqual(existing.color, .systemYellow)
        XCTAssertEqual(existing.lineWidth, 2.5)
        XCTAssertEqual(existing.dashPattern, [2, 4])
    }

    func testBuildFontSupportsBoldAndItalicAcrossAllFamilies() {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        canvas.currentFontSize = 24
        canvas.isBold = true
        canvas.isItalic = true

        for family in ["system", "mono", "serif"] {
            canvas.currentFontName = family
            let font = canvas.buildFont()
            let traits = NSFontManager.shared.traits(of: font)
            XCTAssertEqual(font.pointSize, 24, accuracy: 0.1)
            XCTAssertTrue(traits.contains(.boldFontMask), "Expected bold trait for family \(family)")
            XCTAssertTrue(traits.contains(.italicFontMask), "Expected italic trait for family \(family)")
        }
    }

    func testUndoAndDeleteSelectedAnnotation() {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let a1 = Annotation(tool: .rect, color: .systemRed, lineWidth: 2)
        let a2 = Annotation(tool: .arrow, color: .systemBlue, lineWidth: 2)
        canvas.annotations = [a1, a2]

        XCTAssertTrue(canvas.canUndo)

        var notifiedSelection: Annotation?
        canvas.onSelectionChanged = { notifiedSelection = $0 }
        canvas.selectAnnotation(a1)
        XCTAssertTrue(notifiedSelection === a1)

        XCTAssertTrue(canvas.deleteSelectedAnnotation())
        XCTAssertEqual(canvas.annotations.count, 1)
        XCTAssertTrue(canvas.annotations.first === a2)
        XCTAssertNil(notifiedSelection)

        canvas.undo()
        XCTAssertTrue(canvas.annotations.isEmpty)
        XCTAssertFalse(canvas.canUndo)
    }
}
