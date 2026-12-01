#!/system/bin/sh
# ============================================================
# 直连可达（reach-sync.sh）v2
# ------------------------------------------------------------
# 作用：把「域名 → 已探测可连的真实 IP」写成 AdGuardHome 的 DNS 重写，
#       在 AGH 层直接应答，绕开运营商对上游 DNS 的投毒。
#
# 为什么走 AGH 而不是 smartdns：
#   实测 PJD110 上 smartdns 的 address 静态映射会被 domain-rules 的
#   -nameserver enc 压掉（github.com 仍返回 20.6.7.17、api 返回 .168），
#   注释掉 enc 分流也不生效；而 AGH 的 rewrite 加完立即生效
#   （github.com -> 20.205.243.166，code=200），且不重启任何服务。
#
# 为什么不是代理：
#   只改「域名解析成哪个 IP」，TCP/UDP 全部照旧直连出口。
#   没有隧道、没有中转、没有端口转发。
#
# 用法：
#   sh reach-sync.sh            按 /data/adb/agh/reach.map 全量重建
#   sh reach-sync.sh --clear    清空（关闭开关时用）
#   sh reach-sync.sh --quiet    不输出
# ============================================================
MAP=/data/adb/agh/reach.map
APPLIED=/data/adb/agh/reach.applied
YAML=/data/adb/agh/bin/AdGuardHome.yaml
CONF_PROP=/data/adb/agh/config.prop
SD_CONF=/data/adb/agh/smartdns/etc/smartdns/smartdns.conf
SD_REACH=/data/adb/agh/smartdns/etc/smartdns/reach.conf

QUIET=0
CLEAR=0
for a in "$@"; do
    case "$a" in
        --quiet) QUIET=1 ;;
        --clear) CLEAR=1 ;;
    esac
done
say() { [ "$QUIET" = "1" ] || printf '%s\n' "$1"; }

# ---- AGH 接入参数 ----
AGH_USER=root; AGH_PASS=root
if [ -f "$CONF_PROP" ]; then
    . "$CONF_PROP" 2>/dev/null
    [ -n "$agh_user" ] && AGH_USER="$agh_user"
    [ -n "$agh_pass" ] && AGH_PASS="$agh_pass"
fi
AGH_PORT=$(grep -A4 '^http:' "$YAML" 2>/dev/null | grep -oE ':[0-9]{2,5}' | head -1 | tr -dc '0-9')
[ -n "$AGH_PORT" ] || AGH_PORT=40251
API="http://127.0.0.1:$AGH_PORT/control/rewrite"

api() { curl -s -m 8 -u "$AGH_USER:$AGH_PASS" "$@" 2>/dev/null; }

# ---- 探活 ----
probe() {
    curl -s -k --connect-timeout 3 -o /dev/null "https://$1" >/dev/null 2>&1
    case $? in
        0|35|51|60|92) return 0 ;;
    esac
    return 1
}

seed_map() {
    [ -f "$MAP" ] && return 0
    cat > "$MAP" <<'MAPEOF'
# ============================================================
# 直连可达映射表
# ------------------------------------------------------------
# 每行：域名 IP1,IP2,...
# 脚本会对每个 IP 做 TCP 443 探活，只把连得通的写进 AGH 重写。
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

# ---- 清掉本脚本加过的重写 ----
agh_clear() {
    [ -f "$APPLIED" ] || return 0
    _list=$(api "$API/list")
    while read -r d; do
        [ -n "$d" ] || continue
        printf '%s' "$_list" | tr '}' '\n' | grep -F "\"domain\":\"$d\"" | while IFS= read -r chunk; do
            a=$(printf '%s' "$chunk" | sed -n 's/.*"answer":"\([^"]*\)".*/\1/p')
            [ -n "$a" ] || a=""
            api -X POST "$API/delete" -H 'Content-Type: application/json' \
                -d "{\"domain\":\"$d\",\"answer\":\"$a\"}" >/dev/null
        done
    done < "$APPLIED"
    : > "$APPLIED"
}

agh_add() {
    api -X POST "$API/add" -H 'Content-Type: application/json' \
        -d "{\"domain\":\"$1\",\"answer\":\"$2\"}" >/dev/null
    printf '%s\n' "$1" >> "$APPLIED"
}

# ---- smartdns 侧收尾：不再用 address，避免和 domain-rules 打架 ----
sd_cleanup() {
    mkdir -p "${SD_REACH%/*}" 2>/dev/null
    printf '# 由 reach-sync.sh 生成；v2 起改用 AGH 重写，本文件只作占位\n' > "$SD_REACH" 2>/dev/null
    if [ -f "$SD_CONF" ] && grep -q '^conf-file /etc/smartdns/reach.conf' "$SD_CONF" 2>/dev/null; then
        sed -i 's|^conf-file /etc/smartdns/reach.conf|#conf-file /etc/smartdns/reach.conf|' "$SD_CONF" 2>/dev/null
    fi
}

# ---- 主流程 ----
seed_map
mkdir -p /data/adb/agh 2>/dev/null
[ -f "$APPLIED" ] || : > "$APPLIED"

agh_clear

if [ "$CLEAR" = "0" ] && [ -f "$MAP" ]; then
    while read -r dom ips rest; do
        case "$dom" in ''|\#*) continue ;; esac
        case "$dom" in *[!A-Za-z0-9._*-]*) continue ;; esac
        [ -n "$ips" ] || continue
        printf '%s\n' "$ips" | tr ',' '\n' | while read -r ip; do
            ip=$(printf '%s' "$ip" | tr -d ' \t\r')
            [ -n "$ip" ] || continue
            case "$ip" in *[!0-9.]*) continue ;; esac
            if probe "$ip"; then
                agh_add "$dom" "$ip"
            fi
        done
    done < "$MAP"
fi

sd_cleanup

_n=$(wc -l < "$APPLIED" 2>/dev/null | tr -d ' ')
[ -n "$_n" ] || _n=0
if [ "$CLEAR" = "1" ]; then
    say "reach: 已清空（0 条）"
else
    say "reach: 已写入 $_n 条 AGH 重写"
fi
