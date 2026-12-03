package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

// ---------- 缓存 ----------

type cacheEntry struct {
	resp []byte
	exp  time.Time
}

// Cache 是 TTL 缓存，按 qname+qtype+qclass 做键。
type Cache struct {
	mu   sync.RWMutex
	m    map[string]cacheEntry
	max  int
	hits int64
	miss int64
}

func newCache() *Cache { return &Cache{m: make(map[string]cacheEntry), max: 20000} }

func (c *Cache) key(q []byte) string {
	name, qtype, qclass, _, ok := dnsQuestion(q)
	if !ok {
		return ""
	}
	return name + "|" + itoa(int(qtype)) + "|" + itoa(int(qclass))
}

func (c *Cache) Get(q []byte) ([]byte, bool) {
	k := c.key(q)
	if k == "" {
		return nil, false
	}
	c.mu.RLock()
	e, ok := c.m[k]
	c.mu.RUnlock()
	if !ok || time.Now().After(e.exp) {
		if ok {
			c.mu.Lock()
			delete(c.m, k)
			c.mu.Unlock()
		}
		c.mu.Lock()
		c.miss++
		c.mu.Unlock()
		return nil, false
	}
	resp := make([]byte, len(e.resp))
	copy(resp, e.resp)
	// 改写事务 ID 成请求的
	if len(q) >= 2 && len(resp) >= 2 {
		copy(resp[0:2], q[0:2])
	}
	c.mu.Lock()
	c.hits++
	c.mu.Unlock()
	return resp, true
}

func (c *Cache) Put(q, resp []byte) {
	k := c.key(q)
	if k == "" || len(resp) < 12 {
		return
	}
	// SERVFAIL / REFUSED 不缓存
	rcode := resp[3] & 0x0F
	if rcode == 2 || rcode == 5 {
		return
	}
	ttl := minTTL(resp)
	if ttl == 0 {
		ttl = 60
	}
	if ttl < 30 {
		ttl = 30
	}
	if ttl > 86400 {
		ttl = 86400
	}
	c.mu.Lock()
	if len(c.m) >= c.max {
		// 简单淘汰：随机删 1/8
		n := 0
		for kk := range c.m {
			delete(c.m, kk)
			n++
			if n > c.max/8 {
				break
			}
		}
	}
	cp := make([]byte, len(resp))
	copy(cp, resp)
	c.m[k] = cacheEntry{resp: cp, exp: time.Now().Add(time.Duration(ttl) * time.Second)}
	c.mu.Unlock()
}

func (c *Cache) Len() int {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return len(c.m)
}

func (c *Cache) Flush() {
	c.mu.Lock()
	c.m = make(map[string]cacheEntry)
	c.mu.Unlock()
}

func (c *Cache) Domains() []string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make([]string, 0, len(c.m))
	for k := range c.m {
		if i := strings.IndexByte(k, '|'); i > 0 {
			out = append(out, k[:i])
		}
	}
	return out
}

func (c *Cache) HitRate() (hits, miss int64) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.hits, c.miss
}

// ---------- DNS 服务器 ----------

// DNSServer 监听 UDP+TCP，把查询并发转给上游并缓存应答。
type DNSServer struct {
	cfg   *Config
	cache *Cache
	stats *Stats
	upOK  sync.Map // upstream addr -> bool
}

func (s *DNSServer) ListenAndServe(addr string) error {
	pc, err := net.ListenPacket("udp", addr)
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		_ = pc.Close()
		return err
	}
	log.Printf("[dns] 监听 %s (udp+tcp)", addr)
	go s.serveTCP(ln)
	return s.serveUDP(pc)
}

func (s *DNSServer) serveUDP(pc net.PacketConn) error {
	buf := make([]byte, 4096)
	for {
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			return err
		}
		if n < 12 {
			continue
		}
		q := make([]byte, n)
		copy(q, buf[:n])
		go func(q []byte, addr net.Addr) {
			resp := s.resolve(q, addr.String())
			if resp != nil {
				_, _ = pc.WriteTo(resp, addr)
			}
		}(q, addr)
	}
}

func (s *DNSServer) serveTCP(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			defer c.Close()
			for {
				_ = c.SetDeadline(time.Now().Add(10 * time.Second))
				var hdr [2]byte
				if _, err := readFull(c, hdr[:]); err != nil {
					return
				}
				l := int(binary.BigEndian.Uint16(hdr[:]))
				if l < 12 || l > 4096 {
					return
				}
				q := make([]byte, l)
				if _, err := readFull(c, q); err != nil {
					return
				}
				resp := s.resolve(q, c.RemoteAddr().String())
				if resp == nil {
					return
				}
				out := make([]byte, 2+len(resp))
				binary.BigEndian.PutUint16(out[0:2], uint16(len(resp)))
				copy(out[2:], resp)
				if _, err := c.Write(out); err != nil {
					return
				}
			}
		}(conn)
	}
}

func (s *DNSServer) resolve(q []byte, client string) []byte {
	name, _, _, _, ok := dnsQuestion(q)
	if ok {
		s.stats.addQuery(name, clientOf(client))
	}
	if resp, hit := s.cache.Get(q); hit {
		s.stats.addCached()
		resp = sortAnswers(resp, name)
		return resp
	}
	resp, err := s.queryUpstream(q)
	if err != nil || resp == nil {
		return servfail(q)
	}
	s.cache.Put(q, resp)
	resp = sortAnswers(resp, name)
	return resp
}

func (s *DNSServer) queryUpstream(q []byte) ([]byte, error) {
	ups := s.cfg.Upstreams()
	if len(ups) == 0 {
		return nil, errNoUpstream
	}
	var enc, plain []string
	for _, u := range ups {
		if strings.HasPrefix(u, "https://") || strings.HasPrefix(u, "tls://") {
			enc = append(enc, u)
		} else {
			plain = append(plain, u)
		}
	}
	// 加密上游优先：明文 53 是投毒/污染唯一能伸手的地方
	if len(enc) > 0 {
		if b, err := raceUpstreams(enc, q); err == nil {
			return b, nil
		}
	}
	return raceUpstreams(plain, q)
}

func raceUpstreams(ups []string, q []byte) ([]byte, error) {
	if len(ups) == 0 {
		return nil, errNoUpstream
	}
	type result struct {
		b   []byte
		err error
	}
	ch := make(chan result, len(ups))
	for _, u := range ups {
		go func(u string) {
			b, err := queryOne(u, q)
			if err != nil {
				log.Printf("[upstream] %s 失败: %v", u, err)
			}
			ch <- result{b, err}
		}(u)
	}
	var lastErr error = errNoUpstream
	for i := 0; i < len(ups); i++ {
		r := <-ch
		if r.err != nil {
			lastErr = r.err
			continue
		}
		if len(r.b) < 12 {
			continue
		}
		if rcode := r.b[3] & 0x0F; rcode == 2 {
			lastErr = errServfail
			continue
		}
		return r.b, nil
	}
	return nil, lastErr
}

func queryOne(up string, q []byte) ([]byte, error) {
	switch {
	case strings.HasPrefix(up, "https://"):
		return queryDoH(up, q)
	case strings.HasPrefix(up, "tls://"):
		return queryDoT(strings.TrimPrefix(up, "tls://"), q)
	}
	return queryUDP(up, q)
}

func queryUDP(up string, q []byte) ([]byte, error) {
	conn, err := net.DialTimeout("udp", up, 6*time.Second)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(6 * time.Second))
	if _, err := conn.Write(q); err != nil {
		return nil, err
	}
	buf := make([]byte, 4096)
	n, err := conn.Read(buf)
	if err != nil {
		return nil, err
	}
	out := make([]byte, n)
	copy(out, buf[:n])
	return out, nil
}

// queryDoH 发 RFC 8484 的 application/dns-message POST。
func queryDoH(url string, q []byte) ([]byte, error) {
	req, err := http.NewRequest("POST", url, bytes.NewReader(q))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	req.Header.Set("User-Agent", "smartdns-win/1.2026")
	resp, err := dohClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("doh %s: status %d", url, resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 65535))
}

func queryDoT(addr string, q []byte) ([]byte, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		host, port = addr, "853"
	}
	ip := host
	if net.ParseIP(host) == nil {
		if ip, err = resolveViaBootstrap(host); err != nil {
			return nil, err
		}
	}
	d := &net.Dialer{Timeout: 6 * time.Second}
	raw, err := d.Dial("tcp", net.JoinHostPort(ip, port))
	if err != nil {
		return nil, err
	}
	tc := tls.Client(raw, &tls.Config{ServerName: host})
	if err := tc.Handshake(); err != nil {
		_ = raw.Close()
		return nil, err
	}
	defer tc.Close()
	_ = tc.SetDeadline(time.Now().Add(10 * time.Second))
	frame := make([]byte, 2+len(q))
	binary.BigEndian.PutUint16(frame[0:2], uint16(len(q)))
	copy(frame[2:], q)
	if _, err := tc.Write(frame); err != nil {
		return nil, err
	}
	hdr := make([]byte, 2)
	if _, err := io.ReadFull(tc, hdr); err != nil {
		return nil, err
	}
	n := int(binary.BigEndian.Uint16(hdr))
	out := make([]byte, n)
	if _, err := io.ReadFull(tc, out); err != nil {
		return nil, err
	}
	return out, nil
}

// dohClient 自己解 DoH 域名，避免走系统 DNS 形成环路。
var dohClient = &http.Client{
	Timeout: 12 * time.Second,
	Transport: &http.Transport{
		Proxy:             nil,
		ForceAttemptHTTP2: true,
		DialTLSContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			cands := []string{host}
			if net.ParseIP(host) == nil {
				cands = bootstrapCandidates(host)
				if len(cands) == 0 {
					return nil, fmt.Errorf("no candidate addr for %s", host)
				}
			}
			var lastErr error
			for _, ip := range cands {
				d := &net.Dialer{Timeout: 6 * time.Second}
				raw, derr := d.DialContext(ctx, "tcp", net.JoinHostPort(ip, port))
				if derr != nil {
					lastErr = derr
					continue
				}
				tc := tls.Client(raw, &tls.Config{ServerName: host})
				if herr := tc.HandshakeContext(ctx); herr != nil {
					_ = raw.Close()
					lastErr = herr
					continue
				}
				return tc, nil
			}
			if lastErr == nil {
				lastErr = fmt.Errorf("dial %s failed", host)
			}
			return nil, lastErr
		},
	},
}

// dohPinned 是 DoH 主机的钉死地址，允许一个域名挂多个（逗号分隔），拨号时按序重试。
//
// 2026-12 实测：本机所在出口对 IPv4 的 TCP 做定向丢弃——连 110.242.68.66
// （百度）的 80/443/22 全部 SYN 无响应，14.215.177.39（QQ）同样，只有
// 223.5.5.5 这类白名单 IP 能通；而 IPv6 完整放行（2400:3200::1 跑 DoH
// 稳定 160~190ms，2400:3200:baba::1 备用）。
// 所以这里钉的是 IPv6。TLS 证书校验兜住身份，钉 IP 不降低安全性。
var dohPinned = map[string]string{
	"doh.pub":        "2402:4e00::,2402:4e01::",
	"dns.alidns.com": "2400:3200::1,2400:3200:baba::1",
	"doh.360.cn":     "240e:5a::6666,101.226.4.6",
}

type bootEntry struct {
	ip  string
	exp time.Time
}

var bootCache sync.Map

// bootstrapCandidates 返回某个 DoH/DoT 主机的全部候选地址，按优先顺序。
// 拨号方逐个尝试，前一个不通就换下一个——本机这条出口的 IPv6 也会抖动，
// 单钉一个地址会在抖动窗口里整段解析失败。
func bootstrapCandidates(host string) []string {
	if ip, ok := dohPinned[host]; ok {
		var out []string
		for _, p := range strings.Split(ip, ",") {
			if p = strings.TrimSpace(p); p != "" {
				out = append(out, p)
			}
		}
		if len(out) > 0 {
			return out
		}
	}
	if v, ok := bootCache.Load(host); ok {
		e := v.(bootEntry)
		if time.Now().Before(e.exp) {
			return []string{e.ip}
		}
	}
	// 明文 bootstrap（只用来找 DoH/DoT 服务器自己的地址，拿错只是握手失败，
	// 不会把假答案喂给客户端）。先问 AAAA 再问 A：IPv6 出口质量明显更好。
	servers := []string{"223.5.5.5:53", "223.6.6.6:53", "119.29.29.29:53"}
	var lastErr error
	for _, qt := range []uint16{28, 1} {
		q := buildQuery(host, qt, uint16(time.Now().UnixNano()))
		for _, srv := range servers {
			b, err := queryUDP(srv, q)
			if err != nil {
				lastErr = err
				continue
			}
			var ips []string
			if qt == 28 {
				ips = parseAAAARecords(b)
			} else {
				ips = parseARecords(b)
			}
			if len(ips) == 0 {
				lastErr = fmt.Errorf("no addr for %s (qtype %d) via %s", host, qt, srv)
				continue
			}
			bootCache.Store(host, bootEntry{ips[0], time.Now().Add(10 * time.Minute)})
			return ips
		}
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("bootstrap failed for %s", host)
	}
	return nil
}

// resolveViaBootstrap 用明文 53 查 DoH/DoT 服务器自己的地址（这里的污染不影响
// 后续的 TLS 校验，拿错 IP 只是握手失败，不会把假答案喂给客户端）。
func resolveViaBootstrap(host string) (string, error) {
	c := bootstrapCandidates(host)
	if len(c) == 0 {
		return "", fmt.Errorf("bootstrap failed for %s", host)
	}
	return c[0], nil
}

func buildQuery(host string, qtype, id uint16) []byte {
	buf := make([]byte, 12, 12+len(host)+6)
	binary.BigEndian.PutUint16(buf[0:2], id)
	binary.BigEndian.PutUint16(buf[2:4], 0x0100)
	binary.BigEndian.PutUint16(buf[4:6], 1)
	for _, part := range strings.Split(host, ".") {
		buf = append(buf, byte(len(part)))
		buf = append(buf, part...)
	}
	buf = append(buf, 0x00, byte(qtype>>8), byte(qtype), 0x00, 0x01)
	return buf
}

func parseARecords(msg []byte) []string {
	if len(msg) < 12 {
		return nil
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	off := 12
	for i := 0; i < qd; i++ {
		n, ok := skipName(msg, off)
		if !ok || n+4 > len(msg) {
			return nil
		}
		off = n + 4
	}
	var out []string
	for i := 0; i < an; i++ {
		n, ok := skipName(msg, off)
		if !ok || n+10 > len(msg) {
			return out
		}
		typ := binary.BigEndian.Uint16(msg[n : n+2])
		rdlen := int(binary.BigEndian.Uint16(msg[n+8 : n+10]))
		rd := n + 10
		if rd+rdlen > len(msg) {
			return out
		}
		if typ == 1 && rdlen == 4 {
			out = append(out, net.IP(msg[rd:rd+4]).String())
		}
		off = rd + rdlen
	}
	return out
}

// parseAAAARecords 从响应里取全部 AAAA（type 28）。
func parseAAAARecords(msg []byte) []string {
	if len(msg) < 12 {
		return nil
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	off := 12
	for i := 0; i < qd; i++ {
		n, ok := skipName(msg, off)
		if !ok || n+4 > len(msg) {
			return nil
		}
		off = n + 4
	}
	var out []string
	for i := 0; i < an; i++ {
		n, ok := skipName(msg, off)
		if !ok || n+10 > len(msg) {
			return out
		}
		typ := binary.BigEndian.Uint16(msg[n : n+2])
		rdlen := int(binary.BigEndian.Uint16(msg[n+8 : n+10]))
		rd := n + 10
		if rd+rdlen > len(msg) {
			return out
		}
		if typ == 28 && rdlen == 16 {
			out = append(out, net.IP(msg[rd:rd+16]).String())
		}
		off = rd + rdlen
	}
	return out
}

// ---------- DNS 报文工具 ----------

// dnsQuestion 解析第一个 question，返回小写域名、类型、类、结束偏移。
func dnsQuestion(msg []byte) (name string, qtype, qclass uint16, qend int, ok bool) {
	if len(msg) < 12 {
		return "", 0, 0, 0, false
	}
	off := 12
	var labels []string
	for {
		if off >= len(msg) {
			return "", 0, 0, 0, false
		}
		l := int(msg[off])
		if l == 0 {
			off++
			break
		}
		if l&0xC0 != 0 {
			return "", 0, 0, 0, false
		}
		off++
		if off+l > len(msg) || l > 63 {
			return "", 0, 0, 0, false
		}
		labels = append(labels, string(msg[off:off+l]))
		off += l
		if len(labels) > 127 {
			return "", 0, 0, 0, false
		}
	}
	if off+4 > len(msg) {
		return "", 0, 0, 0, false
	}
	qtype = binary.BigEndian.Uint16(msg[off : off+2])
	qclass = binary.BigEndian.Uint16(msg[off+2 : off+4])
	return strings.ToLower(strings.Join(labels, ".")), qtype, qclass, off + 4, true
}

// githubFallbackIPs 是实测能真正完成 HTTPS 的 GitHub 前端地址。
// 本出口对 github.com 的多数 A 记录做了 TCP 放行却在 HTTP 层丢包，
// 所以兜底表只收「HEAD 请求能拿到 2xx/3xx」的 IP，按可用性排序。
var githubFallbackIPs = []string{
	"140.82.121.4",
	"140.82.113.3",
	"140.82.114.3",
	"140.82.121.3",
	"20.205.243.166",
	"20.6.7.16",
}

var (
	fbMu  sync.Mutex
	fbIP  string
	fbExp time.Time
)

type probeRes struct {
	ok  bool
	exp time.Time
}

var (
	probeMu    sync.Mutex
	probeCache = map[string]probeRes{}
)

// cachedProbe 缓存探测结果 5 分钟，避免每条查询都重新握手。
func cachedProbe(key string, fn func() bool) bool {
	probeMu.Lock()
	if e, ok := probeCache[key]; ok && time.Now().Before(e.exp) {
		probeMu.Unlock()
		return e.ok
	}
	probeMu.Unlock()
	v := fn()
	probeMu.Lock()
	probeCache[key] = probeRes{v, time.Now().Add(90 * time.Second)}
	probeMu.Unlock()
	return v
}

func probeTCP(ip string, t time.Duration) bool {
	return cachedProbe("tcp:"+ip, func() bool {
		c, err := net.DialTimeout("tcp", net.JoinHostPort(ip, "443"), t)
		if err != nil {
			return false
		}
		_ = c.Close()
		return true
	})
}

// probeHTTPS 发一个真实 HEAD 请求。只测 TCP 握手会选到「假活」节点：
// 大量 GitHub IP 在这里握手成功但 HTTP 永远不回包。
func probeHTTPS(ip, host string, t time.Duration) bool {
	return cachedProbe("https:"+ip+":"+host, func() bool {
		tr := &http.Transport{
			TLSClientConfig: &tls.Config{ServerName: host, InsecureSkipVerify: true},
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{Timeout: t}).DialContext(ctx, "tcp", net.JoinHostPort(ip, "443"))
			},
			DisableKeepAlives: true,
		}
		defer tr.CloseIdleConnections()
		c := &http.Client{
			Transport: tr,
			Timeout:   t,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
		req, err := http.NewRequest(http.MethodHead, "https://"+host+"/", nil)
		if err != nil {
			return false
		}
		resp, err := c.Do(req)
		if err != nil {
			return false
		}
		resp.Body.Close()
		return resp.StatusCode >= 200 && resp.StatusCode < 400
	})
}

type aRR struct {
	ttlOff int
	rdata  int
}

// rankGithubIPs 按当前 TCP 可达性给候选地址排序，可连的排前面。
// 这条链路上 GitHub 前端 IP 的好坏在分钟级翻转（刚才 200 的 IP 几分钟后
// 443 直接黑洞），所以每次签发应答前用 500ms 快速探一遍，把坏的沉底，
// 避免客户端卡在第一个地址上空等到超时。
func rankGithubIPs() []string {
	good := make([]string, 0, len(githubFallbackIPs))
	bad := make([]string, 0, len(githubFallbackIPs))
	var mu sync.Mutex
	var wg sync.WaitGroup
	for _, ip := range githubFallbackIPs {
		wg.Add(1)
		go func(ip string) {
			defer wg.Done()
			ok := probeHTTPS(ip, "github.com", 1500*time.Millisecond)
			mu.Lock()
			if ok {
				good = append(good, ip)
			} else {
				bad = append(bad, ip)
			}
			mu.Unlock()
		}(ip)
	}
	wg.Wait()
	return append(good, bad...)
}

// expandGithub 把 github.com / www.github.com 的单条 A 应答扩成多条候选。
//
// 这个出口对 GitHub 前端 IP 的可用性在分钟级剧烈变化：同一个 IP 刚才
// 还能 200，几分钟后 443 直接无响应；curl / Go 能过而 Edge 超时的情况
// 也反复出现。任何"探测后只发一条"都会周期性失效，所以这里直接下发
// 整组实测地址，由浏览器按顺序自行回落 —— 把"整站打不开"降级为
// "偶尔多一次重试"。
//
// 只追加 A 记录（compress 指针指回 offset 12 的 qname），其余报文
// 结构、Additional（含 EDNS0 OPT）原样保留。
func expandGithub(resp []byte, ansEnd int, list []aRR, ips []string) []byte {
	if ansEnd <= 0 || ansEnd > len(resp) || len(list) == 0 || len(ips) == 0 {
		return resp
	}
	first := list[0]
	ttl := binary.BigEndian.Uint32(resp[first.ttlOff : first.ttlOff+4])
	if ttl > 30 {
		ttl = 30
		binary.BigEndian.PutUint32(resp[first.ttlOff:first.ttlOff+4], ttl)
	}
	if ip := net.ParseIP(ips[0]).To4(); ip != nil {
		copy(resp[first.rdata:first.rdata+4], ip)
	}

	extra := 0
	out := make([]byte, 0, len(resp)+16*len(ips))
	out = append(out, resp[:ansEnd]...)
	for _, s := range ips[1:] {
		ip := net.ParseIP(s).To4()
		if ip == nil {
			continue
		}
		out = append(out, 0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01)
		var tb [4]byte
		binary.BigEndian.PutUint32(tb[:], ttl)
		out = append(out, tb[:]...)
		out = append(out, 0x00, 0x04)
		out = append(out, ip...)
		extra++
	}
	out = append(out, resp[ansEnd:]...)

	an := binary.BigEndian.Uint16(out[6:8])
	binary.BigEndian.PutUint16(out[6:8], an+uint16(extra))
	return out
}

// isGitHubMain 只认 github.com / www.github.com。
// codeload / api / raw / gist 各自有独立节点，绝不能套用 github.com 的
// 探测方式和兜底表，否则会把能用的子域判死。
func isGitHubMain(qname string) bool {
	q := strings.ToLower(strings.TrimSuffix(qname, "."))
	return q == "github.com" || q == "www.github.com"
}

func isGitHubHost(qname string) bool {
	q := strings.ToLower(strings.TrimSuffix(qname, "."))
	return q == "github.com" || strings.HasSuffix(q, ".github.com")
}

// probeA 按域名选探测方式：github.com 用 HTTPS HEAD，其余用 TCP 443。
func probeA(ip, qname string) bool {
	if isGitHubMain(qname) {
		return probeHTTPS(ip, "github.com", 4*time.Second)
	}
	return probeTCP(ip, 1500*time.Millisecond)
}

// fallbackIP 返回一个当前真正可用的 GitHub 前端 IP（60 秒缓存）。
func fallbackIP(qname string) net.IP {
	if !isGitHubMain(qname) {
		return nil
	}
	now := time.Now()
	fbMu.Lock()
	if now.Before(fbExp) && fbIP != "" {
		ip := net.ParseIP(fbIP).To4()
		fbMu.Unlock()
		return ip
	}
	fbMu.Unlock()

	type res struct {
		ip string
		ok bool
	}
	ch := make(chan res, len(githubFallbackIPs))
	for _, ip := range githubFallbackIPs {
		go func(ip string) {
			ch <- res{ip, probeHTTPS(ip, "github.com", 4*time.Second)}
		}(ip)
	}
	best := ""
	for range githubFallbackIPs {
		r := <-ch
		if r.ok && best == "" {
			best = r.ip
		}
	}
	if best == "" {
		return nil
	}
	fbMu.Lock()
	fbIP = best
	fbExp = now.Add(60 * time.Second)
	fbMu.Unlock()
	return net.ParseIP(best).To4()
}

// sortAnswers 对齐安卓 smartdns 的应答策略：
//   - response-mode fastest-ip + speed-check-mode ping,tcp:443
//     => A 记录按 tcp:443 可达性排序，连得上的排前面
//   - rr-ttl-reply-max 300
//     => 下发给客户端的 TTL 不超过 300 秒（缓存内部仍按真实 TTL）
//
// 只动 RDATA 的 4 个字节，报文其余结构（名字压缩指针等）原样保留。
func sortAnswers(resp []byte, qname string) []byte {
	if len(resp) < 12 {
		return resp
	}
	qd := int(binary.BigEndian.Uint16(resp[4:6]))
	an := int(binary.BigEndian.Uint16(resp[6:8]))
	if an == 0 {
		return resp
	}
	off := 12
	for i := 0; i < qd; i++ {
		n, ok := skipName(resp, off)
		if !ok || n+4 > len(resp) {
			return resp
		}
		off = n + 4
	}
	var list []aRR
	for i := 0; i < an; i++ {
		n, ok := skipName(resp, off)
		if !ok || n+10 > len(resp) {
			return resp
		}
		typ := binary.BigEndian.Uint16(resp[n : n+2])
		rdlen := int(binary.BigEndian.Uint16(resp[n+8 : n+10]))
		rdata := n + 10
		if rdata+rdlen > len(resp) {
			return resp
		}
		if typ == 1 && rdlen == 4 {
			list = append(list, aRR{ttlOff: n + 4, rdata: rdata})
		}
		off = rdata + rdlen
	}
	for _, r := range list {
		if ttl := binary.BigEndian.Uint32(resp[r.ttlOff : r.ttlOff+4]); ttl > 300 {
			binary.BigEndian.PutUint32(resp[r.ttlOff:r.ttlOff+4], 300)
		}
	}
	if len(list) == 0 {
		return resp
	}

	// github.com / www.github.com：把单条 A 扩成多条候选，让客户端自己挑活的
	if isGitHubMain(qname) {
		return expandGithub(resp, off, list, rankGithubIPs())
	}

	raw := make([][4]byte, len(list))
	for i, r := range list {
		copy(raw[i][:], resp[r.rdata:r.rdata+4])
	}
	okIP := make([]bool, len(list))
	var wg sync.WaitGroup
	for i := range raw {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			okIP[i] = probeA(net.IP(raw[i][:]).String(), qname)
		}(i)
	}
	wg.Wait()

	// 单条 A 记录：原来这里直接 return（len(list) < 2），等于把上游给的
	// 唯一一条无条件下发。本出口正好会丢弃 github.com 的那一条，所以单条
	// 也必须探测，失败就换兜底。
	if len(list) == 1 {
		if !okIP[0] {
			if ip := fallbackIP(qname); ip != nil {
				copy(resp[list[0].rdata:list[0].rdata+4], ip)
			}
		}
		return resp
	}

	// 多条全不可达：把第一条换成兜底，至少留一条能连的
	any := false
	for _, v := range okIP {
		if v {
			any = true
			break
		}
	}
	if !any {
		if ip := fallbackIP(qname); ip != nil {
			copy(raw[0][:], ip)
			okIP[0] = true
		}
	}
	order := make([]int, 0, len(list))
	for i := range list {
		if okIP[i] {
			order = append(order, i)
		}
	}
	for i := range list {
		if !okIP[i] {
			order = append(order, i)
		}
	}
	for dst, src := range order {
		copy(resp[list[dst].rdata:list[dst].rdata+4], raw[src][:])
	}
	return truncateA(resp, 8)
}

func skipName(msg []byte, off int) (int, bool) {
	for i := 0; i < 128; i++ {
		if off >= len(msg) {
			return 0, false
		}
		l := int(msg[off])
		if l == 0 {
			return off + 1, true
		}
		if l&0xC0 == 0xC0 {
			if off+1 >= len(msg) {
				return 0, false
			}
			return off + 2, true
		}
		if l&0xC0 != 0 {
			return 0, false
		}
		off += 1 + l
		if off > len(msg) {
			return 0, false
		}
	}
	return 0, false
}

// minTTL 取 answer 段最小 TTL。
func minTTL(msg []byte) uint32 {
	if len(msg) < 12 {
		return 0
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	off := 12
	for i := 0; i < qd; i++ {
		var ok bool
		off, ok = skipName(msg, off)
		if !ok {
			return 0
		}
		off += 4
		if off > len(msg) {
			return 0
		}
	}
	var best uint32
	for i := 0; i < an; i++ {
		var ok bool
		off, ok = skipName(msg, off)
		if !ok || off+10 > len(msg) {
			break
		}
		ttl := binary.BigEndian.Uint32(msg[off+4 : off+8])
		rdlen := int(binary.BigEndian.Uint16(msg[off+8 : off+10]))
		off += 10 + rdlen
		if best == 0 || ttl < best {
			best = ttl
		}
	}
	return best
}

// servfail 用请求造一个 SERVFAIL 应答。
func servfail(q []byte) []byte {
	if len(q) < 12 {
		return nil
	}
	resp := make([]byte, 12)
	copy(resp[0:2], q[0:2])
	resp[2] = q[2]&0x01 | 0x80 // QR=1, 保留 RD
	resp[3] = 2                // RCODE=SERVFAIL
	return resp
}

func clientOf(s string) string {
	if h, _, err := net.SplitHostPort(s); err == nil {
		return h
	}
	return s
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [12]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}

func readFull(c net.Conn, b []byte) (int, error) {
	got := 0
	for got < len(b) {
		n, err := c.Read(b[got:])
		got += n
		if err != nil {
			return got, err
		}
	}
	return got, nil
}

var (
	errNoUpstream = errStr("no upstream configured")
	errServfail   = errStr("upstream servfail")
)

type errStr string

func (e errStr) Error() string { return string(e) }

// truncateA 按 max-reply-ip-num 语义，只保留前 max 条 A 记录。
// 前提：所有 RR 的名字都用指向 question 的 0x0C 压缩指针；
// 出现其它形态就放弃截断，宁可多给不漏包。
func truncateA(resp []byte, max int) []byte {
	if len(resp) < 12 {
		return resp
	}
	qd := int(binary.BigEndian.Uint16(resp[4:6]))
	an := int(binary.BigEndian.Uint16(resp[6:8]))
	ns := int(binary.BigEndian.Uint16(resp[8:10]))
	if an == 0 || qd == 0 || ns != 0 {
		return resp
	}
	qEnd := 12
	for i := 0; i < qd; i++ {
		n, ok := skipName(resp, qEnd)
		if !ok || n+4 > len(resp) {
			return resp
		}
		qEnd = n + 4
	}
	type rr struct {
		start, end int
		isA        bool
	}
	rrs := make([]rr, 0, an)
	off := qEnd
	for i := 0; i < an; i++ {
		start := off
		n, ok := skipName(resp, off)
		if !ok || n+10 > len(resp) {
			return resp
		}
		typ := binary.BigEndian.Uint16(resp[n : n+2])
		rdlen := int(binary.BigEndian.Uint16(resp[n+8 : n+10]))
		end := n + 10 + rdlen
		if end > len(resp) {
			return resp
		}
		rrs = append(rrs, rr{start, end, typ == 1})
		off = end
	}
	total := 0
	for _, r := range rrs {
		if r.isA {
			total++
		}
	}
	if total <= max {
		return resp
	}
	out := make([]byte, 0, len(resp))
	out = append(out, resp[:qEnd]...)
	seen, kept := 0, 0
	for _, r := range rrs {
		if r.isA {
			seen++
			if seen > max {
				continue
			}
		}
		out = append(out, resp[r.start:r.end]...)
		kept++
	}
	out = append(out, resp[off:]...)
	binary.BigEndian.PutUint16(out[6:8], uint16(kept))
	return out
}
