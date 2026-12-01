#!/system/bin/sh
# ============================================================
# 直连可达（reach-sync.sh）
# ------------------------------------------------------------
# 作用：把「域名 → 已探测可连的真实 IP」写成 smartdns 的静态
#       address 映射，绕开运营商的 DNS 投毒应答。
#
# 为什么不是代理：
#   这里只改「把域名解析成哪个 IP」，TCP/UDP 全部照旧直连出口，
#   没有隧道、没有中转、没有端口转发。运营商把 223.5.5.5 的应答
#   改成 31.13.92.37（Facebook 段）时，我们把该域名的 A 记录直接
#   钉在实测能连通的真实 IP 上。
#
# 用法：
#   sh reach-sync.sh            按 /data/adb/agh/reach.map 全量重建
#   sh reach-sync.sh --clear    清空映射（关闭开关时用）
#   sh reach-sync.sh --quiet    不输出
# ============================================================
SD=/data/adb/agh/smartdns
CONF_DIR="$SD/etc/smartdns"
MDIR="$CONF_DIR/smartdns.conf"
MAP=/data/adb/agh/reach.map
OUT="$CONF_DIR/reach.conf"
RESTART=/data/adb/agh/scripts/sd-restart.sh
[ -f "$RESTART" ] || RESTART=/data/adb/modules/AdGuardHome/scripts/sd-restart.sh

QUIET=0
CLEAR=0
for a in "$@"; do
    case "$a" in
        --quiet) QUIET=1 ;;
        --clear) CLEAR=1 ;;
    esac
done

say() { [ "$QUIET" = "1" ] || printf '%s\n' "$1"; }

# TCP 443 连通探测：curl 对「TCP 通但证书不匹配」返回 35/51/60/0，
# 对「连不上/超时」返回 7/28。只认前者为可用。
probe() {
    curl -s -k --connect-timeout 3 -o /dev/null "https://$1" >/dev/null 2>&1
    case $? in
        0|35|51|60|92) return 0 ;;
    esac
    return 1
}

# 内置默认映射：这些 IP 都是本机实测能连通的（2026-12 复测）。
# 用户可以在 reach.map 里增删，脚本每次都会重新探活，连不通的自动跳过。
seed_map() {
    [ -f "$MAP" ] && return 0
    cat > "$MAP" <<'MAPEOF'
# ============================================================
# 直连可达映射表
# ------------------------------------------------------------
# 每行：域名 IP1,IP2,...
# 脚本会对每个 IP 做 TCP 443 探活，只把连得通的写进 smartdns。
# 改完在隐私页把「直连可达」关一次再开，或执行：
#   sh /data/adb/agh/scripts/reach-sync.sh
# ============================================================
github.com 20.205.243.166,140.82.112.3,20.27.177.113
api.github.com 20.205.243.166,140.82.112.3
gist.github.com 20.205.243.166,140.82.112.3
codeload.github.com 20.205.243.166,140.82.112.3
github.global.ssl.fastly.net 151.101.1.6,151.101.65.6
raw.githubusercontent.com 185.199.111.133,185.199.108.133,185.199.109.133,185.199.110.133
objects.githubusercontent.com 185.199.111.133,185.199.108.133
gist.githubusercontent.com 185.199.111.133,185.199.108.133
avatars.githubusercontent.com 185.199.111.133,185.199.108.133
MAPEOF
}

gen_body() {
    [ -f "$MAP" ] || return 0
    while read -r dom ips rest; do
        case "$dom" in ''|\#*) continue ;; esac
        case "$dom" in *[!A-Za-z0-9._-]*) continue ;; esac
        [ -n "$ips" ] || continue
        printf '%s\n' "$ips" | tr ',' '\n' | while read -r ip; do
            ip=$(printf '%s' "$ip" | tr -d ' \t\r')
            [ -n "$ip" ] || continue
            case "$ip" in *[!0-9.]*) continue ;; esac
            if probe "$ip"; then
                printf 'address /%s/%s\n' "$dom" "$ip"
            fi
        done
    done < "$MAP"
}

write_out() {
    mkdir -p "$CONF_DIR" 2>/dev/null
    _tmp="$OUT.tmp.$$"
    {
        printf '# 由 reach-sync.sh 自动生成，请勿手改；改动写 %s\n' "$MAP"
        if [ "$CLEAR" = "0" ]; then
            gen_body
        fi
    } > "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }

    _changed=0
    if [ -f "$OUT" ] && cmp -s "$_tmp" "$OUT" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null
    else
        mv -f "$_tmp" "$OUT" 2>/dev/null
        _changed=1
    fi

    # smartdns.conf 只引用一次；被手工删掉了就补回来
    if [ -f "$MDIR" ] && ! grep -q 'reach\.conf' "$MDIR" 2>/dev/null; then
        printf '\n# 直连可达映射（reach-sync.sh 生成）\nconf-file /etc/smartdns/reach.conf\n' >> "$MDIR"
        _changed=1
    fi

    if [ "$_changed" = "1" ] && [ -f "$RESTART" ]; then
        sh "$RESTART" >/dev/null 2>&1
        say "reach: 映射已更新，SmartDNS 已重启"
    else
        say "reach: 映射无变化，未重启"
    fi
    return 0
}

seed_map
write_out
