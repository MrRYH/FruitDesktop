import Cocoa
import WebKit
import Foundation
import CoreGraphics

// 果实桌面 · macOS 原生壳（真实应用版）
// ---------------------------------------------------------------------------
// 1. AppScanner 扫描本机 /Applications、/System/Applications、~/Applications，
//    读取每个 .app 的 Bundle ID / 版本，并用 NSWorkspace 提取系统真实图标。
// 2. 页面加载完成后，把应用清单（含 PNG dataURL 图标）注入网页的
//    window.applyNativeApps(list, total, limit)，网页据此重建树上的果实。
// 3. 点击果实时网页把 bundleId / path 送回这里，由 /usr/bin/open 真实启动应用。
//
// 构建：./build.sh
// 运行：open build/FruitDesktop.app
// 自测：FruitDesktop --self-test --snapshot=/tmp/a.png --report=/tmp/a.json
// 参数：--windowed（普通窗口，不隐藏系统菜单栏/Dock）、--limit=28、--web=<html>
//       --launch=<bundleId>（命令行真实启动一个应用后退出，用于验证启动链路）
// 退出桌面替换模式：⌘Q（恢复系统菜单栏与 Dock）
// ---------------------------------------------------------------------------

struct Flags {
    let selfTest: Bool
    let windowed: Bool
    let snapshot: String?
    let report: String?
    let web: String?
    let launchBundle: String?
    let limit: Int
    let probeMessages: Bool
    /// 动图录制：--record=<目录> --frames=<数量> --fps=<帧率>
    let recordDir: String?
    let recordFrames: Int
    let recordFps: Int

    static func parse() -> Flags {
        let args: [String] = Array(CommandLine.arguments.dropFirst())
        func value(_ key: String) -> String? {
            for a in args where a.hasPrefix(key + "=") {
                return String(a.dropFirst(key.count + 1))
            }
            return nil
        }
        let recordDir = value("--record")
        return Flags(
            selfTest: args.contains("--self-test"),
            windowed: args.contains("--windowed") || args.contains("--self-test") || recordDir != nil,
            snapshot: value("--snapshot"),
            report: value("--report"),
            web: value("--web"),
            launchBundle: value("--launch"),
            limit: max(8, min(48, Int(value("--limit") ?? "28") ?? 28)),
            probeMessages: args.contains("--messages"),
            recordDir: recordDir,
            recordFrames: max(4, min(240, Int(value("--frames") ?? "36") ?? 36)),
            recordFps: max(6, min(30, Int(value("--fps") ?? "12") ?? 12))
        )
    }
}

// MARK: - 本机应用扫描

private struct AppRecord {
    let name: String
    let bundleName: String
    let bundleId: String
    let path: String
    let version: String
}

private enum AppScanner {

    // 常用应用优先挂到枝头；未命中的按名称补齐
    private static let preferred = [
        "wechat", "微信", "qq", "dingtalk", "钉钉", "safari", "chrome", "浏览器",
        "mail", "邮件", "notes", "备忘录", "calendar", "日历", "photos", "照片",
        "music", "音乐", "app store", "system settings", "系统设置", "finder", "访达",
        "vscode", "visual studio code", "workbuddy", "neteasemusic", "网易云",
        "tencentmeeting", "腾讯会议", "wps", "word", "excel", "powerpoint",
        "photoshop", "illustrator", "acrobat", "figma", "-terminal", "终端",
        "vlc", "capcut", "剪映", "doubao", "豆包", "chatgpt", "telegram",
        "messages", "信息", "facetime", "clock", "时钟", "weather", "天气",
        "baidunetdisk", "百度网盘", "quark", "夸克", "steam", "xcode"
    ]

    private static func score(_ r: AppRecord) -> Int {
        let hay = (r.name + " " + r.bundleName + " " + r.bundleId + " " + r.path).lowercased()
        for (i, key) in preferred.enumerated() {
            if hay.contains(key.trimmingCharacters(in: CharacterSet(charactersIn: "-"))) { return i }
        }
        return 900
    }

    private static let skipWords = [
        "helper", "agent", "updater", "uninstaller", "daemon", "crash",
        "login item", "service", "setup", "installer", "fruitdesktop"
    ]

    private static func collect(_ dir: URL, depth: Int, into out: inout [AppRecord]) {
        guard depth <= 2 else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return }

        for url in items {
            let path = url.path
            if url.pathExtension == "app" {
                let lower = path.lowercased()
                if skipWords.contains(where: { lower.contains($0) }) { continue }
                guard let rec = read(url) else { continue }
                if rec.bundleId == "cn.workbuddy.fruitdesktop" { continue }
                out.append(rec)
            } else if url.hasDirectoryPath && depth < 2 {
                collect(url, depth: depth + 1, into: &out)
            }
        }
    }

    private static func read(_ url: URL) -> AppRecord? {
        let infoURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let bundleId = plist["CFBundleIdentifier"] as? String, !bundleId.isEmpty else { return nil }

        // 后台常驻 / 无界面组件不挂到树上
        if (plist["LSUIElement"] as? Bool) == true || (plist["LSBackgroundOnly"] as? Bool) == true { return nil }

        let bundleName = (plist["CFBundleName"] as? String)
            ?? (plist["CFBundleDisplayName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        var display = FileManager.default.displayName(atPath: url.path)
        if display.hasSuffix(".app") { display = String(display.dropLast(4)) }
        let version = (plist["CFBundleShortVersionString"] as? String)
            ?? (plist["CFBundleVersion"] as? String) ?? "—"

        return AppRecord(name: display, bundleName: bundleName, bundleId: bundleId,
                         path: url.path, version: version)
    }

    /// 把系统图标渲染成 128×128 PNG dataURL
    private static func iconDataURL(_ path: String) -> String? {
        let size: CGFloat = 128
        let icon = NSWorkspace.shared.icon(forFile: path)
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
                  from: NSRect(origin: .zero, size: icon.size),
                  operation: .copy, fraction: 1)
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    /// boost：有真实系统消息的应用优先挂到枝头
    static func scan(limit: Int, boost: [String] = []) -> (list: [[String: Any]], total: Int, json: String) {
        var records: [AppRecord] = []
        let roots = [
            "/Applications",
            NSHomeDirectory() + "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities"
        ]
        for root in roots { collect(URL(fileURLWithPath: root), depth: 0, into: &records) }

        var seen = Set<String>()
        var unique: [AppRecord] = []
        for r in records where !seen.contains(r.bundleId) {
            seen.insert(r.bundleId)
            unique.append(r)
        }
        let boostSet = Set(boost)
        let boosted = unique.filter { boostSet.contains($0.bundleId) }
        var rest = unique.filter { !boostSet.contains($0.bundleId) }
        rest.sort {
            let a = score($0), b = score($1)
            return a == b ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : a < b
        }
        let ranked = boosted + rest
        let total = ranked.count
        let picked = Array(ranked.prefix(limit))

        let list: [[String: Any]] = picked.compactMap { r in
            guard let icon = iconDataURL(r.path) else { return nil }
            return [
                "name": r.name,
                "bundleName": r.bundleName,
                "bundleId": r.bundleId,
                "path": r.path,
                "version": r.version,
                "icon": icon
            ]
        }
        let jsonData = (try? JSONSerialization.data(withJSONObject: list, options: [])) ?? Data()
        var json = String(data: jsonData, encoding: .utf8) ?? "[]"
        json = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                   .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return (list, total, json)
    }
}

// MARK: - 窗口与 App 生命周期

final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
                         WKScriptMessageHandler, WKNavigationDelegate {

    private let flags = Flags.parse()
    private var windows: [NSWindow] = []
    private var webViews: [WKWebView] = []
    private var keyMonitor: Any?
    private var kiosk = true
    private var appLimit = 28
    private var lastScanTotal = 0
    private var lastInjected = 0
    private var lastLaunchable = 0
    private var selfTestDone = false
    private var desktopLayer = false
    private let messageHub = MessageHub.shared

    // 桌面同步 / 程序坞模式（用户选择持久化）
    private var dockMode = UserDefaults.standard.string(forKey: "FruitDesktopDockMode") ?? "app"
    private var wallpaperOn = UserDefaults.standard.object(forKey: "FruitDesktopWallpaperOn") as? Bool ?? true
    private var desktopItemsOn = UserDefaults.standard.object(forKey: "FruitDesktopItemsOn") as? Bool ?? true
    private var dockSyncOn = UserDefaults.standard.object(forKey: "FruitDesktopDockSync") as? Bool ?? true
    // 桌面小组件显隐 / 跟随 macOS 系统显隐 / 桌面图标自定义位置（归一化坐标）
    private var widgetsOn = UserDefaults.standard.object(forKey: "FruitDesktopWidgetsOn") as? Bool ?? true
    private var followSystemOn = UserDefaults.standard.object(forKey: "FruitDesktopFollowSystem") as? Bool ?? true
    private var iconLayout = UserDefaults.standard.dictionary(forKey: "FruitDesktopIconLayout") ?? [:]
    private var lastWallKey = "", lastDeskKey = "", lastDockKey = "", lastVisKey = "", lastMenuKey = ""
    // 右上角菜单栏小图标：接管系统菜单栏、每个图标的显隐与拖动排序
    private var menuBarTakeover = UserDefaults.standard.object(forKey: "FruitDesktopMenuBarTakeover") as? Bool ?? true
    private var menuBarState = UserDefaults.standard.dictionary(forKey: "FruitDesktopMenuBarState") ?? [:]
    private var syncTimer: Timer?, watchdog: Timer?
    private var reloadCounts: [ObjectIdentifier: Int] = [:]
    private var lastFrames: [ObjectIdentifier: Int] = [:]
    private var readyWebs = Set<ObjectIdentifier>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        FruitLog.write("launch args=\(CommandLine.arguments.dropFirst().joined(separator: " ")) pid=\(ProcessInfo.processInfo.processIdentifier)")
        // 桌面替换类 App 必须常驻：禁止系统在空闲时自动终止 / 突然终止
        ProcessInfo.processInfo.disableAutomaticTermination("果实桌面是常驻桌面，不能被系统自动回收")
        ProcessInfo.processInfo.disableSuddenTermination()
        kiosk = !flags.windowed
        appLimit = flags.limit
        NSApp.setActivationPolicy(.regular)

        // --messages：命令行探测系统消息源，不创建窗口
        if flags.probeMessages {
            let probe = messageHub.cliProbe()
            if let d = try? JSONSerialization.data(withJSONObject: probe, options: [.prettyPrinted, .sortedKeys]),
               let s = String(data: d, encoding: .utf8) {
                print(s)
                if let path = flags.report { try? d.write(to: URL(fileURLWithPath: path)) }
            }
            NSApp.terminate(nil)
            return
        }

        // 窗口模式（Xcode ⌘R / 自测）永远不启用桌面层，避免遮住调试环境
        desktopLayer = flags.windowed ? false : UserDefaults.standard.bool(forKey: "FruitDesktopDesktopLayer")
        if desktopLayer { kiosk = false }
        setupMessageHub()

        // --launch=<bundleId>：命令行验证真实启动能力，不创建窗口
        if let bid = flags.launchBundle, !bid.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let method = self?.launch(bundleId: bid, path: "", name: bid, scheme: "", aliases: [])
                print("› --launch \(bid) → \(method ?? "FAILED")")
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return
        }

        rebuildWindows()
        applyPresentationOptions()
        installKeyMonitor()
        NSApp.activate(ignoringOtherApps: true)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(screenLayoutChanged),
                       name: NSApplication.didChangeScreenParametersNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidBecomeActive),
                       name: NSApplication.didBecomeActiveNotification, object: nil)
        // 休眠唤醒、屏幕解锁后 WKWebView 常出现白屏，主动补一帧并在必要时重载
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        if !flags.selfTest { startTimers() }
        if flags.selfTest {
            // 兜底看门狗：即使某一步卡住也不会把桌面留在覆盖状态
            DispatchQueue.main.asyncAfter(deadline: .now() + 22) { [weak self] in
                guard let self = self, !self.selfTestDone else { return }
                self.writeReport(["error": "self-test timed out"])
                NSApp.terminate(nil)
            }
        }
    }

    private func setupMessageHub() {
        messageHub.onUpdate = { [weak self] list, meta in
            guard let self = self else { return }
            let listJSON = jsJSON(list), metaJSON = jsJSON(meta)
            self.broadcast("window.applySystemMessages && window.applySystemMessages(\(listJSON), \(metaJSON))")
        }
        messageHub.onNew = { [weak self] msg in
            guard let self = self else { return }
            self.broadcast("window.pushSystemMessage && window.pushSystemMessage(\(jsJSON(msg)))")
        }
        messageHub.start()
    }

    // MARK: - 生命周期保护：杜绝「自动闪退」

    // 最后一个窗口被关掉（⌘W / 点红点 / 系统回收）时绝不退出，桌面 App 必须常驻
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        FruitLog.write("last window closed → keep alive")
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        FruitLog.write("reopen requested, visibleWindows=\(flag)")
        if windows.filter({ $0.isVisible }).isEmpty { rebuildWindows() }
        else { for w in windows { w.makeKeyAndOrderFront(nil) } }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        FruitLog.write("terminate requested by \(sender) — writing diagnostic before exit")
        return .terminateNow
    }

    // 普通窗口模式下点关闭按钮：只隐藏窗口，不结束进程
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        FruitLog.write("window close blocked (hidden instead): \(sender.title)")
        sender.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            if self.windows.filter({ $0.isVisible }).isEmpty {
                self.rebuildWindows()
            }
        }
        return false
    }

    @objc private func appDidBecomeActive() {
        ensureVisible()
        // 回到前台时强制补一帧，避免后台被暂停的 rAF 留下白屏
        broadcast("window.__fruitWake && window.__fruitWake()")
    }

    @objc private func systemDidWake() {
        FruitLog.write("system wake → refresh desktop / redraw")
        ensureVisible()
        broadcast("window.__fruitWake && window.__fruitWake()")
        syncDesktop(force: true)
        syncDock(force: true)
        syncMenuBar(force: true)
    }

    private func ensureVisible() {
        for w in windows where !w.isVisible { w.makeKeyAndOrderFront(nil) }
        if windows.isEmpty { rebuildWindows() }
    }

    // MARK: - 网页健康看门狗：修复白屏

    private func startTimers() {
        // 每 10 秒检查桌面壁纸、桌面文件、系统 Dock 是否变化
        syncTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.syncDesktop(force: false)
            self?.syncDock(force: false)
            self?.syncMenuBar(force: false)
        }
        // 每 6 秒给网页做一次心跳；内容进程被回收 / 页面丢失时自动重载
        watchdog = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
            self?.checkWebHealth()
        }
    }

    private func checkWebHealth() {
        for web in webViews {
            let key = ObjectIdentifier(web)
            // 页面还没 didFinish 前不做健康检查，避免加载过程中误判为白屏并反复重载
            guard readyWebs.contains(key) else { continue }
            web.evaluateJavaScript(
                "window.__fruitHeartbeat ? window.__fruitHeartbeat() : null") { [weak self] value, error in
                guard let self = self else { return }
                if let error = error {
                    FruitLog.write("heartbeat JS error: \(error.localizedDescription)")
                    self.recover(web, reason: "js-error")
                    return
                }
                guard let d = value as? [String: Any] else {
                    self.recover(web, reason: "no-heartbeat")
                    return
                }
                let ok = d["ok"] as? Bool ?? false
                let err = d["renderError"] as? String
                let frames = d["frames"] as? Int ?? 0
                if !ok || (err != nil && !(err ?? "").isEmpty) {
                    self.recover(web, reason: "bad-render ok=\(ok) err=\(err ?? "")")
                    return
                }
                // 动画帧停滞说明窗口在后台（WKWebView 会暂停 rAF）：只补一帧，不重载
                let prev = self.lastFrames[key] ?? -1
                if prev == frames {
                    self.broadcastOne(web, "window.__fruitWake && window.__fruitWake()")
                } else {
                    self.reloadCounts[key] = 0
                }
                self.lastFrames[key] = frames
            }
        }
    }

    private func recover(_ web: WKWebView, reason: String) {
        let key = ObjectIdentifier(web)
        let n = (reloadCounts[key] ?? 0) + 1
        reloadCounts[key] = n
        readyWebs.remove(key)
        FruitLog.write("white-screen recovery #\(n): \(reason)")
        guard n <= 3 else {
            FruitLog.write("recovery limit reached, backing off 30s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                self?.reloadCounts[key] = 0
            }
            return
        }
        if n == 1 {
            loadPage(into: web)
        } else {
            // 第二次起重建整个 WKWebView，绕开失效的 WebContent 进程
            let fresh = makeWebView(web.bounds)
            if let win = web.window {
                win.contentView = fresh
                if let idx = webViews.firstIndex(where: { $0 === web }) { webViews[idx] = fresh }
                loadPage(into: fresh)
            } else { loadPage(into: web) }
        }
    }

    private func broadcastOne(_ web: WKWebView, _ script: String) {
        if Thread.isMainThread { web.evaluateJavaScript(script, completionHandler: nil) }
        else { DispatchQueue.main.async { web.evaluateJavaScript(script, completionHandler: nil) } }
    }

    // WKWebView 内容进程被系统回收（内存压力 / 长时间后台）→ 页面直接变白，必须重载
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        FruitLog.write("WebContent process terminated → reload")
        recover(webView, reason: "webcontent-terminated")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        FruitLog.write("navigation failed: \(error.localizedDescription)")
        recover(webView, reason: "nav-failed")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        FruitLog.write("provisional navigation failed: \(error.localizedDescription)")
        recover(webView, reason: "provisional-failed")
    }

    // MARK: - 桌面背景 / 桌面内容 / 系统程序坞同步

    private func syncDesktop(force: Bool) {
        let wallKey = DesktopSync.wallpaperKey()
        let deskKey = DesktopSync.desktopSignature()
        let visibility = DesktopSync.systemVisibility()
        let visKey = "\(visibility["widgetsHidden"] ?? false)|\(visibility["desktopIconsHidden"] ?? false)"
        let needWall = force || wallKey != lastWallKey
        let needDesk = force || deskKey != lastDeskKey
        let needVis = force || visKey != lastVisKey
        if !needWall && !needDesk && !needVis { return }
        lastWallKey = wallKey; lastDeskKey = deskKey; lastVisKey = visKey
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            var payload: [String: Any] = [:]
            if needWall {
                let w = DesktopSync.wallpaper()
                payload["wallpaper"] = w
            }
            if needDesk {
                let items = DesktopSync.desktopItems()
                payload["items"] = items.list
                payload["itemsMeta"] = items.meta
            }
            payload["settings"] = ["useWallpaper": self.wallpaperOn,
                                   "showDesktopItems": self.desktopItemsOn,
                                   "showWidgets": self.widgetsOn,
                                   "followSystem": self.followSystemOn,
                                   "dockMode": self.dockMode,
                                   "dockSync": self.dockSyncOn]
            // 系统自身的小组件 / 桌面图标显隐状态 + 用户拖动后的图标位置
            payload["visibility"] = visibility
            payload["layout"] = self.iconLayout
            payload["access"] = DesktopSync.accessSummary()
            DispatchQueue.main.async {
                self.broadcast("window.applyDesktopSync && window.applyDesktopSync(\(jsJSON(payload)))")
            }
        }
    }

    private func syncDock(force: Bool) {
        let key = DesktopSync.dockSignature()
        if !force && key == lastDockKey { return }
        lastDockKey = key
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let d = DesktopSync.systemDock()
            let state: [String: Any] = ["dockMode": self.dockMode, "dockSync": self.dockSyncOn,
                                        "desktopLayer": self.desktopLayer]
            let listJSON = jsJSON(d.list), metaJSON = jsJSON(d.meta), stateJSON = jsJSON(state)
            DispatchQueue.main.async {
                self.broadcast("window.applySystemDock && window.applySystemDock(\(listJSON), \(metaJSON), \(stateJSON))")
            }
        }
    }

    private func menuBarBool(_ key: String, _ fallback: Bool) -> Bool {
        if let n = menuBarState[key] as? NSNumber { return n.boolValue }
        if let b = menuBarState[key] as? Bool { return b }
        return fallback
    }

    /// 网页渲染右上角小图标时使用的用户设置（原生 UserDefaults 是权威副本）
    private func menuBarStatePayload() -> [String: Any] {
        return [
            "hidden": menuBarState["hidden"] as? [String: Any] ?? [:],
            "order": menuBarState["order"] as? [Any] ?? [],
            "showBar": menuBarBool("showBar", true),
            "followSystem": menuBarBool("followSystem", true),
            "customOrder": menuBarBool("customOrder", false),
            "takeover": menuBarTakeover
        ]
    }

    private func syncMenuBar(force: Bool) {
        let key = MenuBarSync.signature()
        if !force && key == lastMenuKey { return }
        lastMenuKey = key
        let state = menuBarStatePayload()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let snap = MenuBarSync.snapshot()
            let listJSON = jsJSON(snap.list), metaJSON = jsJSON(snap.meta), stateJSON = jsJSON(state)
            DispatchQueue.main.async {
                self.broadcast("window.applySystemMenuBar && window.applySystemMenuBar(\(listJSON), \(metaJSON), \(stateJSON))")
            }
        }
    }

    private func applyDockMode(_ mode: String) {
        dockMode = (mode == "system") ? "system" : "app"
        UserDefaults.standard.set(dockMode, forKey: "FruitDesktopDockMode")
        applyPresentationOptions()
        FruitLog.write("dock mode → \(dockMode)")
        let meta: [String: Any] = ["dockMode": dockMode, "dockSync": dockSyncOn,
                                   "desktopLayer": desktopLayer, "kiosk": kiosk]
        broadcast("window.__fruitDockMode && window.__fruitDockMode(\(jsLiteral(dockMode)), \(jsJSON(meta)))")
        syncDock(force: true)
    }

    private func refreshEverything() {
        syncDesktop(force: true)
        syncDock(force: true)
        syncMenuBar(force: true)
        messageHub.refresh()
    }

    private func makeWebView(_ frame: NSRect) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.suppressesIncrementalRendering = false
        config.userContentController.add(self, name: "native")
        let web = WKWebView(frame: frame, configuration: config)
        web.autoresizingMask = [.width, .height]
        web.allowsBackForwardNavigationGestures = false
        web.allowsMagnification = false
        web.navigationDelegate = self
        return web
    }

    private func rebuildWindows() {
        var screens = flags.windowed ? [NSScreen.main].compactMap { $0 } : NSScreen.screens
        // 显示器休眠 / 拔线时 NSScreen.screens 可能瞬间为空：
        // 旧逻辑会先撤掉全部窗口又建不出新窗口，App 随即被判定「无窗口」而退出。
        if screens.isEmpty, let main = NSScreen.main { screens = [main] }
        if screens.isEmpty {
            FruitLog.write("no screens available — keep existing windows")
            windows.forEach { $0.makeKeyAndOrderFront(nil) }
            return
        }
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        webViews.removeAll()
        readyWebs.removeAll()
        for screen in screens {
            let frame: NSRect
            let style: NSWindow.StyleMask
            if flags.windowed {
                let visible = screen.visibleFrame
                frame = NSRect(x: visible.minX + max(24, (visible.width - 1280) / 2),
                               y: visible.minY + max(24, (visible.height - 820) / 2),
                               width: min(1280, visible.width - 48),
                               height: min(820, visible.height - 48))
                style = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            } else {
                frame = screen.frame
                style = [.borderless, .fullSizeContentView]
            }

            let win = DesktopWindow(contentRect: frame, styleMask: style,
                                    backing: .buffered, defer: false)
            if !flags.windowed { win.setFrame(screen.frame, display: true) }
            win.isOpaque = true
            win.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.13, blue: 0.09, alpha: 1)
            win.hasShadow = flags.windowed
            win.isMovable = flags.windowed
            win.isReleasedWhenClosed = false     // 关窗口不释放窗口对象，避免 App 跟着退出
            win.delegate = self
            win.title = flags.windowed ? "果实桌面 · 窗口模式" : "果实桌面"
            // 桌面接管层：位于 Finder 桌面图标之上、所有普通应用窗口之下
            let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            win.level = desktopLayer ? desktopLevel : .normal
            if !flags.windowed {
                win.collectionBehavior = desktopLayer
                    ? [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                    : [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            }
            win.acceptsMouseMovedEvents = true

            let web = makeWebView(win.contentView?.bounds ?? frame)
            win.contentView = web
            webViews.append(web)
            loadPage(into: web)
            win.makeKeyAndOrderFront(nil)
            windows.append(win)
        }
    }

    private func loadPage(into web: WKWebView) {
        var url: URL?
        var allowed: URL?
        if let override = flags.web, FileManager.default.fileExists(atPath: override) {
            url = URL(fileURLWithPath: override)
            allowed = url!.deletingLastPathComponent()
        } else if let bundled = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web"),
                  let resources = Bundle.main.resourceURL {
            url = bundled
            allowed = resources
        } else {
            // 源码直跑（未打包成 .app）时的回退路径
            let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/web/index.html")
            if FileManager.default.fileExists(atPath: dev.path) {
                url = dev
                allowed = dev.deletingLastPathComponent()
            }
        }
        guard let target = url, let access = allowed else {
            FruitLog.write("web/index.html missing → loading embedded fallback")
            let html = """
            <!doctype html><meta charset="utf-8"><body style="margin:0;background:#122018;color:#eaf5e9;
            font:14px -apple-system,PingFang SC,sans-serif;display:flex;align-items:center;justify-content:center;
            height:100vh;text-align:center"><div><h2>果实桌面</h2><p>界面资源缺失，请重新安装 App。</p>
            <p style="opacity:.6">⌘⌥R 重新载入 · 日志：~/Library/Logs/FruitDesktop.log</p></div></body>
            """
            web.loadHTMLString(html, baseURL: nil)
            return
        }
        FruitLog.write("loadPage \(target.path)")
        web.loadFileURL(target, allowingReadAccessTo: access)
    }

    @objc private func screenLayoutChanged() {
        if !flags.windowed { rebuildWindows() }
    }

    private func applyPresentationOptions() {
        // dockMode = system 时显示系统程序坞（隐藏内置程序坞）；app 时相反。
        // 桌面层模式始终保留系统 UI 可用，但「接管菜单栏」开启后系统菜单栏改为自动隐藏，
        // 鼠标移到屏幕顶端仍可唤出苹果原生菜单栏，不会把用户锁死在自定义界面里。
        // Xcode ⌘R / 自测的窗口模式不接管，避免影响调试环境。
        var opts: NSApplication.PresentationOptions = []
        if menuBarTakeover && !flags.windowed {
            if kiosk && !desktopLayer { opts.insert(.hideMenuBar) }
            else { opts.insert(.autoHideMenuBar) }
        }
        if dockMode != "system" { opts.insert(.hideDock) }
        NSApp.presentationOptions = opts
        FruitLog.write("presentationOptions=\(opts.rawValue) kiosk=\(kiosk) desktopLayer=\(desktopLayer) dockMode=\(dockMode) menuBarTakeover=\(menuBarTakeover)")
    }

    private func toggleKiosk() {
        if desktopLayer {
            setDesktopLayer(false)
            return
        }
        kiosk.toggle()
        applyPresentationOptions()
        broadcast("window.__fruitKiosk && window.__fruitKiosk(\(kiosk ? "true" : "false"))")
    }

    /// 接管应用桌面：窗口降到桌面层（不遮挡任何应用窗口），系统 UI 保持可用
    private func setDesktopLayer(_ on: Bool) {
        desktopLayer = on && !flags.windowed
        UserDefaults.standard.set(desktopLayer, forKey: "FruitDesktopDesktopLayer")
        if desktopLayer { kiosk = false }
        applyPresentationOptions()
        let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        for w in windows {
            w.level = desktopLayer ? level : .normal
            if desktopLayer { w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle] }
            else { w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary] }
        }
        let meta = jsJSON(["desktopLayer": desktopLayer, "loginItem": MessageHub.loginItemStatus(),
                           "dockMode": dockMode, "dockSync": dockSyncOn])
        broadcast("window.__fruitDesktopLayer && window.__fruitDesktopLayer(\(desktopLayer), \(meta))")
    }

    private func quit() {
        FruitLog.write("quit requested")
        NSApp.presentationOptions = []
        for w in windows { w.orderOut(nil) }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        FruitLog.write("applicationWillTerminate")
        NSApp.presentationOptions = []
    }

    // MARK: - 快捷键

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            let flags = event.modifierFlags
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            guard flags.contains(.command) else { return event }
            // ⌥1/2/3/0：桌面图标 / 壁纸 / 小组件显隐与图标复位；⌥4：切换菜单栏接管
            // 用 keyCode 避免 option 改字符（⌥3 会变成 ‹ 之类）
            if flags.contains(.option) {
                let toggle: [Int: String] = [18: "items", 19: "wallpaper", 20: "widgets",
                                             29: "resetIcons", 21: "menuBarTakeover"]
                if let which = toggle[Int(event.keyCode)] {
                    self.broadcast("window.__fruitToggleDesktop && window.__fruitToggleDesktop(\(jsLiteral(which)))")
                    return nil
                }
            }
            switch key {
            case "q": self.quit(); return nil
            case ",": self.broadcast("window.__fruitPrefs && window.__fruitPrefs()"); return nil
            case "r" where !flags.contains(.option): self.broadcast("window.__fruitRegrow && window.__fruitRegrow()"); return nil
            case "f" where flags.contains(.option): self.toggleKiosk(); return nil
            case "d" where flags.contains(.option):
                self.setDesktopLayer(!self.desktopLayer); return nil
            case "m" where flags.contains(.option):
                self.messageHub.refresh(); return nil
            case "b" where flags.contains(.option):
                self.applyDockMode(self.dockMode == "system" ? "app" : "system"); return nil
            case "s" where flags.contains(.option):
                self.refreshEverything(); return nil
            case "r" where flags.contains(.option):
                FruitLog.write("manual page reload")
                for web in self.webViews { self.loadPage(into: web) }
                return nil
            default: return event
            }
        }
    }

    // MARK: - 注入真实应用清单

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        FruitLog.write("page didFinish → inject apps / messages / desktop / dock")
        readyWebs.insert(ObjectIdentifier(webView))
        reloadCounts[ObjectIdentifier(webView)] = 0
        injectApps(into: webView, limit: appLimit)
        // 网页可能晚于消息中枢首轮扫描，主动补一次全量状态
        messageHub.flush()
        let meta = jsJSON(["desktopLayer": desktopLayer, "loginItem": MessageHub.loginItemStatus(),
                           "kiosk": kiosk, "dockMode": dockMode, "dockSync": dockSyncOn])
        webView.evaluateJavaScript(
            "window.__fruitDesktopLayer && window.__fruitDesktopLayer(\(desktopLayer), \(meta))",
            completionHandler: nil)
        webView.evaluateJavaScript(
            "window.__fruitDockMode && window.__fruitDockMode(\(jsLiteral(dockMode)), \(meta))",
            completionHandler: nil)
        lastWallKey = ""; lastDeskKey = ""; lastDockKey = ""; lastVisKey = ""; lastMenuKey = ""
        syncDesktop(force: true)
        syncDock(force: true)
        syncMenuBar(force: true)
    }

    private func injectApps(into web: WKWebView, limit: Int) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = AppScanner.scan(limit: limit, boost: self.messageHub.boostBundleIds())
            // LaunchServices 能解析到应用 URL ⇒ 该 Bundle ID 可真实启动
            let launchable = result.list.compactMap { $0["bundleId"] as? String }
                .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }.count
            let script = "window.applyNativeApps ? window.applyNativeApps(\(result.json), \(result.total), \(limit)) : false"
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.lastScanTotal = result.total
                self.lastInjected = result.list.count
                self.lastLaunchable = launchable
                print("› 本机扫描到 \(result.total) 个应用，注入 \(result.list.count) 个（\(launchable) 个可真实启动）")
                web.evaluateJavaScript(script) { _, error in
                    if let error = error { print("× 注入失败: \(error.localizedDescription)") }
                    if self.flags.selfTest { self.finishSelfTestSoon(web) }
                    if self.flags.recordDir != nil { self.startRecording(web) }
                }
            }
        }
    }

    // MARK: - 动图录制（--record=<目录>）

    private var recordIndex = 0

    /// 开启自动旋转视角，按固定间隔抓帧，用于生成 README 里的动图
    private func startRecording(_ web: WKWebView) {
        guard flags.recordDir != nil, recordIndex == 0 else { return }
        let dir = flags.recordDir!
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        web.evaluateJavaScript("window.__fruitAuto && window.__fruitAuto(false)")
        print("› 开始录制动图：\(dir)（\(flags.recordFrames) 帧 @ \(flags.recordFps)fps）")
        recordNextFrame(web, dir: dir)
    }

    /// 录制帧：优先用前端合成（canvas + 壁纸），失败则退回窗口视图截图
    private func recordNextFrame(_ web: WKWebView, dir: String) {
        let index = recordIndex + 1
        let path = String(format: "%@/frame-%03d.png", dir, index)
        let yaw = Double(index) * 0.045
        let script = String(format: "window.__fruitCapture ? window.__fruitCapture(1200, 770, %.4f) : null", yaw)
        web.evaluateJavaScript(script) { [weak self] value, error in
            guard let self = self else { return }
            var written = false
            if let dataURL = value as? String,
               let comma = dataURL.firstIndex(of: ","),
               let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
               let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                written = true
            }
            if !written {
                // 前端合成不可用时，抓窗口视图（含全部 DOM 层）
                if let png = self.snapshotWindowView() {
                    try? png.write(to: URL(fileURLWithPath: path))
                    written = true
                }
            }
            if !written {
                print("× 第 \(index) 帧导出失败: \(error?.localizedDescription ?? "no data")")
            }
            self.recordIndex = index
            if index >= self.flags.recordFrames {
                print("✓ 录制完成：\(index) 帧 → \(dir)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSApp.terminate(nil) }
                return
            }
            let delay = 1.0 / Double(self.flags.recordFps)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.recordNextFrame(web, dir: dir)
            }
        }
    }

    /// 用窗口内容视图生成 PNG，包含 WebView 之外的 DOM 图标层
    private func snapshotWindowView() -> Data? {
        guard let win = windows.first(where: { $0.isVisible }) ?? windows.first else { return nil }
        let view = win.contentView
        guard let view = view, view.bounds.width > 1, view.bounds.height > 1 else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: - 网页 → 原生

    func userContentController(_ userContentController: WKUserContentController,
                                didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "launch":
            let name = body["name"] as? String ?? ""
            let bundleId = body["bundleId"] as? String ?? ""
            let path = body["path"] as? String ?? ""
            let scheme = body["scheme"] as? String ?? ""
            let aliases = body["aliases"] as? [String] ?? [name]
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let method = self?.launch(bundleId: bundleId, path: path,
                                          name: name, scheme: scheme, aliases: aliases)
                DispatchQueue.main.async { [weak self] in
                    let n = jsLiteral(name)
                    if let method = method {
                        print("› 已启动 \(name)（\(method)）")
                        self?.broadcast("window.__fruitLaunchOK && window.__fruitLaunchOK(\(n), \(jsLiteral(method)))")
                    } else {
                        self?.broadcast("window.__fruitLaunchFailed && window.__fruitLaunchFailed(\(n))")
                    }
                }
            }
        case "refreshApps":
            if let n = body["limit"] as? Int { appLimit = max(8, min(48, n)) }
            if let web = message.webView { injectApps(into: web, limit: appLimit) }
        case "reveal":
            let path = body["path"] as? String ?? ""
            if !path.isEmpty { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        case "quit": quit()
        case "kiosk": toggleKiosk()
        case "refreshMessages": messageHub.refresh()
        case "requestAccess":
            messageHub.requestAccess { [weak self] granted in
                self?.broadcast("window.__fruitAccessResult && window.__fruitAccessResult(\(granted ? "true" : "false"))")
            }
        case "openPrivacy": MessageHub.openPrivacySettings()
        case "openCalendarSettings": MessageHub.openCalendarSettings()
        case "markRead":
            let ids = body["ids"] as? [String] ?? []
            messageHub.markRead(ids)
        case "markAllRead": messageHub.markAllRead()
        case "setLoginItem":
            let on = body["on"] as? Bool ?? false
            let status = MessageHub.setLoginItem(on)
            broadcast("window.__fruitLoginItem && window.__fruitLoginItem(\(jsLiteral(status)))")
        case "setDesktopLayer":
            let on = body["on"] as? Bool ?? false
            setDesktopLayer(on)
        case "setDockMode":
            applyDockMode(body["mode"] as? String ?? "app")
        case "setDesktopSync":
            if let v = body["wallpaper"] as? Bool {
                wallpaperOn = v; UserDefaults.standard.set(v, forKey: "FruitDesktopWallpaperOn")
            }
            if let v = body["items"] as? Bool {
                desktopItemsOn = v; UserDefaults.standard.set(v, forKey: "FruitDesktopItemsOn")
            }
            if let v = body["dockSync"] as? Bool {
                dockSyncOn = v; UserDefaults.standard.set(v, forKey: "FruitDesktopDockSync")
            }
            if let v = body["widgets"] as? Bool {
                widgetsOn = v; UserDefaults.standard.set(v, forKey: "FruitDesktopWidgetsOn")
            }
            if let v = body["followSystem"] as? Bool {
                followSystemOn = v; UserDefaults.standard.set(v, forKey: "FruitDesktopFollowSystem")
            }
            if let layout = body["layout"] as? [String: Any] {
                // 只保存归一化坐标，防止注入任意大对象
                var clean: [String: Any] = [:]
                for (k, raw) in layout.prefix(200) {
                    guard let p = raw as? [String: Any],
                          let x = p["x"] as? NSNumber, let y = p["y"] as? NSNumber else { continue }
                    clean[k] = ["x": max(0, min(1, x.doubleValue)), "y": max(0, min(1, y.doubleValue))]
                }
                iconLayout = clean
                UserDefaults.standard.set(clean, forKey: "FruitDesktopIconLayout")
                broadcast("window.applyIconLayout && window.applyIconLayout(\(jsJSON(clean)))")
            }
            let st: [String: Any] = ["useWallpaper": wallpaperOn,
                                     "showDesktopItems": desktopItemsOn,
                                     "showWidgets": widgetsOn,
                                     "followSystem": followSystemOn,
                                     "dockSync": dockSyncOn, "dockMode": dockMode]
            broadcast("window.applyDesktopSettings && window.applyDesktopSettings(\(jsJSON(st)))")
        case "setMenuBar":
            // 只保存稳定 id 与布尔开关，限制条目数量，避免网页注入任意大对象
            var st = menuBarState
            if let hidden = body["hidden"] as? [String: Any] {
                var clean: [String: Any] = [:]
                for (k, raw) in hidden.prefix(120) where k.count <= 128 {
                    if let n = raw as? NSNumber { clean[k] = n.boolValue }
                    else if let b = raw as? Bool { clean[k] = b }
                }
                st["hidden"] = clean
            }
            if let order = body["order"] as? [Any] {
                st["order"] = order.prefix(120).compactMap { $0 as? String }.filter { $0.count <= 128 }
            }
            for key in ["showBar", "followSystem", "customOrder"] {
                if let n = body[key] as? NSNumber { st[key] = n.boolValue }
                else if let b = body[key] as? Bool { st[key] = b }
            }
            if let n = body["takeover"] as? NSNumber { menuBarTakeover = n.boolValue }
            else if let b = body["takeover"] as? Bool { menuBarTakeover = b }
            menuBarState = st
            UserDefaults.standard.set(st, forKey: "FruitDesktopMenuBarState")
            UserDefaults.standard.set(menuBarTakeover, forKey: "FruitDesktopMenuBarTakeover")
            applyPresentationOptions()
            broadcast("window.applyMenuBarState && window.applyMenuBarState(\(jsJSON(menuBarStatePayload())))")
        case "menuBarAction":
            if !MenuBarSync.perform(body) {
                let name = jsLiteral(body["name"] as? String ?? "小图标")
                broadcast("window.__fruitMenuBarActionFailed && window.__fruitMenuBarActionFailed(\(name))")
            }
        case "requestAccessibility":
            MenuBarSync.openAccessibilitySettings()
            let granted = MenuBarSync.requestAccessibility()
            broadcast("window.__fruitAccessibility && window.__fruitAccessibility(\(granted ? "true" : "false"))")
            syncMenuBar(force: true)
        case "openAccessibility": MenuBarSync.openAccessibilitySettings()
        case "refreshMenuBar": syncMenuBar(force: true)
        case "refreshDesktop":
            refreshEverything()
        case "reloadPage":
            FruitLog.write("reloadPage from UI")
            for web in webViews { loadPage(into: web) }
        case "openPath":
            let path = body["path"] as? String ?? ""
            if !DesktopSync.openPath(path) {
                broadcast("window.__fruitLaunchFailed && window.__fruitLaunchFailed(\(jsLiteral((path as NSString).lastPathComponent)))")
            }
        default: break
        }
    }

    /// 按 Bundle ID → 应用路径 → 别名 → URL scheme 依次尝试真实启动
    private func launch(bundleId: String, path: String, name: String,
                        scheme: String, aliases: [String]) -> String? {
        func open(_ args: [String]) -> Bool {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            task.arguments = args
            task.standardOutput = Pipe()
            task.standardError = Pipe()
            do {
                try task.run()
                task.waitUntilExit()
                return task.terminationStatus == 0
            } catch { return false }
        }

        if !bundleId.isEmpty && open(["-b", bundleId]) { return "Bundle ID" }
        if !path.isEmpty && FileManager.default.fileExists(atPath: path) && open(["-a", path]) { return "应用路径" }
        for alias in aliases where !alias.isEmpty {
            if open(["-a", alias]) { return "应用别名 \(alias)" }
        }
        if !scheme.isEmpty, let url = URL(string: scheme),
           NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            return "URL scheme"
        }
        return nil
    }

    private func broadcast(_ script: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.broadcast(script) }
            return
        }
        for web in webViews { web.evaluateJavaScript(script, completionHandler: nil) }
    }

    // MARK: - 自测

    private func finishSelfTestSoon(_ web: WKWebView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            self?.selfTestWhenReady(web, attempt: 0)
        }
    }

    /// 壁纸 dataURL 解码完成、界面稳定后再抓报告与截图，避免拍到「背景还没画出来」的中间态
    private func selfTestWhenReady(_ web: WKWebView, attempt: Int) {
        web.evaluateJavaScript("window.__fruitHeartbeat ? window.__fruitHeartbeat() : null") { [weak self] value, _ in
            guard let self = self else { return }
            let hb = value as? [String: Any]
            let hasWallpaper = hb?["wallpaper"] as? Bool ?? false
            let ready = hb?["wallpaperReady"] as? Bool ?? true
            if hasWallpaper && !ready && attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.selfTestWhenReady(web, attempt: attempt + 1)
                }
                return
            }
            self.finishSelfTest(web)
        }
    }

    private func finishSelfTest(_ web: WKWebView) {
        web.evaluateJavaScript("window.__fruitDiagnostics ? window.__fruitDiagnostics() : null") { [weak self] value, _ in
            guard let self = self else { return }
            var report: [String: Any] = [
                "bundlePath": Bundle.main.bundlePath,
                "executable": Bundle.main.executableURL?.path ?? "",
                "scannedTotal": self.lastScanTotal,
                "injected": self.lastInjected,
                "launchable": self.lastLaunchable,
                "windowed": self.flags.windowed,
                "limit": self.appLimit,
                "messages": self.messageHub.status(),
                "desktopLayer": self.desktopLayer
            ]
            if let diag = value as? [String: Any] { report["diagnostics"] = diag }
            else { report["diagnostics"] = "unavailable" }
            self.writeReport(report)
            self.capture(web, report: report)
        }
    }

    private func capture(_ web: WKWebView, report: [String: Any]) {
        guard let path = flags.snapshot else {
            print("✓ 自测完成（未请求截图）")
            selfTestDone = true
            NSApp.terminate(nil)
            return
        }
        let cfg = WKSnapshotConfiguration()
        web.takeSnapshot(with: cfg) { [weak self] image, error in
            guard let self = self else { return }
            var updated = report
            if let image = image,
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                do {
                    try png.write(to: URL(fileURLWithPath: path))
                    updated["screenshot"] = path
                    updated["screenshotBytes"] = png.count
                    print("✓ 截图已保存：\(path)")
                } catch let writeError {
                    updated["screenshotError"] = writeError.localizedDescription
                }
            } else {
                updated["screenshotError"] = error?.localizedDescription ?? "snapshot failed"
            }
            self.writeReport(updated)
            self.selfTestDone = true
            NSApp.terminate(nil)
        }
    }

    private func writeReport(_ dict: [String: Any]) {
        guard let path = flags.report,
              let data = try? JSONSerialization.data(withJSONObject: dict,
                                                    options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 自测报告：\(path)")
    }
}

private func jsJSON(_ obj: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          var s = String(data: data, encoding: .utf8) else { return "null" }
    s = s.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
         .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    return s
}

private func jsLiteral(_ s: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
          let arr = String(data: data, encoding: .utf8), arr.count >= 2 else { return "\"\"" }
    return String(arr.dropFirst().dropLast())
}

autoreleasepool {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
