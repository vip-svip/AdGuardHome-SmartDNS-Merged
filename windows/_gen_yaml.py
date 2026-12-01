# -*- coding: utf-8 -*-
"""从 Android 版 yaml 生成 Windows 版 yaml。

Android 和 Windows 用的都是同一份魔改 AGH，配置项完全一致，只有下面几处
必须按平台改：

  1. 监听地址：Android 用 127.0.0.1 + 高位端口（netd 会 REDIRECT 过来），
     Windows 直接占 53（网卡 DNS 指过来），面板改 127.0.0.1:3000。
  2. 上游：Android 是 dnsjson(6055) + smartdns(6053)；Windows 没有 smartdns，
     直接 dnsjson(6055) + 阿里/腾讯明文，upstream_mode 用 parallel。
  3. filters 路径：Android 是 /data/adb/... ，Windows 用 __RULES__ 占位，
     安装脚本替换成实际 rules 目录。
  4. sni_filter：Android 靠 NFQUEUE，Windows 没有 netfilter，整段删掉。
"""

import io
import re
import sys

SRC = r"../Adguardhome/bin/AdGuardHome.yaml"
DST = r"AdGuardHome.yaml"

src = io.open(SRC, encoding="utf-8").read()

# 1. 面板地址
src = src.replace("  address: 0.0.0.0:9090", "  address: 127.0.0.1:3000")

# 2. DNS 端口：只改 dns: 段里的那个 port
m = re.search(r"(?ms)^dns:\n(.*?)(?=^[^\s#])", src)
if not m:
    sys.exit("找不到 dns 段")
block = m.group(1)
newblock = re.sub(r"(?m)^  port: \d+", "  port: 53", block, count=1)
if newblock == block:
    sys.exit("dns.port 未替换")
src = src[: m.start(1)] + newblock + src[m.end(1) :]

# 3. 上游：只留 dnsjson
#    本机网络实测明文 53 会被中间人伪造（连 8.8.8.8 / 223.5.5.5 都能返回假地址），
#    所以明文公共 DNS 不能当主上游，只能放 fallback 兜底。
old_up = """  upstream_dns:
    - 127.0.0.1:6053
"""
new_up = """  upstream_dns:
    - 127.0.0.1:6055
"""
if old_up not in src:
    sys.exit("upstream_dns 段与预期不符")
src = src.replace(old_up, new_up, 1)

# 3b. 明文兜底：dnsjson 全挂时才用
if "  fallback_dns: []" not in src:
    sys.exit("fallback_dns 段与预期不符")
src = src.replace(
    "  fallback_dns: []",
    "  fallback_dns:\n    - 223.5.5.5\n    - 119.29.29.29",
    1,
)

# 3c. AAAA：本机 IPv6 半通，浏览器撞 AAAA 会先超时再回退，直接禁掉更顺
src = src.replace("  aaaa_disabled: false", "  aaaa_disabled: true", 1)

# 4. 上游模式：Windows 无 smartdns，用并行取最快应答
src = src.replace("  upstream_mode: load_balance", "  upstream_mode: parallel", 1)

# 5. filters 路径
src = src.replace(
    "url: /data/adb/modules/AdGuardHome/rules/",
    "url: __RULES__/",
)

# 6. 删除 sni_filter 段（到下一个顶格键为止）
m = re.search(r"(?ms)^sni_filter:\n.*?(?=^[^\s#])", src)
if m:
    src = src[: m.start()] + src[m.end() :]

# 7. 顶部加平台说明
header = """# ============================================================
# Windows 版配置 —— 由 _gen_yaml.py 从 Android 版自动生成，勿手改
# 与 Android 版同源：同一份魔改 AGH、同一套 user_rules、同一套过滤规则。
# 差异仅在平台层：监听 53、上游 dnsjson(6055)+国内递归、无 NFQUEUE。
# __RULES__ 由 install.ps1 替换成实际 rules 目录的绝对路径。
# ============================================================
"""
src = header + src

io.open(DST, "w", encoding="utf-8", newline="\n").write(src)

# 校验
import yaml

d = yaml.safe_load(io.open(DST, encoding="utf-8"))
print("dns.port          =", d["dns"]["port"])
print("dns.bind_hosts    =", d["dns"]["bind_hosts"])
print("dns.upstream_dns  =", d["dns"]["upstream_dns"])
print("dns.upstream_mode =", d["dns"]["upstream_mode"])
print("http.address      =", d["http"]["address"])
print("user_rules        =", len(d.get("user_rules") or []))
print("filters           =", len(d["filters"]))
print("sni_filter exists =", "sni_filter" in d)
for f in d["filters"]:
    if "__RULES__" in f["url"]:
        print("  filter:", f["url"])
