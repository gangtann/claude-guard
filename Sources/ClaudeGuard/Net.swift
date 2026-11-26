import Darwin
import Foundation

/// IPv4 / IPv6 地址（IPv4 映射的 IPv6 地址按 IPv4 处理）
struct IPAddr: Equatable {
    let bytes: [UInt8]   // 4 或 16 字节

    init?(_ s: String) {
        var a4 = in_addr(), a6 = in6_addr()
        if inet_pton(AF_INET, s, &a4) == 1 {
            bytes = withUnsafeBytes(of: &a4) { Array($0) }
        } else if inet_pton(AF_INET6, s, &a6) == 1 {
            let b = withUnsafeBytes(of: &a6) { Array($0) }
            // ::ffff:a.b.c.d
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
                bytes = Array(b[12..<16])
            } else {
                bytes = b
            }
        } else {
            return nil
        }
    }

    var isV4: Bool { bytes.count == 4 }
}

/// 地址段，如 160.79.104.0/21、2607:6bc0::/32，也接受单个地址
struct CIDR {
    let base: IPAddr
    let prefix: Int

    init?(_ s: String) {
        let parts = s.split(separator: "/", maxSplits: 1).map(String.init)
        guard let ip = IPAddr(parts[0]) else { return nil }
        let maxBits = ip.bytes.count * 8
        let p = parts.count == 2 ? Int(parts[1]) : maxBits
        guard let p, p >= 0, p <= maxBits else { return nil }
        base = ip
        prefix = p
    }

    func contains(_ ip: IPAddr) -> Bool {
        guard ip.bytes.count == base.bytes.count else { return false }
        var bits = prefix
        for i in 0..<ip.bytes.count where bits > 0 {
            let mask: UInt8 = bits >= 8 ? 0xff : UInt8(truncatingIfNeeded: 0xff << (8 - bits))
            if ip.bytes[i] & mask != base.bytes[i] & mask { return false }
            bits -= 8
        }
        return true
    }
}

/// 不算「直连外网」的地址：本机、内网、链路本地
let localNets: [CIDR] = ["127.0.0.0/8", "::1/128", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                         "100.64.0.0/10", "169.254.0.0/16", "fe80::/10", "fc00::/7"].compactMap(CIDR.init)

func inAny(_ host: String, _ nets: [CIDR]) -> Bool {
    guard let ip = IPAddr(host) else { return false }
    return nets.contains { $0.contains(ip) }
}

// MARK: - 运行命令

@discardableResult
func run(_ exe: String, _ args: [String], timeout: TimeInterval = 15) -> (code: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let o = Pipe(), e = Pipe()
    p.standardOutput = o
    p.standardError = e
    do { try p.run() } catch { return (-1, "", error.localizedDescription) }
    // 先在后台读完输出，避免输出太多把管道塞满导致进程卡住
    var outData = Data(), errData = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { outData = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { errData = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(20_000) }
    if p.isRunning { p.terminate(); _ = g.wait(timeout: .now() + 2); return (-1, "", "timeout") }
    _ = g.wait(timeout: .now() + 2)
    return (p.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
}

// MARK: - 网络检查

func portOpen(_ host: String, _ port: Int, timeout: Int = 1) -> Bool {
    var hints = addrinfo(ai_flags: AI_NUMERICSERV, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                         ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return false }
    defer { freeaddrinfo(res) }
    let fd = socket(first.pointee.ai_family, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let r = connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen)
    if r == 0 { return true }
    guard errno == EINPROGRESS else { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }
    var err: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0
}

/// 通过代理查出口 IP。用 curl 并强制走代理（--noproxy ''），不受环境变量影响
func fetchExitIP(proxy: String) -> String? {
    for url in ["https://ipinfo.io/ip", "https://api.ipify.org", "https://checkip.amazonaws.com"] {
        let r = run("/usr/bin/curl", ["-x", proxy, "--noproxy", "", "-s", "-m", "8", url], timeout: 12)
        let ip = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if IPAddr(ip) != nil { return ip }
    }
    return nil
}

/// 用 dig 解析（不经过系统解析器：装了域名拦截后系统解析这些域名一律失败）
func digResolve(_ host: String) -> [String] {
    var out: [String] = []
    for t in ["A", "AAAA"] {
        let r = run("/usr/bin/dig", ["+short", "+time=3", "+tries=1", host, t], timeout: 8)
        for line in r.out.split(whereSeparator: \.isNewline) {
            let s = String(line)
            guard let ip = IPAddr(s) else { continue }   // 跳过 CNAME
            // 跳过 TUN 的假 IP（198.18.0.0/15）、内网
            if inAny(s, localNets) || CIDR("198.18.0.0/15")!.contains(ip) || CIDR("0.0.0.0/8")!.contains(ip) { continue }
            out.append(s)
        }
    }
    return out
}

/// 系统解析器能否解析（和普通程序走同一条路）
func systemResolves(_ host: String) -> Bool {
    run("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", host], timeout: 8).out.contains("_address:")
}

/// 常见代理软件的本地端口，首次设置时自动探测用
let commonProxyPorts = [10808, 7890, 7897, 1080, 10809, 8080, 6152, 6153, 20171, 1087, 8888]
