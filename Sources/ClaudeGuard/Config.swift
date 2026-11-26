import Foundation

/// 发现违规时怎么处理
enum Action: String, Codable, CaseIterable, Identifiable {
    case kill, warn, ignore
    var id: String { rawValue }
    var label: String {
        switch self {
        case .kill: return "强制退出"
        case .warn: return "只告警"
        case .ignore: return "不处理"
        }
    }
}

/// 用户配置。存在 ~/Library/Application Support/Claude Guard/config.json，每台电脑各自一份，不进 Git。
struct Config: Codable, Equatable {
    // 代理
    var proxyHost = "127.0.0.1"
    var proxyPort = 10808
    /// 期望的代理出口 IP，可以填多个；留空表示不检查
    var expectedExitIPs: [String] = []
    var exitIPCheckInterval = 60

    // 监控
    var monitorEnabled = true
    var checkInterval = 0.5
    /// 没带代理参数启动、直连 Anthropic、出口 IP 不对时
    var violationAction: Action = .kill
    /// Claude 直连 Anthropic 以外的公网时（内置浏览器打开绕过名单里的网址也会这样）
    var otherDirectAction: Action = .kill
    var monitorChrome = true
    var monitorChildren = true

    /// 内网绕过名单：Claude 和专用 Chrome 共用，这些地址不走代理
    var bypassList: [String] = Config.defaultBypass

    // 程序位置
    var claudeAppPath = "/Applications/Claude.app"
    var chromeAppPath = "/Applications/Google Chrome.app"
    var chromeProfileDir = "~/.chrome-claude"

    // 防火墙拦截的地址和域名（写入防火墙时才生效）
    var anthropicNets: [String] = Config.defaultNets
    var anthropicDomains: [String] = Config.defaultDomains

    // 通用
    var launchAtLogin = false
    var autoLaunchClaude = false
    var onboarded = false

    static let defaultBypass = ["localhost", "127.0.0.1", "10.*", "172.16.*", "192.168.*", "100.64.0.0/10"]
    /// whois 登记在 Anthropic, PBC 名下的地址段，覆盖官方文档列出的全部入站地址
    static let defaultNets = ["160.79.104.0/21", "153.61.0.0/16", "2607:6bc0::/32"]
    /// 每个域名都包括它的所有子域名
    static let defaultDomains = [
        "anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com",
        "ant.dev", "anthropic.team", "antspace.dev", "chatbotclaude.com", "clau.de",
        "claude.app", "claude.dev", "claude.new", "claude.site", "claudeacademy.com",
        "claudemcpclient.com", "claudemcpcontent.com", "claudepages.dev", "claudestudio.com",
    ]
    /// 定期解析这些主机名，发现 Anthropic 换了地址就提醒
    static let resolveExtraHosts = ["api.anthropic.com", "www.anthropic.com", "console.anthropic.com",
                                    "bridge.claudeusercontent.com", "statsig.anthropic.com",
                                    "mcp-proxy.anthropic.com"]

    init() {}

    // 老配置文件缺字段时用默认值，新版本加字段不会读不出旧配置
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        proxyHost = v(.proxyHost, d.proxyHost)
        proxyPort = v(.proxyPort, d.proxyPort)
        expectedExitIPs = v(.expectedExitIPs, d.expectedExitIPs)
        exitIPCheckInterval = v(.exitIPCheckInterval, d.exitIPCheckInterval)
        monitorEnabled = v(.monitorEnabled, d.monitorEnabled)
        checkInterval = v(.checkInterval, d.checkInterval)
        violationAction = v(.violationAction, d.violationAction)
        otherDirectAction = v(.otherDirectAction, d.otherDirectAction)
        monitorChrome = v(.monitorChrome, d.monitorChrome)
        monitorChildren = v(.monitorChildren, d.monitorChildren)
        bypassList = v(.bypassList, d.bypassList)
        claudeAppPath = v(.claudeAppPath, d.claudeAppPath)
        chromeAppPath = v(.chromeAppPath, d.chromeAppPath)
        chromeProfileDir = v(.chromeProfileDir, d.chromeProfileDir)
        anthropicNets = v(.anthropicNets, d.anthropicNets)
        anthropicDomains = v(.anthropicDomains, d.anthropicDomains)
        launchAtLogin = v(.launchAtLogin, d.launchAtLogin)
        autoLaunchClaude = v(.autoLaunchClaude, d.autoLaunchClaude)
        onboarded = v(.onboarded, d.onboarded)
    }

    // MARK: 派生值

    var proxyURL: String { "http://\(proxyHost):\(proxyPort)" }
    var bypassString: String { bypassList.joined(separator: ";") }
    var claudeMainExe: String { claudeAppPath + "/Contents/MacOS/Claude" }
    var claudePrefix: String { claudeAppPath + "/Contents/" }
    var chromeExe: String { chromeAppPath + "/Contents/MacOS/Google Chrome" }
    var chromePrefix: String { chromeAppPath + "/" }
    var chromeProfilePath: String { (chromeProfileDir as NSString).expandingTildeInPath }

    /// Chromium 的绕过名单格式转成环境变量 NO_PROXY 的格式（给 Claude Code 等命令行程序用）
    var noProxy: String {
        var out = ["::1", ".local"]
        for raw in bypassList {
            let e = raw.trimmingCharacters(in: .whitespaces)
            if e.isEmpty { continue }
            if e.hasPrefix("*.") {
                out.append(String(e.dropFirst()))                     // *.corp.com -> .corp.com
            } else if e.hasSuffix(".*") {
                let parts = e.dropLast(2).split(separator: ".")       // 10.* -> 10.0.0.0/8
                if parts.count >= 1 && parts.count <= 3 && parts.allSatisfy({ UInt8($0) != nil }) {
                    let full = parts + Array(repeating: "0", count: 4 - parts.count)
                    out.append(full.joined(separator: ".") + "/\(parts.count * 8)")
                }
            } else {
                out.append(e)
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }.joined(separator: ",")
    }

    /// 启动 Claude 的命令（参数列表，不经过 shell）
    var claudeLaunchArgs: [String] {
        ["-a", claudeAppPath,
         "--env", "HTTPS_PROXY=\(proxyURL)",
         "--env", "HTTP_PROXY=\(proxyURL)",
         "--env", "NO_PROXY=\(noProxy)",
         "--args", "--proxy-server=\(proxyURL)",
         "--proxy-bypass-list=\(bypassString)"]
    }

    var chromeLaunchArgs: [String] {
        ["--user-data-dir=\(chromeProfilePath)",
         "--proxy-server=\(proxyURL)",
         "--proxy-bypass-list=\(bypassString)"]
    }

    // MARK: 校验

    func validate() -> [String] {
        var errs: [String] = []
        if proxyHost.isEmpty || proxyHost.contains(where: { " /:;".contains($0) }) { errs.append("代理地址格式不对") }
        if !(1...65535).contains(proxyPort) { errs.append("代理端口要在 1–65535 之间") }
        for ip in expectedExitIPs where IPAddr(ip) == nil { errs.append("出口 IP 格式不对：\(ip)") }
        if checkInterval < 0.2 { errs.append("检查间隔最小 0.2 秒") }
        if exitIPCheckInterval < 10 { errs.append("出口 IP 检查间隔最小 10 秒") }
        let bypassOK = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.*:/-_[]")
        for e in bypassList where e.unicodeScalars.contains(where: { !bypassOK.contains($0) }) {
            errs.append("绕过名单里有不支持的字符：\(e)")
        }
        for n in anthropicNets where CIDR(n) == nil { errs.append("地址段格式不对：\(n)") }
        let domOK = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        for d in anthropicDomains where d.isEmpty || !d.contains(".") || d.unicodeScalars.contains(where: { !domOK.contains($0) }) {
            errs.append("域名格式不对（只能用小写字母、数字、点和横线）：\(d)")
        }
        return errs
    }
}

// MARK: - 读写

enum ConfigStore {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude Guard")
    static let file = dir.appendingPathComponent("config.json")

    static var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: file),
              let c = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return c
    }

    static func save(_ c: Config) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encode(c).write(to: file, options: .atomic)
    }

    static func encode(_ c: Config) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(c)
    }

    /// 导入别的电脑导出的配置；只认识的字段生效，程序位置等与本机有关的项保留本机的
    static func importing(_ data: Data, into current: Config) throws -> Config {
        var c = try JSONDecoder().decode(Config.self, from: data)
        c.claudeAppPath = current.claudeAppPath
        c.chromeAppPath = current.chromeAppPath
        c.launchAtLogin = current.launchAtLogin
        c.onboarded = true
        return c
    }
}
