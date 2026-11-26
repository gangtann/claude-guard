import AppKit
import Foundation
import UserNotifications

let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
let githubRepo = "gangtann/claude-guard"

// MARK: - 系统通知

enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

// MARK: - 登录时启动（用户级 LaunchAgent，不需要管理员权限）

enum LoginItem {
    static let label = "io.github.gangtann.claudeguard"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var enabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ on: Bool) {
        if !on { try? FileManager.default.removeItem(at: plist); return }
        let d: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
            "RunAtLoad": true,
        ]
        try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        (d as NSDictionary).write(to: plist, atomically: true)
    }
}

// MARK: - 检查更新（GitHub Releases）

enum Updater {
    static var releasesPage: URL { URL(string: "https://github.com/\(githubRepo)/releases")! }

    /// 查最新版本号；仓库是私有的或者网络不通时返回 nil
    static func latest(done: @escaping (String?) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            var tag: String?
            if (resp as? HTTPURLResponse)?.statusCode == 200, let data,
               let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                tag = (d["tag_name"] as? String).map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }
            }
            DispatchQueue.main.async { done(tag) }
        }.resume()
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    static func checkInteractive() {
        latest { tag in
            let alert = NSAlert()
            if let tag, isNewer(tag, than: appVersion) {
                alert.messageText = "有新版本 \(tag)"
                alert.informativeText = "当前版本 \(appVersion)。下载后解压，把新的 Claude Guard 拖进「应用程序」替换旧的即可，设置会保留。"
                alert.addButton(withTitle: "打开下载页")
                alert.addButton(withTitle: "以后再说")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesPage) }
            } else if let tag {
                alert.messageText = "已是最新版本"
                alert.informativeText = "当前版本 \(appVersion)，最新发布 \(tag)。"
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            } else {
                alert.messageText = "无法自动检查更新"
                alert.informativeText = "可能是仓库设为私有或网络不通。可以打开发布页手动查看。"
                alert.addButton(withTitle: "打开发布页")
                alert.addButton(withTitle: "关闭")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesPage) }
            }
        }
    }
}

// MARK: - 对话框小工具

func confirm(_ title: String, _ text: String, ok: String, cancel: String = "取消") -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.addButton(withTitle: ok)
    a.addButton(withTitle: cancel)
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal() == .alertFirstButtonReturn
}

func showMessage(_ title: String, _ text: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    NSApp.activate(ignoringOtherApps: true)
    a.runModal()
}

/// 管理员操作的输出可能很长，用可滚动的文本框显示
func showOutput(_ title: String, _ text: String) {
    let a = NSAlert()
    a.messageText = title
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 260))
    scroll.hasVerticalScroller = true
    let tv = NSTextView(frame: scroll.bounds)
    tv.isEditable = false
    tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    tv.string = text.trimmingCharacters(in: .whitespacesAndNewlines)
    tv.autoresizingMask = [.width]
    scroll.documentView = tv
    a.accessoryView = scroll
    NSApp.activate(ignoringOtherApps: true)
    a.runModal()
}
