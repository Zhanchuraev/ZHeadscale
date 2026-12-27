// Package peerfeed exchanges named lists over a private Tailscale stream.
// The caller authenticates the socket, never a peer name from the payload.
// Wire v1 is shared by TailscaleKeen and ZHeadscale. Only peers explicitly
// advertising page support can receive a multi-frame catalog.
package peerfeed

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

const Port = "42587"
const PageSize = 256
const MaxLists = 2048
const MaxDomains = 1024
const MaxCatalogBytes = 1 << 20
const maxResponse = MaxCatalogBytes

var Err = errors.New("list exchange unavailable")

type List struct {
	Key     string   `json:"key"`
	Name    string   `json:"name"`
	Domains []string `json:"domains"`
	Routes  []string `json:"routes"`
}
type Request struct {
	Version int    `json:"version"`
	Target  string `json:"target"`
	Key     string `json:"key,omitempty"`
	Domain  string `json:"domain,omitempty"`
}
type Reply struct {
	Version int      `json:"version"`
	Source  string   `json:"source"`
	Lists   []List   `json:"lists,omitempty"`
	IPv4    []string `json:"ipv4,omitempty"`
}
type Dial func(context.Context, string, string) (net.Conn, error)
type Valid func(netip.Prefix) bool
type DomainCheck func(string) bool

func Key(name string) string {
	sum := sha256.Sum256([]byte("list-v1:" + strings.ToLower(name)))
	return fmt.Sprintf("%x", sum[:16])
}
func ValidKey(k string) bool       { return len(k) == 32 && strings.Trim(k, "0123456789abcdef") == "" }
func Under(name, root string) bool { return name == root || strings.HasSuffix(name, "."+root) }
func (l List) Matches(name string) bool {
	return slices.ContainsFunc(l.Domains, func(d string) bool { return Under(name, d) })
}
func (l List) Contains(p netip.Prefix) bool {
	for _, s := range l.Routes {
		q, e := netip.ParsePrefix(s)
		if e == nil && q.Bits() <= p.Bits() && q.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

// Routes indexes the current primary routes once per publisher or source.
// Rebuilding and walking the entire owner set per list can time out a
// catalog with many small lists, even when each list contains a single IP.
type Routes struct {
	valid    Valid
	prefixes map[netip.Prefix]bool
	ordered  []netip.Prefix
}

func Index(owned []string, valid Valid) Routes {
	r := Routes{valid: valid, prefixes: map[netip.Prefix]bool{}}
	for _, raw := range owned {
		if p, e := netip.ParsePrefix(raw); e == nil && valid(p) && !r.prefixes[p] {
			r.prefixes[p] = true
			r.ordered = append(r.ordered, p)
		}
	}
	slices.SortFunc(r.ordered, netip.Prefix.Compare)
	return r
}

// Keep only grants covered by the current primary routes in both directions.
// A /32 inside an aggregate remains a /32 even when two lists overlap.
func (r Routes) Intersect(values []string) []string {
	set := map[netip.Prefix]bool{}
	seen := map[netip.Prefix]bool{}
	for _, raw := range values {
		p, e := netip.ParsePrefix(raw)
		if e != nil || !r.valid(p) || seen[p] {
			continue
		}
		seen[p] = true
		for bits := p.Bits(); bits >= 0; bits-- {
			if r.prefixes[netip.PrefixFrom(p.Addr(), bits).Masked()] {
				set[p] = true
				break
			}
		}
		// In prefix order all strict children are adjacent after p.
		if p.IsSingleIP() {
			continue
		}
		i, _ := slices.BinarySearchFunc(r.ordered, p, netip.Prefix.Compare)
		for ; i < len(r.ordered) && p.Contains(r.ordered[i].Addr()); i++ {
			set[r.ordered[i]] = true
		}
	}
	out := make([]string, 0, len(set))
	for p := range set {
		out = append(out, p.String())
	}
	slices.Sort(out)
	return out
}

func Intersect(lists []List, keys []string, owned []string, valid Valid) []string {
	var values []string
	for _, l := range lists {
		if slices.Contains(keys, l.Key) {
			values = append(values, l.Routes...)
		}
	}
	return Index(owned, valid).Intersect(values)
}

func Validate(lists []List, valid Valid, domain DomainCheck) error {
	if len(lists) > MaxLists {
		return Err
	}
	// Bound the serialized catalog by the wire budget, regardless of CIDR count.
	if body, err := json.Marshal(lists); err != nil || len(body) > maxResponse {
		return Err
	}
	keys := map[string]bool{}
	for _, l := range lists {
		if l.Name == "" || strings.TrimSpace(l.Name) != l.Name || utf8.RuneCountInString(l.Name) > 64 || strings.ContainsFunc(l.Name, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Cf, r) }) || l.Key != Key(l.Name) || keys[l.Key] {
			return Err
		}
		keys[l.Key] = true
		for _, s := range l.Domains {
			if s == "" || !domain(s) {
				return Err
			}
		}
		for _, s := range l.Routes {
			p, e := netip.ParsePrefix(s)
			if e != nil || !valid(p) || p.String() != s {
				return Err
			}
		}
	}
	return nil
}
func (q Request) Valid(d DomainCheck) bool {
	return q.Version == 1 && q.Target != "" && len(q.Target) <= 96 && ((q.Domain == "" && q.Key == "") || (ValidKey(q.Key) && q.Domain != "" && d(q.Domain)))
}
func write(w io.Writer, obj any, limit int) error {
	b, e := json.Marshal(obj)
	if e != nil || len(b) > limit {
		return Err
	}
	msg := binary.BigEndian.AppendUint32([]byte("ZSL1"), uint32(len(b)))
	msg = append(msg, b...)
	n, e := w.Write(msg)
	if e != nil || n != len(msg) {
		return Err
	}
	return nil
}
func read(r io.Reader, dst any, limit int) error {
	var h [8]byte
	if _, e := io.ReadFull(r, h[:]); e != nil || string(h[:4]) != "ZSL1" {
		return Err
	}
	n := binary.BigEndian.Uint32(h[4:])
	if n > uint32(limit) || n == 0 {
		return Err
	}
	b := make([]byte, n)
	if _, e := io.ReadFull(r, b); e != nil || json.Unmarshal(b, dst) != nil {
		return Err
	}
	return nil
}
func Exchange(ctx context.Context, dial Dial, ip netip.Addr, q Request, valid Valid, domain DomainCheck) (Reply, error) {
	if !netip.MustParsePrefix("100.64.0.0/10").Contains(ip) || ip.String() == "100.100.100.100" || !q.Valid(domain) {
		return Reply{}, Err
	}
	ctx, cancel := context.WithTimeout(ctx, 3500*time.Millisecond)
	defer cancel()
	conn, e := dial(ctx, "tcp", net.JoinHostPort(ip.String(), Port))
	if e != nil {
		return Reply{}, Err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	deadline, _ := ctx.Deadline()
	conn.SetDeadline(deadline)
	if write(conn, wireQuery{q, q.Domain == ""}, 1024) != nil {
		return Reply{}, Err
	}
	if q.Domain == "" {
		return readCatalog(conn, q.Target, valid, domain)
	}
	var r Reply
	if read(conn, &r, 2048) != nil || r.Version != 1 || r.Source != q.Target || len(r.Lists) != 0 || len(r.IPv4) > 32 {
		return Reply{}, Err
	}
	for _, s := range r.IPv4 {
		a, e := netip.ParseAddr(s)
		if e != nil || !a.Is4() || !valid(netip.PrefixFrom(a, 32)) {
			return Reply{}, Err
		}
	}
	return r, nil
}

type Handler func(context.Context, net.Addr, Request) (Reply, error)

func Serve(ctx context.Context, ln net.Listener, handle Handler, domain DomainCheck) {
	stop := context.AfterFunc(ctx, func() { ln.Close() })
	defer stop()
	defer ln.Close()
	slots := make(chan struct{}, 12)
	var mu sync.Mutex
	type counter struct {
		count int
		start time.Time
	}
	hits := map[string]counter{}
	for {
		c, e := ln.Accept()
		if e != nil {
			return
		}
		select {
		case slots <- struct{}{}:
		default:
			c.Close()
			continue
		}
		go func() {
			defer func() { c.Close(); <-slots }()
			sub, cancel := context.WithTimeout(ctx, 4*time.Second)
			defer cancel()
			end, _ := sub.Deadline()
			c.SetDeadline(end)
			addr, _, e := net.SplitHostPort(c.RemoteAddr().String())
			if e != nil {
				return
			}
			mu.Lock()
			now := time.Now()
			h := hits[addr]
			if now.Sub(h.start) > time.Second {
				h = counter{start: now}
			}
			if len(hits) >= 256 {
				for k, x := range hits {
					if now.Sub(x.start) > time.Second {
						delete(hits, k)
					}
				}
			}
			h.count++
			if len(hits) < 256 || hits[addr].count > 0 {
				hits[addr] = h
			} else {
				h.count = 99
			}
			mu.Unlock()
			if h.count > 32 {
				return
			}
			var q wireQuery
			if read(c, &q, 1024) != nil || !q.Valid(domain) || (q.Paged && q.Domain != "") {
				return
			}
			if r, e := handle(sub, c.RemoteAddr(), q.Request); e == nil && sub.Err() == nil {
				if q.Domain != "" {
					_ = write(c, r, 2048)
				} else {
					_ = writeCatalog(c, r, q.Paged)
				}
			}
		}()
	}
}

const MaxDiscoveries = 1024

// A discovery lease is a bounded, volatile extension of an enabled list.
// It never edits the user's text, increases the prefix limit or grants approval.
type Discoveries struct {
	mu      sync.Mutex
	scope   string
	learned map[string]time.Time
}

func (d *Discoveries) Learn(scope, key, host string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.scope != scope || d.learned == nil {
		d.scope = scope
		d.learned = map[string]time.Time{}
	}
	now := time.Now()
	for k, end := range d.learned {
		if now.After(end) {
			delete(d.learned, k)
		}
	}
	k := key + ":" + host
	_, found := d.learned[k]
	if !found && len(d.learned) >= MaxDiscoveries {
		return false
	}
	d.learned[k] = now.Add(10 * time.Minute)
	return !found
}
func (d *Discoveries) For(scope, key string) []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	if scope != d.scope {
		return nil
	}
	out := []string{}
	for s, end := range d.learned {
		if strings.HasPrefix(s, key+":") && time.Now().Before(end) {
			out = append(out, strings.TrimPrefix(s, key+":"))
		}
	}
	slices.Sort(out)
	return out
}

// NewList exports only addresses from committed publications. Inactive,
// unapproved or stale DNS answers cannot turn into a broader grant.
func NewList(name string, entries []string, answers map[string][]string, owned []string, valid Valid) List {
	return Index(owned, valid).NewList(name, entries, answers)
}

func (r Routes) NewList(name string, entries []string, answers map[string][]string) List {
	l := List{Key: Key(name), Name: name, Domains: []string{}, Routes: []string{}}
	for _, v := range entries {
		if strings.Contains(v, ":") {
			continue
		}
		if strings.Contains(v, "/") {
			l.Routes = append(l.Routes, v)
			continue
		}
		l.Domains = append(l.Domains, v)
		for _, a := range answers[v] {
			l.Routes = append(l.Routes, a+"/32")
		}
	}
	l.Routes = r.Intersect(l.Routes)
	return l
}
