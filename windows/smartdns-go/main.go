// smartdns.exe —— Windows 版 SmartDNS（DNS 服务 + Web 管理界面）
//
// 与安卓侧的同名组件对齐：
//   - DNS 监听 127.0.0.1:6053，把查询并发转给上游（默认 127.0.0.1:6055 的 dnsjson）
//   - Web UI 监听 127.0.0.1:6080，直接复用仓库里的 wwwroot（Next 静态导出），
//     后端按前端要求的 /api/* 契约实现
//
// 之所以自己写：安卓侧的 smartdns 是 C 程序 + aarch64 的 smartdns_ui.so 插件，
// 在 Windows 上既编不出来也加载不了。这里用 Go 重新实现同一套对外接口，
// 面板、AGH 侧栏的「SmartDNS」按钮、上游管理页都能照常使用。
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	flagDataDir   = flag.String("data", `C:\ProgramData\AGHMerged\smartdns`, "数据目录（配置/统计/wwwroot）")
	flagDNSAddr   = flag.String("listen", "127.0.0.1:6053", "DNS 监听地址")
	flagHTTPAddr  = flag.String("http", "127.0.0.1:6080", "Web 管理界面监听地址")
	flagWebroot   = flag.String("webroot", "", "UI 静态资源目录，默认 <data>/wwwroot")
	flagUpstreams = flag.String("upstream", "", "上游，逗号分隔，覆盖 servers.conf")
	flagLogLevel  = flag.String("log", "info", "日志级别 debug/info/warn/error")
	flagNoDNS     = flag.Bool("no-dns", false, "只起 Web UI，不监听 DNS")
	flagPrivAddr  = flag.String("privacy", "127.0.0.1:6081", "隐私开关 CGI 监听地址（AGH 隐私页用）")
)

// Config 是进程内唯一的可变配置，上游列表热更新。
type Config struct {
	dir string

	mu        sync.RWMutex
	upstreams []string
	logLevel  string
}

func loadConfig(dir string) (*Config, error) {
	c := &Config{dir: dir, logLevel: "info"}
	if *flagUpstreams != "" {
		for _, u := range strings.Split(*flagUpstreams, ",") {
			u = strings.TrimSpace(u)
			if u != "" {
				c.upstreams = append(c.upstreams, u)
			}
		}
	}
	if len(c.upstreams) == 0 {
		c.upstreams = readServers(filepath.Join(dir, "servers.conf"))
	}
	if len(c.upstreams) == 0 {
		c.upstreams = []string{"127.0.0.1:6055"}
	}
	if err := c.saveServers(); err != nil {
		return nil, err
	}
	if lv := strings.TrimSpace(readFirstLine(filepath.Join(dir, "loglevel.conf"))); lv != "" {
		c.logLevel = lv
	}
	return c, nil
}

// Upstreams 返回一份拷贝，避免调用方直接改内部切片。
func (c *Config) Upstreams() []string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make([]string, len(c.upstreams))
	copy(out, c.upstreams)
	return out
}

func (c *Config) SetUpstreams(list []string) error {
	c.mu.Lock()
	c.upstreams = list
	c.mu.Unlock()
	return c.saveServers()
}

func (c *Config) saveServers() error {
	var b strings.Builder
	b.WriteString("# 上游服务器，一行一个：server <ip:port> 或 server <ip>\n")
	b.WriteString("# 这个文件就是面板「上游服务器」页读写的那份\n")
	for _, u := range c.Upstreams() {
		b.WriteString("server ")
		b.WriteString(u)
		b.WriteString("\n")
	}
	return os.WriteFile(filepath.Join(c.dir, "servers.conf"), []byte(b.String()), 0o644)
}

func (c *Config) LogLevel() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.logLevel
}

func (c *Config) SetLogLevel(v string) {
	c.mu.Lock()
	c.logLevel = v
	c.mu.Unlock()
	_ = os.WriteFile(filepath.Join(c.dir, "loglevel.conf"), []byte(v+"\n"), 0o644)
}

// AghAPI 返回 AdGuardHome 控制接口的基地址（读 <data>/agh.conf 的 url=）。
func (c *Config) AghAPI() string {
	b, err := os.ReadFile(filepath.Join(c.dir, "agh.conf"))
	if err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			kv := strings.SplitN(strings.TrimSpace(line), "=", 2)
			if len(kv) == 2 && strings.TrimSpace(kv[0]) == "url" {
				if v := strings.TrimSpace(kv[1]); strings.HasPrefix(v, "http") {
					return v
				}
			}
		}
	}
	return "http://127.0.0.1:3000"
}

// AghAuth 返回 AGH 面板账号，缺省 root/root（和仓库里跑的 yaml 一致）。
func (c *Config) AghAuth() (string, string) {
	u, p := "root", "root"
	b, err := os.ReadFile(filepath.Join(c.dir, "agh.conf"))
	if err != nil {
		return u, p
	}
	for _, line := range strings.Split(string(b), "\n") {
		kv := strings.SplitN(strings.TrimSpace(line), "=", 2)
		if len(kv) != 2 {
			continue
		}
		switch strings.TrimSpace(kv[0]) {
		case "user":
			if v := strings.TrimSpace(kv[1]); v != "" {
				u = v
			}
		case "password":
			if v := strings.TrimSpace(kv[1]); v != "" {
				p = v
			}
		}
	}
	return u, p
}

func readServers(path string) []string {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var out []string
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		if len(f) >= 2 && (f[0] == "server" || f[0] == "nameserver") {
			out = append(out, normalizeAddr(f[1]))
		}
	}
	return out
}

func readFirstLine(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line != "" && !strings.HasPrefix(line, "#") {
			return line
		}
	}
	return ""
}

// normalizeAddr 给没写端口的地址补 53。
func normalizeAddr(a string) string {
	a = strings.TrimSpace(a)
	if a == "" {
		return a
	}
	if strings.HasPrefix(a, "[") { // [v6]:port
		if strings.Contains(a, "]:") {
			return a
		}
		return a + ":53"
	}
	if strings.Count(a, ":") == 0 {
		return a + ":53"
	}
	return a
}

func main() {
	flag.Parse()

	if err := os.MkdirAll(*flagDataDir, 0o755); err != nil {
		log.Fatalf("建数据目录失败: %v", err)
	}
	if lf, ferr := os.OpenFile(filepath.Join(*flagDataDir, "smartdns.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644); ferr == nil {
		log.SetOutput(io.MultiWriter(os.Stderr, lf))
	}
	cfg, err := loadConfig(*flagDataDir)
	if err != nil {
		log.Fatalf("读配置失败: %v", err)
	}

	webroot := *flagWebroot
	if webroot == "" {
		webroot = filepath.Join(*flagDataDir, "wwwroot")
	}

	stats := newStats(*flagDataDir)
	cache := newCache()
	app := &App{
		cfg:     cfg,
		stats:   stats,
		cache:   cache,
		privacy: newPrivacyStore(*flagDataDir),
		webroot: webroot,
		dataDir: *flagDataDir,
		started: time.Now(),
	}

	// DNS
	if !*flagNoDNS {
		dns := &DNSServer{cfg: cfg, cache: cache, stats: stats}
		go func() {
			if err := dns.ListenAndServe(*flagDNSAddr); err != nil {
				log.Printf("[dns] 启动失败: %v", err)
			}
		}()
	}

	// Web
	go func() {
		if err := app.ListenAndServe(*flagHTTPAddr); err != nil {
			log.Printf("[http] 启动失败: %v", err)
		}
	}()

	// 隐私开关 CGI（AGH 隐私页里两个开关打的就是这里）
	go func() {
		if err := app.ListenPrivacy(*flagPrivAddr); err != nil {
			log.Printf("[privacy] 启动失败: %v", err)
		}
	}()

	log.Printf("smartdns %s 启动：dns=%s http=%s upstream=%v data=%s",
		Version, *flagDNSAddr, *flagHTTPAddr, cfg.Upstreams(), *flagDataDir)

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	<-sig
	log.Println("退出，落盘统计")
	stats.flush()
}

// Version 是面板「关于」里显示的版本号。
const Version = "v2026-12-02"

// App 持有 HTTP 层需要的依赖。
type App struct {
	cfg     *Config
	stats   *Stats
	cache   *Cache
	privacy *PrivacyStore
	webroot string
	dataDir string
	started time.Time
}

// writeJSON 按前端约定输出 {"data": ...}。
func writeJSON(w httpResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// writeData 直接输出业务对象（前端 server.fetch 自己会包成 {data: body}，
// 后端若再包一层 data 会造成双重包裹，页面取不到字段直接白屏）。
func writeData(w httpResponseWriter, v any) {
	writeJSON(w, 200, v)
}

func writeErr(w httpResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]any{"error": msg})
}

func nowStr() string { return time.Now().Format("2006-01-02 15:04:05") }

func hostOf(addr string) string {
	if h, _, err := splitHostPort(addr); err == nil {
		return h
	}
	return addr
}

var _ = fmt.Sprintf
var _ = runtime.GOOS
