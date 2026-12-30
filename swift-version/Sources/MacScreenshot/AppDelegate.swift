import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var captureItem: NSMenuItem!
    private var skipPreviewItem: NSMenuItem!
    private var pickerWindows: [ScreenPickerWindow] = []
    private var pickerLocalMonitor: Any?
    private var pickerGlobalMoveMonitor: Any?
    private var pickerGlobalKeyMonitor: Any?
    private var editorWindow: AnnotationEditorWindow?
    private var preferencesWindow: PreferencesWindow?
    private var aboutWindow: AboutWindow?
    private var captureSession: CaptureSession?
    private var preferencesShown = false
    private var shortcutSuspended = false
    private var lastCaptureUptime: TimeInterval = 0

    func setupTray() {
        HotKeyCenter.shared.onPressed = { [weak self] in
            self?.toggleUnifiedCapture()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Simple Snip") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "📷"
            }
        }

        let menu = NSMenu()

        captureItem = NSMenuItem(title: "Capture", action: #selector(toggleUnifiedCapture), keyEquivalent: "")
        captureItem.target = self
        menu.addItem(captureItem)
        updateCaptureMenuShortcut()

        let fullItem = NSMenuItem(title: "Capture Full Screen", action: #selector(captureFullScreen), keyEquivalent: "")
        fullItem.target = self
        menu.addItem(fullItem)

        skipPreviewItem = NSMenuItem(title: "Skip Preview", action: #selector(toggleSkipPreview), keyEquivalent: "")
        skipPreviewItem.target = self
        menu.addItem(skipPreviewItem)
        updateSkipPreviewMenu()

        menu.addItem(.separator())

        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "Simple Snip"
        let aboutItem = NSMenuItem(title: "About \(appName)", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let prefsItem = NSMenuItem(title: "Preferences…", action: #selector(showPreferences), keyEquivalent: ",")
        prefsItem.keyEquivalentModifierMask = .command
        prefsItem.target = self
        menu.addItem(prefsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu

        aboutWindow = AboutWindow()
        DispatchQueue.main.async { [weak self] in
            self?.aboutWindow?.present(autoDismiss: true)
            self?.checkSiblingInstanceConflict()
        }
    }

    /// 开发版启动时检查正式版是否在运行（反之亦然），避免全局快捷键冲突。
    private func checkSiblingInstanceConflict() {
        guard let myID = Bundle.main.bundleIdentifier else { return }
        let siblingID: String?
        let siblingName: String
        if myID == "com.cloudcr.simplescreenshot.dev" {
            siblingID = "com.cloudcr.simplescreenshot"
            siblingName = "Simple Snip"
        } else if myID == "com.cloudcr.simplescreenshot" {
            siblingID = "com.cloudcr.simplescreenshot.dev"
            siblingName = "Simple Snip Dev"
        } else {
            siblingID = nil
            siblingName = ""
        }
        guard let siblingID else { return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: siblingID)
        guard !running.isEmpty else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(siblingName) Is Also Running"
        alert.informativeText = "Running both versions at the same time will cause global shortcut conflicts. Quit \(siblingName) now?"
        alert.addButton(withTitle: "Quit \(siblingName)")
        alert.addButton(withTitle: "Keep Both")
        if alert.runModal() == .alertFirstButtonReturn {
            for app in running {
                app.terminate()
            }
            // 等对方释放全局热键后重新注册一次
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                HotKeyCenter.shared.registerCurrent()
            }
        }
    }

    // MARK: - 权限检查

    /// 截图前确认屏幕录制权限；未授权时引导打开系统设置，避免静默截出纯壁纸。
    private func ensureScreenRecordingPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        _ = CGRequestScreenCaptureAccess()
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Screen Recording Permission Required"
        alert.informativeText = "Simple Snip needs Screen Recording permission to capture your screen. Enable it in System Settings → Privacy & Security → Screen Recording, then quit and reopen Simple Snip."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        return false
    }

    // MARK: - 统一截图（就地选区 / 调框 / 标注）

    @objc private func toggleUnifiedCapture() {
        if captureSession != nil {
            captureSession?.cancel()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastCaptureUptime < 0.35 { return }
        lastCaptureUptime = now
        guard editorWindow == nil else { return }
        guard ensureScreenRecordingPermission() else { return }
        aboutWindow?.dismiss()
        closeAllPickers()

        startCaptureSession(fullScreen: nil)
    }

    private func startCaptureSession(fullScreen targetScreen: NSScreen?) {
        let session = CaptureSession()
        session.onComplete = { [weak self] image, screen, optionHeld, forceClipboard, alreadyFlashed in
            self?.captureSession = nil
            self?.export(image, on: screen, optionHeld: optionHeld, forceClipboard: forceClipboard, alreadyFlashed: alreadyFlashed)
        }
        session.onRegion = { [weak self] screen, rect in
            self?.captureSession = nil
            self?.captureRegion(rect, on: screen)
        }
        session.onWindow = { [weak self] info in
            self?.captureSession = nil
            self?.captureWindow(info)
        }
        session.onCancel = { [weak self] in
            self?.captureSession = nil
            self?.updateActivationPolicy()
        }
        captureSession = session
        if let targetScreen {
            session.startFullScreen(on: targetScreen)
        } else {
            session.start()
        }
    }

    private func captureRegion(_ rect: NSRect, on screen: NSScreen) {
        let anchor = ScreenCapture.appKitRect(fromFlippedLocal: rect, on: screen)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            let displayID = ScreenCapture.displayID(for: screen)
            guard let full = ScreenCapture.captureFullImage(displayID: displayID),
                  let cropped = ScreenCapture.cropImage(full, rect: rect, scale: screen.backingScaleFactor) else { return }
            self?.deliver(image: cropped, on: screen, anchor: anchor)
        }
    }

    private func captureWindow(_ info: WindowInfo) {
        let appKit = WindowPicker.quartzToAppKit(rect: info.bounds)
        let screen = NSScreen.screens.first { $0.frame.intersects(appKit) } ?? NSScreen.screens.first
        guard let screen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let image = WindowPicker.captureWindow(windowID: info.windowID) else { return }
            self?.deliver(image: image, on: screen, anchor: appKit)
        }
    }

    // MARK: - 全屏

    @objc private func captureFullScreen() {
        guard editorWindow == nil, captureSession == nil else { return }
        guard ensureScreenRecordingPermission() else { return }
        aboutWindow?.dismiss()
        closeAllPickers()

        // 单屏时直接进入全屏截图/就地编辑，无需额外点一次红框确认
        if NSScreen.screens.count == 1, let onlyScreen = NSScreen.screens.first {
            handleFullScreenSelection(screen: onlyScreen, displayID: ScreenCapture.displayID(for: onlyScreen))
            return
        }

        for screen in NSScreen.screens {
            let picker = ScreenPickerWindow(screen: screen, onSelect: { [weak self] selectedScreen, displayID in
                self?.handleFullScreenSelection(screen: selectedScreen, displayID: displayID)
            }, onCancel: { [weak self] in
                self?.closeAllPickers()
            })
            pickerWindows.append(picker)
            picker.orderFrontRegardless()
        }

        pickerLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { [weak self] event in
            if event.type == .keyDown, event.keyCode == 53 {
                self?.closeAllPickers()
                return nil
            }
            self?.updatePickerHighlights()
            return event
        }
        pickerGlobalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.updatePickerHighlights()
        }
        pickerGlobalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {
                self?.closeAllPickers()
            }
        }
        updatePickerHighlights()
    }

    private func updatePickerHighlights() {
        let mouseLocation = NSEvent.mouseLocation
        for picker in pickerWindows {
            picker.pickerView?.setHighlighted(picker.targetScreen.frame.contains(mouseLocation))
        }
    }

    private func handleFullScreenSelection(screen: NSScreen, displayID: CGDirectDisplayID) {
        closeAllPickers()
        if AppPreferences.skipPreview {
            let optionHeld = NSEvent.modifierFlags.contains(.option)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let fullImage = ScreenCapture.captureFullImage(displayID: displayID) else { return }
                self?.export(fullImage, on: screen, optionHeld: optionHeld, forceClipboard: false)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.startCaptureSession(fullScreen: screen)
            }
        }
    }

    private func closeAllPickers() {
        if let monitor = pickerLocalMonitor {
            NSEvent.removeMonitor(monitor)
            pickerLocalMonitor = nil
        }
        if let monitor = pickerGlobalMoveMonitor {
            NSEvent.removeMonitor(monitor)
            pickerGlobalMoveMonitor = nil
        }
        if let monitor = pickerGlobalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            pickerGlobalKeyMonitor = nil
        }
        for window in pickerWindows {
            window.orderOut(nil)
            window.close()
        }
        pickerWindows.removeAll()
    }

    // MARK: - 标记编辑器（保留给快照失败时的兜底路径）

    /// 跳过预览时直接保存；否则打开标注窗口。
    private func deliver(image: CGImage, on screen: NSScreen, anchor: NSRect?) {
        if AppPreferences.skipPreview {
            export(image, on: screen, optionHeld: NSEvent.modifierFlags.contains(.option), forceClipboard: false)
        } else {
            openEditor(image: image, on: screen, anchor: anchor)
        }
    }

    private func openEditor(image: CGImage, on screen: NSScreen, anchor: NSRect?) {
        let editor = AnnotationEditorWindow(image: image, screen: screen, anchor: anchor)
        editor.onSave = { [weak self] image in
            self?.export(image, on: screen, optionHeld: NSEvent.modifierFlags.contains(.option), forceClipboard: false)
        }
        editor.onClose = { [weak self] in
            self?.editorWindow = nil
            self?.updateActivationPolicy()
        }
        editorWindow = editor
        updateActivationPolicy()
        editor.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - 异步导出与保存

    /// 按偏好设置写入剪贴板、文件，或两者。编码与写盘在后台线程完成，避免大图阻塞主线程。
    private func export(_ image: CGImage, on screen: NSScreen, optionHeld: Bool, forceClipboard: Bool, alreadyFlashed: Bool = false) {
        let destination: SaveDestination = forceClipboard
            ? .clipboard
            : AppPreferences.destination.resolving(optionHeld: optionHeld)

        var userCancelledFolderChoice = false
        if (destination == .file || destination == .both), AppPreferences.saveDirectory == nil {
            if chooseSaveDirectory() == nil {
                userCancelledFolderChoice = true
            }
        }

        let scale = screen.backingScaleFactor
        let highPrecision = AppPreferences.clipboardHighPrecision
        let format = AppPreferences.imageFormat
        let quality = AppPreferences.imageQuality
        let wantsClipboard = destination == .clipboard || destination == .both
        let wantsFile = (destination == .file || destination == .both) && !userCancelledFolderChoice

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var clipboardPayload: ScreenCapture.ClipboardPayload?
            if wantsClipboard {
                clipboardPayload = ScreenCapture.encodeClipboardPayload(
                    image,
                    scale: scale,
                    highPrecision: highPrecision,
                    format: format,
                    quality: quality
                )
            }

            var savedURL: URL?
            if wantsFile {
                savedURL = AppPreferences.withSaveDirectory {
                    ScreenCapture.saveImage(image, to: $0, scale: scale, format: format, quality: quality)
                } ?? nil
            }

            // 只存文件但未选目录或写盘失败时，退回剪贴板以免截图丢失
            let fallbackToClipboard = (destination == .file) && (savedURL == nil)
            if fallbackToClipboard && clipboardPayload == nil {
                clipboardPayload = ScreenCapture.encodeClipboardPayload(
                    image,
                    scale: scale,
                    highPrecision: highPrecision,
                    format: format,
                    quality: quality
                )
            }

            DispatchQueue.main.async {
                var ok = false
                if let payload = clipboardPayload {
                    ok = ScreenCapture.writePayloadToClipboard(payload)
                }
                if savedURL != nil {
                    ok = true
                }
                if ok && !alreadyFlashed {
                    FlashWindow.show(on: screen)
                }

                // 实际写盘失败时给出明确提示，不再静默吞错
                if wantsFile && savedURL == nil {
                    self?.presentSaveFailureAlert(copiedToClipboard: fallbackToClipboard && ok)
                }
            }
        }
    }

    private func presentSaveFailureAlert(copiedToClipboard: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could Not Save Screenshot to File"
        if copiedToClipboard {
            alert.informativeText = "The selected folder could not be written to. Your screenshot has been copied to the clipboard instead. You can choose a new folder in Preferences."
        } else {
            alert.informativeText = "The selected folder could not be written to. Check folder permissions or choose a new folder in Preferences."
        }
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// 第一次保存到文件时让用户选目录。取消则返回 nil，由调用方改存剪贴板。
    private func chooseSaveDirectory() -> URL? {
        let wasAccessory = NSApp.activationPolicy() == .accessory
        if wasAccessory {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if wasAccessory, editorWindow == nil, !preferencesShown {
                NSApp.setActivationPolicy(.accessory)
            }
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a folder for screenshots"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        AppPreferences.rememberSaveDirectory(url)
        preferencesWindow?.refreshFolder()
        return url
    }

    // MARK: - 偏好设置

    @objc private func showAbout() {
        aboutWindow?.present(autoDismiss: false)
    }

    @objc private func showPreferences() {
        if preferencesWindow == nil {
            let window = PreferencesWindow()
            window.onSuspendShortcut = { [weak self] suspended in
                self?.setShortcutSuspended(suspended)
            }
            window.onShortcutChanged = { [weak self] in
                self?.updateCaptureMenuShortcut()
            }
            window.onSkipPreviewChanged = { [weak self] in
                self?.updateSkipPreviewMenu()
            }
            window.onClose = { [weak self] in
                self?.preferencesShown = false
                self?.updateActivationPolicy()
            }
            preferencesWindow = window
        }
        preferencesShown = true
        updateActivationPolicy()
        preferencesWindow?.center()
        preferencesWindow?.makeKeyAndOrderFront(nil)
        preferencesWindow?.refreshShortcutField()
        // 打开时不要把焦点放进快捷键栏，否则会显示成待输入而不是当前快捷键。
        preferencesWindow?.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setShortcutSuspended(_ suspended: Bool) {
        shortcutSuspended = suspended
        HotKeyCenter.shared.setSuspended(suspended)
        updateCaptureMenuShortcut()
    }

    @objc private func toggleSkipPreview() {
        AppPreferences.skipPreview.toggle()
        updateSkipPreviewMenu()
        preferencesWindow?.refreshSkipPreview()
    }

    private func updateSkipPreviewMenu() {
        skipPreviewItem?.state = AppPreferences.skipPreview ? .on : .off
    }

    private func updateCaptureMenuShortcut() {
        guard let captureItem else { return }
        if shortcutSuspended || !AppPreferences.isHotkeyEnabled {
            captureItem.keyEquivalent = ""
            captureItem.keyEquivalentModifierMask = []
            return
        }
        captureItem.keyEquivalent = AppPreferences.hotkeyCharacter.lowercased()
        captureItem.keyEquivalentModifierMask = AppPreferences.hotkeyModifiers
    }

    private func updateActivationPolicy() {
        let interactive = editorWindow != nil || preferencesShown
        NSApp.setActivationPolicy(interactive ? .regular : .accessory)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        updateSkipPreviewMenu()
    }
}
