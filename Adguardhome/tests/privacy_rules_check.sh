﻿#!/system/bin/sh
# 隐私页「规则级」校验（设备端）：9 键白名单 + raw 表前移 + IPv6 兜底 + 开关与规则一一对应。
# 用法： sh privacy_rules_check.sh
#        P=http://127.0.0.1:6081 sh privacy_rules_check.sh
# 退出码：0 全过；非 0 = 失败项数。

P=${P:-http://127.0.0.1:6081}
U="$P/cgi-bin/privacy"
CONF=/data/adb/agh/privacy.conf
LOG=/data/adb/agh/privacy_post.log
F=0

ok()  { echo "  [OK]  $*"; }
bad() { echo "  [BAD] $*"; F=$((F+1)); }
post() { curl -s -m 10 -o /dev/null -X POST --data "$1" "$U"; sleep 0.8; }
# $1=命令 $2=表 $3=链
cnt()  { $1 -w 2 -t "$2" -S "$3" 2>/dev/null | grep -c '^-A'; }
# $1=命令 $2=表 $3=链 $4=规则片段
has()  { $1 -w 2 -t "$2" -S "$3" 2>/dev/null | grep -q -E -- "$4"; }
val()  { grep "^$1=" "$CONF" 2>/dev/null | cut -d= -f2; }

echo "== 1. conf 九键 =="
_n=$(grep -c '=' "$CONF" 2>/dev/null)
[ "$_n" = "9" ] && ok "privacy.conf 9 行" || bad "privacy.conf 行数=$_n（应为 9）"
for k in dns vpn ip ntp dhcp smb tcp snmp fuzz; do
    grep -q "^$k=" "$CONF" 2>/dev/null || bad "缺键 $k"
done

echo "== 2. 连点三个开关，每个都落盘 =="
post "dns=0&vpn=1&ip=1&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=0"
[ "$(val vpn)" = "1" ] && ok "第1次 vpn=1" || bad "第1次未落盘（vpn=$(val vpn)）"
post "dns=0&vpn=0&ip=1&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=0"
[ "$(val vpn)" = "0" ] && ok "第2次 vpn=0" || bad "第2次未落盘（vpn=$(val vpn)）"
post "dns=0&vpn=0&ip=0&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=0"
[ "$(val ip)" = "0" ] && ok "第3次 ip=0" || bad "第3次未落盘（ip=$(val ip)）"

echo "== 3. 关掉就不许有对应规则 =="
has iptables filter AGH_PRIV "-p (41|ipv6) -j DROP" && bad "vpn=0 但 filter 仍有 -p 41" || ok "filter 无 -p 41"
has iptables raw AGH_PRIV_RAW "-p (41|ipv6) -j DROP" && bad "vpn=0 但 raw 仍有 -p 41" || ok "raw 无 -p 41"
has iptables filter AGH_PRIV "--dports 3478,3479,5349,5350" && bad "ip=0 但 filter 仍有 STUN 端口" || ok "filter 无 STUN 端口"
has iptables raw AGH_PRIV_RAW "--dports 3478,3479,5349,5350" && bad "ip=0 但 raw 仍有 STUN 端口" || ok "raw 无 STUN 端口"

echo "== 4. 打开 vpn → raw 与 filter 都必须出现协议 41 =="
post "dns=0&vpn=1&ip=0&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=0"
has iptables filter AGH_PRIV "-p (41|ipv6) -j DROP" && ok "filter 有 -p 41" || bad "filter 缺 -p 41"
has iptables raw AGH_PRIV_RAW "-p (41|ipv6) -j DROP" && ok "raw 有 -p 41（前移生效）" || bad "raw 缺 -p 41（防泄露未生效）"
has iptables raw AGH_PRIV "--o lo" && bad "raw 里有 -o lo 放行（会漏包）" || ok "raw 无 -o lo 提前放行"

echo "== 5. raw 链确实挂在 OUTPUT 上 =="
iptables -w 2 -t raw -S OUTPUT 2>/dev/null | grep -q -- '-j AGH_PRIV_RAW' \
    && ok "v4 raw OUTPUT 已挂链" || bad "v4 raw OUTPUT 未挂链"
ip6tables -w 2 -t raw -S OUTPUT 2>/dev/null | grep -q -- '-j AGH_PRIV_RAW' \
    && ok "v6 raw OUTPUT 已挂链" || bad "v6 raw OUTPUT 未挂链"

echo "== 6. IPv6 兜底：v6 filter 必须带全部开关规则 =="
_n6=$(cnt ip6tables filter AGH_PRIV)
[ "$_n6" -ge 8 ] && ok "v6 filter 规则数=$_n6" || bad "v6 filter 规则数=$_n6（兜底不全）"
has ip6tables filter AGH_PRIV "--dport 3544" && ok "v6 有 Teredo 3544" || bad "v6 缺 Teredo 3544"
has ip6tables filter AGH_PRIV "--dport 123" && ok "v6 有 NTP 123" || bad "v6 缺 NTP 123"

echo "== 7. 模糊 IP（fuzz=1） =="
post "dns=0&vpn=0&ip=0&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=1"
has iptables raw AGH_PRIV_RAW "--icmp-type 13" && ok "v4 raw 屏蔽 ICMP 时间戳 13" || bad "v4 raw 缺 icmp 13"
has iptables raw AGH_PRIV_RAW "--icmp-type 17" && ok "v4 raw 屏蔽 ICMP 地址掩码 17" || bad "v4 raw 缺 icmp 17"
has ip6tables raw AGH_PRIV_RAW "icmp-type" && bad "v6 raw 出现 icmp（ICMPv6 无此类型，属无效规则）" || ok "v6 raw 无 ICMPv4 专有类型"
grep -q 'fuzz=1 v6=.* ttl=.* icmp=ok' "$LOG" 2>/dev/null \
    && ok "自报：$(grep 'fuzz=1' "$LOG" | tail -1)" || bad "日志缺 fuzz 分项自报或 icmp 未真生效"
_t=$(grep -c 'WARN' "$LOG" 2>/dev/null)
[ "$_t" = "0" ] && ok "自检无 WARN" || bad "自检有 $_t 条 WARN"

echo "== 8. 幂等：同一份 body 连发两次，不得重复重建 =="
_m1=$(iptables -w 2 -t filter -S AGH_PRIV 2>/dev/null | md5sum)
post "dns=0&vpn=0&ip=0&ntp=1&dhcp=1&smb=1&tcp=1&snmp=1&fuzz=1"
_m2=$(iptables -w 2 -t filter -S AGH_PRIV 2>/dev/null | md5sum)
[ "$_m1" = "$_m2" ] && ok "重复提交未改动规则（内容签名幂等）" || bad "重复提交重建了规则"

echo "== 9. 各链条数快照 =="
echo "    filter=$(cnt iptables filter AGH_PRIV) raw=$(cnt iptables raw AGH_PRIV_RAW) filter6=$(cnt ip6tables filter AGH_PRIV) raw6=$(cnt ip6tables raw AGH_PRIV_RAW)"
grep 'apply sig=' "$LOG" 2>/dev/null | tail -1

echo ""
if [ "$F" = "0" ]; then
    echo "ALL PASSED"
else
    echo "FAILED: $F"
fi
exit "$F"
