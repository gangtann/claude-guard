#!/bin/bash
# Claude Guard：禁止本机任何程序直连 Anthropic，两层互相兜底，可以分别开关：
#   1. IP 拦截：pf 防火墙拒绝发往 Anthropic 地址段的连接
#   2. 域名拦截：/etc/resolver 让 Anthropic 的域名（含所有子域名）在本机解析失败，
#      不依赖 IP，Anthropic 换地址也拦得住
# 走代理的请求不受影响：程序把域名交给代理，由代理节点去解析和连接。
#
# 由系统服务（LaunchDaemon）以 root 身份开机运行、之后每 60 秒运行一次 apply，规则或文件丢了会自动补上。
# 不改 /etc/pf.conf：规则挂在系统已有的 anchor "com.apple/*" 下面，不碰其他软件的规则。
# 配置文件：/usr/local/etc/claude-guard/firewall.conf（root 所有，应用里修改时需要管理员密码）
#
#   claude-guard-pf.sh apply      按配置加载/补齐规则（默认）
#   claude-guard-pf.sh status     查看规则、拦截地址和域名
#   claude-guard-pf.sh selftest   验证拦截生效、走代理仍然正常
#   claude-guard-pf.sh flush      清空规则和域名拦截（卸载时用）
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

VERSION=2
ANCHOR="com.apple/claude-guard"
TABLE="anthropic"
CONF="/usr/local/etc/claude-guard/firewall.conf"
LEGACY_EXTRA="/usr/local/etc/claude-guard-extra.txt"   # 旧版手动追加的地址，继续生效
RESOLVER_DIR="/etc/resolver"
MARK="# claude-proxy-guard"
STATUS_FILE="/var/run/claude-guard-pf.status"
DNS_PORT=53535

[[ $EUID -eq 0 ]] || { echo "需要 root：sudo $0 $*"; exit 1; }

# ---------------------------------------------------------------- 读配置（逐项校验，不直接 source）
IP_BLOCK=1
DNS_BLOCK=1
PROXY="http://127.0.0.1:10808"
NETS="160.79.104.0/21 153.61.0.0/16 2607:6bc0::/32"
DOMAINS="anthropic.com claude.ai claude.com claudeusercontent.com ant.dev anthropic.team antspace.dev chatbotclaude.com clau.de claude.app claude.dev claude.new claude.site claudeacademy.com claudemcpclient.com claudemcpcontent.com claudepages.dev claudestudio.com"
if [[ -f "$CONF" ]]; then
  while IFS='=' read -r key val; do
    case "$key" in
      IP_BLOCK)  [[ "$val" =~ ^[01]$ ]] && IP_BLOCK="$val" ;;
      DNS_BLOCK) [[ "$val" =~ ^[01]$ ]] && DNS_BLOCK="$val" ;;
      PROXY)     [[ "$val" =~ ^http://[A-Za-z0-9.:-]+:[0-9]{1,5}$ ]] && PROXY="$val" ;;
      NETS)      [[ "$val" =~ ^[0-9A-Fa-f.:/\ ]*$ ]] && NETS="$val" ;;
      DOMAINS)   [[ "$val" =~ ^[a-z0-9.\ -]*$ ]] && DOMAINS="$val" ;;
    esac
  done < <(grep -E '^[A-Z_]+=' "$CONF")
fi
if [[ -f "$LEGACY_EXTRA" ]]; then
  NETS="$NETS $(grep -E '^[0-9A-Fa-f.:/]+$' "$LEGACY_EXTRA" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- IP 拦截（pf）
anchor_referenced() { pfctl -s rules 2>/dev/null | grep -qF 'anchor "com.apple/*"'; }

ip_on() {
  # pf 没开就打开（-E 是引用计数式的开启，不影响其他使用者）
  pfctl -s info 2>/dev/null | grep -q "Status: Enabled" || pfctl -E >/dev/null 2>&1
  # 规则挂在 com.apple/* 下面，主规则集里没有这个引用就不会被执行。
  # pf 之前没开过时主规则集可能是空的，这时加载系统默认的 /etc/pf.conf。
  if ! anchor_referenced; then
    pfctl -f /etc/pf.conf >/dev/null 2>&1 && logger -t claude-guard-pf "已加载 /etc/pf.conf 主规则集"
  fi
  if ! pfctl -a "$ANCHOR" -s rules 2>/dev/null | grep -q "<$TABLE>"; then
    pfctl -a "$ANCHOR" -f - 2>/dev/null <<EOF
table <$TABLE> persist { $NETS }
block return out quick to <$TABLE>
EOF
    logger -t claude-guard-pf "已加载拦截规则"
  fi
  # 让表里的地址和配置完全一致（多的删掉、少的补上）
  pfctl -a "$ANCHOR" -t "$TABLE" -T replace $NETS >/dev/null 2>&1
}

ip_off() {
  pfctl -a "$ANCHOR" -s rules 2>/dev/null | grep -q . && {
    pfctl -a "$ANCHOR" -F all >/dev/null 2>&1
    logger -t claude-guard-pf "已关闭 IP 拦截"
  }
  return 0
}

# ---------------------------------------------------------------- 域名拦截（/etc/resolver）
# 把这些域名交给本机的 claude-guard-dns（127.0.0.1:53535），它对所有查询立即回答「不存在」。
# macOS 对 /etc/resolver/<域名> 的配置同时作用于它的所有子域名。
resolver_content() {
  printf '%s：本机解析 Anthropic 域名一律失败，走代理的请求由代理节点解析，不受影响\nnameserver 127.0.0.1\nport %s\n' "$MARK" "$DNS_PORT"
}

flush_dns_cache() { dscacheutil -flushcache; killall -HUP mDNSResponder 2>/dev/null; }

dns_on() {
  local changed=0 d f want
  want="$(resolver_content)"
  mkdir -p "$RESOLVER_DIR"
  for d in $DOMAINS; do
    f="$RESOLVER_DIR/$d"
    [[ "$(cat "$f" 2>/dev/null)" == "$want" ]] && continue
    if [[ -f "$f" ]] && ! grep -qF "$MARK" "$f"; then
      logger -t claude-guard-pf "${f} 已存在且不是本工具创建的，跳过"; continue
    fi
    printf '%s\n' "$want" > "$f"; chmod 644 "$f"; changed=1
  done
  # 删掉配置里已经去掉的域名
  for f in "$RESOLVER_DIR"/*; do
    [[ -f "$f" ]] && grep -qF "$MARK" "$f" || continue
    d="$(basename "$f")"
    [[ " $DOMAINS " == *" $d "* ]] || { rm -f "$f"; changed=1; }
  done
  [[ $changed -eq 1 ]] && { flush_dns_cache; logger -t claude-guard-pf "已更新域名拦截并刷新 DNS 缓存"; }
  return 0
}

dns_off() {
  local f changed=0
  for f in "$RESOLVER_DIR"/*; do
    [[ -f "$f" ]] && grep -qF "$MARK" "$f" && { rm -f "$f"; changed=1; }
  done
  [[ $changed -eq 1 ]] && { flush_dns_cache; logger -t claude-guard-pf "已关闭域名拦截"; }
  return 0
}

dns_ok() {
  local d
  for d in $DOMAINS; do grep -qF "$MARK" "$RESOLVER_DIR/$d" 2>/dev/null || return 1; done
}

# ---------------------------------------------------------------- 状态（给应用读取）
json_list() { local out="" x; for x in $1; do out="$out\"$x\","; done; printf '[%s]' "${out%,}"; }

write_status() {
  local enabled=false loaded=false entries=0 dns=false ipb=false dnsb=false
  pfctl -s info 2>/dev/null | grep -q "Status: Enabled" && enabled=true
  pfctl -a "$ANCHOR" -s rules 2>/dev/null | grep -q "<$TABLE>" && anchor_referenced && loaded=true
  entries=$(pfctl -a "$ANCHOR" -t "$TABLE" -T show 2>/dev/null | grep -c .)
  dns_ok && dns=true
  [[ "$IP_BLOCK" == 1 ]] && ipb=true
  [[ "$DNS_BLOCK" == 1 ]] && dnsb=true
  local tmp="$STATUS_FILE.tmp"
  printf '{"version": %s, "ip_block": %s, "dns_block": %s, "enabled": %s, "loaded": %s, "entries": %s, "dns": %s, "proxy": "%s", "nets": %s, "domains": %s, "t": %s}\n' \
    "$VERSION" "$ipb" "$dnsb" "$enabled" "$loaded" "$entries" "$dns" "$PROXY" \
    "$(json_list "$NETS")" "$(json_list "$DOMAINS")" "$(date +%s)" > "$tmp"
  chmod 644 "$tmp" && mv "$tmp" "$STATUS_FILE"
}

apply() {
  if [[ "$IP_BLOCK" == 1 ]]; then ip_on; else ip_off; fi
  if [[ "$DNS_BLOCK" == 1 ]]; then dns_on; else dns_off; fi
  write_status
}

resolves() {  # 系统解析器能否解析出地址（和普通程序走同一条路），最多等 8 秒
  perl -e 'alarm shift; exec @ARGV' 8 dscacheutil -q host -a name "$1" 2>/dev/null | grep -q "_address:"
}

case "${1:-apply}" in
  apply) apply ;;
  status)
    echo "IP 拦截：$([[ $IP_BLOCK == 1 ]] && echo 开 || echo 关)    域名拦截：$([[ $DNS_BLOCK == 1 ]] && echo 开 || echo 关)"
    pfctl -s info 2>/dev/null | grep Status
    echo "--- 主规则集是否引用 com.apple/*"; anchor_referenced && echo "是" || echo "否（IP 拦截不会生效）"
    echo "--- 规则（${ANCHOR}）"; pfctl -a "$ANCHOR" -s rules 2>/dev/null
    echo "--- 拦截地址"; pfctl -a "$ANCHOR" -t "$TABLE" -T show 2>/dev/null
    echo "--- 拦截域名（含所有子域名）"
    for d in $DOMAINS; do
      if grep -qF "$MARK" "$RESOLVER_DIR/$d" 2>/dev/null; then echo "   $d"; else echo "   ${d}（缺失）"; fi
    done ;;
  selftest)
    apply; fail=0
    # 1) IP 拦截：1.1.1.1 和 Anthropic 用的是同一张表、同一条规则，拦得住它就拦得住 Anthropic
    if [[ "$IP_BLOCK" != 1 ]]; then
      echo "IP 拦截：已关闭，跳过"
    elif ! nc -z -G 3 1.1.1.1 443 2>/dev/null; then
      echo "IP 拦截：无法判断（加规则前就连不上 1.1.1.1:443）"; fail=1
    else
      pfctl -a "$ANCHOR" -t "$TABLE" -T add 1.1.1.1 >/dev/null 2>&1
      if nc -z -G 3 1.1.1.1 443 2>/dev/null; then r=1; else r=0; fi
      pfctl -a "$ANCHOR" -t "$TABLE" -T delete 1.1.1.1 >/dev/null 2>&1
      if [[ $r -eq 0 ]]; then echo "IP 拦截：通过"
      else echo "IP 拦截：失败（规则没生效，可能被前面的 anchor 放行了）"; fail=1; fi
    fi
    if [[ "$DNS_BLOCK" != 1 ]]; then
      echo "域名拦截：已关闭，跳过"
    else
      # 2) 本机 DNS 服务在回答「不存在」
      ans=$(dig +time=2 +tries=1 -p "$DNS_PORT" @127.0.0.1 claude.ai 2>/dev/null)
      if grep -q "status: NOERROR" <<<"$ans"; then echo "本机 DNS 服务：异常（返回了地址）"; fail=1
      elif grep -q "status: NXDOMAIN" <<<"$ans"; then echo "本机 DNS 服务：正常（立即回答不存在）"
      else echo "本机 DNS 服务：没有响应（域名解析仍会失败，但要等 30 秒）"; fail=1; fi
      # 3) 每个域名和它的一个子域名都必须解析失败
      bad=""; start=$(date +%s); n=0
      for d in $DOMAINS; do
        for h in "$d" "guard-selftest.$d"; do n=$((n + 1)); resolves "$h" && bad="$bad $h"; done
      done
      took=$(( $(date +%s) - start ))
      if [[ -z "$bad" ]]; then echo "域名拦截：通过（${n} 个域名全部解析失败，用时 ${took} 秒）"
      else echo "域名拦截：失败，仍能解析：$bad"; fail=1; fi
    fi
    # 4) 走代理仍然正常（域名交给代理节点解析）
    code=$(curl -x "$PROXY" --noproxy '' -s -m 10 -o /dev/null -w '%{http_code}' https://api.anthropic.com/ 2>/dev/null)
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then echo "走代理访问 Anthropic：正常（HTTP ${code}）"
    else echo "走代理访问 Anthropic：失败（代理软件没开？${PROXY}）"; fail=1; fi
    [[ $fail -eq 0 ]] && echo "自检全部通过" || { echo "自检有失败项"; exit 3; } ;;
  flush)
    ip_off; dns_off
    rm -f "$STATUS_FILE"; echo "已清空 IP 拦截和域名拦截" ;;
  *) echo "未知命令：$1"; exit 1 ;;
esac
