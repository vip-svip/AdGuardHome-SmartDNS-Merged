#!/system/bin/sh
AGH_DIR="/data/adb/agh"
BIN_DIR="$AGH_DIR/bin"
YAML_FILE="$BIN_DIR/AdGuardHome.yaml"
MODDIR="/data/adb/modules/AdGuardHome"
SD_CONF="/data/adb/agh/smartdns/etc/smartdns/smartdns.conf"
PROP="$AGH_DIR/scripts/config.prop"

echo "=== 自愈检查 ==="

# ---------- 1. AGH 的 DNS 端口 vs nat REDIRECT 目标 ----------
_dp=$(awk '/^dns:/{f=1;next} /^[^[:space:]]/{f=0} f&&/^[[:space:]]+port:/{print $2;exit}' "$YAML_FILE" 2>/dev/null)
_rp=$(sed -n 's/^[[:space:]]*redir_port=//p' "$PROP" 2>/dev/null | head -1)
echo "AGH dns.port=$_dp   config.prop redir_port=$_rp"
if [ -n "$_dp" ] && [ "$_dp" != "$_rp" ]; then
    sed -i "s/^redir_port=.*/redir_port=$_dp/" "$PROP" 2>/dev/null
    echo "[修正] redir_port -> $_dp"
    _rp="$_dp"
fi

# ---------- 2. 重建 nat + 面板防护链（网段动态取） ----------
if [ -x "$AGH_DIR/scripts/iptables.sh" ]; then
    sh "$AGH_DIR/scripts/iptables.sh" --once >/dev/null 2>&1
    echo "[修正] iptables 链已重建"
fi
_n=$(( $(iptables -t nat -S ADGUARD 2>/dev/null | grep -c REDIRECT) + $(iptables -t nat -S ADGUARDB 2>/dev/null | grep -c REDIRECT) ))
echo "nat REDIRECT 条数=$_n"

# ---------- 3. 服务没起就拉 ----------
if ! pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1; then
    echo "[修正] smartdns 未运行，拉起"
    sh "$AGH_DIR/scripts/sd-restart.sh" >/dev/null 2>&1
fi
if ! pgrep -f 'AdGuardHome' >/dev/null 2>&1; then
    echo "[修正] AGH 未运行，拉起"
    sh "$AGH_DIR/service.sh" >/dev/null 2>&1 &
    sleep 8
fi

# ---------- 4. 面板防护链：确保当前 wlan0 网段放行 ----------
IPT_W=""
iptables -w -L >/dev/null 2>&1 && IPT_W="-w"
_lan=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.\/]*\) .*/\1/p' | head -1)
iptables $IPT_W -N AGH_WEBUI 2>/dev/null
iptables $IPT_W -F AGH_WEBUI 2>/dev/null
iptables $IPT_W -A AGH_WEBUI -i lo -j RETURN 2>/dev/null
[ -n "$_lan" ] && iptables $IPT_W -A AGH_WEBUI -s "$_lan" -j RETURN 2>/dev/null
for _pt in 9090 9091 6081; do
    iptables $IPT_W -A AGH_WEBUI -p tcp --dport $_pt -j DROP 2>/dev/null
done
iptables $IPT_W -C INPUT -j AGH_WEBUI 2>/dev/null || iptables $IPT_W -A INPUT -j AGH_WEBUI 2>/dev/null
echo "[修正] 面板放行网段: ${_lan:-未取到}"

# ---------- 5. 实测 ----------
echo "=== 实测 ==="
echo "解析 baidu : $(ping -c 1 -W 3 www.baidu.com 2>&1 | head -1)"
echo "AGH 9090   : $(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:9090/login.html)"
echo "SDU 9091   : $(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:9091/)"
echo "WEB 6081   : $(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:6081/)"
echo "外网       : $(curl -s -o /dev/null -m 8 -w '%{http_code} %{time_total}s' https://www.baidu.com)"

# ---------- 6. 取端口并打开 ----------
PORT=$(awk '/^http:/{f=1;next} /^[^[:space:]]/{f=0} f&&/^[[:space:]]+address:[[:space:]]/{print;exit}' "$YAML_FILE" 2>/dev/null \
       | sed -n 's/.*:\([0-9][0-9]*\)[[:space:]]*$/\1/p')
[ -n "$PORT" ] || PORT=9090
# 打开浏览器用的必须是纯 IP，不能带 /24 掩码
_lan_ip=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)

echo ""
echo "Web UI 端口：$PORT"
if [ -n "$_lan_ip" ]; then
    echo "打开：http://$_lan_ip:$PORT"
    am start -a android.intent.action.VIEW -d "http://$_lan_ip:$PORT" >/dev/null 2>&1
else
    echo "打开：http://127.0.0.1:$PORT"
    am start -a android.intent.action.VIEW -d "http://127.0.0.1:$PORT" >/dev/null 2>&1
fi
echo "SmartDNS 管理 UI: http://127.0.0.1:9091 (账号 root/root)"
echo "上游服务器管理:  http://127.0.0.1:6081/upstream-manage.html"
echo "隐私防护设置:    http://127.0.0.1:6081/"
echo "smartdns 主配置: $SD_CONF   (上游在 servers.conf)"
