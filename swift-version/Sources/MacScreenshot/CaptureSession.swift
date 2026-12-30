import Cocoa

/// 仿微信/飞书的一体化截图会话：
/// 1. 选区态（.selecting）：悬停自动高亮窗口，拖拽划选区，右键退出；
/// 2. 调框态（.adjusting）：落定选区后直接就地显示 8 个手柄与悬浮工具栏，可调范围/移动选区，双击或回车直接保存，右键重新选区；
/// 3. 标注态（.annotating）：选定标注工具后锁定选区并在选区内直接标注，回车/点完成/双击空白确认导出，第一次 Esc 退出文字编辑，第二次 Esc 退出截图。
final class CaptureSession: NSObject {
    /// 完成截图回调：(最终合成图, 目标屏幕, 是否按住 Option 对调去向, 是否强制复制剪贴板如 ⌘C, 是否已由会话触发闪屏)
    var onComplete: ((CGImage, NSScreen, Bool, Bool, Bool) -> Void)?
    /// 快照失败时退回实时截图
    var onRegion: ((NSScreen, NSRect) -> Void)?
    var onWindow: ((WindowInfo) -> Void)?
    var onCancel: (() -> Void)?

    private enum Phase {
        case selecting
        case adjusting(screen: NSScreen, rect: NSRect)
        case annotating(screen: NSScreen, rect: NSRect)
    }

    private enum SelectionDragMode {
        case creating(start: NSPoint)
        case moving(lastPoint: NSPoint)
        case resizing(handle: ResizeHandle, originalRect: NSRect)
    }

    private var phase: Phase = .selecting
    private var windows: [CaptureOverlayWindow] = []
    private var snapshots: [CGDirectDisplayID: CGImage] = [:]

    private var localMonitor: Any?
    private var globalMoveMonitor: Any?
    private var globalMouseMonitor: Any?
    private var globalKeyMonitor: Any?
    private var stopped = false
    private var confirming = false

    // 选区拖拽状态
    private var dragScreen: NSScreen?
    private var dragMode: SelectionDragMode?
    private var dragCurrentRect: NSRect?

    // 就地标注组件（挂载在当前选区所在的 CaptureOverlayView 上）
    private var activeCanvas: AnnotationCanvas?
    private var activeToolbar: FloatingAnnotationToolbar?

    /// 启动常规统一截图（悬停选窗 / 拖选区域）
    func start() {
        setupOverlays(initialFullScreen: nil)
    }

    /// 启动全屏就地编辑（直接以目标屏幕整屏为选区并弹出悬浮工具栏）
    func startFullScreen(on targetScreen: NSScreen) {
        setupOverlays(initialFullScreen: targetScreen)
    }

    func cancel() {
        guard !stopped else { return }
        teardown()
        onCancel?()
    }

    // MARK: - 初始化与清理

    private func setupOverlays(initialFullScreen: NSScreen?) {
        for screen in NSScreen.screens {
            let id = ScreenCapture.displayID(for: screen)
            if let image = ScreenCapture.captureFullImage(displayID: id) {
                snapshots[id] = image
            }
        }

        for screen in NSScreen.screens {
            let id = ScreenCapture.displayID(for: screen)
            let window = CaptureOverlayWindow(screen: screen, image: snapshots[id])
            window.overlayView.onMouseDown = { [weak self] event in
                self?.handleOverlayMouseDown(event: event, on: screen)
            }
            window.overlayView.onMouseDragged = { [weak self] event in
                self?.handleOverlayMouseDragged(event: event, on: screen)
            }
            window.overlayView.onMouseUp = { [weak self] event in
                self?.handleOverlayMouseUp(event: event, on: screen)
            }
            window.overlayView.onRightMouseDown = { [weak self] in
                self?.handleRightClick()
            }
            windows.append(window)
            window.orderFrontRegardless()
        }

        installEventMonitors()

        // 保持 .accessory 策略，仅激活以接收按键/输入法，避免 Dock 图标闪烁与菜单栏跳变
        NSApp.activate(ignoringOtherApps: true)

        if let target = initialFullScreen {
            let fullRect = NSRect(origin: .zero, size: target.frame.size)
            enterAdjusting(screen: target, rect: fullRect)
            focus(target)
        } else {
            updateHover()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.focusKeyWindow()
            }
        }
    }

    private func installEventMonitors() {
        // 仅监听键盘和 mouseMoved，避免与 CaptureOverlayView 的鼠标事件重复触发
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { [weak self] event in
            guard let self, !self.stopped else { return event }
            switch event.type {
            case .mouseMoved:
                self.handleMouseMoved()
                return event
            case .keyDown:
                return self.handleKeyDown(event) ? nil : event
            default:
                return event
            }
        }

        // 应用尚未完成激活时，用全局监听维持选窗高亮、点击起手和 Esc 取消
        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            guard let self, !self.stopped, !NSApp.isActive else { return }
            if case .selecting = self.phase {
                self.updateHover()
            }
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self, !self.stopped, !NSApp.isActive else { return }
            guard case .selecting = self.phase else { return }
            let mouse = NSEvent.mouseLocation
            guard let screen = self.dragScreen ?? self.screenContaining(mouse) else { return }
            switch event.type {
            case .leftMouseDown:
                self.handleOverlayMouseDown(event: event, on: screen)
            case .leftMouseDragged:
                self.handleOverlayMouseDragged(event: event, on: screen)
            case .leftMouseUp:
                self.handleOverlayMouseUp(event: event, on: screen)
            default:
                break
            }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, !self.stopped, !NSApp.isActive else { return }
            if event.keyCode == 53 {
                self.cancel()
            }
        }
    }

    private func removeEventMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMoveMonitor { NSEvent.removeMonitor(globalMoveMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        localMonitor = nil
        globalMoveMonitor = nil
        globalMouseMonitor = nil
        globalKeyMonitor = nil
    }

    private func teardown() {
        guard !stopped else { return }
        stopped = true
        removeEventMonitors()

        detachEditorViews()
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        snapshots.removeAll()
        NSCursor.arrow.set()
    }

    private func detachEditorViews() {
        activeCanvas?.commitTextEditingIfNeeded()
        activeCanvas?.removeFromSuperview()
        activeCanvas = nil
        activeToolbar?.removeFromSuperview()
        activeToolbar = nil
    }

    // MARK: - 键盘与右键

    /// 返回 true 表示事件已消费
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Esc：输入法组词时透传；正在打字时第一次取消文字编辑，第二次退出整个截图；其他状态直接退出截图
        if event.keyCode == 53 {
            if let canvas = activeCanvas, canvas.isEditingText {
                if canvas.isComposingIME { return false }
                _ = canvas.cancelTextEditingIfNeeded()
                activeToolbar?.setCanUndo(canvas.canUndo)
                return true
            }
            cancel()
            return true
        }

        // Return / 小键盘 Enter：输入法组词时透传；编辑文字时提交文字，否则确认并保存截图
        if event.keyCode == 36 || event.keyCode == 76 {
            if let canvas = activeCanvas, canvas.isEditingText {
                if canvas.isComposingIME { return false }
                canvas.commitTextEditingIfNeeded()
                activeToolbar?.setCanUndo(canvas.canUndo)
                return true
            }
            if hasActiveSelection {
                confirmCapture(forceClipboard: false)
                return true
            }
            return false
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // ⌘Z：文字编辑时交给系统文本框，标注态撤销上一条标注
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            if activeCanvas?.isEditingText == true { return false }
            if case .annotating = phase {
                performUndo()
                return true
            }
            return false
        }

        // ⌘C：文字编辑时复制文字，否则直接将选区确认复制到剪贴板
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            if activeCanvas?.isEditingText == true { return false }
            if hasActiveSelection {
                confirmCapture(forceClipboard: true)
                return true
            }
            return false
        }

        // Delete / Forward Delete：删除选中的标注
        if event.keyCode == 51 || event.keyCode == 117 {
            if activeCanvas?.isEditingText == true { return false }
            if let canvas = activeCanvas, canvas.deleteSelectedAnnotation() {
                activeToolbar?.setCanUndo(canvas.canUndo)
                return true
            }
            return false
        }

        return false
    }

    private func handleRightClick() {
        // 正在打字时不抢右键
        if activeCanvas?.isEditingText == true { return }

        switch phase {
        case .selecting:
            cancel()
        case .adjusting, .annotating:
            returnToSelecting()
        }
    }

    private func returnToSelecting() {
        detachEditorViews()
        dragScreen = nil
        dragMode = nil
        dragCurrentRect = nil
        phase = .selecting
        for window in windows {
            window.overlayView.selectionRect = nil
            window.overlayView.sizeLabel = nil
            window.overlayView.showsSelectionHandles = false
            window.overlayView.needsDisplay = true
        }
        updateHover()
        NSCursor.crosshair.set()
    }

    // MARK: - 鼠标交互（选区创建 / 调框 / 移动）

    private func handleOverlayMouseDown(event: NSEvent, on screen: NSScreen) {
        let point = clamp(localPoint(NSEvent.mouseLocation, on: screen), to: screen)

        switch phase {
        case .selecting:
            focus(screen)
            dragScreen = screen
            dragMode = .creating(start: point)
            dragCurrentRect = NSRect(origin: point, size: .zero)
            clearWindowHighlights()
            showSelection(rect: NSRect(origin: point, size: .zero), on: screen, showHandles: false)

        case .adjusting(let activeScreen, let rect):
            guard displayID(screen) == displayID(activeScreen) else { return }
            if let handle = hitSelectionHandle(point: point, in: rect) {
                dragScreen = activeScreen
                dragMode = .resizing(handle: handle, originalRect: rect)
                dragCurrentRect = rect
                return
            }
            if rect.contains(point) {
                if event.clickCount >= 2 {
                    confirmCapture(forceClipboard: false)
                    return
                }
                dragScreen = activeScreen
                dragMode = .moving(lastPoint: point)
                dragCurrentRect = rect
                NSCursor.closedHand.set()
            }

        case .annotating:
            // 标注态下点击选区内部由 AnnotationCanvas 处理；点击外部保持现状，避免误清标注
            activeCanvas?.commitTextEditingIfNeeded()
        }
    }

    private func handleOverlayMouseDragged(event: NSEvent, on screen: NSScreen) {
        guard let targetScreen = dragScreen, let mode = dragMode else { return }
        let rawPoint = localPoint(NSEvent.mouseLocation, on: targetScreen)
        let clamped = clamp(rawPoint, to: targetScreen)
        let bounds = NSRect(origin: .zero, size: targetScreen.frame.size)

        switch mode {
        case .creating(let start):
            let selection = makeRect(from: start, to: clamped)
            dragCurrentRect = selection
            showSelection(rect: selection, on: targetScreen, showHandles: false)

        case .moving(let lastPoint):
            guard var rect = dragCurrentRect else { return }
            let dx = rawPoint.x - lastPoint.x
            let dy = rawPoint.y - lastPoint.y
            let maxX = max(0, bounds.width - rect.width)
            let maxY = max(0, bounds.height - rect.height)
            let newOrigin = NSPoint(
                x: min(max(0, rect.origin.x + dx), maxX),
                y: min(max(0, rect.origin.y + dy), maxY)
            )
            // 按实际位移推进锚点，防止贴边拖出屏幕后再拖回出现偏移
            let updatedLast = NSPoint(
                x: lastPoint.x + (newOrigin.x - rect.origin.x),
                y: lastPoint.y + (newOrigin.y - rect.origin.y)
            )
            rect.origin = newOrigin
            dragMode = .moving(lastPoint: updatedLast)
            dragCurrentRect = rect
            phase = .adjusting(screen: targetScreen, rect: rect)
            showSelection(rect: rect, on: targetScreen, showHandles: true)
            activeToolbar?.layout(near: rect, in: bounds)

        case .resizing(let handle, let original):
            let resized = resizedSelectionRect(original: original, handle: handle, point: clamped, in: bounds)
            dragCurrentRect = resized
            phase = .adjusting(screen: targetScreen, rect: resized)
            showSelection(rect: resized, on: targetScreen, showHandles: true)
            activeToolbar?.layout(near: resized, in: bounds)
        }
    }

    private func handleOverlayMouseUp(event: NSEvent, on screen: NSScreen) {
        guard let targetScreen = dragScreen, let mode = dragMode else { return }
        let finalRect = dragCurrentRect
        dragScreen = nil
        dragMode = nil
        dragCurrentRect = nil

        switch mode {
        case .creating:
            guard let selection = finalRect else { return }
            if selection.width < 5, selection.height < 5 {
                // 单击：截取悬停窗口
                guard let info = WindowPicker.windowUnderMouse(),
                      let local = windowLocalRect(info, on: targetScreen) else {
                    showSelection(rect: nil, on: targetScreen, showHandles: false)
                    updateHover()
                    return
                }
                finishInitialSelection(localRect: local, on: targetScreen, liveWindow: info)
            } else {
                finishInitialSelection(localRect: selection, on: targetScreen, liveWindow: nil)
            }

        case .moving, .resizing:
            if let rect = finalRect {
                let snapped = snapRect(rect, in: NSRect(origin: .zero, size: targetScreen.frame.size))
                phase = .adjusting(screen: targetScreen, rect: snapped)
                showSelection(rect: snapped, on: targetScreen, showHandles: true)
                activeToolbar?.layout(near: snapped, in: NSRect(origin: .zero, size: targetScreen.frame.size))
            }
            handleMouseMoved()
        }
    }

    private func handleMouseMoved() {
        switch phase {
        case .selecting:
            if dragMode == nil {
                updateHover()
            }
            NSCursor.crosshair.set()

        case .adjusting(let screen, let rect):
            guard dragMode == nil else { return }
            let mouse = NSEvent.mouseLocation
            guard screen.frame.contains(mouse) else {
                NSCursor.arrow.set()
                return
            }
            let point = localPoint(mouse, on: screen)
            if let toolbar = activeToolbar, toolbar.contains(pointInSuperview: point) {
                NSCursor.arrow.set()
                return
            }
            if let handle = hitSelectionHandle(point: point, in: rect) {
                cursor(for: handle).set()
            } else if rect.contains(point) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }

        case .annotating(let screen, let rect):
            let mouse = NSEvent.mouseLocation
            guard screen.frame.contains(mouse) else {
                NSCursor.arrow.set()
                return
            }
            let point = localPoint(mouse, on: screen)
            if let toolbar = activeToolbar, toolbar.contains(pointInSuperview: point) {
                NSCursor.arrow.set()
                return
            }
            if rect.contains(point) {
                if activeToolbar?.activeTool == .text {
                    NSCursor.iBeam.set()
                } else if activeToolbar?.activeTool != nil {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.arrow.set()
                }
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - 状态流转（落定选区 / 进入标注 / 导出）

    private func finishInitialSelection(localRect: NSRect, on screen: NSScreen, liveWindow: WindowInfo?) {
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let snapped = snapRect(localRect, in: bounds)
        guard snapped.width >= 2, snapped.height >= 2 else {
            returnToSelecting()
            return
        }

        // Skip Preview 开启时直接保存，不显示悬浮工具栏
        if AppPreferences.skipPreview {
            let optionHeld = NSEvent.modifierFlags.contains(.option)
            if let image = crop(snapped, on: screen) {
                finishWithFlash(image: image, on: screen, optionHeld: optionHeld, forceClipboard: false)
                return
            }
            teardown()
            if let liveWindow {
                onWindow?(liveWindow)
            } else {
                onRegion?(screen, snapped)
            }
            return
        }

        // 快照不可用时退回旧路径
        if snapshots[displayID(screen)] == nil {
            teardown()
            if let liveWindow {
                onWindow?(liveWindow)
            } else {
                onRegion?(screen, snapped)
            }
            return
        }

        enterAdjusting(screen: screen, rect: snapped)
    }

    private func enterAdjusting(screen: NSScreen, rect: NSRect) {
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let snapped = snapRect(rect, in: bounds)
        phase = .adjusting(screen: screen, rect: snapped)

        clearWindowHighlights()
        showSelection(rect: snapped, on: screen, showHandles: true)

        guard let overlayWindow = overlayWindow(for: screen) else { return }
        overlayWindow.makeKey()

        if activeToolbar == nil {
            let toolbar = FloatingAnnotationToolbar(frame: overlayWindow.overlayView.bounds)
            toolbar.delegate = self
            overlayWindow.overlayView.addSubview(toolbar)
            activeToolbar = toolbar
        }
        activeToolbar?.setCanUndo(false)
        activeToolbar?.layout(near: snapped, in: bounds)
        handleMouseMoved()
    }

    private func enterAnnotating(screen: NSScreen, rect: NSRect, tool: AnnotationTool) {
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let snapped = snapRect(rect, in: bounds)
        guard let overlayWindow = overlayWindow(for: screen),
              let cropped = crop(snapped, on: screen) else { return }

        phase = .annotating(screen: screen, rect: snapped)
        showSelection(rect: snapped, on: screen, showHandles: false)

        if activeCanvas == nil {
            let canvas = AnnotationCanvas(frame: snapped)
            canvas.backgroundImage = cropped
            canvas.drawsBackground = false
            canvas.wantsLayer = true
            canvas.layer?.masksToBounds = true
            canvas.onAnnotationsChanged = { [weak self] in
                guard let self else { return }
                self.activeToolbar?.setCanUndo(self.activeCanvas?.canUndo ?? false)
            }
            canvas.onSelectionChanged = { [weak self] ann in
                self?.activeToolbar?.sync(from: ann)
            }
            canvas.onRequestFinish = { [weak self] in
                self?.confirmCapture(forceClipboard: false)
            }
            if let toolbar = activeToolbar {
                overlayWindow.overlayView.addSubview(canvas, positioned: .below, relativeTo: toolbar)
            } else {
                overlayWindow.overlayView.addSubview(canvas)
            }
            activeCanvas = canvas
        }

        if let canvas = activeCanvas, let toolbar = activeToolbar {
            canvas.currentTool = tool
            canvas.isDrawingEnabled = true
            canvas.currentColor = toolbar.currentColor
            canvas.currentLineWidth = toolbar.currentLineWidth
            canvas.currentDashPattern = toolbar.currentDashPattern
            canvas.currentFontName = toolbar.currentFontName
            canvas.currentFontSize = toolbar.currentFontSize
            canvas.isBold = toolbar.isBold
            canvas.isItalic = toolbar.isItalic
            toolbar.setCanUndo(canvas.canUndo)
            toolbar.layout(near: snapped, in: bounds)
        }
        handleMouseMoved()
    }

    private func performUndo() {
        guard let canvas = activeCanvas else { return }
        canvas.undo()
        activeToolbar?.setCanUndo(canvas.canUndo)
    }

    private func confirmCapture(forceClipboard: Bool) {
        guard !stopped, !confirming else { return }
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        activeCanvas?.commitTextEditingIfNeeded()

        let screen: NSScreen
        let rect: NSRect
        switch phase {
        case .adjusting(let s, let r), .annotating(let s, let r):
            screen = s
            rect = r
        case .selecting:
            return
        }

        guard let baseImage = activeCanvas?.backgroundImage ?? crop(rect, on: screen) else {
            teardown()
            onRegion?(screen, rect)
            return
        }

        let finalImage: CGImage
        if let canvas = activeCanvas, !canvas.annotations.isEmpty,
           let composite = AnnotationRenderer.renderComposite(
               baseImage: baseImage,
               annotations: canvas.annotations,
               canvasSize: canvas.bounds.size
           ) {
            finalImage = composite
        } else {
            finalImage = baseImage
        }

        finishWithFlash(image: finalImage, on: screen, optionHeld: optionHeld, forceClipboard: forceClipboard)
    }

    /// 先触发快门闪光，在白光最亮时撤掉遮罩和工具栏，再自然淡出露出桌面；若首次存文件需要弹窗选目录，则先撤遮罩。
    private func finishWithFlash(image: CGImage, on screen: NSScreen, optionHeld: Bool, forceClipboard: Bool) {
        guard !stopped, !confirming else { return }
        confirming = true
        removeEventMonitors()

        let destination: SaveDestination = forceClipboard
            ? .clipboard
            : AppPreferences.destination.resolving(optionHeld: optionHeld)
        let needsFolderPicker = (destination == .file || destination == .both) && AppPreferences.saveDirectory == nil

        if needsFolderPicker {
            teardown()
            onComplete?(image, screen, optionHeld, forceClipboard, false)
            return
        }

        // 保持强引用直到闪屏到达峰值并完成 teardown
        FlashWindow.show(on: screen) {
            self.teardown()
        }
        onComplete?(image, screen, optionHeld, forceClipboard, true)
    }

    // MARK: - 坐标、裁剪与选区手柄

    private var hasActiveSelection: Bool {
        switch phase {
        case .adjusting, .annotating: return true
        case .selecting: return false
        }
    }

    private func crop(_ rect: NSRect, on screen: NSScreen) -> CGImage? {
        let id = displayID(screen)
        guard let full = snapshots[id] else { return nil }
        let scaleX = CGFloat(full.width) / max(screen.frame.width, 1)
        let scaleY = CGFloat(full.height) / max(screen.frame.height, 1)
        var pixelRect = CGRect(
            x: rect.origin.x * scaleX,
            y: rect.origin.y * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        ).integral
        let imageBounds = CGRect(x: 0, y: 0, width: full.width, height: full.height)
        pixelRect = pixelRect.intersection(imageBounds)
        guard !pixelRect.isNull, pixelRect.width >= 2, pixelRect.height >= 2 else { return nil }
        return full.cropping(to: pixelRect)
    }

    private func snapRect(_ rect: NSRect, in bounds: NSRect) -> NSRect {
        let minX = max(0, min(bounds.width - 2, rect.minX.rounded()))
        let minY = max(0, min(bounds.height - 2, rect.minY.rounded()))
        let maxX = max(minX + 2, min(bounds.width, rect.maxX.rounded()))
        let maxY = max(minY + 2, min(bounds.height, rect.maxY.rounded()))
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func hitSelectionHandle(point: NSPoint, in rect: NSRect) -> ResizeHandle? {
        let hitRadius: CGFloat = 7
        for handle in ResizeHandle.allCases {
            let center = selectionHandlePoint(handle, in: rect)
            let box = NSRect(
                x: center.x - hitRadius,
                y: center.y - hitRadius,
                width: hitRadius * 2,
                height: hitRadius * 2
            )
            if box.contains(point) { return handle }
        }
        return nil
    }

    private func selectionHandlePoint(_ handle: ResizeHandle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .topLeft:      return NSPoint(x: rect.minX, y: rect.minY)
        case .topCenter:    return NSPoint(x: rect.midX, y: rect.minY)
        case .topRight:     return NSPoint(x: rect.maxX, y: rect.minY)
        case .middleLeft:   return NSPoint(x: rect.minX, y: rect.midY)
        case .middleRight:  return NSPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft:   return NSPoint(x: rect.minX, y: rect.maxY)
        case .bottomCenter: return NSPoint(x: rect.midX, y: rect.maxY)
        case .bottomRight:  return NSPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    private func resizedSelectionRect(original: NSRect, handle: ResizeHandle, point: NSPoint, in bounds: NSRect) -> NSRect {
        let minDim: CGFloat = 10
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX = min(max(0, point.x), maxX - minDim)
            minY = min(max(0, point.y), maxY - minDim)
        case .topCenter:
            minY = min(max(0, point.y), maxY - minDim)
        case .topRight:
            maxX = max(min(bounds.width, point.x), minX + minDim)
            minY = min(max(0, point.y), maxY - minDim)
        case .middleLeft:
            minX = min(max(0, point.x), maxX - minDim)
        case .middleRight:
            maxX = max(min(bounds.width, point.x), minX + minDim)
        case .bottomLeft:
            minX = min(max(0, point.x), maxX - minDim)
            maxY = max(min(bounds.height, point.y), minY + minDim)
        case .bottomCenter:
            maxY = max(min(bounds.height, point.y), minY + minDim)
        case .bottomRight:
            maxX = max(min(bounds.width, point.x), minX + minDim)
            maxY = max(min(bounds.height, point.y), minY + minDim)
        }

        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func cursor(for handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .middleLeft, .middleRight:
            return .resizeLeftRight
        case .topCenter, .bottomCenter:
            return .resizeUpDown
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return .crosshair
        }
    }

    /// 窗口 bounds 转到该屏幕遮罩的左上角坐标系，并裁到屏幕内。
    private func windowLocalRect(_ info: WindowInfo, on screen: NSScreen) -> NSRect? {
        let appKit = WindowPicker.quartzToAppKit(rect: info.bounds)
        let local = NSRect(
            x: appKit.minX - screen.frame.minX,
            y: screen.frame.maxY - appKit.maxY,
            width: appKit.width,
            height: appKit.height
        )
        let visible = local.intersection(NSRect(origin: .zero, size: screen.frame.size))
        guard visible.width >= 2, visible.height >= 2 else { return nil }
        return visible
    }

    // MARK: - 遮罩绘制同步

    private func focusKeyWindow() {
        guard !stopped else { return }
        let mouse = NSEvent.mouseLocation
        let window = windows.first { $0.targetScreen.frame.contains(mouse) } ?? windows.first
        window?.makeKey()
        if let window {
            window.makeFirstResponder(window.overlayView)
        }
    }

    private func updateHover() {
        guard case .selecting = phase, dragMode == nil, !stopped else { return }
        let mouse = NSEvent.mouseLocation
        let info = WindowPicker.windowUnderMouse()
        for window in windows {
            let screenFrame = window.targetScreen.frame
            window.overlayView.showsHint = screenFrame.contains(mouse)
            guard let info else {
                window.overlayView.windowHighlight = nil
                window.overlayView.needsDisplay = true
                continue
            }
            let appKitRect = WindowPicker.quartzToAppKit(rect: info.bounds)
            guard appKitRect.intersects(screenFrame) else {
                window.overlayView.windowHighlight = nil
                window.overlayView.needsDisplay = true
                continue
            }
            window.overlayView.windowHighlight = NSRect(
                x: appKitRect.origin.x - screenFrame.origin.x,
                y: screenFrame.maxY - appKitRect.maxY,
                width: appKitRect.width,
                height: appKitRect.height
            )
            window.overlayView.needsDisplay = true
        }
    }

    private func showSelection(rect: NSRect?, on screen: NSScreen, showHandles: Bool) {
        let targetID = displayID(screen)
        let scale = screen.backingScaleFactor
        let label = rect.map { String(format: "%.0f × %.0f", $0.width * scale, $0.height * scale) }
        for window in windows {
            if displayID(window.targetScreen) == targetID {
                window.overlayView.selectionRect = rect
                window.overlayView.sizeLabel = label
                window.overlayView.showsSelectionHandles = showHandles
            } else {
                window.overlayView.selectionRect = nil
                window.overlayView.sizeLabel = nil
                window.overlayView.showsSelectionHandles = false
            }
            window.overlayView.windowHighlight = nil
            window.overlayView.showsHint = false
            window.overlayView.needsDisplay = true
        }
    }

    private func clearWindowHighlights() {
        for window in windows {
            window.overlayView.windowHighlight = nil
            window.overlayView.showsHint = false
        }
    }

    private func focus(_ screen: NSScreen) {
        if let window = overlayWindow(for: screen) {
            window.makeKey()
            window.makeFirstResponder(window.overlayView)
        }
    }

    private func overlayWindow(for screen: NSScreen) -> CaptureOverlayWindow? {
        let id = displayID(screen)
        return windows.first { displayID($0.targetScreen) == id }
    }

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        ScreenCapture.displayID(for: screen)
    }

    private func screenContaining(_ point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.screens.first
    }

    private func localPoint(_ mouse: NSPoint, on screen: NSScreen) -> NSPoint {
        NSPoint(x: mouse.x - screen.frame.minX, y: screen.frame.maxY - mouse.y)
    }

    private func clamp(_ point: NSPoint, to screen: NSScreen) -> NSPoint {
        NSPoint(
            x: min(max(0, point.x), screen.frame.width),
            y: min(max(0, point.y), screen.frame.height)
        )
    }

    private func makeRect(from a: NSPoint, to b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

// MARK: - FloatingAnnotationToolbarDelegate

extension CaptureSession: FloatingAnnotationToolbarDelegate {
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectTool tool: AnnotationTool?) {
        activeCanvas?.commitTextEditingIfNeeded()

        switch phase {
        case .selecting:
            return

        case .adjusting(let screen, let rect):
            if let tool {
                enterAnnotating(screen: screen, rect: rect, tool: tool)
            }

        case .annotating(let screen, let rect):
            if let tool {
                activeCanvas?.currentTool = tool
                activeCanvas?.isDrawingEnabled = true
                handleMouseMoved()
            } else if activeCanvas?.annotations.isEmpty == true {
                // 尚未画出任何标注时，取消工具选中即可回到调框态继续微调选区
                activeCanvas?.removeFromSuperview()
                activeCanvas = nil
                phase = .adjusting(screen: screen, rect: rect)
                showSelection(rect: rect, on: screen, showHandles: true)
                handleMouseMoved()
            } else {
                // 已有标注时，进入纯选择/移动模式（不绘制新标注）
                activeCanvas?.isDrawingEnabled = false
                handleMouseMoved()
            }
        }
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectColor color: NSColor) {
        activeCanvas?.applyColor(color)
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectLineWidth width: CGFloat) {
        activeCanvas?.applyLineWidth(width)
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectDashPattern pattern: [CGFloat]) {
        activeCanvas?.applyDashPattern(pattern)
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectFontName name: String) {
        activeCanvas?.currentFontName = name
        activeCanvas?.applyFontStyle()
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectFontSize size: CGFloat) {
        activeCanvas?.currentFontSize = size
        activeCanvas?.applyFontStyle()
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didToggleBold isBold: Bool) {
        activeCanvas?.isBold = isBold
        activeCanvas?.applyFontStyle()
    }

    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didToggleItalic isItalic: Bool) {
        activeCanvas?.isItalic = isItalic
        activeCanvas?.applyFontStyle()
    }

    func floatingToolbarDidUndo(_ toolbar: FloatingAnnotationToolbar) {
        performUndo()
    }

    func floatingToolbarDidCancel(_ toolbar: FloatingAnnotationToolbar) {
        cancel()
    }

    func floatingToolbarDidConfirm(_ toolbar: FloatingAnnotationToolbar) {
        confirmCapture(forceClipboard: false)
    }
}

// MARK: - 遮罩窗口与视图

private final class CaptureOverlayWindow: NSWindow {
    let targetScreen: NSScreen
    let overlayView: CaptureOverlayView

    init(screen: NSScreen, image: CGImage?) {
        self.targetScreen = screen
        let view = CaptureOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.backgroundImage = image
        self.overlayView = view
        super.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        // 不透明窗口才会在整块区域内收到点击。
        isOpaque = true
        backgroundColor = .black
        // 高于菜单栏与 Dock，同时低于系统输入法候选词窗口，保证文字标注时中文输入法正常弹出。
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        hasShadow = false
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class CaptureOverlayView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var backgroundImage: CGImage?
    override var isOpaque: Bool { backgroundImage != nil }
    override var mouseDownCanMoveWindow: Bool { false }

    var windowHighlight: NSRect?
    var selectionRect: NSRect?
    var sizeLabel: String?
    var showsHint = false
    var showsSelectionHandles = false

    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?
    var onRightMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightMouseDown?()
    }

    override func draw(_ dirtyRect: NSRect) {
        drawBackground()
        NSColor(white: 0, alpha: 0.32).setFill()
        bounds.fill()

        if let selection = selectionRect, selection.width >= 1, selection.height >= 1 {
            punch(selection)
            drawSelectionBorder(selection, showHandles: showsSelectionHandles)
            if let sizeLabel { drawLabel(sizeLabel, near: selection) }
        } else if let highlight = windowHighlight?.intersection(bounds), highlight.width > 1, highlight.height > 1 {
            punch(highlight)
            FloatingAnnotationToolbar.accentGreen.setStroke()
            let border = NSBezierPath(rect: highlight.insetBy(dx: 1, dy: 1))
            border.lineWidth = 2
            border.stroke()
        }

        if showsHint, selectionRect == nil {
            drawHint()
        }
    }

    private func drawBackground() {
        guard let image = backgroundImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: bounds)
        ctx.restoreGState()
    }

    /// 选区内重画快照，去掉暗色。不用全透明，避免点击穿透。
    private func punch(_ rect: NSRect) {
        guard let image = backgroundImage, let ctx = NSGraphicsContext.current?.cgContext else {
            NSColor(white: 1, alpha: 0.01).setFill()
            rect.fill()
            return
        }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        let flipped = CGRect(
            x: rect.origin.x,
            y: bounds.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        ctx.clip(to: flipped)
        ctx.draw(image, in: bounds)
        ctx.restoreGState()
    }

    /// 仿微信风格的清爽绿色选区边框与 8 个控制点
    private func drawSelectionBorder(_ rect: NSRect, showHandles: Bool) {
        let accent = FloatingAnnotationToolbar.accentGreen
        accent.setStroke()
        let borderRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let border = NSBezierPath(rect: borderRect)
        border.lineWidth = 2
        border.stroke()

        guard showHandles else { return }

        let handleSize: CGFloat = 6
        let half = handleSize / 2
        let points = [
            NSPoint(x: rect.minX, y: rect.minY),
            NSPoint(x: rect.midX, y: rect.minY),
            NSPoint(x: rect.maxX, y: rect.minY),
            NSPoint(x: rect.minX, y: rect.midY),
            NSPoint(x: rect.maxX, y: rect.midY),
            NSPoint(x: rect.minX, y: rect.maxY),
            NSPoint(x: rect.midX, y: rect.maxY),
            NSPoint(x: rect.maxX, y: rect.maxY),
        ]
        accent.setFill()
        for pt in points {
            let box = NSRect(x: pt.x - half, y: pt.y - half, width: handleSize, height: handleSize)
            NSBezierPath(rect: box).fill()
        }
    }

    private static let labelTextColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private static let labelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
        .foregroundColor: labelTextColor,
    ]
    private static let hintAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: labelTextColor,
    ]

    private func drawLabel(_ text: String, near rect: NSRect) {
        let attrs = Self.labelAttributes
        let size = (text as NSString).size(withAttributes: attrs)
        var origin = NSPoint(x: rect.minX + 4, y: rect.minY - size.height - 6)
        if origin.y < 6 {
            origin.y = rect.minY + 6
        }
        if origin.x + size.width + 10 > bounds.maxX {
            origin.x = max(6, bounds.maxX - size.width - 10)
        }
        let background = NSRect(
            x: origin.x - 5,
            y: origin.y - 2,
            width: size.width + 10,
            height: size.height + 4
        )
        NSColor(white: 0, alpha: 0.68).setFill()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func drawHint() {
        let text = "Drag to select   ·   Click a window   ·   Right-click / Esc to cancel"
        let attrs = Self.hintAttributes
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: (bounds.width - size.width) / 2, y: 36)
        let background = NSRect(
            x: origin.x - 10,
            y: origin.y - 6,
            width: size.width + 20,
            height: size.height + 12
        )
        NSColor(white: 0, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: background, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }
}
