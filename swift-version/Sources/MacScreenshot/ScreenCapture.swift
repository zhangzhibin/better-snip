import Cocoa
import CoreGraphics
import UniformTypeIdentifiers

enum ScreenCapture {
    /// 截取指定屏幕全屏，仅返回 CGImage，不写剪贴板
    static func captureFullImage(displayID: CGDirectDisplayID) -> CGImage? {
        guard let cgImage = CGDisplayCreateImage(displayID) else {
            NSLog("[ScreenCapture] CGDisplayCreateImage failed for display %u", displayID)
            return nil
        }
        return cgImage
    }

    /// 全屏截图 → 写入剪贴板
    @discardableResult
    static func captureFullScreen(displayID: CGDirectDisplayID) -> Bool {
        guard let cgImage = captureFullImage(displayID: displayID) else { return false }
        return writeToClipboard(cgImage)
    }

    /// 从已有 CGImage 中裁剪区域，返回裁剪后的 CGImage
    static func cropImage(_ image: CGImage, rect: CGRect, scale: CGFloat) -> CGImage? {
        let pixelRect = CGRect(
            x: rect.origin.x * scale,
            y: rect.origin.y * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard pixelRect.width >= 2, pixelRect.height >= 2 else { return nil }
        return image.cropping(to: pixelRect)
    }

    /// 从已有 CGImage 中裁剪区域并写入剪贴板
    /// rect 为 points 坐标，内部乘以 scale 转为像素坐标
    @discardableResult
    static func cropAndWrite(image: CGImage, rect: CGRect, scale: CGFloat) -> Bool {
        let pixelRect = CGRect(
            x: rect.origin.x * scale,
            y: rect.origin.y * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard pixelRect.width >= 2, pixelRect.height >= 2,
              let cropped = image.cropping(to: pixelRect) else {
            NSLog("[ScreenCapture] cropping failed")
            return false
        }
        return writeToClipboard(cropped)
    }

    /// 从 NSScreen 获取 CGDirectDisplayID
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID()
    }

    /// 把 flipped 视图里的选区（左上角原点、单位 point）转成该屏幕的 AppKit 矩形。
    static func appKitRect(fromFlippedLocal rect: NSRect, on screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.minX + rect.minX,
            y: screen.frame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// 按偏好设置的格式写入文件。同一秒内重名时追加序号。失败返回 nil。
    static func saveImage(
        _ cgImage: CGImage,
        to directory: URL,
        scale: CGFloat = 1,
        format: ImageFileFormat = AppPreferences.imageFormat,
        quality: Int = AppPreferences.imageQuality
    ) -> URL? {
        guard let data = ImageFileWriter.data(for: cgImage, format: format, quality: quality, scale: scale) else {
            NSLog("[ScreenCapture] encode failed")
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stamp = formatter.string(from: Date())
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("[ScreenCapture] create directory failed: \(error.localizedDescription)")
            return nil
        }
        let ext = format.fileExtension
        var url = directory.appendingPathComponent("Screenshot \(stamp).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("Screenshot \(stamp) \(index).\(ext)")
            index += 1
        }
        do {
            try data.write(to: url)
            return url
        } catch {
            NSLog("[ScreenCapture] write image failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// 预编码剪贴板数据（可在后台线程调用，避免大图卡住主线程）
    struct ClipboardPayload {
        let items: [(type: NSPasteboard.PasteboardType, data: Data)]

        func data(for type: NSPasteboard.PasteboardType) -> Data? {
            items.first { $0.type == type }?.data
        }

        var tiffData: Data? { data(for: .tiff) }
        var pngData: Data? { data(for: .png) }
    }

    static let jpegPasteboardType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    static let webpPasteboardType = NSPasteboard.PasteboardType(UTType.webP.identifier)

    /// 编码剪贴板载荷：
    /// - `highPrecision == true`：写入无损 TIFF + 无损 PNG（保留最高精度，体积较大）。
    /// - `highPrecision == false`：跟随文件格式与质量设置编码，不写未压缩 TIFF，大幅减小剪贴板体积。
    static func encodeClipboardPayload(
        _ cgImage: CGImage,
        scale: CGFloat = 1,
        highPrecision: Bool = AppPreferences.clipboardHighPrecision,
        format: ImageFileFormat = AppPreferences.imageFormat,
        quality: Int = AppPreferences.imageQuality
    ) -> ClipboardPayload? {
        let effectiveScale = max(scale, 1)

        if highPrecision {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            rep.size = NSSize(
                width: CGFloat(cgImage.width) / effectiveScale,
                height: CGFloat(cgImage.height) / effectiveScale
            )
            guard let tiffData = rep.tiffRepresentation else {
                NSLog("[ScreenCapture] tiffRepresentation failed")
                return nil
            }
            var items: [(NSPasteboard.PasteboardType, Data)] = [(.tiff, tiffData)]
            if let pngData = ImageFileWriter.losslessPNG(cgImage, scale: effectiveScale) {
                items.append((.png, pngData))
            }
            return ClipboardPayload(items: items)
        }

        switch format {
        case .png, .losslessPng:
            guard let pngData = ImageFileWriter.data(for: cgImage, format: format, quality: quality, scale: effectiveScale) else {
                NSLog("[ScreenCapture] clipboard PNG encode failed")
                return nil
            }
            return ClipboardPayload(items: [(.png, pngData)])

        case .jpeg:
            guard let jpegData = ImageFileWriter.data(for: cgImage, format: .jpeg, quality: quality, scale: effectiveScale) else {
                NSLog("[ScreenCapture] clipboard JPEG encode failed")
                return nil
            }
            return ClipboardPayload(items: [(jpegPasteboardType, jpegData)])

        case .webp:
            var items: [(NSPasteboard.PasteboardType, Data)] = []
            if let webpData = ImageFileWriter.data(for: cgImage, format: .webp, quality: quality, scale: effectiveScale) {
                items.append((webpPasteboardType, webpData))
            }
            // 同时附带同质量 JPEG 兜底，保证不支持剪贴板 WebP 的应用仍可正常粘贴且保持小体积
            if let jpegData = ImageFileWriter.data(for: cgImage, format: .jpeg, quality: quality, scale: effectiveScale) {
                items.append((jpegPasteboardType, jpegData))
            }
            guard !items.isEmpty else {
                NSLog("[ScreenCapture] clipboard WebP encode failed")
                return nil
            }
            return ClipboardPayload(items: items)
        }
    }

    static func writePayloadToClipboard(_ payload: ClipboardPayload) -> Bool {
        guard !payload.items.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let pbItem = NSPasteboardItem()
        for entry in payload.items {
            pbItem.setData(entry.data, forType: entry.type)
        }
        return pasteboard.writeObjects([pbItem])
    }

    static func writeToClipboard(
        _ cgImage: CGImage,
        scale: CGFloat = 1,
        highPrecision: Bool = AppPreferences.clipboardHighPrecision
    ) -> Bool {
        guard let payload = encodeClipboardPayload(cgImage, scale: scale, highPrecision: highPrecision) else { return false }
        return writePayloadToClipboard(payload)
    }
}
