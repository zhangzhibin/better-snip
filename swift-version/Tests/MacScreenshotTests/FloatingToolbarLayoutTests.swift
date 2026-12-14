import Cocoa
import XCTest
@testable import MacScreenshot

final class FloatingToolbarLayoutTests: XCTestCase {

    private let screenBounds = NSRect(x: 0, y: 0, width: 1440, height: 900)

    func testLayoutPlacesMainBarBelowSelectionAndOptionsBelowMain() {
        let toolbar = FloatingAnnotationToolbar(frame: screenBounds)
        let selection = NSRect(x: 400, y: 200, width: 500, height: 300)
        toolbar.layout(near: selection, in: screenBounds)

        XCTAssertFalse(toolbar.isOptionsBarVisible)
        XCTAssertGreaterThan(toolbar.mainBarFrame.minY, selection.maxY)
        XCTAssertEqual(toolbar.mainBarFrame.maxX, selection.maxX, accuracy: 1.0)

        // 选中矩形工具后，副栏出现在主栏下方且全部在屏幕范围内
        toolbar.setActiveTool(.rect)
        XCTAssertTrue(toolbar.isOptionsBarVisible)
        XCTAssertGreaterThan(toolbar.optionsBarFrame.minY, toolbar.mainBarFrame.maxY)
        XCTAssertTrue(screenBounds.contains(toolbar.mainBarFrame))
        XCTAssertTrue(screenBounds.contains(toolbar.optionsBarFrame))
    }

    func testLayoutFlipsAboveSelectionWhenNearBottomEdge() {
        let toolbar = FloatingAnnotationToolbar(frame: screenBounds)
        toolbar.setActiveTool(.arrow)

        let selectionNearBottom = NSRect(x: 500, y: 600, width: 400, height: 280) // maxY = 880, 仅剩 20pt
        toolbar.layout(near: selectionNearBottom, in: screenBounds)

        XCTAssertLessThan(toolbar.mainBarFrame.maxY, selectionNearBottom.minY)
        XCTAssertLessThan(toolbar.optionsBarFrame.maxY, toolbar.mainBarFrame.minY)
        XCTAssertTrue(screenBounds.contains(toolbar.mainBarFrame))
        XCTAssertTrue(screenBounds.contains(toolbar.optionsBarFrame))
    }

    func testLayoutFloatsInsideBottomForFullScreenSelection() {
        let toolbar = FloatingAnnotationToolbar(frame: screenBounds)
        toolbar.setActiveTool(.text)
        toolbar.layout(near: screenBounds, in: screenBounds)

        XCTAssertTrue(screenBounds.contains(toolbar.mainBarFrame))
        XCTAssertTrue(screenBounds.contains(toolbar.optionsBarFrame))
        XCTAssertLessThan(toolbar.optionsBarFrame.maxY, toolbar.mainBarFrame.minY)
        XCTAssertGreaterThan(toolbar.mainBarFrame.minY, screenBounds.height - 80)
    }

    func testLayoutClampsHorizontallyNearLeftAndRightEdges() {
        let toolbar = FloatingAnnotationToolbar(frame: screenBounds)
        toolbar.setActiveTool(.text)

        // 靠近屏幕最左侧的窄选区：工具栏不得超出左边界
        let leftNarrow = NSRect(x: 4, y: 200, width: 40, height: 100)
        toolbar.layout(near: leftNarrow, in: screenBounds)
        XCTAssertGreaterThanOrEqual(toolbar.mainBarFrame.minX, 8)
        XCTAssertGreaterThanOrEqual(toolbar.optionsBarFrame.minX, 8)
        XCTAssertLessThanOrEqual(toolbar.mainBarFrame.maxX, screenBounds.maxX - 8)
        XCTAssertLessThanOrEqual(toolbar.optionsBarFrame.maxX, screenBounds.maxX - 8)

        // 靠近屏幕最右侧：工具栏不得超出右边界
        let rightEdge = NSRect(x: 1380, y: 200, width: 60, height: 100)
        toolbar.layout(near: rightEdge, in: screenBounds)
        XCTAssertLessThanOrEqual(toolbar.mainBarFrame.maxX, screenBounds.maxX - 8)
        XCTAssertLessThanOrEqual(toolbar.optionsBarFrame.maxX, screenBounds.maxX - 8)
    }

    func testSyncFromSelectedAnnotationUpdatesToolbarState() {
        let toolbar = FloatingAnnotationToolbar(frame: screenBounds)
        let ann = Annotation(tool: .text, color: .systemBlue, lineWidth: 5)
        ann.font = NSFont(name: "Georgia", size: 24) ?? .systemFont(ofSize: 24)
        ann.isBold = true
        ann.isItalic = true

        toolbar.sync(from: ann)

        XCTAssertEqual(toolbar.currentColor, .systemBlue)
        XCTAssertEqual(toolbar.currentFontName, "serif")
        XCTAssertEqual(toolbar.currentFontSize, 24, accuracy: 0.5)
        XCTAssertTrue(toolbar.isBold)
        XCTAssertTrue(toolbar.isItalic)
        XCTAssertTrue(toolbar.isOptionsBarVisible)
    }
}
