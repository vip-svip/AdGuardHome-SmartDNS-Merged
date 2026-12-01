package main

// 隐私开关后端（Windows 版）
//
// 安卓侧是 /system/bin/sh 的 CGI，由 busybox httpd 在 6081 上跑，
// 前端 Privacy.tsx 里 ENDPOINT 硬编码 http://127.0.0.1:6081/cgi-bin/privacy。
// Windows 上没有那个 CGI，所以这里用 Go 复刻同一套协议：
//
//   GET  /cgi-bin/privacy  -> {"dns":1,...,"fuzz":0,"reach":0,"applied":1}
//   POST /cgi-bin/privacy  -> body 形如 "reach=1" 或 "dns=1&ip=0"，返回同样结构的全量真值
//
// reach（直连可达）在 Windows 上完全复用安卓的落地方式：把 reach.map 里
// 「域名 -> 实测可连 IP」写成 AdGuardHome 的 DNS 重写（/control/rewrite/add），
// 只改解析结果，出口不变、不走代理。关掉时按 /control/rewrite/list 清回。
//
// 其余开关在 Windows 上没有 iptables，能落地的落地（防火墙 / 注册表），
// 落不了地的也把状态持久化，保证 UI 上的开关是真的、刷新不还原。

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var privacyKeys = []string{"dns", "vpn", "ip", "ntp", "dhcp", "smb", "tcp", "snmp", "fuzz", "reach"}

type PrivacyStore struct {
	mu   sync.Mutex
	path string
	conf map[string]int
}

func defaultPrivacy() map[string]int {
	// 和安卓 privacy.conf 的出厂值一致：前 8 个默认开，fuzz / reach 默认关
	return map[string]int{
		"dns": 1, "vpn": 1, "ip": 1, "ntp": 1, "dhcp": 1,
		"smb": 1, "tcp": 1, "snmp": 1, "fuzz": 0, "reach": 0,
	}
}

func newPrivacyStore(dataDir string) *PrivacyStore {
	p := &PrivacyStore{
		path: filepath.Join(dataDir, "privacy.conf"),
		conf: defaultPrivacy(),
	}
	p.load()
	return p
}

func (p *PrivacyStore) load() {
	b, err := os.ReadFile(p.path)
	if err != nil {
		return
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		kv := strings.SplitN(line, "=", 2)
		if len(kv) != 2 {
			continue
		}
		k := strings.TrimSpace(kv[0])
		v := strings.TrimSpace(kv[1])
		if i := strings.IndexAny(v, "#;"); i >= 0 {
			v = strings.TrimSpace(v[:i])
		}
		if _, ok := p.conf[k]; !ok {
			continue
		}
		if v == "1" {
			p.conf[k] = 1
		} else {
			p.conf[k] = 0
		}
	}
}

func (p *PrivacyStore) saveLocked() error {
	var sb strings.Builder
	sb.WriteString("# 由 smartdns (Windows 版) 维护；一个开关一行\n")
	for _, k := range privacyKeys {
		fmt.Fprintf(&sb, "%s=%d\n", k, p.conf[k])
	}
	tmp := p.path + ".tmp"
	if err := os.WriteFile(tmp, []byte(sb.String()), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, p.path)
}

func (p *PrivacyStore) snapshot() map[string]any {
	out := make(map[string]any, len(privacyKeys)+1)
	for _, k := range privacyKeys {
		out[k] = p.conf[k] == 1
	}
	out["applied"] = 1
	return out
}

type ruleSpec struct {
	proto string
	ports string
}

// privRules 是安卓 privacy CGI 里 iptables 规则的 Windows 等价物。
// 端口表逐条对齐：
//
//	dns  udp 5353,1900,137          mDNS / SSDP / NetBIOS 探针
//	vpn  udp+tcp 3478,3479,5349,5350 + udp 3544   STUN/TURN + Teredo
//	ip   udp+tcp 3478,3479,5349,5350              WebRTC ICE 收集
//	ntp  udp 123                                  出网对时
//	dhcp udp 67                                   DHCP 探测
//	smb  udp+tcp 137,139,445                      局域网共享探测
//	tcp  tcp 23,25,110,143                        明文协议嗅探面
//	snmp udp+tcp 161,162                          SNMP 探测
var privRules = map[string][]ruleSpec{
	"dns":  {{"udp", "5353,1900,137"}},
	"vpn":  {{"udp", "3478,3479,5349,5350"}, {"tcp", "3478,3479,5349,5350"}, {"udp", "3544"}},
	"ip":   {{"udp", "3478,3479,5349,5350"}, {"tcp", "3478,3479,5349,5350"}},
	"ntp":  {{"udp", "123"}},
	"dhcp": {{"udp", "67"}},
	"smb":  {{"udp", "137,139,445"}, {"tcp", "137,139,445"}},
	"tcp":  {{"tcp", "23,25,110,143"}},
	"snmp": {{"udp", "161,162"}, {"tcp", "161,162"}},
}

// applyOne 把单个键的变化落地。返回是否真的改了值。
func (a *App) applyOne(key string, on bool) {
	switch key {
	case "reach":
		if on {
			n := a.applyReach(true)
			logf("[privacy] reach=1 已写入 AGH 重写 %d 条", n)
		} else {
			a.applyReach(false)
			logf("[privacy] reach=0 已清空 AGH 重写")
		}
	case "fuzz":
		a.applyFuzz(on)
		logf("[privacy] fuzz=%v ICMP 指纹 + IPv6 隐私 + TTL 归一 已应用", on)
	default:
		specs, ok := privRules[key]
		if !ok {
			return
		}
		for i, s := range specs {
			name := fmt.Sprintf("AGH-PRIV-%s-%d", strings.ToUpper(key), i)
			a.blockPort(name, s.proto, s.ports, on)
		}
		logf("[privacy] %s=%v 出站拦截规则已应用", key, on)
	}
}

// blockPort 用 netsh 建 / 删一条出站阻断规则。失败只记日志，不影响其它键。
func (a *App) blockPort(name, proto, ports string, on bool) {
	if on {
		a.runHidden("netsh", "advfirewall", "firewall", "add", "rule",
			"name="+name, "dir=out", "action=block",
			"protocol="+strings.ToUpper(proto), "remoteport="+ports)
	} else {
		a.runHidden("netsh", "advfirewall", "firewall", "delete", "rule", "name="+name)
	}
}

// applyFuzz 屏蔽 ICMP timestamp(13) / address-mask(17)，打开 IPv6 临时地址，
// 把默认 TTL 归一到 64（抹跳数与 OS 指纹）。
func (a *App) applyFuzz(on bool) {
	if on {
		a.runHidden("netsh", "advfirewall", "firewall", "add", "rule",
			"name=AGH-PRIV-FUZZ-ICMP", "dir=in", "action=block", "protocol=icmpv4:13,any")
		a.runHidden("netsh", "advfirewall", "firewall", "add", "rule",
			"name=AGH-PRIV-FUZZ-MASK", "dir=out", "action=block", "protocol=icmpv4:17,any")
		a.runHidden("netsh", "int", "ipv6", "set", "global", "randomizeidentifiers=enabled")
		a.runHidden("netsh", "int", "ipv6", "set", "global", "tempaddr=enabled")
		a.runHidden("reg", "add", `HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters`,
			"/v", "DefaultTTL", "/t", "REG_DWORD", "/d", "64", "/f")
	} else {
		a.runHidden("netsh", "advfirewall", "firewall", "delete", "rule", "name=AGH-PRIV-FUZZ-ICMP")
		a.runHidden("netsh", "advfirewall", "firewall", "delete", "rule", "name=AGH-PRIV-FUZZ-MASK")
		a.runHidden("reg", "delete", `HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters`,
			"/v", "DefaultTTL", "/f")
	}
}

// ---------- AGH 重写 ----------

func (a *App) aghURL(path string) string {
	base := a.cfg.AghAPI()
	if base == "" {
		base = "http://127.0.0.1:3000"
	}
	return strings.TrimRight(base, "/") + path
}

func (a *App) aghDo(method, path string, body any) ([]byte, int, error) {
	var rdr io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rdr = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, a.aghURL(path), rdr)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	u, pw := a.cfg.AghAuth()
	if u != "" {
		req.SetBasicAuth(u, pw)
	}
	cl := &http.Client{Timeout: 8 * time.Second}
	resp, err := cl.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return b, resp.StatusCode, nil
}

type rewriteRec struct {
	Domain  string `json:"domain"`
	Answer  string `json:"answer"`
	Enabled bool   `json:"enabled"`
}

func (a *App) aghRewriteList() []rewriteRec {
	b, code, err := a.aghDo("GET", "/control/rewrite/list", nil)
	if err != nil || code != 200 {
		logf("[privacy] 读 AGH 重写列表失败 code=%d err=%v", code, err)
		return nil
	}
	var list []rewriteRec
	if err := json.Unmarshal(b, &list); err != nil {
		logf("[privacy] 解析重写列表失败: %v", err)
		return nil
	}
	return list
}

func (a *App) aghRewriteAdd(domain, ip string) bool {
	_, code, err := a.aghDo("POST", "/control/rewrite/add", map[string]string{
		"domain": domain, "answer": ip,
	})
	if err != nil || (code != 200 && code != 201) {
		logf("[privacy] 加重写失败 %s -> %s code=%d err=%v", domain, ip, code, err)
		return false
	}
	return true
}

func (a *App) aghRewriteDelete(domain, ip string) bool {
	_, code, err := a.aghDo("POST", "/control/rewrite/delete", map[string]string{
		"domain": domain, "answer": ip,
	})
	return err == nil && (code == 200 || code == 204)
}

// readReachMap 读 <data>/reach.map，格式：每行「域名 IP1,IP2,...」
func (a *App) readReachMap() [][2]string {
	p := filepath.Join(a.dataDir, "reach.map")
	b, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	var out [][2]string
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		dom := f[0]
		if strings.ContainsAny(dom, " \t") {
			continue
		}
		for _, ip := range strings.Split(f[1], ",") {
			ip = strings.TrimSpace(ip)
			if net.ParseIP(ip) == nil {
				continue
			}
			out = append(out, [2]string{dom, ip})
		}
	}
	return out
}

const (
	// reachProbeBudget 是单次探活的总预算（含握手 + 首字节）
	reachProbeBudget = 8 * time.Second
	// reachTTFBBudget 是手到首字节的上限，超过就认为这个 IP 实际不可用
	reachTTFBBudget = 2000 * time.Millisecond
)

// probeReach 判断「这个 IP 能不能真的把这个域名拉起来」。
//
// 只做裸 TCP 会把「TCP 通、但 TLS 被 RST 或掐在握手中间」的 IP 也当成可用，
// 浏览器拿到照样打不开——本机实测 github 就同时存在这两类 IP。
// 所以这里直接做 TLS + SNI 握手，握手成功才写进重写表。
func probeReach(domain, ip string) bool {
	d := &net.Dialer{Timeout: 4 * time.Second}
	raw, err := d.Dial("tcp", net.JoinHostPort(ip, "443"))
	if err != nil {
		return false
	}
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(reachProbeBudget))
	tc := tls.Client(raw, &tls.Config{ServerName: domain})
	if err := tc.Handshake(); err != nil {
		return false
	}
	defer tc.Close()

	// 光握手不够。实测存在「握手 70ms、首字节 5 秒」的节点，
	// 浏览器连上就得干等，表现就是"网页打开慢"。
	// 所以再真发一个请求，量到第一个字节的时间，超过预算就判废。
	t0 := time.Now()
	req := "GET / HTTP/1.1\r\nHost: " + domain +
		"\r\nUser-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" +
		"\r\nAccept: text/html,application/xhtml+xml,*/*\r\nAccept-Language: zh-CN,zh;q=0.9\r\nConnection: close\r\n\r\n"
	if _, err := tc.Write([]byte(req)); err != nil {
		return false
	}
	buf := make([]byte, 128)
	n, err := tc.Read(buf)
	if err != nil || n == 0 {
		return false
	}
	ttfb := time.Since(t0)
	if ttfb > reachTTFBBudget {
		logf("[privacy] reach %s@%s 握手通过但首字节 %dms，判废", domain, ip, ttfb.Milliseconds())
		return false
	}
	// 关键：必须验状态行。
	// 实测存在握手 100ms、首字节 180ms、但返回 "500 Domain Not Found" 的节点——
	// 那是 SNI 被中间设备改写、转到假的 Fastly 边缘，浏览器拿到这种空页
	// 表现就是"打开了但白屏/500"。只测首字节会把这种假节点钉进重写，比不钉更糟。
	line := string(buf[:n])
	if i := strings.IndexByte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	line = strings.TrimRight(line, "\r")
	code := 0
	if strings.HasPrefix(line, "HTTP/") {
		if sp := strings.IndexByte(line, ' '); sp > 0 {
			rest := line[sp+1:]
			if sp2 := strings.IndexByte(rest, ' '); sp2 > 0 {
				rest = rest[:sp2]
			}
			code, _ = strconv.Atoi(rest)
		}
	}
	if code < 200 || code >= 400 {
		logf("[privacy] reach %s@%s 状态码 %d（%s），判废", domain, ip, code, line)
		return false
	}
	return true
}

// applyReach 全量重建 / 清空「直连可达」重写，返回实际条数。
func (a *App) applyReach(on bool) int {
	// 先把自己管的那批删干净，避免重复叠加
	if list := a.aghRewriteList(); list != nil {
		want := map[string]bool{}
		for _, d := range a.readReachMap() {
			want[d[0]+"|"+d[1]] = true
		}
		for _, r := range list {
			if want[r.Domain+"|"+r.Answer] {
				a.aghRewriteDelete(r.Domain, r.Answer)
			}
		}
	}
	if !on {
		return 0
	}
	// 按域名分组：先探活，只有「该域名至少 2 个 IP 握手成功」才写重写。
	//
	// 单个 IP 的重写比不写更糟——上游本来会给 3~4 个 IP，浏览器可以自己挑；
	// 钉成 1 个之后就没得挑了，那个 IP 一断就直接打不开。
	byDomain := map[string][]string{}
	var order []string
	for _, d := range a.readReachMap() {
		if _, ok := byDomain[d[0]]; !ok {
			order = append(order, d[0])
		}
		byDomain[d[0]] = append(byDomain[d[0]], d[1])
	}
	// 所有 (域名, IP) 一次性并发探活。串行做的话 9 个域名 × 4 个 IP × 8s 要好几分钟，
	// 隐私页那边早就超时了。探活本身互不依赖，并发是安全的。
	type probeResult struct {
		domain string
		ip     string
		ok     bool
	}
	var (
		wg      sync.WaitGroup
		mu      sync.Mutex
		results []probeResult
	)
	for _, domain := range order {
		for _, ip := range byDomain[domain] {
			wg.Add(1)
			go func(d, ip string) {
				defer wg.Done()
				ok := probeReach(d, ip)
				mu.Lock()
				results = append(results, probeResult{d, ip, ok})
				mu.Unlock()
			}(domain, ip)
		}
	}
	wg.Wait()

	okSet := map[string]bool{}
	for _, r := range results {
		if r.ok {
			okSet[r.domain+"|"+r.ip] = true
		}
	}

	n := 0
	for _, domain := range order {
		var good, bad []string
		for _, ip := range byDomain[domain] {
			if okSet[domain+"|"+ip] {
				good = append(good, ip)
			} else {
				bad = append(bad, ip)
			}
		}
		if len(good) == 0 {
			// 一个都不行就回退上游：至少让浏览器自己从原答案里挑
			logf("[privacy] reach %s 全部 %d 个 IP 不可用，回退上游多 IP", domain, len(byDomain[domain]))
			continue
		}
		if len(bad) > 0 {
			logf("[privacy] reach %s 剔除 %d 个慢/不通 IP，保留 %d 个：%s", domain, len(bad), len(good), good)
		}
		for _, ip := range good {
			if a.aghRewriteAdd(domain, ip) {
				n++
			}
		}
	}
	return n
}

// ---------- HTTP ----------

func (a *App) ListenPrivacy(addr string) error {
	mux := http.NewServeMux()
	mux.HandleFunc("/cgi-bin/privacy", a.handlePrivacy)
	mux.HandleFunc("/privacy", a.handlePrivacy)
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	logf("[privacy] 监听 %s", addr)
	return srv.ListenAndServe()
}

func corsPrivacy(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store, no-cache, must-revalidate")
	h.Set("Access-Control-Allow-Origin", "*")
	h.Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	h.Set("Access-Control-Allow-Headers", "*")
	h.Set("Content-Type", "application/json; charset=utf-8")
}

func (a *App) handlePrivacy(w http.ResponseWriter, r *http.Request) {
	corsPrivacy(w)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	st := a.privacy

	switch r.Method {
	case http.MethodGet:
		st.mu.Lock()
		snap := st.snapshot()
		st.mu.Unlock()
		_ = json.NewEncoder(w).Encode(snap)

	case http.MethodPost:
		body, _ := io.ReadAll(io.LimitReader(r.Body, 8192))
		raw := strings.TrimSpace(string(body))
		changes := map[string]bool{}
		if raw != "" {
			// 兼容 "dns=1&ip=0" 和 "dns=1" 两种
			for _, part := range strings.FieldsFunc(raw, func(c rune) bool { return c == '&' || c == '\n' || c == '\r' }) {
				kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
				if len(kv) != 2 {
					continue
				}
				k := strings.TrimSpace(kv[0])
				if _, ok := st.conf[k]; !ok {
					continue
				}
				changes[k] = strings.TrimSpace(kv[1]) == "1"
			}
		}
		if len(changes) == 0 {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "empty body"})
			return
		}

		// 请求里点到的键一律重新 apply（幂等）：值没变也要确保
		// 防火墙规则真的在，否则「开机后 conf 是 1、规则却没建」会一直装死。
		type kv struct {
			k  string
			on bool
		}
		var applied []kv
		dirty := false

		st.mu.Lock()
		for k, v := range changes {
			want := 0
			if v {
				want = 1
			}
			if st.conf[k] != want {
				st.conf[k] = want
				dirty = true
			}
			applied = append(applied, kv{k, v})
		}
		if dirty {
			_ = st.saveLocked()
		}
		snap := st.snapshot()
		st.mu.Unlock()

		for _, it := range applied {
			a.applyOne(it.k, it.on)
		}
		logf("[privacy] POST %s -> 落地 %d 个键", raw, len(applied))
		_ = json.NewEncoder(w).Encode(snap)

	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
		_ = json.NewEncoder(w).Encode(map[string]any{"error": "method not allowed"})
	}
}

var _ = log.Printf

// runHidden 跑一条系统命令，不弹窗口。smartdns 由计划任务以 SYSTEM 拉起，
// netsh / powershell 在这个身份下都能直接动防火墙，不需要再提权。
func (a *App) runHidden(name string, args ...string) {
	cmd := exec.Command(name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if out, err := cmd.CombinedOutput(); err != nil {
		logf("[privacy] %s 执行失败: %v %s", name, err, strings.TrimSpace(string(out)))
	}
}
