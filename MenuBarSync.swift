import Cocoa
import Foundation
import ApplicationServices
import Carbon

// 果实桌面 · 系统菜单栏（右上角小图标）同步
// ---------------------------------------------------------------------------
// 目标：把 macOS 原生菜单栏右侧的「状态项」接管到网页顶栏，同步显示、显隐与排序。
// 数据全部来自本机真实来源，不编造系统里不存在的图标：
//   1. com.apple.controlcenter：NSStatusItem VisibleCC / Visible / Preferred Position
//      —— 控制中心模块的真实显隐与用户拖动后的位置（macOS 自己维护的偏好）。
//   2. com.apple.systemuiserver：menuExtras（旧式系统菜单扩展）。
//   3. 辅助功能（AX）授权后：枚举各进程 AXMenuBar 右侧的 AXMenuBarItem，
//      读取第三方状态项的标题、位置、所属 App 与真实图标。未授权时如实告知。
//   4. 系统真实状态值：pmset 电池百分比、networksetup Wi‑Fi 名称、
//      Text Input Services 当前输入源；时钟由网页按本机时间渲染。
// 点击小图标：系统模块打开对应系统设置面板；第三方项激活/启动对应 App；
//   有 AX 权限时优先直接按下原生状态项，行为与苹果菜单栏一致。
// ---------------------------------------------------------------------------

enum MenuBarSync {

    private struct Module {
        let key: String          // 系统偏好里的模块名
        let id: String           // 稳定 id（用于网页显隐/排序持久化）
        let name: String
        let symbol: String       // 网页 SVG 图标名
        let settings: String     // 对应的系统设置面板
        let kind: String
        let fallbackPos: CGFloat // 无 Preferred Position 时距屏幕右边缘的估计值
        let fixed: Bool          // macOS 常驻项，偏好缺失也视为存在
    }

    private static let modules: [Module] = [
        Module(key: "BentoBox-0", id: "controlcenter", name: "控制中心", symbol: "controlcenter",
               settings: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
               kind: "settings", fallbackPos: 135, fixed: true),
        Module(key: "Spotlight", id: "spotlight", name: "聚焦搜索", symbol: "spotlight",
               settings: "x-apple.systempreferences:com.apple.Spotlight-Settings.extension",
               kind: "spotlight", fallbackPos: 40, fixed: true),
        Module(key: "Clock", id: "clock", name: "日期与时间", symbol: "clock",
               settings: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension",
               kind: "clock", fallbackPos: 10, fixed: true),
        Module(key: "WiFi", id: "wifi", name: "Wi‑Fi", symbol: "wifi",
               settings: "x-apple.systempreferences:com.apple.WiFi-Settings.extension",
               kind: "settings", fallbackPos: 177, fixed: false),
        Module(key: "Bluetooth", id: "bluetooth", name: "蓝牙", symbol: "bluetooth",
               settings: "x-apple.systempreferences:com.apple.Bluetooth-Settings.extension",
               kind: "settings", fallbackPos: 200, fixed: false),
        Module(key: "Battery", id: "battery", name: "电池", symbol: "battery",
               settings: "x-apple.systempreferences:com.apple.Battery-Settings.extension",
               kind: "settings", fallbackPos: 215, fixed: false),
        Module(key: "Sound", id: "sound", name: "音量", symbol: "volume",
               settings: "x-apple.systempreferences:com.apple.Sound-Settings.extension",
               kind: "settings", fallbackPos: 325, fixed: false),
        Module(key: "FocusModes", id: "focus", name: "专注模式", symbol: "focus",
               settings: "x-apple.systempreferences:com.apple.Focus-Settings.extension",
               kind: "settings", fallbackPos: 350, fixed: false),
        Module(key: "AirDrop", id: "airdrop", name: "隔空投送", symbol: "airdrop",
               settings: "x-apple.systempreferences:com.apple.AirDrop-Settings.extension",
               kind: "settings", fallbackPos: 375, fixed: false),
        Module(key: "ScreenMirroring", id: "screenmirroring", name: "屏幕镜像", symbol: "mirror",
               settings: "x-apple.systempreferences:com.apple.Displays-Settings.extension",
               kind: "settings", fallbackPos: 395, fixed: false),
        Module(key: "Display", id: "display", name: "显示器亮度", symbol: "brightness",
               settings: "x-apple.systempreferences:com.apple.Displays-Settings.extension",
               kind: "settings", fallbackPos: 410, fixed: false),
        Module(key: "KeyboardBrightness", id: "keyboardbrightness", name: "键盘亮度", symbol: "brightness",
               settings: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
               kind: "settings", fallbackPos: 425, fixed: false),
        Module(key: "AccessibilityShortcuts", id: "accessibility", name: "辅助功能快捷键", symbol: "accessibility",
               settings: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
               kind: "settings", fallbackPos: 440, fixed: false),
        Module(key: "MusicRecognition", id: "musicrecognition", name: "听歌识曲", symbol: "music",
               settings: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
               kind: "settings", fallbackPos: 455, fixed: false),
        Module(key: "StageManager", id: "stagemanager", name: "台前调度", symbol: "stage",
               settings: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
               kind: "settings", fallbackPos: 470, fixed: false),
        Module(key: "Siri", id: "siri", name: "Siri", symbol: "siri",
               settings: "x-apple.systempreferences:com.apple.Siri-Settings.extension",
               kind: "settings", fallbackPos: 155, fixed: false),
        Module(key: "VPN", id: "vpn", name: "VPN", symbol: "vpn",
               settings: "x-apple.systempreferences:com.apple.Network-Settings.extension",
               kind: "settings", fallbackPos: 480, fixed: false),
        Module(key: "NowPlaying", id: "nowplaying", name: "正在播放", symbol: "music",
               settings: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
               kind: "settings", fallbackPos: 495, fixed: false),
        Module(key: "TimeMachine", id: "timemachine", name: "时间机器", symbol: "timemachine",
               settings: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension",
               kind: "settings", fallbackPos: 510, fixed: false),
        Module(key: "User", id: "user", name: "用户切换", symbol: "user",
               settings: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension",
               kind: "settings", fallbackPos: 525, fixed: false)
    ]

    // MARK: - 偏好 / 通用工具

    private static func pref(_ key: String, _ domain: String = "com.apple.controlcenter") -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }

    private static func boolValue(_ v: Any?) -> Bool? {
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return (s as NSString).boolValue }
        return nil
    }

    private static func numValue(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func run(_ path: String, _ args: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static var screenWidth: CGFloat {
        NSScreen.main?.frame.width ?? NSScreen.screens.first?.frame.width ?? 1440
    }

    // MARK: - 系统真实状态值

    private static func batteryInfo() -> [String: Any] {
        let out = run("/usr/bin/pmset", ["-g", "batt"])
        guard let m = firstMatch("(\\d+)%", in: out), let pct = Int(m) else { return [:] }
        let charging = out.lowercased().contains("charging") && !out.lowercased().contains("not charging")
        return ["percent": pct, "charging": charging, "text": "\(pct)%"]
    }

    private static func wifiInfo() -> [String: Any] {
        // 先找真实的 Wi‑Fi 硬件端口，避免不同机型 en0/en1 混淆
        let ports = run("/usr/sbin/networksetup", ["-listallhardwareports"])
        var device = "en0"
        let lines = ports.components(separatedBy: .newlines)
        for (i, line) in lines.enumerated() where line.contains("Wi-Fi") || line.contains("AirPort") {
            if i + 1 < lines.count {
                let d = lines[i + 1].split(separator: ":").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                if !d.isEmpty { device = d }
            }
            break
        }
        let out = run("/usr/sbin/networksetup", ["-getairportnetwork", device])
        let lower = out.lowercased()
        if lower.contains("not a wi-fi interface") || lower.contains("not a airport") { return [:] }
        if lower.contains("not associated") || lower.contains("未关联") || lower.contains("未连接") {
            return ["connected": false, "text": "Wi‑Fi 未连接"]
        }
        let parts = out.split(separator: ":", maxSplits: 1).map(String.init)
        let ssid = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if ssid.isEmpty { return ["connected": false, "text": "Wi‑Fi 未连接"] }
        return ["connected": true, "ssid": ssid, "text": "Wi‑Fi · \(ssid)"]
    }

    private static func inputSourceInfo() -> [String: Any]? {
        if !Thread.isMainThread {
            return DispatchQueue.main.sync { inputSourceInfo() }
        }
        let src = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyLocalizedName) else { return nil }
        let name = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        let list = TISCreateInputSourceList(nil, false).takeRetainedValue() as? [TISInputSource] ?? []
        guard list.count > 1 else { return nil }   // 系统只有一个输入源时菜单栏本就不显示
        let short: String
        if let ch = name.first, ch.unicodeScalars.allSatisfy({ $0.value < 128 }) { short = String(ch).uppercased() }
        else { short = String(name.prefix(1)) }
        return ["text": short, "name": name, "count": list.count]
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    // MARK: - 辅助功能

    static func isTrusted() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// 弹出系统授权提示；返回当前状态（授权后需重启 App 才能被系统列入列表）
    @discardableResult
    static func requestAccessibility() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        let links = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension"
        ]
        for s in links {
            if let url = URL(string: s), NSWorkspace.shared.open(url) { break }
        }
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success,
              let s = v as? String else { return "" }
        return s
    }

    private static func axX(_ el: AXUIElement) -> CGFloat? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &v) == .success,
              let raw = v, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        var p = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &p) == true else { return nil }
        return p.x
    }

    private static func axChildren(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &v) == .success,
              let raw = v, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return [] }
        let bar = raw as! AXUIElement
        var c: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &c) == .success,
              let children = c as? [AXUIElement] else { return [] }
        return children
    }

    /// 授权后枚举菜单栏右侧状态项；未授权返回空，绝不猜测第三方图标
    private static func axItems() -> [[String: Any]] {
        guard isTrusted() else { return [] }
        let width = screenWidth
        var out: [[String: Any]] = []
        let apps = NSWorkspace.shared.runningApplications
        for app in apps {
            let bid = app.bundleIdentifier ?? ""
            if bid == "cn.workbuddy.fruitdesktop" { continue }
            let children = axChildren(pid: app.processIdentifier)
            if children.isEmpty { continue }
            for (i, el) in children.enumerated() {
                let role = axString(el, kAXRoleAttribute)
                if !role.isEmpty && role != "AXMenuBarItem" { continue }
                guard let x = axX(el), x > width * 0.42 else { continue }  // 只看右侧状态区
                let title = axString(el, kAXTitleAttribute)
                let desc = axString(el, kAXDescriptionAttribute)
                let help = axString(el, kAXHelpAttribute)
                let label = [title, desc, help, app.localizedName ?? ""]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty }) ?? "状态图标"
                var item: [String: Any] = [
                    "pid": Int(app.processIdentifier), "axIndex": i, "x": Double(x),
                    "title": label, "desc": [title, desc, help].filter { !$0.isEmpty }.joined(separator: " · "),
                    "bundleId": bid, "appName": app.localizedName ?? label
                ]
                if let url = app.bundleURL?.path,
                   let icon = DesktopSync.pngDataURL(NSWorkspace.shared.icon(forFile: url), side: 48) {
                    item["icon"] = icon
                }
                out.append(item)
            }
        }
        return out
    }

    private static func moduleIdForAX(_ text: String) -> String? {
        let t = text.lowercased()
        if t.contains("wi-fi") || t.contains("wifi") || t.contains("wi fi") || t.contains("无线") { return "wifi" }
        if t.contains("蓝牙") || t.contains("bluetooth") { return "bluetooth" }
        if t.contains("电池") || t.contains("battery") { return "battery" }
        if t.contains("音量") || t.contains("sound") || t.contains("volume") { return "sound" }
        if t.contains("控制中心") || t.contains("control center") || t.contains("controlcenter") { return "controlcenter" }
        if t.contains("专注") || t.contains("focus") || t.contains("勿扰") { return "focus" }
        if t.contains("时钟") || t.contains("clock") || t.contains("date & time") || t.contains("日期") { return "clock" }
        if t.contains("spotlight") || t.contains("聚焦") { return "spotlight" }
        if t.contains("siri") { return "siri" }
        if t.contains("输入") || t.contains("input source") || t.contains("abc") { return "inputsource" }
        return nil
    }

    // MARK: - 同步签名（避免每次轮询都重建 DOM 打断拖拽）

    static func signature() -> String {
        var parts: [String] = []
        for m in modules {
            for key in ["NSStatusItem VisibleCC \(m.key)", "NSStatusItem Visible \(m.key)",
                        "NSStatusItem Preferred Position \(m.key)"] {
                if let v = pref(key) { parts.append("\(key)=\(v)") }
            }
        }
        for i in 0..<8 {
            let k = "NSStatusItem Visible Item-\(i)"
            if let v = pref(k) { parts.append("\(k)=\(v)") }
        }
        if let extras = pref("menuExtras", "com.apple.systemuiserver") {
            parts.append("menuExtras=\(extras)")
        }
        let trusted = isTrusted()
        let accessories = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy != .regular && ($0.bundleIdentifier ?? "") != "cn.workbuddy.fruitdesktop" }
            .map { "\($0.processIdentifier):\($0.bundleIdentifier ?? "")" }
            .sorted().joined(separator: ",")
        // 状态数值（电池 / Wi‑Fi）每 30 秒刷新一次
        return "\(parts.joined(separator: "|"))|ax=\(trusted)|apps=\(accessories)|t=\(Int(Date().timeIntervalSince1970 / 30))"
    }

    // MARK: - 主快照

    static func snapshot() -> (list: [[String: Any]], meta: [String: Any]) {
        let width = screenWidth
        let trusted = isTrusted()
        var list: [[String: Any]] = []
        var systemHidden = 0
        var ccCount = 0
        var extrasCount = 0

        // 1) 控制中心模块：系统真实显隐 + 用户拖动后的 Preferred Position
        for m in modules {
            var shown: Bool? = boolValue(pref("NSStatusItem VisibleCC \(m.key)"))
            if shown == nil { shown = boolValue(pref("NSStatusItem Visible \(m.key)")) }
            // BentoBox 是控制中心总模块的旧键名，兼容只写了旧键的系统
            if shown == nil && m.id == "controlcenter" { shown = boolValue(pref("NSStatusItem Visible BentoBox")) }
            if shown == nil && !m.fixed { continue }   // 偏好里不存在 ⇒ 系统没有这个状态项
            let visible = shown ?? true
            if !visible { systemHidden += 1 }
            var pos = numValue(pref("NSStatusItem Preferred Position \(m.key)")) ?? Double(m.fallbackPos)
            if pos < 0 || pos > Double(width) { pos = Double(m.fallbackPos) }
            var item: [String: Any] = [
                "id": m.id, "name": m.name, "symbol": m.symbol, "kind": m.kind,
                "settings": m.settings, "source": "com.apple.controlcenter",
                "systemVisible": visible, "x": Double(width) - pos, "group": "system"
            ]
            if m.id == "battery" { item.merge(batteryInfo()) { _, new in new } }
            if m.id == "wifi" { item.merge(wifiInfo()) { _, new in new } }
            if !visible { item["systemHidden"] = true }
            list.append(item)
            ccCount += 1
        }

        // 控制中心里用户单独打开的模块位（Item-N），Visible=1 才列入
        for i in 0..<8 {
            let key = "Item-\(i)"
            guard boolValue(pref("NSStatusItem Visible \(key)")) == true ||
                  boolValue(pref("NSStatusItem VisibleCC \(key)")) == true else { continue }
            let pos = numValue(pref("NSStatusItem Preferred Position \(key)")) ?? Double(540 + i * 24)
            list.append([
                "id": "cc-\(key.lowercased())", "name": "控制中心模块 \(i + 1)", "symbol": "controlcenter",
                "kind": "settings", "settings": "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
                "source": "com.apple.controlcenter", "systemVisible": true,
                "x": Double(width) - min(pos, Double(width) - 20), "group": "system"
            ])
            ccCount += 1
        }

        // 2) 旧式系统菜单扩展（menuExtras）
        if let extras = pref("menuExtras", "com.apple.systemuiserver") as? [String], !extras.isEmpty {
            for (i, path) in extras.prefix(8).enumerated() {
                let name = (path as NSString).lastPathComponent.replacingOccurrences(of: ".menu", with: "")
                list.append([
                    "id": "extra-\(i)", "name": name, "symbol": "generic", "kind": "settings",
                    "settings": "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
                    "source": "com.apple.systemuiserver", "systemVisible": true,
                    "x": Double(width) - Double(560 + i * 26), "group": "system"
                ])
                extrasCount += 1
            }
        }

        // 3) 当前输入源（系统有多个输入源时，macOS 菜单栏本就会显示）
        if let info = inputSourceInfo(), !list.contains(where: { ($0["id"] as? String) == "inputsource" }) {
            var item: [String: Any] = [
                "id": "inputsource", "name": "输入源 · \(info["name"] ?? "")", "symbol": "inputsource",
                "kind": "settings", "settings": "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
                "source": "Text Input Services", "systemVisible": true,
                "x": Double(width) - 430, "group": "system"
            ]
            item.merge(info) { _, new in new }
            list.append(item)
        }

        // 4) 辅助功能枚举到的真实状态项：匹配已知模块则补充 AX 点击能力，否则作为第三方图标
        let ax = axItems()
        var axAdded = 0
        var perApp: [String: Int] = [:]
        for var it in ax {
            let label = "\(it["title"] ?? "") \(it["desc"] ?? "")"
            if let mid = moduleIdForAX(label),
               let idx = list.firstIndex(where: { ($0["id"] as? String) == mid }) {
                list[idx]["axPid"] = it["pid"] ?? 0
                list[idx]["axIndex"] = it["axIndex"] ?? 0
                if let x = it["x"] as? Double { list[idx]["x"] = x }
                list[idx]["axTitle"] = it["title"] ?? ""
                list[idx]["axAvailable"] = true
                continue
            }
            let key = (it["bundleId"] as? String ?? "") + "|" + String(it["appName"] as? String ?? "")
            let used = perApp[key] ?? 0
            if used >= 4 { continue }
            perApp[key] = used + 1
            it["id"] = "app-" + (it["bundleId"] as? String ?? "unknown").replacingOccurrences(of: ".", with: "-") + "-\(used)"
            it["name"] = it["title"] ?? it["appName"] ?? "状态图标"
            it["symbol"] = "app"
            it["kind"] = "app"
            it["source"] = "Accessibility"
            it["systemVisible"] = true
            it["group"] = "app"
            list.append(it)
            axAdded += 1
        }

        list.sort { (($0["x"] as? Double) ?? 0) < (($1["x"] as? Double) ?? 0) }
        for (i, _) in list.enumerated() { list[i]["systemIndex"] = i }

        let meta: [String: Any] = [
            "ok": true,
            "source": "com.apple.controlcenter / com.apple.systemuiserver / Accessibility / Text Input Services",
            "axTrusted": trusted,
            "controlCenterItems": ccCount,
            "menuExtras": extrasCount,
            "axItems": ax.count,
            "thirdPartyItems": axAdded,
            "systemHiddenCount": systemHidden,
            "screenWidth": Int(width),
            "hint": trusted
                ? "已读取系统控制中心偏好与辅助功能状态项"
                : "第三方状态项需要「辅助功能」授权；系统控制中心项目已按真实偏好同步"
        ]
        return (list, meta)
    }

    // MARK: - 点击小图标：执行真实系统动作

    static func perform(_ info: [String: Any]) -> Bool {
        // 有辅助功能权限时，优先直接按下 macOS 原生状态项（与点苹果菜单栏一致）
        let axPid = (info["pid"] as? Int) ?? (info["axPid"] as? Int)
        if isTrusted(), let pid = axPid, let index = info["axIndex"] as? Int {
            let children = axChildren(pid: pid_t(pid))
            if index >= 0, index < children.count,
               AXUIElementPerformAction(children[index], kAXPressAction as CFString) == .success {
                return true
            }
        }
        let kind = info["kind"] as? String ?? ""
        if kind == "app" {
            let bid = info["bundleId"] as? String ?? ""
            if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bid }) {
                return app.activate(options: [])
            }
            if !bid.isEmpty {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                task.arguments = ["-b", bid]
                task.standardOutput = Pipe(); task.standardError = Pipe()
                try? task.run()
                return true
            }
        }
        let link = info["settings"] as? String ?? ""
        if !link.isEmpty, let url = URL(string: link) { return NSWorkspace.shared.open(url) }
        return false
    }
}
