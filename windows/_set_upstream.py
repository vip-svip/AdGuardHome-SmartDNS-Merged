# -*- coding: utf-8 -*-
"""把 Windows 版 yaml 的 DNS 上游指向 smartdns(6053)。

注意：只能用 Python 处理。PowerShell 的 Get-Content/Set-Content 在这台机器上
会把 UTF-8 中文读成 ANSI 再写回，整份 yaml 会变成乱码（已经踩过）。
"""
import io
import re
import sys

import yaml

PATH = r"AdGuardHome.yaml"

src = io.open(PATH, encoding="utf-8").read()

new, n = re.subn(
    r"(?m)^(\s+)- 127\.0\.0\.1:6055[ \t]*$",
    r"\1- 127.0.0.1:6053",
    src,
)
if n == 0:
    print("没有找到 6055 上游，可能已经改过")
    sys.exit(0)

# 写完先自检，语法不过就别落盘
doc = yaml.safe_load(new)
ups = doc["dns"]["upstream_dns"]
if ups != ["127.0.0.1:6053"]:
    sys.exit("自检失败: %r" % (ups,))

io.open(PATH, "w", encoding="utf-8", newline="\n").write(new)
print("已改 %d 处，upstream_dns = %r" % (n, ups))
print("user_rules =", len(doc.get("user_rules") or []))
print("filters    =", len(doc.get("filters") or []))
