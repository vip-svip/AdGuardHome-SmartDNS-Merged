#!/system/bin/sh
# MITM 版 snifix 守护：绕过对 GitHub CDN 的 SNI 定向阻断
# 做法：本进程终结客户端 TLS（本地 CA 签的 raw 证书），再用未被封锁的
#       SNI objects.githubusercontent.com 与真服务器握手，HTTP 按 Host 透传。
#       不再做 ClientHello 分片、也不改 SNI——两条路都已实测失效（原因见 snifix_targets.txt）。
# 影响面：仅 snifix_targets.txt 里列出的 IP 的 443 端口，其余流量完全不经过
# 回滚：删本文件 + kill $(pidof snifix) + 撤 4 条 REDIRECT

# service.sh 由 init 拉起，PATH 可能被裁过；这里显式补齐，避免 grep/ping/date 找不到
export PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH

SELF=$0
SDIR=${SELF%/*}
MODDIR=${SDIR%/*}
BIN="$MODDIR/bin/snifix"
TARGETS="$SDIR/snifix_targets.txt"
LOG="/data/adb/agh/snifix.log"
PORT=8443

[ -x "$BIN" ] || exit 0
[ -f "$TARGETS" ] || exit 0

log() { echo "$(date '+%F %T') $1" >> "$LOG" 2>/dev/null; }

# Android 14+（含 SDK 37）默认 route_localnet=0，iptables REDIRECT 到本机地址的包
# 会在进入 INPUT 之前被丢掉，表现为 snifix 一条日志都没有、curl 直接 000。
# procfs 每次开机都会重置，所以这里每次启动都刷一遍。实测踩过：设完要等网络
# 子系统刷新才生效，重启 snifix 进程后立刻正常。
ensure_route_localnet() {
    echo 1 > /proc/sys/net/ipv4/conf/all/route_localnet 2>/dev/null
    echo 1 > /proc/sys/net/ipv4/conf/default/route_localnet 2>/dev/null
    echo 1 > /proc/sys/net/ipv4/conf/lo/route_localnet 2>/dev/null
    for ifc in /proc/sys/net/ipv4/conf/*/route_localnet; do
        echo 1 > "$ifc" 2>/dev/null
    done
}

add_rules() {
    # 注意 || [ -n "$ip" ]：文件最后一行没有换行符时 read 会返回非零并把内容留在 $ip，
    # 少了这个兜底会静默漏掉清单里的最后一条（实测踩过：8 条只上 7 条，守护每 5 秒重试空转）
    while read -r ip _ || [ -n "$ip" ]; do
        case "$ip" in ''|'#'*) continue ;; esac
        iptables -t nat -C OUTPUT -p tcp -d "$ip" --dport 443 -m owner ! --uid-owner 0 -j REDIRECT --to-ports $PORT 2>/dev/null || \
        iptables -t nat -A OUTPUT -p tcp -d "$ip" --dport 443 -m owner ! --uid-owner 0 -j REDIRECT --to-ports $PORT 2>/dev/null
    done < "$TARGETS"
}

del_rules() {
    while read -r ip _ || [ -n "$ip" ]; do
        case "$ip" in ''|'#'*) continue ;; esac
        iptables -t nat -D OUTPUT -p tcp -d "$ip" --dport 443 -m owner ! --uid-owner 0 -j REDIRECT --to-ports $PORT 2>/dev/null
    done < "$TARGETS"
}

count_rules() {
    iptables -t nat -L OUTPUT -n 2>/dev/null | grep -c "redir ports $PORT"
}

# 判存活，两个坑都踩过：
#   1) pidof snifix：Android 17 上抓不到非 /system 路径的进程 → 恒假。
#   2) ps -A -o PID,ARGS | grep bin/snifix：toybox 的 ARGS 列对 argv[0] 只给 comm
#      （进程名），实际输出是「13463 snifix /data/adb/agh/ca」，完整路径根本不出现，
#      同样恒假 → 每 5 秒撤规则 + 重启 → 8443 被占、bind 失败 → REDIRECT 归零。
# 现在直接读 /proc/<pid>/comm：read / [ ] 都是 shell 内建，零 fork，
# 几千个 pid 扫一遍也是毫秒级，且 comm 就是二进制名，不会命中守护脚本自己。
snifix_alive() {
    for _c in /proc/[0-9]*/comm; do
        [ -r "$_c" ] || continue
        read -r _n < "$_c" 2>/dev/null || continue
        [ "$_n" = "snifix" ] && return 0
    done
    return 1
}

# CA 目录（本地 TLS server 用的证书），优先用模块自带的，缺失时用现生成的
CA_DIR="$MODDIR/ca"
[ -f "$CA_DIR/leaf.crt" ] || CA_DIR="/data/adb/agh/ca"

want=$(grep -c '^[0-9]' "$TARGETS" 2>/dev/null)
case "$want" in ''|*[!0-9]*) want=0 ;; esac
[ "$want" -gt 0 ] || exit 0

# 等网络就绪（最多 90 秒），避免开机早期规则先于服务生效
i=0
while [ $i -lt 90 ]; do
    ping -c 1 -W 1 223.5.5.5 >/dev/null 2>&1 && break
    i=$((i+1)); sleep 1
done

log "[snifix] guard start (want=$want)"

ensure_route_localnet
log "[snifix] route_localnet=$(cat /proc/sys/net/ipv4/conf/all/route_localnet 2>/dev/null)"

while true; do
    if ! snifix_alive; then
        # 先撤规则再重启：服务缺席时绝不让目标段变成黑洞
        del_rules
        ensure_route_localnet
        setsid "$BIN" "$CA_DIR" </dev/null >>"$LOG" 2>&1 &
        sleep 2
        if snifix_alive; then
            add_rules
            log "[snifix] up (ca=$CA_DIR), rules=$(count_rules)"
        else
            log "[snifix] start FAILED, rules kept off"
        fi
    else
        c=$(count_rules)
        if [ "$c" -lt "$want" ]; then
            add_rules
            log "[snifix] rules restored $c -> $(count_rules)"
        fi
    fi
    sleep 5
done