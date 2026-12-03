package main

import (
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// httpResponseWriter 只是给 main.go 用的别名，避免在那边重复 import net/http。
type httpResponseWriter = http.ResponseWriter

func splitHostPort(addr string) (string, string, error) { return net.SplitHostPort(addr) }

// ListenAndServe 起 Web 管理界面。
func (a *App) ListenAndServe(addr string) error {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/", a.handleAPI)
	mux.HandleFunc("/", a.serveStatic)
	srv := &http.Server{
		Addr:              addr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	logf("[http] 监听 %s，静态资源 %s", addr, a.webroot)
	return srv.ListenAndServe()
}

func (a *App) handleAPI(w http.ResponseWriter, r *http.Request) {
	p := r.URL.Path
	// 允许浏览器预检
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	switch {
	// ---------- 认证 ----------
	case p == "/api/auth/check":
		writeData(w, map[string]any{"authenticated": true})

	case p == "/api/auth/login":
		var body struct {
			Username string `json:"username"`
			Password string `json:"password"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		u, pw := a.uiCreds()
		if body.Username == u && body.Password == pw {
			writeData(w, map[string]any{"expires_in": 3600, "token": randToken()})
			return
		}
		writeErr(w, http.StatusUnauthorized, "用户名或密码错误")

	case p == "/api/auth/refresh":
		writeData(w, map[string]any{"expires_in": 3600, "token": randToken()})

	case p == "/api/auth/logout":
		w.WriteHeader(http.StatusNoContent)

	case p == "/api/auth/password":
		var body struct {
			OldPassword string `json:"old_password"`
			Password    string `json:"password"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		u, pw := a.uiCreds()
		if body.OldPassword != pw {
			writeErr(w, http.StatusBadRequest, "原密码不正确")
			return
		}
		if body.Password == "" {
			writeErr(w, http.StatusBadRequest, "新密码不能为空")
			return
		}
		if err := a.setUIPassword(u, body.Password); err != nil {
			writeErr(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeData(w, map[string]any{})

	// ---------- 服务信息 ----------
	case p == "/api/server/version":
		writeData(w, map[string]any{
			"version": Version,
			"build":   "windows/amd64",
			"uptime":  int64(time.Since(a.started).Seconds()),
			"since":   a.started.Format("2006-01-02 15:04:05"),
		})

	case p == "/api/service/restart":
		writeData(w, map[string]any{"restarted": false, "note": "Windows 版由计划任务守护，无需重启进程"})

	// ---------- 日志级别 ----------
	case p == "/api/log/level":
		if r.Method == http.MethodPut || r.Method == http.MethodPost {
			var body struct {
				Level string `json:"level"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body.Level != "" {
				a.cfg.SetLogLevel(body.Level)
			}
		}
		writeData(w, map[string]any{"level": a.cfg.LogLevel()})

	// ---------- 统计 ----------
	case p == "/api/stats/overview":
		s := a.stats.Snapshot(10)
		hit, miss := a.cache.HitRate()
		pct := 0.0
		if hit+miss > 0 {
			pct = float64(hit) * 100 / float64(hit+miss)
		}
		writeData(w, map[string]any{
			"total":          s.Total,
			"blocked":        s.Blocked,
			"cached":         s.Cached,
			"cached_percent": round1(pct),
			"domains_count":  s.DomainsCount,
			"clients_count":  s.ClientsCount,
			"cache_size":     a.cache.Len(),
			"upstreams":      a.cfg.Upstreams(),
			"since":          s.Since,
			"version":        Version,
		})

	case p == "/api/stats/top/domain":
		writeData(w, map[string]any{"domain_top_list": a.stats.TopDomains(50)})

	case p == "/api/stats/top/client":
		writeData(w, map[string]any{"client_top_list": a.stats.TopClients(50)})

	case p == "/api/stats/hourly-query-count":
		h := a.stats.HourlyMap()
		// 最近 24 小时，缺失补 0，按时间升序
		out := make([]map[string]any, 0, 24)
		now := time.Now()
		for i := 23; i >= 0; i-- {
			t := now.Add(-time.Duration(i) * time.Hour)
			k := t.Format("2006-01-02T15")
			out = append(out, map[string]any{
				"hour":        t.Format(time.RFC3339),
				"query_count": h[k],
			})
		}
		writeData(w, map[string]any{
			"hourly_query_count": out,
			"query_timestamp":    now.UnixMilli(),
		})

	case p == "/api/stats/daily-query-count":
		d := a.stats.DailyMap()
		out := make([]map[string]any, 0, 7)
		now := time.Now()
		for i := 6; i >= 0; i-- {
			k := now.AddDate(0, 0, -i).Format("2006-01-02")
			out = append(out, map[string]any{
				"day":         k,
				"query_count": d[k],
			})
		}
		writeData(w, map[string]any{
			"daily_query_count": out,
			"query_timestamp":   now.UnixMilli(),
		})

	case p == "/api/stats/metrics":
		if isWebSocket(r) {
			a.serveMetricsWS(w, r)
			return
		}
		hit, miss := a.cache.HitRate()
		writeData(w, map[string]any{
			"cache_hit":  hit,
			"cache_miss": miss,
			"cache_size": a.cache.Len(),
		})

	case p == "/api/config/settings":
		a.handleSettings(w, r)

	case p == "/api/stats/refresh":
		writeData(w, map[string]any{})

	// ---------- 缓存 ----------
	case p == "/api/cache/count":
		writeData(w, map[string]any{"count": a.cache.Len()})

	case p == "/api/cache/domains":
		writeData(w, map[string]any{"domains": a.cache.Domains()})

	case p == "/api/cache/flush":
		before := a.cache.Len()
		a.cache.Flush()
		writeData(w, map[string]any{"count": before, "flushed": before})

	// ---------- 上游服务器 ----------
	case p == "/api/upstream-server":
		a.handleUpstream(w, r)

	// ---------- 域名 / 客户端 / whois ----------
	case strings.HasPrefix(p, "/api/domain"):
		writeData(w, map[string]any{"items": []any{}, "total": 0})

	case strings.HasPrefix(p, "/api/client"):
		writeData(w, map[string]any{"items": []any{}, "total": 0})

	case p == "/api/whois":
		writeData(w, map[string]any{"domain": r.URL.Query().Get("domain")})

	// ---------- 日志流（SSE，前端可连，先推心跳） ----------
	case p == "/api/log/stream" || p == "/api/log/audit/stream":
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache")
		w.WriteHeader(http.StatusOK)
		fl, _ := w.(http.Flusher)
		tk := time.NewTicker(15 * time.Second)
		defer tk.Stop()
		for {
			select {
			case <-r.Context().Done():
				return
			case <-tk.C:
				_, _ = io.WriteString(w, ": ping\n\n")
				if fl != nil {
					fl.Flush()
				}
			}
		}

	case p == "/api/tool/term":
		writeErr(w, http.StatusNotImplemented, "Windows 版不提供 Web 终端")

	default:
		writeErr(w, http.StatusNotFound, "unknown api "+p)
	}
}

// handleUpstream 读写 <data>/servers.conf。
func (a *App) handleUpstream(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		list := a.cfg.Upstreams()
		out := make([]map[string]any, 0, len(list))
		for i, u := range list {
			host, port, proto := splitUpstream(u)
			security := "Not Applicable"
			if proto == "https" || proto == "tls" || proto == "quic" {
				security = "Secure"
			}
			out = append(out, map[string]any{
				"id":                  i + 1,
				"name":                u,
				"address":             host,
				"host":                host,
				"ip":                  host,
				"port":                port,
				"protocol":            proto,
				"server_type":         proto,
				"security":            security,
				"status":              "Normal",
				"enabled":             true,
				"remark":              "",
				"query_success_rate":  100,
				"avg_time":            0,
				"total_query_count":   0,
				"total_query_success": 0,
			})
		}
		writeData(w, map[string]any{"upstream_server_list": out})

	case http.MethodPost:
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		addr := upstreamFromBody(body)
		if addr == "" {
			writeErr(w, http.StatusBadRequest, "缺少服务器地址")
			return
		}
		list := append(a.cfg.Upstreams(), normalizeAddr(addr))
		if err := a.cfg.SetUpstreams(list); err != nil {
			writeErr(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeData(w, map[string]any{"address": addr})

	case http.MethodPut:
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		old := str(body["old_address"], body["name"], body["original"])
		addr := upstreamFromBody(body)
		list := a.cfg.Upstreams()
		done := false
		for i, u := range list {
			if u == old || i+1 == intOf(body["id"]) {
				list[i] = normalizeAddr(addr)
				done = true
				break
			}
		}
		if !done {
			writeErr(w, http.StatusNotFound, "没找到这条上游")
			return
		}
		if err := a.cfg.SetUpstreams(list); err != nil {
			writeErr(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeData(w, map[string]any{"address": addr})

	case http.MethodDelete:
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		q := r.URL.Query()
		old := str(body["address"], body["name"], q.Get("address"), q.Get("name"))
		id := intOf(body["id"])
		if id == 0 {
			id = intOf(q.Get("id"))
		}
		list := a.cfg.Upstreams()
		out := make([]string, 0, len(list))
		removed := false
		for i, u := range list {
			if u == old || i+1 == id {
				removed = true
				continue
			}
			out = append(out, u)
		}
		if !removed {
			writeErr(w, http.StatusNotFound, "没找到这条上游")
			return
		}
		if len(out) == 0 {
			writeErr(w, http.StatusBadRequest, "至少保留一条上游")
			return
		}
		if err := a.cfg.SetUpstreams(out); err != nil {
			writeErr(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeData(w, map[string]any{"removed": true})

	default:
		writeErr(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

// handleSettings 读写运行期设置（前端 /api/config/settings）。
func (a *App) handleSettings(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		writeData(w, map[string]any{
			"log_level":        a.cfg.LogLevel(),
			"upstream_servers": a.cfg.Upstreams(),
			"cache_size":       a.cache.Len(),
			"version":          Version,
		})
	case http.MethodPut, http.MethodPost:
		var req struct {
			Settings map[string]any `json:"settings"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if s := req.Settings; s != nil {
			if v, ok := s["log_level"]; ok {
				if lv := str(v); lv != "" {
					a.cfg.SetLogLevel(lv)
				}
			}
		}
		writeData(w, map[string]any{"updated": true})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func upstreamFromBody(b map[string]any) string {
	if b == nil {
		return ""
	}
	if s := str(b["address"]); s != "" {
		port := intOf(b["port"])
		if port > 0 && !strings.Contains(s, ":") {
			return s + ":" + itoa(port)
		}
		return s
	}
	return str(b["server"], b["name"], b["value"])
}

// splitUpstream 拆 host / port / 协议。
// 必须认得 URL 形式（https://host/dns-query、tls://host），否则 "https" 会被
// 当成主机名、"//dns.alidns.com/dns-query" 被当成端口，面板上就显示成 ip=https。
func splitUpstream(u string) (string, int, string) {
	s := strings.TrimSpace(u)
	lower := strings.ToLower(s)

	if i := strings.Index(lower, "://"); i >= 0 {
		scheme := lower[:i]
		rest := s[i+3:]
		// 去掉 /dns-query 之类的路径与查询串
		if j := strings.IndexAny(rest, "/?#"); j >= 0 {
			rest = rest[:j]
		}
		proto := scheme
		port := 53
		switch scheme {
		case "https", "doh":
			proto, port = "https", 443
		case "tls", "dot":
			proto, port = "tls", 853
		case "quic", "doq":
			proto, port = "quic", 853
		}
		if h, p, err := net.SplitHostPort(rest); err == nil {
			return h, intOfString(p), proto
		}
		return rest, port, proto
	}

	if h, p, err := net.SplitHostPort(s); err == nil {
		return h, intOfString(p), "udp"
	}
	return s, 53, "udp"
}

func intOfString(s string) int {
	n := 0
	for _, c := range s {
		if c < '0' || c > '9' {
			return 53
		}
		n = n*10 + int(c-'0')
	}
	return n
}

func intOf(v any) int {
	switch x := v.(type) {
	case float64:
		return int(x)
	case int:
		return x
	case string:
		return intOfString(x)
	}
	return 0
}

func str(vals ...any) string {
	for _, v := range vals {
		if s, ok := v.(string); ok && s != "" {
			return s
		}
	}
	return ""
}

func round1(f float64) float64 {
	return float64(int(f*10+0.5)) / 10
}

func randToken() string {
	const hexs = "0123456789abcdef"
	b := make([]byte, 24)
	seed := time.Now().UnixNano()
	for i := range b {
		seed = seed*6364136223846793005 + 1442695040888963407
		b[i] = hexs[(uint64(seed)>>33)&0xf]
	}
	return string(b)
}

// ---------- UI 账号 ----------

// uiCreds 读 <data>/smartdns.conf 里的 smartdns-ui.user / .password。
func (a *App) uiCreds() (string, string) {
	user, pass := "root", "root"
	data, err := os.ReadFile(filepath.Join(a.cfg.dir, "smartdns.conf"))
	if err != nil {
		return user, pass
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		fields := strings.Fields(line)
		if len(fields) >= 2 {
			switch fields[0] {
			case "smartdns-ui.user":
				user = fields[1]
			case "smartdns-ui.password":
				pass = fields[1]
			}
		}
	}
	return user, pass
}

func (a *App) setUIPassword(user, pass string) error {
	path := filepath.Join(a.cfg.dir, "smartdns.conf")
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	lines := strings.Split(string(raw), "\n")
	out := make([]string, 0, len(lines)+2)
	gotUser, gotPass := false, false
	for _, line := range lines {
		t := strings.TrimSpace(line)
		if strings.HasPrefix(t, "smartdns-ui.user ") {
			out = append(out, "smartdns-ui.user "+user)
			gotUser = true
			continue
		}
		if strings.HasPrefix(t, "smartdns-ui.password ") {
			out = append(out, "smartdns-ui.password "+pass)
			gotPass = true
			continue
		}
		out = append(out, line)
	}
	if !gotUser {
		out = append(out, "smartdns-ui.user "+user)
	}
	if !gotPass {
		out = append(out, "smartdns-ui.password "+pass)
	}
	return os.WriteFile(path, []byte(strings.Join(out, "\n")), 0o600)
}

func logf(format string, args ...any) {
	log.Printf(format, args...)
}
