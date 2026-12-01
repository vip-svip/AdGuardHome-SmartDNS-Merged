package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

// Stats 记录查询统计，周期性落盘，重启后继续累加。
type Stats struct {
	mu   sync.Mutex
	path string

	Total   int64            `json:"total"`
	Cached  int64            `json:"cached"`
	Blocked int64            `json:"blocked"`
	Domains map[string]int64 `json:"domains"`
	Clients map[string]int64 `json:"clients"`
	Hourly  map[string]int64 `json:"hourly"`
	Daily   map[string]int64 `json:"daily"`
	Since   string           `json:"since"`

	lastFlush time.Time
}

func newStats(dir string) *Stats {
	s := &Stats{
		path:    filepath.Join(dir, "stats.json"),
		Domains: map[string]int64{},
		Clients: map[string]int64{},
		Hourly:  map[string]int64{},
		Daily:   map[string]int64{},
		Since:   nowStr(),
	}
	if b, err := os.ReadFile(s.path); err == nil {
		_ = json.Unmarshal(b, s)
		if s.Domains == nil {
			s.Domains = map[string]int64{}
		}
		if s.Clients == nil {
			s.Clients = map[string]int64{}
		}
		if s.Hourly == nil {
			s.Hourly = map[string]int64{}
		}
		if s.Daily == nil {
			s.Daily = map[string]int64{}
		}
	}
	s.lastFlush = time.Now()
	return s
}

func (s *Stats) addQuery(name, client string) {
	now := time.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.Total++
	if name != "" {
		s.Domains[name]++
	}
	if client != "" {
		s.Clients[client]++
	}
	s.Hourly[now.Format("2006-01-02T15")]++
	s.Daily[now.Format("2006-01-02")]++
	s.gcLocked(now)
	if time.Since(s.lastFlush) > 60*time.Second {
		s.lastFlush = now
		s.flushLocked()
	}
}

func (s *Stats) addCached() {
	s.mu.Lock()
	s.Cached++
	s.mu.Unlock()
}

// gcLocked 丢掉 8 天前的按小时桶和 90 天前的按天桶。
func (s *Stats) gcLocked(now time.Time) {
	if len(s.Hourly) > 24*10 {
		cut := now.Add(-8 * 24 * time.Hour).Format("2006-01-02T15")
		for k := range s.Hourly {
			if k < cut {
				delete(s.Hourly, k)
			}
		}
	}
	if len(s.Daily) > 200 {
		cut := now.Add(-90 * 24 * time.Hour).Format("2006-01-02")
		for k := range s.Daily {
			if k < cut {
				delete(s.Daily, k)
			}
		}
	}
	// 域名表过大时只留前 5000
	if len(s.Domains) > 20000 {
		type kv struct {
			k string
			v int64
		}
		arr := make([]kv, 0, len(s.Domains))
		for k, v := range s.Domains {
			arr = append(arr, kv{k, v})
		}
		sort.Slice(arr, func(i, j int) bool { return arr[i].v > arr[j].v })
		s.Domains = map[string]int64{}
		for i := 0; i < 5000 && i < len(arr); i++ {
			s.Domains[arr[i].k] = arr[i].v
		}
	}
}

func (s *Stats) flushLocked() {
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return
	}
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return
	}
	_ = os.Rename(tmp, s.path)
}

func (s *Stats) flush() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.flushLocked()
}

// Snapshot 返回可直接编码给前端的结构。
type statsSnapshot struct {
	Total        int64            `json:"total"`
	Cached       int64            `json:"cached"`
	Blocked      int64            `json:"blocked"`
	DomainsCount int              `json:"domains_count"`
	ClientsCount int              `json:"clients_count"`
	Since        string           `json:"since"`
	TopDomains   []kvPair         `json:"top_domains"`
	TopClients   []kvPair         `json:"top_clients"`
	Hourly       map[string]int64 `json:"hourly"`
	Daily        map[string]int64 `json:"daily"`
}

type kvPair struct {
	Name  string `json:"name"`
	Count int64  `json:"count"`
}

func (s *Stats) Snapshot(topN int) statsSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	snap := statsSnapshot{
		Total:        s.Total,
		Cached:       s.Cached,
		Blocked:      s.Blocked,
		DomainsCount: len(s.Domains),
		ClientsCount: len(s.Clients),
		Since:        s.Since,
		TopDomains:   topK(s.Domains, topN),
		TopClients:   topK(s.Clients, topN),
		Hourly:       copyMap(s.Hourly),
		Daily:        copyMap(s.Daily),
	}
	return snap
}

func (s *Stats) TopDomains(n int) []kvPair {
	s.mu.Lock()
	defer s.mu.Unlock()
	return topK(s.Domains, n)
}

func (s *Stats) TopClients(n int) []kvPair {
	s.mu.Lock()
	defer s.mu.Unlock()
	return topK(s.Clients, n)
}

func (s *Stats) HourlyMap() map[string]int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return copyMap(s.Hourly)
}

func (s *Stats) DailyMap() map[string]int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return copyMap(s.Daily)
}

func topK(m map[string]int64, n int) []kvPair {
	arr := make([]kvPair, 0, len(m))
	for k, v := range m {
		arr = append(arr, kvPair{Name: k, Count: v})
	}
	sort.Slice(arr, func(i, j int) bool {
		if arr[i].Count == arr[j].Count {
			return arr[i].Name < arr[j].Name
		}
		return arr[i].Count > arr[j].Count
	})
	if n > 0 && len(arr) > n {
		arr = arr[:n]
	}
	return arr
}

func copyMap(m map[string]int64) map[string]int64 {
	out := make(map[string]int64, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}
