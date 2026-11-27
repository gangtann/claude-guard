import SwiftUI
import UniformTypeIdentifiers

/// 多行文本 ↔ 列表（每行一项，空行和首尾空格去掉；也接受分号、逗号分隔）
func lines(_ s: String) -> [String] {
    s.components(separatedBy: CharacterSet(charactersIn: "\n;,"))
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

struct ListEditor: View {
    @Binding var text: String
    var height: CGFloat = 110
    var body: some View {
        TextEditor(text: $text)
            .font(.system(.body, design: .monospaced))
            .frame(height: height)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
    }
}

/// 设置里正在编辑、还没保存的值
struct Draft {
    var c: Config
    var portText: String
    var intervalText: String
    var exitIntervalText: String
    var ips: String
    var bypass: String
    var nets: String
    var domains: String

    init(_ c: Config) {
        self.c = c
        portText = String(c.proxyPort)
        intervalText = String(format: "%g", c.checkInterval)
        exitIntervalText = String(c.exitIPCheckInterval)
        ips = c.expectedExitIPs.joined(separator: "\n")
        bypass = c.bypassList.joined(separator: "\n")
        nets = c.anthropicNets.joined(separator: "\n")
        domains = c.anthropicDomains.joined(separator: "\n")
    }

    /// 把文本框里的内容解析回配置；格式错误时返回错误列表
    func build() -> (Config, [String]) {
        var c = self.c
        var errs: [String] = []
        if let p = Int(portText.trimmingCharacters(in: .whitespaces)) { c.proxyPort = p } else { errs.append("代理端口要是数字") }
        if let v = Double(intervalText.trimmingCharacters(in: .whitespaces)) { c.checkInterval = v } else { errs.append("检查间隔要是数字") }
        if let v = Int(exitIntervalText.trimmingCharacters(in: .whitespaces)) { c.exitIPCheckInterval = v } else { errs.append("出口 IP 检查间隔要是整数") }
        c.proxyHost = c.proxyHost.trimmingCharacters(in: .whitespaces)
        c.expectedExitIPs = lines(ips)
        c.bypassList = lines(bypass)
        c.anthropicNets = lines(nets)
        c.anthropicDomains = lines(domains).map { $0.lowercased() }
        return (c, errs + c.validate())
    }
}

struct SettingsView: View {
    @EnvironmentObject var m: Monitor
    @State private var d = Draft(Monitor.shared.config)
    @State private var testResult = ""
    @State private var testing = false
    @State private var fwIP = true
    @State private var fwDNS = true
    @State private var fwBusy = false
    @State private var savedAt: Date?

    /// 文本框里的内容和已保存的设置不一样
    var dirty: Bool {
        let (c, errs) = d.build()
        return !errs.isEmpty || c != m.config
    }

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                proxyTab.tabItem { Text("代理") }
                monitorTab.tabItem { Text("监控") }
                bypassTab.tabItem { Text("绕过名单") }
                firewallTab.tabItem { Text("防火墙") }
                generalTab.tabItem { Text("通用") }
            }
            .padding([.horizontal, .top], 12)
            Divider()
            HStack {
                if let t = savedAt, Date().timeIntervalSince(t) < 4 {
                    Label("已保存", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if dirty {
                    Text("有修改还没保存").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("改完点「保存」才生效").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("还原") { d = Draft(m.config) }
                Button("保存") { save() }.keyboardShortcut("s").buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(minWidth: 600, minHeight: 540)
        .onAppear {
            d = Draft(m.config)
            fwIP = m.firewall.installed ? m.firewall.ipBlock : true
            fwDNS = m.firewall.installed ? m.firewall.dnsBlock : true
        }
    }

    // MARK: 代理

    var proxyTab: some View {
        Form {
            Section {
                TextField("代理地址", text: $d.c.proxyHost)
                TextField("代理端口", text: $d.portText)
                HStack {
                    Button(testing ? "测试中…" : "测试连接") { test() }.disabled(testing)
                    Text(testResult).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: { Text("本机代理（v2rayN、Clash 等软件的本地端口）") }
            Section {
                ListEditor(text: $d.ips, height: 70)
                HStack {
                    Button("填入当前出口 IP") { fillCurrentIP() }
                    Text("每行一个；留空表示不检查").font(.caption).foregroundStyle(.secondary)
                }
                TextField("检查间隔（秒）", text: $d.exitIntervalText)
            } header: { Text("期望的代理出口 IP") } footer: {
                Text("定期通过代理查一次出口 IP，和这里不一致时按「违规」处理（例如节点被切换了）。")
            }
        }
        .formStyle(.grouped)
    }

    func test() {
        testing = true
        testResult = ""
        let (c, _) = d.build()
        DispatchQueue.global().async {
            let open = portOpen(c.proxyHost, c.proxyPort)
            let ip = open ? fetchExitIP(proxy: c.proxyURL) : nil
            DispatchQueue.main.async {
                testing = false
                testResult = !open ? "\(c.proxyHost):\(c.proxyPort) 不通" : ip.map { "通了，出口 IP：\($0)" } ?? "端口通，但通过它查不到出口 IP"
            }
        }
    }

    func fillCurrentIP() {
        let (c, _) = d.build()
        DispatchQueue.global().async {
            let ip = fetchExitIP(proxy: c.proxyURL)
            DispatchQueue.main.async {
                if let ip { if !lines(d.ips).contains(ip) { d.ips = (lines(d.ips) + [ip]).joined(separator: "\n") } }
                else { showMessage("查不到出口 IP", "通过 \(c.proxyURL) 查不到出口 IP，请确认代理软件开着。") }
            }
        }
    }

    // MARK: 监控

    var monitorTab: some View {
        Form {
            Section {
                Toggle("开启实时监控", isOn: $d.c.monitorEnabled)
                TextField("检查间隔（秒，最小 0.2）", text: $d.intervalText)
            } footer: { Text("检查一次不到 1 毫秒的 CPU 时间（直接读内核信息，不启动外部命令），0.5 秒一次几乎没有负担。") }
            Section {
                Picker("违规时", selection: $d.c.violationAction) {
                    Text("强制退出").tag(Action.kill)
                    Text("只告警").tag(Action.warn)
                }
                Picker("Claude 直连 Anthropic 以外的公网时", selection: $d.c.otherDirectAction) {
                    ForEach(Action.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("「违规」指：Claude 没带代理参数启动、任何进程直连 Anthropic、代理出口 IP 不对。\n内置浏览器打开绕过名单里的网址时，Claude 会直连这些网站（可能是公网 CDN 地址），不涉及 Anthropic；如果经常因此被强制退出，可以把第二项改成「只告警」。")
            }
            Section {
                Toggle("监控专用 Chrome", isOn: $d.c.monitorChrome)
                Toggle("监控 Claude 启动的子进程（终端命令、MCP 等）", isOn: $d.c.monitorChildren)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 绕过名单

    var bypassTab: some View {
        Form {
            Section {
                ListEditor(text: $d.bypass, height: 200)
                HStack {
                    Button("恢复默认") { d.bypass = Config.defaultBypass.joined(separator: "\n") }
                    Text("每行一个，支持 *.example.com、10.*、100.64.0.0/10").font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("这些地址不走代理（Claude 和专用 Chrome 共用）") } footer: {
                Text("一般填公司内网的域名和网段，让它们直连（经公司 VPN）。名单里的网站会看到你的真实 IP，但这些访问不会发给 Anthropic。")
            }
            Section("给命令行程序的 NO_PROXY（自动生成）") {
                Text(d.build().0.noProxy).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 防火墙

    var firewallTab: some View {
        Form {
            Section {
                if FirewallAdmin.bundleMoved {
                    Text(FirewallAdmin.movedMessage).foregroundStyle(.red)
                }
                HStack(alignment: .top) {
                    StatusDot(ok: m.firewall.state == .ok ? true : (m.firewall.state == .missing ? nil : false))
                    Text(m.firewall.text).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(m.firewall.installed ? "更新系统服务" : "安装") { fwInstall() }
                    Button("自检") { fwRun("防火墙自检") { FirewallAdmin.selftest() } }.disabled(!m.firewall.installed)
                    Button("卸载") { fwUninstall() }.disabled(!m.firewall.installed)
                    if fwBusy { ProgressView().controlSize(.small) }
                }
                .disabled(fwBusy)
            } header: { Text("系统层拦截：本机任何程序都不能直连 Anthropic，只能经代理出去") } footer: {
                Text("这些操作会弹出系统的管理员密码框。有意不做成点一下就能关：否则任何程序都能悄悄关掉拦截。")
            }
            Section("开关") {
                Toggle("IP 拦截（pf 防火墙拒绝连接 Anthropic 的地址段）", isOn: $fwIP)
                Toggle("域名拦截（Anthropic 的域名在本机解析失败）", isOn: $fwDNS)
            }
            Section("拦截的地址段（每行一个）") {
                ListEditor(text: $d.nets, height: 70)
                if !m.resolvedExtra.isEmpty {
                    Button("加入解析到的新地址：\(m.resolvedExtra.joined(separator: ", "))") {
                        d.nets = (lines(d.nets) + m.resolvedExtra.filter { !lines(d.nets).contains($0) }).joined(separator: "\n")
                    }
                }
            }
            Section("拦截的域名（每行一个，自动包含所有子域名）") {
                ListEditor(text: $d.domains, height: 110)
                Button("恢复默认") { d.domains = Config.defaultDomains.joined(separator: "\n") }
            }
            Section {
                Button("保存并应用到防火墙") { fwApply() }.disabled(!m.firewall.installed || fwBusy)
            } footer: { Text("开关、地址段、域名和代理端口改了以后，要点这里才会写进系统防火墙。") }
        }
        .formStyle(.grouped)
    }

    func fwRun(_ title: String, _ job: @escaping () -> (Bool, String)) {
        fwBusy = true
        DispatchQueue.global().async {
            let (ok, out) = job()
            DispatchQueue.main.async {
                fwBusy = false
                m.refreshFirewall()
                if out == "已取消" { return }
                showOutput(ok ? title + "完成" : title + "失败", out)
            }
        }
    }

    func fwInstall() {
        let (c, errs) = d.build()
        guard errs.isEmpty else { return showMessage("设置有误", errs.joined(separator: "\n")) }
        try? m.update(c)
        let ip = fwIP, dns = fwDNS
        fwRun("安装防火墙") { FirewallAdmin.install(c, ipBlock: ip, dnsBlock: dns) }
    }

    func fwApply() {
        let (c, errs) = d.build()
        guard errs.isEmpty else { return showMessage("设置有误", errs.joined(separator: "\n")) }
        if (!fwIP || !fwDNS) && !confirm("关闭拦截？", "关闭后，没走代理的程序可以直接连上 Anthropic，账号可能因此暴露真实 IP。", ok: "仍然关闭") { return }
        try? m.update(c)
        let ip = fwIP, dns = fwDNS
        // 旧版系统服务不认识配置文件，要先整体更新（同样只需输一次密码）
        if m.firewall.version < 2 {
            fwRun("更新防火墙并应用设置") { FirewallAdmin.install(c, ipBlock: ip, dnsBlock: dns) }
            return
        }
        fwRun("应用防火墙设置") { FirewallAdmin.apply(c, ipBlock: ip, dnsBlock: dns) }
    }

    func fwUninstall() {
        guard confirm("卸载防火墙拦截？", "会移除 IP 拦截、域名拦截和对应的系统服务。", ok: "卸载") else { return }
        fwRun("卸载防火墙") { FirewallAdmin.uninstall() }
    }

    // MARK: 通用

    var generalTab: some View {
        Form {
            Section("启动") {
                Toggle("登录时自动运行 Claude Guard", isOn: $d.c.launchAtLogin)
                Toggle("Claude Guard 运行后自动带代理启动 Claude", isOn: $d.c.autoLaunchClaude)
            }
            Section("程序位置") {
                TextField("Claude", text: $d.c.claudeAppPath)
                TextField("Chrome", text: $d.c.chromeAppPath)
                TextField("专用 Chrome 的资料目录", text: $d.c.chromeProfileDir)
            }
            Section {
                HStack {
                    Button("导出配置…") { exportConfig() }
                    Button("导入配置…") { importConfig() }
                }
            } header: { Text("在电脑之间带设置") } footer: {
                Text("导出的文件包含代理端口、出口 IP、绕过名单等，自己保管，不要传到公开的地方。")
            }
            Section("关于") {
                LabeledContent("版本", value: appVersion)
                HStack {
                    Button("检查更新") { Updater.checkInteractive() }
                    Button("打开 GitHub") { NSWorkspace.shared.open(URL(string: "https://github.com/\(githubRepo)")!) }
                    Button("重新运行首次设置") { (NSApp.delegate as? AppDelegate)?.showOnboarding() }
                }
            }
        }
        .formStyle(.grouped)
    }

    func exportConfig() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "claude-guard-config.json"
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let url = p.url else { return }
        do { try ConfigStore.encode(m.config).write(to: url) } catch { showMessage("导出失败", error.localizedDescription) }
    }

    func importConfig() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            let c = try ConfigStore.importing(Data(contentsOf: url), into: m.config)
            d = Draft(c)
            showMessage("已导入", "检查一下各页的内容，确认后点「保存」。")
        } catch { showMessage("导入失败", "不是有效的 Claude Guard 配置文件：\(error.localizedDescription)") }
    }

    // MARK: 保存

    func save() {
        let (c, errs) = d.build()
        guard errs.isEmpty else { return showMessage("设置有误", errs.joined(separator: "\n")) }
        let old = m.config
        let proxyChanged = old.proxyURL != c.proxyURL
        let bypassChanged = old.bypassString != c.bypassString

        if proxyChanged && !portOpen(c.proxyHost, c.proxyPort),
           !confirm("新代理连不上", "\(c.proxyHost):\(c.proxyPort) 没有在监听。保存后 Claude 会上不了网。", ok: "仍然保存") {
            return
        }

        var relaunchClaude = false, relaunchChrome = false
        if m.snap.claude.running && (proxyChanged || bypassChanged) {
            let a = NSAlert()
            a.messageText = "Claude 正在用旧的代理设置运行"
            a.informativeText = proxyChanged && c.monitorEnabled && c.violationAction == .kill
                ? "新设置要重启 Claude 才生效。不重启的话，Claude 会因为代理参数和新设置不一致被立即强制退出。"
                : "新设置要重启 Claude 才生效。"
            a.addButton(withTitle: "保存并重启 Claude")
            a.addButton(withTitle: "只保存")
            a.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            switch a.runModal() {
            case .alertFirstButtonReturn: relaunchClaude = true
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        if m.snap.chrome.running && (proxyChanged || bypassChanged) {
            relaunchChrome = confirm("专用 Chrome 正在用旧设置运行", "要重启专用 Chrome 才生效（标签页可以用 Cmd+Shift+T 恢复）。不重启的话它会被判定参数不对。",
                                     ok: "重启专用 Chrome", cancel: "不重启")
        }
        if c.launchAtLogin != LoginItem.enabled { LoginItem.set(c.launchAtLogin) }
        do {
            try m.update(c, relaunchClaude: relaunchClaude, relaunchChrome: relaunchChrome)
        } catch {
            return showMessage("保存失败", error.localizedDescription)
        }
        d = Draft(c)
        savedAt = Date()
        // 4 秒后让「已保存」提示消失
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.1) { if let t = savedAt, Date().timeIntervalSince(t) >= 4 { savedAt = nil } }
        let fw = m.firewall
        if fw.installed && (Set(fw.nets) != Set(c.anthropicNets) || Set(fw.domains) != Set(c.anthropicDomains) || (fw.proxy != nil && fw.proxy != c.proxyURL)) {
            showMessage("已保存", "防火墙里的地址段、域名或代理端口和新设置不一致，到「防火墙」页点「保存并应用到防火墙」才会生效。")
        }
    }
}
