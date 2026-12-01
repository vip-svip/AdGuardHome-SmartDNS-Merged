package main

import (
	"encoding/binary"
	"log"
	"net"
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
	mu    sync.RWMutex
	m     map[string]cacheEntry
	max   int
	hits  int64
	miss  int64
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
	if ttl > 3600 {
		ttl = 3600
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
		return resp
	}
	resp, err := s.queryUpstream(q)
	if err != nil || resp == nil {
		return servfail(q)
	}
	s.cache.Put(q, resp)
	return resp
}

func (s *DNSServer) queryUpstream(q []byte) ([]byte, error) {
	ups := s.cfg.Upstreams()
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
		rcode := r.b[3] & 0x0F
		if rcode == 2 { // SERVFAIL 换下一个
			lastErr = errServfail
			continue
		}
		return r.b, nil
	}
	return nil, lastErr
}

func queryOne(up string, q []byte) ([]byte, error) {
	conn, err := net.DialTimeout("udp", up, 3*time.Second)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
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
