# Claude Guard

macOS 菜单栏小工具：让 Claude 桌面端的所有外网请求都走你指定的本地代理，并实时盯着，发现没走代理就强制退出。

- **一键带代理启动**：Claude 桌面端和一个专用 Chrome，都会带上代理参数和内网绕过名单。
- **实时监控**：每 0.5 秒检查一次 Claude 及其子进程、专用 Chrome 的每条 TCP 连接。直接读内核信息，不启动外部命令，几乎不占 CPU。
- **出口 IP 检查**：定期通过代理查一次出口 IP，和你设定的不一致（比如节点被切换了）就按违规处理。
- **系统防火墙（可选）**：在系统层禁止本机任何程序直连 Anthropic，有 IP 拦截（pf）和域名拦截（本机解析失败）两层，可以分别开关。走代理的请求不受影响。

需要 macOS 13 或更新，Apple 芯片和 Intel 都支持。

## 安装

1. 到 [Releases](../../releases) 下载最新的 `ClaudeGuard-x.y.z.zip`，解压后把 **Claude Guard** 拖进「应用程序」。
2. 第一次打开时 macOS 会拦下来，提示「无法验证开发者」或「已损坏」。这是因为应用没有付费做苹果签名公证，不是真的坏了。处理方法二选一：
   - 打开「系统设置 → 隐私与安全性」，在页面下方找到 Claude Guard，点「仍要打开」；
   - 或者在终端运行：`xattr -dr com.apple.quarantine "/Applications/Claude Guard.app"`
3. 打开后会出现首次设置向导：
   - **代理**：自动探测或手动填写代理软件的本地端口。
   - **出口 IP**：通过代理查到的出口 IP，确认后作为期望值。
   - **绕过名单**：不走代理的内网地址。
   - **防火墙**：可选安装，需要输入一次管理员密码。

需要你自己准备：已经开着的代理软件（v2rayN、Clash 等）和 Claude 桌面端。

## 日常使用

Claude Guard 只在菜单栏显示一个盾牌图标：

| 图标 | 含义 |
|---|---|
| 绿色 | 正常 |
| 黄色 | 有告警：防火墙没生效、代理查不到出口 IP、Claude 直连了非 Anthropic 的公网等 |
| 红色 | 发现违规：Claude 没带代理参数、有进程直连 Anthropic、出口 IP 不对 |
| 灰色 | 监控已关闭 |

以后都从菜单里的 **「带代理启动 Claude」** 启动 Claude。不要从 Dock 或启动台打开，那样启动的 Claude 没带代理，会被立即强制退出。

**面板**显示每条连接、子进程、专用 Chrome 的情况，以及日志和环境自检。日志文件在 `~/Library/Logs/Claude Guard/`。

## 设置

| 页面 | 内容 |
|---|---|
| 代理 | 代理地址和端口、期望出口 IP（可填多个，留空不检查）、出口 IP 检查间隔 |
| 监控 | 检查间隔；违规时强制退出或只告警；Claude 直连 Anthropic 以外的公网时怎么处理；是否监控专用 Chrome 和子进程 |
| 绕过名单 | 不走代理的地址，Claude 和专用 Chrome 共用。给命令行程序的 NO_PROXY 会自动生成 |
| 防火墙 | 安装、更新、自检、卸载；IP 拦截和域名拦截的开关；拦截的地址段和域名 |
| 通用 | 登录时启动、自动启动 Claude、程序位置、导出和导入配置、检查更新 |

改了代理端口或绕过名单时，如果 Claude 或专用 Chrome 正在运行，会提示重启它们，新设置才生效。

### 防火墙

- 规则挂在系统已有的 `com.apple/*` anchor 下，不修改 `/etc/pf.conf`，也不影响其他软件（VPN、安全软件）的规则。
- 系统服务每 60 秒检查一次，规则丢了会自动补上。
- 安装、开关、修改、卸载都会弹出系统的管理员密码框。这是有意的：如果点一下就能关，任何程序都能悄悄关掉拦截。
- 默认拦截的地址段和域名见 [`Config.swift`](Sources/ClaudeGuard/Config.swift)，可以在设置里增删。地址段来自 whois 登记在 Anthropic 名下的网段，覆盖[官方文档](https://platform.claude.com/docs/en/api/ip-addresses)列出的地址。应用每 10 分钟用 dig 解析一次这些域名；发现新地址会提醒你，并且可以一键加进拦截列表。
- 安装到系统的文件：`/usr/local/libexec/claude-guard-pf.sh`、`/usr/local/libexec/claude-guard-dns`、`/usr/local/etc/claude-guard/`、`/Library/LaunchDaemons/local.claude-guard.*.plist`、`/etc/resolver/<域名>`。点「卸载」会全部移除。

### 换电脑

在旧电脑上用「设置 → 通用 → 导出配置」导出一个 json 文件，新电脑首次启动时在向导里「导入配置」。这个文件包含你的代理端口、出口 IP 和内网名单，自己保管。

## 配置存放位置

`~/Library/Application Support/Claude Guard/config.json`，每台电脑各自一份，不在仓库里。

## 从源码编译

只需要 Xcode 命令行工具（`xcode-select --install`）：

```bash
scripts/test.sh                  # 运行测试
scripts/build.sh                 # 编译，输出 dist/Claude Guard.app 和 zip
ARCHS=arm64 scripts/build.sh     # 只编当前架构，更快
```

排查问题时可以只扫描一次，打印 Claude 的进程和连接，不启动界面、不退出任何进程：

```bash
"/Applications/Claude Guard.app/Contents/MacOS/ClaudeGuard" --scan
```

## 发布新版本

推一个 `v` 开头的标签，GitHub Actions 会自动编译并创建 Release：

```bash
git tag v1.0.1
git push origin v1.0.1
```

## 卸载

1. 如果装了防火墙：先在「设置 → 防火墙」里点「卸载」。
2. 退出 Claude Guard，把它从「应用程序」删掉。
3. 可选：删除 `~/Library/Application Support/Claude Guard/`、`~/Library/Logs/Claude Guard/` 和 `~/Library/LaunchAgents/io.github.gangtann.claudeguard.plist`。
