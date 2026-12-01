#!/system/bin/sh
SCRIPTS_DIR="/data/adb/agh/scripts"
MOD_PATH=${MODPATH:-/data/adb/modules/AdGuardHome}
LAST_LOCALE="INIT"

# 防止重复启动
[ "$(pgrep -f "$0" | wc -l)" -gt 1 ] && exit

DESC_ZH='AdGuardHome http://127.0.0.1:9090 | 账号 root 密码 root | SmartDNS http://127.0.0.1:9091 | 账号 root 密码 root'
DESC_EN='AdGuardHome http://127.0.0.1:9090 | user root pass root | SmartDNS http://127.0.0.1:9091 | user root pass root'
ESC_EN="[20261125] AdGuard Home 20261119 + SmartDNS 48.5-RC1. Focus of this round: running on more phones. (1) ROM/kernel differences are probed instead of assumed: iptables gets -w only when the local xtables accepts it (old 1.4.x rejects -w and the whole chain fails to build); pgrep/netstat/ss/mountpoint/setsid/dirname/basename each fall back to pure-shell or /proc implementations; busybox is looked up on several paths; missing curl only disables the online self-heal; TZ is filled from persist.sys.timezone so logs stop being UTC; non-arm64 devices get an explicit ABIs mismatch message instead of failing silently. (2) Single-instance race fixed: both service.sh and the iptables.sh daemon start AdGuardHome when they cannot find it, so a boot could end up with two instances fighting for the port; both now share the .agh.start.lock mkdir lock (verified: concurrent start still leaves exactly one instance). (3) Startup reliability: AGH restarts after clearing data/sessions.db* when it died on a session-storage timeout; SmartDNS counts as started only when 127.0.0.1:6053 is really listening (a live process that is not listening gets restarted); the filter self-heal now polls the AGH API until it is ready (a first boot used to get 404 while routes were still being registered) and retries a failed refresh. (4) IPv6: with v6_dns=auto, keep is used when the kernel has no ip6tables nat table - dropping v6 DNS makes netd fail to fall back to v4 and breaks resolution machine-wide - and REDIRECT is used when the nat table does exist; drop stays available for people who verified they have working v4 resolvers. (5) The DNS hijack no longer exempts uid 0 wholesale (netd/dnsproxyd runs as uid 0, so that exemption meant the system resolver bypassed AGH); only dnsenc's bootstrap lookups to 180.184.1.1:53 are exempted. Also included: vpn_compat auto/proxy/off, a bundled ABP blocklist (168,574 domains, works offline), encrypted upstreams (DoH/DoH3/DoT/DoQ/DNSCrypt), per-domain routing, restorable uninstall snapshot (AGH 40251 / smartdns 6080 / upstream manager 6081)(6) Boot no longer hangs: the root implementation waits for service.sh to exit before it continues late_start, and the old script did the filter self-heal (up to 9 minutes of curl), the smartdns health check and iptables' pm lookup right on that critical path. service.sh now hands the whole startup off to a detached setsid child and exits in 0 s, then waits for sys.boot_completed=1 plus 12 more seconds before actually starting anything -- measured 62 s cold boot with the module auto-starting afterwards. (8) SNI (TLS/HTTP) filtering built into AdGuard Home (fork snifilter, idea from nora-adblock, author 桉桉): a standalone switch in the dashboard DNS settings page (control/sni/status|set) turns it on; the module script then installs the AGH_SNI NFQUEUE chain on filter OUTPUT (ports 443/8443, queue 7, --queue-bypass fail-open); the TLS ClientHello SNI is matched against the filter lists and blocked connections are reset; shares one blocklist with the DNS layer. Limits: ECH-encrypted SNI and QUIC/HTTP3 are invisible."

write_prop() {
    [ -f "$MOD_PATH/module.prop" ] || return 0
    grep -v '^author=' "$MOD_PATH/module.prop" | grep -v '^description=' > "$MOD_PATH/module.prop.tmp" 2>/dev/null
    {
        cat "$MOD_PATH/module.prop.tmp" 2>/dev/null
        echo "author=$1"
        echo "description=$2"
    } > "$MOD_PATH/module.prop.new" 2>/dev/null
    cat "$MOD_PATH/module.prop.new" > "$MOD_PATH/module.prop" 2>/dev/null
    rm -f "$MOD_PATH/module.prop.tmp" "$MOD_PATH/module.prop.new" 2>/dev/null
    return 0
}

# 语言检测：语言变更时更新模块说明

# --- root 保活：守护/AGH 缺失即拉起（复用本进程，不新增守护进程） ---
echo -1000 > /proc/$$/oom_score_adj 2>/dev/null
# 只在「真正的主守护」存在时才算活着；--v6selftest/--once/--source-only 都是临时进程，不能算
_daemon_pid() {
    for _p in /proc/[0-9]*; do
        _c=$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null) || continue
        case "$_c" in
            *--v6selftest*|*--once*|*--source-only*|*_monitor*) continue ;;
            *scripts/iptables.sh*) echo "${_p#/proc/}"; return 0 ;;
        esac
    done
    return 1
}

# 单实例：只允许一个 ModuleMOD 在跑（否则每次开机多一个，两个循环同时改描述/拉守护）
MM_PIDF=/data/adb/agh/.modulemod.pid
MM_LOCK=/data/adb/agh/.modulemod.lock
# 原子锁：set -C（noclobber）保证并发启动时只有一个能建文件
if ! ( set -C; echo $$ > "$MM_LOCK" ) 2>/dev/null; then
    _lp=$(cat "$MM_LOCK" 2>/dev/null)
    if [ -n "$_lp" ] && [ "$_lp" != "$$" ] && [ -d "/proc/$_lp" ]; then
        echo "[INFO] ModuleMOD 已在运行(pid=$_lp)，本次退出。"
        exit 0
    fi
    rm -f "$MM_LOCK"
    ( set -C; echo $$ > "$MM_LOCK" ) 2>/dev/null || exit 0
fi
echo $$ > "$MM_PIDF"
# 启动即清扫同名的其它实例（历史版本没有锁，可能残留多个）
# 注意：函数必须先定义后调用 —— 原实现把 _sweep_self 定义写在调用之后，
# mksh 每次启动都会打一行 "_sweep_self: not found"，清扫其实从未执行过。
_sweep_self() {
    for _p in /proc/[0-9]*; do
        _pid=${_p#/proc/}
        [ "$_pid" = "$$" ] && continue
        _c=$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null) || continue
        echo "$_c" | grep -q 'ModuleMOD\.sh' && kill -9 "$_pid" 2>/dev/null
    done
}
_sweep_self
trap 'rm -f "$MM_LOCK"' EXIT
_keep_alive() {
    _d=$(_daemon_pid)
    if [ -z "$_d" ]; then
        setsid sh /data/adb/agh/scripts/iptables.sh </dev/null >/dev/null 2>&1 &
    fi
    _a=$(pidof AdGuardHome 2>/dev/null | awk '{print $1}')
    if [ -n "$_a" ]; then
        echo -1000 > /proc/$_a/oom_score_adj 2>/dev/null
    fi
    [ -n "$_d" ] && echo -1000 > /proc/$_d/oom_score_adj 2>/dev/null
}
while true; do
    _keep_alive
    CURRENT_LOCALE=$(getprop persist.sys.locale)
    [ -z "$CURRENT_LOCALE" ] && CURRENT_LOCALE="zh"
    if [ "$LAST_LOCALE" = "INIT" ] || [ "$LAST_LOCALE" != "$CURRENT_LOCALE" ]; then
        case "$CURRENT_LOCALE" in
            zh*) write_prop "vip-svip" "$DESC_ZH" ;;
            *)   write_prop "ChunmengWuhen" "$DESC_EN" ;;
        esac
        LAST_LOCALE="$CURRENT_LOCALE"
    fi
    # 延迟启动
    sleep 5
done