// 地址匹配和配置换算的小测试：scripts/test.sh 运行
import Foundation
func expect(_ ok: Bool, _ msg: String, line: Int = #line) {
    if !ok { print("失败（第 \(line) 行）：\(msg)"); failures += 1 }
}
var failures = 0

let anth = ["160.79.104.0/21", "153.61.0.0/16", "2607:6bc0::/32"].compactMap(CIDR.init)
expect(anth.count == 3, "地址段都能解析")
expect(inAny("160.79.104.10", anth), "160.79.104.10 属于 /21")
expect(inAny("160.79.111.255", anth), "/21 的最后一个地址")
expect(!inAny("160.79.112.0", anth), "/21 之外")
expect(inAny("153.61.224.5", anth), "153.61.224.0/22 在 /16 里")
expect(inAny("2607:6bc0::10", anth), "IPv6")
expect(inAny("::ffff:160.79.104.10", anth), "IPv4 映射的 IPv6")
expect(!inAny("8.8.8.8", anth), "无关地址")
expect(!inAny("not-an-ip", anth), "不是 IP")
expect(inAny("100.64.47.71", localNets), "100.64/10 算内网")
expect(inAny("172.31.0.1", localNets), "172.16/12")
expect(!inAny("172.32.0.1", localNets), "172.32 不是内网")
expect(inAny("fe80::1", localNets), "链路本地")
for p in 0...32 { expect(CIDR("10.0.0.0/\(p)") != nil, "前缀 /\(p)"); _ = CIDR("10.0.0.0/\(p)")!.contains(IPAddr("10.1.2.3")!) }
for p in 0...128 { _ = CIDR("2607:6bc0::/\(p)")!.contains(IPAddr("2607:6bc0::1")!) }
expect(CIDR("10.0.0.0/33") == nil, "前缀超范围")

var c = Config()
c.bypassList = ["localhost", "10.*", "172.16.*", "*.corp.example", "100.64.0.0/10"]
expect(c.noProxy == "::1,.local,localhost,10.0.0.0/8,172.16.0.0/16,.corp.example,100.64.0.0/10", "NO_PROXY 换算：\(c.noProxy)")
expect(c.validate().isEmpty, "默认配置合法：\(c.validate())")
c.proxyPort = 0
expect(!c.validate().isEmpty, "端口 0 不合法")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
