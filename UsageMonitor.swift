import Cocoa
import SQLite3

enum CodexWindow: CaseIterable {
    case weekly, fiveHours

    var badge: String { self == .weekly ? "週間" : "5時間" }
    var accentColor: NSColor {
        switch self {
        case .weekly:
            return .systemBlue
        case .fiveHours:
            return NSColor(name: NSColor.Name("FiveHourNavy"), dynamicProvider: { appearance in
                if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                    return NSColor(srgbRed: 0.56, green: 0.67, blue: 0.90, alpha: 1)
                }
                return NSColor(srgbRed: 0.12, green: 0.23, blue: 0.43, alpha: 1)
            })
        }
    }
    var titleSuffix: String { self == .weekly ? " · 週間" : " · 5時間" }

    func matches(_ quota: Quota) -> Bool {
        quota.id.hasPrefix("codex/") && quota.title.hasSuffix(titleSuffix)
    }
}

struct Quota: Equatable {
    let id: String
    let title: String
    let remaining: Double
    let reset: Date?
}
struct Snapshot {
    let quotas: [Quota]
    let allowed: Bool?
    static func parse(_ result: [String: Any]) -> Snapshot {
        var buckets = result["rateLimitsByLimitId"] as? [String: [String: Any]] ?? [:]
        if buckets.isEmpty, let legacy = result["rateLimits"] as? [String: Any] { buckets["codex"] = legacy }
        var rows: [Quota] = []
        for key in buckets.keys.sorted() {
            let bucket = buckets[key]!
            let name = bucket["limitName"] as? String ?? key
            for field in ["primary", "secondary", "individualLimit"] {
                guard let w = bucket[field] as? [String: Any] else { continue }
                let value: Double
                if let used = (w["usedPercent"] as? NSNumber)?.doubleValue { value = 100 - used }
                else if let remaining = (w["remainingPercent"] as? NSNumber)?.doubleValue { value = remaining }
                else { continue }
                guard value.isFinite else { continue }
                let mins = w["windowDurationMins"] as? Int
                let duration: String
                if let m = mins, m == 10080 { duration = "週間" }
                else if let m = mins, m % 60 == 0 { duration = "\(m / 60)時間" }
                else if let m = mins { duration = "\(m)分" }
                else { duration = field == "individualLimit" ? "個人上限" : (field == "primary" ? "第1枠" : "第2枠") }
                rows.append(Quota(id: key + "/" + field, title: name + " · " + duration,
                                  remaining: min(100, max(0, value)), reset: ((w["resetsAt"] as? NSNumber)?.doubleValue).map(Date.init(timeIntervalSince1970:))))
            }
        }
        return Snapshot(quotas: rows, allowed: result["ordinaryUsageAllowed"] as? Bool)
    }
}

struct MonitorError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class CodexReader {
    static func executable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let args = CommandLine.arguments
        let override = args.firstIndex(of: "--cli-path").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let custom = override ?? UserDefaults.standard.string(forKey: "codexPath") ?? ""
        let paths = [custom, home + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                     "/Applications/ChatGPT.app/Contents/Resources/codex", "/Applications/Codex.app/Contents/Resources/codex"]
        return paths.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func read() throws -> Snapshot {
        guard let path = executable() else { throw MonitorError(message: "Codex CLIが見つかりません。「CLIを選択…」でcodexを指定してください。") }
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["app-server", "--listen", "stdio://"]
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        try p.run()
        let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
        defer {
            timeout.cancel()
            try? input.fileHandleForWriting.close()
            if p.isRunning { p.terminate() }
            try? output.fileHandleForReading.close()
        }
        func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object); data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "openai_usage_monitor", "version": "1.7.1"]]])
        var buffer = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            guard buffer.count < 4_000_000 else { throw MonitorError(message: "CLI応答が大きすぎます。") }
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: newline); buffer.removeSubrange(...newline)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = obj["id"] as? Int else { continue }
                if let error = obj["error"] as? [String: Any] {
                    let code = error["code"] as? Int ?? 0
                    throw MonitorError(message: "CLIエラー (\(code))。ターミナルで codex login を確認してください。")
                }
                if id == 1 {
                    try send(["method": "initialized"])
                    try send(["id": 2, "method": "account/rateLimits/read"])
                } else if id == 2, let result = obj["result"] as? [String: Any] {
                    let snapshot = Snapshot.parse(result)
                    guard !snapshot.quotas.isEmpty else { throw MonitorError(message: "利用枠の数値が返されませんでした。ChatGPTアカウントでのCodexログインを確認してください。") }
                    return snapshot
                }
            }
        }
        throw MonitorError(message: "利用量を取得できませんでした（CLI終了または25秒のタイムアウト）。codex login とネットワークを確認してください。")
    }
}

final class QuotaSurface: NSView {
    var selected = false
    var accentColor: NSColor = .systemTeal
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSColor.controlBackgroundColor.withAlphaComponent(0.88).setFill(); path.fill()
        (selected ? accentColor.withAlphaComponent(0.4) : NSColor.separatorColor.withAlphaComponent(0.35)).setStroke()
        path.lineWidth = 1; path.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class QuotaBar: NSView {
    var remaining: Double = 0
    var seriesColor: NSColor?
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 6) }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
        NSColor.labelColor.withAlphaComponent(0.07).setFill(); track.fill()
        guard remaining > 0 else { return }
        let fill = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * CGFloat(remaining / 100), height: bounds.height), xRadius: 3, yRadius: 3)
        let color: NSColor = seriesColor ?? (remaining <= 10 ? .systemRed : remaining <= 25 ? .systemOrange : .systemTeal)
        NSGradient(starting: color, ending: color.withAlphaComponent(0.65))?.draw(in: fill, angle: 0)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

struct HistoryPoint {
    let time: Date
    let remaining: Double
    let interval: Double
}
struct HistoryResult {
    let quotas: [(id: String, title: String)]
    let points: [HistoryPoint]
    let selected: String?
}
final class HistoryStore {
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenAI Usage Monitor/history.sqlite3")
    }
    let url: URL
    init(url: URL = HistoryStore.defaultURL) { self.url = url }
    private func connect() throws -> OpaquePointer {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        guard sqlite3_open(url.path, &pointer) == SQLITE_OK, let db = pointer else {
            if let p = pointer { sqlite3_close(p) }; throw MonitorError(message: "履歴ファイルを開けませんでした。")
        }
        do {
            sqlite3_busy_timeout(db, 3000)
            try execute(db, "CREATE TABLE IF NOT EXISTS samples (time REAL NOT NULL, quota TEXT NOT NULL, title TEXT NOT NULL, value REAL NOT NULL CHECK(value BETWEEN 0 AND 100), interval REAL NOT NULL, PRIMARY KEY(quota,time)) WITHOUT ROWID")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return db
        } catch { sqlite3_close(db); throw error }
    }
    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw MonitorError(message: "履歴の読み書きに失敗しました（\(sqlite3_errcode(db))）。") }
    }
    private func statement(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var p: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &p, nil) == SQLITE_OK, let stmt = p else { throw MonitorError(message: "履歴クエリの準備に失敗しました。") }
        return stmt
    }
    private func bind(_ value: String, to stmt: OpaquePointer, at index: Int32) {
        _ = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }
    func record(_ snapshot: Snapshot, at date: Date, interval: Double) throws {
        guard !snapshot.quotas.isEmpty else { return }
        let db = try connect(); defer { sqlite3_close(db) }
        try execute(db, "BEGIN IMMEDIATE")
        do {
            let stmt = try statement(db, "INSERT INTO samples VALUES (?, ?, ?, ?, ?) ON CONFLICT(quota,time) DO NOTHING")
            defer { sqlite3_finalize(stmt) }
            for quota in snapshot.quotas {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
                bind(quota.id, to: stmt, at: 2); bind(quota.title, to: stmt, at: 3)
                sqlite3_bind_double(stmt, 4, quota.remaining); sqlite3_bind_double(stmt, 5, interval)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError(message: "履歴の保存に失敗しました。") }
            }
            try execute(db, "COMMIT")
        } catch { try? execute(db, "ROLLBACK"); throw error }
    }
    func readCodexWindows(since: Date) throws -> [CodexWindow: [HistoryPoint]] {
        let db = try connect()
        defer { sqlite3_close(db) }
        // The saved title identifies the duration even when primary and secondary switch.
        let stmt = try statement(db, """
            SELECT time, value, interval, title FROM samples
            WHERE quota IN ('codex/primary', 'codex/secondary') AND time >= ?
            ORDER BY time, quota
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970)
        var series: [CodexWindow: [HistoryPoint]] = [:]
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            let title = String(cString: sqlite3_column_text(stmt, 3))
            if let window = CodexWindow.allCases.first(where: { title.hasSuffix($0.titleSuffix) }) {
                let time = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
                if series[window]?.last?.time != time {
                    series[window, default: []].append(HistoryPoint(time: time, remaining: sqlite3_column_double(stmt, 1),
                                                                  interval: sqlite3_column_double(stmt, 2)))
                }
            }
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw MonitorError(message: "履歴の読み込みに失敗しました。") }
        return series
    }

    func read(selected: String?, since: Date) throws -> HistoryResult {
        let db = try connect(); defer { sqlite3_close(db) }
        let names = try statement(db, "SELECT quota,title,MAX(time) FROM samples GROUP BY quota ORDER BY quota")
        defer { sqlite3_finalize(names) }
        var quotas: [(id: String, title: String)] = []
        var rc = sqlite3_step(names)
        while rc == SQLITE_ROW {
            quotas.append((String(cString: sqlite3_column_text(names, 0)), String(cString: sqlite3_column_text(names, 1))))
            rc = sqlite3_step(names)
        }
        guard rc == SQLITE_DONE else { throw MonitorError(message: "履歴の読み込みに失敗しました。") }
        let id = quotas.first(where: { $0.id == selected })?.id ?? quotas.first?.id
        guard let chosen = id else { return HistoryResult(quotas: quotas, points: [], selected: nil) }
        let stmt = try statement(db, "SELECT time,value,interval FROM samples WHERE quota=? AND time>=? ORDER BY time")
        defer { sqlite3_finalize(stmt) }
        bind(chosen, to: stmt, at: 1); sqlite3_bind_double(stmt, 2, since.timeIntervalSince1970)
        var points: [HistoryPoint] = []
        rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            points.append(HistoryPoint(time: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)), remaining: sqlite3_column_double(stmt, 1), interval: sqlite3_column_double(stmt, 2)))
            rc = sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else { throw MonitorError(message: "履歴の読み込みに失敗しました。") }
        return HistoryResult(quotas: quotas, points: points, selected: chosen)
    }
}

final class HistoryChart: NSView {
    var binCount = 96
    var showFiveHourMarker = false
    var seriesColor: NSColor = .systemTeal
    var points: [HistoryPoint] = []
    var start = Date()
    var end = Date()
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 220) }
    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(x: 34, y: 30, width: max(1, bounds.width - 48), height: max(1, bounds.height - 44))
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
        for percent in stride(from: 0, through: 100, by: 25) {
            let y = plot.minY + plot.height * CGFloat(percent) / 100
            let grid = NSBezierPath(); grid.move(to: NSPoint(x: plot.minX, y: y)); grid.line(to: NSPoint(x: plot.maxX, y: y))
            NSColor.separatorColor.withAlphaComponent(0.35).setStroke(); grid.lineWidth = 0.5; grid.stroke()
            ("\(percent)" as NSString).draw(at: NSPoint(x: 5, y: y - 5), withAttributes: attributes)
        }
        let duration = max(1, end.timeIntervalSince(start))
        let formatter = DateFormatter(); formatter.dateFormat = duration <= 86400 ? "HH:mm" : "M/d"
        for part in 0...3 {
            let fraction = Double(part) / 3
            let date = start.addingTimeInterval(duration * fraction)
            let text = formatter.string(from: date) as NSString
            let size = text.size(withAttributes: attributes)
            let x = min(bounds.width - size.width, max(0, plot.minX + plot.width * fraction - size.width / 2))
            text.draw(at: NSPoint(x: x, y: 8), withAttributes: attributes)
        }
        defer {
            if showFiveHourMarker {
                let markerDate = end.addingTimeInterval(-5 * 3600)
                if markerDate >= start && markerDate <= end {
                    let fraction = markerDate.timeIntervalSince(start) / duration
                    let x = plot.minX + plot.width * fraction
                    let marker = NSBezierPath()
                    marker.move(to: NSPoint(x: x, y: plot.minY))
                    marker.line(to: NSPoint(x: x, y: plot.maxY))
                    marker.lineWidth = 1
                    marker.setLineDash([3, 3], count: 2, phase: 0)
                    NSColor.secondaryLabelColor.withAlphaComponent(0.85).setStroke()
                    marker.stroke()
                    let caption = "5時間前" as NSString
                    let textWidth = caption.size(withAttributes: attributes).width
                    caption.draw(at: NSPoint(x: min(plot.maxX - textWidth, x + 4), y: plot.maxY + 2), withAttributes: attributes)
                }
            }
        }
        guard !points.isEmpty else {
            let text = "この期間の記録はありません" as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: plot.midX - size.width / 2, y: plot.midY), withAttributes: attributes)
            return
        }
        let count = binCount
        let step = plot.width / CGFloat(count)
        var bins = [HistoryPoint?](repeating: nil, count: count)
        for point in points where point.time >= start && point.time <= end {
            let fraction = point.time.timeIntervalSince(start) / duration
            let index = min(count - 1, Int(fraction * Double(count)))
            bins[index] = point
        }
        guard let first = bins.firstIndex(where: { $0 != nil }),
              let last = bins.lastIndex(where: { $0 != nil }) else { return }

        var heights = [Double](repeating: 0, count: count)
        var previousIndex = first
        for index in first...last {
            guard let point = bins[index] else { continue }
            heights[index] = point.remaining
            if index - previousIndex > 1 {
                for gap in (previousIndex + 1)..<index {
                    let fraction = Double(gap - previousIndex) / Double(index - previousIndex)
                    heights[gap] = heights[previousIndex] + fraction * (point.remaining - heights[previousIndex])
                }
            }
            previousIndex = index
        }

        let outline = NSBezierPath()
        let observed = NSBezierPath()
        let estimated = NSBezierPath()
        func x(_ index: Int) -> CGFloat { plot.minX + CGFloat(index) * step }
        func y(_ index: Int) -> CGFloat { plot.minY + plot.height * heights[index] / 100 }
        outline.move(to: NSPoint(x: x(first), y: y(first)))
        for index in first...last {
            let left = NSPoint(x: x(index), y: y(index))
            let right = NSPoint(x: x(index + 1), y: y(index))
            outline.line(to: left)
            outline.line(to: right)
            let line = bins[index] == nil ? estimated : observed
            line.move(to: index == first ? left : NSPoint(x: left.x, y: y(index - 1)))
            line.line(to: left)
            line.line(to: right)
        }
        outline.line(to: NSPoint(x: x(last + 1), y: plot.minY))
        outline.line(to: NSPoint(x: x(first), y: plot.minY))
        outline.close()
        seriesColor.withAlphaComponent(0.21).setFill()
        outline.fill()
        observed.lineWidth = 1.35
        estimated.lineWidth = 1.35
        seriesColor.withAlphaComponent(0.74).setStroke()
        estimated.stroke()
        seriesColor.withAlphaComponent(0.9).setStroke()
        observed.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var status: NSStatusItem!
    var window: NSWindow!
    var timer: Timer?
    var countdownTimer: Timer?
    var countdowns: [(field: NSTextField, date: Date)] = []
    var snapshot: Snapshot?
    var error: String?
    var updated: Date?
    var loading = false
    let history = HistoryStore()
    let historyQueue = DispatchQueue(label: "local.kashima.usage-history", qos: .utility)
    var historySeries: [CodexWindow: [HistoryPoint]] = [:]
    var historyError: String?
    var historySaveError: String?
    var historyRequest = UUID()
    var historyLoading = false
    var activeTab = 0
    var historyDays = 7
    let historyBinCounts = [288, 96, 48]
    var historyResolution: Int {
        let index = UserDefaults.standard.object(forKey: "historyResolution") as? Int ?? 1
        return historyBinCounts.indices.contains(index) ? index : 1
    }
    @objc func changeHistoryResolution(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard historyBinCounts.indices.contains(index) else { return }
        UserDefaults.standard.set(index, forKey: "historyResolution")
        refreshUI()
    }
    @objc func switchTab(_ sender: NSSwitch) {
        activeTab = sender.state == .on ? 1 : 0
        refreshUI()
        if activeTab == 1 { loadHistory() }
    }
    @objc func changeHistoryRange(_ sender: NSSegmentedControl) {
        historyDays = [1, 7, 30][sender.selectedSegment]
        loadHistory()
    }
    func loadHistory() {
        let request = UUID(); historyRequest = request
        let since = Date().addingTimeInterval(-Double(historyDays) * 86400)
        historyLoading = true
        historyQueue.async {
            let result = Result { try self.history.readCodexWindows(since: since) }
            DispatchQueue.main.async {
                guard self.historyRequest == request else { return }
                self.historyLoading = false
                switch result {
                case .success(let data): self.historySeries = data; self.historyError = nil
                case .failure(let e): self.historyError = e.localizedDescription
                }
                self.refreshUI()
            }
        }
    }
    func recordHistory(_ snapshot: Snapshot, at date: Date) {
        let interval = Double(refreshSeconds)
        historyQueue.async {
            let result = Result { try self.history.record(snapshot, at: date, interval: interval) }
            DispatchQueue.main.async {
                switch result {
                case .success: self.historySaveError = nil
                case .failure(let e): self.historySaveError = e.localizedDescription
                }
                if self.activeTab == 1 { self.loadHistory() }
                else { self.refreshUI() }
            }
        }
    }
    let refreshOptions = [15, 30, 60, 120, 300, 600, 1800]
    var refreshSeconds: Int {
        let stored = UserDefaults.standard.integer(forKey: "refreshSeconds")
        return refreshOptions.contains(stored) ? stored : 60
    }
    func scheduleRefresh() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(refreshSeconds), repeats: true) { [weak self] _ in self?.refresh() }
    }
    @objc func changeRefreshInterval(_ sender: NSPopUpButton) {
        guard let seconds = sender.selectedItem?.tag, refreshOptions.contains(seconds) else { return }
        UserDefaults.standard.set(seconds, forKey: "refreshSeconds")
        scheduleRefresh()
    }
    func menuImage(badge: String, text: String) -> NSImage {
        let logo = NSImage(systemSymbolName: "chart.pie", accessibilityDescription: nil)
        let image = NSImage(size: NSSize(width: 53, height: 22), flipped: false) { _ in
            let border = NSBezierPath(roundedRect: NSRect(x: 1, y: 2, width: 51, height: 18), xRadius: 5, yRadius: 5)
            NSColor.black.withAlphaComponent(0.55).setStroke()
            border.lineWidth = 0.75
            border.stroke()
            logo?.draw(in: NSRect(x: 6, y: 4, width: 14, height: 14), from: .zero, operation: .sourceOver, fraction: 1)
            func draw(_ value: String, at y: CGFloat, size: CGFloat, weight: NSFont.Weight) {
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.black]
                let string = value as NSString
                string.draw(at: NSPoint(x: 36 - string.size(withAttributes: attrs).width / 2, y: y), withAttributes: attrs)
            }
            draw(badge, at: 11, size: 7.5, weight: .medium)
            draw(text, at: 2, size: 9, weight: .semibold)
            return true
        }
        image.isTemplate = true
        return image
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.imagePosition = .imageOnly
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "OpenAI Usage Monitor"; window.isReleasedWhenClosed = false; window.delegate = self
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.center()
        refreshUI(); refresh()
        scheduleRefresh()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateCountdowns()
        }
        if !CommandLine.arguments.contains("--background") { showWindow() }
    }
    func label(_ text: String, size: CGFloat = 13, bold: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = bold ? .systemFont(ofSize: size, weight: .semibold) : .systemFont(ofSize: size)
        l.preferredMaxLayoutWidth = 340
        return l
    }
    func refreshUI() {
        let rows = snapshot?.quotas ?? []
        let limiting = CodexWindow.allCases.compactMap { window in
            rows.filter(window.matches).min { $0.remaining < $1.remaining }.map { (window, $0) }
        }.min { $0.1.remaining < $1.1.remaining }
        let chosen = limiting?.1
        let badge = error == nil ? limiting?.0.badge ?? "—" : "—"
        let text = error != nil ? "—%" : chosen.map { "\(Int($0.remaining.rounded(.down)))%" } ?? "—%"
        status.button?.title = ""
        status.button?.image = menuImage(badge: badge, text: text)
        status.button?.setAccessibilityLabel(error != nil ? "利用量を取得できません" : badge + " 残り " + text)
        status.button?.toolTip = error ?? chosen.map { "\($0.title) 残り\(Int($0.remaining))%" } ?? "利用量を取得中"
        let menu = NSMenu()
        menu.addItem(withTitle: "詳細ウィンドウを開く", action: #selector(showWindow), keyEquivalent: "")
        let refreshItem = menu.addItem(withTitle: loading ? "更新中…" : "今すぐ更新", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.isEnabled = !loading
        menu.addItem(.separator())
        for row in rows {
            let item = menu.addItem(withTitle: "\(row.title) — 残り\(Int(row.remaining))%", action: nil, keyEquivalent: "")
            item.state = chosen?.id == row.id ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "CLIを選択…", action: #selector(chooseCLI), keyEquivalent: "")
        menu.addItem(withTitle: "利用量ページを開く", action: #selector(openUsage), keyEquivalent: "")
        menu.addItem(withTitle: "終了", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        status.menu = menu
        renderWindow(rows: rows, selectedID: chosen?.id)
    }
    func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .horizontal
        stack.alignment = .centerY; stack.spacing = spacing
        return stack
    }
    func spacer() -> NSView {
        let view = NSView(); view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateCountdowns() {
        let now = Date()
        for (field, date) in countdowns {
            let seconds = date.timeIntervalSince(now)
            if seconds <= 0 {
                field.stringValue = "リセット予定時刻を経過"
                continue
            }
            let minutes = Int(ceil(seconds / 60))
            let days = minutes / 1440
            let hours = minutes / 60 % 24
            let remainder = minutes % 60
            var parts: [String] = []
            if days > 0 { parts.append("\(days)日") }
            if hours > 0 { parts.append("\(hours)時間") }
            if remainder > 0 { parts.append("\(remainder)分") }
            field.stringValue = "リセットまで " + parts.joined(separator: " ")
        }
    }

    func quotaCard(_ quota: Quota, selected: Bool) -> NSView {
        let seriesColor = CodexWindow.allCases.first { $0.matches(quota) }?.accentColor
        let card = QuotaSurface(); card.selected = selected
        if let seriesColor = seriesColor { card.accentColor = seriesColor }
        let title = label(quota.title, size: 13, bold: true); title.preferredMaxLayoutWidth = 210
        if let seriesColor = seriesColor { title.textColor = seriesColor }
        let description = label("残り", size: 11); description.textColor = .secondaryLabelColor
        let titles = NSStackView(views: [title, description]); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 5
        let value = NSTextField(labelWithString: "")
        let font = NSFont.systemFont(ofSize: 34, weight: .medium)
        let rounded = font.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 34) } ?? font
        let number = NSMutableAttributedString(string: "\(Int(quota.remaining))", attributes: [.font: rounded, .foregroundColor: NSColor.labelColor])
        number.append(NSAttributedString(string: "%", attributes: [.font: NSFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]))
        value.attributedStringValue = number
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        let heading = row([titles, spacer(), value])
        let bar = QuotaBar(); bar.remaining = quota.remaining; bar.seriesColor = seriesColor
        bar.setAccessibilityElement(true); bar.setAccessibilityLabel("残り \(Int(quota.remaining))%")
        let reset = label(quota.reset.map { "リセット  " + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? "リセット時刻: 取得不可", size: 11)
        reset.textColor = .secondaryLabelColor
        let resetRow: NSView
        if let date = quota.reset {
            let countdown = label("", size: 11, bold: true)
            countdown.textColor = seriesColor ?? .labelColor
            countdowns.append((countdown, date))
            updateCountdowns()
            resetRow = row([reset, spacer(), countdown])
        } else {
            resetRow = reset
        }
        let body = NSStackView(views: [heading, bar, resetRow]); body.orientation = .vertical; body.alignment = .leading; body.spacing = 12
        if quota.reset != nil { resetRow.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        card.addSubview(body); body.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            body.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            heading.widthAnchor.constraint(equalTo: body.widthAnchor),
            bar.widthAnchor.constraint(equalTo: body.widthAnchor)
        ])
        return card
    }
    func renderWindow(rows: [Quota], selectedID: String?) {
        countdowns.removeAll()
        let width: CGFloat = 480
        let headerHeight: CGFloat = 80
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 240))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 18, right: 20)
        scroll.documentView = stack; stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])
        func append(_ view: NSView, fullWidth: Bool = true) {
            stack.addArrangedSubview(view)
            if fullWidth { view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
        }
        let logo = NSImageView()
        logo.image = NSImage(systemSymbolName: "chart.pie", accessibilityDescription: nil)
        logo.image?.isTemplate = true; logo.contentTintColor = .labelColor
        logo.widthAnchor.constraint(equalToConstant: 22).isActive = true; logo.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let heading = label("利用枠の残量", size: 19, bold: true)
        let state = label(loading ? "更新中" : error != nil ? "取得不可" : "", size: 10)
        state.textColor = error != nil ? .systemOrange : .secondaryLabelColor
        let header = row([logo, heading, spacer(), state], spacing: 10)
        let toggle = NSSwitch()
        toggle.state = activeTab == 1 ? .on : .off
        toggle.target = self
        toggle.action = #selector(switchTab(_:))
        toggle.setAccessibilityLabel("推移を表示")
        let tabs = row([label("残量", size: 11), toggle, label("推移", size: 11), spacer()])
        let toolbar = NSStackView(views: [header, tabs])
        toolbar.orientation = .vertical
        toolbar.spacing = 10
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 320))
        container.addSubview(toolbar)
        container.addSubview(scroll)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            toolbar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            toolbar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: headerHeight),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        if activeTab == 1 {
            let range = NSSegmentedControl(labels: ["24時間", "7日", "30日"], trackingMode: .selectOne, target: self, action: #selector(changeHistoryRange(_:)))
            range.selectedSegment = [1, 7, 30].firstIndex(of: historyDays) ?? 1; range.controlSize = .small
            let resolution = NSPopUpButton(frame: .zero, pullsDown: false)
            resolution.controlSize = .small
            resolution.addItems(withTitles: ["細かく", "標準", "粗く"])
            resolution.selectItem(at: historyResolution)
            resolution.setAccessibilityLabel("集計間隔")
            resolution.target = self
            resolution.action = #selector(changeHistoryResolution(_:))
            append(row([range, spacer(), label("集計間隔", size: 11), resolution]))
            let end = Date()
            let start = end.addingTimeInterval(-Double(historyDays) * 86400)
            for window in CodexWindow.allCases {
                let title = label(window.badge, size: 13, bold: true)
                title.textColor = window.accentColor
                append(title)
                let chart = HistoryChart()
                chart.seriesColor = window.accentColor
                chart.binCount = historyBinCounts[historyResolution]
                chart.points = historySeries[window] ?? []
                chart.showFiveHourMarker = window == .fiveHours && historyDays == 1
                chart.end = end
                chart.start = start
                chart.setAccessibilityElement(true)
                chart.setAccessibilityLabel("\(window.badge)の残量。過去\(historyDays)日、\(chart.points.count)件の記録。")
                chart.heightAnchor.constraint(equalToConstant: 165).isActive = true
                append(chart)
            }
            if let issue = historySaveError ?? historyError {
                let warning = label(issue, size: 11); warning.textColor = .systemOrange; append(warning)
            } else if historyLoading {
                let message = label("履歴を読み込み中…", size: 10); message.textColor = .secondaryLabelColor; append(message)
            }
        } else {
        if let e = error {
            let message = label(e, size: 12); message.textColor = .systemOrange; append(message)
        }
        let orderedQuotas = CodexWindow.allCases.flatMap { window in rows.filter(window.matches) }
        let otherQuotas = rows.filter { quota in !CodexWindow.allCases.contains { $0.matches(quota) } }
        for quota in orderedQuotas + otherQuotas {
            append(quotaCard(quota, selected: quota.id == selectedID))
        }
        if rows.isEmpty && error == nil {
            let message = label("利用量を取得中…", size: 13); message.textColor = .secondaryLabelColor; append(message)
        }
        if snapshot?.allowed == false {
            let warning = label("サーバーは通常利用を許可していません。残量表示と利用可否は別の情報です。", size: 11)
            warning.textColor = .systemOrange; append(warning)
        }
        if let issue = historySaveError ?? historyError { let warning = label(issue, size: 11); warning.textColor = .systemOrange; append(warning) }
        }
        let divider = NSBox(); divider.boxType = .separator; append(divider)
        let interval = NSPopUpButton(frame: .zero, pullsDown: false); interval.controlSize = .small; interval.font = .systemFont(ofSize: 11)
        for seconds in refreshOptions {
            interval.addItem(withTitle: seconds < 60 ? "\(seconds)秒" : "\(seconds / 60)分"); interval.lastItem?.tag = seconds
        }
        interval.selectItem(withTag: refreshSeconds); interval.target = self; interval.action = #selector(changeRefreshInterval(_:))
        let intervalLabel = label("更新間隔", size: 11); intervalLabel.textColor = .secondaryLabelColor
        append(row([intervalLabel, spacer(), interval]))
        if let date = updated {
            let time = label("最終取得  " + DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium) + (error == nil ? "" : "  ·  前回の値"), size: 10)
            time.textColor = .tertiaryLabelColor; append(time)
        }
        window.contentView = container
        scroll.layoutSubtreeIfNeeded(); stack.layoutSubtreeIfNeeded()
        let preferred = headerHeight + ceil(stack.fittingSize.height)
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let height = min(max(140, preferred), available - 120)
        let oldFrame = window.frame
        let newSize = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height)).size
        window.setFrame(NSRect(x: oldFrame.minX, y: oldFrame.maxY - newSize.height, width: newSize.width, height: newSize.height), display: true)
    }

    @objc func refresh() {
        guard !loading else { return }; loading = true; refreshUI()
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try CodexReader.read() }
            DispatchQueue.main.async {
                self.loading = false
                switch result {
                case .success(let value):
                    let date = Date(); self.snapshot = value; self.updated = date; self.error = nil
                    self.recordHistory(value, at: date)
                case .failure(let e): self.error = e.localizedDescription
                }
                self.refreshUI()
            }
        }
    }
    @objc func showWindow() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func chooseCLI() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.showsHiddenFiles = true
        panel.message = "Codex CLIの実行ファイルを選択してください。"
        if panel.runModal() == .OK, let url = panel.url {
            guard FileManager.default.isExecutableFile(atPath: url.path) else { return }
            UserDefaults.standard.set(url.path, forKey: "codexPath"); refresh()
        }
    }
    @objc func openUsage() { NSWorkspace.shared.open(URL(string: "https://chatgpt.com/codex/settings/usage")!) }
    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--self-test") {
    let fixture: [String: Any] = ["rateLimitsByLimitId": ["codex": ["primary": ["usedPercent": 22, "windowDurationMins": 300], "secondary": ["usedPercent": 140]], "work": ["primary": ["usedPercent": -5]]], "ordinaryUsageAllowed": false]
    let s = Snapshot.parse(fixture)
    precondition(s.quotas.map(\.remaining) == [78, 0, 100]); precondition(s.allowed == false)
    precondition(Snapshot.parse(["rateLimits": ["primary": NSNull()]]).quotas.isEmpty)
    precondition(Snapshot.parse(["rateLimits": ["primary": ["usedPercent": 10]]]).quotas.first?.remaining == 90)
    print("PASS: multiple buckets, legacy fallback, missing data, clamping, server availability")
} else if CommandLine.arguments.contains("--chart-preview") {
    let chart = HistoryChart(frame: NSRect(x: 0, y: 0, width: 440, height: 220))
    chart.showFiveHourMarker = true
    chart.end = Date(); chart.start = chart.end.addingTimeInterval(-86400)
    for i in 0..<720 {
        if (260...350).contains(i) { continue }
        let date = chart.start.addingTimeInterval(Double(i) * 120)
        let value: Double = i < 450 ? max(0.0, 92.0 - Double(i) * 0.12) : 100.0 - Double(i - 450) * 0.1
        chart.points.append(HistoryPoint(time: date, remaining: value, interval: 120))
    }
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 880, pixelsHigh: 440, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = NSSize(width: 440, height: 220)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.windowBackgroundColor.setFill(); NSRect(x: 0, y: 0, width: 440, height: 220).fill()
    chart.draw(chart.bounds); NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/cdx-history-preview.png"))
    print("Rendered graph preview")
} else if CommandLine.arguments.contains("--history-test") {
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(url: dir.appendingPathComponent("history.sqlite3"))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<720 {
            let value = Double(i % 101)
            let snapshot = Snapshot(quotas: [Quota(id: "codex/primary", title: "Codex · 5時間", remaining: value, reset: nil), Quota(id: "codex/secondary", title: "Codex · 週間", remaining: 100 - value, reset: nil)], allowed: true)
            try store.record(snapshot, at: start.addingTimeInterval(Double(i * 120)), interval: 120)
        }
        let reopened = HistoryStore(url: store.url)
        let all = try reopened.read(selected: "codex/primary", since: start)
        precondition(all.quotas.count == 2 && all.points.count == 720)
        precondition(all.points.first?.remaining == 0 && all.points.last?.remaining == Double(719 % 101))
        precondition(all.points.first?.interval == 120)
        let tail = try reopened.read(selected: "codex/secondary", since: start.addingTimeInterval(719 * 120))
        precondition(tail.points.count == 1 && tail.points[0].remaining == 100 - Double(719 % 101))
        let duplicate = Snapshot(quotas: [Quota(id: "codex/primary", title: "Codex · 5時間", remaining: 50, reset: nil)], allowed: true)
        try reopened.record(duplicate, at: start, interval: 120)
        let deduplicated = try reopened.read(selected: "codex/primary", since: start)
        precondition(deduplicated.points.count == 720)
        let invalid = Snapshot(quotas: [Quota(id: "codex/primary", title: "Codex", remaining: 50, reset: nil), Quota(id: "invalid", title: "invalid", remaining: 101, reset: nil)], allowed: true)
        do { try reopened.record(invalid, at: start.addingTimeInterval(86401), interval: 120); preconditionFailure("Invalid value was accepted") }
        catch { /* A failed transaction must not leave the valid first row behind. */ }
        let rolledBack = try reopened.read(selected: "codex/primary", since: start.addingTimeInterval(86400))
        precondition(rolledBack.points.isEmpty)
        let empty = try reopened.read(selected: "codex/primary", since: start.addingTimeInterval(86400))
        precondition(empty.points.isEmpty)
        let legacy = Snapshot(quotas: [Quota(id: "codex/primary", title: "codex · 週間", remaining: 71, reset: nil)], allowed: true)
        try reopened.record(legacy, at: start.addingTimeInterval(-120), interval: 120)
        let series = try reopened.readCodexWindows(since: start.addingTimeInterval(-120))
        precondition(series[.weekly]?.count == 721 && series[.weekly]?.first?.remaining == 71)
        precondition(series[.fiveHours]?.count == 720 && series[.fiveHours]?.first?.remaining == 0)
        print("PASS: weekly history includes old primary and new secondary; 5-hour history excludes old primary")
        let bytes = (try FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as! NSNumber).intValue
        print("PASS: SQLite persistence, 2 quotas, range filter, duplicates, empty range, 0/100 values")
        print("720 snapshots / 1440 rows: \(bytes) bytes; annual extrapolation: \(Double(bytes) * 365 / 1_000_000) MB")
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--probe") {
    do { let s = try CodexReader.read(); for row in s.quotas { print("\(row.title): \(row.remaining)%") } }
    catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate(); app.delegate = delegate; app.run()
}
