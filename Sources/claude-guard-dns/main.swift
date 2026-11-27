// 给 /etc/resolver 里的 Anthropic 域名当 DNS 服务器：对所有查询立即回答「域名不存在」（NXDOMAIN）。
//
// 没有它的话，系统会一直等一个不存在的 DNS 服务器，每次解析要卡 30 秒才失败。
// 由系统服务（LaunchDaemon）以 nobody 身份常驻运行，只监听 127.0.0.1，只回答「不存在」，不转发任何查询。
// 这个服务挂了也是安全的：解析照样失败，只是又变回要等 30 秒。
import Darwin

let port: UInt16 = CommandLine.arguments.count > 1 ? UInt16(CommandLine.arguments[1]) ?? 53535 : 53535

/// 根据查询包生成 NXDOMAIN 应答；格式不对就返回 nil（不回答）
func nxdomain(_ q: ArraySlice<UInt8>) -> [UInt8]? {
    let q = Array(q)
    guard q.count >= 12 else { return nil }
    // 跳过问题区的域名（一串长度前缀的标签，以 0 结尾），再加 4 字节类型和类
    var i = 12
    while i < q.count && q[i] != 0 {
        if q[i] & 0xC0 != 0 { return nil }  // 问题区不该有压缩指针
        i += Int(q[i]) + 1
    }
    let end = i + 5
    guard end <= q.count else { return nil }
    let opcodeRD = q[2] & 0x79                          // 保留 opcode 和 RD 位
    var r = Array(q[0..<2])
    r += [UInt8(0x80 | 0x04) | opcodeRD, UInt8(0x80 | 0x03)]   // QR=应答, AA=权威；RA, RCODE=3（NXDOMAIN）
    r += [0, 1, 0, 0, 0, 0, 0, 0]                        // 1 个问题，0 条记录
    r += q[12..<end]
    return r
}

let fd = socket(AF_INET, SOCK_DGRAM, 0)
guard fd >= 0 else { perror("socket"); exit(1) }
var addr = sockaddr_in()
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = port.bigEndian
addr.sin_addr.s_addr = inet_addr("127.0.0.1")
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
}
guard bound == 0 else { perror("bind"); exit(1) }

var buf = [UInt8](repeating: 0, count: 512)
while true {
    var from = sockaddr_storage()
    var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let n = withUnsafeMutablePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
    }
    guard n > 0, let resp = nxdomain(buf[0..<n]) else { continue }
    _ = withUnsafePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, resp, resp.count, 0, $0, len) }
    }
}
