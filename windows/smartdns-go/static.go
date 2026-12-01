package main

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

// serveStatic 托管 wwwroot。Next.js 静态导出把 /dashboard 之类的路由存成
// dashboard.html，所以要先找原文件，再试 `<path>.html`，再试 `<dir>/index.html`。
func (a *App) serveStatic(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	upath := r.URL.Path
	if upath == "" || upath == "/" {
		upath = "/index.html"
	}
	clean := filepath.Clean("/" + strings.TrimPrefix(upath, "/"))
	rel := strings.TrimPrefix(filepath.ToSlash(clean), "/")
	if rel == "" {
		rel = "index.html"
	}

	root := filepath.Clean(a.webroot)
	full := filepath.Join(root, filepath.FromSlash(rel))
	if full != root && !strings.HasPrefix(full, root+string(os.PathSeparator)) {
		http.NotFound(w, r)
		return
	}

	if st, err := os.Stat(full); err == nil && !st.IsDir() {
		a.serveFileAt(w, r, full, http.StatusOK)
		return
	}
	if st, err := os.Stat(full + ".html"); err == nil && !st.IsDir() {
		a.serveFileAt(w, r, full+".html", http.StatusOK)
		return
	}
	index := filepath.Join(full, "index.html")
	if st, err := os.Stat(index); err == nil && !st.IsDir() {
		a.serveFileAt(w, r, index, http.StatusOK)
		return
	}
	if nf := filepath.Join(root, "404.html"); fileExists(nf) {
		a.serveFileAt(w, r, nf, http.StatusNotFound)
		return
	}
	http.NotFound(w, r)
}

func (a *App) serveFileAt(w http.ResponseWriter, r *http.Request, path string, code int) {
	data, err := os.ReadFile(path)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", mimeOf(path))
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(code)
	if r.Method != http.MethodHead {
		_, _ = w.Write(data)
	}
}

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

func mimeOf(name string) string {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".html", ".htm":
		return "text/html; charset=utf-8"
	case ".js", ".mjs":
		return "text/javascript; charset=utf-8"
	case ".css":
		return "text/css; charset=utf-8"
	case ".json":
		return "application/json; charset=utf-8"
	case ".txt":
		return "text/plain; charset=utf-8"
	case ".svg":
		return "image/svg+xml"
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	case ".ico":
		return "image/x-icon"
	case ".woff":
		return "font/woff"
	case ".woff2":
		return "font/woff2"
	case ".ttf":
		return "font/ttf"
	case ".map":
		return "application/json; charset=utf-8"
	}
	return "application/octet-stream"
}
