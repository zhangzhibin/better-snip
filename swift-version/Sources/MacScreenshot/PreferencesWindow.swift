import Cocoa

/// 快捷键、保存位置、默认写入剪贴板还是文件。
final class PreferencesWindow: NSWindow, NSWindowDelegate {
    var onSuspendShortcut: ((Bool) -> Void)?
    var onShortcutChanged: (() -> Void)?
    var onSkipPreviewChanged: (() -> Void)?
    var onClose: (() -> Void)?
    private var licensesWindow: NSWindow?

    private let recorder = ShortcutRecorder()
    private let destinationPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let skipPreviewCheckbox = NSButton(checkboxWithTitle: "Skip", target: nil, action: nil)
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let qualitySlider = NSSlider(value: 90, minValue: 1, maxValue: 100, target: nil, action: nil)
    private let qualityLabel = NSTextField(labelWithString: "90%")
    private let clipboardHighPrecisionCheckbox = NSButton(checkboxWithTitle: "Keep high precision (lossless TIFF + PNG)", target: nil, action: nil)
    private let pathLabel = NSTextField(labelWithString: "")
    private let screenRecordingStatus = NSTextField(labelWithString: "")
    private let screenRecordingButton = NSButton(title: "Grant Access…", target: nil, action: nil)

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 484),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "Preferences"
        isReleasedWhenClosed = false
        delegate = self

        let shortcutLabel = NSTextField(labelWithString: "Shortcut")
        let destinationLabel = NSTextField(labelWithString: "Save to")
        let previewLabel = NSTextField(labelWithString: "Preview")
        let formatLabel = NSTextField(labelWithString: "Format")
        let qualityTitle = NSTextField(labelWithString: "Quality")
        let clipboardLabel = NSTextField(labelWithString: "Clipboard")
        let folderLabel = NSTextField(labelWithString: "Folder")
        let screenRecordingTitle = NSTextField(labelWithString: "Screen Recording")
        for label in [shortcutLabel, destinationLabel, previewLabel, formatLabel, qualityTitle, clipboardLabel, folderLabel, screenRecordingTitle] {
            label.alignment = .right
            label.font = .systemFont(ofSize: 13)
        }

        recorder.onChange = { [weak self] keyCode, modifiers, character in
            AppPreferences.isHotkeyEnabled = true
            AppPreferences.hotkeyKeyCode = keyCode
            AppPreferences.hotkeyModifiers = modifiers
            AppPreferences.hotkeyCharacter = character
            self?.recorder.display = AppPreferences.shortcutDisplay()
            self?.onShortcutChanged?()
        }
        recorder.onReset = { [weak self] in
            AppPreferences.clearHotkey()
            self?.recorder.display = AppPreferences.shortcutDisplay()
            self?.onShortcutChanged?()
        }
        recorder.onFocus = { [weak self] focused in
            self?.onSuspendShortcut?(focused)
        }
        recorder.display = AppPreferences.shortcutDisplay()

        destinationPopup.addItems(withTitles: ["Clipboard", "File", "Clipboard and File"])
        destinationPopup.target = self
        destinationPopup.action = #selector(destinationChanged(_:))
        switch AppPreferences.destination {
        case .clipboard: destinationPopup.selectItem(at: 0)
        case .file: destinationPopup.selectItem(at: 1)
        case .both: destinationPopup.selectItem(at: 2)
        }

        skipPreviewCheckbox.state = AppPreferences.skipPreview ? .on : .off
        skipPreviewCheckbox.target = self
        skipPreviewCheckbox.action = #selector(skipPreviewChanged(_:))
        skipPreviewCheckbox.toolTip = "Save immediately, the same as confirming in the preview"

        formatPopup.addItems(withTitles: ["PNG", "Lossless PNG", "JPEG", "WebP"])
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged(_:))
        switch AppPreferences.imageFormat {
        case .png: formatPopup.selectItem(at: 0)
        case .losslessPng: formatPopup.selectItem(at: 1)
        case .jpeg: formatPopup.selectItem(at: 2)
        case .webp: formatPopup.selectItem(at: 3)
        }

        qualitySlider.minValue = 1
        qualitySlider.maxValue = 100
        qualitySlider.doubleValue = Double(AppPreferences.imageQuality)
        qualitySlider.isContinuous = true
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged(_:))
        qualityLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        qualityLabel.alignment = .right
        updateQualityControls()

        let qualityRow = NSStackView(views: [qualitySlider, qualityLabel])
        qualityRow.orientation = .horizontal
        qualityRow.alignment = .centerY
        qualitySlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        qualityLabel.setContentHuggingPriority(.required, for: .horizontal)

        clipboardHighPrecisionCheckbox.state = AppPreferences.clipboardHighPrecision ? .on : .off
        clipboardHighPrecisionCheckbox.target = self
        clipboardHighPrecisionCheckbox.action = #selector(clipboardHighPrecisionChanged(_:))
        clipboardHighPrecisionCheckbox.toolTip = "When off, Clipboard uses the same format and quality as saved files for smaller size"

        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.font = .systemFont(ofSize: 12)
        pathLabel.textColor = .secondaryLabelColor
        updatePathLabel()

        let chooseButton = NSButton(title: "Choose…", target: self, action: #selector(chooseFolder))
        chooseButton.bezelStyle = .rounded
        let revealButton = NSButton(title: "Show in Finder", target: self, action: #selector(revealFolder))
        revealButton.bezelStyle = .rounded

        let folderRow = NSStackView(views: [pathLabel, chooseButton, revealButton])
        folderRow.orientation = .horizontal
        folderRow.alignment = .centerY
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        screenRecordingStatus.font = .systemFont(ofSize: 13)
        screenRecordingButton.bezelStyle = .rounded
        screenRecordingButton.target = self
        screenRecordingButton.action = #selector(grantScreenRecording)
        let screenRecordingRow = NSStackView(views: [screenRecordingStatus, screenRecordingButton])
        screenRecordingRow.orientation = .horizontal
        screenRecordingRow.alignment = .centerY
        updateScreenRecordingControls()

        let hint = NSTextField(wrappingLabelWithString: "Hold Option to swap Clipboard and File. Skip preview saves immediately. Choose a folder the first time a file is saved. PNG merges similar colors automatically. Quality applies to JPEG and WebP. Turn on Clipboard high precision for lossless TIFF + PNG; otherwise Clipboard matches the file format and quality. Delete in the shortcut field turns the shortcut off.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let licensesButton = NSButton(title: "Licenses", target: self, action: #selector(showLicenses))
        licensesButton.bezelStyle = .rounded
        let restoreButton = NSButton(title: "Restore Defaults", target: self, action: #selector(restoreDefaults))
        restoreButton.bezelStyle = .rounded
        let buttonRow = NSStackView(views: [licensesButton, restoreButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSGridView(views: [
            [shortcutLabel, recorder],
            [destinationLabel, destinationPopup],
            [previewLabel, skipPreviewCheckbox],
            [formatLabel, formatPopup],
            [qualityTitle, qualityRow],
            [clipboardLabel, clipboardHighPrecisionCheckbox],
            [folderLabel, folderRow],
            [screenRecordingTitle, screenRecordingRow],
        ])
        grid.columnSpacing = 12
        grid.rowSpacing = 12
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        hint.translatesAutoresizingMaskIntoConstraints = false

        guard let content = contentView else { return }
        content.addSubview(grid)
        content.addSubview(hint)
        content.addSubview(buttonRow)
        recorder.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            recorder.widthAnchor.constraint(equalToConstant: 180),
            recorder.heightAnchor.constraint(equalToConstant: 28),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            hint.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            buttonRow.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 16),
            buttonRow.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
        ])
    }

    func windowWillClose(_ notification: Notification) {
        onSuspendShortcut?(false)
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateScreenRecordingControls()
    }

    func refreshShortcutField() {
        recorder.display = AppPreferences.shortcutDisplay()
        updateScreenRecordingControls()
    }

    func refreshSkipPreview() {
        skipPreviewCheckbox.state = AppPreferences.skipPreview ? .on : .off
    }

    func refreshFolder() {
        updatePathLabel()
    }

    @objc private func skipPreviewChanged(_ sender: NSButton) {
        AppPreferences.skipPreview = sender.state == .on
        onSkipPreviewChanged?()
    }

    @objc private func destinationChanged(_ sender: NSPopUpButton) {
        let values: [SaveDestination] = [.clipboard, .file, .both]
        let index = sender.indexOfSelectedItem
        AppPreferences.destination = index < values.count ? values[index] : .clipboard
    }

    @objc private func formatChanged(_ sender: NSPopUpButton) {
        let values: [ImageFileFormat] = [.png, .losslessPng, .jpeg, .webp]
        let index = sender.indexOfSelectedItem
        AppPreferences.imageFormat = index < values.count ? values[index] : .png
        updateQualityControls()
    }

    @objc private func qualityChanged(_ sender: NSSlider) {
        AppPreferences.imageQuality = Int(sender.doubleValue.rounded())
        updateQualityControls()
    }

    @objc private func clipboardHighPrecisionChanged(_ sender: NSButton) {
        AppPreferences.clipboardHighPrecision = sender.state == .on
    }

    private func updateQualityControls() {
        let format = AppPreferences.imageFormat
        qualitySlider.isEnabled = format.usesQuality
        if format.usesQuality {
            qualityLabel.stringValue = "\(AppPreferences.imageQuality)%"
            qualityLabel.textColor = .labelColor
        } else if format == .png {
            qualityLabel.stringValue = "Auto"
            qualityLabel.textColor = .secondaryLabelColor
        } else {
            qualityLabel.stringValue = "—"
            qualityLabel.textColor = .secondaryLabelColor
        }
    }

    @objc private func restoreDefaults() {
        AppPreferences.restoreDefaults()
        recorder.display = AppPreferences.shortcutDisplay()
        switch AppPreferences.destination {
        case .clipboard: destinationPopup.selectItem(at: 0)
        case .file: destinationPopup.selectItem(at: 1)
        case .both: destinationPopup.selectItem(at: 2)
        }
        skipPreviewCheckbox.state = AppPreferences.skipPreview ? .on : .off
        onSkipPreviewChanged?()
        switch AppPreferences.imageFormat {
        case .png: formatPopup.selectItem(at: 0)
        case .losslessPng: formatPopup.selectItem(at: 1)
        case .jpeg: formatPopup.selectItem(at: 2)
        case .webp: formatPopup.selectItem(at: 3)
        }
        qualitySlider.doubleValue = Double(AppPreferences.imageQuality)
        updateQualityControls()
        clipboardHighPrecisionCheckbox.state = AppPreferences.clipboardHighPrecision ? .on : .off
        updatePathLabel()
        HotKeyCenter.shared.registerCurrent()
        onShortcutChanged?()
    }

    /// 先向系统申请，让应用出现在屏幕录制列表里；未授权时再打开对应设置页。开关只能由用户自己打开。
    @objc private func grantScreenRecording() {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        updateScreenRecordingControls()
        guard !CGPreflightScreenCaptureAccess(),
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    private func updateScreenRecordingControls() {
        let granted = CGPreflightScreenCaptureAccess()
        screenRecordingStatus.stringValue = granted ? "Granted" : "Not granted"
        screenRecordingStatus.textColor = granted ? .systemGreen : .systemOrange
        screenRecordingButton.isHidden = granted
    }

    /// 在访达中打开保存目录。还没选过目录时改为让用户选择。
    @objc private func revealFolder() {
        guard AppPreferences.saveDirectory != nil else {
            chooseFolder()
            return
        }
        _ = AppPreferences.withSaveDirectory { url in
            let target = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
            NSWorkspace.shared.open(target)
        }
    }

    @objc private func showLicenses() {
        if licensesWindow == nil {
            let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 420))
            textView.string = Self.licenseText()
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            textView.textContainerInset = NSSize(width: 12, height: 12)
            textView.autoresizingMask = [.width, .height]
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 420))
            scroll.hasVerticalScroller = true
            scroll.documentView = textView
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Licenses"
            window.contentView = scroll
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 560, height: 420))
            licensesWindow = window
        }
        licensesWindow?.center()
        licensesWindow?.makeKeyAndOrderFront(nil)
    }

    private static func licenseText() -> String {
        let names = ["COPYING", "PATENTS"]
        let parts = names.compactMap { name -> String? in
            let url = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Licenses")
            guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return text
        }
        if parts.isEmpty {
            return "Third-party license text is not in the app bundle."
        }
        return parts.joined(separator: "\n\n----------\n\n")
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = AppPreferences.saveDirectory
        panel.prompt = "Choose"
        panel.beginSheetModal(for: self) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            AppPreferences.rememberSaveDirectory(url)
            self?.updatePathLabel()
        }
    }

    private func updatePathLabel() {
        guard let directory = AppPreferences.saveDirectory else {
            pathLabel.stringValue = "Not chosen"
            return
        }
        pathLabel.stringValue = (directory.path as NSString).abbreviatingWithTildeInPath
    }
}

private final class ShortcutRecorder: NSView {
    var display = "⌘⌥C" { didSet { needsDisplay = true } }
    var onChange: ((UInt16, NSEvent.ModifierFlags, String) -> Void)?
    var onReset: (() -> Void)?
    var onFocus: ((Bool) -> Void)?

    private var lastTimestamp: TimeInterval = -1
    /// 只有点进输入框才进入录制。窗口打开时系统可能把焦点丢进来，那种情况不进入录制。
    private var isRecording = false
    private var keyMonitor: Any?

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        beginRecording()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, !isRecording {
            // 偏好设置刚打开时不要停在录制态，否则快捷键看起来是空的。
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isRecording else { return }
                self.window?.makeFirstResponder(nil)
            }
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            endRecording()
        }
        return ok
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        record(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, window?.firstResponder === self else { return false }
        record(event)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        (isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.12) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = isRecording ? 2 : 1
        path.stroke()

        let text = isRecording ? "Type shortcut" : display
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        needsDisplay = true
        onFocus?(true)
        window?.makeFirstResponder(self)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isRecording, self.window?.isKeyWindow == true else { return event }
                self.record(event)
                return nil
            }
        }
    }

    private func endRecording() {
        let wasRecording = isRecording
        isRecording = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if wasRecording {
            onFocus?(false)
        }
        needsDisplay = true
    }

    private func record(_ event: NSEvent) {
        if event.timestamp == lastTimestamp { return }
        lastTimestamp = event.timestamp

        if event.keyCode == 51 || event.keyCode == 117 {
            onReset?()
            finishRecording()
            return
        }

        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard !modifiers.isEmpty else { return }
        guard let raw = event.charactersIgnoringModifiers?.lowercased(), raw.count == 1,
              let character = raw.first, character.isLetter || character.isNumber else { return }
        onChange?(event.keyCode, modifiers, String(character))
        finishRecording()
    }

    /// 延后结束，避免在按键监控的回调里拆掉监控本身。
    private func finishRecording() {
        DispatchQueue.main.async { [weak self] in
            self?.window?.makeFirstResponder(nil)
        }
    }
}
