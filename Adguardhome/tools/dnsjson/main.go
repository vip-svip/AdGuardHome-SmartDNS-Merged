// dnsjson —— 把标准 DNS wire 查询转成 DoH JSON(GET) 查询的本地代理
//
// 背景（2026-12 实测，南阳出口）：
//   * 所有出境 UDP/TCP 53 应答复写：pbs.twimg.com / yt3.ggpht.com / i.ytimg.com
//     等被投毒到 Facebook、Twitter 段，且这些地址 443 全不通，浏览器要等超时。
//   * 境外 DoH（1.1.1.1 / 8.8.8.8 / 104.16.x）443 被 RST，DoT 853 同样。
//   * 境内 DoH 的 POST /dns-query（wire 形态）仍返回污染值；
//     但 GET /dns-query?name=&type= + accept: application/dns-json 返回**真值**
//     （腾讯 doh.pub 1.12.12.12 / 120.53.53.53 两个节点一致、可复现）。
//
// 所以这里做 wire <-> JSON 的翻译：SmartDNS 把 127.0.0.1:6055 当普通上游即可。
//
// 非 A/AAAA 查询（MX/TXT/SRV/PTR/SOA…）不经过本代理改写，直接转发明文上游，
// 避免破坏邮件、SPF、服务发现等记录 —— 投毒只针对 A 记录。
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	typeA     = 1
	typeCNAME = 5
	typeAAAA  = 28
	classIN   = 1
)

var (
	flagListen  = flag.String("listen", "127.0.0.1:6055", "监听地址（UDP 与 TCP 同时）")
	flagEP      = flag.String("endpoints", "https://doh.pub/dns-query", "DoH JSON 端点，逗号分隔")
	flagIPs     = flag.String("ips", "1.12.12.12,120.53.53.53", "强制拨号的 IP，逗号分隔（按序尝试）")
	flagSNI     = flag.String("sni", "doh.pub", "TLS SNI 与证书校验名")
	flagBoot    = flag.String("bootstrap", "223.5.5.5:53", "明文转发上游（非 A 查询走这里）")
	flagTTLMin  = flag.Int("ttl-min", 60, "应答 TTL 下限（秒）")
	flagTTLMax  = flag.Int("ttl-max", 3600, "应答 TTL 上限（秒）")
	flagCache   = flag.Int("cache", 8192, "缓存条数上限")
	flagTimeout = flag.Duration("timeout", 8*time.Second, "单次上游超时")
	flagVerbose = flag.Bool("v", false, "打印每条查询")
	flagStat    = flag.Bool("stat", false, "收到 SIGUSR1 时不需要，这里仅占位")
)

type dohAnswer struct {
	Name string `json:"name"`
	Type int    `json:"type"`
	TTL  int    `json:"TTL"`
	Data string `json:"data"`
}

type dohReply struct {
	Status int         `json:"Status"`
	Answer []dohAnswer `json:"Answer"`
}

type entry struct {
	answers []dohAnswer
	rcode   int
	expire  time.Time
}

var (
	client   *http.Client
	endpoint []string
	ipList   []string

	mu    sync.Mutex
	cache = map[string]entry{}

	hitCnt  atomic.Int64
	missCnt atomic.Int64
	failCnt atomic.Int64
)

// ---- 投毒应答过滤（第二道防线）----
//
// 2026-12 南阳出口实测：UDP/TCP 53、部分境内 DoH 的 POST wire，甚至复用中的 DoH
// 长连接，都会把 A 记录改写成特定网段。这些段不是目标域名的真实归属，命中即丢弃。
// 宁可返回 NODATA 让浏览器立刻失败，也不要它去连一个要等 8 秒才超时的死 IP。
var poisonNets = []string{
	"31.13.0.0/16",      // Facebook
	"57.0.0.0/8",        // Facebook
	"69.63.176.0/20",    // Facebook
	"66.220.144.0/20",   // Facebook
	"157.240.0.0/16",    // Facebook
	"173.252.0.0/16",    // Facebook
	"179.60.192.0/22",   // Facebook
	"104.244.42.0/24",   // Twitter
	"199.59.148.0/22",   // Twitter
	"208.101.21.0/24",   // Twitter
	"108.160.160.0/19",  // Dropbox/投毒常客
	"128.121.243.0/24",  // 随机美国主机
	"162.125.0.0/16",    // Dropbox
	"168.143.162.0/24",  // 随机美国主机
	"174.132.167.0/24",  // HostGator（本地劫持特征段）
	"185.45.5.0/24",     // 实测污染段
} 

var poisonCIDR []*net.IPNet

func initPoison() {
	for _, s := range poisonNets {
		if _, n, err := net.ParseCIDR(s); err == nil {
			poisonCIDR = append(poisonCIDR, n)
		}
	}
}

func isPoison(ip net.IP) bool {
	for _, n := range poisonCIDR {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

// isFakeV6 —— 污染组给 AAAA 的占位地址，不是真实主机。
func isFakeV6(ip net.IP) bool {
	if ip.Equal(net.ParseIP("2001::1")) {
		return true
	}
	// Teredo 前缀 2001:0000::/32
	if len(ip) == 16 && ip[0] == 0x20 && ip[1] == 0x01 && ip[2] == 0x00 && ip[3] == 0x00 {
		return true
	}
	return false
}

// androidRootPool —— CGO_ENABLED=0 的静态二进制在 Android 上走 Go 内置路径探测，
// 只会找 /etc/ssl/certs 这类桌面路径，读不到 Android 的 CA 库，导致
// "x509: certificate signed by unknown authority"。这里把 Android 的
// 系统 CA 目录和用户 CA 目录都显式加载进来；全部读不到时回退系统默认。
func androidRootPool() *x509.CertPool {
	dirs := []string{
		"/system/etc/security/cacerts",
		"/apex/com.android.conscrypt/cacerts",
		"/data/misc/user/0/cacerts-added",
		"/etc/ssl/certs",
	}
	pool := x509.NewCertPool()
	n := 0
	for _, d := range dirs {
		ents, err := os.ReadDir(d)
		if err != nil {
			continue
		}
		for _, e := range ents {
			if e.IsDir() {
				continue
			}
			b, err := os.ReadFile(filepath.Join(d, e.Name()))
			if err != nil || len(b) == 0 {
				continue
			}
			if pool.AppendCertsFromPEM(b) {
				n++
			}
		}
	}
	if n == 0 {
		return nil
	}
	if *flagVerbose {
		log.Printf("loaded %d CA certs", n)
	}
	return pool
}

func newClient() *http.Client {
	tr := &http.Transport{
		// 禁用连接复用：出站 TLS 长连接会被做连接级注入。实测 dnsjson 刚起时新建连接
		// 返回真值（142.251.x），跑几小时后复用的空闲连接开始返回 174.132.167.252 /
		// 104.244.42.197 / 2001::1 这类污染值，而同一时刻新开 curl 仍是真值。
		// 每次新建连接多花一次 TLS 握手（~100ms），换稳定干净，值。
		DisableKeepAlives: true,
		TLSClientConfig: &tls.Config{
			ServerName:         *flagSNI,
			MinVersion:         tls.VersionTLS12,
			InsecureSkipVerify: false,
			RootCAs:            androidRootPool(),
		},
		ForceAttemptHTTP2:   false,
		MaxIdleConns:        0,
		MaxIdleConnsPerHost: 16,
		IdleConnTimeout:     95 * time.Second,
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var lastErr error
			for _, ip := range ipList {
				// 单 IP 拨号超时压到 2s：出口对 TLS 握手偶有丢包，4s 会把这一个 IP
				// 的等待耗尽整个客户端超时，来不及切到第二个 IP。
				d := net.Dialer{Timeout: 2 * time.Second}
				c, err := d.DialContext(ctx, "tcp", net.JoinHostPort(ip, "443"))
				if err == nil {
					return c, nil
				}
				lastErr = err
			}
			if lastErr == nil {
				lastErr = errors.New("no upstream ip")
			}
			return nil, lastErr
		},
	}
	return &http.Client{Transport: tr, Timeout: *flagTimeout}
}

func queryJSON(name string, qtype uint16) ([]dohAnswer, int, error) {
	var lastErr error
	// 只配了一个 endpoint 时也要最多试 2 次：首次 TLS 握手偶发丢包是实测过的，
	// 单次失败就返回 NODATA 会让浏览器直接报解析失败（wikipedia / reddit 都踩过）。
	attempts := len(endpoint)
	if attempts < 2 {
		attempts = 2
	}
	for i := 0; i < attempts; i++ {
		ep := endpoint[(i+int(missCnt.Load()))%len(endpoint)]
		var tstr string
		switch qtype {
		case typeAAAA:
			tstr = "AAAA"
		default:
			tstr = "A"
		}
		u := fmt.Sprintf("%s?name=%s&type=%s", ep, url.QueryEscape(name), tstr)
		req, err := http.NewRequest(http.MethodGet, u, nil)
		if err != nil {
			lastErr = err
			continue
		}
		req.Header.Set("accept", "application/dns-json")
		req.Header.Set("user-agent", "dnsjson/1.0")
		resp, err := client.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		resp.Body.Close()
		if err != nil {
			lastErr = err
			continue
		}
		var r dohReply
		if err := json.Unmarshal(body, &r); err != nil {
			lastErr = err
			continue
		}
		return r.Answer, r.Status, nil
	}
	return nil, 2, lastErr
}

// ---- DNS wire 工具 ----

func parseQuestion(msg []byte) (name string, qtype uint16, qclass uint16, qEnd int, err error) {
	if len(msg) < 12 {
		return "", 0, 0, 0, errors.New("short packet")
	}
	if binary.BigEndian.Uint16(msg[4:6]) < 1 {
		return "", 0, 0, 0, errors.New("no question")
	}
	i := 12
	var sb strings.Builder
	for {
		if i >= len(msg) {
			return "", 0, 0, 0, errors.New("truncated qname")
		}
		l := int(msg[i])
		i++
		if l == 0 {
			break
		}
		if l&0xC0 != 0 {
			return "", 0, 0, 0, errors.New("compressed qname unsupported")
		}
		if i+l > len(msg) {
			return "", 0, 0, 0, errors.New("truncated label")
		}
		sb.Write(msg[i : i+l])
		sb.WriteByte('.')
		i += l
	}
	if i+4 > len(msg) {
		return "", 0, 0, 0, errors.New("truncated qtail")
	}
	qtype = binary.BigEndian.Uint16(msg[i : i+2])
	qclass = binary.BigEndian.Uint16(msg[i+2 : i+4])
	qEnd = i + 4
	n := sb.String()
	if strings.HasSuffix(n, ".") {
		n = n[:len(n)-1]
	}
	return n, qtype, qclass, qEnd, nil
}

func encodeName(s string) []byte {
	s = strings.TrimSuffix(s, ".")
	var b []byte
	for _, p := range strings.Split(s, ".") {
		if p == "" {
			continue
		}
		if len(p) > 63 {
			p = p[:63]
		}
		b = append(b, byte(len(p)))
		b = append(b, p...)
	}
	return append(b, 0)
}

func buildReply(orig []byte, qEnd int, answers []dohAnswer, rcode int) []byte {
	var body bytes.Buffer
	an := 0
	// 先求 CNAME 链最终目标名。CNAME 之后 A/AAAA 记录的 owner 必须写成
	// 该目标名；若仍用原始查询名，owner 与 CNAME 同名冲突，严格解析器
	// （Android netd / busybox）会判非法并返回 EAI_NONAME。
	// 逐层维护 CNAME 链的 owner。第一层 CNAME 的 owner 是查询名，之后每一层
	// 的 owner 必须是上一层的 rdata；A/AAAA 的 owner 是链最终目标。
	// 单一固定 cnameTarget 只能修单层 CNAME，双层（pic1.zhimg.com →
	// vedcdnlb → bd-l7）会在中间层断裂，netd 仍判 EAI_NONAME。
	owner := "" // 空串 = 尚未遇到 CNAME，owner 用查询名指针
	for _, a := range answers {
		var rdata []byte
		switch a.Type {
		case typeA:
			ip := net.ParseIP(a.Data).To4()
			if ip == nil {
				continue
			}
			rdata = ip
		case typeAAAA:
			ip := net.ParseIP(a.Data)
			if ip == nil {
				continue
			}
			rdata = ip.To16()
		case typeCNAME:
			// JSON 里的 CNAME 常带结尾点，按名字编码
			rdata = encodeName(a.Data)
		default:
			continue
		}
		if len(rdata) == 0 {
			continue
		}
		if a.Type == typeCNAME {
			// 第一层 owner=查询名；后续层 owner=上一层 CNAME 的目标名
			if owner == "" {
				body.Write([]byte{0xC0, 0x0C})
			} else {
				body.Write(encodeName(owner))
			}
			owner = strings.TrimSuffix(a.Data, ".")
		} else {
			// A/AAAA owner=CNAME 链最终目标；无 CNAME 时用查询名
			if owner == "" {
				body.Write([]byte{0xC0, 0x0C})
			} else {
				body.Write(encodeName(owner))
			}
		}
		var t [2]byte
		binary.BigEndian.PutUint16(t[:], uint16(a.Type))
		body.Write(t[:])
		body.Write([]byte{0x00, byte(classIN)})
		ttl := a.TTL
		if ttl < *flagTTLMin {
			ttl = *flagTTLMin
		}
		if ttl > *flagTTLMax {
			ttl = *flagTTLMax
		}
		var tt [4]byte
		binary.BigEndian.PutUint32(tt[:], uint32(ttl))
		body.Write(tt[:])
		var rl [2]byte
		binary.BigEndian.PutUint16(rl[:], uint16(len(rdata)))
		body.Write(rl[:])
		body.Write(rdata)
		an++
	}
	out := make([]byte, 12)
	copy(out, orig[:12])
	out[2] = 0x81 // QR=1, RD=1
	out[3] = 0x80 | byte(rcode&0x0F)
	binary.BigEndian.PutUint16(out[4:6], 1)
	binary.BigEndian.PutUint16(out[6:8], uint16(an))
	binary.BigEndian.PutUint16(out[8:10], 0)
	binary.BigEndian.PutUint16(out[10:12], 0)
	if qEnd > 12 && qEnd <= len(orig) {
		out = append(out, orig[12:qEnd]...)
	}
	out = append(out, body.Bytes()...)
	return out
}

// 非 A/AAAA 查询走明文上游，保持原样转发
func forwardPlain(msg []byte) ([]byte, error) {
	c, err := net.DialTimeout("udp", *flagBoot, 3*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(4 * time.Second))
	if _, err := c.Write(msg); err != nil {
		return nil, err
	}
	buf := make([]byte, 4096)
	n, err := c.Read(buf)
	if err != nil {
		return nil, err
	}
	return buf[:n], nil
}

func cacheGet(k string) (entry, bool) {
	mu.Lock()
	defer mu.Unlock()
	e, ok := cache[k]
	if !ok || time.Now().After(e.expire) {
		if ok {
			delete(cache, k)
		}
		return entry{}, false
	}
	return e, true
}

func cachePut(k string, e entry) {
	mu.Lock()
	defer mu.Unlock()
	if len(cache) >= *flagCache {
		// 简单淘汰：清掉已过期的一半
		now := time.Now()
		for kk, vv := range cache {
			if now.After(vv.expire) {
				delete(cache, kk)
			}
		}
		if len(cache) >= *flagCache {
			cache = map[string]entry{}
		}
	}
	cache[k] = e
}

func resolve(msg []byte) []byte {
	name, qtype, _, qEnd, err := parseQuestion(msg)
	if err != nil {
		failCnt.Add(1)
		return buildReply(msg, 12, nil, 1) // FORMERR
	}
	if qtype != typeA && qtype != typeAAAA {
		if out, err := forwardPlain(msg); err == nil {
			return out
		}
		failCnt.Add(1)
		return buildReply(msg, qEnd, nil, 2)
	}

	key := fmt.Sprintf("%s|%d", strings.ToLower(name), qtype)
	if e, ok := cacheGet(key); ok {
		hitCnt.Add(1)
		if *flagVerbose {
			log.Printf("HIT  %s type=%d n=%d", name, qtype, len(e.answers))
		}
		return buildReply(msg, qEnd, e.answers, e.rcode)
	}

	missCnt.Add(1)
	t0 := time.Now()
	ans, rcode, err := queryJSON(name, qtype)
	if err != nil {
		failCnt.Add(1)
		log.Printf("ERR  %s type=%d %v", name, qtype, err)
		if out, ferr := forwardPlain(msg); ferr == nil {
			return out
		}
		return buildReply(msg, qEnd, nil, 2)
	}

	// 过滤投毒应答：命中已知毒段或假 IPv6 占位的一律丢弃
	if len(ans) > 0 {
		clean := make([]dohAnswer, 0, len(ans))
		dropped := 0
		for _, a := range ans {
			switch a.Type {
			case typeA:
				if ip := net.ParseIP(a.Data); ip != nil && isPoison(ip) {
					dropped++
					continue
				}
			case typeAAAA:
				if ip := net.ParseIP(a.Data); ip != nil && isFakeV6(ip) {
					dropped++
					continue
				}
			}
			clean = append(clean, a)
		}
		if dropped > 0 && *flagVerbose {
			log.Printf("POISON %s type=%d 丢弃 %d 条投毒应答（剩 %d）", name, qtype, dropped, len(clean))
		}
		// 全被过滤说明整条应答都是脏的，返回空让客户端立即失败重试，
		// 比带去连死 IP 干等 8 秒强
		ans = clean
	}

	ttl := *flagTTLMin
	for _, a := range ans {
		if a.Type == typeA || a.Type == typeAAAA {
			if a.TTL > 0 && a.TTL < ttl {
				ttl = a.TTL
			}
		}
	}
	cachePut(key, entry{answers: ans, rcode: rcode, expire: time.Now().Add(time.Duration(ttl) * time.Second)})

	if *flagVerbose {
		ips := make([]string, 0, len(ans))
		for _, a := range ans {
			if a.Type == typeA || a.Type == typeAAAA {
				ips = append(ips, a.Data)
			}
		}
		log.Printf("MISS %s type=%d -> [%s] rcode=%d %v", name, qtype, strings.Join(ips, ","), rcode, time.Since(t0).Round(time.Millisecond))
	}
	return buildReply(msg, qEnd, ans, rcode)
}

func serveUDP(addr string) error {
	pc, err := net.ListenPacket("udp", addr)
	if err != nil {
		return err
	}
	log.Printf("udp listen %s", addr)
	for {
		buf := make([]byte, 1500)
		n, ra, err := pc.ReadFrom(buf)
		if err != nil {
			continue
		}
		msg := make([]byte, n)
		copy(msg, buf[:n])
		go func(m []byte, a net.Addr) {
			defer func() {
				if r := recover(); r != nil {
					log.Printf("panic: %v", r)
				}
			}()
			out := resolve(m)
			pc.WriteTo(out, a)
		}(msg, ra)
	}
}

func serveTCP(addr string) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return err
	}
	log.Printf("tcp listen %s", addr)
	for {
		c, err := ln.Accept()
		if err != nil {
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			for {
				c.SetDeadline(time.Now().Add(30 * time.Second))
				var lb [2]byte
				if _, err := io.ReadFull(c, lb[:]); err != nil {
					return
				}
				ln2 := int(binary.BigEndian.Uint16(lb[:]))
				if ln2 <= 0 || ln2 > 4096 {
					return
				}
				m := make([]byte, ln2)
				if _, err := io.ReadFull(c, m); err != nil {
					return
				}
				out := resolve(m)
				var ob [2]byte
				binary.BigEndian.PutUint16(ob[:], uint16(len(out)))
				if _, err := c.Write(append(ob[:], out...)); err != nil {
					return
				}
			}
		}(c)
	}
}

func main() {
	flag.Parse()
	initPoison()
	for _, s := range strings.Split(*flagEP, ",") {
		if s = strings.TrimSpace(s); s != "" {
			endpoint = append(endpoint, s)
		}
	}
	for _, s := range strings.Split(*flagIPs, ",") {
		if s = strings.TrimSpace(s); s != "" {
			ipList = append(ipList, s)
		}
	}
	if len(endpoint) == 0 || len(ipList) == 0 {
		fmt.Fprintln(os.Stderr, "endpoints / ips 不能为空")
		os.Exit(2)
	}
	client = newClient()

	go func() {
		for {
			time.Sleep(60 * time.Second)
			if *flagVerbose {
				log.Printf("stat hit=%d miss=%d fail=%d cache=%d", hitCnt.Load(), missCnt.Load(), failCnt.Load(), len(cache))
			}
		}
	}()

	go func() {
		if err := serveTCP(*flagListen); err != nil {
			log.Fatalf("tcp: %v", err)
		}
	}()
	if err := serveUDP(*flagListen); err != nil {
		log.Fatalf("udp: %v", err)
	}
}
