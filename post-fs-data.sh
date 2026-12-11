#!/system/bin/sh
# snifix MITM 的本地 CA 注入 —— 把本地 CA 放进 Android 系统信任库。
#
# 【为什么需要】
# TLS 1.3 的握手密钥由整条 ClientHello 的 transcript hash 派生，中间人改 ClientHello
# 的 SNI，两边算出的密钥必然不同，落地就是 bad_record_mac / BAD_DECRYPT（v13~v19 七次全败）。
# 所以 snifix 改成完整 MITM：自己用本地 CA 签的 raw 证书和客户端握手，再单独用没被封锁的
# SNI（objects.githubusercontent.com）与真服务器握手，HTTP 按 Host 透传。
# 这样客户端就必须信任这张本地 CA。
#
# 【三个硬踩过的坑，改动前务必看完】
# 1) 目标位置：Android 14+ 读 /apex/com.android.conscrypt/cacerts（145 条），
#    /system/etc/security/cacerts 只是兼容路径；Android 13 及以下没有 apex，用后者。
# 2) 只读：这个目录是 erofs/verity 保护的，`cp` 进去必报 Read-only file system。
#    唯一可行路径是「复制整目录 → 加我们的 .0 → bind mount 回去」。
# 3) SELinux label 是生死线：目录和每个文件的类型必须是
#       u:object_r:system_security_cacerts_file:s0
#    从 /data 复制过来的副本默认是 shell_data_file。bind 上去之后 conscrypt 读不到，
#    等于系统根证书全废 —— 所有 HTTPS 报证书错误（这个事故真实发生过一次）。
#    而且 `chcon -R` 递归并不可靠，必须**逐个文件** chcon，最后再校验一遍。
#
# 【两道安全阀】
# A. 源目录必须有 >100 条才动手，apex 还没挂好时直接放弃（否则会把空目录 bind 上去）。
# B. bind 后校验：条目数 = 源数量、我们的 hash 在、目录 label 正确；任何一条不满足就
#    立即 umount 回滚，绝不让系统停在「根证书被遮住」的状态。

MODDIR=${0%/*}
CA_DIR="$MODDIR/ca"
[ -f "$CA_DIR/leaf.crt" ] || CA_DIR="/data/adb/agh/ca"

LOG=/data/adb/agh/ca-inject.log
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null; }

LOCAL_CA=""
for f in "$CA_DIR"/*.0; do
    [ -f "$f" ] && LOCAL_CA="$f" && break
done
[ -n "$LOCAL_CA" ] || { log "SKIP: $CA_DIR 下没有 <hash>.0"; exit 0; }
HASH=$(basename "$LOCAL_CA")
[ -s "$LOCAL_CA" ] || { log "SKIP: $LOCAL_CA 为空"; exit 0; }

# apex 在 post-fs-data 阶段可能还没挂载完，等它出内容（最多 20 秒）
wait_ready() {
    _d="$1"; _i=0
    while [ $_i -lt 200 ]; do
        _n=$(ls "$_d" 2>/dev/null | wc -l)
        [ "$_n" -gt 100 ] && return 0
        _i=$((_i+1)); sleep 0.1
    done
    return 1
}

inject_into() {
    TARGET="$1"; WORK="$2"

    [ -d "$TARGET" ] || return 1
    wait_ready "$TARGET" || { log "SKIP $TARGET: 未就绪"; return 1; }

    BEFORE=$(ls "$TARGET" 2>/dev/null | wc -l)
    [ "$BEFORE" -gt 100 ] || { log "SKIP $TARGET: 源仅 $BEFORE 条"; return 1; }

    # 已经注入过：校验 label 就好
    if [ -f "$TARGET/$HASH" ]; then
        _l=$(ls -Zd "$TARGET" 2>/dev/null | awk '{print $1}')
        if [ "$_l" = "u:object_r:system_security_cacerts_file:s0" ]; then
            log "OK $TARGET: 已注入（$BEFORE 条，label 正确）"
            return 0
        fi
        log "WARN $TARGET: 已注入但 label=$_l，重建"
    fi

    rm -rf "$WORK"; mkdir -p "$WORK" || return 1
    cp -a "$TARGET"/. "$WORK"/ 2>/dev/null
    COPIED=$(ls "$WORK" 2>/dev/null | wc -l)
    if [ "$COPIED" -lt "$BEFORE" ]; then
        log "FAIL $TARGET: 复制不全 $COPIED<$BEFORE，放弃"
        rm -rf "$WORK"; return 1
    fi
    cp -f "$LOCAL_CA" "$WORK/" 2>/dev/null || { rm -rf "$WORK"; return 1; }

    # 权限 + 属主 + SELinux（文件级逐个 chcon，-R 不可靠）
    chmod 644 "$WORK"/* 2>/dev/null
    chown root:root "$WORK"/* 2>/dev/null
    chcon u:object_r:system_security_cacerts_file:s0 "$WORK" 2>/dev/null
    for _f in "$WORK"/*.0; do
        chcon u:object_r:system_security_cacerts_file:s0 "$_f" 2>/dev/null
    done

    # 自检：label 不对就不挂
    _dl=$(ls -Zd "$WORK" 2>/dev/null | awk '{print $1}')
    if [ "$_dl" != "u:object_r:system_security_cacerts_file:s0" ]; then
        log "FAIL $TARGET: WORK 目录 label=$_dl，放弃"
        rm -rf "$WORK"; return 1
    fi

    mount --bind "$WORK" "$TARGET" 2>/dev/null || { log "FAIL $TARGET: bind 失败"; rm -rf "$WORK"; return 1; }

    # 挂后校验：数量、hash、label 三样都对才算成功
    AFTER=$(ls "$TARGET" 2>/dev/null | wc -l)
    _al=$(ls -Zd "$TARGET" 2>/dev/null | awk '{print $1}')
    if [ "$AFTER" -ge "$BEFORE" ] && [ -f "$TARGET/$HASH" ] && [ "$_al" = "u:object_r:system_security_cacerts_file:s0" ]; then
        log "OK $TARGET: bind $WORK（$BEFORE -> $AFTER 条，label 正确）"
        return 0
    fi
    log "FAIL $TARGET: 挂后校验不过（$AFTER 条, label=$_al），回滚"
    umount "$TARGET" 2>/dev/null
    rm -rf "$WORK"
    return 1
}

inject_into /apex/com.android.conscrypt/cacerts /data/local/tmp/snifix-cacerts && exit 0
inject_into /system/etc/security/cacerts /data/local/tmp/snifix-cacerts-sys && exit 0
exit 0