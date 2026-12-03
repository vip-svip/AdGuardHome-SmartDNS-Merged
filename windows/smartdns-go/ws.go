package main

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"net"
	"net/http"
	"strings"
	"time"
)

const wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

func wsAccept(key string) string {
	h := sha1.Sum([]byte(key + wsGUID))
	return base64.StdEncoding.EncodeToString(h[:])
}

// writeWSFrame 发一个未分片、无掩码的帧（只用于服务端 -> 客户端）。
func writeWSFrame(conn net.Conn, opcode byte, payload []byte) error {
	n := len(payload)
	var hdr []byte
	switch {
	case n < 126:
		hdr = []byte{0x80 | opcode, byte(n)}
	case n < 65536:
		hdr = []byte{0x80 | opcode, 126, byte(n >> 8), byte(n)}
	default:
		hdr = make([]byte, 10)
		hdr[0] = 0x80 | opcode
		hdr[1] = 127
		binary.BigEndian.PutUint64(hdr[2:], uint64(n))
	}
	if _, err := conn.Write(hdr); err != nil {
		return err
	}
	_, err := conn.Write(payload)
	return err
}

// isWebSocket 判断这次请求是不是 WebSocket 升级。
func isWebSocket(r *http.Request) bool {
	return strings.EqualFold(r.Header.Get("Upgrade"), "websocket") &&
		strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade")
}

// serveMetricsWS 每秒推一次实时指标，字段名对齐前端仪表盘卡片。
func (a *App) serveMetricsWS(w http.ResponseWriter, r *http.Request) {
	key := r.Header.Get("Sec-WebSocket-Key")
	if key == "" {
		http.Error(w, "missing Sec-WebSocket-Key", http.StatusBadRequest)
		return
	}
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijack unsupported", http.StatusInternalServerError)
		return
	}
	conn, brw, err := hj.Hijack()
	if err != nil {
		return
	}
	defer conn.Close()

	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + wsAccept(key) + "\r\n\r\n"
	if _, err := brw.WriteString(resp); err != nil {
		return
	}
	if err := brw.Flush(); err != nil {
		return
	}

	// 读端：只用来感知对端关闭
	go func() {
		bb := bufio.NewReader(conn)
		buf := make([]byte, 1024)
		for {
			if _, err := bb.Read(buf); err != nil {
				_ = conn.Close()
				return
			}
		}
	}()

	tk := time.NewTicker(time.Second)
	defer tk.Stop()
	lastTotal := int64(0)
	for {
		select {
		case <-r.Context().Done():
			return
		case <-tk.C:
			s := a.stats.Snapshot(0)
			hit, miss := a.cache.HitRate()
			pct := 0.0
			if hit+miss > 0 {
				pct = float64(hit) * 100 / float64(hit+miss)
			}
			qps := s.Total - lastTotal
			if qps < 0 {
				qps = 0
			}
			lastTotal = s.Total
			msg := map[string]any{
				"total_query_count":    s.Total,
				"block_query_count":    s.Blocked,
				"qps":                  qps,
				"cache_hit_rate":       round1(pct),
				"cache_number":         a.cache.Len(),
				// 前端用它显示人可读的占用（size2str），不给就退化成 "NaN PB"
				"cache_memory_size": a.cache.Len() * 128,
				"avg_query_time":       0,
				"is_metrics_suspended": false,
				"timestamp":            time.Now().UnixMilli(),
			}
			b, _ := json.Marshal(msg)
			if err := writeWSFrame(conn, 0x1, b); err != nil {
				return
			}
		}
	}
}
