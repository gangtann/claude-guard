import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let monitor = Monitor.shared
    var statusItem: NSStatusItem!
    var windows: [String: NSWindow] = [:]
    var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ n: Notification) {
        // 同一台电脑只允许运行一个（两个同时监控会互相干扰）
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me }) {
            showMessage("Claude Guard 已经在运行", "在屏幕右上角的菜单栏里可以找到它的盾牌图标。")
            NSApp.terminate(nil)
            return
        }

        installMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        monitor.$snap.combineLatest(monitor.$exitIP, monitor.$firewall, monitor.$config)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &bag)

        Notifier.requestPermission()
        monitor.start()

        if !monitor.config.onboarded {
            showOnboarding()
        } else if monitor.config.autoLaunchClaude {
            monitor.launchClaude()
        }
    }

    /// 只在菜单栏显示的应用默认没有主菜单，而 Cmd+C / Cmd+V / Cmd+A 等快捷键要靠「编辑」菜单才能生效。
    /// 这里补一个主菜单（应用不在前台时看不到它，只是让快捷键在设置窗口的输入框里能用）。
    func installMainMenu() {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            top.submenu = m
            main.addItem(top)
        }
        func it(_ t: String, _ a: Selector?, _ k: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        sub("Claude Guard", [it("关闭窗口", #selector(NSWindow.performClose(_:)), "w"), .separator(),
                             it("退出 Claude Guard", #selector(quit), "q")])
        sub("编辑", [it("撤销", Selector(("undo:")), "z"), it("重做", Selector(("redo:")), "z", [.command, .shift]), .separator(),
                    it("剪切", #selector(NSText.cut(_:)), "x"), it("拷贝", #selector(NSText.copy(_:)), "c"),
                    it("粘贴", #selector(NSText.paste(_:)), "v"), it("全选", #selector(NSText.selectAll(_:)), "a")])
        main.items.first?.submenu?.items.last?.target = self
        NSApp.mainMenu = main
    }

    // MARK: 菜单栏图标：绿=正常，黄=有告警或防火墙没生效，红=违规或代理不通

    enum Health { case good, warn, bad, idle }

    var health: Health {
        let s = monitor.snap, c = monitor.config
        if !c.monitorEnabled { return .idle }
        if monitor.exitIP.ok == false || !s.violations.isEmpty || !s.childViolations.isEmpty || !s.chromeViolations.isEmpty { return .bad }
        if s.claude.running && (s.claude.argsOK == false || s.claude.envOK == false) { return .bad }
        if monitor.exitIP.checked != nil && monitor.exitIP.ip == nil { return .warn }
        if monitor.firewall.state != .ok || !s.otherDirect.isEmpty { return .warn }
        return .good
    }

    func updateIcon() {
        guard let button = statusItem?.button else { return }
        let (symbol, color, tip): (String, NSColor?, String) = {
            switch health {
            case .good: return ("checkmark.shield.fill", .systemGreen, "Claude Guard：正常")
            case .warn: return ("exclamationmark.shield.fill", .systemOrange, "Claude Guard：有告警")
            case .bad: return ("xmark.shield.fill", .systemRed, "Claude Guard：发现违规")
            case .idle: return ("shield.slash", nil, "Claude Guard：监控已关闭")
            }
        }()
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = color == nil
        button.image = color == nil ? img : img?.withSymbolConfiguration(.init(paletteColors: [color!]))
        button.toolTip = tip
    }

    // MARK: 菜单（每次打开时重建，显示最新状态）

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = monitor.snap, c = monitor.config

        func label(_ t: String) { let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        func item(_ t: String, _ sel: Selector, key: String = "", on: Bool? = nil, enabled: Bool = true) {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: key)
            i.target = self
            i.isEnabled = enabled
            if let on { i.state = on ? .on : .off }
            menu.addItem(i)
        }

        if s.claude.running {
            let ok = s.claude.argsOK == true && s.claude.envOK == true
            label("Claude：运行中（pid \(s.claude.mainPid ?? 0)）\(ok ? "，已带代理" : "，没带代理！")")
        } else {
            label("Claude：未运行")
        }
        let ipText: String = {
            guard let ip = monitor.exitIP.ip else { return monitor.exitIP.checked == nil ? "检查中…" : "查不到（代理不通？）" }
            switch monitor.exitIP.ok {
            case true?: return "\(ip) ✓"
            case false?: return "\(ip) ✗ 不是期望的出口"
            case nil: return "\(ip)（没设置期望出口）"
            }
        }()
        label("出口 IP：\(ipText)")
        label("防火墙：\(monitor.firewall.text)")
        menu.addItem(.separator())

        item(monitor.launchingClaude ? "正在启动 Claude…" : (s.claude.running ? "用代理重启 Claude" : "带代理启动 Claude"),
             #selector(launchClaude), key: "l", enabled: !monitor.launchingClaude)
        item("强制退出 Claude", #selector(killClaude), enabled: s.claude.running)
        item(monitor.launchingChrome ? "正在启动专用 Chrome…" : "启动专用 Chrome", #selector(launchChrome), enabled: !monitor.launchingChrome)
        menu.addItem(.separator())

        item("实时监控", #selector(toggleMonitor), on: c.monitorEnabled)
        let modeItem = NSMenuItem(title: "违规时", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for a in [Action.kill, .warn] {
            let i = NSMenuItem(title: a.label, action: #selector(setMode(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = a.rawValue
            i.state = c.violationAction == a ? .on : .off
            sub.addItem(i)
        }
        modeItem.submenu = sub
        menu.addItem(modeItem)
        menu.addItem(.separator())

        item("打开面板…", #selector(showPanel), key: "p")
        item("设置…", #selector(showSettings), key: ",")
        item("检查更新…", #selector(checkUpdate))
        menu.addItem(.separator())
        item("退出 Claude Guard", #selector(quit), key: "q")
    }

    @objc func launchClaude() {
        monitor.launchClaude { ok, msg in if !ok { Notifier.post("启动 Claude 失败", msg) } }
    }
    @objc func killClaude() {
        if confirm("强制退出 Claude？", "会立即结束 Claude 的所有进程，没保存的内容会丢失。", ok: "强制退出") { monitor.killClaudeNow() }
    }
    @objc func launchChrome() {
        monitor.launchChrome { ok, msg in if !ok { showMessage("启动专用 Chrome 失败", msg) } }
    }
    @objc func toggleMonitor() { monitor.setMonitor(!monitor.config.monitorEnabled) }
    @objc func setMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let a = Action(rawValue: raw) { monitor.setAction(a) }
    }
    @objc func checkUpdate() { Updater.checkInteractive() }
    @objc func quit() {
        if monitor.config.monitorEnabled && monitor.snap.claude.running,
           !confirm("退出 Claude Guard？", "退出后不再监控 Claude 的网络。系统防火墙拦截（如果装了）不受影响，仍然有效。", ok: "退出") {
            return
        }
        NSApp.terminate(nil)
    }

    // MARK: 窗口

    @objc func showPanel() {
        open("panel", "Claude Guard", size: NSSize(width: 760, height: 720)) { PanelView().environmentObject(self.monitor) }
    }

    @objc func showSettings() {
        open("settings", "Claude Guard 设置", size: NSSize(width: 640, height: 600)) { SettingsView().environmentObject(self.monitor) }
    }

    func showOnboarding() {
        open("onboarding", "欢迎使用 Claude Guard", size: NSSize(width: 600, height: 560)) {
            OnboardingView { [weak self] in self?.windows["onboarding"]?.close() }.environmentObject(self.monitor)
        }
    }

    func open<V: View>(_ key: String, _ title: String, size: NSSize, _ view: () -> V) {
        if let w = windows[key], w.isVisible {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: view())
        w.setContentSize(size)
        w.center()
        windows[key] = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// 命令行排查：只扫描一次并打印结果，不启动界面、不强制退出任何进程
if CommandLine.arguments.contains("--scan") {
    let m = Monitor.shared
    let s = m.debugSnapshot()
    let c = m.config
    print("代理 \(c.proxyURL)  Claude：\(s.claude.running ? "运行中 pid \(s.claude.mainPid!)" : "未运行")  参数 \(s.claude.argsOK.map { $0 ? "正确" : "缺失" } ?? "-")  环境变量 \(s.claude.envOK.map { $0 ? "正确" : "缺失" } ?? "-")")
    print("Claude 进程 \(s.claude.pids.count) 个（Claude Code \(s.claude.codeCount) 个），子进程 \(s.childCount) 个 \(s.childCounts)")
    for r in s.conns { print("  \(r.cmd)(\(r.pid))  \(r.local) -> \(r.remote)  [\(r.cls)]") }
    print("专用 Chrome：\(s.chrome.running ? "pid \(s.chrome.pid!) 代理参数 \(s.chrome.proxyOK) 绕过名单 \(s.chrome.bypassOK) \(s.chrome.counts)" : "未运行")")
    for v in s.violations + s.otherDirect + s.childViolations + s.chromeViolations { print("违规：\(v)") }
    print("防火墙：\(FirewallStatus.read().text)")
    exit(0)
}

// 开发用：把各个窗口离屏渲染成 PNG，检查界面布局（--render <目录>）
if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    _ = NSApplication.shared
    Monitor.shared.start()
    RunLoop.main.run(until: Date().addingTimeInterval(3))   // 等第一轮检查和出口 IP
    func shot<V: View>(_ name: String, _ size: NSSize, _ v: V) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: v.environmentObject(Monitor.shared))
        host.frame = NSRect(origin: .zero, size: size)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
    }
    shot("panel", NSSize(width: 760, height: 1100), PanelView())
    shot("settings", NSSize(width: 640, height: 600), SettingsView())
    shot("onboarding", NSSize(width: 600, height: 560), OnboardingView {})
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // 只在菜单栏显示，不占 Dock
app.run()
