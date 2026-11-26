import AppKit
import Foundation

// MARK: - 界面用的状态

struct ConnRow: Identifiable {
    let id = UUID()
    let cmd: String
    let pid: pid_t
    let local: String
    let remote: String
    let cls: String     // proxy / local / anthropic / other
}

struct ClaudeState {
    var running = false
    var mainPid: pid_t?
    var argsOK: Bool?
    var envOK: Bool?
    var pids: [pid_t] = []
    var codeCount = 0
}

struct ChromeState {
    var running = false
    var pid: pid_t?
    var pids: [pid_t] = []
    var proxyOK = false
    var bypassOK = false
    var counts: [String: Int] = [:]
}

struct Snapshot {
    var claude = ClaudeState()
    var conns: [ConnRow] = []
    var violations: [String] = []
    var otherDirect: [String] = []
    var childCount = 0
    var childCounts: [String: Int] = [:]
    var childViolations: [String] = []
    var chrome = ChromeState()
    var chromeViolations: [String] = []
    var lastCheck: Date?
}

struct ExitIPState {
    var ip: String?
    var ok: Bool?          // nil：查不到或没设置期望值
    var checked: Date?
}

struct LogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let level: String      // info / warn / kill / error
    let msg: String
}

struct CheckItem: Identifiable {
    let id = UUID()
    let name: String
    let ok: Bool
    let detail: String
}

/// 线程安全的小盒子
final class Locked<T> {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    var value: T {
        get { l.lock(); defer { l.unlock() }; return v }
        set { l.lock(); v = newValue; l.unlock() }
    }
}

// MARK: - 监控核心

final class Monitor: ObservableObject {
    static let shared = Monitor()

    @Published private(set) var config: Config
    @Published private(set) var snap = Snapshot()
    @Published private(set) var exitIP = ExitIPState()
    @Published private(set) var resolvedExtra: [String] = []     // 解析到登记网段之外的 Anthropic 地址
    @Published private(set) var firewall = FirewallStatus.read()
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var kills = 0
    @Published private(set) var launchingClaude = false
    @Published private(set) var launchingChrome = false

    private let cfg: Locked<Config>
    private let launching = Locked(false)
    private let chromeLaunching = Locked(false)
    private let q = DispatchQueue(label: "guard.monitor", qos: .utility)
    private let slow = DispatchQueue(label: "guard.slow", qos: .utility)
    private let work = DispatchQueue(label: "guard.work", qos: .userInitiated)

    // 只在 q 上访问
    private var infoCache: [pid_t: (args: [String], env: [String: String])] = [:]
    private var lastWarned = Set<String>()
    private var lastSnap = Snapshot()
    private var lastNotify = Date.distantPast
    private let extraNets = Locked<[CIDR]>([])
    private var lastExitOK: Bool?? = .none

    private init() {
        let c = ConfigStore.load()
        config = c
        cfg = Locked(c)
    }

    func start() {
        info("Claude Guard 已启动（监控\(cfg.value.monitorEnabled ? "开" : "关")，代理 \(cfg.value.proxyURL)）")
        q.async { self.tick() }
        slow.async { self.slowLoop(lastResolve: .distantPast) }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refreshFirewall() }
    }

    // MARK: 配置

    /// 保存设置。代理或绕过名单改了时可以顺便重启 Claude / 专用 Chrome：
    /// 先挡住监控再换设置，免得新设置生效的瞬间把还在用旧参数的进程当成违规强制退出。
    func update(_ c: Config, relaunchClaude: Bool = false, relaunchChrome: Bool = false) throws {
        let flagClaude = relaunchClaude && !launching.value
        let flagChrome = relaunchChrome && !chromeLaunching.value
        if flagClaude { launching.value = true }
        if flagChrome { chromeLaunching.value = true }
        do {
            try ConfigStore.save(c)
        } catch {
            if flagClaude { launching.value = false }
            if flagChrome { chromeLaunching.value = false }
            throw error
        }
        let old = cfg.value
        cfg.value = c
        config = c
        q.async { self.infoCache.removeAll(); self.lastWarned.removeAll() }
        if old.expectedExitIPs != c.expectedExitIPs || old.proxyURL != c.proxyURL {
            slow.async { self.checkExitIP() }
        }
        info("设置已保存")
        if flagClaude { runLaunchClaude(done: nil) }
        if flagChrome { runLaunchChrome(done: nil) }
    }

    func setMonitor(_ on: Bool) {
        var c = cfg.value
        c.monitorEnabled = on
        try? update(c)
        info("监控已\(on ? "开启" : "关闭")")
    }

    func setAction(_ a: Action) {
        var c = cfg.value
        c.violationAction = a
        try? update(c)
    }

    // MARK: 日志

    func info(_ m: String) { addLog("info", m) }
    func warn(_ m: String) { addLog("warn", m) }

    func addLog(_ level: String, _ msg: String) {
        let e = LogEntry(time: Date(), level: level, msg: msg)
        LogFile.append(e)
        DispatchQueue.main.async {
            self.log.insert(e, at: 0)
            if self.log.count > 300 { self.log.removeLast(self.log.count - 300) }
        }
    }

    // MARK: 进程分类

    private struct P { let pid: pid_t; let path: String }

    private func scan() -> [P] {
        Proc.allPids().compactMap { pid in
            let path = Proc.path(pid)
            return path.isEmpty ? nil : P(pid: pid, path: path)
        }
    }

    private func info(of pid: pid_t) -> (args: [String], env: [String: String])? {
        if let v = infoCache[pid] { return v }
        guard let v = Proc.argsEnv(pid), !v.args.isEmpty else { return nil }
        infoCache[pid] = v
        return v
    }

    /// Claude 相关进程：main 主进程 / helper 辅助进程 / code Code 页签的 Claude Code
    private func claudeProcs(_ all: [P], _ c: Config) -> [(pid: pid_t, kind: String)] {
        var out: [(pid_t, String)] = []
        for p in all {
            if p.path == c.claudeMainExe {
                // 只有父进程是 launchd 的才是主进程。Claude 启动子程序时先复制自己再切换成目标程序，
                // 中间那一瞬间的副本路径也是主程序；当成主进程的话，读参数时它已经变成别的程序，会被误判。
                out.append((p.pid, Proc.ppid(p.pid) == 1 ? "main" : "helper"))
            } else if p.path.hasPrefix(c.claudePrefix + "Helpers/disclaimer") {
                continue  // 只是包装进程（MCP 等），本身不联网
            } else if p.path.hasPrefix(c.claudePrefix) {
                out.append((p.pid, "helper"))
            } else if p.path.contains("/Library/Application Support/Claude/claude-code/") {
                out.append((p.pid, "code"))
            }
        }
        return out
    }

    private func chromeScan(_ all: [P], _ c: Config) -> ChromeState {
        let chrome = all.filter { $0.path.hasPrefix(c.chromePrefix) }
        let mains = chrome.filter { $0.path == c.chromeExe && Proc.ppid($0.pid) == 1 }
        for m in mains {
            guard let inf = info(of: m.pid),
                  inf.args.contains("--user-data-dir=\(c.chromeProfilePath)") else { continue }
            var st = ChromeState()
            st.running = true
            st.pid = m.pid
            st.pids = [m.pid] + chrome.filter { $0.pid != m.pid && Proc.ppid($0.pid) == m.pid }.map(\.pid)
            st.proxyOK = inf.args.contains("--proxy-server=\(c.proxyURL)")
            st.bypassOK = inf.args.contains("--proxy-bypass-list=\(c.bypassString)")
            return st
        }
        return ChromeState()
    }

    private func descendants(of root: pid_t, all: [pid_t], exclude: Set<pid_t>) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for pid in all { if let pp = Proc.ppid(pid) { children[pp, default: []].append(pid) } }
        var out: [pid_t] = [], stack = [root]
        while let p = stack.popLast() {
            for ch in children[p] ?? [] {
                stack.append(ch)
                if !exclude.contains(ch) { out.append(ch) }
            }
        }
        return out
    }

    private func proxyHosts(_ c: Config) -> Set<String> {
        c.proxyHost == "localhost" ? ["127.0.0.1", "::1"] : [c.proxyHost]
    }

    private func anthropicNets(_ c: Config) -> [CIDR] {
        c.anthropicNets.compactMap(CIDR.init) + extraNets.value
    }

    private func classify(_ t: Proc.TCP, _ c: Config, _ proxy: Set<String>, _ anth: [CIDR]) -> String {
        if proxy.contains(t.rhost) && t.rport == c.proxyPort { return "proxy" }
        if inAny(t.rhost, localNets) { return "local" }
        return inAny(t.rhost, anth) ? "anthropic" : "other"
    }

    // MARK: 每轮检查

    private func tick() {
        let c = cfg.value
        checkOnce(c)
        q.asyncAfter(deadline: .now() + max(0.2, c.checkInterval)) { self.tick() }
    }

    private func checkOnce(_ c: Config) {
        let all = scan()
        let procs = claudeProcs(all, c)
        let live = Set(all.map(\.pid))
        infoCache = infoCache.filter { live.contains($0.key) }

        var s = Snapshot()
        var main = procs.first { $0.kind == "main" }
        var mainInfo: (args: [String], env: [String: String])?
        if let m = main {
            mainInfo = info(of: m.pid)
            if mainInfo == nil { main = nil }   // 读参数时进程已经退出，这一轮不判断，避免误杀
        }
        s.claude.running = main != nil
        s.claude.mainPid = main?.pid
        s.claude.pids = procs.map(\.pid)
        s.claude.codeCount = procs.filter { $0.kind == "code" }.count
        if let m = main, let inf = mainInfo {
            let argsOK = inf.args.contains("--proxy-server=\(c.proxyURL)")
            let envOK = inf.env["HTTPS_PROXY"] == c.proxyURL
            s.claude.argsOK = argsOK
            s.claude.envOK = envOK
            if !argsOK { s.violations.append("主进程 \(m.pid) 没有 --proxy-server=\(c.proxyURL) 参数（可能是从 Dock 或启动台打开的）") }
            if !envOK { s.violations.append("主进程 \(m.pid) 的环境变量 HTTPS_PROXY 不是 \(c.proxyURL)") }
        }

        let proxy = proxyHosts(c)
        let anth = anthropicNets(c)

        // Claude 自己的进程：直连 Anthropic 违规；直连其他公网按设置处理
        for p in procs {
            let cmd = Proc.name(p.pid)
            for t in Proc.tcpConnections(p.pid) {
                let k = classify(t, c, proxy, anth)
                s.conns.append(ConnRow(cmd: cmd, pid: p.pid, local: t.local, remote: t.remote, cls: k))
                if k == "anthropic" { s.violations.append("\(cmd)(\(p.pid)) 直连 Anthropic \(t.remote)") }
                if k == "other" { s.otherDirect.append("\(cmd)(\(p.pid)) 直连外网 \(t.remote)") }
            }
        }

        // Claude 启动的子进程（终端命令、MCP 等）：不一定读代理环境变量，只有直连 Anthropic 才算违规
        var childViol: [(pid_t, String)] = []
        if c.monitorChildren, let m = main {
            let desc = descendants(of: m.pid, all: all.map(\.pid), exclude: Set(procs.map(\.pid)))
            s.childCount = desc.count
            for pid in desc {
                for t in Proc.tcpConnections(pid) {
                    let k = classify(t, c, proxy, anth)
                    s.childCounts[k, default: 0] += 1
                    if k == "anthropic" {
                        let v = "Claude 子进程 \(Proc.name(pid))(\(pid)) 直连 Anthropic \(t.remote)"
                        childViol.append((pid, v))
                    }
                }
            }
        }
        s.childViolations = childViol.map(\.1)

        // 专用 Chrome：参数必须完全正确；不能直连 Anthropic（绕过名单里的内网本来就直连，不算违规）
        if c.monitorChrome {
            var ch = chromeScan(all, c)
            if ch.running, let pid = ch.pid {
                if !ch.proxyOK { s.chromeViolations.append("专用 Chrome(\(pid)) 没有 --proxy-server=\(c.proxyURL) 参数") }
                if !ch.bypassOK { s.chromeViolations.append("专用 Chrome(\(pid)) 的绕过名单和设置里的不一致") }
                for p in ch.pids {
                    for t in Proc.tcpConnections(p) {
                        var k = classify(t, c, proxy, anth)
                        if k == "other" { k = "bypass" }
                        ch.counts[k, default: 0] += 1
                        if k == "anthropic" { s.chromeViolations.append("专用 Chrome(\(p)) 直连 Anthropic \(t.remote)") }
                    }
                }
            }
            s.chrome = ch
        }
        s.lastCheck = Date()
        lastSnap = s
        DispatchQueue.main.async { self.snap = s }

        // 处理违规
        var warned = Set<String>()
        func warnOnce(_ list: [String]) {
            for v in list {
                warned.insert(v)
                if !lastWarned.contains(v) { addLog("warn", v) }
            }
        }
        defer { lastWarned = warned }
        guard c.monitorEnabled else { return }
        if !launching.value {
            if !s.violations.isEmpty {
                warnOnce(s.violations)
                if c.violationAction == .kill { killClaude(s.violations.joined(separator: "；"), c) }
            }
            if !s.otherDirect.isEmpty && c.otherDirectAction != .ignore {
                warnOnce(s.otherDirect)
                if c.otherDirectAction == .kill { killClaude(s.otherDirect.joined(separator: "；"), c) }
            }
            if !childViol.isEmpty {
                warnOnce(s.childViolations)
                if c.violationAction == .kill {
                    // 先结束出问题的子进程（Claude 退出后它可能被系统接管继续跑），再退出整个 Claude
                    for (pid, v) in childViol { addLog("kill", "强制结束进程 \(pid)：\(v)"); Proc.kill9(pid) }
                    killClaude(s.childViolations.joined(separator: "；"), c)
                }
            }
        }
        if !chromeLaunching.value && !s.chromeViolations.isEmpty {
            warnOnce(s.chromeViolations)
            if c.violationAction == .kill { killChrome(s.chromeViolations.joined(separator: "；"), c) }
        }
    }

    /// 只检查不处理（命令行 --scan 用，排查问题时对照 lsof）
    func debugSnapshot() -> Snapshot {
        var c = cfg.value
        c.monitorEnabled = false
        return q.sync { checkOnce(c); return lastSnap }
    }

    // MARK: 强制退出

    private func killClaude(_ reason: String, _ c: Config) {
        let procs = claudeProcs(scan(), c)
        guard !procs.isEmpty else { return }
        addLog("kill", "强制退出 Claude：\(reason)")
        // 先杀主进程，再清理残留
        for p in procs.filter({ $0.kind == "main" }) + procs.filter({ $0.kind != "main" }) { Proc.kill9(p.pid) }
        bumpKills("已强制退出 Claude", reason)
    }

    private func killChrome(_ reason: String, _ c: Config) {
        let ch = chromeScan(scan(), c)
        guard ch.running else { return }
        addLog("kill", "强制退出专用 Chrome：\(reason)")
        for p in ch.pids { Proc.kill9(p) }
        bumpKills("已强制退出专用 Chrome", reason)
    }

    private func bumpKills(_ title: String, _ reason: String) {
        DispatchQueue.main.async { self.kills += 1 }
        if Date().timeIntervalSince(lastNotify) > 10 {
            lastNotify = Date()
            Notifier.post(title, reason)
        }
    }

    /// 手动强制退出（菜单 / 面板上的按钮）
    func killClaudeNow() {
        q.async { self.killClaude("手动强制退出", self.cfg.value) }
    }

    // MARK: 低频任务：出口 IP、Anthropic 地址

    private func slowLoop(lastResolve: Date) {
        var lr = lastResolve
        if Date().timeIntervalSince(lr) > 600 {
            refreshAnthropicNets()
            lr = Date()
        }
        checkExitIP()
        let interval = max(10, cfg.value.exitIPCheckInterval)
        slow.asyncAfter(deadline: .now() + .seconds(interval)) { self.slowLoop(lastResolve: lr) }
    }

    private func checkExitIP() {
        let c = cfg.value
        let ip = fetchExitIP(proxy: c.proxyURL)
        let ok: Bool? = (ip == nil || c.expectedExitIPs.isEmpty) ? nil : c.expectedExitIPs.contains(ip!)
        DispatchQueue.main.async { self.exitIP = ExitIPState(ip: ip, ok: ok, checked: Date()) }
        defer { lastExitOK = .some(ok) }
        if ip == nil {
            // 代理不通时流量也出不去，不算泄漏，只告警
            if case .some(let prev) = lastExitOK, prev != nil { warn("通过代理查不到出口 IP（代理软件没开或节点不通）") }
            return
        }
        if ok == false {
            let msg = "代理出口 IP 变成了 \(ip!)，不是 \(c.expectedExitIPs.joined(separator: " / "))（换了节点或路由规则？）"
            warn(msg)
            if c.monitorEnabled && c.violationAction == .kill {
                q.async { self.killClaude(msg, c); self.killChrome(msg, c) }
            }
        } else if ok == true, lastExitOK != .some(true) {
            info("代理出口 IP 正常：\(ip!)")
        }
    }

    private func refreshAnthropicNets() {
        let c = cfg.value
        let static_ = c.anthropicNets.compactMap(CIDR.init)
        var extra: [String] = []
        for h in Set(c.anthropicDomains + Config.resolveExtraHosts) {
            for ip in digResolve(h) where !inAny(ip, static_) && !extra.contains(ip) { extra.append(ip) }
        }
        extraNets.value = extra.compactMap(CIDR.init)
        DispatchQueue.main.async { self.resolvedExtra = extra.sorted() }
        if !extra.isEmpty {
            warn("Anthropic 域名解析到登记网段之外的地址，已加入监控：\(extra.joined(separator: ", "))。要让防火墙也拦截，到设置 → 防火墙里把它们加进拦截地址")
        }
    }

    func refreshFirewall() {
        DispatchQueue.global().async {
            let f = FirewallStatus.read()
            DispatchQueue.main.async { self.firewall = f }
        }
    }

    // MARK: 启动 Claude

    func launchClaude(done: ((Bool, String) -> Void)? = nil) {
        guard !launching.value else { done?(false, "正在启动中"); return }
        launching.value = true
        runLaunchClaude(done: done)
    }

    /// 调用前 launching 已经置为 true
    private func runLaunchClaude(done: ((Bool, String) -> Void)?) {
        DispatchQueue.main.async { self.launchingClaude = true }
        work.async {
            let r = self.doLaunchClaude()
            self.launching.value = false
            DispatchQueue.main.async {
                self.launchingClaude = false
                done?(r.0, r.1)
            }
        }
    }

    private func runningClaudeApps(_ c: Config) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == c.claudeAppPath }
    }

    private func doLaunchClaude() -> (Bool, String) {
        let c = cfg.value
        guard FileManager.default.fileExists(atPath: c.claudeMainExe) else {
            addLog("error", "找不到 Claude：\(c.claudeAppPath)")
            return (false, "找不到 Claude，请在设置里检查程序位置")
        }
        if !claudeProcs(scan(), c).isEmpty {
            info("Claude 正在运行，先退出它")
            DispatchQueue.main.sync { runningClaudeApps(c).forEach { $0.terminate() } }
            if !waitGone(20, c) {
                warn("正常退出超时，改为强制结束")
                claudeProcs(scan(), c).forEach { Proc.kill9($0.pid) }
                if !waitGone(5, c) { return (false, "无法退出旧的 Claude 进程") }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        if !portOpen(c.proxyHost, c.proxyPort) {
            warn("\(c.proxyHost):\(c.proxyPort) 没有在监听，代理软件是否开着？仍然继续启动")
        }
        info("带代理启动 Claude")
        let r = run("/usr/bin/open", c.claudeLaunchArgs, timeout: 20)
        if r.code != 0 {
            addLog("error", "启动失败：\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
            return (false, "启动失败")
        }
        for _ in 0..<30 {
            Thread.sleep(forTimeInterval: 0.5)
            if let m = claudeProcs(scan(), c).first(where: { $0.kind == "main" }),
               let inf = Proc.argsEnv(m.pid), !inf.args.isEmpty {
                let ok = inf.args.contains("--proxy-server=\(c.proxyURL)")
                addLog(ok ? "info" : "warn", "Claude 已启动 pid=\(m.pid)，代理参数\(ok ? "正确" : "缺失")")
                return (true, "已启动")
            }
        }
        return (false, "Claude 主进程没有出现")
    }

    private func waitGone(_ seconds: Double, _ c: Config) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if claudeProcs(scan(), c).isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    // MARK: 启动专用 Chrome

    func launchChrome(done: ((Bool, String) -> Void)? = nil) {
        guard !chromeLaunching.value else { done?(false, "正在启动中"); return }
        chromeLaunching.value = true
        runLaunchChrome(done: done)
    }

    private func runLaunchChrome(done: ((Bool, String) -> Void)?) {
        DispatchQueue.main.async { self.launchingChrome = true }
        work.async {
            let r = self.doLaunchChrome()
            self.chromeLaunching.value = false
            DispatchQueue.main.async {
                self.launchingChrome = false
                done?(r.0, r.1)
            }
        }
    }

    private func doLaunchChrome() -> (Bool, String) {
        let c = cfg.value
        let fm = FileManager.default
        guard fm.fileExists(atPath: c.chromeExe) else {
            addLog("error", "找不到 Chrome：\(c.chromeAppPath)")
            return (false, "找不到 Chrome")
        }
        // 让专用 Chrome 里的 Claude 插件能连上本机的 Claude（Native Messaging）。
        // 用单独的 --user-data-dir 时，Chrome 只在这个目录下找连接配置，所以链接过来。
        let src = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts")
        let dst = URL(fileURLWithPath: c.chromeProfilePath).appendingPathComponent("NativeMessagingHosts")
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
        for name in ["com.anthropic.claude_browser_extension", "com.anthropic.claude_code_browser_extension"] {
            let s = src.appendingPathComponent("\(name).json"), d = dst.appendingPathComponent("\(name).json")
            guard fm.fileExists(atPath: s.path) else { continue }
            try? fm.removeItem(at: d)
            try? fm.createSymbolicLink(at: d, withDestinationURL: s)
        }
        // 已在运行：参数对就复用，不对就先正常退出
        let ch = chromeScan(scan(), c)
        if ch.running, let pid = ch.pid {
            if ch.proxyOK && ch.bypassOK {
                info("专用 Chrome 已在运行（pid \(pid)），参数正确")
            } else {
                info("专用 Chrome（pid \(pid)）参数不对，正常退出后重开（可以用 Cmd+Shift+T 恢复标签页）")
                kill(pid, SIGTERM)
                var n = 0
                while Proc.alive(pid) && n < 40 { Thread.sleep(forTimeInterval: 0.25); n += 1 }
                if Proc.alive(pid) { return (false, "专用 Chrome 退出超时，请手动关闭后重试") }
            }
        }
        let r = run("/usr/bin/open", ["-na", c.chromeAppPath, "--args"] + c.chromeLaunchArgs, timeout: 20)
        guard r.code == 0 else {
            addLog("error", "启动专用 Chrome 失败：\(r.err)")
            return (false, "启动失败")
        }
        info("已启动专用 Chrome：外网走 \(c.proxyURL)，绕过名单里的地址直连")
        return (true, "已启动")
    }

    // MARK: 环境自检

    func precheck(done: @escaping ([CheckItem]) -> Void) {
        work.async {
            let items = self.doPrecheck()
            DispatchQueue.main.async { done(items) }
        }
    }

    private func doPrecheck() -> [CheckItem] {
        let c = cfg.value
        var items: [CheckItem] = []
        func add(_ n: String, _ ok: Bool, _ d: String) { items.append(CheckItem(name: n, ok: ok, detail: d)) }

        let open = portOpen(c.proxyHost, c.proxyPort)
        add("代理 \(c.proxyHost):\(c.proxyPort) 在监听", open, open ? "正常" : "端口不通")
        let ip = fetchExitIP(proxy: c.proxyURL)
        if c.expectedExitIPs.isEmpty {
            add("代理出口 IP", ip != nil, (ip ?? "查不到") + "（没设置期望出口 IP，不比对）")
        } else {
            add("代理出口 IP 是 \(c.expectedExitIPs.joined(separator: " / "))", ip.map(c.expectedExitIPs.contains) ?? false, ip ?? "超时或无输出")
        }
        let fw = FirewallStatus.read()
        add("系统防火墙拦截直连 Anthropic", fw.state == .ok, fw.text)
        let leaked = ["api.anthropic.com", "claude.ai"].filter(systemResolves)
        add("本机无法直接解析 Anthropic 域名", leaked.isEmpty, leaked.isEmpty ? "解析全部失败" : "仍能解析：\(leaked.joined(separator: ", "))")

        let all = scan()
        if c.monitorChrome {
            let ch = q.sync { chromeScan(all, c) }
            if ch.running, let pid = ch.pid {
                add("专用 Chrome 带 --proxy-server", ch.proxyOK, "pid \(pid)")
                add("专用 Chrome 绕过名单正确", ch.bypassOK, ch.bypassOK ? "和设置一致" : "不一致")
            }
        }
        let procs = claudeProcs(all, c)
        guard let main = procs.first(where: { $0.kind == "main" }), let inf = Proc.argsEnv(main.pid) else {
            add("Claude 正在运行", false, "没有运行，无法检查")
            return items
        }
        add("主进程带 --proxy-server", inf.args.contains("--proxy-server=\(c.proxyURL)"), "pid \(main.pid)")
        add("主进程带 HTTPS_PROXY", inf.env["HTTPS_PROXY"] == c.proxyURL, inf.env["HTTPS_PROXY"] ?? "缺失")
        let code = procs.filter { $0.kind == "code" }
        if !code.isEmpty {
            let bad = code.filter { Proc.argsEnv($0.pid)?.env["HTTPS_PROXY"] != c.proxyURL }.map(\.pid)
            add("Claude Code 进程带 HTTPS_PROXY", bad.isEmpty, "\(code.count - bad.count)/\(code.count) 个" + (bad.isEmpty ? "" : "，缺失：\(bad)"))
        }
        let proxy = proxyHosts(c), anth = anthropicNets(c)
        var counts: [String: Int] = [:], direct: [String] = []
        for p in procs {
            for t in Proc.tcpConnections(p.pid) {
                let k = classify(t, c, proxy, anth)
                counts[k, default: 0] += 1
                if k == "anthropic" || k == "other" { direct.append("\(Proc.name(p.pid))(\(p.pid))→\(t.remote)") }
            }
        }
        add("所有外网连接都走代理", direct.isEmpty,
            "走代理 \(counts["proxy"] ?? 0)，本机/内网 \(counts["local"] ?? 0)，直连外网 \(direct.count)"
            + (direct.isEmpty ? "" : "：" + direct.prefix(5).joined(separator: "；")))
        return items
    }
}

// MARK: - 日志文件

enum LogFile {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Claude Guard/guard.log")
    private static let q = DispatchQueue(label: "guard.logfile")
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func append(_ e: LogEntry) {
        q.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 超过 5MB 就把旧的改名为 guard.log.1
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5 << 20 {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            let line = "[\(fmt.string(from: e.time))] \(e.level.uppercased()) \(e.msg)\n"
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
