import Foundation
import Cocoa
import EventKit
import ServiceManagement
import SQLite3

// 果实桌面 · 系统真实消息中枢
// ---------------------------------------------------------------------------
// 这个模块只读取 macOS 上真实存在的数据，任何一条消息都不会被编造：
//   · 信息 App  ~/Library/Messages/chat.db        → 真实短信 / iMessage（需完全磁盘访问权限）
//   · 通知中心   NotificationCenter db2/db         → 真实历史通知（需完全磁盘访问权限，自动发现路径）
//   · 日历 / 提醒事项  EventKit                   → 真实日程与未完成提醒（需日历权限）
//   · NSWorkspace / DistributedNotificationCenter → 真实应用与系统事件（无需授权，记为「活动」）
// 没有权限时只上报状态，不生成占位消息；用户授权后刷新即可看到真实内容。
// ---------------------------------------------------------------------------

struct SysMsg {
    let id: String
    let source: String
    let bundleId: String
    let appName: String
    let title: String
    let body: String
    let time: Double          // Unix epoch 毫秒
    let kind: String          // message | event | activity

    var dict: [String: Any] {
        return [
            "id": id, "source": source, "bundleId": bundleId, "appName": appName,
            "title": title, "body": body, "time": time, "kind": kind
        ]
    }
}

final class MessageHub {

    static let shared = MessageHub()

    /// 全量更新：(消息数组, 状态字典)
    var onUpdate: (([[String: Any]], [String: Any]) -> Void)?
    /// 单条新消息到达
    var onNew: (([String: Any]) -> Void)?

    private let store = EKEventStore()
    private let fm = FileManager.default
    private var all: [SysMsg] = []
    private var knownIds = Set<String>()
    private var readIds = Set<String>()
    private var sourceState: [String: [String: Any]] = [:]
    private var activities: [[String: Any]] = []
    private var timer: Timer?
    private var refreshing = false
    private let queue = DispatchQueue(label: "cn.workbuddy.fruitdesktop.messages", qos: .utility)
    private var bootTime = Date().timeIntervalSince1970

    private var supportDir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("FruitDesktop", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var readFile: URL { supportDir.appendingPathComponent("read-messages.json") }

    private init() {
        if let data = try? Data(contentsOf: readFile),
           let arr = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
            readIds = Set(arr)
        }
        resetStates()
    }

    private func resetStates() {
        sourceState = [
            "messages": ["label": "信息 App", "state": "checking", "count": 0, "needs": "FullDiskAccess"],
            "notifications": ["label": "系统通知记录", "state": "checking", "count": 0, "needs": "FullDiskAccess"],
            "calendar": ["label": "日历日程", "state": "checking", "count": 0, "needs": "Calendar"],
            "reminders": ["label": "提醒事项", "state": "checking", "count": 0, "needs": "Reminders"],
            "workspace": ["label": "应用与系统事件", "state": "ok", "count": 0, "needs": ""]
        ]
    }

    // MARK: - 生命周期

    func start() {
        refresh()
        // 8 秒轮询：微信等第三方 App 来消息后能较快挂到果实并弹气泡
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appLaunched(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appActivated(_:)),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(systemEvent(_:)),
                        name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        dnc.addObserver(self, selector: #selector(systemEvent(_:)),
                        name: NSNotification.Name("com.apple.screensaver.didstop"), object: nil)
    }

    func stop() {
        timer?.invalidate(); timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // 真实系统事件只作为「活动」，不冒充消息、不计未读
    @objc private func appLaunched(_ n: Notification) { addActivity(n, "已启动") }
    @objc private func appActivated(_ n: Notification) { addActivity(n, "已切换到前台") }
    @objc private func appTerminated(_ n: Notification) { addActivity(n, "已退出") }

    private func addActivity(_ n: Notification, _ verb: String) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let name = app.localizedName,
              app.bundleIdentifier != "cn.workbuddy.fruitdesktop" else { return }
        let entry: [String: Any] = [
            "app": name, "verb": verb,
            "bundleId": app.bundleIdentifier ?? "",
            "time": Date().timeIntervalSince1970 * 1000
        ]
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.activities.insert(entry, at: 0)
            if self.activities.count > 12 { self.activities = Array(self.activities.prefix(12)) }
            self.sourceState["workspace"]?["count"] = self.activities.count
            self.publish()
        }
    }

    @objc private func systemEvent(_ n: Notification) {
        let entry: [String: Any] = [
            "app": "系统", "verb": n.name.rawValue.contains("Unlocked") ? "屏幕已解锁" : "屏幕已唤醒",
            "bundleId": "", "time": Date().timeIntervalSince1970 * 1000
        ]
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.activities.insert(entry, at: 0)
            if self.activities.count > 12 { self.activities = Array(self.activities.prefix(12)) }
            self.publish()
        }
    }

    // MARK: - 聚合刷新

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        queue.async { [weak self] in
            guard let self = self else { return }
            var gathered: [SysMsg] = []
            var states: [String: [String: Any]] = [:]

            let (msgs, msgState) = self.readMessagesDB()
            gathered += msgs; states["messages"] = msgState

            let (notes, noteState) = self.readNotificationDB()
            gathered += notes; states["notifications"] = noteState

            let (events, eventState) = self.readCalendar()
            gathered += events; states["calendar"] = eventState

            let (rem, remState) = self.readReminders()
            gathered += rem; states["reminders"] = remState

            // 稳定排序：新的在前；同 id 去重
            gathered.sort { $0.time > $1.time }
            var seen = Set<String>()
            gathered = gathered.filter { seen.insert($0.id).inserted }
            gathered = Array(gathered.prefix(80))

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let fresh = gathered.filter { !self.knownIds.contains($0.id) }
                let wasEmpty = self.knownIds.isEmpty
                self.all = gathered
                self.knownIds = Set(gathered.map { $0.id })
                for key in states.keys { self.sourceState[key] = states[key] }
                self.sourceState["workspace"] = [
                    "label": "应用与系统事件", "state": "ok",
                    "count": self.activities.count, "needs": ""
                ]
                self.refreshing = false
                self.publish()
                // 首次加载不弹通知（避免把历史消息当成新消息轰炸）
                if !wasEmpty {
                    for m in fresh where m.kind != "activity" && !self.readIds.contains(m.id) {
                        self.onNew?(m.dict)
                    }
                }
            }
        }
    }

    private func publish() {
        let list = all.map { $0.dict }
        onUpdate?(list, status())
    }

    /// 网页加载完成后主动补发一次当前全量状态
    func flush() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.flush() }
            return
        }
        publish()
    }

    func markRead(_ ids: [String]) {
        for id in ids { readIds.insert(id) }
        if let data = try? JSONSerialization.data(withJSONObject: Array(readIds), options: []) {
            try? data.write(to: readFile)
        }
        publish()
    }

    func markAllRead() {
        markRead(all.map { $0.id })
    }

    /// 有真实消息的应用优先挂到树上
    func boostBundleIds() -> [String] {
        var out: [String] = []
        for m in all where !m.bundleId.isEmpty && m.kind != "activity" {
            if !out.contains(m.bundleId) { out.append(m.bundleId) }
        }
        return out
    }

    func status() -> [String: Any] {
        let unread = all.filter { $0.kind != "activity" && !readIds.contains($0.id) }.count
        return [
            "sources": sourceState,
            "activities": Array(activities.prefix(8)),
            "total": all.count,
            "unread": unread,
            "readIds": Array(readIds),
            "fda": fullDiskAccess() ? "granted" : "missing",
            "loginItem": MessageHub.loginItemStatus(),
            "updated": Date().timeIntervalSince1970 * 1000
        ]
    }

    // MARK: - 信息 App（真实短信 / iMessage）

    private func fullDiskAccess() -> Bool {
        let p = NSHomeDirectory() + "/Library/Messages/chat.db"
        return canOpen(p)
    }

    private func canOpen(_ path: String) -> Bool {
        guard fm.fileExists(atPath: path) else { return false }
        do {
            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            try h.close()
            return true
        } catch { return false }
    }

    private func readMessagesDB() -> ([SysMsg], [String: Any]) {
        let path = NSHomeDirectory() + "/Library/Messages/chat.db"
        var base: [String: Any] = ["label": "信息 App", "needs": "FullDiskAccess"]
        guard fm.fileExists(atPath: path) else {
            base["state"] = "absent"; base["count"] = 0
            return ([], base)
        }
        guard canOpen(path) else {
            base["state"] = "needs-access"; base["count"] = 0
            return ([], base)
        }
        guard let copy = snapshotDB(path) else {
            base["state"] = "unreadable"; base["count"] = 0
            return ([], base)
        }
        defer { try? fm.removeItem(at: copy.deletingLastPathComponent()) }

        let sql = """
        SELECT m.ROWID, m.text, m.attributedBody, m.date, m.is_from_me, h.id
        FROM message m LEFT JOIN handle h ON m.handle_id = h.ROWID
        ORDER BY m.date DESC LIMIT 40
        """
        var out: [SysMsg] = []
        query(copy.path, sql) { stmt in
            let rowid = sqlite3_column_int64(stmt, 0)
            var body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if body.isEmpty, let blob = sqlite3_column_blob(stmt, 2) {
                let n = Int(sqlite3_column_bytes(stmt, 2))
                let data = Data(bytes: blob, count: max(0, n))
                body = printableText(in: data)
            }
            let raw = sqlite3_column_double(stmt, 3)
            let fromMe = sqlite3_column_int(stmt, 4) == 1
            let handle = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "未知联系人"
            let unix = appleDate(raw)
            if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            out.append(SysMsg(
                id: "sms-\(rowid)", source: "messages",
                bundleId: "com.apple.MobileSMS", appName: "信息",
                title: fromMe ? "我" : handle,
                body: String(body.prefix(220)), time: unix * 1000, kind: "message"
            ))
        }
        base["state"] = out.isEmpty ? "empty" : "ok"
        base["count"] = out.count
        return (out, base)
    }

    /// Apple 时间：2001-01-01 起的秒；近版库可能存纳秒
    private func appleDate(_ raw: Double) -> Double {
        var sec = raw
        if sec > 1e12 { sec /= 1e9 }
        if sec < 1e8 { return Date().timeIntervalSince1970 }
        return sec + 978307200
    }

    // MARK: - 通知中心历史记录

    private func notificationDBCandidates() -> [String] {
        var out: [String] = []
        let darwin = (getconfDarwinUserDir() ?? "") + "com.apple.notificationcenter/db2/db"
        out.append(darwin)
        out.append(NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db")
        out.append(NSHomeDirectory() + "/Library/Application Support/NotificationCenter/db2/db")
        // 自动发现：Group Containers 下任何带 notification / usernoted 的 db 文件
        let gc = NSHomeDirectory() + "/Library/Group Containers"
        if let e = fm.enumerator(atPath: gc) {
            for case let rel as String in e {
                if e.level > 4 { e.skipDescendants(); continue }
                let low = rel.lowercased()
                if (low.contains("notif") || low.contains("usernoted")),
                   (rel.hasSuffix("/db") || rel.hasSuffix(".db") || rel.hasSuffix("/db2")) {
                    out.append(gc + "/" + rel)
                }
            }
        }
        return out.filter { fm.fileExists(atPath: $0) }
    }

    private func getconfDarwinUserDir() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/getconf")
        task.arguments = ["DARWIN_USER_DIR"]
        let pipe = Pipe(); task.standardOutput = pipe
        do { try task.run(); task.waitUntilExit() } catch { return nil }
        let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    private func readNotificationDB() -> ([SysMsg], [String: Any]) {
        var base: [String: Any] = ["label": "系统通知记录", "needs": "FullDiskAccess", "count": 0]
        let candidates = notificationDBCandidates()
        if candidates.isEmpty {
            base["state"] = "absent"
            base["hint"] = "此版本 macOS 未以可读数据库暴露历史通知"
            return ([], base)
        }
        var out: [SysMsg] = []
        var accessible = false
        for path in candidates {
            guard canOpen(path) else { continue }
            accessible = true
            guard let copy = snapshotDB(path) else { continue }
            defer { try? fm.removeItem(at: copy.deletingLastPathComponent()) }

            // 自适应 schema：不同 macOS 版本的 db2 表 / 列名有差异
            let tables = tableNames(copy.path)
            guard let recTable = tables.first(where: { $0 == "record" })
                    ?? tables.first(where: { $0.contains("record") || $0.contains("notif") }) else { continue }
            let cols = columnNames(copy.path, table: recTable).map { $0.lowercased() }
            guard let dataCol = cols.first(where: { ["data", "req", "payload", "request", "content", "record"].contains($0) })
            else { continue }
            let appCol = cols.contains("app_id") ? "app_id" : nil
            let dateCol = cols.first(where: { $0.contains("date") || $0.contains("time") })

            // app 表的 id 在不同 macOS 版本里可能是整数，也可能直接是 bundle id 字符串
            var appMapInt: [Int64: String] = [:]
            var appMapText: [String: String] = [:]
            if tables.contains("app") {
                let ac = columnNames(copy.path, table: "app").map { $0.lowercased() }
                if let idf = ac.first(where: { ["identifier", "bundle_id", "bundleid", "app_name"].contains($0) }) {
                    let idc = ac.contains("app_id") ? "app_id" : "rowid"
                    query(copy.path, "SELECT \(idc), \(idf) FROM app LIMIT 500") { stmt in
                        let kInt = sqlite3_column_int64(stmt, 0)
                        let kText = sqlite3_column_type(stmt, 0) == SQLITE_TEXT
                            ? (sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "") : ""
                        let v = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                        if !v.isEmpty {
                            appMapInt[kInt] = v
                            if !kText.isEmpty { appMapText[kText.lowercased()] = v }
                        }
                    }
                }
            }

            let selectApp = appCol.map { ", \($0)" } ?? ", ''"
            let selectDate = dateCol.map { ", \($0)" } ?? ", 0"
            let sql = "SELECT rowid\(selectApp), \(dataCol)\(selectDate) FROM \(recTable) ORDER BY rowid DESC LIMIT 60"
            query(copy.path, sql) { stmt in
                let recId = sqlite3_column_int64(stmt, 0)
                let appKey = sqlite3_column_int64(stmt, 1)
                // app_id 本身是 TEXT（直接存 bundle id）时按字符串取值，否则查 app 表映射
                let rawApp = sqlite3_column_type(stmt, 1) == SQLITE_TEXT
                    ? (sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "") : ""
                let bid = appMapText[rawApp.lowercased()] ?? appMapInt[appKey] ?? rawApp
                guard let blob = sqlite3_column_blob(stmt, 2) else { return }
                let n = Int(sqlite3_column_bytes(stmt, 2))
                let data = Data(bytes: blob, count: max(0, n))
                let fields = plistStrings(data)
                let title = fields["titl"] ?? fields["title"] ?? fields["subt"]
                    ?? fields["appname"] ?? "系统通知"
                let body = fields["body"] ?? fields["text"] ?? fields["message"] ?? ""
                if body.isEmpty { return }
                let rawTime = sqlite3_column_double(stmt, 3)
                let time: Double = rawTime > 1e12 ? rawTime
                    : rawTime > 1e9 ? rawTime * 1000
                    : rawTime > 1e8 ? appleDate(rawTime) * 1000
                    : Date().timeIntervalSince1970 * 1000
                // 通知 payload 里的应用名比 bundle id 末段更适合做归属（如「微信」）
                let plistName = fields["appname"] ?? fields["app"] ?? fields["bundleid"] ?? ""
                let displayName = plistName.isEmpty
                    ? (bid.isEmpty ? "通知中心" : (bid as NSString).lastPathComponent)
                    : plistName
                out.append(SysMsg(
                    id: "note-\(recId)", source: "notifications",
                    bundleId: bid,
                    appName: displayName,
                    title: String(title.prefix(80)), body: String(body.prefix(220)),
                    time: time, kind: "message"
                ))
            }
            if !out.isEmpty { break }
        }
        base["state"] = out.isEmpty ? (accessible ? "empty" : "needs-access") : "ok"
        base["count"] = out.count
        return (out, base)
    }

    private func tableNames(_ path: String) -> [String] {
        var out: [String] = []
        query(path, "SELECT name FROM sqlite_master WHERE type='table'") { stmt in
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c).lowercased()) }
        }
        return out
    }

    private func columnNames(_ path: String, table: String) -> [String] {
        var out: [String] = []
        query(path, "PRAGMA table_info(\(table))") { stmt in
            if let c = sqlite3_column_text(stmt, 1) { out.append(String(cString: c)) }
        }
        return out
    }

    // MARK: - 日历 / 提醒事项（EventKit）

    private func calendarAuthorized() -> Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        if s == .authorized { return true }
        if #available(macOS 14.0, *), s == .fullAccess { return true }
        return false
    }

    private func remindersAuthorized() -> Bool {
        let s = EKEventStore.authorizationStatus(for: .reminder)
        if s == .authorized { return true }
        if #available(macOS 14.0, *), s == .fullAccess { return true }
        return false
    }

    func requestAccess(completion: @escaping (Bool) -> Void) {
        let group = DispatchGroup()
        var okEvents = false, okReminders = false
        group.enter(); group.enter()
        if #available(macOS 14.0, *) {
            store.requestFullAccessToEvents { granted, _ in okEvents = granted; group.leave() }
            store.requestFullAccessToReminders { granted, _ in okReminders = granted; group.leave() }
        } else {
            store.requestAccess(to: .event) { granted, _ in okEvents = granted; group.leave() }
            store.requestAccess(to: .reminder) { granted, _ in okReminders = granted; group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.refresh()
            completion(okEvents || okReminders)
        }
    }

    private func readCalendar() -> ([SysMsg], [String: Any]) {
        var base: [String: Any] = ["label": "日历日程", "needs": "Calendar", "count": 0]
        guard calendarAuthorized() else {
            base["state"] = "needs-access"; return ([], base)
        }
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 7, to: start) else {
            base["state"] = "empty"; return ([], base)
        }
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: pred)
        let out: [SysMsg] = events.prefix(15).map { e in
            let df = DateFormatter()
            df.dateFormat = "M月d日 HH:mm"
            return SysMsg(
                id: "cal-\(e.eventIdentifier ?? UUID().uuidString)", source: "calendar",
                bundleId: "com.apple.iCal", appName: "日历",
                title: e.title ?? "日程",
                body: "\(df.string(from: e.startDate))\(e.location.map { " · \($0)" } ?? "")",
                time: e.startDate.timeIntervalSince1970 * 1000, kind: "event"
            )
        }
        base["state"] = out.isEmpty ? "empty" : "ok"
        base["count"] = out.count
        return (out, base)
    }

    private func readReminders() -> ([SysMsg], [String: Any]) {
        var base: [String: Any] = ["label": "提醒事项", "needs": "Reminders", "count": 0]
        guard remindersAuthorized() else {
            base["state"] = "needs-access"; return ([], base)
        }
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let sem = DispatchSemaphore(value: 0)
        var items: [EKReminder] = []
        store.fetchReminders(matching: pred) { found in
            items = found ?? []
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3)
        let out: [SysMsg] = items.prefix(15).map { r in
            var when = "未设时间"
            if let d = r.dueDateComponents?.date {
                let df = DateFormatter(); df.dateFormat = "M月d日 HH:mm"
                when = df.string(from: d)
            }
            return SysMsg(
                id: "rem-\(r.calendarItemIdentifier)", source: "reminders",
                bundleId: "com.apple.reminders", appName: "提醒事项",
                title: r.title ?? "提醒", body: when,
                time: (r.creationDate ?? Date()).timeIntervalSince1970 * 1000, kind: "event"
            )
        }
        base["state"] = out.isEmpty ? "empty" : "ok"
        base["count"] = out.count
        return (out, base)
    }

    // MARK: - SQLite / plist 辅助

    /// 复制 db + wal + shm 到临时目录，避免锁住系统数据库
    private func snapshotDB(_ path: String) -> URL? {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fd-msg-" + UUID().uuidString, isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        let dst = dir.appendingPathComponent("db")
        do {
            try fm.copyItem(at: URL(fileURLWithPath: path), to: dst)
            for suffix in ["-wal", "-shm"] {
                let src = URL(fileURLWithPath: path + suffix)
                if fm.fileExists(atPath: src.path) {
                    try? fm.copyItem(at: src, to: dir.appendingPathComponent("db" + suffix))
                }
            }
            return dst
        } catch { try? fm.removeItem(at: dir); return nil }
    }

    private func query(_ path: String, _ sql: String, row: (OpaquePointer) -> Void) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle = db else {
            sqlite3_close(db); return
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            sqlite3_finalize(stmt); return
        }
        defer { sqlite3_finalize(s) }
        var guardCount = 0
        while sqlite3_step(s) == SQLITE_ROW, guardCount < 200 {
            guardCount += 1
            row(s)
        }
    }

    /// 从二进制 plist / NSKeyedArchiver blob 中取出 title / body 等字段
    private func plistStrings(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        var values: [String] = []
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            collectStrings(plist, into: &out, values: &values)
        }
        // NSKeyedArchiver 格式没有键名，正文散落在 $objects 里：按可读性挑最长两段
        let known = ["body", "text", "message", "content"]
        if !known.contains(where: { out[$0] != nil }) {
            let useful = values.filter { usefulText($0) }.sorted { $0.count > $1.count }
            if let body = useful.first {
                out["body"] = String(body.prefix(220))
                if out["titl"] == nil && out["title"] == nil,
                   let title = useful.dropFirst().first, title.count <= body.count {
                    out["titl"] = String(title.prefix(80))
                }
            }
        }
        if out.isEmpty {
            let text = printableText(in: data)
            if !text.isEmpty { out["body"] = text }
        }
        return out
    }

    private func usefulText(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count < 2 || s.count > 400 { return false }
        if s.hasPrefix("NS") || s.hasPrefix("$") || s.hasPrefix("com.") || s.hasPrefix("/") { return false }
        if s.range(of: "^[0-9A-Fa-f\\-]{16,}$", options: .regularExpression) != nil { return false }
        if s.range(of: "^[0-9.]+$", options: .regularExpression) != nil { return false }
        return true
    }

    private func collectStrings(_ value: Any?, into out: inout [String: String],
                                values: inout [String], depth: Int = 0) {
        guard depth < 8 else { return }
        if let d = value as? [String: Any] {
            for (k, v) in d {
                if let s = v as? String, !s.isEmpty {
                    out[k.lowercased()] = s
                    values.append(s)
                } else { collectStrings(v, into: &out, values: &values, depth: depth + 1) }
            }
        } else if let a = value as? [Any] {
            for v in a {
                if let s = v as? String, !s.isEmpty { values.append(s) }
                else { collectStrings(v, into: &out, values: &values, depth: depth + 1) }
            }
        } else if let s = value as? String, !s.isEmpty {
            values.append(s)
        }
    }

    /// 提取 blob 中最长的可读 UTF-8 文本片段（用于 attributedBody / 二进制 plist）
    private func printableText(in data: Data) -> String {
        let bytes = [UInt8](data)
        var best = ""
        var cur = [UInt8]()
        let flush = {
            if cur.count >= 6, let s = String(bytes: cur, encoding: .utf8) {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                let bad = ["NSString", "NSAttributed", "NSObject", "NSData", "NSAttributes",
                           "NSColor", "NSFont", "NSParagraph", "streamtyped", "$null", "NSValue"]
                if trimmed.count > best.count, !bad.contains(where: { trimmed.contains($0) }) { best = trimmed }
            }
            cur.removeAll()
        }
        for b in bytes {
            if b == 0x20 || (b >= 0x21 && b <= 0x7e) || b >= 0x80 {
                cur.append(b)
                if cur.count > 600 { flush() }
            } else { flush() }
        }
        flush()
        return String(best.prefix(220))
    }

    // MARK: - 系统设置 / 登录项 / 桌面层级

    static func openPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security"
        ]
        for s in urls {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }

    static func openCalendarSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(u)
        }
    }

    static func loginItemStatus() -> String {
        guard #available(macOS 13.0, *) else { return "unsupported" }
        switch SMAppService.mainApp.status {
        case .enabled: return "enabled"
        case .requiresApproval: return "requires-approval"
        case .notFound: return "not-found"
        case .notRegistered: return "disabled"
        @unknown default: return "unknown"
        }
    }

    @discardableResult
    static func setLoginItem(_ on: Bool) -> String {
        guard #available(macOS 13.0, *) else { return "unsupported" }
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            return "error: \(error.localizedDescription)"
        }
        return loginItemStatus()
    }

    /// 命令行探测：打印各消息源状态（供构建脚本 / 调试使用）
    func cliProbe() -> [String: Any] {
        var out: [String: Any] = [:]
        let (m, ms) = readMessagesDB(); out["messages"] = ["rows": m.count, "state": ms["state"] ?? ""]
        let (n, ns) = readNotificationDB(); out["notifications"] = ["rows": n.count, "state": ns["state"] ?? ""]
        let (c, cs) = readCalendar(); out["calendar"] = ["rows": c.count, "state": cs["state"] ?? ""]
        let (r, rs) = readReminders(); out["reminders"] = ["rows": r.count, "state": rs["state"] ?? ""]
        out["fda"] = fullDiskAccess() ? "granted" : "missing"
        out["notificationCandidates"] = notificationDBCandidates()
        out["loginItem"] = MessageHub.loginItemStatus()
        out["sample"] = (m + n + c + r).prefix(3).map { $0.dict }
        return out
    }
}
