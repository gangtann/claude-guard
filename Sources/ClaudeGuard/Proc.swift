import Darwin
import Foundation

/// 直接调用 macOS 内核接口（libproc / sysctl）查进程和连接，不用每次启动 ps、lsof。
enum Proc {
    static func allPids() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = buf.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Array(buf.prefix(max(Int(got), 0)))
    }

    static func path(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : ""
    }

    static func ppid(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : nil
    }

    static func name(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : "?"
    }

    private static let argMax: Int = {
        var mib = [CTL_KERN, KERN_ARGMAX]
        var v: Int32 = 0
        var s = MemoryLayout<Int32>.size
        return sysctl(&mib, 2, &v, &s, nil, 0) == 0 ? Int(v) : 1 << 20
    }()

    /// 进程的启动参数和环境变量（只能读同一用户的进程）
    static func argsEnv(_ pid: pid_t) -> (args: [String], env: [String: String])? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = argMax
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }   // 可执行文件路径
        while i < size && buf[i] == 0 { i += 1 }   // 补齐用的 0
        func next() -> String? {
            guard i < size else { return nil }
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            let s = String(decoding: buf[start..<i], as: UTF8.self)
            i += 1
            return s
        }
        var args: [String] = []
        while args.count < argc, let s = next() { args.append(s) }
        var env: [String: String] = [:]
        while i < size && buf[i] != 0, let s = next() {
            if let eq = s.firstIndex(of: "=") { env[String(s[..<eq])] = String(s[s.index(after: eq)...]) }
        }
        return (args, env)
    }

    @discardableResult
    static func kill9(_ pid: pid_t) -> Bool { kill(pid, SIGKILL) == 0 || errno == ESRCH }

    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    // MARK: TCP 连接

    struct TCP {
        let local: String
        let rhost: String
        let rport: Int
        var remote: String { rhost.contains(":") ? "[\(rhost)]:\(rport)" : "\(rhost):\(rport)" }
    }

    /// 进程当前已建立（ESTABLISHED）的 TCP 连接
    static func tcpConnections(_ pid: pid_t) -> [TCP] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let n = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }
        var out: [TCP] = []
        for fd in fds.prefix(Int(n) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var si = socket_fdinfo()
            let sz = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &si, sz) == sz,
                  si.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = si.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_ESTABLISHED else { continue }
            let ini = tcp.tcpsi_ini
            let v4 = ini.insi_vflag & UInt8(INI_IPV4) != 0
            func ntop(_ a: in4in6_addr, _ b: in6_addr) -> String {
                var buf = [CChar](repeating: 0, count: 64)
                var a4 = a.i46a_addr4, a6 = b
                if v4 { inet_ntop(AF_INET, &a4, &buf, 64) } else { inet_ntop(AF_INET6, &a6, &buf, 64) }
                return String(cString: buf)
            }
            let rhost = ntop(ini.insi_faddr.ina_46, ini.insi_faddr.ina_6)
            let lhost = ntop(ini.insi_laddr.ina_46, ini.insi_laddr.ina_6)
            let fport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
            let lport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            out.append(TCP(local: "\(lhost):\(lport)", rhost: rhost, rport: fport))
        }
        return out
    }
}
