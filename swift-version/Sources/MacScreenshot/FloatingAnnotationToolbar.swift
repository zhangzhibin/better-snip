import Cocoa

protocol FloatingAnnotationToolbarDelegate: AnyObject {
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectTool tool: AnnotationTool?)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectColor color: NSColor)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectLineWidth width: CGFloat)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectDashPattern pattern: [CGFloat])
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectFontName name: String)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didSelectFontSize size: CGFloat)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didToggleBold isBold: Bool)
    func floatingToolbar(_ toolbar: FloatingAnnotationToolbar, didToggleItalic isItalic: Bool)
    func floatingToolbarDidUndo(_ toolbar: FloatingAnnotationToolbar)
    func floatingToolbarDidCancel(_ toolbar: FloatingAnnotationToolbar)
    func floatingToolbarDidConfirm(_ toolbar: FloatingAnnotationToolbar)
}

/// 仿微信/飞书的截图悬浮标注工具栏：主栏（工具 + 撤销/取消/完成）+ 按需展开的属性副栏。
/// 全程不使用 NSPopUpButton，避免弹出菜单被全屏遮罩窗口层级遮挡。
final class FloatingAnnotationToolbar: NSView {
    weak var delegate: FloatingAnnotationToolbarDelegate?

    /// 柔和克制的翡翠绿（适配浅色/深色外观，避免荧光刺眼）
    static let accentGreen = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.22, green: 0.67, blue: 0.44, alpha: 1.0)
            : NSColor(srgbRed: 0.13, green: 0.56, blue: 0.35, alpha: 1.0)
    }

    private(set) var activeTool: AnnotationTool?
    private(set) var currentColor: NSColor = .systemRed
    private(set) var currentLineWidth: CGFloat = 2.5
    private(set) var currentDashIndex: Int = 0
    var currentDashPattern: [CGFloat] {
        currentDashIndex < dashSpecs.count ? dashSpecs[currentDashIndex].0 : []
    }
    private(set) var currentFontName: String = "system"
    private(set) var currentFontSize: CGFloat = 16
    private(set) var isBold: Bool = false
    private(set) var isItalic: Bool = false

    private let mainCard = FloatingCardView()
    private let optionsCard = FloatingCardView()
    private let mainStack = NSStackView()
    private let optionsStack = NSStackView()

    private var toolButtons: [(AnnotationTool, HoverIconButton)] = []
    private var undoButton: HoverIconButton!
    private var cancelButton: HoverIconButton!
    private var confirmButton: HoverIconButton!

    private var widthButtons: [(CGFloat, DotOptionButton)] = []
    private var dashButtons: [([CGFloat], DashOptionButton)] = []
    private var colorButtons: [(NSColor, ColorSwatchButton)] = []
    private var fontButtons: [(String, PillToggleButton)] = []
    private var fontSizeButtons: [(CGFloat, PillToggleButton)] = []
    private var boldButton: PillToggleButton?
    private var italicButton: PillToggleButton?

    var mainBarFrame: NSRect { mainCard.frame }
    var optionsBarFrame: NSRect { optionsCard.frame }
    var isOptionsBarVisible: Bool { !optionsCard.isHidden }

    private var lastSelection: NSRect = .zero
    private var lastContainerBounds: NSRect = .zero

    private let toolSpecs: [(AnnotationTool, String, String)] = [
        (.rect, "rectangle", "Rectangle"),
        (.ellipse, "circle", "Ellipse"),
        (.arrow, "arrow.up.right", "Arrow"),
        (.line, "line.diagonal", "Line"),
        (.freehand, "pencil.tip", "Freehand"),
        (.mosaic, "square.grid.3x3.fill", "Mosaic"),
        (.text, "textformat", "Text"),
    ]

    private let colorPalette: [(NSColor, String)] = [
        (.systemRed, "Red"),
        (.systemBlue, "Blue"),
        (.systemGreen, "Green"),
        (.systemYellow, "Yellow"),
        (.black, "Black"),
        (.white, "White"),
    ]

    private let widthSpecs: [(CGFloat, CGFloat, String)] = [
        (1, 5, "Thin"),
        (2.5, 8, "Medium"),
        (5, 11, "Thick"),
    ]

    private let dashSpecs: [([CGFloat], String)] = [
        ([], "Solid"),
        ([8, 4], "Dashed"),
        ([2, 4], "Dotted"),
        ([8, 4, 2, 4], "Dash-Dot"),
    ]

    private let fontSpecs: [(String, String)] = [
        ("system", "Sans"),
        ("mono", "Mono"),
        ("serif", "Serif"),
    ]

    private let fontSizeSpecs: [CGFloat] = [12, 16, 24, 36]

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    // 空白区域不拦截点击，仅两张悬浮卡片接收鼠标事件
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if !optionsCard.isHidden, optionsCard.frame.contains(local) {
            return optionsCard.hitTest(local)
        }
        if mainCard.frame.contains(local) {
            return mainCard.hitTest(local)
        }
        return nil
    }

    func contains(pointInSuperview point: NSPoint) -> Bool {
        let local = convert(point, from: superview)
        if mainCard.frame.contains(local) { return true }
        if !optionsCard.isHidden, optionsCard.frame.contains(local) { return true }
        return false
    }

    override func resetCursorRects() {
        addCursorRect(mainCard.frame, cursor: .arrow)
        if !optionsCard.isHidden {
            addCursorRect(optionsCard.frame, cursor: .arrow)
        }
    }

    // MARK: - 公共控制

    func setCanUndo(_ canUndo: Bool) {
        undoButton.isEnabled = canUndo
        undoButton.alphaValue = canUndo ? 1.0 : 0.35
    }

    func setActiveTool(_ tool: AnnotationTool?) {
        activeTool = tool
        updateToolButtons()
        rebuildOptionsBar(for: tool)
        relayout()
    }

    /// 选中画布上已有标注时，同步副栏显示的当前样式
    func sync(from annotation: Annotation?) {
        guard let ann = annotation else {
            if activeTool == nil {
                rebuildOptionsBar(for: nil)
                relayout()
            }
            return
        }
        currentColor = ann.color
        if ann.tool == .mosaic {
            if ann.brushWidth <= 20 { currentLineWidth = 1 }
            else if ann.brushWidth <= 36 { currentLineWidth = 2.5 }
            else { currentLineWidth = 5 }
        } else {
            currentLineWidth = ann.lineWidth
        }
        if let idx = dashSpecs.firstIndex(where: { $0.0 == ann.dashPattern }) {
            currentDashIndex = idx
        }
        if ann.tool == .text {
            currentFontSize = ann.font.pointSize
            isBold = ann.isBold
            isItalic = ann.isItalic
            let family = ann.font.familyName?.lowercased() ?? ""
            if family.contains("georgia") {
                currentFontName = "serif"
            } else if ann.font.isFixedPitch {
                currentFontName = "mono"
            } else {
                currentFontName = "system"
            }
        }
        rebuildOptionsBar(for: activeTool ?? ann.tool)
        relayout()
    }

    /// 按选区和所在屏幕边界计算悬浮工具栏位置（自动避让上下左右边缘）
    func layout(near selection: NSRect, in containerBounds: NSRect) {
        lastSelection = selection
        lastContainerBounds = containerBounds
        frame = containerBounds
        relayout()
    }

    // MARK: - 布局

    private func relayout() {
        guard lastContainerBounds.width > 0, lastContainerBounds.height > 0 else { return }
        let selection = lastSelection
        let container = lastContainerBounds
        let margin: CGFloat = 8
        let barGap: CGFloat = 6
        let edgePad: CGFloat = 8

        let mainSize = NSSize(
            width: ceil(mainStack.fittingSize.width) + 16,
            height: 40
        )

        let hasOptions = !optionsCard.isHidden
        var optionsSize = NSSize.zero
        if hasOptions {
            optionsSize = NSSize(
                width: ceil(optionsStack.fittingSize.width) + 16,
                height: 36
            )
        }

        let totalHeight = mainSize.height + (hasOptions ? barGap + optionsSize.height : 0)

        let mainY: CGFloat
        let optionsAboveMain: Bool

        if selection.maxY + margin + totalHeight <= container.maxY - edgePad {
            // 优先放选区下方，副栏在主栏下方
            mainY = selection.maxY + margin
            optionsAboveMain = false
        } else if selection.minY - margin - totalHeight >= container.minY + edgePad {
            // 下方空间不足则翻到选区上方，主栏贴近选区顶边，副栏在主栏上方
            mainY = selection.minY - margin - mainSize.height
            optionsAboveMain = true
        } else {
            // 全屏或超高选区：浮在选区内部底边，副栏在主栏上方
            let bottomLimit = min(selection.maxY, container.maxY) - margin
            mainY = max(container.minY + edgePad, bottomLimit - mainSize.height)
            optionsAboveMain = true
        }

        let mainX = clampX(preferredRight: selection.maxX, width: mainSize.width, in: container, pad: edgePad)
        mainCard.frame = NSRect(origin: NSPoint(x: mainX, y: mainY), size: mainSize)
        mainCard.layoutSubtreeIfNeeded()

        if hasOptions {
            let optY = optionsAboveMain
                ? mainY - barGap - optionsSize.height
                : mainY + mainSize.height + barGap
            let optX = clampX(preferredRight: mainCard.frame.maxX, width: optionsSize.width, in: container, pad: edgePad)
            optionsCard.frame = NSRect(origin: NSPoint(x: optX, y: optY), size: optionsSize)
            optionsCard.layoutSubtreeIfNeeded()
        }

        window?.invalidateCursorRects(for: self)
    }

    private func clampX(preferredRight: CGFloat, width: CGFloat, in container: NSRect, pad: CGFloat) -> CGFloat {
        let minX = container.minX + pad
        let maxX = max(minX, container.maxX - pad - width)
        return min(max(preferredRight - width, minX), maxX)
    }

    // MARK: - 构建主栏

    private func setupUI() {
        mainStack.orientation = .horizontal
        mainStack.spacing = 2
        mainStack.alignment = .centerY
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainCard.contentContainer.addSubview(mainStack)
        let mainTrailing = mainStack.trailingAnchor.constraint(equalTo: mainCard.contentContainer.trailingAnchor, constant: -8)
        mainTrailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: mainCard.contentContainer.leadingAnchor, constant: 8),
            mainTrailing,
            mainStack.centerYAnchor.constraint(equalTo: mainCard.contentContainer.centerYAnchor),
        ])

        for (tool, symbol, tip) in toolSpecs {
            let btn = HoverIconButton(symbolName: symbol, tooltip: tip)
            btn.onClick = { [weak self] in
                self?.toggleTool(tool)
            }
            toolButtons.append((tool, btn))
            mainStack.addArrangedSubview(btn)
        }

        mainStack.addArrangedSubview(makeDivider())

        undoButton = HoverIconButton(symbolName: "arrow.uturn.backward", tooltip: "Undo (⌘Z)")
        undoButton.onClick = { [weak self] in
            guard let self else { return }
            self.delegate?.floatingToolbarDidUndo(self)
        }
        mainStack.addArrangedSubview(undoButton)
        setCanUndo(false)

        cancelButton = HoverIconButton(symbolName: "xmark", tooltip: "Cancel (Esc)", fixedTint: .systemRed)
        cancelButton.onClick = { [weak self] in
            guard let self else { return }
            self.delegate?.floatingToolbarDidCancel(self)
        }
        mainStack.addArrangedSubview(cancelButton)

        confirmButton = HoverIconButton(symbolName: "checkmark", tooltip: confirmTooltip(), fixedTint: Self.accentGreen)
        confirmButton.onClick = { [weak self] in
            guard let self else { return }
            self.delegate?.floatingToolbarDidConfirm(self)
        }
        mainStack.addArrangedSubview(confirmButton)

        optionsStack.orientation = .horizontal
        optionsStack.spacing = 4
        optionsStack.alignment = .centerY
        optionsStack.translatesAutoresizingMaskIntoConstraints = false
        optionsCard.contentContainer.addSubview(optionsStack)
        let optionsTrailing = optionsStack.trailingAnchor.constraint(equalTo: optionsCard.contentContainer.trailingAnchor, constant: -8)
        optionsTrailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            optionsStack.leadingAnchor.constraint(equalTo: optionsCard.contentContainer.leadingAnchor, constant: 8),
            optionsTrailing,
            optionsStack.centerYAnchor.constraint(equalTo: optionsCard.contentContainer.centerYAnchor),
        ])
        optionsCard.isHidden = true

        addSubview(mainCard)
        addSubview(optionsCard)
    }

    private func confirmTooltip() -> String {
        switch AppPreferences.destination {
        case .clipboard:
            return "Copy to Clipboard (Return · ⌥ Save to File)"
        case .file:
            return "Save to File (Return · ⌥ Copy to Clipboard)"
        case .both:
            return "Save to Clipboard & File (Return)"
        }
    }

    // MARK: - 构建副栏

    private func rebuildOptionsBar(for tool: AnnotationTool?) {
        for view in optionsStack.arrangedSubviews {
            optionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        widthButtons.removeAll()
        dashButtons.removeAll()
        colorButtons.removeAll()
        fontButtons.removeAll()
        fontSizeButtons.removeAll()
        boldButton = nil
        italicButton = nil

        guard let tool, tool != .crop else {
            optionsCard.isHidden = true
            return
        }

        switch tool {
        case .rect, .ellipse, .arrow, .line, .freehand:
            addWidthOptions()
            optionsStack.addArrangedSubview(makeDivider(height: 16))
            addDashOptions()
            optionsStack.addArrangedSubview(makeDivider(height: 16))
            addColorOptions()

        case .mosaic:
            addWidthOptions()

        case .text:
            addFontOptions()
            optionsStack.addArrangedSubview(makeDivider(height: 16))
            addFontSizeOptions()
            optionsStack.addArrangedSubview(makeDivider(height: 16))
            addTextStyleOptions()
            optionsStack.addArrangedSubview(makeDivider(height: 16))
            addColorOptions()

        case .crop:
            optionsCard.isHidden = true
            return
        }

        optionsCard.isHidden = false
    }

    private func addWidthOptions() {
        for (width, dotSize, tip) in widthSpecs {
            let btn = DotOptionButton(dotDiameter: dotSize, tooltip: tip)
            btn.isSelectedOption = abs(currentLineWidth - width) < 0.2
            btn.onClick = { [weak self] in
                guard let self else { return }
                self.currentLineWidth = width
                self.updateOptionHighlights()
                self.delegate?.floatingToolbar(self, didSelectLineWidth: width)
            }
            widthButtons.append((width, btn))
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func addDashOptions() {
        for (idx, (pattern, tip)) in dashSpecs.enumerated() {
            let btn = DashOptionButton(pattern: pattern, tooltip: tip)
            btn.isSelectedOption = (idx == currentDashIndex)
            btn.onClick = { [weak self] in
                guard let self else { return }
                self.currentDashIndex = idx
                self.updateOptionHighlights()
                self.delegate?.floatingToolbar(self, didSelectDashPattern: pattern)
            }
            dashButtons.append((pattern, btn))
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func addColorOptions() {
        for (color, tip) in colorPalette {
            let btn = ColorSwatchButton(swatchColor: color, tooltip: tip)
            btn.isSelectedOption = colorsMatch(currentColor, color)
            btn.onClick = { [weak self] in
                guard let self else { return }
                self.currentColor = color
                self.updateOptionHighlights()
                self.delegate?.floatingToolbar(self, didSelectColor: color)
            }
            colorButtons.append((color, btn))
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func addFontOptions() {
        for (name, title) in fontSpecs {
            let btn = PillToggleButton(title: title, tooltip: title)
            btn.isSelectedOption = (currentFontName == name)
            btn.onClick = { [weak self] in
                guard let self else { return }
                self.currentFontName = name
                self.updateOptionHighlights()
                self.delegate?.floatingToolbar(self, didSelectFontName: name)
            }
            fontButtons.append((name, btn))
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func addFontSizeOptions() {
        for size in fontSizeSpecs {
            let btn = PillToggleButton(title: "\(Int(size))", tooltip: "Font size \(Int(size))")
            btn.isSelectedOption = abs(currentFontSize - size) < 0.5
            btn.onClick = { [weak self] in
                guard let self else { return }
                self.currentFontSize = size
                self.updateOptionHighlights()
                self.delegate?.floatingToolbar(self, didSelectFontSize: size)
            }
            fontSizeButtons.append((size, btn))
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func addTextStyleOptions() {
        let bold = PillToggleButton(title: "B", tooltip: "Bold", bold: true)
        bold.isSelectedOption = isBold
        bold.onClick = { [weak self] in
            guard let self else { return }
            self.isBold.toggle()
            self.updateOptionHighlights()
            self.delegate?.floatingToolbar(self, didToggleBold: self.isBold)
        }
        boldButton = bold
        optionsStack.addArrangedSubview(bold)

        let italic = PillToggleButton(title: "I", tooltip: "Italic", italic: true)
        italic.isSelectedOption = isItalic
        italic.onClick = { [weak self] in
            guard let self else { return }
            self.isItalic.toggle()
            self.updateOptionHighlights()
            self.delegate?.floatingToolbar(self, didToggleItalic: self.isItalic)
        }
        italicButton = italic
        optionsStack.addArrangedSubview(italic)
    }

    // MARK: - 状态刷新

    private func toggleTool(_ tool: AnnotationTool) {
        let next: AnnotationTool? = (activeTool == tool) ? nil : tool
        activeTool = next
        updateToolButtons()
        rebuildOptionsBar(for: next)
        relayout()
        delegate?.floatingToolbar(self, didSelectTool: next)
    }

    private func updateToolButtons() {
        for (tool, btn) in toolButtons {
            btn.isActive = (tool == activeTool)
        }
    }

    private func updateOptionHighlights() {
        for (width, btn) in widthButtons {
            btn.isSelectedOption = abs(currentLineWidth - width) < 0.2
        }
        for (idx, (_, btn)) in dashButtons.enumerated() {
            btn.isSelectedOption = (idx == currentDashIndex)
        }
        for (color, btn) in colorButtons {
            btn.isSelectedOption = colorsMatch(currentColor, color)
        }
        for (name, btn) in fontButtons {
            btn.isSelectedOption = (currentFontName == name)
        }
        for (size, btn) in fontSizeButtons {
            btn.isSelectedOption = abs(currentFontSize - size) < 0.5
        }
        boldButton?.isSelectedOption = isBold
        italicButton?.isSelectedOption = isItalic
    }

    private func colorsMatch(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else {
            return a == b
        }
        return abs(ca.redComponent - cb.redComponent) < 0.05
            && abs(ca.greenComponent - cb.greenComponent) < 0.05
            && abs(ca.blueComponent - cb.blueComponent) < 0.05
    }

    private func makeDivider(height: CGFloat = 20) -> NSView {
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.separatorColor.cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(line)
        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalToConstant: 9),
            wrapper.heightAnchor.constraint(equalToConstant: height),
            line.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: height),
        ])
        return wrapper
    }
}

// MARK: - 悬浮卡片底板

private final class FloatingCardView: NSView {
    let contentContainer = NSVisualEffectView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.28)
            s.shadowBlurRadius = 12
            s.shadowOffset = NSSize(width: 0, height: -2)
            return s
        }()

        contentContainer.material = .popover
        contentContainer.blendingMode = .withinWindow
        contentContainer.state = .active
        contentContainer.wantsLayer = true
        contentContainer.layer?.cornerRadius = 8
        contentContainer.layer?.masksToBounds = true
        contentContainer.layer?.borderWidth = 0.75
        contentContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        contentContainer.autoresizingMask = [.width, .height]
        addSubview(contentContainer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        contentContainer.frame = bounds
    }
}

// MARK: - 图标按钮

private final class HoverIconButton: NSView {
    var onClick: (() -> Void)?
    var isEnabled: Bool = true
    var isActive: Bool = false { didSet { needsDisplay = true } }

    private let symbolName: String
    private let fixedTint: NSColor?
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: 30, height: 30) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(symbolName: String, tooltip: String, fixedTint: NSColor? = nil) {
        self.symbolName = symbolName
        self.fixedTint = fixedTint
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        self.toolTip = tooltip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        if isActive {
            FloatingAnnotationToolbar.accentGreen.withAlphaComponent(0.14).setFill()
            pill.fill()
        } else if isHovered && isEnabled {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            pill.fill()
        }

        let tint: NSColor
        if let fixedTint {
            tint = fixedTint
        } else if isActive {
            tint = FloatingAnnotationToolbar.accentGreen
        } else {
            tint = .labelColor
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: fixedTint != nil ? .semibold : .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?.withSymbolConfiguration(cfg) else { return }
        let size = img.size
        let rect = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        img.draw(in: rect)
    }
}

// MARK: - 线宽圆点按钮

private final class DotOptionButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedOption: Bool = false { didSet { needsDisplay = true } }

    private let dotDiameter: CGFloat
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 24) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(dotDiameter: CGFloat, tooltip: String) {
        self.dotDiameter = dotDiameter
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        self.toolTip = tooltip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        if isSelectedOption {
            FloatingAnnotationToolbar.accentGreen.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }

        let d = dotDiameter
        let rect = NSRect(x: (bounds.width - d) / 2, y: (bounds.height - d) / 2, width: d, height: d)
        (isSelectedOption ? FloatingAnnotationToolbar.accentGreen : NSColor.labelColor).setFill()
        NSBezierPath(ovalIn: rect).fill()
    }
}

// MARK: - 虚线样式按钮

private final class DashOptionButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedOption: Bool = false { didSet { needsDisplay = true } }

    private let pattern: [CGFloat]
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 24) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(pattern: [CGFloat], tooltip: String) {
        self.pattern = pattern
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 24))
        self.toolTip = tooltip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        if isSelectedOption {
            FloatingAnnotationToolbar.accentGreen.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }

        let path = NSBezierPath()
        let y = bounds.midY
        path.move(to: NSPoint(x: 4, y: y))
        path.line(to: NSPoint(x: bounds.width - 4, y: y))
        path.lineWidth = 2
        if !pattern.isEmpty {
            let scaled = pattern.map { max(1.5, $0 * 0.55) }
            path.setLineDash(scaled, count: scaled.count, phase: 0)
        }
        (isSelectedOption ? FloatingAnnotationToolbar.accentGreen : NSColor.labelColor).setStroke()
        path.stroke()
    }
}

// MARK: - 颜色色块按钮

private final class ColorSwatchButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedOption: Bool = false { didSet { needsDisplay = true } }

    private let swatchColor: NSColor
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 22) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(swatchColor: NSColor, tooltip: String) {
        self.swatchColor = swatchColor
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.toolTip = tooltip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        if isSelectedOption {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 1.75
            FloatingAnnotationToolbar.accentGreen.setStroke()
            ring.stroke()
        } else if isHovered {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 1
            NSColor.labelColor.withAlphaComponent(0.3).setStroke()
            ring.stroke()
        }

        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4))
        swatchColor.setFill()
        circle.fill()
        if swatchColor == .white || swatchColor == .systemYellow || swatchColor == .black {
            NSColor.separatorColor.setStroke()
            circle.lineWidth = 0.75
            circle.stroke()
        }
    }
}

// MARK: - 文本属性胶囊按钮（字体 / 字号 / B / I）

private final class PillToggleButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedOption: Bool = false { didSet { needsDisplay = true } }

    private let title: String
    private let font: NSFont
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize {
        let textW = (title as NSString).size(withAttributes: [.font: font]).width
        return NSSize(width: max(22, ceil(textW) + 10), height: 22)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(title: String, tooltip: String, bold: Bool = false, italic: Bool = false) {
        self.title = title
        var f = bold ? NSFont.boldSystemFont(ofSize: 11.5) : NSFont.systemFont(ofSize: 11.5, weight: .medium)
        if italic {
            f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
        }
        self.font = f
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 22))
        self.toolTip = tooltip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        if isSelectedOption {
            FloatingAnnotationToolbar.accentGreen.withAlphaComponent(0.14).setFill()
            pill.fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            pill.fill()
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isSelectedOption ? FloatingAnnotationToolbar.accentGreen : NSColor.labelColor,
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
        (title as NSString).draw(at: origin, withAttributes: attrs)
    }
}
