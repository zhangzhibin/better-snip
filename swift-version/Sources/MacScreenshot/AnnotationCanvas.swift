import Cocoa
import CoreImage

/// 缩放手柄位置
enum ResizeHandle: Int, CaseIterable {
    case topLeft, topCenter, topRight
    case middleLeft, middleRight
    case bottomLeft, bottomCenter, bottomRight
}

/// 用于标注文字编辑：透明底 + 虚线边框（所见即所得），支持 Esc 取消
private final class TextEditField: NSTextField {
    var onEscape: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.18).setFill()
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        bg.fill()

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        border.lineWidth = 1
        let dash: [CGFloat] = [4, 3]
        border.setLineDash(dash, count: 2, phase: 0)
        border.stroke()

        super.draw(dirtyRect)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

class AnnotationCanvas: NSView, NSTextFieldDelegate {

    private static let ciContext = CIContext()
    private static let softwareCIContext = CIContext(options: [.useSoftwareRenderer: true])

    // MARK: - 公共属性

    var backgroundImage: CGImage?
    /// 嵌入遮罩层时可关闭背景图绘制（底层已画），仍保留 backgroundImage 供马赛克采样
    var drawsBackground: Bool = true
    /// 设为 nil 表示当前不处于绘制工具模式（仅可选择/移动/删除已有标注）
    var isDrawingEnabled: Bool = true
    var annotations: [Annotation] = []
    var onAnnotationsChanged: (() -> Void)?
    var onSelectionChanged: ((Annotation?) -> Void)?

    var canUndo: Bool { !annotations.isEmpty }
    var selectedAnnotation: Annotation? {
        switch state {
        case .selected(let ann), .moving(let ann, _), .resizing(let ann, _, _), .editingText(let ann):
            return ann
        default:
            return nil
        }
    }

    var currentTool: AnnotationTool = .arrow
    var currentColor: NSColor = .systemRed
    var currentLineWidth: CGFloat = 2.5
    var currentFontName: String = "system"
    var currentFontSize: CGFloat = 16
    var isBold: Bool = false
    var isItalic: Bool = false
    var currentDashPattern: [CGFloat] = []
    /// Esc 取消文字编辑时请求切换工具
    var onToolChangeRequested: ((AnnotationTool) -> Void)?
    /// 裁剪比例（crop 工具时生效）
    var currentCropAspectRatio: CropAspectRatio = .free
    /// 裁剪确认时回调，由窗口执行实际裁剪
    var onApplyCrop: ((NSRect) -> Void)?
    /// 箭头工具下双击空白处，请求结束本次截图
    var onRequestFinish: (() -> Void)?

    var isEditingText: Bool {
        if case .editingText = state { return true }
        return false
    }

    /// 中文/日文等输入法正在组合候选项时返回 true，避免 Return/Esc 抢断输入法选词
    var isComposingIME: Bool {
        (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    // MARK: - 状态

    private enum State {
        case idle
        case drawing
        case selected(Annotation)
        case moving(Annotation, NSPoint)
        case resizing(Annotation, ResizeHandle, Annotation.ResizeSnapshot)
        case editingText(Annotation)
    }

    private var state: State = .idle {
        didSet {
            notifySelectionIfNeeded()
        }
    }
    private weak var lastNotifiedSelection: Annotation?
    private var isNewTextAnnotation = false
    private var drawingAnnotation: Annotation?
    private var textField: NSTextField?
    private var textEditKeyMonitor: Any?
    private var cropStartPoint: NSPoint?
    private var cropCurrentPoint: NSPoint?
    /// 裁剪预览态：选区已确定，等待确认
    private var cropPreviewRect: NSRect?
    /// 选区内拖动移动时的上一帧鼠标位置
    private var cropMovingLastPoint: NSPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    deinit {
        removeTextEditKeyMonitor()
    }

    private let handleSize: CGFloat = 8

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current else { return }

        // 绘制背景图
        if drawsBackground, let bg = backgroundImage {
            let cgCtx = ctx.cgContext
            cgCtx.saveGState()
            cgCtx.translateBy(x: 0, y: bounds.height)
            cgCtx.scaleBy(x: 1, y: -1)
            cgCtx.draw(bg, in: bounds)
            cgCtx.restoreGState()
        }

        // 绘制所有已完成标记（正在编辑文字的标注由输入框实时显示，避免重影）
        for annotation in annotations {
            if case .editingText(let editing) = state, editing === annotation { continue }
            annotation.draw()
        }

        // 绘制正在创建的标记（虚线预览）
        if let drawing = drawingAnnotation {
            NSGraphicsContext.saveGraphicsState()
            drawing.draw()
            NSGraphicsContext.restoreGraphicsState()
        }

        // 绘制选中标记的手柄
        if case .selected(let ann) = state {
            drawHandles(for: ann)
        } else if case .moving(let ann, _) = state {
            drawHandles(for: ann)
        } else if case .resizing(let ann, _, _) = state {
            drawHandles(for: ann)
        }

        // 裁剪选区 overlay（拖拽中或预览态）
        if let start = cropStartPoint, let current = cropCurrentPoint {
            drawCropOverlay(rect: cropSelectionRect(start: start, current: current), isPreview: false)
        } else if let rect = cropPreviewRect {
            drawCropOverlay(rect: rect, isPreview: true)
        }
    }

    private func cropSelectionRect(start: NSPoint, current: NSPoint) -> NSRect {
        let dx = current.x - start.x
        let dy = current.y - start.y
        guard let ratio = currentCropAspectRatio.value else {
            return NSRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(dx),
                height: abs(dy)
            )
        }
        let rawW = abs(dx)
        let rawH = abs(dy)
        let w: CGFloat
        let h: CGFloat
        if rawW <= 0 && rawH <= 0 {
            return NSRect(origin: start, size: .zero)
        }
        if rawW / max(rawH, 0.001) > ratio {
            w = rawW
            h = rawW / ratio
        } else {
            h = rawH
            w = rawH * ratio
        }
        let ox = dx >= 0 ? start.x : start.x - w
        let oy = dy >= 0 ? start.y : start.y - h
        return NSRect(x: ox, y: oy, width: w, height: h)
    }

    private func drawCropOverlay(rect sel: NSRect, isPreview: Bool) {
        guard sel.width >= 2, sel.height >= 2 else { return }

        let ctx = NSGraphicsContext.current?.cgContext
        guard let ctx = ctx else { return }

        // 半透明蒙版（预览态时更暗以突出选区）
        let dimAlpha: CGFloat = isPreview ? 0.5 : 0.35
        NSColor(white: 0, alpha: dimAlpha).setFill()
        bounds.fill()

        // 选区内：清除蒙版，显示原图
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        let flippedSel = CGRect(x: sel.origin.x, y: bounds.height - sel.origin.y - sel.height, width: sel.width, height: sel.height)
        ctx.clip(to: flippedSel)
        if let bg = backgroundImage {
            ctx.draw(bg, in: bounds)
        }
        ctx.restoreGState()

        // 白色边框
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: sel)
        border.lineWidth = 2
        border.stroke()

        // 尺寸信息
        let text = String(format: "%.0f × %.0f", sel.width, sel.height)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: sel.minX + 8, y: sel.minY + 8)
        let bgRect = NSRect(x: origin.x - 4, y: origin.y - 2, width: size.width + 8, height: size.height + 4)
        NSColor(white: 0, alpha: 0.65).setFill()
        NSBezierPath(roundedRect: bgRect, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: origin, withAttributes: attrs)

        // 预览态：提示双击/回车确认，Esc 取消
        if isPreview {
            let hint = "Double-click or Enter to confirm · Esc to cancel"
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.white,
            ]
            let hintSize = (hint as NSString).size(withAttributes: hintAttrs)
            let hintX = (bounds.width - hintSize.width) / 2
            let hintY = bounds.height - 24
            (hint as NSString).draw(at: NSPoint(x: hintX, y: hintY), withAttributes: hintAttrs)
        }
    }

    private func drawHandles(for annotation: Annotation) {
        let frame = annotation.frame
        guard frame.width > 0 || frame.height > 0 else { return }

        // 选中边框
        let borderPath = NSBezierPath(rect: frame)
        borderPath.lineWidth = 1
        NSColor.controlAccentColor.withAlphaComponent(0.5).setStroke()
        let dashPattern: [CGFloat] = [4, 4]
        borderPath.setLineDash(dashPattern, count: 2, phase: 0)
        borderPath.stroke()

        // 8 个手柄（文字标注不支持手柄缩放）
        guard annotation.supportsResizeHandles else { return }
        NSColor.white.setFill()
        NSColor.controlAccentColor.setStroke()
        for handle in ResizeHandle.allCases {
            let rect = handleRect(for: handle, in: frame)
            let path = NSBezierPath(ovalIn: rect)
            path.fill()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func handleRect(for handle: ResizeHandle, in frame: NSRect) -> NSRect {
        let s = handleSize
        let hs = s / 2
        let midX = frame.midX, midY = frame.midY
        let pt: NSPoint
        switch handle {
        case .topLeft:      pt = NSPoint(x: frame.minX, y: frame.minY)
        case .topCenter:    pt = NSPoint(x: midX, y: frame.minY)
        case .topRight:     pt = NSPoint(x: frame.maxX, y: frame.minY)
        case .middleLeft:   pt = NSPoint(x: frame.minX, y: midY)
        case .middleRight:  pt = NSPoint(x: frame.maxX, y: midY)
        case .bottomLeft:   pt = NSPoint(x: frame.minX, y: frame.maxY)
        case .bottomCenter: pt = NSPoint(x: midX, y: frame.maxY)
        case .bottomRight:  pt = NSPoint(x: frame.maxX, y: frame.maxY)
        }
        return NSRect(x: pt.x - hs, y: pt.y - hs, width: s, height: s)
    }

    /// 检测点击在哪个手柄上
    private func hitHandle(point: NSPoint, in frame: NSRect) -> ResizeHandle? {
        for handle in ResizeHandle.allCases {
            let rect = handleRect(for: handle, in: frame).insetBy(dx: -4, dy: -4)
            if rect.contains(point) { return handle }
        }
        return nil
    }

    // MARK: - 鼠标事件

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        // 裁剪工具
        if currentTool == .crop {
            if let rect = cropPreviewRect {
                if event.clickCount == 2 {
                    cropPreviewRect = nil
                    onApplyCrop?(rect)
                    setNeedsDisplay(bounds)
                    return
                }
                if rect.contains(point) {
                    cropMovingLastPoint = point
                    setNeedsDisplay(bounds)
                    return
                }
                cropPreviewRect = nil
            }
            cropStartPoint = point
            cropCurrentPoint = point
            setNeedsDisplay(bounds)
            return
        }

        // 如果正在编辑文字，先完成编辑
        if case .editingText(let ann) = state {
            finishTextEditing(ann)
        }

        // 检查是否点击在选中标记的手柄上
        if case .selected(let ann) = state, ann.supportsResizeHandles {
            if let handle = hitHandle(point: point, in: ann.frame) {
                if ann.tool == .mosaic { ann.mosaicImage = nil }
                state = .resizing(ann, handle, ann.makeResizeSnapshot())
                setNeedsDisplay(bounds)
                return
            }
        }

        // 检查是否点击在已有标记上 → 选中
        for annotation in annotations.reversed() {
            if annotation.hitTest(point: point) {
                state = .selected(annotation)
                if annotation.tool == .text && (currentTool == .text || event.clickCount >= 2) {
                    startTextEditing(annotation, isNew: false)
                    return
                }
                setNeedsDisplay(bounds)
                return
            }
        }

        // 双击空白：结束截图（文字/裁剪工具除外）
        if event.clickCount >= 2, (!isDrawingEnabled || (currentTool != .text && currentTool != .crop)) {
            onRequestFinish?()
            return
        }

        // 没有命中 → 若未激活绘制工具，则取消选中即可
        state = .idle
        guard isDrawingEnabled else {
            setNeedsDisplay(bounds)
            return
        }
        if currentTool == .text {
            let ann = makeAnnotation()
            ann.startPoint = point
            ann.text = ""
            annotations.append(ann)
            onAnnotationsChanged?()
            startTextEditing(ann, isNew: true)
            return
        }

        let ann = makeAnnotation()
        ann.startPoint = point
        ann.endPoint = point
        if currentTool == .freehand || currentTool == .mosaic {
            ann.points = [point]
        }
        if currentTool == .mosaic {
            ann.brushWidth = mosaicBrushWidth
        }
        drawingAnnotation = ann
        state = .drawing
        setNeedsDisplay(bounds)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        if let last = cropMovingLastPoint, var rect = cropPreviewRect {
            let dx = point.x - last.x
            let dy = point.y - last.y
            let maxX = max(0, bounds.width - rect.width)
            let maxY = max(0, bounds.height - rect.height)
            let clamped = NSPoint(
                x: min(max(0, rect.origin.x + dx), maxX),
                y: min(max(0, rect.origin.y + dy), maxY)
            )
            // 贴边时用实际位移更新锚点，避免鼠标滑出后再拖回来产生偏移
            cropMovingLastPoint = NSPoint(
                x: last.x + (clamped.x - rect.origin.x),
                y: last.y + (clamped.y - rect.origin.y)
            )
            rect.origin = clamped
            cropPreviewRect = rect
            setNeedsDisplay(bounds)
            return
        }
        if cropStartPoint != nil {
            cropCurrentPoint = point
            setNeedsDisplay(bounds)
            return
        }

        switch state {
        case .drawing:
            guard let ann = drawingAnnotation else { return }
            if ann.tool == .freehand || ann.tool == .mosaic {
                ann.points.append(point)
            } else {
                ann.endPoint = point
            }
            setNeedsDisplay(bounds)

        case .selected(let ann):
            // 开始移动（马赛克移动期间显示笔触预览，松手后重新采样新位置）
            if ann.tool == .mosaic { ann.mosaicImage = nil }
            state = .moving(ann, point)

        case .moving(let ann, let lastPoint):
            let dx = point.x - lastPoint.x
            let dy = point.y - lastPoint.y
            ann.move(by: NSSize(width: dx, height: dy))
            state = .moving(ann, point)
            onAnnotationsChanged?()
            setNeedsDisplay(bounds)

        case .resizing(let ann, let handle, let snapshot):
            let newFrame = resizedFrame(original: snapshot.frame, handle: handle, currentPoint: point)
            ann.resize(from: snapshot, to: newFrame)
            onAnnotationsChanged?()
            setNeedsDisplay(bounds)

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if cropMovingLastPoint != nil {
            cropMovingLastPoint = nil
            return
        }
        if let start = cropStartPoint, let current = cropCurrentPoint {
            let sel = cropSelectionRect(start: start, current: current)
            cropStartPoint = nil
            cropCurrentPoint = nil
            if sel.width >= 2, sel.height >= 2 {
                cropPreviewRect = sel
            }
            setNeedsDisplay(bounds)
            return
        }

        switch state {
        case .drawing:
            if let ann = drawingAnnotation {
                if ann.tool == .mosaic {
                    if ann.points.count >= 2 {
                        generateMosaicImage(for: ann)
                        annotations.append(ann)
                        onAnnotationsChanged?()
                    }
                } else {
                    let dx = abs(ann.endPoint.x - ann.startPoint.x)
                    let dy = abs(ann.endPoint.y - ann.startPoint.y)
                    let minSize: CGFloat = ann.tool == .freehand ? 2 : 4
                    if dx > minSize || dy > minSize || (ann.tool == .freehand && ann.points.count > 2) {
                        annotations.append(ann)
                        onAnnotationsChanged?()
                    }
                }
            }
            drawingAnnotation = nil
            state = .idle
            setNeedsDisplay(bounds)

        case .moving(let ann, _):
            if ann.tool == .mosaic {
                generateMosaicImage(for: ann)
            }
            state = .selected(ann)
            setNeedsDisplay(bounds)

        case .resizing(let ann, _, _):
            if ann.tool == .mosaic {
                generateMosaicImage(for: ann)
            }
            state = .selected(ann)
            setNeedsDisplay(bounds)

        default:
            break
        }
    }

    // MARK: - 键盘事件

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 { // Enter / Return
            if let rect = cropPreviewRect {
                cropPreviewRect = nil
                onApplyCrop?(rect)
                setNeedsDisplay(bounds)
                return
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Delete / Forward Delete
            if case .selected(let ann) = state {
                deleteAnnotation(ann)
                return
            }
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "z" {
            undo()
            return
        }
        if event.keyCode == 53 { // Escape
            performEscapeAction()
            return
        }
        super.keyDown(with: event)
    }

    /// 若处于裁剪预览态则确认裁剪，返回是否已处理
    func confirmCropPreviewIfNeeded() -> Bool {
        guard let rect = cropPreviewRect else { return false }
        cropPreviewRect = nil
        onApplyCrop?(rect)
        setNeedsDisplay(bounds)
        return true
    }

    /// Esc 逻辑，可由 keyDown 或窗口级 key 监控调用
    func performEscapeAction() {
        if cropStartPoint != nil {
            cropStartPoint = nil
            cropCurrentPoint = nil
            setNeedsDisplay(bounds)
            return
        }
        if cropPreviewRect != nil {
            cropMovingLastPoint = nil
            cropPreviewRect = nil
            setNeedsDisplay(bounds)
            return
        }
        if case .editingText(let ann) = state {
            cancelTextEditing(ann)
            return
        }
        if case .selected = state {
            state = .idle
            setNeedsDisplay(bounds)
            return
        }
        onToolChangeRequested?(.arrow)
    }

    // MARK: - 缩放计算

    func resizedFrame(original: NSRect, handle: ResizeHandle, currentPoint: NSPoint) -> NSRect {
        let minDim: CGFloat = 10
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX = min(currentPoint.x, maxX - minDim)
            minY = min(currentPoint.y, maxY - minDim)
        case .topCenter:
            minY = min(currentPoint.y, maxY - minDim)
        case .topRight:
            maxX = max(currentPoint.x, minX + minDim)
            minY = min(currentPoint.y, maxY - minDim)
        case .middleLeft:
            minX = min(currentPoint.x, maxX - minDim)
        case .middleRight:
            maxX = max(currentPoint.x, minX + minDim)
        case .bottomLeft:
            minX = min(currentPoint.x, maxX - minDim)
            maxY = max(currentPoint.y, minY + minDim)
        case .bottomCenter:
            maxY = max(currentPoint.y, minY + minDim)
        case .bottomRight:
            maxX = max(currentPoint.x, minX + minDim)
            maxY = max(currentPoint.y, minY + minDim)
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - 文字编辑

    private func startTextEditing(_ annotation: Annotation, isNew: Bool) {
        isNewTextAnnotation = isNew
        state = .editingText(annotation)

        textEditKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53, case .editingText(let ann) = self.state {
                if self.isComposingIME { return event }
                self.cancelTextEditing(ann)
                return nil
            }
            return event
        }

        let tf = TextEditField(frame: textFieldFrame(for: annotation.text, origin: annotation.startPoint, font: annotation.font))
        tf.font = annotation.font
        tf.textColor = annotation.color
        tf.stringValue = annotation.text
        tf.placeholderString = "Text"
        tf.isBezeled = false
        tf.isBordered = false
        tf.isEditable = true
        tf.drawsBackground = false
        tf.backgroundColor = .clear
        tf.focusRingType = .none
        tf.delegate = self
        tf.target = self
        tf.action = #selector(textFieldAction(_:))
        tf.onEscape = { [weak self] in
            guard let self = self, case .editingText(let ann) = self.state else { return }
            self.cancelTextEditing(ann)
        }
        addSubview(tf)
        window?.makeFirstResponder(tf)
        textField = tf
        setNeedsDisplay(bounds)
    }

    private func textFieldFrame(for text: String, origin: NSPoint, font: NSFont) -> NSRect {
        let sample = text.isEmpty ? "Text" : text
        let measured = (sample as NSString).size(withAttributes: [.font: font])
        let maxW = max(80, bounds.width - origin.x - 4)
        let width = min(max(measured.width + 24, 90), maxW)
        let height = max(measured.height + 6, font.pointSize + 10)
        let x = min(max(2, origin.x), max(2, bounds.width - width - 2))
        let y = min(max(2, origin.y), max(2, bounds.height - height - 2))
        return NSRect(x: x, y: y, width: width, height: height)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard case .editingText(let ann) = state, let tf = textField else { return }
        tf.frame = textFieldFrame(for: tf.stringValue, origin: ann.startPoint, font: ann.font)
        tf.needsDisplay = true
    }

    @objc private func textFieldAction(_ sender: NSTextField) {
        if case .editingText(let ann) = state {
            finishTextEditing(ann)
        }
    }

    private func finishTextEditing(_ annotation: Annotation) {
        removeTextEditKeyMonitor()
        if let tf = textField {
            annotation.text = tf.stringValue
            tf.removeFromSuperview()
            textField = nil
        }
        isNewTextAnnotation = false
        if annotation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deleteAnnotation(annotation)
        } else {
            onAnnotationsChanged?()
        }
        state = .idle
        setNeedsDisplay(bounds)
    }

    /// Esc 取消文字编辑：仅新建未提交的空/新标注才删除，已有标注恢复原内容
    private func cancelTextEditing(_ annotation: Annotation) {
        removeTextEditKeyMonitor()
        if let tf = textField {
            tf.removeFromSuperview()
            textField = nil
        }
        let shouldDelete = isNewTextAnnotation || annotation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        isNewTextAnnotation = false
        if shouldDelete {
            deleteAnnotation(annotation)
        }
        state = .idle
        setNeedsDisplay(bounds)
    }

    /// 若正在编辑文字则取消文字编辑并返回 true（供外层实现第一次 Esc 退出文字编辑）
    @discardableResult
    func cancelTextEditingIfNeeded() -> Bool {
        if case .editingText(let ann) = state {
            cancelTextEditing(ann)
            return true
        }
        return false
    }

    private func removeTextEditKeyMonitor() {
        if let monitor = textEditKeyMonitor {
            NSEvent.removeMonitor(monitor)
            textEditKeyMonitor = nil
        }
    }

    private func notifySelectionIfNeeded() {
        let current = selectedAnnotation
        guard current !== lastNotifiedSelection else { return }
        lastNotifiedSelection = current
        onSelectionChanged?(current)
    }

    /// 按单属性更新当前选中/编辑中的标注，不覆盖其他未改动的属性
    func applyColor(_ color: NSColor) {
        currentColor = color
        switch state {
        case .editingText(let ann):
            ann.color = color
            textField?.textColor = color
        case .selected(let ann):
            ann.color = color
        default:
            return
        }
        setNeedsDisplay(bounds)
    }

    func applyLineWidth(_ width: CGFloat) {
        currentLineWidth = width
        if case .selected(let ann) = state {
            if ann.tool == .mosaic {
                ann.brushWidth = mosaicBrushWidth
                generateMosaicImage(for: ann)
            } else {
                ann.lineWidth = width
            }
            setNeedsDisplay(bounds)
        }
    }

    func applyDashPattern(_ pattern: [CGFloat]) {
        currentDashPattern = pattern
        if case .selected(let ann) = state, ann.tool != .text, ann.tool != .mosaic {
            ann.dashPattern = pattern
            setNeedsDisplay(bounds)
        }
    }

    func applyFontStyle() {
        let font = buildFont()
        switch state {
        case .editingText(let ann):
            ann.font = font
            ann.isBold = isBold
            ann.isItalic = isItalic
            if let tf = textField {
                tf.font = font
                tf.frame = textFieldFrame(for: tf.stringValue, origin: ann.startPoint, font: font)
            }
        case .selected(let ann) where ann.tool == .text:
            ann.font = font
            ann.isBold = isBold
            ann.isItalic = isItalic
        default:
            return
        }
        setNeedsDisplay(bounds)
    }

    /// 兼容旧预览窗口调用
    func updateSelectedAnnotationStyle() {
        switch state {
        case .editingText(let ann):
            ann.color = currentColor
            ann.font = buildFont()
            ann.isBold = isBold
            ann.isItalic = isItalic
            if let tf = textField {
                tf.font = ann.font
                tf.textColor = ann.color
                tf.frame = textFieldFrame(for: tf.stringValue, origin: ann.startPoint, font: ann.font)
            }
        case .selected(let ann):
            ann.color = currentColor
            ann.lineWidth = currentLineWidth
            ann.dashPattern = currentDashPattern
            if ann.tool == .text {
                ann.font = buildFont()
                ann.isBold = isBold
                ann.isItalic = isItalic
            }
        default: return
        }
        setNeedsDisplay(bounds)
    }

    // MARK: - 操作

    @discardableResult
    func deleteSelectedAnnotation() -> Bool {
        if case .selected(let ann) = state {
            deleteAnnotation(ann)
            return true
        }
        return false
    }

    func selectAnnotation(_ annotation: Annotation) {
        state = .selected(annotation)
        setNeedsDisplay(bounds)
    }

    func clearSelection() {
        commitTextEditingIfNeeded()
        if case .idle = state { return }
        state = .idle
        setNeedsDisplay(bounds)
    }

    func deleteAnnotation(_ annotation: Annotation) {
        annotations.removeAll { $0 === annotation }
        state = .idle
        onAnnotationsChanged?()
        setNeedsDisplay(bounds)
    }

    func commitTextEditingIfNeeded() {
        if case .editingText(let ann) = state {
            finishTextEditing(ann)
        }
    }

    func undo() {
        if case .editingText(let ann) = state {
            finishTextEditing(ann)
        }
        if !annotations.isEmpty {
            annotations.removeLast()
            state = .idle
            onAnnotationsChanged?()
            setNeedsDisplay(bounds)
        }
    }

    // MARK: - 马赛克

    /// 线宽到笔刷宽度的映射
    var mosaicBrushWidth: CGFloat {
        switch currentLineWidth {
        case ...1.5:    return 16
        case 1.5...4:   return 28
        default:         return 44
        }
    }

    /// 根据涂抹路径和背景图生成马赛克预渲染图
    func generateMosaicImage(for annotation: Annotation) {
        guard let bg = backgroundImage, !annotation.points.isEmpty else { return }

        let f = annotation.frame
        guard f.width > 1, f.height > 1, bounds.width > 0, bounds.height > 0 else { return }

        // canvas 点坐标到像素坐标的缩放因子
        let scaleX = CGFloat(bg.width) / bounds.width
        let scaleY = CGFloat(bg.height) / bounds.height

        // 完整包围框（像素坐标）与原图边界求交，防止贴边涂抹被拉伸错位
        let fullCropRect = CGRect(
            x: f.origin.x * scaleX,
            y: f.origin.y * scaleY,
            width: f.width * scaleX,
            height: f.height * scaleY
        ).integral
        let imageBounds = CGRect(x: 0, y: 0, width: bg.width, height: bg.height)
        let clampedRect = fullCropRect.intersection(imageBounds)

        guard !clampedRect.isNull, clampedRect.width >= 2, clampedRect.height >= 2,
              fullCropRect.width >= 2, fullCropRect.height >= 2,
              let cropped = bg.cropping(to: clampedRect) else { return }

        // 马赛克块尺寸与画笔粗细成比例，避免长涂抹块过大、短涂抹过小
        let ciImage = CIImage(cgImage: cropped)
        let blockSize = max(8, (annotation.brushWidth * scaleX * 0.42).rounded())
        guard let filter = CIFilter(name: "CIPixellate") else { return }
        filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(blockSize, forKey: kCIInputScaleKey)
        filter.setValue(CIVector(x: 0, y: 0), forKey: kCIInputCenterKey)

        guard let pixelatedCI = filter.outputImage,
              let pixelatedCG = Self.ciContext.createCGImage(pixelatedCI, from: ciImage.extent)
                ?? Self.softwareCIContext.createCGImage(pixelatedCI, from: ciImage.extent) else { return }

        // 创建最终图像：用笔刷路径做 clip，只保留涂抹区域的马赛克
        let w = Int(fullCropRect.width), h = Int(fullCropRect.height)
        let colorSpace: CGColorSpace
        if let srcSpace = bg.colorSpace, srcSpace.model == .rgb {
            colorSpace = srcSpace
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        guard let maskCtx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // CGContext 原点在左下角，先翻转以匹配 flipped view 的笔刷路径坐标
        maskCtx.translateBy(x: 0, y: CGFloat(h))
        maskCtx.scaleBy(x: 1, y: -1)

        // 构建笔刷路径（转为 fullCropRect 的局部像素坐标）
        let brushPath = CGMutablePath()
        let pts = annotation.points
        let bw = annotation.brushWidth * scaleX
        brushPath.move(to: CGPoint(
            x: pts[0].x * scaleX - fullCropRect.minX,
            y: pts[0].y * scaleY - fullCropRect.minY
        ))
        for i in 1..<pts.count {
            brushPath.addLine(to: CGPoint(
                x: pts[i].x * scaleX - fullCropRect.minX,
                y: pts[i].y * scaleY - fullCropRect.minY
            ))
        }

        maskCtx.setLineWidth(bw)
        maskCtx.setLineCap(.round)
        maskCtx.setLineJoin(.round)
        maskCtx.addPath(brushPath)
        maskCtx.replacePathWithStrokedPath()
        maskCtx.clip()

        // 翻回 CG 原生左下角坐标系，把 clampedRect 的像素化图贴回精确偏移位置
        maskCtx.translateBy(x: 0, y: CGFloat(h))
        maskCtx.scaleBy(x: 1, y: -1)
        let dx = clampedRect.minX - fullCropRect.minX
        let dy = clampedRect.minY - fullCropRect.minY
        let bottomY = CGFloat(h) - dy - clampedRect.height
        maskCtx.draw(pixelatedCG, in: CGRect(x: dx, y: bottomY, width: clampedRect.width, height: clampedRect.height))

        annotation.mosaicImage = maskCtx.makeImage()
    }

    // MARK: - Helpers

    private func makeAnnotation() -> Annotation {
        let ann = Annotation(tool: currentTool, color: currentColor, lineWidth: currentLineWidth)
        ann.font = buildFont()
        ann.isBold = isBold
        ann.isItalic = isItalic
        ann.dashPattern = currentDashPattern
        return ann
    }

    func buildFont() -> NSFont {
        var font: NSFont
        switch currentFontName {
        case "mono":
            font = NSFont.monospacedSystemFont(ofSize: currentFontSize, weight: isBold ? .bold : .regular)
        case "serif":
            let base = NSFont(name: "Georgia", size: currentFontSize) ?? .systemFont(ofSize: currentFontSize)
            font = isBold ? NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask) : base
        default:
            font = isBold ? .boldSystemFont(ofSize: currentFontSize) : .systemFont(ofSize: currentFontSize)
        }
        if isItalic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return font
    }
}
