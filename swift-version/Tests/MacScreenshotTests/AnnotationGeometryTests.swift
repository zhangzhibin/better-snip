import Cocoa
import XCTest
@testable import MacScreenshot

final class AnnotationGeometryTests: XCTestCase {

    func testResizeFromSnapshotHasZeroCumulativeDrift() {
        let arrow = Annotation(tool: .arrow, color: .systemRed, lineWidth: 5)
        arrow.startPoint = NSPoint(x: 20, y: 30)
        arrow.endPoint = NSPoint(x: 120, y: 150)

        let snapshot = arrow.makeResizeSnapshot()
        let target = NSRect(x: 40, y: 50, width: 220, height: 180)

        // 模拟拖拽过程中连续 50 次 mouseDragged，不应产生 lineWidth 累乘漂移
        for _ in 0..<50 {
            arrow.resize(from: snapshot, to: target)
        }

        XCTAssertEqual(arrow.frame.minX, target.minX, accuracy: 0.01)
        XCTAssertEqual(arrow.frame.minY, target.minY, accuracy: 0.01)
        XCTAssertEqual(arrow.frame.width, target.width, accuracy: 0.01)
        XCTAssertEqual(arrow.frame.height, target.height, accuracy: 0.01)
    }

    func testResizeFreehandPreservesRelativePoints() {
        let freehand = Annotation(tool: .freehand, color: .systemBlue, lineWidth: 2.5)
        freehand.points = [
            NSPoint(x: 10, y: 10),
            NSPoint(x: 60, y: 35),
            NSPoint(x: 110, y: 60),
        ]
        let snapshot = freehand.makeResizeSnapshot()
        let target = NSRect(x: 50, y: 50, width: 205, height: 105)
        freehand.resize(from: snapshot, to: target)

        XCTAssertEqual(freehand.frame.minX, target.minX, accuracy: 0.01)
        XCTAssertEqual(freehand.frame.minY, target.minY, accuracy: 0.01)
        XCTAssertEqual(freehand.frame.width, target.width, accuracy: 0.01)
        XCTAssertEqual(freehand.frame.height, target.height, accuracy: 0.01)
        // 中点仍落在首尾连线中点
        XCTAssertEqual(freehand.points[1].x, (freehand.points[0].x + freehand.points[2].x) / 2, accuracy: 0.01)
        XCTAssertEqual(freehand.points[1].y, (freehand.points[0].y + freehand.points[2].y) / 2, accuracy: 0.01)
    }

    func testResizeHorizontalAndVerticalLinesDoNotProduceNaN() {
        let hLine = Annotation(tool: .line, color: .systemGreen, lineWidth: 2.5)
        hLine.startPoint = NSPoint(x: 10, y: 80)
        hLine.endPoint = NSPoint(x: 110, y: 80)
        hLine.resize(from: hLine.makeResizeSnapshot(), to: NSRect(x: 20, y: 40, width: 200, height: 60))
        XCTAssertTrue(hLine.startPoint.x.isFinite && hLine.startPoint.y.isFinite)
        XCTAssertTrue(hLine.endPoint.x.isFinite && hLine.endPoint.y.isFinite)

        let vLine = Annotation(tool: .line, color: .systemGreen, lineWidth: 2.5)
        vLine.startPoint = NSPoint(x: 50, y: 10)
        vLine.endPoint = NSPoint(x: 50, y: 150)
        vLine.resize(from: vLine.makeResizeSnapshot(), to: NSRect(x: 30, y: 20, width: 40, height: 200))
        XCTAssertTrue(vLine.startPoint.x.isFinite && vLine.startPoint.y.isFinite)
        XCTAssertTrue(vLine.endPoint.x.isFinite && vLine.endPoint.y.isFinite)
    }

    func testSupportsResizeHandlesExcludesTextAndCrop() {
        XCTAssertFalse(Annotation(tool: .text, color: .black, lineWidth: 2).supportsResizeHandles)
        XCTAssertFalse(Annotation(tool: .crop, color: .black, lineWidth: 2).supportsResizeHandles)
        for tool in [AnnotationTool.arrow, .rect, .ellipse, .line, .freehand, .mosaic] {
            XCTAssertTrue(Annotation(tool: tool, color: .black, lineWidth: 2).supportsResizeHandles)
        }
    }

    func testHitTestForShapesLinesAndText() {
        // Rect: 命中边框，不命中大矩形中心
        let rect = Annotation(tool: .rect, color: .systemRed, lineWidth: 2.5)
        rect.startPoint = NSPoint(x: 0, y: 0)
        rect.endPoint = NSPoint(x: 200, y: 200)
        XCTAssertTrue(rect.hitTest(point: NSPoint(x: 100, y: 2)))
        XCTAssertFalse(rect.hitTest(point: NSPoint(x: 100, y: 100)))
        XCTAssertFalse(rect.hitTest(point: NSPoint(x: 250, y: 100)))

        // Ellipse: 命中轮廓，不命中大椭圆中心
        let ellipse = Annotation(tool: .ellipse, color: .systemBlue, lineWidth: 2.5)
        ellipse.startPoint = NSPoint(x: 0, y: 0)
        ellipse.endPoint = NSPoint(x: 200, y: 200)
        XCTAssertTrue(ellipse.hitTest(point: NSPoint(x: 200, y: 100)))
        XCTAssertFalse(ellipse.hitTest(point: NSPoint(x: 100, y: 100)))
        XCTAssertFalse(ellipse.hitTest(point: NSPoint(x: 5, y: 5))) // 外接矩形角点不在椭圆上

        // Arrow: 命中线段附近，不命中远处
        let arrow = Annotation(tool: .arrow, color: .systemRed, lineWidth: 2.5)
        arrow.startPoint = NSPoint(x: 0, y: 0)
        arrow.endPoint = NSPoint(x: 100, y: 100)
        XCTAssertTrue(arrow.hitTest(point: NSPoint(x: 50, y: 52)))
        XCTAssertFalse(arrow.hitTest(point: NSPoint(x: 50, y: 10)))

        // Text: 命中文字框内
        let text = Annotation(tool: .text, color: .white, lineWidth: 2)
        text.startPoint = NSPoint(x: 40, y: 40)
        text.text = "Hello Simple Snip"
        XCTAssertTrue(text.hitTest(point: NSPoint(x: 60, y: 48)))
        XCTAssertFalse(text.hitTest(point: NSPoint(x: 300, y: 300)))
    }

    func testMoveShiftsAllAnnotationTypes() {
        let rect = Annotation(tool: .rect, color: .systemRed, lineWidth: 2)
        rect.startPoint = NSPoint(x: 10, y: 20)
        rect.endPoint = NSPoint(x: 60, y: 80)
        rect.move(by: NSSize(width: 15, height: -5))
        XCTAssertEqual(rect.startPoint, NSPoint(x: 25, y: 15))
        XCTAssertEqual(rect.endPoint, NSPoint(x: 75, y: 75))

        let freehand = Annotation(tool: .freehand, color: .systemRed, lineWidth: 2)
        freehand.points = [NSPoint(x: 5, y: 5), NSPoint(x: 25, y: 35)]
        freehand.move(by: NSSize(width: -5, height: 10))
        XCTAssertEqual(freehand.points, [NSPoint(x: 0, y: 15), NSPoint(x: 20, y: 45)])
    }

    func testRendererPreservesDisplayP3ColorSpaceAndDrawsPixels() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let width = 200, height = 120
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let base = try XCTUnwrap(ctx.makeImage())

        // 无标注时直接返回原图
        let untouched = try XCTUnwrap(AnnotationRenderer.renderComposite(
            baseImage: base,
            annotations: [],
            canvasSize: NSSize(width: 100, height: 60)
        ))
        XCTAssertTrue(untouched === base)

        // 添加红色矩形标注并按 2x Retina 合成
        let rect = Annotation(tool: .rect, color: .systemRed, lineWidth: 4)
        rect.startPoint = NSPoint(x: 10, y: 10)
        rect.endPoint = NSPoint(x: 90, y: 50)
        let composite = try XCTUnwrap(AnnotationRenderer.renderComposite(
            baseImage: base,
            annotations: [rect],
            canvasSize: NSSize(width: 100, height: 60)
        ))

        XCTAssertEqual(composite.width, width)
        XCTAssertEqual(composite.height, height)
        XCTAssertEqual(composite.colorSpace?.name, CGColorSpace.displayP3)

        // 验证边框位置像素已被着色（(10pt, 10pt) 在 2x 下对应像素 (20, 20)）
        let pixel = try samplePixel(in: composite, x: 20, y: 20)
        XCTAssertGreaterThan(pixel.r, 150, "Expected red annotation stroke at (20, 20)")
    }

    private func samplePixel(in image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (y * image.width + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }
}
