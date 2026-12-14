import Cocoa

enum AnnotationTool: String, CaseIterable {
    case arrow, rect, ellipse, line, freehand, text, mosaic, crop
}

/// 裁剪比例预设
enum CropAspectRatio: String, CaseIterable {
    case free
    case ratio16_9
    case ratio4_3
    case ratio1_1
    case ratio3_2
    case ratio2_3

    var displayName: String {
        switch self {
        case .free: return "Free"
        case .ratio16_9: return "16:9"
        case .ratio4_3: return "4:3"
        case .ratio1_1: return "1:1"
        case .ratio3_2: return "3:2"
        case .ratio2_3: return "2:3"
        }
    }

    var value: CGFloat? {
        switch self {
        case .free: return nil
        case .ratio16_9: return 16 / 9
        case .ratio4_3: return 4 / 3
        case .ratio1_1: return 1
        case .ratio3_2: return 3 / 2
        case .ratio2_3: return 2 / 3
        }
    }
}

class Annotation {
    var tool: AnnotationTool
    var color: NSColor
    var lineWidth: CGFloat
    var startPoint: NSPoint = .zero
    var endPoint: NSPoint = .zero
    var points: [NSPoint] = []
    var text: String = ""
    var font: NSFont = .systemFont(ofSize: 16)
    var isBold: Bool = false
    var isItalic: Bool = false
    var mosaicImage: CGImage?
    var brushWidth: CGFloat = 20
    /// 虚线模式：空数组 = 实线
    var dashPattern: [CGFloat] = []

    init(tool: AnnotationTool, color: NSColor, lineWidth: CGFloat) {
        self.tool = tool
        self.color = color
        self.lineWidth = lineWidth
    }

    /// 缩放时的初始几何快照，避免基于包含 lineWidth 的 frame 逐帧累乘产生漂移
    struct ResizeSnapshot {
        let startPoint: NSPoint
        let endPoint: NSPoint
        let points: [NSPoint]
        let frame: NSRect
        let innerBounds: NSRect
        let padding: CGFloat
    }

    var supportsResizeHandles: Bool {
        tool != .text && tool != .crop
    }

    /// 标记的包围框
    var frame: NSRect {
        let pad = framePadding
        let inner = geometricBounds
        guard !inner.isNull else { return .zero }
        if pad == 0 { return inner }
        return inner.insetBy(dx: -pad, dy: -pad)
    }

    /// 包围框相对几何顶点外扩的边距（用于缩放时还原内框，避免漂移）
    var framePadding: CGFloat {
        switch tool {
        case .arrow, .line, .freehand:
            return lineWidth
        case .mosaic:
            return brushWidth / 2
        case .rect, .ellipse, .text, .crop:
            return 0
        }
    }

    /// 不含线宽外扩的几何顶点包围框
    var geometricBounds: NSRect {
        switch tool {
        case .arrow, .line, .rect, .ellipse:
            return normalizedRect
        case .freehand, .mosaic:
            guard !points.isEmpty else { return .null }
            var minX = CGFloat.infinity, minY = CGFloat.infinity
            var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
            for p in points {
                minX = min(minX, p.x); minY = min(minY, p.y)
                maxX = max(maxX, p.x); maxY = max(maxY, p.y)
            }
            return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        case .text:
            return NSRect(origin: startPoint, size: textSize)
        case .crop:
            return .zero
        }
    }

    func makeResizeSnapshot() -> ResizeSnapshot {
        ResizeSnapshot(
            startPoint: startPoint,
            endPoint: endPoint,
            points: points,
            frame: frame,
            innerBounds: geometricBounds,
            padding: framePadding
        )
    }

    /// rect/ellipse 的规范化矩形
    var normalizedRect: NSRect {
        NSRect(
            x: min(startPoint.x, endPoint.x),
            y: min(startPoint.y, endPoint.y),
            width: abs(endPoint.x - startPoint.x),
            height: abs(endPoint.y - startPoint.y)
        )
    }

    var textSize: NSSize {
        let attrs = textAttributes
        return (text as NSString).size(withAttributes: attrs)
    }

    var textAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color]
    }

    // MARK: - 绘制

    func draw() {
        color.setStroke()
        color.setFill()

        switch tool {
        case .arrow:
            drawArrow()
        case .rect:
            let path = NSBezierPath(rect: normalizedRect)
            path.lineWidth = lineWidth
            applyDash(to: path, isShape: true)
            path.stroke()
        case .ellipse:
            let path = NSBezierPath(ovalIn: normalizedRect)
            path.lineWidth = lineWidth
            applyDash(to: path, isShape: true)
            path.stroke()
        case .line:
            let path = NSBezierPath()
            path.move(to: startPoint)
            path.line(to: endPoint)
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            applyDash(to: path, isShape: false)
            path.stroke()
        case .freehand:
            guard points.count >= 2 else { return }
            let path = NSBezierPath()
            path.move(to: points[0])
            for i in 1..<points.count { path.line(to: points[i]) }
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            applyDash(to: path, isShape: false)
            path.stroke()
        case .text:
            guard !text.isEmpty else { return }
            (text as NSString).draw(at: startPoint, withAttributes: textAttributes)
        case .crop:
            break
        case .mosaic:
            if let img = mosaicImage {
                let f = frame
                guard let ctx = NSGraphicsContext.current?.cgContext else { return }
                ctx.saveGState()
                // flipped view 中绘制 CGImage 需要翻转
                ctx.translateBy(x: f.origin.x, y: f.origin.y + f.height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: f.width, height: f.height))
                ctx.restoreGState()
            } else {
                drawMosaicPreview()
            }
        }
    }

    /// 拖拽过程中的马赛克预览（半透明灰色笔触）
    private func drawMosaicPreview() {
        guard points.count >= 2 else { return }
        let path = NSBezierPath()
        path.move(to: points[0])
        for i in 1..<points.count { path.line(to: points[i]) }
        path.lineWidth = brushWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor(white: 0.5, alpha: 0.4).setStroke()
        path.stroke()
    }

    private func drawArrow() {
        let dx = endPoint.x - startPoint.x
        let dy = endPoint.y - startPoint.y
        let length = sqrt(dx * dx + dy * dy)
        guard length > 0 else { return }

        let arrowLen = max(lineWidth * 5, 14)
        let arrowWidth = arrowLen * 0.45
        let ux = dx / length, uy = dy / length
        let px = -uy, py = ux

        // 三角形底边中点：线条终止于此，避免线头穿出箭尖
        let baseCenter = NSPoint(x: endPoint.x - ux * arrowLen,
                                 y: endPoint.y - uy * arrowLen)

        let linePath = NSBezierPath()
        linePath.move(to: startPoint)
        linePath.line(to: baseCenter)
        linePath.lineWidth = lineWidth
        linePath.lineCapStyle = .round
        applyDash(to: linePath, isShape: false)
        linePath.stroke()

        let tip = endPoint
        let left = NSPoint(x: tip.x - ux * arrowLen + px * arrowWidth,
                           y: tip.y - uy * arrowLen + py * arrowWidth)
        let right = NSPoint(x: tip.x - ux * arrowLen - px * arrowWidth,
                            y: tip.y - uy * arrowLen - py * arrowWidth)

        let arrow = NSBezierPath()
        arrow.move(to: tip)
        arrow.line(to: left)
        arrow.line(to: right)
        arrow.close()
        arrow.fill()
    }

    /// isShape: 矩形/椭圆用更大缩放，虚线段更明显
    private func applyDash(to path: NSBezierPath, isShape: Bool) {
        guard !dashPattern.isEmpty else { return }
        let scale = (isShape ? 2.0 : 1.0) * max(1.0, lineWidth * 0.7)
        let scaled = dashPattern.map { $0 * scale }
        path.setLineDash(scaled, count: scaled.count, phase: 0)
    }

    // MARK: - 命中检测

    func hitTest(point: NSPoint) -> Bool {
        let tolerance = max(lineWidth * 2, 8)

        switch tool {
        case .arrow, .line:
            return distanceToSegment(point: point, a: startPoint, b: endPoint) < tolerance
        case .rect:
            let r = normalizedRect
            let outer = r.insetBy(dx: -tolerance, dy: -tolerance)
            let inner = r.insetBy(dx: tolerance, dy: tolerance)
            return outer.contains(point) && (inner.isEmpty || !inner.contains(point))
        case .ellipse:
            let r = normalizedRect
            guard r.width > 0, r.height > 0 else { return false }
            let rx = r.width / 2
            let ry = r.height / 2
            let dx = point.x - r.midX
            let dy = point.y - r.midY
            let outerRx = rx + tolerance
            let outerRy = ry + tolerance
            let outerDist = (dx * dx) / (outerRx * outerRx) + (dy * dy) / (outerRy * outerRy)
            guard outerDist <= 1 else { return false }
            let innerRx = rx - tolerance
            let innerRy = ry - tolerance
            if innerRx <= 0 || innerRy <= 0 { return true }
            let innerDist = (dx * dx) / (innerRx * innerRx) + (dy * dy) / (innerRy * innerRy)
            return innerDist >= 1
        case .freehand:
            for i in 1..<points.count {
                if distanceToSegment(point: point, a: points[i-1], b: points[i]) < tolerance {
                    return true
                }
            }
            return false
        case .mosaic:
            let mosaicTolerance = brushWidth / 2 + 4
            for i in 1..<points.count {
                if distanceToSegment(point: point, a: points[i-1], b: points[i]) < mosaicTolerance {
                    return true
                }
            }
            return false
        case .text:
            return frame.insetBy(dx: -4, dy: -4).contains(point)
        case .crop:
            return false
        }
    }

    private func distanceToSegment(point: NSPoint, a: NSPoint, b: NSPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq))
        let proj = NSPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(point.x - proj.x, point.y - proj.y)
    }

    // MARK: - 移动/缩放

    func move(by delta: NSSize) {
        switch tool {
        case .arrow, .line, .rect, .ellipse:
            startPoint.x += delta.width; startPoint.y += delta.height
            endPoint.x += delta.width; endPoint.y += delta.height
        case .freehand, .mosaic:
            for i in 0..<points.count {
                points[i].x += delta.width; points[i].y += delta.height
            }
        case .text:
            startPoint.x += delta.width; startPoint.y += delta.height
        case .crop:
            break
        }
    }

    /// 根据初始快照和新 frame 缩放标记（不产生逐帧漂移）
    func resize(from snapshot: ResizeSnapshot, to newFrame: NSRect) {
        let pad = snapshot.padding
        let oldInner = snapshot.innerBounds
        guard !oldInner.isNull else { return }

        let targetInner: NSRect
        if pad > 0 {
            let w = max(2, newFrame.width - pad * 2)
            let h = max(2, newFrame.height - pad * 2)
            targetInner = NSRect(x: newFrame.midX - w / 2, y: newFrame.midY - h / 2, width: w, height: h)
        } else {
            targetInner = newFrame
        }

        switch tool {
        case .arrow, .line, .rect, .ellipse:
            startPoint = mapped(snapshot.startPoint, from: oldInner, to: targetInner)
            endPoint = mapped(snapshot.endPoint, from: oldInner, to: targetInner)
        case .freehand, .mosaic:
            points = snapshot.points.map { mapped($0, from: oldInner, to: targetInner) }
        case .text:
            startPoint = newFrame.origin
        case .crop:
            break
        }
    }

    /// 兼容旧调用
    func resize(to newFrame: NSRect) {
        resize(from: makeResizeSnapshot(), to: newFrame)
    }

    private func mapped(_ p: NSPoint, from old: NSRect, to new: NSRect) -> NSPoint {
        let x: CGFloat
        if old.width > 0.001 {
            x = new.origin.x + (p.x - old.origin.x) * (new.width / old.width)
        } else {
            x = new.midX
        }
        let y: CGFloat
        if old.height > 0.001 {
            y = new.origin.y + (p.y - old.origin.y) * (new.height / old.height)
        } else {
            y = new.midY
        }
        return NSPoint(x: x, y: y)
    }
}

enum AnnotationRenderer {
    /// 把画布上的标注合成到原图像素空间，尽量保留原图色彩空间（避免 Display P3 偏色）。
    static func renderComposite(baseImage: CGImage, annotations: [Annotation], canvasSize: NSSize) -> CGImage? {
        guard !annotations.isEmpty else { return baseImage }
        let w = baseImage.width
        let h = baseImage.height
        guard w > 0, h > 0, canvasSize.width > 0, canvasSize.height > 0 else { return baseImage }

        let colorSpace: CGColorSpace
        if let srcSpace = baseImage.colorSpace, srcSpace.model == .rgb {
            colorSpace = srcSpace
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let scaleX = CGFloat(w) / canvasSize.width
        let scaleY = CGFloat(h) / canvasSize.height

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        for ann in annotations {
            ctx.saveGState()
            ctx.scaleBy(x: scaleX, y: scaleY)
            ctx.translateBy(x: 0, y: canvasSize.height)
            ctx.scaleBy(x: 1, y: -1)
            ann.draw()
            ctx.restoreGState()
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
