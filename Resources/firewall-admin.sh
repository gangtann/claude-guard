#!/bin/bash
# Claude Guard 防火墙的安装、配置、自检、卸载。由应用通过系统的管理员密码框以 root 运行：
#   firewall-admin.sh install <Claude Guard.app 路径> <配置文件>
#   firewall-admin.sh set-config <配置文件>
#   firewall-admin.sh selftest
#   firewall-admin.sh uninstall
#
# 规则脚本和 DNS 服务会复制到 /usr/local/libexec（root 所有），由系统服务以 root / nobody 运行。
# 不直接运行应用包里的文件，是为了避免普通用户改了它就能以 root 执行任意命令。
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "需要管理员权限"; exit 1; }
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

LABEL="local.claude-guard.pf"
DNS_LABEL="local.claude-guard.dns"
BIN="/usr/local/libexec/claude-guard-pf.sh"
DNS_BIN="/usr/local/libexec/claude-guard-dns"
CONF_DIR="/usr/local/etc/claude-guard"
CONF="$CONF_DIR/firewall.conf"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
DNS_PLIST="/Library/LaunchDaemons/$DNS_LABEL.plist"
LOG="/var/log/claude-guard-pf.log"
DNS_LOG="/var/log/claude-guard-dns.log"

install_conf() {
  local src="$1"
  [[ -f "$src" ]] || { echo "找不到配置文件：$src"; exit 1; }
  # 只保留认识的键，具体取值由规则脚本再校验一次
  install -d -o root -g wheel -m 755 "$CONF_DIR"
  grep -E '^(IP_BLOCK|DNS_BLOCK|PROXY|NETS|DOMAINS)=' "$src" > "$CONF.tmp" || true
  chown root:wheel "$CONF.tmp"; chmod 644 "$CONF.tmp"; mv "$CONF.tmp" "$CONF"
}

wait_dns() {
  for _ in $(seq 1 20); do
    dig +time=1 +tries=1 -p 53535 @127.0.0.1 claude.ai 2>/dev/null | grep -q "status: NXDOMAIN" && return 0
    sleep 0.5
  done
  echo "注意：本机 DNS 服务没有响应（域名照样解析失败，只是会慢）"
}

case "${1:-}" in
  install)
    APP="${2:?缺少应用路径}"; SRC_CONF="${3:?缺少配置文件}"
    RES="$APP/Contents/Resources"; HELPER="$APP/Contents/MacOS/claude-guard-dns"
    [[ -f "$RES/claude-guard-pf.sh" && -x "$HELPER" ]] || { echo "应用包不完整：$APP"; exit 1; }

    install -d -o root -g wheel -m 755 /usr/local/libexec
    install -o root -g wheel -m 755 "$RES/claude-guard-pf.sh" "$BIN"
    install -o root -g wheel -m 755 "$HELPER" "$DNS_BIN"
    rm -f /usr/local/libexec/claude-guard-dns.py   # 旧版的 Python 实现
    install_conf "$SRC_CONF"

    # 本机 DNS 服务：以 nobody 身份运行，只监听 127.0.0.1:53535
    cat > "$DNS_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$DNS_LABEL</string>
  <key>ProgramArguments</key><array><string>$DNS_BIN</string></array>
  <key>UserName</key><string>nobody</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$DNS_LOG</string>
</dict>
</plist>
EOF
    # 日志文件要让 nobody 能写，否则 launchd 起不来这个服务（退出码 78）
    touch "$DNS_LOG"; chown nobody "$DNS_LOG"; chmod 644 "$DNS_LOG"
    chown root:wheel "$DNS_PLIST"; chmod 644 "$DNS_PLIST"
    launchctl bootout "system/$DNS_LABEL" 2>/dev/null || true
    launchctl bootstrap system "$DNS_PLIST"
    wait_dns

    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$BIN</string><string>apply</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
    chown root:wheel "$PLIST"; chmod 644 "$PLIST"
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    launchctl bootstrap system "$PLIST"
    "$BIN" apply
    echo "安装完成"
    "$BIN" status ;;

  set-config)
    [[ -x "$BIN" ]] || { echo "防火墙还没安装"; exit 1; }
    grep -q '^VERSION=' "$BIN" || { echo "系统服务是旧版本，不认识配置文件。请先在设置 → 防火墙里点「更新系统服务」"; exit 1; }
    install_conf "${2:?缺少配置文件}"
    "$BIN" apply
    echo "已应用新的防火墙设置"
    "$BIN" status ;;

  selftest)
    [[ -x "$BIN" ]] || { echo "防火墙还没安装"; exit 1; }
    "$BIN" selftest ;;

  uninstall)
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    [[ -x "$BIN" ]] && "$BIN" flush || true
    launchctl bootout "system/$DNS_LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$BIN" "$DNS_PLIST" "$DNS_BIN" /usr/local/libexec/claude-guard-dns.py "$DNS_LOG"
    rm -rf "$CONF_DIR"
    echo "已卸载：不再拦截直连 Anthropic（IP 和域名拦截都已移除）" ;;

  *) echo "用法：$0 install <应用路径> <配置文件> | set-config <配置文件> | selftest | uninstall"; exit 1 ;;
esac
