import AppKit
import Foundation

struct LimitWindow {
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAt: Date?

    var remainingPercent: Double {
        max(0, min(100, 100 - usedPercent))
    }

    func effectiveUsedPercent(now: Date = Date()) -> Double {
        guard let resetsAt, resetsAt <= now else {
            return max(0, min(100, usedPercent))
        }
        return 0
    }

    func effectiveRemainingPercent(now: Date = Date()) -> Double {
        100 - effectiveUsedPercent(now: now)
    }
}

struct QuotaSnapshot {
    let observedAt: Date?
    let sourcePath: String
    let primary: LimitWindow?
    let secondary: LimitWindow?
    let planType: String?
    let limitId: String?
    let reachedType: String?

    var title: String {
        guard let primary else { return "Codex --" }
        return "Codex \(Int(primary.effectiveRemainingPercent().rounded()))%"
    }
}

enum QuotaReadResult {
    case snapshot(QuotaSnapshot)
    case missing(String)
}

final class LoginItemManager {
    private let fileManager = FileManager.default
    private let label = "com.bowen.codex-quota-menubar"

    var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    var appBundleURL: URL {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.bundleURL
        }

        var url = URL(fileURLWithPath: CommandLine.arguments[0])
            .standardizedFileURL
            .deletingLastPathComponent()
        while url.path != "/" {
            if url.pathExtension == "app" { return url }
            url.deleteLastPathComponent()
        }
        return Bundle.main.bundleURL
    }

    var isEnabledForCurrentApp: Bool {
        guard
            let data = try? Data(contentsOf: plistURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            let args = plist["ProgramArguments"] as? [String],
            args.count >= 2
        else { return false }

        return URL(fileURLWithPath: args[1]).standardizedFileURL == appBundleURL.standardizedFileURL
    }

    @discardableResult
    func installOrUpdate() -> Bool {
        let launchAgents = plistURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", appBundleURL.path],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            reloadLaunchAgent()
            return true
        } catch {
            NSLog("Failed to install login item: \(error)")
            return false
        }
    }

    @discardableResult
    func remove() -> Bool {
        unloadLaunchAgent()
        do {
            if fileManager.fileExists(atPath: plistURL.path) {
                try fileManager.removeItem(at: plistURL)
            }
            return true
        } catch {
            NSLog("Failed to remove login item: \(error)")
            return false
        }
    }

    private func reloadLaunchAgent() {
        unloadLaunchAgent()
        runLaunchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
    }

    private func unloadLaunchAgent() {
        runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
    }

    private func runLaunchctl(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = nil
        process.standardError = nil
        try? process.run()
        process.waitUntilExit()
    }
}

final class CodexQuotaReader {
    private let fileManager = FileManager.default
    private let maxFilesToScan = 120
    private let tailBytes: UInt64 = 1_048_576

    func loadLatest() -> QuotaReadResult {
        let files = sessionFiles()
        if files.isEmpty {
            return .missing("No Codex session logs found.")
        }

        for file in files.prefix(maxFilesToScan) {
            if let snapshot = latestSnapshot(in: file.url) {
                return .snapshot(snapshot)
            }
        }

        return .missing("No rate limit event found in recent Codex logs.")
    }

    private func sessionFiles() -> [(url: URL, modifiedAt: Date)] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let roots = [
            home.appendingPathComponent(".codex/sessions", isDirectory: true),
            home.appendingPathComponent(".codex/archived_sessions", isDirectory: true)
        ]

        var files: [(URL, Date)] = []
        for root in roots {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard
                    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                    values.isRegularFile == true
                else { continue }

                files.append((url, values.contentModificationDate ?? .distantPast))
            }
        }

        return files.sorted { $0.1 > $1.1 }
    }

    private func latestSnapshot(in url: URL) -> QuotaSnapshot? {
        guard let text = readTail(url) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)

        for rawLine in lines.reversed() {
            guard rawLine.contains("\"token_count\""), rawLine.contains("\"rate_limits\"") else {
                continue
            }

            let line = String(rawLine)
            guard
                let data = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let payload = object["payload"] as? [String: Any],
                payload["type"] as? String == "token_count",
                let limits = payload["rate_limits"] as? [String: Any]
            else { continue }

            return QuotaSnapshot(
                observedAt: parseDate(object["timestamp"] as? String),
                sourcePath: url.path,
                primary: parseWindow(limits["primary"]),
                secondary: parseWindow(limits["secondary"]),
                planType: stringValue(limits["plan_type"]),
                limitId: stringValue(limits["limit_id"]),
                reachedType: stringValue(limits["rate_limit_reached_type"])
            )
        }

        return nil
    }

    private func readTail(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd() else { return nil }
        let offset = size > tailBytes ? size - tailBytes : 0
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.readToEnd() ?? Data()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func parseWindow(_ value: Any?) -> LimitWindow? {
        guard let dict = value as? [String: Any] else { return nil }
        guard let used = doubleValue(dict["used_percent"]) else { return nil }
        return LimitWindow(
            usedPercent: used,
            windowMinutes: intValue(dict["window_minutes"]),
            resetsAt: unixDate(dict["resets_at"])
        )
    }

    private func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private func unixDate(_ value: Any?) -> Date? {
        guard let seconds = doubleValue(value) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private func stringValue(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return String(describing: value)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let reader = CodexQuotaReader()
    private let loginItem = LoginItemManager()
    private var timer: Timer?
    private var lastResult: QuotaReadResult = .missing("Not loaded yet.")
    private var lastCheckedAt: Date?
    private let loginItemEnabledKey = "loginItemEnabled"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureDefaultLoginItem()
        statusItem.button?.title = "Codex --"
        statusItem.button?.toolTip = "Codex quota monitor"
        rebuildMenu()
        refresh()

        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    @objc private func refreshNow(_ sender: Any?) {
        refresh()
    }

    @objc private func openSessionsFolder(_ sender: Any?) {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".codex/sessions", isDirectory: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleStartAtLogin(_ sender: Any?) {
        let defaults = UserDefaults.standard
        if loginItem.isEnabledForCurrentApp {
            if loginItem.remove() {
                defaults.set(false, forKey: loginItemEnabledKey)
            }
        } else if loginItem.installOrUpdate() {
            defaults.set(true, forKey: loginItemEnabledKey)
        }
        rebuildMenu()
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    private func configureDefaultLoginItem() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: loginItemEnabledKey) == nil {
            defaults.set(true, forKey: loginItemEnabledKey)
        }

        if defaults.bool(forKey: loginItemEnabledKey) {
            _ = loginItem.installOrUpdate()
        }
    }

    private func refresh() {
        lastResult = reader.loadLatest()
        lastCheckedAt = Date()
        switch lastResult {
        case .snapshot(let snapshot):
            statusItem.button?.title = snapshot.title
            statusItem.button?.toolTip = tooltip(for: snapshot)
        case .missing:
            statusItem.button?.title = "Codex --"
            statusItem.button?.toolTip = "No Codex quota event found yet"
        }
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        switch lastResult {
        case .snapshot(let snapshot):
            menu.addItem(disabled("Codex quota"))
            if let plan = snapshot.planType {
                menu.addItem(disabled("Plan: \(plan)"))
            }
            if let reached = snapshot.reachedType {
                menu.addItem(disabled("Limit reached: \(reached)"))
            }
            menu.addItem(.separator())

            if let primary = snapshot.primary {
                menu.addItem(disabled("5h: \(format(window: primary))"))
                if let reset = primary.resetsAt {
                    menu.addItem(disabled("5h refill: \(format(date: reset))"))
                }
            }
            if let secondary = snapshot.secondary {
                menu.addItem(disabled("7d: \(format(window: secondary))"))
            }
            if let observed = snapshot.observedAt {
                menu.addItem(disabled("Updated: \(format(date: observed))"))
            }
            if let checked = lastCheckedAt {
                menu.addItem(disabled("Checked: \(format(date: checked))"))
            }
            menu.addItem(disabled("Source: \(URL(fileURLWithPath: snapshot.sourcePath).lastPathComponent)"))

        case .missing(let message):
            menu.addItem(disabled("Codex quota"))
            menu.addItem(.separator())
            menu.addItem(disabled(message))
            if let checked = lastCheckedAt {
                menu.addItem(disabled("Checked: \(format(date: checked))"))
            }
        }

        menu.addItem(.separator())
        menu.addItem(action("Refresh now", #selector(refreshNow(_:))))
        menu.addItem(action("Open session logs", #selector(openSessionsFolder(_:))))
        menu.addItem(checkAction("Start at Login", #selector(toggleStartAtLogin(_:)), checked: loginItem.isEnabledForCurrentApp))
        menu.addItem(.separator())
        menu.addItem(action("Quit", #selector(quit(_:))))

        statusItem.menu = menu
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func checkAction(_ title: String, _ selector: Selector, checked: Bool) -> NSMenuItem {
        let item = action(title, selector)
        item.state = checked ? .on : .off
        return item
    }

    private func tooltip(for snapshot: QuotaSnapshot) -> String {
        var parts: [String] = []
        if let primary = snapshot.primary {
            parts.append("5h \(Int(primary.effectiveRemainingPercent().rounded()))% left")
        }
        if let secondary = snapshot.secondary {
            parts.append("7d \(Int(secondary.effectiveRemainingPercent().rounded()))% left")
        }
        if let checked = lastCheckedAt {
            parts.append("checked \(format(date: checked))")
        }
        return parts.joined(separator: " / ")
    }

    private func format(window: LimitWindow) -> String {
        let used = Int(window.effectiveUsedPercent().rounded())
        let remaining = Int(window.effectiveRemainingPercent().rounded())
        var text = "\(used)% used / \(remaining)% left"
        if let reset = window.resetsAt {
            text += ", reset in \(relative(reset))"
        }
        return text
    }

    private func relative(_ date: Date) -> String {
        let seconds = Int(date.timeIntervalSinceNow.rounded())
        if seconds <= 0 { return "now" }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
    }

    private func format(date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}

func renderOnce(_ result: QuotaReadResult) -> String {
    switch result {
    case .missing(let message):
        return "Codex --\n\(message)"
    case .snapshot(let snapshot):
        var lines = [snapshot.title]
        if let primary = snapshot.primary {
            lines.append("5h: \(Int(primary.effectiveUsedPercent().rounded()))% used / \(Int(primary.effectiveRemainingPercent().rounded()))% left")
            if let reset = primary.resetsAt {
                let formatter = DateFormatter()
                formatter.dateStyle = .short
                formatter.timeStyle = .medium
                lines.append("5h refill: \(formatter.string(from: reset))")
            }
        }
        if let secondary = snapshot.secondary {
            lines.append("7d: \(Int(secondary.effectiveUsedPercent().rounded()))% used / \(Int(secondary.effectiveRemainingPercent().rounded()))% left")
        }
        if let plan = snapshot.planType {
            lines.append("Plan: \(plan)")
        }
        lines.append("Source: \(snapshot.sourcePath)")
        return lines.joined(separator: "\n")
    }
}

let args = CommandLine.arguments.dropFirst()
if args.contains("--once") {
    print(renderOnce(CodexQuotaReader().loadLatest()))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
