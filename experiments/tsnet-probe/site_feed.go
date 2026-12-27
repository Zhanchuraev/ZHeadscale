package main

import (
	"context"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"headtotail.dev/stagea/experiments/tsnetprobe/sitedns"
	"headtotail.dev/stagea/internal/peerfeed"
	"tailscale.com/client/local"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/dns"
)

type siteCache struct {
	address          netip.Addr
	owner, selection string
	pending          bool
	at               time.Time
	lists            []peerfeed.List
}
type siteState struct {
	mu         sync.Mutex
	generation uint64
	cache      map[string]siteCache
	table      atomic.Pointer[sitedns.Table]
	discovered peerfeed.Discoveries
}

// Only retain selected lists, never every catalog browsed from the app.
// A response belonging to a previous link must not refill the cache.
func (s *siteState) reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.generation++
	s.cache = nil
	s.table.Store(nil)
}

func (s *siteState) pending(t *sitedns.Table, id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.table.Load() == t {
		if entry, ok := s.cache[id]; ok {
			entry.pending = true
			s.cache[id] = entry
		}
	}
}

func validSite(p netip.Prefix) bool { return publicIPv4(p, nil) }
func validDomain(d string) bool     { return d != "" && exactPublicDomain(d) == d }
func sitePeer(st *ipnstate.Status, id string) (netip.Addr, error) {
	if st == nil || st.Self == nil || st.BackendState != "Running" || id == "" || id == string(st.Self.ID) {
		return netip.Addr{}, peerfeed.Err
	}
	var addr netip.Addr
	for _, p := range st.Peer {
		if !currentDevicePeer(p) || string(p.ID) != id {
			continue
		}
		if addr.IsValid() || !p.Online || p.Expired {
			return netip.Addr{}, peerfeed.Err
		}
		for _, ip := range p.TailscaleIPs {
			if tailnetIPv4Range.Contains(ip) {
				addr = ip
				break
			}
		}
	}
	if !addr.IsValid() {
		return addr, peerfeed.Err
	}
	return addr, nil
}
func (r *h2tRuntime) siteFetch(ctx context.Context, st *ipnstate.Status, id string, keys []string) ([]peerfeed.List, error) {
	ip, e := sitePeer(st, id)
	if e != nil {
		return nil, e
	}
	owner := string(st.Self.ID)
	s := &r.sites
	selected := make(map[string]bool, len(keys))
	for _, k := range keys {
		if !peerfeed.ValidKey(k) || selected[k] {
			return nil, peerfeed.Err
		}
		selected[k] = true
	}
	selection := peerfeed.Key(strings.Join(keys, ","))
	s.mu.Lock()
	cached, ok := s.cache[id]
	generation := s.generation
	s.mu.Unlock()
	ttl := 25 * time.Second
	if cached.pending {
		ttl = 5 * time.Second
	}
	if keys != nil && ok && cached.owner == owner && cached.address == ip && cached.selection == selection && time.Since(cached.at) < ttl {
		return cached.lists, nil
	}
	started := time.Now()
	data, e := peerfeed.Exchange(ctx, r.server.Dial, ip, peerfeed.Request{Version: 1, Target: id}, validSite, validDomain)
	s.mu.Lock()
	defer s.mu.Unlock()
	if generation != s.generation || ctx.Err() != nil {
		return nil, peerfeed.Err
	}
	// Reading the catalog explicitly also flushes the next background poll,
	// including when a previously authorized reader loses access.
	if e != nil || keys == nil {
		if !s.cache[id].at.After(started) {
			delete(s.cache, id)
		}
		return data.Lists, e
	}
	lists := make([]peerfeed.List, 0, min(len(keys), len(data.Lists)))
	for _, l := range data.Lists {
		if selected[l.Key] {
			lists = append(lists, l)
		}
	}
	if s.cache == nil {
		s.cache = map[string]siteCache{}
	}
	if old, ok := s.cache[id]; (ok || len(s.cache) < 8) && !old.at.After(started) {
		s.cache[id] = siteCache{address: ip, owner: owner, selection: selection, at: time.Now(), lists: lists}
	}
	return lists, nil
}
func (r *h2tRuntime) siteCatalog(ctx context.Context, c *local.Client, id string) ([]peerfeed.List, error) {
	st, e := c.Status(ctx)
	if e != nil {
		return nil, peerfeed.Err
	}
	return r.siteFetch(ctx, st, id, nil)
}

// A standby must be a different, explicitly selected node. It inherits
// only the same named keys, never all routes or a default route.
func (cmd h2tCommand) withSiteBackups() h2tCommand {
	backups := cmd.SiteBackups
	cmd.SiteBackups = nil
	if len(backups) == 0 || len(cmd.SiteKeys)+len(backups) > 8 || len(cmd.RouteSources)+len(backups) > 64 || cmd.AcceptRoutes {
		return cmd
	}
	selected := map[string][]string{}
	for k, v := range cmd.SiteKeys {
		selected[k] = v
	}
	cmd.RouteSources = slices.Clone(cmd.RouteSources)
	cmd.SiteBackups = map[string]string{}
	for primary, standby := range backups {
		keys := cmd.SiteKeys[primary]
		if len(keys) == 0 || !slices.Contains(cmd.RouteSources, primary) || standby == "" || standby == cmd.RouteOwnerID ||
			slices.Contains(cmd.RouteSources, standby) || selected[standby] != nil {
			continue
		}
		selected[standby] = keys
		cmd.SiteBackups[primary] = standby
		cmd.RouteSources = append(cmd.RouteSources, standby)
	}
	cmd.SiteKeys = selected
	return cmd
}

// A missing or renamed list is an empty grant. Keep LAN routes and
// complete-source selections independent of named list availability.
func (r *h2tRuntime) selectedSites(ctx context.Context, st *ipnstate.Status, cmd h2tCommand, routes []string) ([]string, *sitedns.Table) {
	if len(cmd.SiteKeys) == 0 {
		return routes, nil
	}
	t := &sitedns.Table{Until: time.Now().Add(60 * time.Second)}
	t.Pending = func(id string) { r.sites.pending(t, id) }
	if st == nil || st.Self == nil || string(st.Self.ID) != cmd.RouteOwnerID || cmd.AcceptRoutes || len(cmd.SiteKeys) > 8 {
		return slices.DeleteFunc(slices.Clone(routes), func(raw string) bool { p, _ := netip.ParsePrefix(raw); return !p.Addr().IsPrivate() }), nil
	}
	type peerResult struct {
		id    string
		lists []peerfeed.List
		err   error
	}
	results := make(chan peerResult, len(cmd.SiteKeys))
	// Keep at most eight selected sources and respect the 8s command
	// deadline even when all eight sources fail to answer (two waves).
	var order []string
	slots := make(chan struct{}, 4)
	for peer, keys := range cmd.SiteKeys {
		if len(keys) == 0 || len(keys) > peerfeed.MaxLists || !slices.Contains(cmd.RouteSources, peer) {
			t.Unavailable++
			continue
		}
		order = append(order, peer)
		go func() {
			slots <- struct{}{}
			defer func() { <-slots }()
			ls, err := r.siteFetch(ctx, st, peer, keys)
			results <- peerResult{peer, ls, err}
		}()
	}
	byOwner := map[netip.Prefix]string{}
	for _, peer := range st.Peer {
		if !currentDevicePeer(peer) || peer.PrimaryRoutes == nil || !peer.Online || peer.Expired {
			continue
		}
		for _, prefix := range peer.PrimaryRoutes.All() {
			if prev, ok := byOwner[prefix]; ok && prev != string(peer.ID) {
				byOwner[prefix] = ""
			} else {
				byOwner[prefix] = string(peer.ID)
			}
		}
	}
	filtered := []string{}
	var whole []string
	owned := map[string][]string{}
	for _, raw := range routes {
		p, err := netip.ParsePrefix(raw)
		if err != nil {
			continue
		}
		if p.Addr().IsPrivate() {
			if len(filtered) < maxIncomingRoutes {
				filtered = append(filtered, raw)
			}
			continue
		}
		id := byOwner[p]
		if id == "" || !validSite(p) || !slices.Contains(cmd.RouteSources, id) {
			continue
		}
		if _, ok := cmd.SiteKeys[id]; !ok {
			whole = append(whole, raw)
		} else {
			owned[id] = append(owned[id], raw)
		}
	}
	seen := map[string]bool{}
	// Prioritize LAN, then explicit lists, then whole-source selections.
	// Response latency must never decide which source fits on the phone.
	grouped := map[string]peerResult{}
	for range order {
		res := <-results
		grouped[res.id] = res
	}
	type catalog struct {
		ip    netip.Addr
		lists map[string]peerfeed.List
		index peerfeed.Routes
	}
	catalogs := map[string]catalog{}
	reserved := map[string]bool{}
	for _, standby := range cmd.SiteBackups {
		reserved[standby] = true
	}
	for id, res := range grouped {
		ip, err := sitePeer(st, id)
		if err != nil || res.err != nil {
			t.Unavailable++
			continue
		}
		source := catalog{ip: ip, lists: map[string]peerfeed.List{}, index: peerfeed.Index(owned[id], validSite)}
		for _, list := range res.lists {
			source.lists[list.Key] = list
		}
		catalogs[id] = source
	}
	slices.Sort(order)
	for _, primary := range order {
		if reserved[primary] {
			continue
		}
		for _, key := range cmd.SiteKeys[primary] {
			id := primary
			source := catalogs[id]
			list, found := source.lists[key]
			var routes []string
			if found {
				routes = source.index.Intersect(list.Routes)
			}
			// Switch the route grant and split-DNS owner together. Never
			// merge a standby's grants with a working primary's list.
			if standby := cmd.SiteBackups[primary]; standby != "" && len(routes) == 0 {
				backup := catalogs[standby]
				if alt, ok := backup.lists[key]; ok {
					other := backup.index.Intersect(alt.Routes)
					if len(other) > 0 || !found {
						id, source, list, found, routes = standby, backup, alt, true, other
						t.Fallback++
					}
				}
			}
			if !found {
				if source.ip.IsValid() {
					t.Missing++
				}
				continue
			}
			var granted []netip.Prefix
			for _, route := range routes {
				if !seen[route] {
					if len(filtered) >= maxIncomingRoutes {
						continue
					}
					seen[route] = true
					filtered = append(filtered, route)
				}
				p, _ := netip.ParsePrefix(route)
				granted = append(granted, p)
			}
			t.Add(sitedns.Binding{IP: source.ip, Peer: id, List: list, Allowed: granted})
		}
	}
	filtered = append(filtered, whole[:min(len(whole), maxIncomingRoutes-len(filtered))]...)
	slices.Sort(filtered)
	return filtered, t
}

func init() {
	dns.ZHSQuery = func(ctx context.Context, query []byte) ([]byte, bool) {
		r := activeRuntime()
		if r == nil || r.ctx.Err() != nil {
			return nil, false
		}
		t := r.sites.table.Load()
		if t == nil {
			return nil, false
		}
		g := r.gateway.Load()
		if g == nil || !g.accept {
			return nil, false
		}
		answer, ok := t.Answer(ctx, query, r.server.Dial, validSite, validDomain)
		if r.sites.table.Load() != t || r.ctx.Err() != nil {
			return nil, false
		}
		return answer, ok
	}
}

// Serve through tsnet only. Neither a LAN nor a cellular socket is opened.
func (r *h2tRuntime) serveSites() {
	ln, err := r.server.Listen("tcp4", ":"+peerfeed.Port)
	if err != nil {
		return
	}
	peerfeed.Serve(r.ctx, ln, r.answerSite, validDomain)
}
func (r *h2tRuntime) answerSite(ctx context.Context, remote net.Addr, q peerfeed.Request) (peerfeed.Reply, error) {
	g := r.gateway.Load()
	if g == nil || g.site == nil || len(g.public) == 0 || g.site.owner != q.Target {
		return peerfeed.Reply{}, peerfeed.Err
	}
	c, e := r.server.LocalClient()
	if e != nil {
		return peerfeed.Reply{}, peerfeed.Err
	}
	who, e := c.WhoIs(ctx, remote.String())
	if e != nil || who == nil || who.Node == nil || !slices.Contains(g.site.readers, string(who.Node.StableID)) {
		return peerfeed.Reply{}, peerfeed.Err
	}
	st, e := c.Status(ctx)
	if e != nil || st.Self == nil || string(st.Self.ID) != g.site.owner {
		return peerfeed.Reply{}, peerfeed.Err
	}
	addr, e := sitePeer(st, string(who.Node.StableID))
	src, _ := netip.ParseAddrPort(remote.String())
	if e != nil || src.Addr().Unmap() != addr {
		return peerfeed.Reply{}, peerfeed.Err
	}
	result, e := peerfeed.Respond(ctx, q, g.site.owner, g.site.lists, validSite, validDomain, physicalLookup(g.site.link), func(key, host string) {
		if r.gateway.Load() == g && !slices.ContainsFunc(g.site.lists, func(l peerfeed.List) bool { return l.Key == key && slices.Contains(l.Domains, host) }) {
			r.sites.discovered.Learn(g.site.scope, key, host)
		}
	})
	if r.gateway.Load() != g {
		return peerfeed.Reply{}, peerfeed.Err
	}
	return result, e
}

func (r *h2tRuntime) resolvePublished(ctx context.Context, g *wifiGateway, cmd h2tCommand, blocked []netip.Prefix, lookup publicLookup) error {
	var e error
	if len(cmd.SiteReaders) == 0 || len(cmd.SiteReaders) > 64 || len(cmd.SiteLists) == 0 || len(cmd.SiteLists) > peerfeed.MaxLists || cmd.RouteOwnerID == "" {
		g.public, g.missing, e = resolvePublicRoutes(ctx, cmd.GatewayPublic, blocked, maxPublishedRoutes-len(g.subnets), lookup)
		return e
	}
	active := strings.Split(cmd.GatewayPublic, ",")
	names := make([]string, 0, len(cmd.SiteLists))
	for name := range cmd.SiteLists {
		names = append(names, name)
	}
	slices.Sort(names)
	scope := peerfeed.Key(cmd.RouteOwnerID + ":" + cmd.GatewayPublic)
	entries := map[string][]string{}
	for _, name := range names {
		var roots []string
		for _, v := range cmd.SiteLists[name] {
			if slices.Contains(active, v) {
				entries[name] = append(entries[name], v)
				if validDomain(v) {
					roots = append(roots, v)
				}
			}
		}
		for _, host := range r.sites.discovered.For(scope, peerfeed.Key(name)) {
			if len(active) < maxPublicEntries && validDomain(host) && !slices.Contains(active, host) && slices.ContainsFunc(roots, func(d string) bool { return peerfeed.Under(host, d) }) {
				entries[name] = append(entries[name], host)
				active = append(active, host)
			}
		}
	}
	answers := map[string][]string{}
	var mu sync.Mutex
	watch := func(ctx context.Context, name string) ([]netip.Addr, error) {
		ips, err := lookup(ctx, name)
		if err == nil {
			mu.Lock()
			for _, ip := range ips {
				host := strings.TrimSuffix(name, ".")
				answers[host] = append(answers[host], ip.Unmap().String())
			}
			mu.Unlock()
		}
		return ips, err
	}
	g.public, g.missing, e = resolvePublicRoutes(ctx, strings.Join(active, ","), blocked, maxPublishedRoutes-len(g.subnets), watch)
	if e != nil && len(active) > len(strings.Split(cmd.GatewayPublic, ",")) {
		// Optional child domains must not evict manually configured routes.
		g.public, g.missing, e = resolvePublicRoutes(ctx, cmd.GatewayPublic, blocked, maxPublishedRoutes-len(g.subnets), watch)
	}
	if e != nil {
		return e
	}
	site := &gatewaySites{owner: cmd.RouteOwnerID, link: cmd.GatewayInterface, readers: cmd.SiteReaders, scope: scope}
	index := peerfeed.Index(routeNames(g.public), validSite)
	for _, name := range names {
		if len(entries[name]) > 0 {
			list := index.NewList(name, entries[name], answers)
			list.Domains = slices.DeleteFunc(list.Domains, func(d string) bool { return !slices.Contains(cmd.SiteLists[name], d) })
			site.lists = append(site.lists, list)
		}
	}
	if peerfeed.Validate(site.lists, validSite, validDomain) == nil {
		g.site = site
	}
	return nil
}
