# -*- coding: utf-8 -*-
"""从仓库里的 windows/AdGuardHome.yaml 生成实际运行用的 yaml。

仓库版是「模板」：过滤规则路径写成 __RULES__ 占位，Android 的 /data/adb 路径原样留着。
这里把它们换成 Windows 上的真实路径，再写一份到临时目录，交给提权脚本拷进去。

不能直接用 PowerShell 读写：这台机器上 Get-Content/Set-Content 会把 UTF-8 中文
当 ANSI 处理，整份文件变乱码。全程用 Python，显式 encoding='utf-8'。
"""
import io
import os
import sys
import tempfile

import yaml

SRC = r"AdGuardHome.yaml"
ROOT = r"C:/ProgramData/AGHMerged"
RULES = ROOT + "/rules"

src = io.open(SRC, encoding="utf-8").read()

# 1. 过滤规则路径
src = src.replace("url: __RULES__/", "url: " + RULES + "/")

# 2. 「本地hosts」这条原来指向 Android 的模块目录，Windows 上不存在。
#    改指向系统 hosts，这条就真的生效了。
src = src.replace(
    "url: /data/adb/modules/AdGuardHome/hosts/hosts",
    "url: C:/Windows/System32/drivers/etc/hosts",
)

# 3. safe_fs_patterns：Android 的路径在 Windows 上没意义，换成实际规则目录，
#    否则面板里编辑/新增自定义规则会被 AGH 以「路径不安全」拒绝。
old_safe = """  safe_fs_patterns:
    - /data/adb/agh/bin/data/userfilters/*
    - /data/adb/modules/AdGuardHome/rules/*
    - /data/adb/modules/AdGuardHome/rules/subscriptions/*
    - /data/adb/modules/AdGuardHome/*
    - /data/adb/modules/AdGuardHome/hosts/*
    - /data/adb/agh/bin/data/filters/*
    - /sdcard/Download/*
    - /sdcard/*
    - /storage/emulated/0/*
    - /data/local/tmp/*
"""
new_safe = """  safe_fs_patterns:
    - {root}/rules/*
    - {root}/data/userfilters/*
    - {root}/data/filters/*
    - {root}/*
""".format(root=ROOT)

if old_safe in src:
    src = src.replace(old_safe, new_safe, 1)
else:
    print("警告：safe_fs_patterns 段没匹配上，保持原样", file=sys.stderr)

# 自检
doc = yaml.safe_load(src)
ups = doc["dns"]["upstream_dns"]
assert ups == ["127.0.0.1:6053"], ups
assert doc["dns"]["port"] == 53, doc["dns"]["port"]
assert doc["http"]["address"] == "127.0.0.1:3000", doc["http"]["address"]
n_rules = len(doc.get("user_rules") or [])
n_filters = len(doc.get("filters") or [])
assert n_rules == 1280, n_rules
assert n_filters == 15, n_filters

# 确认没有 Android 路径残留（filters/safe_fs_patterns 之外）
for bad in ("/data/adb", "/sdcard", "/storage/emulated"):
    if bad in src:
        print("警告：仍残留 %s" % bad, file=sys.stderr)

out = os.path.join(tempfile.gettempdir(), "AGH-runtime.yaml")
io.open(out, "w", encoding="utf-8", newline="\n").write(src)
print("已生成:", out)
print("upstream  :", ups)
print("user_rules:", n_rules)
print("filters   :", n_filters)
print("大小      :", os.path.getsize(out), "字节")
