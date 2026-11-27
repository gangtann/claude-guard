import Foundation

/// 系统防火墙拦截（pf 按 IP + /etc/resolver 按域名）的状态。
/// root 的系统服务每 60 秒运行一次 claude-guard-pf.sh apply，并把状态写到 /var/run/claude-guard-pf.status。
struct FirewallStatus {
    enum State { case ok, bad, missing, off }
    var state: State = .missing
    var text = "未安装"
    var installed = false
    var ipBlock = false
    var dnsBlock = false
    var entries = 0
    var nets: [String] = []
    var domains: [String] = []
    var proxy: String?
    var version: Int = 0

    static let statusFile = "/var/run/claude-guard-pf.status"
    static let pfBin = "/usr/local/libexec/claude-guard-pf.sh"
    static let confFile = "/usr/local/etc/claude-guard/firewall.conf"

    static func read() -> FirewallStatus {
        var s = FirewallStatus()
        s.installed = FileManager.default.fileExists(atPath: pfBin)
        guard let data = FileManager.default.contents(atPath: statusFile),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            s.state = .missing
            s.text = s.installed ? "已安装，但还没有状态（等系统服务运行一次）" : "未安装"
            return s
        }
        s.version = d["version"] as? Int ?? 1
        s.entries = d["entries"] as? Int ?? 0
        s.domains = d["domains"] as? [String] ?? []
        s.nets = d["nets"] as? [String] ?? []
        s.proxy = d["proxy"] as? String
        let enabled = d["enabled"] as? Bool ?? false
        let loaded = d["loaded"] as? Bool ?? false
        let dns = d["dns"] as? Bool ?? false
        // 旧版脚本没有开关字段，两层都是开的
        s.ipBlock = d["ip_block"] as? Bool ?? true
        s.dnsBlock = d["dns_block"] as? Bool ?? true
        let age = Int(Date().timeIntervalSince1970 - (d["t"] as? Double ?? 0))

        if s.version < 2 {
            s.state = .bad
            s.text = "系统服务是旧版本，请在设置 → 防火墙里点「安装 / 更新」"
        } else if age > 180 {
            s.state = .bad
            s.text = "状态 \(age) 秒没更新，系统服务可能没在运行"
        } else if !s.ipBlock && !s.dnsBlock {
            s.state = .off
            s.text = "IP 拦截和域名拦截都已关闭"
        } else if s.ipBlock && !(enabled && loaded) {
            s.state = .bad
            s.text = "IP 拦截没生效：pf 没开启或规则没加载"
        } else if s.dnsBlock && !dns {
            s.state = .bad
            s.text = "域名拦截没生效：/etc/resolver 里的文件缺失"
        } else {
            var parts: [String] = []
            if s.ipBlock { parts.append("IP \(s.entries) 段") }
            if s.dnsBlock { parts.append("域名 \(s.domains.count) 个") }
            let off = !s.ipBlock ? "（IP 拦截已关闭）" : !s.dnsBlock ? "（域名拦截已关闭）" : ""
            s.state = s.ipBlock && s.dnsBlock ? .ok : .bad
            s.text = "已禁止直连 Anthropic：\(parts.joined(separator: " + "))\(off)，\(age) 秒前检查"
        }
        return s
    }
}

/// 需要管理员权限的防火墙操作。每次都会弹出系统的密码框，由用户确认。
/// 有意不做成「点一下就能关」：否则任何程序都能悄悄关掉拦截。
enum FirewallAdmin {
    static var adminScript: String { Bundle.main.resourcePath! + "/firewall-admin.sh" }

    /// 写出防火墙配置文件（交给管理员脚本校验后复制到 /usr/local/etc）
    static func writeConf(_ c: Config, ipBlock: Bool, dnsBlock: Bool) throws -> String {
        let text = """
        # Claude Guard 防火墙配置（由应用生成）
        IP_BLOCK=\(ipBlock ? 1 : 0)
        DNS_BLOCK=\(dnsBlock ? 1 : 0)
        PROXY=\(c.proxyURL)
        NETS=\(c.anthropicNets.joined(separator: " "))
        DOMAINS=\(c.anthropicDomains.joined(separator: " "))

        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-guard-firewall-\(UUID().uuidString).conf")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    /// 应用在运行中被挪了位置（比如从下载目录拖进「应用程序」）时，系统记的路径已经失效
    static var bundleMoved: Bool { !FileManager.default.fileExists(atPath: adminScript) }
    static let movedMessage = "Claude Guard 在运行时被移动了位置，找不到自己的文件。请从菜单栏退出 Claude Guard，再从「应用程序」重新打开。"

    /// 以管理员身份运行 firewall-admin.sh，返回 (成功, 输出)
    static func run(_ args: [String]) -> (Bool, String) {
        if bundleMoved { return (false, movedMessage) }
        func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = (["/bin/bash", adminScript] + args).map(sq).joined(separator: " ") + " 2>&1"
        let esc = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(esc)\" with prompt \"Claude Guard 需要管理员权限来修改系统防火墙。\" with administrator privileges"
        let r = ClaudeGuard.run("/usr/bin/osascript", ["-e", script], timeout: 300)
        if r.code != 0 {
            let err = r.err.contains("-128") ? "已取消" : r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, err.isEmpty ? r.out : err)
        }
        return (true, r.out.replacingOccurrences(of: "\r", with: "\n"))
    }

    static func install(_ c: Config, ipBlock: Bool = true, dnsBlock: Bool = true) -> (Bool, String) {
        do {
            let conf = try writeConf(c, ipBlock: ipBlock, dnsBlock: dnsBlock)
            defer { try? FileManager.default.removeItem(atPath: conf) }
            return run(["install", Bundle.main.bundlePath, conf])
        } catch { return (false, error.localizedDescription) }
    }

    static func apply(_ c: Config, ipBlock: Bool, dnsBlock: Bool) -> (Bool, String) {
        do {
            let conf = try writeConf(c, ipBlock: ipBlock, dnsBlock: dnsBlock)
            defer { try? FileManager.default.removeItem(atPath: conf) }
            return run(["set-config", conf])
        } catch { return (false, error.localizedDescription) }
    }

    static func selftest() -> (Bool, String) { run(["selftest"]) }
    static func uninstall() -> (Bool, String) { run(["uninstall"]) }
}
