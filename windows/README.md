# Windows 版 —— 开机自动生效

同一套魔改 AdGuardHome，Android 用 Magisk 模块跑，Windows 用这个目录跑。
两边共享同一份 `user_rules`（1280 条）和同一套过滤规则（15 个规则集），
差别只在平台层怎么把 DNS 流量引进来。

## 和 Android 版的三处平台差异

| | Android | Windows |
|---|---|---|
| DNS 怎么进来 | iptables `REDIRECT` 把 53 劫持到 44781 这类高位端口 | AdGuardHome 直接占 `127.0.0.1:53`，网卡 DNS 指过来 |
| 上游 | dnsjson(6055) + smartdns(6053) 带测速 | 只 dnsjson(6055)，明文公共 DNS 降级为 fallback |
| SNI/QUIC 过滤 | NFQUEUE + aghmitm | 没有 netfilter，配置里整段 `sni_filter` 已删 |

Windows 上不装 smartdns 的原因：它依赖 npcap 才能做 ping/tcp 测速，
装驱动这步对普通使用太重；而且本机明文 53 会被中间人伪造，
测速拿到的"最快 IP"本身可能是假的，不如直接吃 DoH 返回。

## 一键部署

把整个 `windows` 目录（含 `AdGuardHome.exe`、`dnsjson.exe`）拷到任意位置，
以**管理员**身份运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

它会做五件事：

1. 把 exe / yaml / rules 拷到 `C:\ProgramData\AGHMerged`
2. 注册计划任务 `AGHMerged-DNS`（SYSTEM 身份、开机触发、无执行时长上限、失败每分钟重试）
3. 立刻拉起 `dnsjson.exe` + `AdGuardHome.exe`
4. 把**有默认网关的物理网卡** IPv4 DNS 改成 `127.0.0.1`，原值存 `dns-backup.json`
5. 刷 DNS 缓存并抽查三个域名

装完打开 <http://127.0.0.1:3000> 看面板。

## 开机自动生效的链路

```
开机
 └─ 计划任务 AGHMerged-DNS（SYSTEM，AtStartup）
     └─ powershell.exe -File C:\ProgramData\AGHMerged\daemon.ps1
         ├─ dnsjson.exe      127.0.0.1:6055   （DoH 直连，固定拨 1.12.12.12 / 120.53.53.53）
         ├─ AdGuardHome.exe  127.0.0.1:53     （过滤 + 缓存 + 1280 条规则）
         └─ 每 30 秒：进程挂了就拉起；网卡 DNS 被 DHCP 改回去就改回来
```

`daemon.ps1` 是常驻循环，不是一次性脚本，所以中途崩了会自己回来。
实测杀掉两个进程后，计划任务在 **3 秒**内恢复监听。

## 目录

```
windows/
├── install.ps1      一键部署（管理员）
├── uninstall.ps1    卸载并还原 DNS（管理员，加 -Purge 连带删数据）
├── daemon.ps1       守护循环，由计划任务调用
├── build.ps1        从 ../src 重新编译两个 exe
├── _gen_yaml.py     从 Android 版 yaml 生成 Windows 版 yaml
├── AdGuardHome.yaml 生成好的配置（__RULES__ 由 install.ps1 替换）
├── AdGuardHome.exe  魔改版（源码在 ../src，已补全 Windows 平台实现）
└── dnsjson.exe      DoH 直连代理（源码在 ../Adguardhome/tools/dnsjson）
```

运行时数据在 `C:\ProgramData\AGHMerged`：

```
AdGuardHome.yaml        实际生效的配置
data/                   查询日志、统计、过滤缓存
rules/                  15 个规则集
logs/daemon-YYYYMMDD.log 守护日志
dns-backup.json         网卡 DNS 原值，卸载时按它还原
```

## 为什么上游只留 127.0.0.1:6055

本机网络实测：明文 53 会被中间人伪造，连查 `8.8.8.8`、`223.5.5.5`
都返回假地址（`github.com` → `57.155.223.240`、`google.com` → `31.13.92.37`）。
所以明文公共 DNS 不能当主上游，只放在 `fallback_dns` 里兜底
（dnsjson 全挂时才会用到）。

`dnsjson` 本身不依赖 bootstrap 解析 DoH 域名，它用 `-ips 1.12.12.12,120.53.53.53`
强制拨号，SNI 固定 `doh.pub`，GET 方式查询（POST wire 格式在本机会被污染）。

## 排错

```powershell
# 看守护有没有在跑
Get-Process AdGuardHome, dnsjson
Get-Content C:\ProgramData\AGHMerged\logs\daemon-*.log -Tail 30

# 直查本机解析
Resolve-DnsName www.baidu.com -Server 127.0.0.1 -Type A -DnsOnly
Resolve-DnsName log.snssdk.com -Server 127.0.0.1 -Type A -DnsOnly

# 确认 53 是谁在听
Get-NetUDPEndpoint -LocalPort 53 | ForEach-Object { Get-Process -Id $_.OwningProcess }

# 手动跑一次守护
powershell -ExecutionPolicy Bypass -File C:\ProgramData\AGHMerged\daemon.ps1 -Once
```

常见问题：

- **装的时候报「53 端口已被占用」**：先 `Get-NetUDPEndpoint -LocalPort 53` 找到占用者停掉。
  老版本的 `DohGuard` / `DohGuardWatch` 任务会拉 `pythonw.exe` 占 53，`install.ps1` 不会自动删它们，
  需要先手动 `Unregister-ScheduledTask -TaskName DohGuard`。
- **面板打不开**：AGH 只监听 `127.0.0.1:3000`，不能用局域网 IP 访问。
- **某些域名解析成 NXDOMAIN**：这是 `user_rules` 里的拦截规则命中，正常。
- **浏览器自己开 DoH 绕过**：Chrome/Edge 设置 → 隐私 → 关闭「使用安全 DNS」，
  否则浏览器直连自己的 DoH，不走本机 53。

## SmartDNS（6080 面板）

AGH 面板左侧那个「SmartDNS」按钮写死指向 `http://127.0.0.1:6080`（在 `AdGuardHome.exe` 的 HTML 里，`id=smartdns_ui`）。安卓版那套是 aarch64 的 C 程序 + `lib/smartdns_ui.so` 插件，Windows 上既编不出也加载不了，所以用 Go 重写了一版，对外接口和前端契约完全对齐。

- DNS：`127.0.0.1:6053`（UDP + TCP），上游 `127.0.0.1:6055`（dnsjson）
- Web：`127.0.0.1:6080`，账号 `root` / `root`
- 源码：`smartdns-go/`
  - `main.go` 启动 / 配置 / 生命周期
  - `dns.go` 报文解析、并发多上游取最快、TTL 缓存 30–3600s
  - `stats.go` 内存统计（total / cached / blocked / top / hourly / daily），60 秒落盘 `stats.json`
  - `api.go` 全部 REST 接口
  - `ws.go` `/api/stats/metrics` 实时指标 WebSocket（手写握手和帧，无外部依赖）
  - `static.go` Next 静态导出的路由 fallback（原文件 → `.html` → `/index.html`）
- 前端：直接复用 `../Adguardhome/smartdns/usr/share/smartdns/wwwroot`，和手机版 1:1

进程链路：`53(AGH) → 6053(smartdns) → 6055(dnsjson) → DoH`

排错：

```powershell
# 6080 有没有人听
Get-NetTCPConnection -LocalPort 6080 -State Listen
# 运行日志（daemon 拉起时没重定向，这条只对手动前台启动有效）
Get-Content C:\ProgramData\AGHMerged\smartdns\run.err.log -Tail 20
# 接口冒烟
Invoke-WebRequest http://127.0.0.1:6080/api/stats/hourly-query-count -UseBasicParsing
```

两个坑：

1. Windows 的 `nslookup` 不支持 `-port`，测 6053 必须自己拼 UDP 包，否则请求其实打到了 53，看着"通了"统计全是 0。
2. 前端 `server.fetch` 自己会包一层 `{data: body}`，后端接口**不能**再包一层 `data`，否则页面取字段拿到 undefined，直接白屏 `Application error`。

## 卸载

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\AGHMerged\uninstall.ps1
```

会删计划任务、停进程、按 `dns-backup.json` 还原网卡 DNS（原来是自动获取的恢复自动获取）。
数据目录默认保留，加 `-Purge` 一并删除。

## 回滚到旧的 DohGuard

`C:\Users\admin\Doubao\chats\2026-12-01\new-chat-5\dnsguard` 原样保留。要退回去：

```powershell
$py = "C:\Users\admin\AppData\Local\Programs\Python\Python312\pythonw.exe"
$script = "C:\Users\admin\Doubao\chats\2026-12-01\new-chat-5\dnsguard\doh_proxy.py"
schtasks /create /tn DohGuard /tr "`"$py`" `"$script`"" /sc onlogon /rl highest /f
powershell -ExecutionPolicy Bypass -File C:\ProgramData\AGHMerged\uninstall.ps1
```

## 重新编译

```powershell
.\build.ps1
```

需要 Go 1.27+。`../src` 里已经补了 Windows 平台实现
（`aghos/os_windows.go`、`syslog_windows.go`、`user_windows.go`、`permcheck/*_windows.go`、
`aghrenameio/renameio_windows.go`、`arpdb/arpdb_windows.go`、`ossvc/os_windows.go`、`aghnet/net_windows.go`），
原仓库只保留了 unix 实现，不加这些编不出 Windows 版。
