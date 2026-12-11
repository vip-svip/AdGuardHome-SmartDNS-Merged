#!/system/bin/sh
SCRIPT_DIR="/data/adb/agh/scripts"
ADGPATH="/data/adb/modules/AdGuardHome"

# ---------------------------------------------------------------
# CPU 架构守卫：模块自带的是 arm64 静态二进制。32 位设备上一跑就是
# "Exec format error"，日志里很难看出原因，所以启动前先判一次并写清楚。
# ---------------------------------------------------------------
ARCH_OK=1
case "$(getprop ro.product.cpu.abi 2>/dev/null)" in
    arm64*|aarch64*) ARCH_OK=1 ;;
    x86*|i386*|i686*) ARCH_OK=0 ;;
    armeabi*|arm*) ARCH_OK=0 ;;
    *) case "$(uname -m 2>/dev/null)" in aarch64|arm64) ARCH_OK=1 ;; *) ARCH_OK=0 ;; esac ;;
esac
AGH_DIR="/data/adb/agh"
# --- perf: 零 fork 存活判定库（pidfile + /proc；实测 0.14ms vs pgrep 59.7ms）---
if [ -f "$AGH_DIR/scripts/lib/alive.sh" ]; then
    . "$AGH_DIR/scripts/lib/alive.sh"
elif [ -f "$(dirname "$0")/lib/alive.sh" ]; then
    . "$(dirname "$0")/lib/alive.sh"
fi
command -v alive_up >/dev/null 2>&1 || echo "[WARN] alive.sh 未加载，判活回退到扫描式" >> "${MAIN_LOG:-/dev/null}" 2>/dev/null
BIN_DIR="$AGH_DIR/bin"
MAIN_LOG="$AGH_DIR/agh.log"
MODULES_DIR="/data/adb/modules"
AGH_MODULE_PROP="/data/adb/modules/AdGuardHome/module.prop"
SD_DIR="$AGH_DIR/smartdns"
SMARTDNS_BIN="$SD_DIR/usr/local/lib/smartdns/smartdns"
SD_CONF="$SD_DIR/etc/smartdns/smartdns.conf"
SD_SERVERS="$SD_DIR/etc/smartdns/servers.conf"
RULES_DIR="$ADGPATH/rules"
SUBS_DIR="$RULES_DIR/subscriptions"
WEBUI_DIR="$SCRIPT_DIR/webui"

if ! command -v curl >/dev/null 2>&1; then
    HAVE_CURL=0
else
    HAVE_CURL=1
fi
log() { echo "$(date '+%F %T') $1" >> "$MAIN_LOG"; }

# ---------------------------------------------------------------
# 紧急开关（诊断用）：touch /data/adb/agh/.no_start 后，本脚本只记一行就退出。
# 用来判断「开机卡住」到底是本模块的启动流程造成的，还是别的原因。
# ---------------------------------------------------------------
if [ -f "$AGH_DIR/.no_start" ]; then
    log "[WARN] 检测到 $AGH_DIR/.no_start，跳过全部启动步骤（诊断模式）。"
    exit 0
fi

# ---------------------------------------------------------------
# 设备兼容层：不同 ROM / root 方案下外部命令的可用性差异
#   pgrep    个别 ROM 的 toybox 里被裁掉了 → 用 /proc 兜底
#   netstat  较新的 toybox 已移除 → 用 ss 或 /proc/net 兜底
#   curl     Android 10+ 一般自带；缺失时相关自愈功能降级
# ---------------------------------------------------------------
if ! command -v pgrep >/dev/null 2>&1; then
    # perf 补丁：原实现每进程 4 次 fork（cat|xargs|echo|grep），实测 1285ms；
    # 且 cmdline 全 NUL 的内核线程会让 xargs 报错、整行 && 短路 → 该进程被静默跳过。
    # 下面这版零 fork（read 是内建），实测 121ms，且不漏判。
    pgrep() {
        _m="$1"; shift
        case "$_m" in
            -P) _pp="$1"
                for _d in /proc/[0-9]*; do
                    _st=""
                    { read -r _st < "$_d/stat"; } 2>/dev/null || continue
                    [ -n "$_st" ] || continue
                    _r=${_st##*') '}
                    set -- $_r
                    [ "$1" = "$_pp" ] && printf '%s\n' "${_d#/proc/}"
                done ;;
            -f) _pat="$1"
                for _d in /proc/[0-9]*; do
                    _cl=""
                    { read -r _cl < "$_d/cmdline"; } 2>/dev/null
                    [ -n "$_cl" ] || continue
                    case "$_cl" in *"$_pat"*) printf '%s\n' "${_d#/proc/}" ;; esac
                done ;;
            *)  _want="$1"
                for _d in /proc/[0-9]*; do
                    _cm=""
                    { read -r _cm < "$_d/comm"; } 2>/dev/null
                    [ "$_cm" = "$_want" ] && printf '%s\n' "${_d#/proc/}"
                done ;;
        esac
    }
fi

# PORT [udp|tcp] → 0 表示本机 127.0.0.1 上有人在听
# PORT [udp|tcp] → 0 表示本机有人在听这个端口（含绑 0.0.0.0 / [::] 的服务）
port_listening() {
    # perf: 直读 /proc/net/{udp,tcp}{,6}，零 fork（原 netstat|grep 约 60ms）
    if command -v alive_port >/dev/null 2>&1; then
        alive_port "$1" "${2:-udp}"
        return $?
    fi
    _port="$1"; _proto="${2:-udp}"
    if command -v netstat >/dev/null 2>&1; then
        case "$_proto" in
            udp) netstat -lun 2>/dev/null | grep -qE "(^|[^0-9.])($_port) " && return 0 ;;
            *)   netstat -ltn 2>/dev/null | grep -qE "(^|[^0-9.])($_port) " && return 0 ;;
        esac
        return 1
    fi
    _hex=$(printf '%04X' "$_port")
    for _f in /proc/net/$_proto /proc/net/${_proto}6; do
        [ -r "$_f" ] || continue
        grep -q ":$_hex " "$_f" 2>/dev/null && return 0
    done
    return 1
}

# ---------------------------------------------------------------
# 设备兼容层（第二批）：
#   mountpoint  部分老 toybox 没有 → 用 /proc/mounts 兜底
#   setsid      极少数 ROM 裁掉 → 退回 nohup + &
#   chroot      缺失时给出明确报错，而不是静默不启动 SmartDNS
# ---------------------------------------------------------------
if ! command -v mountpoint >/dev/null 2>&1; then
    mountpoint() {
        _q=""
        [ "$1" = "-q" ] && { _q=1; shift; }
        grep -qs " $1 " /proc/mounts
    }
fi

if ! command -v dirname >/dev/null 2>&1; then
    dirname() { printf '%s\n' "${1%/*}"; }
fi
if ! command -v basename >/dev/null 2>&1; then
    basename() {
        _s="${1%/}"
        printf '%s\n' "${_s##*/}"
    }
fi

if ! command -v setsid >/dev/null 2>&1; then
    setsid() {
        # 没有 setsid：直接后台（不依赖 nohup —— 少数 ROM 两个都没有）
        "$@" </dev/null >/dev/null 2>&1 &
    }
fi

# ---------------------------------------------------------------
# AGH_BOOT_ASYNC_MARK
# 开机关键路径零负担：root 实现（ksud/magiskd）会等本脚本退出才继续
# late_start，脚本一慢开机就卡。所以这里立刻把整套启动甩到后台，
# 并且等 sys.boot_completed=1 之后再真正干活，避开 dexopt / 低内存高峰。
#   .no_start         -> 只记一行，什么都不起（诊断用）
#   service.sh --run  -> 后台真正执行的那一份
# ---------------------------------------------------------------
if [ "$1" != "--run" ] && [ "$1" != "--conf-sync" ]; then
    log "[INFO] service.sh 转入后台执行（--run），开机关键路径不等待本脚本。"
    setsid sh "$0" --run </dev/null >>"$AGH_DIR/agh-boot.log" 2>&1 &
    exit 0
fi

mkdir -p "$AGH_DIR" 2>/dev/null

# 等系统真正开机完成（最多 180 秒），再让系统喘 12 秒
_w=0
while [ "$_w" -lt 180 ]; do
    [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break
    sleep 1
    _w=$((_w + 1))
done
if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
    log "[INFO] 已等到 sys.boot_completed=1（${_w}s），12 秒后启动 DNS 服务。"
else
    log "[WARN] 等待 sys.boot_completed 超时（${_w}s），仍继续启动 DNS 服务。"
fi
sleep 12

sd_chroot_ok() {
    command -v chroot >/dev/null 2>&1 && return 0
    log "[ERROR] 本机没有 chroot 命令，SmartDNS 无法在容器内运行；请改用其他机型或内置的替代上游。"
    return 1
}

# 系统时区（AGH 没设 TZ 会把日志全写成 UTC）
if [ -z "$TZ" ]; then
    TZ=$(getprop persist.sys.timezone 2>/dev/null)
    [ -n "$TZ" ] || TZ=Asia/Shanghai
    export TZ
fi

# ---------------------------------------------------------------
# 单实例保护：必须用原子操作（mkdir），不能用 pid 文件判重 ——
# 历史实现是「读 pid 文件 → 检查 /proc/<pid> 是否还是 service.sh → 写自己的 pid」，
# 三个阶段之间没有原子性：多个实例在锁文件里是已死 pid 时会同时通过检查、同时继续执行，
# 实测出现过 3 个 service.sh 并存（重复随机端口、重复拉起 smartdns/dnsenc）。
SVC_LOCK_DIR="$AGH_DIR/.service.lock"

if ! mkdir "$SVC_LOCK_DIR" 2>/dev/null; then
    # mkdir 成功与写入 pid 之间有一个极短窗口：此时锁目录存在但 pid 文件还是空的。
    # 旧实现读到空 pid 就当成「残留锁」直接 rm -rf 重抢，导致并发启动的 3 个实例
    # 互相清对方锁、全部继续执行（实测同时存活 3 个）。这里改成先等待持有者写入。
    _old=""
    _try=0
    while [ "$_try" -lt 15 ]; do
        _old=$(cat "$SVC_LOCK_DIR/pid" 2>/dev/null | tr -d ' \n\r')
        [ -n "$_old" ] && break
        sleep 0.2
        _try=$((_try+1))
    done

    if [ -n "$_old" ] && [ "$_old" != "$$" ] && [ -d "/proc/$_old" ] \
       && cat "/proc/$_old/cmdline" 2>/dev/null | xargs -0 echo 2>/dev/null | grep -q 'service.sh'; then
        # 旧版遗留：`pgrep || script &` 会留下 cmdline 仍是 service.sh 的后台子 shell，
        # 它持有常驻子脚本、永远不退出。这种进程没有 service.sh 的直接子进程，
        # 不能当成「正在运行的实例」，否则本次启动会被误拦。
        if [ -n "$(pgrep -P "$_old" 2>/dev/null)" ] || [ "$_old" = "$$" ]; then
            log "service.sh 已在运行（pid $_old），本次退出"
            exit 0
        fi
        log "清理残留的 service.sh 子 shell（pid $_old）"
        kill -9 "$_old" 2>/dev/null
    fi

    # 只有确认「pid 文件为空超过 3 秒」或「持有者进程已死」才清锁重抢。
    rm -rf "$SVC_LOCK_DIR" 2>/dev/null
    if ! mkdir "$SVC_LOCK_DIR" 2>/dev/null; then
        log "抢锁失败（并发启动），本次退出"
        exit 0
    fi
fi
echo "$$" > "$SVC_LOCK_DIR/pid" 2>/dev/null
trap 'rm -rf "$SVC_LOCK_DIR" 2>/dev/null' EXIT INT TERM HUP

# 解锁脚本防篡改保护
find "$ADGPATH" -type f -name "*.sh" -exec chattr -i {} \; 2>/dev/null

# 权限自愈：老版本的包只给 sd-restart.sh / iptables.sh 赋了 755，其余脚本和
# bin/ 下三个二进制靠 unzip 的 umask，某些 KernelSU/Magisk 版本会丢 exec 位
# （真机实测个别脚本装完是 644），表现是「脚本起不来，但面板和日志一切正常」。
# 每次开机无条件补齐。
for _h in "$SCRIPT_DIR"/*.sh; do
    [ -f "$_h" ] && chmod 755 "$_h" 2>/dev/null
done
for _h in "$BIN_DIR"/AdGuardHome "$BIN_DIR"/dnsenc "$BIN_DIR"/snifix; do
    [ -f "$_h" ] && chmod 755 "$_h" 2>/dev/null
done
for _h in "$SCRIPT_DIR"/webui/cgi-bin/*; do
    [ -f "$_h" ] && chmod 755 "$_h" 2>/dev/null
done
chmod 644 "$SCRIPT_DIR"/config.prop "$SCRIPT_DIR"/sni_filter.awk 2>/dev/null

# 开机尽早建 SNI/QUIC 链：原来这一段要等到 AGH 起来、boot_completed+12s 之后才跑，
# 真机 trace 实测 NFQUEUE 拦截在开机后约 70 秒才出现（这段时间 SNI/QUIC 完全不拦）。
# 建链本身不依赖 AGH（--queue-bypass 保证 AGH 不在时直通），所以这里先建一次，
# 后面的「开机确定性重建」只做校验与兜底。
if [ -f "$SCRIPT_DIR/iptables.sh" ]; then
    sh "$SCRIPT_DIR/iptables.sh" --sni-force >/dev/null 2>&1
fi

# MITM 的本地 CA 注入兜底。post-fs-data 阶段 apex（/apex/com.android.conscrypt/cacerts）
# 可能还没挂载完，那一次会安全跳过；这里在 late_start 再补一次，此时 defintely 就绪。
# 幂等：上次已注入成功时只做 label 校验，几乎零开销。
if [ -f "/data/adb/modules/AdGuardHome/post-fs-data.sh" ]; then
    sh "/data/adb/modules/AdGuardHome/post-fs-data.sh" >/dev/null 2>&1
fi

# SNI 拦截转发器（MITM）：把 scripts/snifix_targets.txt 里 185.199.108-111.133
# 的 443 重定向到本地 snifix，由它自己终结客户端 TLS（本地 CA 签的证书），
# 再用没被封的 SNI objects.githubusercontent.com 去和真服务器握手，HTTP 按 Host 透传。
# 不再做分片/改 SNI：分片被中间设备流重组破掉，改 SNI 在 TLS 1.3 下必然 BAD_DECRYPT
# （握手密钥由整条 ClientHello 的 transcript hash 派生）。.215 段刻意不收录，走直连。
# 只影响这份清单里的 IP，其余流量完全不经过；守护在服务缺席时先撤规则，不会断网。
# 停用方式：清空 scripts/snifix_targets.txt，或删掉它 / scripts/snifix.sh。
if [ -f "$SCRIPT_DIR/snifix.sh" ]; then
    setsid sh "$SCRIPT_DIR/snifix.sh" </dev/null >/dev/null 2>&1 &
fi

# 系统语言检测
locale=$(getprop persist.sys.locale)
[ -z "$locale" ] && locale="zh"
case $locale in zh*) lang=zh ;; *) lang=en ;; esac

# hosts 模块检测 —— 只警示，不再中止启动、更不再给别的模块打 remove 标记。
# 旧行为有两个真实危害：①本模块不用 /system/etc/hosts（拦截靠 AGH 自带过滤器），
# 这条检查已无必要；②touch "$module/remove" 会让 KernelSU 在重启后把用户
# 自己的别的模块执行 uninstall.sh 并整目录删除，属于静默破坏用户环境。
# 因此改为：只记录一条提示，启动继续。
found_hosts=""
for module in "$MODULES_DIR"/*; do
  [ -d "$module" ] || continue
  [ "$module" = "$ADGPATH" ] && continue
  if [ -f "$module/system/etc/hosts" ]; then
    found_hosts="$found_hosts $(basename "$module")"
  fi
done
if [ -n "$found_hosts" ]; then
  log "[WARN] 检测到自带 hosts 的模块:$found_hosts —— 本模块使用 AGH 自带本地 hosts 过滤器，不冲突，继续启动。"
fi

agh_running() {
    # perf: pidfile 优先（零 fork），失效才回退一次全扫并回写
    if command -v alive_up >/dev/null 2>&1; then
        alive_up "$AGH_DIR/.agh.pid" 'bin/AdGuardHome' && return 0
    fi
    _ap=$(pidof AdGuardHome 2>/dev/null | awk '{print $1}')
    [ -n "$_ap" ] || return 1
    [ "$(awk '{print $3}' "/proc/$_ap/stat" 2>/dev/null)" = "Z" ] && return 1
    return 0
}
smartdns_running() {
    # perf: 59.7ms -> 0.14ms
    if command -v alive_up >/dev/null 2>&1; then
        alive_up "$AGH_DIR/.smartdns.pid" '/usr/local/lib/smartdns/smartdns'
        return $?
    fi
    pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1
}

# ---------------------------------------------------------------
# DNS 端口分配（仅在 AGH 未运行时——避免重启时把正在用的端口改掉）
#
# 旧实现每次开机随机 30000-65535：与「端口固定 5591 防漂移」的设计目标自相矛盾，
# 端口一变，vpn_dns_sync 注入的 nameserver、dnsenc -listen、面板排查记录全部对不上；
# 而且随机区间与内核临时端口段（32768-60999）重叠，REDIRECT 偶尔会撞上已占用端口。
#
# 现在改成确定性分配：优先 redir_port（默认 5591），被占用才向后顺延探测，
# 20 个候选都不行才退回随机。结果写回 config.prop，下一次开机继续用同一个。
# ---------------------------------------------------------------
if ! agh_running; then
    _want=$(sed -n 's/^redir_port=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null | tail -1)
    case "$_want" in ''|*[!0-9]*) _want=5591 ;; esac
    # 升级/重启瞬间旧 AGH 的 socket 可能还没释放，此时视「端口被占」就会改端口，
    # 真机上踩到过：5591 被占 → 换成 44781 → 面板/书签/vpn_dns_sync 全对不上。
    # 所以先等最多 10 秒让残留 socket 消失；只有当 AGH 进程确实不在、端口仍在听
    # （说明是别的程序占着）才顺延。
    _wait=0
    while [ "$_wait" -lt 10 ] && port_listening "$_want" udp && ! pidof AdGuardHome >/dev/null 2>&1; do
        sleep 1
        _wait=$((_wait + 1))
    done
    _r1=""
    _try=0
    _cand=$_want
    while [ "$_try" -lt 20 ]; do
        if ! port_listening "$_cand" udp; then
            _r1=$_cand
            break
        fi
        _cand=$((_cand + 1))
        _try=$((_try + 1))
    done
    [ -n "$_r1" ] || _r1=$((31000 + RANDOM % 20000))
    sed -i "/^dns:/,/^[^[:space:]]/ s/^\([[:space:]]*port:\) [0-9]*/\1 $_r1/" "$BIN_DIR/AdGuardHome.yaml"
    # 面板端口不做二次改写：原来的 address 替换写在 dns: 范围里，永远匹配不到
    # http: 段的 address，是死代码，已删除（面板端口以 yaml 原值为准）。
    chattr -i "$SCRIPT_DIR/config.prop" 2>/dev/null
    sed -i "s/^redir_port=.*/redir_port=$_r1/" "$SCRIPT_DIR/config.prop"
    # 模块目录那份是升级时的「恢复源」：不同步的话下次升级 customize 会把旧端口
    # 再恢复回来（运行 44781 / 模块 5591 → 一升级端口跳回，nat 链指错端口 DNS 断）
    if [ -f "$ADGPATH/scripts/config.prop" ]; then
        chattr -i "$ADGPATH/scripts/config.prop" 2>/dev/null
        sed -i "s/^redir_port=.*/redir_port=$_r1/" "$ADGPATH/scripts/config.prop" 2>/dev/null
    fi
    [ "$_r1" = "$_want" ] || log "[INFO] DNS 端口 $_want 被占用，改用 $_r1（已写回两处 config.prop）。"
fi

# ---------------------------------------------------------------
# SmartDNS（chroot，AGH 的上游）—— 无论 AGH 是否已在运行，都要确保它在
# ---------------------------------------------------------------
# ---------------------------------------------------------------
# SmartDNS 数据目录保护
# smartdns 的 UI 插件要在 data-dir 下建 smartdns.db。目录不存在或不可写时，
# UI 会把 free_disk_space 报成 0 → is_process_suspended=true →
# 「服务器请求处理已暂停」，所有查询被丢弃（48.5 实测复现）。
# 因此每次启动前都必须把目录建好并交给 nobody(9999)。
# ---------------------------------------------------------------
SD_VARDIR="$SD_DIR/var/lib/smartdns"
SD_VARCACHE="$SD_DIR/var/cache/smartdns"
SD_VARLOG="$SD_DIR/var/log/smartdns"
SD_DB="$SD_VARDIR/smartdns.db"

sd_datadir_guard() {
    mkdir -p "$SD_VARDIR" "$SD_VARCACHE" "$SD_VARLOG" 2>/dev/null
    chown 9999:9999 "$SD_VARDIR" "$SD_VARCACHE" 2>/dev/null
    chmod 755 "$SD_VARDIR" "$SD_VARCACHE" 2>/dev/null
    # 老版本配置还写着 /tmp/smartdns（tmpfs，重启必丢）→ 迁移到持久目录
    if [ -f "$SD_CONF" ] && grep -qE '^[[:space:]]*data-dir[[:space:]]+/tmp/' "$SD_CONF" 2>/dev/null; then
        sed -i "s|^[[:space:]]*data-dir[[:space:]].*|data-dir /var/lib/smartdns|" "$SD_CONF"
        log "已把 SmartDNS data-dir 从 tmpfs 迁移到 /var/lib/smartdns（修「请求处理已暂停」）"
    fi
    # 配置里完全没有 data-dir 时补一行
    if [ -f "$SD_CONF" ] && ! grep -qE '^[[:space:]]*data-dir[[:space:]]' "$SD_CONF" 2>/dev/null; then
        echo "data-dir /var/lib/smartdns" >> "$SD_CONF"
    fi
}

# SmartDNS 起来后确认没有因磁盘守卫被暂停；被暂停就重建目录并重启一次
# 启动后实测 SmartDNS 能否解析；不能就清缓存重启一次（装机/升级后首次启动
# 偶尔会带着旧缓存或旧配置起来，表现为 6053 全挂、手动 sd-restart.sh 才好）。

sd_suspend_guard() {

    if [ "${HAVE_CURL:-1}" != "1" ]; then
        log "[WARN] 本机没有 curl，跳过 SmartDNS 挂起自检（请打开 6080 面板确认磁盘空间）。"
        return 0
    fi
    _bb=""
    for _c in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /system/bin/busybox; do
        [ -x "$_c" ] && { _bb="$_c"; break; }
    done
    [ -n "$_bb" ] || return 0
    _su=$(sed -n 's/^[[:space:]]*sd_user=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null | head -1)
    _sp=$(sed -n 's/^[[:space:]]*sd_pass=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null | head -1)
    [ -n "$_su" ] || _su=root
    [ -n "$_sp" ] || _sp=root
    _json=$(printf '{"username":"%s","password":"%s"}' "$_su" "$_sp")
    _tok=$("$_bb" wget -qO- --post-data="$_json" --header='Content-Type: application/json' http://127.0.0.1:6080/api/auth/login 2>/dev/null | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
    [ -n "$_tok" ] || return 0
    _ov=$("$_bb" wget -qO- --header="Authorization: Bearer $_tok" http://127.0.0.1:6080/api/stats/overview 2>/dev/null)
    case "$_ov" in
    *'"is_process_suspended":true'*|*'"free_disk_space":0'*|*'"database_size":0'*)
        log "[WARN] SmartDNS 数据目录不可用（磁盘守卫/建库失败），修复目录并重启 SmartDNS"
        sd_datadir_guard
        chmod 755 "$SD_VARDIR" "$SD_VARCACHE" 2>/dev/null
        chown 9999:9999 "$SD_VARDIR" "$SD_VARCACHE" 2>/dev/null
        rm -f "$SD_DB-shm" "$SD_DB-wal" 2>/dev/null
        pkill -f '/usr/local/lib/smartdns/smartdns' 2>/dev/null
        _w=0
        while pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1 && [ "$_w" -lt 20 ]; do
            sleep 0.5; _w=$((_w+1))
        done
        start_smartdns
        ;;
    esac
    return 0
}

sd_mounts() {
    mkdir -p "$SD_DIR/dev" "$SD_DIR/proc" "$SD_DIR/sys" "$SD_DIR/tmp" "$SD_DIR/run" 2>/dev/null
    mountpoint -q "$SD_DIR/dev"  || mount --bind /dev  "$SD_DIR/dev"  2>/dev/null
    mountpoint -q "$SD_DIR/proc" || mount --bind /proc "$SD_DIR/proc" 2>/dev/null
    mountpoint -q "$SD_DIR/sys"  || mount --bind /sys  "$SD_DIR/sys"  2>/dev/null
    mountpoint -q "$SD_DIR/tmp"  || mount -t tmpfs -o mode=0777,nosuid,nodev tmpfs "$SD_DIR/tmp" 2>/dev/null
    mountpoint -q "$SD_DIR/run"  || mount -t tmpfs -o mode=0777,nosuid,nodev tmpfs "$SD_DIR/run" 2>/dev/null
}

# ---------------------------------------------------------------
# 本地规则文件守卫：yaml 里引用的 rules/*.txt 若不存在，AGH 每次启动都会报
# chtimes .../filters/xxx.txt: no such file or directory，且该过滤器恒为 0 条。
# 这里只补空文件，不覆盖已有内容（用户自己写规则不会丢）。
# ---------------------------------------------------------------
agh_rules_guard() {
    _rd="$MODULES_DIR/AdGuardHome/rules"
    [ -d "$_rd" ] || return 0
    # 只补 yaml 真正引用的那一个（whitelist_filters -> rules/myallow.txt）。
    # 旧版还会造 反诈.txt / 反诈类.txt / NoAppDownload.txt，但 yaml 里没有任何地方
    # 引用它们，建出来只是三个 0 字节垃圾文件（反诈规则已经写在 yaml 的 user_rules 里）。
    [ -f "$_rd/myallow.txt" ] || : > "$_rd/myallow.txt" 2>/dev/null
    return 0
}

# 6053 是否真的在监听（进程在但没监听 = 假运行，最隐蔽的故障）

sd_listening() {
    port_listening 6053 udp
}

# 当前是否真的有网（主路由表里有默认路由）
# 开机早阶段、飞行模式、没连 Wi-Fi 时都没有 —— 这种时候 ping 域名必然失败，
# 不能据此判定「DNS 坏了」而去重启 SmartDNS、清缓存。
net_up() {
    [ -n "$(ip route show default 2>/dev/null)" ] && return 0
    [ -n "$(ip route show table main default 2>/dev/null)" ] && return 0
    # 极老的 toybox 没有 "ip route show default"
    ip route 2>/dev/null | grep -q '^default ' && return 0
    # vgate/虚拟网关类 ROM 没有 default 路由但有全局 src（OPPO vgate0 实测）
    ip -4 addr show 2>/dev/null | grep -q 'scope global' && return 0
    return 1
}
# ---------------------------------------------------------------
# auto_tune — 开机自适应调优（幂等，可关）
# 由 start_smartdns 在拉起 smartdns 之前调用，config.prop 里 auto_tune=0 关闭。
#
# 为什么调 SmartDNS 而不是 AGH：rr-ttl-* / max-reply-ip-num / speed-check-mode /
# 节点锁定都是 SmartDNS 的参数；AGH 只做缓存和过滤、把查询转给 127.0.0.1:6053。
# 这一层落在模块启动链里，改 SmartDNS 配置，同时把 AGH 缓存一并收紧。
#
# 四件事：
#   1. IPv6 按「实际 HTTP 出站」判定，不用 ping 丢包率
#      （Redmi 13 实测 v6 ping 20/20、28ms、mdev 1.45，但 curl -6 到公网 conn=0、
#       code=000 —— 有地址、ICMP 能到网关，实际出站被断。AAAA 解析出的 v6 地址
#       客户端连不上，就是「网页打不开」的来源。）
#   2. TTL 与返回条数：rr-ttl 600/86400/600、max-reply-ip-num 6
#      （600/86400 让好节点粘得久；6 条给浏览器留可回退候选池，
#       2 条曾经是「只返 1 个 IP」的直接来源，已废弃）
#   3. 网易 42/45 各 ping 8 包，锁丢包最低、RTT 最低那个，写 AUTO-TUNE 标记块
#   4. AGH 缓存收紧：cache_ttl_max 300、cache_optimistic_max_age 10m
#
# 注意：这版 AGH 启动时会重写 yaml（rename ... operation not permitted），
# yaml 不能加 chattr +i，加了就 fatal error、DNS 全断。这里只 chattr -i 不加回。
# ---------------------------------------------------------------
auto_tune() {
    [ -f "$SD_CONF" ] || return 0
    _dr="$SD_DIR/etc/smartdns/domain-rules.conf"
    _yaml="$BIN_DIR/AdGuardHome.yaml"

    # ---- 1) IPv6 实际出站判定（默认关闭，见下）----
    #
    # 2026-12-11：这段默认不再执行。原因是一次真实事故链：
    #   auto_tune 用 `curl -6 https://www.baidu.com` 判定「本机 v6 能不能出站」，
    #   但手机一旦开着任意 VpnService 代理，curl 的流量会进 tun0；绝大多数代理
    #   节点不转发 IPv6，于是 curl -6 必然 000 → 判定「v6 不通」→ 把
    #   force-AAAA-SOA 写成 yes，主动关掉本机可用的 v6 通路。
    #   真机结果：WiFi 拿到 2409:8a44:...（中国移动 v6，实际可用）却被关成 v4-only，
    #   有 v6 优先的站点因此多绕一跳，表现成「装完新包反而变慢/个别站点打不开」。
    # 2026-12-11 二次修正：默认开启（auto_tune_aaaa 未定义即按 1 处理）。
    #   上一版把「curl -6 走 tun0 被判不通」当成理由关掉整段，结果反过来更糟：
    #   ColorOS/OPPO 真机（一加12, vgate0）拿到 2409:8a44:... 全局地址、AGH 照常
    #   下发 AAAA，但 ip -6 route show default 为空、网关 ping6 100% 丢包 —— v6 根本
    #   出不去。Chrome/Quark/Aloha/Quetta 做 Happy Eyeballs 先试 v6，各浏览器回退
    #   策略不同，回退慢的那几个直接卡在 v6 上，表现就是「部分网页只有 Edge 能打开」
    #   （Edge 内核 300ms 并行 v4/v6，回退最快）。
    #   探测方式改为纯链路判定，完全不碰 curl、不受任何 VpnService/tun0 干扰：
    #     v6 默认路由存在 且 该路由的网关 ping6 可达  → v6 真可用 → 下发 AAAA
    #     否则                                        → force-AAAA-SOA yes，只走 v4
    #   config.prop 写 auto_tune_aaaa=0 可强制关闭本段（保持包内静态值）。
    if [ "${auto_tune_aaaa:-1}" != "0" ]; then
        _v6ad=$(ip -6 addr show 2>/dev/null | grep -c 'scope global')
        _aaaa=""
        if [ "$_v6ad" -gt 0 ]; then
            _v6ok=0
            _v6gw=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}' | head -1)
            if [ -n "$_v6gw" ]; then
                # 网关可达才算真通 —— 无默认路由时 AAAA 下发出去等于给客户端埋雷
                ping6 -c 1 -W 2 "$_v6gw" >/dev/null 2>&1 && _v6ok=1
            fi
            if [ "$_v6ok" = "1" ]; then _aaaa=no; else _aaaa=yes; fi
            if [ "$_v6ok" = "1" ]; then
                log "[TUNE] IPv6: 全局地址 $_v6ad 个, 物理网卡出站可用 → force-AAAA-SOA no"
            else
                log "[TUNE] IPv6: 全局地址 $_v6ad 个, 物理网卡出站失败 → force-AAAA-SOA yes（关 AAAA 走 v4）"
            fi
        fi
        if [ -n "$_aaaa" ]; then
            if grep -qE '^[[:space:]]*force-AAAA-SOA' "$SD_CONF"; then
                sed -i "s/^[[:space:]]*force-AAAA-SOA[[:space:]].*/force-AAAA-SOA $_aaaa/" "$SD_CONF"
            else
                echo "force-AAAA-SOA $_aaaa" >> "$SD_CONF"
            fi
        fi
    fi

    # ---- 2) TTL 与返回条数 ----
    _setkv() {
        _k="$1"; _v="$2"
        if grep -qE "^[[:space:]]*$_k[[:space:]]" "$SD_CONF"; then
            sed -i "s/^[[:space:]]*$_k[[:space:]].*/$_k $_v/" "$SD_CONF"
        else
            echo "$_k $_v" >> "$SD_CONF"
        fi
    }
    _setkv rr-ttl-min 600
    _setkv rr-ttl-max 86400
    _setkv rr-ttl-reply-max 600
    _setkv max-reply-ip-num 6
    # 20261218: 原写 259200（3 天），把包内 serve-expired-ttl 600 直接覆盖掉。
    # 过期 3 天的地址拿来应答 = 站点 IP 早迁移、客户端连到死 IP，这是「网站打不开」的经典成因。
    _setkv serve-expired-ttl 600
    # 20261219: server-timeout 1000 → 600。
    #   实测一加12：默认组里 114.114.114.114 完全 ping 不通（3 次全超时），而它在默认组
    #   里参与并发。querylog 里 60/300 条 SERVFAIL 恰好打满 1000ms，每条都是「等那个死上游」。
    #   压到 600 后同一个域名从 1000ms 降到 ≤600ms，且不再拖累后续并发槽位。
    _setkv server-timeout 600
    # 20261219: response-mode 固定 fastest-response。
    #   原 first-ping 的语义是「对每个候选 IP 逐个 tcp:443/ping 测速，第一个通过才返回」，
    #   而境外 IP（Google/Microsoft/Yandex 段）在国内网络下 443 和 ICMP 双不通 ——
    #   于是每个有 AAAA/多 A 的境外域名都要排到超时才降级，querylog 里 845~1106ms 一片。
    #   fastest-response 是「哪个上游先给出有效应答就用哪个」，不等测速，直接拿结果。
    #   实测同机同网：m.weibo.cn 000/8.0s→302/0.13s，game.163.com 2.79s→0.25s，
    #   www.bilibili.com 0.90s→0.11s，连测 5 轮零抖动。
    _setkv response-mode fastest-response
    log "[TUNE] TTL: rr-ttl 600/86400/600, max-reply-ip-num 6, serve-expired-ttl 600, server-timeout 600, response-mode fastest-response"

    # ---- 3) 网易节点测速 ----
    [ -f "$_dr" ] || : > "$_dr"
    awk '
      /^#PHONE-FIX/ { p=1; next }
      p==1 && /^domain-rules \/game\.163\.com\// { p=0; next }
      { p=0; print }
    ' "$_dr" > "$_dr.tmp" 2>/dev/null
    [ -s "$_dr.tmp" ] && cat "$_dr.tmp" > "$_dr"
    rm -f "$_dr.tmp"

    _best=""; _bl=101; _br=99999999; _l42=""; _l45=""
    for _ip in 42.186.160.148 45.253.118.141; do
        _r=$(ping -c 8 -W 1 -q "$_ip" 2>/dev/null)
        _l=$(echo "$_r" | sed -n 's/.*, \([0-9]*\)% packet loss.*/\1/p')
        _t=$(echo "$_r" | sed -n 's/.*= [0-9.]*\/\([0-9.]*\)\/.*/\1/p')
        [ -z "$_l" ] && _l=100
        [ -z "$_t" ] && _t=99999
        case "$_ip" in 42.*) _l42=$_l ;; 45.*) _l45=$_l ;; esac
        _ti=$(echo "$_t" | awk -F. '{printf "%d", $1*1000+$2}')
        [ -z "$_ti" ] && _ti=99999000
        if [ "$_l" -lt "$_bl" ] || { [ "$_l" -eq "$_bl" ] && [ "$_ti" -lt "$_br" ]; }; then
            _bl=$_l; _br=$_ti; _best=$_ip
        fi
    done

    _diff=0
    if [ -n "$_l42" ] && [ -n "$_l45" ]; then
        _diff=$((_l42 - _l45))
        [ "$_diff" -lt 0 ] && _diff=$((-_diff))
    fi
    # 20261211: 原来 if/else 两分支写入完全相同的值，_diff>=20 判断毫无作用（死代码）。
    # tcp:443 必须在列：纯 ping 会让 Google 段（ICMP 全封）从 974ms 恶化到 10s 完全超时。
    _setkv speed-check-mode tcp:443,ping
    log "[TUNE] 测速模式: 两节点丢包差 ${_diff}% → speed-check-mode tcp:443,ping（固定值，不再按差值分支）"

    if [ -n "$_best" ] && [ "$_bl" -lt 100 ]; then
        awk '/^# >>> AUTO-TUNE BEGIN/{s=1; next} /^# <<< AUTO-TUNE END/{s=0; next} !s' "$_dr" > "$_dr.tmp" 2>/dev/null
        [ -s "$_dr.tmp" ] && cat "$_dr.tmp" > "$_dr"
        rm -f "$_dr.tmp"
        {
            echo "# >>> AUTO-TUNE BEGIN (service.sh auto_tune 自动生成，勿手改)"
            echo "# 不再锁定单一 IP：实测 42.186.160.148 有 50% TLS 失败，锁死后无 failover 反而更差"
            echo "# <<< AUTO-TUNE END"
        } >> "$_dr"
        log "[TUNE] 网易测速: 最优 $_best (丢包 ${_bl}%)，已禁用单 IP 锁定（只写说明行，不写 -address）"
    else
        log "[TUNE] 网易测速: 两个节点都不通，跳过锁定"
    fi

    # ---- 4) AGH 缓存 ----
    if [ -f "$_yaml" ]; then
        chattr -i "$_yaml" 2>/dev/null
        sed -i 's/^  cache_ttl_max: .*/  cache_ttl_max: 300/' "$_yaml"
        sed -i 's/^  cache_optimistic_max_age: .*/  cache_optimistic_max_age: 10m/' "$_yaml"
        log "[TUNE] AGH 缓存: cache_ttl_max 300, optimistic_max_age 10m"
    fi
    log "[TUNE] 自适应调优完成"
    return 0
}

start_smartdns() {
    [ -x "$SMARTDNS_BIN" ] || return 1
    smartdns_running && sd_listening && return 0
    if smartdns_running && ! sd_listening; then
        [ "$lang" = "zh" ] && log "[WARN] SmartDNS 进程在但 6053 未监听，重启它。" \
                            || log "[WARN] SmartDNS process alive but not listening on 6053; restarting."
        pkill -9 -f '/usr/local/lib/smartdns/smartdns' 2>/dev/null
        _i=0
        while [ "$_i" -lt 24 ]; do
            pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1 || break
            sleep 0.25; _i=$((_i+1))
        done
        wait_port_free 6053
    fi
    sd_datadir_guard
    # 自适应调优（内联 auto_tune()），config.prop 里 auto_tune=0 可关闭
    _at=$(sed -n 's/^auto_tune=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null | head -1)
    [ -z "$_at" ] && _at=1
    [ "$_at" != "0" ] && auto_tune
    sd_mounts
    rm -f "$SD_DIR"/run/*.pid "$SD_DIR"/var/run/*.pid 2>/dev/null
    sd_chroot_ok || return 1
    setsid chroot "$SD_DIR" /usr/local/lib/smartdns/smartdns </dev/null >/dev/null 2>&1 &
    _i=0
    while [ "$_i" -lt 20 ]; do
        sleep 0.5
        sd_listening && break
        _i=$((_i+1))
    done
    if smartdns_running && sd_listening; then
        [ "$lang" = "zh" ] && log "SmartDNS 启动成功 (chroot, :6053, UI :6080)。" || log "SmartDNS started (chroot, :6053, UI :6080)."
        return 0
    fi
    [ "$lang" = "zh" ] && log "SmartDNS 启动失败（AGH 将回退 fallback DoH）。" || log "SmartDNS failed to start, AGH will use fallback DoH."
    return 1
}

# 保证 servers.conf 存在、smartdns.conf 引用它（老版本升级迁移）
sd_config_guard() {
    [ -f "$SD_CONF" ] || return 0
    if [ ! -f "$SD_SERVERS" ]; then
        mkdir -p "$(dirname "$SD_SERVERS")" 2>/dev/null
        {
            echo "# SmartDNS 上游 DNS 服务器列表（每行一条：server <IP>[:端口]）"
            echo "# 可在 SmartDNS 网页「上游服务器 → 添加上游服务器」里增删"
        } > "$SD_SERVERS"
        # 把 smartdns.conf 里已有的 server 行搬过来
        grep -E '^[[:space:]]*server[[:space:]]' "$SD_CONF" 2>/dev/null | sed 's/^[[:space:]]*//' >> "$SD_SERVERS"
        sed -i '/^[[:space:]]*server[[:space:]]/d' "$SD_CONF" 2>/dev/null
    fi
    if ! grep -q '^[[:space:]]*conf-file[[:space:]].*servers\.conf' "$SD_CONF" 2>/dev/null; then
        # 在 bind 行之后插入（无 bind 则插到文件头）；用 awk，兼容 toybox sed 不支持 0,/re/
        awk -v cf="conf-file /etc/smartdns/servers.conf" '
            BEGIN { done=0; hasbind=0 }
            /^[[:space:]]*bind[[:space:]]/ && done==0 { print; print cf; done=1; hasbind=1; next }
            { print }
            END { if (done==0) print cf }
        ' "$SD_CONF" > "$SD_CONF.new.$$" 2>/dev/null
        if [ -s "$SD_CONF.new.$$" ]; then
            cat "$SD_CONF.new.$$" > "$SD_CONF" 2>/dev/null
        fi
        rm -f "$SD_CONF.new.$$" 2>/dev/null
        # 若文件里原本没有 bind 行，conf-file 落到了末尾；这种情况下保证它存在即可
        grep -q 'servers\.conf' "$SD_CONF" 2>/dev/null || \
            echo "conf-file /etc/smartdns/servers.conf" >> "$SD_CONF"
    fi
    if [ -f "$SD_SERVERS" ]; then
        # 自愈一：把「黏在上一行屁股上」的 6055 拆出来。
        # 旧版合并逻辑在末行无换行的注释后面直接追加，产出形如
        #   # ...由 dnsenc 提供server 127.0.0.1:6055 -group clean -exclude-default-group
        # 这一行整条是注释，clean 通道等于不存在。检测到就重写成两行。
        if grep -qE '^[[:space:]]*#.*[^[:space:]]server[[:space:]]+127[.]0[.]0[.]1:6055' "$SD_SERVERS" 2>/dev/null; then
            mkdir -p "$AGH_DIR/backup" 2>/dev/null
            cp -f "$SD_SERVERS" "$AGH_DIR/backup/servers.conf.pre-unstick-$(date +%Y%m%d-%H%M%S)" 2>/dev/null
            awk '
                /^[[:space:]]*#.*[^[:space:]]server[[:space:]]+127[.]0[.]0[.]1:6055/ {
                    i = index($0, "server 127.0.0.1:6055")
                    if (i > 0) {
                        print substr($0, 1, i - 1)
                        print substr($0, i)
                        next
                    }
                }
                { print }
            ' "$SD_SERVERS" > "$SD_SERVERS.unstick.$$" 2>/dev/null
            if [ -s "$SD_SERVERS.unstick.$$" ]; then
                cat "$SD_SERVERS.unstick.$$" > "$SD_SERVERS" 2>/dev/null
                chmod 644 "$SD_SERVERS" 2>/dev/null
                [ "$lang" = "zh" ] \
                    && log "SmartDNS 上游：已拆开被黏进注释的 6055 行（clean 通道恢复）" \
                    || log "SmartDNS upstream: un-stuck 6055 line from comment (clean channel restored)"
            fi
            rm -f "$SD_SERVERS.unstick.$$" 2>/dev/null
        fi
        # 自愈二：末行无换行就补上，避免下一次任何追加再次黏行。
        if [ -s "$SD_SERVERS" ] && [ -n "$(tail -c 1 "$SD_SERVERS" 2>/dev/null)" ]; then
            printf '\n' >> "$SD_SERVERS" 2>/dev/null
        fi
        # 6055（dnsjson clean 通道）已于 20261210 彻底下线：无进程监听，
        # 留在 servers.conf 里会让每条走 clean 组的查询白等 server-timeout。
        # 这里不再回灌；若文件里还有残留，直接清掉。
        if grep -qE '^[[:space:]]*server[[:space:]]+127[.]0[.]0[.]1:6055([[:space:]]|$)' "$SD_SERVERS" 2>/dev/null; then
            mkdir -p "$AGH_DIR/backup" 2>/dev/null
            _drop26_bk="$AGH_DIR/backup/servers.conf.pre-drop6055-$(date +%Y%m%d-%H%M%S)"
            cp -f "$SD_SERVERS" "$_drop26_bk" 2>/dev/null
            awk '!($0 ~ /^[[:space:]]*server[[:space:]]+127[.]0[.]0[.]1:6055([[:space:]]|$)/)' \
                "$SD_SERVERS" > "$SD_SERVERS.drop26.$$" 2>/dev/null
            if [ -s "$SD_SERVERS.drop26.$$" ]; then
                cat "$SD_SERVERS.drop26.$$" > "$SD_SERVERS" 2>/dev/null
                chmod 644 "$SD_SERVERS" 2>/dev/null
                [ "$lang" = "zh" ] \
                    && log "SmartDNS 上游：已移除死端口 6055（dnsjson 已下线，备份 $_drop26_bk）" \
                    || log "SmartDNS upstream: dropped dead 6055 (dnsjson gone, backup $_drop26_bk)"
            fi
            rm -f "$SD_SERVERS.drop26.$$" 2>/dev/null
        fi
        # 默认组兜底：6055 下线后若默认组为空，所有未点名域名将无上游可用。
        # 判定方式：存在 server 行但不带 -group 选项，才算默认组有上游。
        if ! awk '/^[[:space:]]*server([[:space:]]|$)/ && !/-group/ {found=1} END{exit(found?0:1)}' "$SD_SERVERS" 2>/dev/null; then
            # 20261220: 兜底三条不再带 -no-speed-check（与 servers.conf 保持一致）。
            # 默认组服务的是未点名域名（多为境外站），这些域名下「部分 IP 被定向阻断、
            # 部分 IP 可用」，必须让测速把可用 IP 排前面，否则客户端串行只试第一个 IP
            # 就会卡在被阻断的那个上，表现成「部分网页打不开」。
            printf 'server 223.5.5.5\nserver 223.6.6.6\nserver 119.29.29.29\n' >> "$SD_SERVERS" 2>/dev/null
            [ "$lang" = "zh" ] \
                && log "SmartDNS 上游：默认组为空，已补 223.5.5.5/223.6.6.6/119.29.29.29（保留测速排序）" \
                || log "SmartDNS upstream: default group empty, restored 3 plain upstreams (speed-check kept)"
        fi
    fi

    # 废弃死端口清理：15354 是旧版 dnsenc 的固定端口。20261214 起加密上游
    # 由 encrypted.conf + enc-servers.conf 动态生成，15354 不再有任何进程监听。
    # 它留在 servers.conf 的默认组里时，每条冷解析都要等满 server-timeout
    # （默认 1000ms，真机实测触发多次重试），典型表现就是「网页打开慢、首屏卡」。
    # 这一步幂等，且不看版本号 —— 只要文件里还有就删，删前留备份。
    if [ -f "$SD_SERVERS" ] && grep -qE '^[[:space:]]*server(-udp|-tcp)?[[:space:]]+(127[.]0[.]0[.]1:)?15354([[:space:]]|$)' "$SD_SERVERS" 2>/dev/null; then
        mkdir -p "$AGH_DIR/backup" 2>/dev/null
        _drop_bk="$AGH_DIR/backup/servers.conf.pre-drop15354-$(date +%Y%m%d-%H%M%S)"
        cp -f "$SD_SERVERS" "$_drop_bk" 2>/dev/null
        awk '!($0 ~ /^[[:space:]]*server(-udp|-tcp)?[[:space:]]+(127[.]0[.]0[.]1:)?15354([[:space:]]|$)/)' \
            "$SD_SERVERS" > "$SD_SERVERS.drop.$$" 2>/dev/null
        if [ -s "$SD_SERVERS.drop.$$" ]; then
            cat "$SD_SERVERS.drop.$$" > "$SD_SERVERS" 2>/dev/null
            chmod 644 "$SD_SERVERS" 2>/dev/null
            [ "$lang" = "zh" ] \
                && log "SmartDNS 上游：已移除废弃死端口 15354（每条解析少等 1s 超时，备份 $_drop_bk）" \
                || log "SmartDNS upstream: dropped dead port 15354 (saves one 1s timeout per query, backup $_drop_bk)"
        fi
        rm -f "$SD_SERVERS.drop.$$" 2>/dev/null
    fi
}
# ---------------------------------------------------------------
# 配置版本同步
#
# customize.sh 只在「安装」时跑。而模块文件被手动替换、或升级流程没走完时，
# 运行目录的 smartdns.conf 会一直停在旧版本 —— 而 response-mode /
# speed-check-mode / max-reply-ip-num / rr-ttl-* / serve-expired-* /
# server-timeout / smartdns-ui.ip 全在这一个文件里，结果就是「模块版本号涨了，
# 参数一个没变」。真机表现：设备一直跑 fastest-ip + rr-ttl-reply-max 60。
#
# 用 module.prop 的 version 做闸门：正常升级时 customize.sh 已经同步并写好版本，
# 这里直接跳过；只有版本对不上（=运行目录落后于模块包）才重做一次。
# 合并规则与 customize.sh 保持一致：包内模板当骨架，用户独有的指令追加。
# ---------------------------------------------------------------
SD_CONF_VER="$SD_DIR/etc/smartdns/.conf_version"

sd_conf_version_sync() {
    # 先清历史遗留的重复 conf-file（旧合并逻辑把用户那几行又追加了一遍，
    # 结果 servers.conf / adblock.conf 在同一个进程里被加载两遍）。
    # 这一步不看版本，每次进函数都做，幂等。
    if [ -s "$SD_CONF" ]; then
        _dd="$SD_DIR/etc/smartdns/.dedup.tmp"
        awk '
            /^[[:space:]]*#/ || NF == 0 { print; next }
            $1 == "conf-file" {
                p = $2
                if (p != "" && (p in seen)) next
                if (p != "") seen[p] = 1
                print; next
            }
            { print }
        ' "$SD_CONF" > "$_dd" 2>/dev/null
        if [ -s "$_dd" ] && ! cmp -s "$_dd" "$SD_CONF" 2>/dev/null; then
            cp -f "$_dd" "$SD_CONF" 2>/dev/null
            chmod 644 "$SD_CONF" 2>/dev/null
            [ "$lang" = "zh" ] && log "SmartDNS 主配置：已清掉重复的 conf-file 行" \
                || log "SmartDNS config: removed duplicated conf-file lines"
        fi
        rm -f "$_dd" 2>/dev/null
    fi

    _modver=$(sed -n 's/^version=//p' "$AGH_MODULE_PROP" 2>/dev/null | head -1 | tr -d '[:space:]')
    [ -n "$_modver" ] || return 0
    _tpl="$SD_DIR/etc/smartdns/smartdns.conf.template"
    [ -s "$_tpl" ] || return 0
    _cur=$(cat "$SD_CONF_VER" 2>/dev/null | tr -d '[:space:]')
    [ "$_cur" = "$_modver" ] && return 0
    [ -s "$SD_CONF" ] || return 0

    _ts=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$AGH_DIR/backup" 2>/dev/null
    cp -f "$SD_CONF" "$AGH_DIR/backup/smartdns.conf.pre-ver-$_ts" 2>/dev/null

    _keys="$SD_DIR/etc/smartdns/.tplkeys.tmp"
    _out="$SD_DIR/etc/smartdns/.ver.merged.tmp"
    awk '!/^[[:space:]]*#/ && NF { print $1 }' "$_tpl" 2>/dev/null | sort -u > "$_keys"
    cp -f "$_tpl" "$_out" 2>/dev/null
    awk -v kf="$_keys" -v tplf="$_tpl" '
        BEGIN {
            split("conf-file nameserver server domain-set domain-rule address-nameserver client-rules", a, " ")
            for (i in a) multi[a[i]] = 1
            while ((getline k < kf) > 0) if (k != "") have[k] = 1
            # 模板已引用的 conf-file 目标文件记下来，用户侧同路径的不能再追加，
            # 否则每升一版就多一组 conf-file，servers/adblock 被加载两遍。
            while ((getline tl < tplf) > 0) {
                if (tl ~ /^[[:space:]]*#/) continue
                n = split(tl, tf, /[[:space:]]+/)
                if (tf[1] != "conf-file") continue
                for (j = 2; j <= n; j++) if (tf[j] != "") { cfl[tf[j]] = 1; break }
            }
        }
        /^[[:space:]]*#/ { next }
        NF == 0 { next }
        $1 == "conf-file" {
            p = $2
            if (p != "") {
                if (p in cfl) next
                cfl[p] = 1
            }
            print
            next
        }
        { if (($1 in multi) || !($1 in have)) print }
    ' "$SD_CONF" 2>/dev/null >> "$_out"
    if [ -s "$_out" ]; then
        cat "$_out" > "$SD_CONF" 2>/dev/null
        chmod 644 "$SD_CONF" 2>/dev/null
        echo "$_modver" > "$SD_CONF_VER" 2>/dev/null
        [ "$lang" = "zh" ] \
            && log "SmartDNS 配置已按模块版本 $_modver 重新同步（旧文件备份到 backup/smartdns.conf.pre-ver-$_ts）。" \
            || log "SmartDNS config re-synced for module version $_modver (old copy saved to backup/smartdns.conf.pre-ver-$_ts)."
    fi
    rm -f "$_keys" "$_out" 2>/dev/null
    return 0
}

# 手工入口：只做一次配置版本对齐然后退出，不启停任何服务。
# 排障时用：`sh /data/adb/agh/scripts/service.sh --conf-sync`，或模块目录那份同名脚本。
if [ "$1" = "--conf-sync" ]; then
    sd_conf_version_sync
    cat "$SD_CONF_VER" 2>/dev/null
    exit 0
fi
# ---------------------------------------------------------------
# 加密上游（DoH / DoH3 / DoT / DoQ / DNSCrypt）
# smartdns 构建没编译 TLS，所以由 dnsenc 在 127.0.0.1:6054 把加密 DNS
# 转成本地普通 DNS，smartdns 再当普通上游用。
# ---------------------------------------------------------------
SD_ENC="$SD_DIR/etc/smartdns/encrypted.conf"
SD_ENC_SRV="$SD_DIR/etc/smartdns/enc-servers.conf"
SD_RULES="$SD_DIR/etc/smartdns/domain-rules.conf"
DNSENC_BIN="$BIN_DIR/dnsenc"
DNSENC_PORT=6054
# dnsenc 解析 DoH/DoT 主机名用的明文 bootstrap。必须挑一个「系统 DNS 不会用」的地址，
# 否则 nat 链给它的豁免会把 netd 的查询一起放过去（系统 DNS 里出现过 223.5.5.5 就是这个坑）。
DNSENC_BOOTSTRAP="119.28.28.28:53"

dnsenc_running() {
    if command -v alive_up >/dev/null 2>&1; then
        alive_up "$AGH_DIR/.dnsenc.pid" "$DNSENC_BIN"
        return $?
    fi
    pgrep -f "$DNSENC_BIN" >/dev/null 2>&1
}

# 等端口真正释放（pkill 之后内核回收 UDP 端口有延迟）
wait_port_free() {
    _p="$1"; _i=0
    while [ "$_i" -lt 12 ]; do
        if ! port_listening "$_p" udp; then
            return 0
        fi
        sleep 0.5; _i=$((_i+1))
    done
    return 0
}

stop_dnsenc() {
    pkill -9 -f "$DNSENC_BIN" 2>/dev/null
    _i=0
    while [ "$_i" -lt 20 ]; do
        dnsenc_running || break
        sleep 0.25; _i=$((_i+1))
    done
    wait_port_free "$DNSENC_PORT"
}

enc_count() {
    [ -f "$SD_ENC" ] || { echo 0; return; }
    n=$(grep -vE '^[[:space:]]*(#|$)' "$SD_ENC" 2>/dev/null | grep -c . 2>/dev/null)
    [ -n "$n" ] || n=0
    echo "$n"
}

# 加密上游单独成组 enc，并且从默认组排除：
# 只有 domain-rules.conf 里写 -nameserver enc 的域名才走加密，其余域名不额外等 DoH。
sd_enc_guard() {
    mkdir -p "$(dirname "$SD_ENC_SRV")" 2>/dev/null
    n=$(enc_count)
    {
        echo "# 由 service.sh / 管理页自动生成，请勿手改。"
        if [ "$n" -gt 0 ]; then
            echo "server 127.0.0.1:$DNSENC_PORT -group enc -exclude-default-group"
        fi
    } > "$SD_ENC_SRV" 2>/dev/null
    if [ -f "$SD_CONF" ] && ! grep -q 'enc-servers\.conf' "$SD_CONF" 2>/dev/null; then
        echo "conf-file /etc/smartdns/enc-servers.conf" >> "$SD_CONF"
    fi
    if [ -f "$SD_CONF" ] && ! grep -q 'domain-rules\.conf' "$SD_CONF" 2>/dev/null; then
        echo "conf-file /etc/smartdns/domain-rules.conf" >> "$SD_CONF"
    fi
    # 没有可用加密上游时，把指向 enc 组的分流规则注释掉，避免引用不存在的组
    if [ -f "$SD_RULES" ]; then
        # 自愈：历史 sed 守卫没锚定行尾，会把文档示例行（含 →）误取消注释；
        # 那种行不是合法规则，smartdns 载入时会直接报错。这里统一重新注释。
        sed -i "/^[[:space:]]*domain-rules .*→/s/^/#/" "$SD_RULES" 2>/dev/null
        if [ "$n" -gt 0 ]; then
            sed -i "s/^#[[:space:]]*\(domain-rules \/[^/]*\/ -nameserver enc\)$/\1/" "$SD_RULES" 2>/dev/null
        else
            sed -i "s/^\(domain-rules \/[^/]*\/ -nameserver enc\)$/#\1/" "$SD_RULES" 2>/dev/null
        fi
    fi
}

start_dnsenc() {
    [ -x "$DNSENC_BIN" ] || return 1
    [ "$(enc_count)" -gt 0 ] || return 1
    dnsenc_running && return 0
    # 端口被残留实例占着（bind 会失败）→ 先清干净
    wait_port_free "$DNSENC_PORT"
    SSL_CERT_DIR=/system/etc/security/cacerts/ setsid "$DNSENC_BIN" \
        -listen "127.0.0.1:$DNSENC_PORT" -conf "$SD_ENC" \
        -bootstrap "$DNSENC_BOOTSTRAP" \
        </dev/null >> "$AGH_DIR/dnsenc.log" 2>&1 &
    _i=0
    while [ "$_i" -lt 10 ]; do
        port_listening "$DNSENC_PORT" udp && break
        sleep 0.5; _i=$((_i+1))
    done
    if dnsenc_running; then
        [ "$lang" = "zh" ] && log "加密上游转发生效（$(enc_count) 条 → 127.0.0.1:$DNSENC_PORT）。" || log "Encrypted upstream bridge up ($(enc_count) entries -> :$DNSENC_PORT)."
        return 0
    fi
    [ "$lang" = "zh" ] && log "加密上游转发启动失败，检查 $SD_ENC 写法。" || log "dnsenc failed to start, check $SD_ENC."
    return 1
}

# 先修目录（权限/属主/data-dir 迁移），再谈启动；smartdns 已在跑时这条同样要执行，
# 否则「目录不可写」这类状态永远修不回来。
sd_datadir_guard
sd_config_guard
sd_conf_version_sync
sd_enc_guard
start_dnsenc
start_smartdns
sd_suspend_guard
# v6 auto 的实网自检（内核无 ip6tables nat 表时判断该 drop 还是 keep）
if [ -f "$SCRIPT_DIR/iptables.sh" ]; then
    sh "$SCRIPT_DIR/iptables.sh" --v6selftest >/dev/null 2>&1 &
fi

# ---------------------------------------------------------------
# 规则目录守护：所有规则文件（内置 + 我添加的 + 网络订阅下载的）都真实存放在
# 模块根目录 rules/ 下，数据目录里对应路径是软链接，供 AGH 读写。
# ---------------------------------------------------------------
mkdir -p "$RULES_DIR" "$SUBS_DIR" 2>/dev/null
# 白名单文件缺失时从备份恢复（原内置的 iptables-DROP规则.txt 已在 v19 移除）
if [ ! -f "$RULES_DIR/myallow.txt" ] && [ -f "$AGH_DIR/backup/rules/myallow.txt" ]; then
    cp -f "$AGH_DIR/backup/rules/myallow.txt" "$RULES_DIR/myallow.txt" 2>/dev/null
fi
# 旧版本留下的 iptables 加固链清理（v19 起该功能已移除）
for ch in AGH_HARDEN AGH_HARDEN6; do
    case "$ch" in
        *6) ipt="ip6tables" ;;
        *)  ipt="iptables" ;;
    esac
    while $ipt -w 2 -t filter -D OUTPUT -j "$ch" 2>/dev/null; do :; done
    $ipt -w 2 -t filter -F "$ch" 2>/dev/null
    $ipt -w 2 -t filter -X "$ch" 2>/dev/null
done

link_rules_dirs() {
    for pair in "$BIN_DIR/data/userfilters:$RULES_DIR" "$BIN_DIR/data/filters:$SUBS_DIR"; do
        dst=${pair%:*}
        src=${pair#*:}
        [ -d "$src" ] || mkdir -p "$src" 2>/dev/null
        if [ -d "$dst" ] && [ ! -L "$dst" ]; then
            for f in "$dst"/*; do
                [ -f "$f" ] || continue
                b=$(basename "$f")
                [ -f "$src/$b" ] || cp -f "$f" "$src/$b" 2>/dev/null
            done
            rm -rf "$dst"
        fi
        [ -L "$dst" ] && rm -f "$dst"
        ln -sfn "$src" "$dst" 2>/dev/null
    done
}
mkdir -p "$BIN_DIR/data" 2>/dev/null
link_rules_dirs

export SSL_CERT_DIR="/system/etc/security/cacerts/"

# ---------------------------------------------------------------
# 上游服务器管理小服务（SmartDNS 侧栏「Upstream Manage」页面）
# busybox httpd + CGI：监听 0.0.0.0:6081，手机从局域网 IP 打开面板时
# 页面 fetch 的 hostname:6081 才能连上（只绑 127.0.0.1 会 Failed to fetch）。
# ---------------------------------------------------------------
find_busybox() {
    for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox \
             /system/xbin/busybox /system/bin/busybox /data/adb/bin/busybox; do
        [ -x "$b" ] && { echo "$b"; return 0; }
    done
    return 1
}

start_webui() {
    [ -d "$WEBUI_DIR/cgi-bin" ] || return 0
    # 自愈：模块目录里有、运行目录里没有的 CGI 补过来，并统一给执行权限。
    # 历史 bug：升级 / 旧安装只带了 upstream，certs/scripts/mitm/apps 缺失，
    # 前端请求直接 404（表现为「证书界面读取证书失败」「脚本页空列表」）。
    _modcgi="$ADGPATH/scripts/webui/cgi-bin"
    if [ -d "$_modcgi" ]; then
        for _c in "$_modcgi"/*; do
            [ -f "$_c" ] || continue
            _n=${_c##*/}
            if [ ! -f "$WEBUI_DIR/cgi-bin/$_n" ]; then
                cp -f "$_c" "$WEBUI_DIR/cgi-bin/$_n" 2>/dev/null
                log "webui: 补装缺失 CGI $_n"
            fi
        done
    fi
    chmod 755 "$WEBUI_DIR/cgi-bin"/* 2>/dev/null
    pgrep -f 'httpd -p 0.0.0.0:6081' >/dev/null 2>&1 && return 0
    # 老版本可能还绑着 127.0.0.1:6081，先停掉再换监听地址
    pkill -f 'httpd -p 127.0.0.1:6081' 2>/dev/null
    sleep 1
    BB=$(find_busybox)
    if [ -z "$BB" ]; then
        [ "$lang" = "zh" ] && log "未找到 busybox，上游服务器管理页不可用（可用 sd-restart.sh 手动管理）。" || log "busybox not found, upstream manager disabled."
        return 0
    fi
    "$BB" httpd -p 0.0.0.0:6081 -h "$WEBUI_DIR" </dev/null >/dev/null 2>&1
    return 0
}
start_webui

# 6081 管理面缓存预热：scripts/apps/certs/mitm 的列表响应冷算要 0.3~1.6s，
# 首访时前端会先渲染空态再填充（看起来像「刷新后先是空的」）。
# 这里开机后台各打一次强制重建，页面首访就是直接命中缓存。
(
    sleep 3
    curl -s -m 10 -o /dev/null "http://127.0.0.1:6081/cgi-bin/privacy?sync=1" 2>/dev/null
    for _c in scripts apps certs mitm; do
        curl -s -m 15 -o /dev/null "http://127.0.0.1:6081/cgi-bin/$_c?rebuild=1" 2>/dev/null
    done
) >/dev/null 2>&1 &

# ---------------------------------------------------------------
# 过滤器自愈：全新安装 / 升级后 rules/subscriptions 被清空时，AGH 不会主动
# 重新下载（要等 filters_update_interval 到期），表现是「装了模块但广告照样弹」。
# 这里在「所有过滤器 rules_count 全为 0」时用本地 API 触发一次刷新。
# 凭据取 scripts/config.prop 的 agh_user / agh_pass（默认 root/root）。
# ---------------------------------------------------------------
# 启动后做一次端到端健康检查：系统解析 → 劫持 → AGH → SmartDNS。
# 装机/升级后首次启动曾出现「SmartDNS 带着旧配置起来、6053 全挂」，
# 表现为整机解析失败、手动 sd-restart.sh 才好。这里实测一次，失败就清缓存重启。

# ---------------------------------------------------------------
# AGH API 端口与凭据：yaml 里的 http.address 端口才是真的（dns.port 是 DNS 端口，
# 两者不同）；账号密码优先用 config.prop 的 agh_user / agh_pass。
# ---------------------------------------------------------------
agh_api_port() {
    _ap=$(awk '/^http:/{f=1;next} f&&/^[^[:space:]]/{exit} f&&/^[[:space:]]*address:/{print $2;exit}' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null | sed 's/.*://')
    case "$_ap" in ''|*[!0-9]*) _ap=40251 ;; esac
    printf '%s' "$_ap"
}
agh_api_user() { printf '%s' "${agh_user:-root}"; }
agh_api_pass() { printf '%s' "${agh_pass:-root}"; }

sd_health_guard() {
    if ! net_up; then
        [ "$lang" = "zh" ] && log "[INFO] 当前没有默认路由（未联网 / 飞行模式），跳过 DNS 健康检查。" \
                            || log "[INFO] No default route yet (offline or airplane mode); skipping the DNS health check."
        return 0
    fi
    _try=0
    while [ "$_try" -lt 2 ]; do
        # 首先确认 6053 真的在听（ping 可能被 AGH 缓存骗过，端口不会说谎）
        if sd_listening && ping -c 1 -W 3 www.baidu.com >/dev/null 2>&1; then
            return 0
        fi
        # 中途断网（换 Wi-Fi / 蜂窝掉线）就别再重启 SmartDNS 了
        if ! net_up; then
            [ "$lang" = "zh" ] && log "[INFO] DNS 健康检查期间网络断开，跳过重启。" \
                                || log "[INFO] Network went away during the DNS health check; skipping restart."
            return 0
        fi
        _try=$((_try + 1))
        [ "$lang" = "zh" ] && log "[WARN] 启动后 DNS 解析失败（第 $_try 次），清 SmartDNS 缓存并重启。" \
                            || log "[WARN] DNS resolution failed right after boot (try $_try); clearing SmartDNS cache and restarting."
        pkill -9 -f '/usr/local/lib/smartdns/smartdns' 2>/dev/null
        rm -f "$SD_DIR"/var/lib/smartdns/smartdns.db-wal \
              "$SD_DIR"/var/lib/smartdns/smartdns.db-shm \
              "$SD_DIR"/run/*.pid "$SD_DIR"/var/run/*.pid 2>/dev/null
        _i=0
        while [ "$_i" -lt 24 ]; do
            pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1 || break
            sleep 0.25; _i=$((_i+1))
        done
        wait_port_free 6053
        start_smartdns
        sleep 2
    done
    [ "$lang" = "zh" ] && log "[WARN] DNS 仍不通，请检查上游 / 网络。" \
                        || log "[WARN] DNS still failing; check the upstreams and the network."
    return 0
}

agh_filter_heal() {

    if ! net_up; then
        [ "$lang" = "zh" ] && log "[INFO] 当前没有默认路由（未联网），跳过过滤器自愈，等下次联网后再补。" \
                            || log "[INFO] No default route yet; skipping the filter self-heal until the network is back."
        return 0
    fi

    if [ "${HAVE_CURL:-1}" != "1" ]; then
        log "[WARN] 本机没有 curl，跳过过滤器自愈（请手动在 6081/80 管理页刷新）。"
        return 0
    fi
    command -v curl >/dev/null 2>&1 || return 0
    _port=$(awk '/^http:/{f=1;next} f&&/^[^[:space:]]/{exit} f&&/^[[:space:]]*address:/{print $2;exit}' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null)
    _port=${_port##*:}
    [ -n "$_port" ] || _port=40251
    _u=$(sed -n 's/^[[:space:]]*agh_user=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null)
    _p=$(sed -n 's/^[[:space:]]*agh_pass=//p' "$SCRIPT_DIR/config.prop" 2>/dev/null)
    [ -n "$_u" ] || _u=root
    [ -n "$_p" ] || _p=root
    _ck="/data/local/tmp/.agh_ck.$$"
    # AGH 刚起来时 /control/* 路由可能还没注册完（首次启动实测返回
    # "404 page not found"，随后让整个自愈流程空转），所以这里轮询到登录成功。
    _lc=""
    _i=0
    while [ "$_i" -lt 20 ]; do
        _lc=$(curl -s -m 6 -o /dev/null -w '%{http_code}' -c "$_ck" \
              -H "Content-Type: application/json" \
              -d "{\"name\":\"$_u\",\"password\":\"$_p\"}" \
              "http://127.0.0.1:$_port/control/login" 2>/dev/null)
        [ "$_lc" = "200" ] && break
        _i=$((_i + 1))
        sleep 1
    done
    if [ "$_lc" != "200" ]; then
        rm -f "$_ck"
        [ "$lang" = "zh" ] && log "[WARN] 无法登录 AGH API（HTTP ${_lc:-none}，改 config.prop 的 agh_user/agh_pass），跳过过滤器自愈。" \
                           || log "[WARN] AGH API login failed (HTTP ${_lc:-none}); set agh_user/agh_pass in config.prop to enable filter self-heal."
        return 0
    fi
    # 模块自带的拦截列表：没注册就先注册（不联网也能生效，装完立刻有拦截）
    _st=$(curl -s -m 15 -b "$_ck" "http://127.0.0.1:$_port/control/filtering/status" 2>/dev/null)
    _bl="$ADGPATH/rules/拦截列表.txt"
    if [ -f "$_bl" ] && ! printf '%s' "$_st" | grep -q '拦截列表\.txt'; then
        curl -s -m 120 -b "$_ck" -H "Content-Type: application/json" \
             -d "{\"data\":{\"name\":\"内置拦截列表\",\"url\":\"$_bl\",\"enabled\":true},\"url\":\"$_bl\",\"whitelist\":false}" \
             "http://127.0.0.1:$_port/control/filtering/add_url" >/dev/null 2>&1
        [ "$lang" = "zh" ] && log "已注册模块内置拦截列表：$_bl" \
                           || log "Registered the bundled blocklist: $_bl"
        _st=$(curl -s -m 15 -b "$_ck" "http://127.0.0.1:$_port/control/filtering/status" 2>/dev/null)
    fi
    # 模块内置的本地过滤器（OPPO 实测同款）：没注册就自动补注册
    # 色情网站/水印/反诈三件套/NoAppDownload/adaway/antiadblock
    for _bf in 色情网站.txt 水印.txt 反诈.txt 反诈类.txt 反诈和广告.txt NoAppDownload.txt adaway_hosts.txt antiadblockfilters.txt 应用隐私.txt 运营商追踪.txt 反诈上报.txt 腾讯广告.txt 基站WiFi隐私.txt; do
        _bfp="$ADGPATH/rules/$_bf"
        [ -f "$_bfp" ] || continue
        if ! printf '%s' "$_st" | grep -qF "$_bf"; then
            curl -s -m 120 -b "$_ck" -H "Content-Type: application/json" \
                 -d "{\"data\":{\"name\":\"${_bf%.txt}\",\"url\":\"$_bfp\",\"enabled\":true},\"url\":\"$_bfp\",\"whitelist\":false}" \
                 "http://127.0.0.1:$_port/control/filtering/add_url" >/dev/null 2>&1
            [ "$lang" = "zh" ] && log "已注册模块内置过滤器：$_bf" \
                               || log "Registered the bundled filter: $_bf"
            _st=$(curl -s -m 15 -b "$_ck" "http://127.0.0.1:$_port/control/filtering/status" 2>/dev/null)
        fi
    done
    # 内置过滤器自动注册后，AGH 用 URL 生成的名字是 "List <id>"，
    # 直接改 yaml 里的 name，仪表盘显示中文名
    _yf="$BIN_DIR/AdGuardHome.yaml"
    for _nm in 色情网站 水印 反诈 反诈类 反诈和广告 NoAppDownload adaway_hosts antiadblockfilters 拦截列表 应用隐私 运营商追踪 反诈上报 腾讯广告 基站WiFi隐私; do
        _lid=$(awk '/rules\/'"$_nm"'\.txt$/{getline; getline; if ($1=="id:") print $2}' "$_yf" 2>/dev/null)
        [ -n "$_lid" ] || continue
        sed -i "s/name: List $_lid/name: $_nm/" "$_yf" 2>/dev/null
    done
    _total=$(printf '%s' "$_st" | tr ',' '\n' | awk -F: '/rules_count/{gsub(/[^0-9]/,"",$2); s+=$2} END{print s+0}')
    # 零计数过滤器也要刷新：AGH fork 重启只解析部分本地过滤器，
    # 只要任何一个 filters 规则数为 0，就把它单独 refresh 一遍
    _zero_ids=$(awk '/^filters:/{f=1;next} f&&/^[^[:space:]-]/{exit} {if ($0 ~ /^[[:space:]]+id:/) {gsub(/[^0-9]/,"",$2); _id=$2} if ($0 ~ /^[[:space:]]+rules_count:/) {gsub(/[^0-9]/,"",$2); if (_id!="" && $2+0==0) printf "%s,", _id}}' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null | sed 's/,$//')
    if [ -n "$_zero_ids" ]; then
        _r=""
        _i=0
        while [ "$_i" -lt 3 ]; do
            _r=$(curl -s -m 180 -b "$_ck" -H "Content-Type: application/json" \
                 -d "{\"whitelist\":false,\"ids\":[$_zero_ids]}" \
                 "http://127.0.0.1:$_port/control/filtering/refresh" 2>/dev/null)
            case "$_r" in
                *'"updated"'*) break ;;
            esac
            _i=$((_i + 1))
            sleep 2
        done
        [ "$lang" = "zh" ] && log "部分过滤器规则数为 0，已刷新：${_r:-noresp}" \
                           || log "Some filters had 0 rules; refreshed them: ${_r:-no response}"
    fi
    if [ "${_total:-0}" -eq 0 ]; then
        _ids=$(awk '/^filters:/{f=1;next} f&&/^[^[:space:]-]/{exit} f&&/^[[:space:]]+id:/{gsub(/[^0-9]/,"",$2); printf "%s,", $2}' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null | sed 's/,$//')
        if [ -z "$_ids" ]; then
            rm -f "$_ck"
            return 0
        fi
        _r=""
        _i=0
        while [ "$_i" -lt 3 ]; do
            _r=$(curl -s -m 180 -b "$_ck" -H "Content-Type: application/json" \
                 -d "{\"whitelist\":false,\"ids\":[$_ids]}" \
                 "http://127.0.0.1:$_port/control/filtering/refresh" 2>/dev/null)
            # 路由未就绪时 busybox/AGH 会回 "404 page not found"，重试即可
            case "$_r" in
                *'"updated"'*) break ;;
            esac
            _i=$((_i + 1))
            sleep 2
        done
        [ "$lang" = "zh" ] && log "过滤器缓存为空，已触发重新下载：${_r:-noresp}" \
                           || log "Filter caches were empty; triggered a fresh download: ${_r:-no response}"
        _after=$(curl -s -m 15 -b "$_ck" "http://127.0.0.1:$_port/control/filtering/status" 2>/dev/null \
                 | tr ',' '\n' | awk -F: '/rules_count/{gsub(/[^0-9]/,"",$2); s+=$2} END{print s+0}')
        [ "$lang" = "zh" ] && log "过滤器自愈完成，规则总数 ${_after:-0}" \
                           || log "Filter self-heal done; total rules ${_after:-0}"
    else
        rm -f "$_ck"
    fi
}

# ---------------------------------------------------------------
# 启动 AdGuardHome
# ---------------------------------------------------------------
# ---------------------------------------------------------------
# 启动锁：service.sh 与 scripts/iptables.sh 的守护循环都会
# 「检测不到 AGH 就拉起」。开机瞬间两边可能同时判定「没在跑」，
# 于是各起一个实例抢同一个端口（实测出现过双 AGH 进程）。
# 用 mkdir 原子锁串行化：拿到锁才能启动，启动完释放；
# 拿不到锁就等对方把 AGH 拉起来，等到就跳过。
# ---------------------------------------------------------------
start_agh_locked() {
    _aghlk="$AGH_DIR/.agh.start.lock"
    if ! mkdir "$_aghlk" 2>/dev/null; then
        _i=0
        while [ "$_i" -lt 24 ]; do
            agh_running && break
            sleep 0.5
            _i=$((_i + 1))
        done
        if agh_running; then
            [ "$lang" = "zh" ] && log "AdGuardHome 已由其它进程启动，跳过。" \
                               || log "AdGuardHome already started by another process, skipping."
            return 0
        fi
        # 对方没能在 12 秒内拉起来，认为锁是残留，清掉后自己启动
        rm -rf "$_aghlk" 2>/dev/null
        mkdir "$_aghlk" 2>/dev/null || return 0
    fi
    if agh_running; then
        rm -rf "$_aghlk" 2>/dev/null
        return 0
    fi
    # yaml 的 dns.port 和 config.prop 的 redir_port 必须同源：
    # AGH 遇到端口占用会自己换端口并把新端口写回 yaml，写回来的只有 yaml，
    # config.prop 还留着旧值；nat 链是按 config.prop 建的，两者一旦分叉，
    # AGH 在新端口上跑、DNS 全打到旧端口 → 解析全断（实测漂到 44781 那回就是这样）。
    # 以 config.prop 为准回写 yaml（config.prop 才是 iptables 链的真理源）。
    _prop_port=$(sed -n 's/^redir_port=//p' "$AGH_DIR/scripts/config.prop" 2>/dev/null | tail -1)
    _yaml_port=$(sed -n '/^dns:/,/^[a-z]/s/^[ \t]*port:[ \t]*\([0-9][0-9]*\).*/\1/p' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null | head -1)
    if [ -n "$_prop_port" ] && [ "$_prop_port" != "$_yaml_port" ]; then
        [ "$lang" = "zh" ] && log "yaml dns.port=$_yaml_port 与 config.prop redir_port=$_prop_port 不一致，按 config.prop 回写 yaml。" \
                           || log "yaml dns.port=$_yaml_port != config.prop redir_port=$_prop_port, rewriting yaml."
        awk -v P="$_prop_port" '
            /^dns:/ { f=1; print; next }
            f && /^[a-z]/ { f=0 }
            f && /^[ \t]*port:/ { sub(/port:[ \t]*[0-9]+/, "port: " P); f=0 }
            { print }
        ' "$BIN_DIR/AdGuardHome.yaml" > "$AGH_DIR/.yaml.tmp" 2>/dev/null \
            && mv -f "$AGH_DIR/.yaml.tmp" "$BIN_DIR/AdGuardHome.yaml"
    fi
    # v11: 清除 rewrites 里写死的 GitHub IP。
    # 历史版本把 github.com / api.github.com / codeload / gist / raw.githubusercontent.com
    # 等一整套域名钉死在固定 IP（140.82.121.4 / 185.199.11x.133 / 20.205.243.166 ...）。
    # 其中任何一个 IP 被定向阻断，整个域名就卡在死 IP 上打不开；这也与"不写死、适配任意代理"的原则冲突。
    # 这里做确定性清理：无论运行中的 yaml 是从哪份旧备份恢复的，启动时一律把 rewrites 段清空，
    # 交回 SmartDNS 的测速排序去挑当前真正可用的 IP。
    if grep -qE "^  rewrites:" "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null \
       && ! grep -qE "^  rewrites: \[\]$" "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null; then
        _rw=$(awk '/^  rewrites:/{f=1;next} f&&/^  [a-z_]+:/{exit} f&&/^    - domain:/{c++} END{print c+0}' "$BIN_DIR/AdGuardHome.yaml" 2>/dev/null)
        awk '
            /^  rewrites:/ { print "  rewrites: []"; f=1; next }
            f && /^  [a-z_]+:/ { f=0; print; next }
            f { next }
            { print }
        ' "$BIN_DIR/AdGuardHome.yaml" > "$AGH_DIR/.yaml.rw.tmp" 2>/dev/null \
            && mv -f "$AGH_DIR/.yaml.rw.tmp" "$BIN_DIR/AdGuardHome.yaml"
        [ "$lang" = "zh" ] && log "已清除 rewrites 写死 IP（$_rw 条），改由 SmartDNS 测速排序选路。" \
                           || log "Cleared $_rw hardcoded rewrite entries; let SmartDNS speed-check decide."
    fi
    # 校验yaml，损坏则恢复备份
    if ! "$BIN_DIR/AdGuardHome" --check-config -c "$BIN_DIR/AdGuardHome.yaml" >/dev/null 2>&1; then
        [ "$lang" = "zh" ] && log "yaml 校验失败，恢复备份。" || log "yaml check failed, restoring backup."
        for bak in "$AGH_DIR/backup/AdGuardHome.yaml" "$BIN_DIR/AdGuardHome.yaml.bak"; do
            if [ -f "$bak" ]; then cp -f "$bak" "$BIN_DIR/AdGuardHome.yaml"; break; fi
        done
    fi
    # 学 SmartDNS：setsid 起独立会话/进程组，避免被外层进程组的冻结/清理连带
    setsid "$BIN_DIR/AdGuardHome" --no-check-update </dev/null >>"$AGH_DIR/agh-stdout.log" 2>&1 &
    sleep 1
    if agh_running; then
        [ "$lang" = "zh" ] && log "AdGuardHome 启动成功。" || log "AdGuardHome started successfully."
    else
        [ "$lang" = "zh" ] && log "AdGuardHome 启动失败，尝试重启..." || log "AdGuardHome failed to start, attempting restart..."
    fi
    rm -rf "$_aghlk" 2>/dev/null
    return 0
}

if ! agh_running; then
    start_agh_locked
fi

# 端到端健康检查：解析不通就重启 SmartDNS（装/升级后首次启动的老毛病）
# 注意：sd_health_guard / agh_filter_heal 都要发网络请求、还会重启 SmartDNS，
# 慢的时候能拖几十秒到几分钟。root 实现（ksud / magiskd）执行 service.sh 时
# 会等这个脚本退出，脚本里一阻塞，开机就会被拖住。所以这两步一律丢到后台，
# 前台只管「把进程拉起来」这件事。
(
    sd_health_guard
    agh_filter_heal
) </dev/null >>"$MAIN_LOG" 2>&1 &

# 修复 dnsproxyd socket 权限：init 创建的 /dev/socket/dnsproxyd 默认 srw-rw---- root:inet，
# uid 2000(shell) 不在 inet 组 → EACCES → DNS 解析直接失败（curl 等 shell 工具全断）。
# chmod 666 让所有用户都能连 dnsproxyd，DNS 查询经 netd → nat REDIRECT → AGH 正常解析。
if [ -e /dev/socket/dnsproxyd ]; then
    chmod 666 /dev/socket/dnsproxyd 2>/dev/null
    if [ "$lang" = "zh" ]; then log "dnsproxyd socket 权限已修复:666。"; else log "dnsproxyd socket permission fixed 666."; fi
fi


# 确保 yaml 里 sni_filter 配置完整：enabled=true，端口覆盖 80/443/8443 + Cloudflare 备用 TLS 端口，drop_quic=true
ensure_sni_filter() {
    _y="$BIN_DIR/AdGuardHome.yaml"
    [ -f "$_y" ] || return 0
    _af="$BIN_DIR/scripts/sni_filter.awk"
    [ -f "$_af" ] || return 0
    if grep -q '^sni_filter:' "$_y" 2>/dev/null; then
        _yt="$_y.sni.$$"
        awk -f "$_af" "$_y" > "$_yt" 2>/dev/null && cat "$_yt" > "$_y" 2>/dev/null
        rm -f "$_yt"
    else
        cat >> "$_y" <<SNI_EOF

sni_filter:
  enabled: true
  ports:
    - 80
    - 443
    - 8443
    - 2053
    - 2054
    - 2083
    - 2087
    - 2089
    - 2091
    - 2096
    - 2480
  queue_num: 7
  drop_quic: true
SNI_EOF
    fi
}

# 确保 SNI 过滤器配置完整（端口覆盖 + drop_quic），AGH 启动时强制执行
ensure_sni_filter

# 关闭 querylog 文件日志：AGH 默认间隔 1 天轮转写日志，规则加强后命中量暴增，
# 每天写 2GB 日志（累计 6.5GB 打满磁盘），AGH 与守护 I/O 压力巨大，被 ColorOS OFreezer
# 冻结连锁杀。只保留内存日志（面板查询够用），不落盘。
ensure_querylog_off() {
    _y="$BIN_DIR/AdGuardHome.yaml"
    [ -f "$_y" ] || return 0
    sed -i 's/^  file_enabled: true/  file_enabled: false/' "$_y" 2>/dev/null
    return 0
}
ensure_querylog_off

# 应用隐私防护规则（防 DNS/VPN/IP 泄露，配置在 /data/adb/agh/privacy.conf）
# 2026-11-28：系统 CA 注入与 aghmitm（MITM）已整体移除，这里不再
# 释放 rewrite 默认脚本、不再装 CA、不再拉起 8899 进程。
_privacy_cgi="$SCRIPT_DIR/webui/cgi-bin/privacy"
if [ -f "$_privacy_cgi" ]; then
    [ -f "$AGH_DIR/privacy.conf" ] || printf 'dns=1\nvpn=1\nip=1\nsb=0\npar=0\nntp=1\ndhcp=1\nsmb=1\ntcp=1\nsnmp=1\n' > "$AGH_DIR/privacy.conf" 2>/dev/null
    sh "$_privacy_cgi" --apply >/dev/null 2>&1 &
fi
# VPN DNS 共存：把 AGH 端口注入常见 VPN / 内核代理的 nameserver，
# 让 VPN 开着时应用解析仍走 AGH（否则 fake-ip 会完全接管 DNS，过滤失效）
_vpn_dns="$SCRIPT_DIR/vpn_dns_sync.sh"
if [ -f "$_vpn_dns" ]; then
    if ! pgrep -f "$_vpn_dns" >/dev/null 2>&1; then
        setsid sh "$_vpn_dns" >>"$AGH_DIR/vpn_dns.log" 2>&1 &
    fi
fi
# 过滤器缓存为空时自动重新下载（全新安装 / 跨版本升级后必备，否则没有拦截效果）
agh_rules_guard


# ---------------------------------------------------------------
# 启动模块附加脚本
# ---------------------------------------------------------------
# 注意：不能写 `pgrep ... || script.sh &`。
# mksh 会把 `||` 整条列表放进后台子 shell，子 shell 的 cmdline 仍然是
# `sh .../service.sh`，并且要一直等常驻子脚本（ModuleMOD/NoAdsService/ProxyConfig）
# 结束才退出 —— 结果留下多个「假 service.sh」，下次开机单实例锁会误判
# 「已在运行」直接 exit，服务再也不启动。这里改成显式 if + setsid。
start_helper() {
    _pat="$1"
    if pgrep -f "$_pat" >/dev/null 2>&1; then
        return 0
    fi
    setsid "$_pat" </dev/null >/dev/null 2>&1 &
    return 0
}
# iptables 守护的「存活判定」不能用绝对路径：运行目录优先时它跑的是
# /data/adb/agh/scripts/iptables.sh，而这里传的是 $SCRIPT_DIR/iptables.sh，
# pgrep -f 按完整字符串匹配，永远匹配不到 -> 每次 service.sh 走到这里都
# 判定「没在跑」，再 setsid 起一个新的。这就是「guard 与 daemon 双守护
# 抢拉起」的根因（实测堆到 5 个，同时 -F/-A 同一条链，SNI 时灵时不灵）。
if pgrep -f 'scripts/iptables\.sh' >/dev/null 2>&1; then
    :
elif [ -n "$(cat /data/adb/agh/.ipt_daemon.pid 2>/dev/null)" ] && \
     [ -d "/proc/$(cat /data/adb/agh/.ipt_daemon.pid 2>/dev/null)" ]; then
    :
else
    setsid "$SCRIPT_DIR/iptables.sh" </dev/null >/dev/null 2>&1 &
fi
start_helper "$SCRIPT_DIR/ModuleMOD.sh"
start_helper "$SCRIPT_DIR/NoAdsService.sh"
start_helper "$SCRIPT_DIR/ProxyConfig.sh"

# 执行脚本防篡改保护
#
# 只锁「不该被就地修改」的脚本，不锁 service.sh / customize.sh：
#   - service.sh 每次开机都被 ModuleMOD.sh 之外的流程读取，且需要升级替换；
#   - customize.sh 是安装入口，升级时必须能覆盖（否则模块永远停在旧版安装逻辑）。
# 历史实现锁了 ADGPATH 下全部 *.sh，导致：adb push 报 Operation not permitted、
# chmod 报 Operation not permitted、卸载时 uninstall.sh 自己也被锁住。
find "$ADGPATH" -type f -name "*.sh" -exec chmod 755 {} \; 2>/dev/null
# 模块目录里的文件一律不加 immutable：KernelSU/Magisk 应用更新时要把旧目录整棵
# rm -rf 再搬 modules_update 进来，只要有一个 +i（含目录上的 I 标志）就会删不动，
# 表现是「包刷进去了、res? 重启后还是旧版」。真机复现过一次：模块目录里
# scripts/webui/cgi-bin 及若干 cgi 带 I/i 标志，模块停在 11-25 的旧构建。
# 防篡改只锁 $SCRIPT_DIR（/data/adb/agh/scripts，不在模块目录里，替换不经过它）。
for _f in "$SCRIPT_DIR"/*.sh; do
    [ -f "$_f" ] && chattr +i "$_f" 2>/dev/null
done

# 日志超限时清空
[ -f "$MAIN_LOG" ] && [ "$(wc -c < "$MAIN_LOG")" -ge 102400 ] && : > "$MAIN_LOG"

# ---- 开机确定性重建：SNI/QUIC 链 ----
# 实测：开机早期 AGH 尚未就绪时，守护的首次 sni_sync 不会建成链，链会空上几分钟，
# 期间 SNI/QUIC 层完全没有拦截。这里等 AGH 起来后强制重建一次，直到 11 条 NFQUEUE 就位，
# 最长等 40 秒；之后仍有守护每 5 秒的自愈兜底。
_boot_built=0
_boot_t0=$(date +%s)
while [ $(( $(date +%s) - _boot_t0 )) -lt 40 ]; do
    if pidof AdGuardHome >/dev/null 2>&1 && \
       [ "$(iptables -S AGH_SNI 2>/dev/null | grep -c NFQUEUE)" -ge 11 ]; then
        _boot_built=1
        break
    fi
    if [ -f "$SCRIPT_DIR/iptables.sh" ]; then
        sh "$SCRIPT_DIR/iptables.sh" --sni-force >/dev/null 2>&1
    fi
    sleep 3
done
if [ "$_boot_built" = "1" ]; then
    log "[BOOT] SNI/QUIC 链已确定性重建完成（11 条 NFQUEUE）。"
else
    log "[WARN] [BOOT] 40 秒内未建成 SNI 链，交由守护自愈。"
fi

# ---- WiFi MTU 修正（20261210）----
# 路由器 DHCP 下发 1492，但实测到国内 CDN 的路径 MTU 只有约 1388：
# 大包（CSS/JS/图片）会被路径静默丢弃，表现为「部分网页打不开、页面一直转圈」。
# 开机后 2 分钟内每 10 秒校正一次（WiFi 重连会把 MTU 还原成 1492）。
# 根治办法：把路由器 WAN/LAN MTU 直接设成 1360 或 1400。
(
    _mi=0
    while [ "$_mi" -lt 12 ]; do
        for _mif in wlan0 wlan1; do
            [ -e "/sys/class/net/$_mif/mtu" ] || continue
            _mcur=$(cat "/sys/class/net/$_mif/mtu" 2>/dev/null)
            case "$_mcur" in
                ''|*[!0-9]*) continue ;;
            esac
            if [ "$_mcur" -gt 1360 ]; then
                ip link set "$_mif" mtu 1360 2>/dev/null && \
                    log "[MTU] $_mif: $_mcur -> 1360"
            fi
        done
        _mi=$((_mi + 1))
        sleep 10
    done
) &
exit 0
