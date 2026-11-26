import SwiftUI

private let timeFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

struct StatusDot: View {
    let ok: Bool?
    var body: some View {
        Circle().fill(ok == nil ? Color.gray : (ok! ? Color.green : Color.red)).frame(width: 9, height: 9)
    }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
        } label: {
            Text(title).font(.headline)
        }
    }
}

/// 主面板：状态、操作按钮、违规、连接、自检、日志
struct PanelView: View {
    @EnvironmentObject var m: Monitor
    @State private var checks: [CheckItem] = []
    @State private var checking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                overview
                actions
                violations
                HStack(alignment: .top, spacing: 14) { chromeCard; childrenCard }
                connections
                precheck
                logView
            }
            .padding(16)
        }
        .frame(minWidth: 680, minHeight: 500)
    }

    // MARK: 概览

    var overview: some View {
        let s = m.snap
        return HStack(alignment: .top, spacing: 14) {
            Card(title: "Claude") {
                HStack { StatusDot(ok: s.claude.running ? (s.claude.argsOK == true && s.claude.envOK == true) : nil)
                    Text(s.claude.running ? "运行中 · pid \(String(s.claude.mainPid ?? 0))" : "未运行") }
                if s.claude.running {
                    Text("代理参数：\(s.claude.argsOK == true ? "正确" : "缺失")　环境变量：\(s.claude.envOK == true ? "正确" : "缺失")")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("进程 \(s.claude.pids.count) 个，其中 Claude Code \(s.claude.codeCount) 个")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Card(title: "代理出口") {
                HStack { StatusDot(ok: m.exitIP.ok); Text(m.exitIP.ip ?? (m.exitIP.checked == nil ? "检查中…" : "查不到")) }
                Text(m.config.expectedExitIPs.isEmpty ? "没设置期望出口 IP，不比对" : "期望：\(m.config.expectedExitIPs.joined(separator: " / "))")
                    .font(.caption).foregroundStyle(.secondary)
                Text("代理 \(m.config.proxyURL)").font(.caption).foregroundStyle(.secondary)
            }
            Card(title: "系统防火墙") {
                HStack { StatusDot(ok: m.firewall.state == .ok ? true : (m.firewall.state == .missing ? nil : false))
                    Text(m.firewall.state == .ok ? "生效中" : m.firewall.state == .missing ? "未安装" : m.firewall.state == .off ? "已关闭" : "异常") }
                Text(m.firewall.text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var actions: some View {
        HStack(spacing: 10) {
            Button(m.launchingClaude ? "正在启动…" : (m.snap.claude.running ? "用代理重启 Claude" : "带代理启动 Claude")) {
                m.launchClaude { ok, msg in if !ok { showMessage("启动 Claude 失败", msg) } }
            }
            .keyboardShortcut("l")
            .disabled(m.launchingClaude)
            Button("强制退出 Claude") {
                if confirm("强制退出 Claude？", "会立即结束 Claude 的所有进程，没保存的内容会丢失。", ok: "强制退出") { m.killClaudeNow() }
            }
            .disabled(!m.snap.claude.running)
            Button(m.launchingChrome ? "正在启动…" : "启动专用 Chrome") {
                m.launchChrome { ok, msg in if !ok { showMessage("启动专用 Chrome 失败", msg) } }
            }
            .disabled(m.launchingChrome)
            Spacer()
            Toggle("实时监控", isOn: Binding(get: { m.config.monitorEnabled }, set: { m.setMonitor($0) }))
                .toggleStyle(.switch)
            Picker("违规时", selection: Binding(get: { m.config.violationAction }, set: { m.setAction($0) })) {
                Text("强制退出").tag(Action.kill)
                Text("只告警").tag(Action.warn)
            }
            .frame(width: 170)
        }
    }

    @ViewBuilder var violations: some View {
        let s = m.snap
        let all = s.violations + s.childViolations + s.chromeViolations
            + (m.config.otherDirectAction == .ignore ? [] : s.otherDirect)
        if !all.isEmpty {
            Card(title: "当前违规（\(all.count)）") {
                ForEach(all.prefix(10), id: \.self) { Text("• " + $0).foregroundStyle(.red).font(.callout) }
            }
        }
        Text("最近检查 \(s.lastCheck.map { timeFmt.string(from: $0) } ?? "—")　·　每 \(String(format: "%g", m.config.checkInterval)) 秒一次　·　已强制退出 \(m.kills) 次")
            .font(.caption).foregroundStyle(.secondary)
    }

    var chromeCard: some View {
        let ch = m.snap.chrome
        return Card(title: "专用 Chrome") {
            if !m.config.monitorChrome {
                Text("没有监控（设置 → 监控里打开）").foregroundStyle(.secondary)
            } else if ch.running {
                HStack { StatusDot(ok: ch.proxyOK && ch.bypassOK); Text("运行中 · pid \(String(ch.pid ?? 0))") }
                Text("走代理 \(ch.counts["proxy"] ?? 0)　内网 \(ch.counts["local"] ?? 0)　绕过名单直连 \(ch.counts["bypass"] ?? 0)　直连 Anthropic \(ch.counts["anthropic"] ?? 0)")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("未运行").foregroundStyle(.secondary)
            }
        }
    }

    var childrenCard: some View {
        let s = m.snap
        return Card(title: "Claude 启动的子进程") {
            if !m.config.monitorChildren {
                Text("没有监控").foregroundStyle(.secondary)
            } else {
                Text("\(s.childCount) 个（终端命令、MCP 服务等）")
                Text("走代理 \(s.childCounts["proxy"] ?? 0)　内网 \(s.childCounts["local"] ?? 0)　其他公网 \(s.childCounts["other"] ?? 0)　直连 Anthropic \(s.childCounts["anthropic"] ?? 0)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 连接

    var connections: some View {
        let label: [String: String] = ["proxy": "走代理", "local": "本机/内网", "anthropic": "直连 Anthropic", "other": "直连外网"]
        return Card(title: "Claude 的 TCP 连接（\(m.snap.conns.count)）") {
            if m.snap.conns.isEmpty {
                Text("没有连接").foregroundStyle(.secondary)
            } else {
                Table(m.snap.conns) {
                    TableColumn("进程") { Text("\($0.cmd)(\(String($0.pid)))") }
                    TableColumn("远端") { Text($0.remote).font(.system(.body, design: .monospaced)) }
                    TableColumn("类型") { r in
                        Text(label[r.cls] ?? r.cls).foregroundStyle(r.cls == "proxy" || r.cls == "local" ? Color.primary : Color.red)
                    }
                    .width(110)
                }
                .frame(height: min(260, CGFloat(m.snap.conns.count) * 24 + 30))
            }
        }
    }

    // MARK: 自检

    var precheck: some View {
        Card(title: "环境自检") {
            HStack {
                Button(checking ? "检查中…" : "开始自检") {
                    checking = true
                    m.precheck { checks = $0; checking = false }
                }
                .disabled(checking)
                Text("检查代理、出口 IP、防火墙，以及 Claude 的所有进程是否都走代理").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(checks) { c in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: c.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(c.ok ? .green : .red)
                    Text(c.name)
                    Text(c.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: 日志

    var logView: some View {
        Card(title: "日志") {
            if m.log.isEmpty { Text("暂无").foregroundStyle(.secondary) }
            ForEach(m.log.prefix(120)) { e in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(timeFmt.string(from: e.time)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    Text(e.msg).font(.callout)
                        .foregroundStyle(e.level == "kill" || e.level == "error" ? Color.red : e.level == "warn" ? Color.orange : Color.primary)
                        .textSelection(.enabled)
                }
            }
            Button("在访达中显示日志文件") { NSWorkspace.shared.activateFileViewerSelecting([LogFile.url]) }
                .buttonStyle(.link)
        }
    }
}
