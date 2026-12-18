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
	address netip.Addr
	owner   string
	at      time.Time
	lists   []peerfeed.List
}
type siteState struct {
	mu         sync.Mutex
	cache      map[string]siteCache
	table      atomic.Pointer[sitedns.Table]
	discovered peerfeed.Discoveries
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
func (r *h2tRuntime) siteFetch(ctx context.Context, st *ipnstate.Status, id string, force bool) ([]peerfeed.List, error) {
	ip, e := sitePeer(st, id)
	if e != nil {
		return nil, e
	}
	owner := string(st.Self.ID)
	s := &r.sites
	s.mu.Lock()
	cached, ok := s.cache[id]
	s.mu.Unlock()
	if !force && ok && cached.owner == owner && cached.address == ip && time.Since(cached.at) < 25*time.Second {
		return cached.lists, nil
	}
	data, e := peerfeed.Exchange(ctx, r.server.Dial, ip, peerfeed.Request{Version: 1, Target: id}, validSite, validDomain)
	if e != nil {
		return nil, e
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cache == nil || len(s.cache) >= 16 {
		s.cache = map[string]siteCache{}
	}
	s.cache[id] = siteCache{ip, owner, time.Now(), data.Lists}
	return data.Lists, nil
}
func (r *h2tRuntime) siteCatalog(ctx context.Context, c *local.Client, id string) ([]peerfeed.List, error) {
	st, e := c.Status(ctx)
	if e != nil {
		return nil, peerfeed.Err
	}
	return r.siteFetch(ctx, st, id, true)
}

// A missing or renamed list is an empty grant. Keep LAN routes and
// complete-source selections independent of named list availability.
func (r *h2tRuntime) selectedSites(ctx context.Context, st *ipnstate.Status, cmd h2tCommand, routes []string) ([]string, *sitedns.Table) {
	if len(cmd.SiteKeys) == 0 {
		return routes, nil
	}
	t := &sitedns.Table{Until: time.Now().Add(60 * time.Second)}
	if st == nil || st.Self == nil || string(st.Self.ID) != cmd.RouteOwnerID || cmd.AcceptRoutes || len(cmd.SiteKeys) > 8 {
		return slices.DeleteFunc(slices.Clone(routes), func(raw string) bool { p, _ := netip.ParsePrefix(raw); return !p.Addr().IsPrivate() }), nil
	}
	type peerResult struct {
		id    string
		lists []peerfeed.List
	}
	results := make(chan peerResult, len(cmd.SiteKeys))
	var n int
	for peer, keys := range cmd.SiteKeys {
		if len(keys) == 0 || !slices.Contains(cmd.RouteSources, peer) {
			continue
		}
		n++
		go func() { ls, _ := r.siteFetch(ctx, st, peer, false); results <- peerResult{peer, ls} }()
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
	owned := map[string][]string{}
	for _, raw := range routes {
		p, err := netip.ParsePrefix(raw)
		if err != nil {
			continue
		}
		if p.Addr().IsPrivate() {
			filtered = append(filtered, raw)
			continue
		}
		id := byOwner[p]
		if id == "" || !validSite(p) || !slices.Contains(cmd.RouteSources, id) {
			continue
		}
		if _, ok := cmd.SiteKeys[id]; !ok {
			filtered = append(filtered, raw)
		} else {
			owned[id] = append(owned[id], raw)
		}
	}
	seen := map[string]bool{}
	for range n {
		res := <-results
		keys := cmd.SiteKeys[res.id]
		ip, e := sitePeer(st, res.id)
		if e != nil {
			continue
		}
		for _, l := range res.lists {
			if !slices.Contains(keys, l.Key) {
				continue
			}
			var granted []netip.Prefix
			for _, route := range peerfeed.Intersect([]peerfeed.List{l}, []string{l.Key}, owned[res.id], validSite) {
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
			t.Add(sitedns.Binding{IP: ip, Peer: res.id, List: l, Allowed: granted})
		}
	}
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
	for _, name := range names {
		if len(entries[name]) > 0 {
			list := peerfeed.NewList(name, entries[name], answers, routeNames(g.public), validSite)
			list.Domains = slices.DeleteFunc(list.Domains, func(d string) bool { return !slices.Contains(cmd.SiteLists[name], d) })
			site.lists = append(site.lists, list)
		}
	}
	if peerfeed.Validate(site.lists, validSite, validDomain) == nil {
		g.site = site
	}
	return nil
}
