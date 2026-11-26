import SwiftUI
import UniformTypeIdentifiers

/// 首次启动向导：代理 → 出口 IP → 绕过名单 → 防火墙 → 完成
struct OnboardingView: View {
    @EnvironmentObject var m: Monitor
    var onDone: () -> Void

    @State private var step = 0
    @State private var d = Draft(Monitor.shared.config)
    @State private var busy = false
    @State private var found: [Int] = []
    @State private var proxyMsg = ""
    @State private var exitIP: String?
    @State private var fwMsg = ""

    let titles = ["欢迎", "代理", "出口 IP", "绕过名单", "防火墙", "完成"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach(titles.indices, id: \.self) { i in
                    Text(titles[i])
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(i == step ? Color.accentColor.opacity(0.2) : Color.clear, in: Capsule())
                        .foregroundStyle(i <= step ? Color.primary : Color.secondary)
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { page }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            Divider()
            HStack {
                if step > 0 && step < titles.count - 1 { Button("上一步") { step -= 1 } }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(step == titles.count - 1 ? "开始使用" : "下一步") { next() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
            .padding(16)
        }
        .frame(minWidth: 560, minHeight: 500)
    }

    @ViewBuilder var page: some View {
        switch step {
        case 0:
            Text("Claude Guard 会做三件事").font(.title2.bold())
            Label("一键带代理启动 Claude 桌面端（和专用 Chrome），所有外网请求走你指定的代理", systemImage: "play.circle")
            Label("实时监控 Claude 的每条网络连接，发现没走代理就按设置强制退出或告警", systemImage: "eye")
            Label("可选：在系统层禁止任何程序直连 Anthropic，只能经代理出去", systemImage: "lock.shield")
            Text("需要你自己准备：已经开着的代理软件（v2rayN、Clash 等）和 Claude 桌面端。").foregroundStyle(.secondary)
            Divider()
            HStack {
                Text("在别的电脑上用过？")
                Button("导入配置…") { importConfig() }
            }
        case 1:
            Text("代理软件的本地端口").font(.title2.bold())
            Text("Claude 的所有外网请求都会发给这个地址。").foregroundStyle(.secondary)
            HStack {
                TextField("地址", text: $d.c.proxyHost).frame(width: 160)
                TextField("端口", text: $d.portText).frame(width: 90)
                Button("自动探测") { detect() }.disabled(busy)
                Button("测试") { testProxy() }.disabled(busy)
            }
            if !found.isEmpty {
                HStack {
                    Text("本机在监听的常见代理端口：")
                    ForEach(found, id: \.self) { p in Button(String(p)) { d.portText = String(p); testProxy() } }
                }
            }
            Text(proxyMsg).foregroundStyle(.secondary).textSelection(.enabled)
        case 2:
            Text("期望的出口 IP").font(.title2.bold())
            Text("通过代理访问外网时，对方看到的 IP。Claude Guard 会定期检查，不一致时（比如节点被切换）按违规处理。").foregroundStyle(.secondary)
            if let exitIP { Text("刚才通过代理查到的出口 IP：\(exitIP)").bold() }
            ListEditor(text: $d.ips, height: 60)
            Text("每行一个，可以填多个；留空表示不检查。").font(.caption).foregroundStyle(.secondary)
        case 3:
            Text("内网绕过名单").font(.title2.bold())
            Text("这些地址不走代理，直接访问（一般是公司内网，经 VPN 访问）。不用的话保持默认即可。").foregroundStyle(.secondary)
            ListEditor(text: $d.bypass, height: 180)
            Text("每行一个，支持 *.example.com、10.*、100.64.0.0/10。").font(.caption).foregroundStyle(.secondary)
        case 4:
            Text("系统防火墙（可选，推荐）").font(.title2.bold())
            Text("在系统层禁止本机任何程序直连 Anthropic：IP 拦截（pf 防火墙）+ 域名拦截（本机解析失败）。即使某个程序没读代理设置，也不会用你的真实 IP 连上 Anthropic。走代理的请求不受影响。")
                .foregroundStyle(.secondary)
            Text("安装需要输入一次管理员密码，以后在设置 → 防火墙里可以开关或卸载。").foregroundStyle(.secondary)
            HStack {
                Button(m.firewall.installed ? "更新防火墙" : "安装防火墙") { installFirewall() }.disabled(busy)
                Text("也可以跳过，以后再装").font(.caption).foregroundStyle(.secondary)
            }
            if !fwMsg.isEmpty { Text(fwMsg).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        default:
            Text("设置完成").font(.title2.bold())
            Toggle("登录时自动运行 Claude Guard", isOn: $d.c.launchAtLogin)
            Toggle("Claude Guard 运行后自动带代理启动 Claude", isOn: $d.c.autoLaunchClaude)
            Text("Claude Guard 在屏幕右上角的菜单栏里（盾牌图标）：绿色正常，黄色有告警，红色发现违规。以后都从这里启动 Claude，不要再从 Dock 或启动台打开——那样启动的 Claude 没带代理，会被立即强制退出。")
                .foregroundStyle(.secondary)
        }
    }

    func next() {
        switch step {
        case 1:
            let (c, _) = d.build()
            guard (1...65535).contains(c.proxyPort) else { return showMessage("端口不对", "请填 1–65535 之间的数字") }
            busy = true
            DispatchQueue.global().async {
                let ip = portOpen(c.proxyHost, c.proxyPort) ? fetchExitIP(proxy: c.proxyURL) : nil
                DispatchQueue.main.async {
                    busy = false
                    exitIP = ip
                    if let ip, lines(d.ips).isEmpty { d.ips = ip }
                    if ip == nil && !confirm("代理好像不通", "通过 \(c.proxyURL) 查不到出口 IP。确定用这个地址吗？", ok: "继续") { return }
                    step += 1
                }
            }
        case titles.count - 1:
            var (c, errs) = d.build()
            guard errs.isEmpty else { return showMessage("设置有误", errs.joined(separator: "\n")) }
            c.onboarded = true
            if c.launchAtLogin != LoginItem.enabled { LoginItem.set(c.launchAtLogin) }
            do { try m.update(c) } catch { return showMessage("保存失败", error.localizedDescription) }
            onDone()
            if c.autoLaunchClaude || confirm("现在带代理启动 Claude？", m.snap.claude.running ? "Claude 正在运行，会先退出再带代理重新启动。" : "", ok: "启动", cancel: "以后再说") {
                m.launchClaude()
            }
        default:
            step += 1
        }
    }

    func detect() {
        busy = true
        let host = d.c.proxyHost
        DispatchQueue.global().async {
            let ports = commonProxyPorts.filter { portOpen(host, $0, timeout: 1) }
            DispatchQueue.main.async {
                busy = false
                found = ports
                if ports.isEmpty { proxyMsg = "没找到在监听的常见代理端口，请手动填写（在代理软件的设置里能看到）。" }
                else if ports.count == 1 { d.portText = String(ports[0]); testProxy() }
                else { proxyMsg = "找到多个，点一个测试。" }
            }
        }
    }

    func testProxy() {
        busy = true
        let (c, _) = d.build()
        DispatchQueue.global().async {
            let open = portOpen(c.proxyHost, c.proxyPort)
            let ip = open ? fetchExitIP(proxy: c.proxyURL) : nil
            DispatchQueue.main.async {
                busy = false
                exitIP = ip
                proxyMsg = !open ? "\(c.proxyHost):\(c.proxyPort) 不通" : ip.map { "可用，出口 IP：\($0)" } ?? "端口通，但通过它查不到出口 IP"
            }
        }
    }

    func installFirewall() {
        let (c, errs) = d.build()
        guard errs.isEmpty else { return showMessage("设置有误", errs.joined(separator: "\n")) }
        try? m.update(c)
        busy = true
        DispatchQueue.global().async {
            let (ok, out) = FirewallAdmin.install(c)
            DispatchQueue.main.async {
                busy = false
                m.refreshFirewall()
                fwMsg = out == "已取消" ? "已取消" : (ok ? "安装完成。\n" : "安装失败：\n") + out
            }
        }
    }

    func importConfig() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            d = Draft(try ConfigStore.importing(Data(contentsOf: url), into: m.config))
            step = 1
        } catch { showMessage("导入失败", "不是有效的 Claude Guard 配置文件") }
    }
}
