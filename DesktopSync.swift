import Cocoa
import Foundation

// 果实桌面 · 系统桌面同步
// ---------------------------------------------------------------------------
// 1. 壁纸：NSWorkspace.desktopImageURL(for:) 读取当前系统桌面图片，按系统
//    的缩放/裁剪选项生成对齐参数与缩略图 dataURL，注入网页作为背景。
// 2. 桌面内容：枚举 ~/Desktop，读取 Finder 视图设置，用 NSWorkspace 真实图标
//    （图片文件额外生成缩略图）同步显示，点击可真实打开。
// 3. 系统程序坞：读取 com.apple.dock.plist 的 persistent-apps，真实图标 +
//    Bundle ID + 运行状态，供内置程序坞自动同步。
// 4. FruitLog：把启动 / 退出 / 重载 / 崩溃恢复写到 ~/Library/Logs，便于追查闪退。
// ---------------------------------------------------------------------------

// MARK: - 生命周期日志（诊断自动闪退）

enum FruitLog {
    static let path = NSHomeDirectory() + "/Library/Logs/FruitDesktop.log"

    static func write(_ text: String) {
        let stamp = { () -> String in
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            return f.string(from: Date())
        }()
        let line = "[\(stamp)] \(text)\n"
        DispatchQueue(label: "cn.workbuddy.fruitdesktop.log").async {
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            if let h = FileHandle(forWritingAtPath: path) {
                h.seekToEndOfFile()
                if let d = line.data(using: .utf8) { h.write(d) }
                try? h.close()
            }
            NSLog("FruitDesktop: \(text)")
        }
    }
}

// MARK: - 桌面同步

enum DesktopSync {

    private static let fm = FileManager.default
    private static var iconCache: [String: String] = [:]
    private static var thumbCache: [String: String] = [:]
    private static let cacheLock = NSLock()

    private static let imageExt: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "icns"]
    private static let junkNames: Set<String> = ["thumbs.db", "desktop.ini", ".ds_store", ".localized", "icon\r"]

    // MARK: 通用图片 → dataURL

    static func pngDataURL(_ image: NSImage, side: CGFloat) -> String? {
        let src = image.size
        guard src.width > 0, src.height > 0 else { return nil }
        let scale = min(1, side / max(src.width, src.height))
        let w = max(1, Int(src.width * scale)), h = max(1, Int(src.height * scale))
        let out = NSImage(size: NSSize(width: w, height: h))
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h),
                   from: NSRect(origin: .zero, size: src),
                   operation: .copy, fraction: 1)
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    static func jpegDataURL(_ image: NSImage, side: CGFloat, quality: CGFloat = 0.72) -> String? {
        let src = image.size
        guard src.width > 0, src.height > 0 else { return nil }
        let scale = min(1, side / max(src.width, src.height))
        let w = max(1, Int(src.width * scale)), h = max(1, Int(src.height * scale))
        let out = NSImage(size: NSSize(width: w, height: h))
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h),
                   from: NSRect(origin: .zero, size: src),
                   operation: .copy, fraction: 1)
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpg = rep.representation(using: .jpeg,
                                           properties: [.compressionFactor: quality]) else { return nil }
        return "data:image/jpeg;base64," + jpg.base64EncodedString()
    }

    static func iconForPath(_ path: String, key: String) -> String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let hit = iconCache[key] { return hit }
        let icon = NSWorkspace.shared.icon(forFile: path)
        guard let url = pngDataURL(icon, side: 96) else { return nil }
        iconCache[key] = url
        return url
    }

    // MARK: 系统壁纸

    /// 返回可直接注入网页的壁纸信息；读取失败时 ok=false 并把原因写进日志
    static func wallpaper() -> [String: Any] {
        guard let screen = NSScreen.main else {
            return ["ok": false, "reason": "no-screen"]
        }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            return ["ok": false, "reason": "no-image-url"]
        }
        let opts = NSWorkspace.shared.desktopImageOptions(for: screen)
        let clip = (opts?[NSWorkspace.DesktopImageOptionKey.allowClipping] as? NSNumber)?.boolValue ?? false
        let scaling = (opts?[NSWorkspace.DesktopImageOptionKey.imageScaling] as? NSNumber)?.intValue ?? 1
        // NSImageScaling: 0=等比缩小 1=拉伸填满 2=居中不缩放 3=等比缩放
        let fit: String
        if scaling == 1 { fit = "stretch" }
        else if scaling == 2 { fit = "center" }
        else { fit = clip ? "cover" : "contain" }

        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let key = "\(url.path)|\(mod)|\(size)|\(fit)"
        var out: [String: Any] = [
            "ok": true, "path": url.path, "fit": fit,
            "allowClipping": clip, "scaling": scaling,
            "screen": ["w": Int(screen.frame.width), "h": Int(screen.frame.height)],
            "key": key
        ]
        guard let img = NSImage(contentsOf: url),
              let dataURL = jpegDataURL(img, side: 1280, quality: 0.72) else {
            out["image"] = ""
            out["reason"] = "image-unreadable"
            return out
        }
        out["image"] = dataURL
        out["pixel"] = ["w": Int(img.size.width), "h": Int(img.size.height)]
        return out
    }

    static func wallpaperKey() -> String {
        guard let screen = NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return "none" }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return url.path + "|" + String(mod)
    }

    // MARK: Finder 桌面视图设置（让图标网格与系统桌面一致）

    static func finderIconSettings() -> [String: Any] {
        let path = NSHomeDirectory() + "/Library/Preferences/com.apple.finder.plist"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = (try? PropertyListSerialization.propertyList(from: d, options: [], format: nil)) as? [String: Any],
              let view = plist["DesktopViewSettings"] as? [String: Any],
              let icon = view["IconViewSettings"] as? [String: Any] else {
            return ["iconSize": 64, "gridSpacing": 54]
        }
        let iconSize = (icon["iconSize"] as? NSNumber)?.doubleValue ?? 64
        let spacing = (icon["gridSpacing"] as? NSNumber)?.doubleValue ?? 54
        return ["iconSize": iconSize, "gridSpacing": spacing]
    }

    // MARK: 桌面文件与图片

    static func desktopSignature() -> String {
        let dir = NSHomeDirectory() + "/Desktop"
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return "unreadable" }
        var parts: [String] = []
        for name in names.sorted() where !junkNames.contains(name.lowercased()) {
            let p = dir + "/" + name
            let a = try? fm.attributesOfItem(atPath: p)
            let mod = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            parts.append("\(name):\(Int(mod))")
        }
        return parts.joined(separator: "|")
    }

    static func desktopItems() -> (list: [[String: Any]], meta: [String: Any]) {
        let dir = NSHomeDirectory() + "/Desktop"
        guard let urls = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: dir),
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]) else {
            return ([], ["ok": false, "reason": "desktop-unreadable",
                         "hint": "系统设置 → 隐私与安全性 → 文件或文件夹 / 完全磁盘访问中允许果实桌面读取桌面"])
        }
        let settings = finderIconSettings()
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        var list: [[String: Any]] = []
        for url in urls.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = url.lastPathComponent
            if junkNames.contains(name.lowercased()) { continue }
            let path = url.path
            let attrs = try? fm.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let ext = url.pathExtension.lowercased()
            let isDir = (attrs?[.type] as? FileAttributeType) == .typeDirectory
            let isApp = ext == "app"
            let cacheKey = "\(path)|\(Int(mod))|\(size)"
            var item: [String: Any] = [
                "name": name, "path": path, "size": size, "modified": mod,
                "kind": isApp ? "app" : (isDir ? "folder" : (imageExt.contains(ext) ? "image" : "file")),
                "ext": ext
            ]
            if let icon = iconForPath(path, key: cacheKey) { item["icon"] = icon }

            if isApp, let bid = bundleIdOfApp(path) {
                item["bundleId"] = bid
                item["running"] = running.contains(bid)
            }
            // 图片文件生成真实缩略图（跳过超大文件，避免读 4GB 镜像卡死）
            if imageExt.contains(ext) && size > 0 && size < 25_000_000 {
                cacheLock.lock()
                let cached = thumbCache[cacheKey]
                cacheLock.unlock()
                if let thumb = cached {
                    item["thumb"] = thumb
                } else if let img = NSImage(contentsOf: url),
                          let thumb = jpegDataURL(img, side: 160, quality: 0.7) {
                    cacheLock.lock(); thumbCache[cacheKey] = thumb; cacheLock.unlock()
                    item["thumb"] = thumb
                }
            }
            list.append(item)
            if list.count >= 48 { break }
        }
        var meta: [String: Any] = ["ok": true, "count": list.count, "path": dir]
        meta.merge(settings) { _, new in new }
        return (list, meta)
    }

    static func bundleIdOfApp(_ path: String) -> String? {
        let p = path + "/Contents/Info.plist"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let plist = (try? PropertyListSerialization.propertyList(from: d, options: [], format: nil)) as? [String: Any],
              let bid = plist["CFBundleIdentifier"] as? String else { return nil }
        return bid
    }

    // MARK: 系统程序坞

    static func dockSignature() -> String {
        let p = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
        let a = try? fm.attributesOfItem(atPath: p)
        let mod = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        return "\(Int(mod))|\(size)"
    }

    static func systemDock() -> (list: [[String: Any]], meta: [String: Any]) {
        let path = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = (try? PropertyListSerialization.propertyList(from: d, options: [], format: nil)) as? [String: Any] else {
            return ([], ["ok": false, "reason": "dock-plist-unreadable"])
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        var list: [[String: Any]] = []
        let tiles = (plist["persistent-apps"] as? [[String: Any]] ?? [])
                  + (plist["persistent-others"] as? [[String: Any]] ?? [])
        for tile in tiles {
            let td = tile["tile-data"] as? [String: Any] ?? [:]
            let fd = td["file-data"] as? [String: Any] ?? [:]
            let raw = fd["_CFURLString"] as? String ?? ""
            if raw.isEmpty { continue }
            let appPath: String
            if raw.hasPrefix("file://") {
                appPath = URL(string: raw)?.path ?? String(raw.dropFirst(7))
            } else { appPath = raw }
            let label = td["file-label"] as? String ?? (appPath as NSString).lastPathComponent
            var bid = td["bundle-identifier"] as? String ?? ""
            if bid.isEmpty && appPath.hasSuffix(".app") { bid = bundleIdOfApp(appPath) ?? "" }
            let dockAttrs = try? fm.attributesOfItem(atPath: appPath)
            let mod = (dockAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let key = "\(appPath)|\(Int(mod))"
            var item: [String: Any] = [
                "name": label, "path": appPath, "bundleId": bid,
                "running": bid.isEmpty ? false : running.contains(bid)
            ]
            if let icon = iconForPath(appPath, key: key) { item["icon"] = icon }
            list.append(item)
        }
        let autohide = (plist["autohide"] as? NSNumber)?.boolValue ?? false
        return (list, ["ok": true, "count": list.count, "autohide": autohide,
                       "source": "com.apple.dock.plist"])
    }

    /// 读取 macOS 自己的「桌面小组件 / 桌面图标」显示状态，供界面同步显隐。
    /// 用 CFPreferences 直读当前用户域，避免 defaults 缓存与沙盒域差异。
    static func systemVisibility() -> [String: Any] {
        func pref(_ key: String, _ domain: String) -> Any? {
            if let v = CFPreferencesCopyAppValue(key as CFString, domain as CFString) { return v }
            return UserDefaults(suiteName: domain)?.object(forKey: key)
        }
        func flag(_ v: Any?) -> Bool {
            if let n = v as? NSNumber { return n.boolValue }
            if let s = v as? String { return (s as NSString).boolValue }
            return false
        }
        // Sonoma+：StandardHideWidgets = 1 表示系统隐藏桌面小组件
        let hideWidgets = flag(pref("StandardHideWidgets", "com.apple.WindowManager"))
        let stageHide = flag(pref("StageManagerHideWidgets", "com.apple.WindowManager"))
        // Finder 的 CreateDesktop=false 是「不在桌面显示任何图标」的隐藏开关；
        // 键不存在时视为显示，绝不猜测成隐藏。
        let createDesktop = pref("CreateDesktop", "com.apple.finder")
        let iconsHidden = createDesktop != nil && !flag(createDesktop)
        let view = pref("DesktopViewSettings", "com.apple.finder") as? [String: Any]
        let iconView = view?["IconViewSettings"] as? [String: Any]
        return [
            "widgetsHidden": hideWidgets || stageHide,
            "desktopIconsHidden": iconsHidden,
            "finderIconSize": (iconView?["iconSize"] as? NSNumber)?.intValue ?? 64,
            "finderGridSpacing": (iconView?["gridSpacing"] as? NSNumber)?.intValue ?? 54,
            "source": "com.apple.WindowManager / com.apple.finder",
            "readable": true
        ]
    }

    /// 把 ~/Desktop 与 Dock plist 的读取状态写进消息面板，方便用户看到权限问题
    static func accessSummary() -> [String: Any] {
        let desk = NSHomeDirectory() + "/Desktop"
        let dock = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
        return [
            "desktopReadable": fm.isReadableFile(atPath: desk),
            "dockReadable": fm.isReadableFile(atPath: dock),
            "desktopCount": (try? fm.contentsOfDirectory(atPath: desk).count) ?? -1
        ]
    }

    static func openPath(_ path: String) -> Bool {
        guard !path.isEmpty, fm.fileExists(atPath: path) else { return false }
        return NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}
