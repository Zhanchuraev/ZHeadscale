package main

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"strings"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
)

// The UI asks for a refresh every minute. A dead updater must not leave the
// last DNS answer as an indefinite advertisement.
const publicLease = 2 * time.Minute

// Returned only after LocalAPI has confirmed the new LAN and receive settings
// and the withdrawal of every previous public route.
type publicRoutesUnavailable struct{ error }

func (r *h2tRuntime) stopLeaseLocked() {
	if r.gatewayLease != nil {
		r.gatewayLease.Stop()
		r.gatewayLease = nil
	}
}

func (r *h2tRuntime) withdrawLocked(client *local.Client) {
	r.stopLeaseLocked()
	ctx, cancel := context.WithTimeout(r.ctx, 1200*time.Millisecond)
	defer cancel()
	// Do not touch the user's choice of peer, DNS, authentication or other prefs.
	prefs, err := client.GetPrefs(ctx)
	if err == nil && prefs != nil && !prefs.RouteAll && len(prefs.AdvertiseRoutes) == 0 {
		return
	}
	_, _ = client.EditPrefs(ctx, &ipn.MaskedPrefs{AdvertiseRoutesSet: true, RouteAllSet: true})
}

func (r *h2tRuntime) withdrawIfSuspended(client *local.Client) {
	r.gatewayMu.Lock()
	defer r.gatewayMu.Unlock()
	if r.gateway.Load() == nil && r.ctx.Err() == nil {
		r.withdrawLocked(client)
	}
}

func (r *h2tRuntime) expirePublic(client *local.Client, previous *wifiGateway) {
	r.gatewayMu.Lock()
	defer r.gatewayMu.Unlock()
	ticket := &wifiGateway{}
	if r.ctx.Err() != nil || !r.gateway.CompareAndSwap(previous, ticket) {
		return
	}
	fallback := *previous
	fallback.public = nil
	fallback.missing = nil
	ctx, cancel := context.WithTimeout(r.ctx, 2*time.Second)
	defer cancel()
	if err := r.commitGateway(ctx, client, &fallback, ticket); err != nil {
		r.withdrawLocked(client)
	}
}

// Validate a fresh path before committing. A concurrent H2TSuspendGateway
// invalidates the ticket, including during an in-flight DNS or LocalAPI call.
func (r *h2tRuntime) configureGateway(ctx context.Context, client *local.Client, cmd h2tCommand, lookup publicLookup) error {
	epoch := r.gatewayEpoch.Load()
	r.gatewayMu.Lock()
	defer r.gatewayMu.Unlock()
	if ctx.Err() != nil || r.ctx.Err() != nil || epoch != r.gatewayEpoch.Load() {
		return errors.New("Сеть изменилась")
	}
	r.stopLeaseLocked()
	g, err := parseConnectedWiFiGateway(cmd.Value, cmd.GatewayExit, cmd.GatewayLAN)
	if err != nil {
		r.gateway.Store(nil)
		r.withdrawLocked(client)
		return err
	}
	g.accept = cmd.receivesRoutes()
	// Keep the acknowledged snapshot usable during a routine DNS refresh.
	// A physical network change suspends it immediately, without waiting for DNS.
	var publicErr error
	if strings.TrimSpace(cmd.GatewayPublic) != "" {
		locals, e := localExclusions(cmd.GatewayLAN)
		if e != nil {
			publicErr = e
		} else {
			g.locals = locals
			blocked := slices.Concat(g.locals, g.subnets)
			publicErr = r.resolvePublished(ctx, g, cmd, blocked, lookup)
		}
	}
	ticket := &wifiGateway{}
	r.gateway.Store(ticket)
	if epoch != r.gatewayEpoch.Load() {
		r.gateway.Store(nil)
		r.withdrawLocked(client)
		return errors.New("Сеть изменилась, маршруты будут проверены повторно")
	}
	// On a DNS failure, first withdraw the old public routes while retaining a
	// valid unrelated LAN selection. A failed commit leaves forwarding closed.
	if err := r.commitGateway(ctx, client, g, ticket); err != nil {
		r.gateway.Store(nil)
		r.withdrawLocked(client)
		return err
	}
	if publicErr != nil {
		return publicRoutesUnavailable{publicErr}
	}
	if len(g.public) > 0 {
		r.gatewayLease = time.AfterFunc(publicLease, func() { r.expirePublic(client, g) })
	}
	return nil
}

func (cmd h2tCommand) receivesRoutes() bool {
	return cmd.AcceptRoutes || cmd.AcceptLAN || (len(cmd.RouteSources) > 0 && cmd.RouteOwnerID != "")
}

func incomingFromPeers(st *ipnstate.Status, blocked []netip.Prefix, cmd h2tCommand) []string {
	routes := []netip.Prefix{}
	if st == nil || st.BackendState != "Running" || !cmd.receivesRoutes() {
		return []string{}
	}
	// Legacy all-peers access is never a fallback for an incomplete selection.
	legacy := cmd.AcceptRoutes && !cmd.AcceptLAN && len(cmd.RouteSources) == 0 && cmd.RouteOwnerID == ""
	// Bind opt-in to this registration. A duplicate or missing peer ID cannot
	// inherit a grant. Losing one peer must not remove other working sources.
	sources := map[string]int{}
	if st.Self != nil && cmd.RouteOwnerID != "" && cmd.RouteOwnerID == string(st.Self.ID) && len(cmd.RouteSources) <= 64 {
		for _, id := range cmd.RouteSources {
			if id != "" && id != cmd.RouteOwnerID {
				sources[id] = 0
			}
		}
	}
	claims := make(map[netip.Prefix]string)
	contested := make(map[netip.Prefix]bool)
	if len(sources) > 0 {
		for _, peer := range st.Peer {
			if !currentDevicePeer(peer) {
				continue
			}
			id := string(peer.ID)
			if _, ok := sources[id]; ok {
				sources[id]++
			}
			if peer.PrimaryRoutes != nil {
				for _, other := range peer.PrimaryRoutes.All() {
					if other.Addr().Is4() && other.Bits() > 0 {
						p := other.Masked()
						if owner, seen := claims[p]; seen && owner != id {
							contested[p] = true
						} else {
							claims[p] = id
						}
					}
				}
			}
		}
	}
	// Every overlapping CIDR pair is an ancestor and a descendant.
	// Walk at most 31 parents per IPv4 route instead of scanning the
	// tailnet for each received prefix on every refresh. Keep track of
	// actual ambiguous claims separately from transitive conflicts.
	ambiguous := make(map[netip.Prefix]bool)
	for p := range contested {
		ambiguous[p] = true
	}
	for p, id := range claims {
		for bits := p.Bits() - 1; bits > 0; bits-- {
			parent := netip.PrefixFrom(p.Addr(), bits).Masked()
			if other, found := claims[parent]; found && (id != other || ambiguous[parent] || ambiguous[p]) {
				contested[parent] = true
				contested[p] = true
			}
		}
	}
	if st.Self != nil && st.Self.PrimaryRoutes != nil {
		blocked = slices.Clone(blocked)
		for _, p := range st.Self.PrimaryRoutes.All() {
			if p.Addr().Is4() && p.Bits() > 0 {
				blocked = append(blocked, p)
			}
		}
	}
	unique := map[netip.Prefix]bool{}
	for _, peer := range currentDevicePeers(st) {
		if !peer.Online || peer.Expired || peer.PrimaryRoutes == nil {
			continue
		}
		for _, p := range peer.PrimaryRoutes.All() {
			if unique[p] || !incomingAllowed(p, blocked) {
				continue
			}
			// Do not broaden grants saved by the old all-peers receive mode.
			if legacy && !p.Addr().IsPrivate() && p.Bits() < 24 {
				continue
			}
			if !legacy {
				if p.Addr().IsPrivate() {
					if !cmd.AcceptLAN {
						continue
					}
				} else if sources[string(peer.ID)] != 1 || contested[p] || claims[p] != string(peer.ID) {
					// Never install a site prefix if a different peer could
					// capture some of its traffic via a more specific route.
					continue
				}
			}
			unique[p] = true
			routes = append(routes, p)
		}
	}
	slices.SortFunc(routes, func(a, b netip.Prefix) int { return a.Compare(b) })
	// Named-list grants must be intersected before trimming. Otherwise
	// unrelated prefixes from a large source can hide the chosen list.
	if len(routes) > maxIncomingRoutes && len(cmd.SiteKeys) == 0 {
		// New public routes must not push an accepted LAN out of the tunnel.
		slices.SortStableFunc(routes, func(a, b netip.Prefix) int {
			if a.Addr().IsPrivate() == b.Addr().IsPrivate() {
				return 0
			}
			if a.Addr().IsPrivate() {
				return -1
			}
			return 1
		})
		routes = routes[:maxIncomingRoutes]
	}
	return routeNames(routes)
}

func (r *h2tRuntime) gatewayRoutes(ctx context.Context, client *local.Client, cmd h2tCommand) ([]string, string, error) {
	g := r.gateway.Load()
	if g == nil || ctx.Err() != nil || r.ctx.Err() != nil || cmd.receivesRoutes() && !g.accept {
		return []string{}, "", errors.New("Настройки маршрутов ещё не подтверждены")
	}
	own := strings.Join(routeNames(g.public), ",")
	if !g.accept || !cmd.receivesRoutes() || cmd.Action == "wifiGateway" && len(cmd.SiteKeys) > 0 {
		return []string{}, own, nil
	}
	locals, err := localExclusions(cmd.GatewayLAN)
	if err != nil {
		return []string{}, own, err
	}
	st, err := client.Status(ctx)
	if err != nil || st == nil || st.BackendState != "Running" || st.Self == nil {
		return []string{}, own, errors.New("Не удалось получить подтверждённые маршруты Tailscale")
	}
	blocked := slices.Concat(locals, g.locals, g.subnets, g.public)
	for _, ip := range st.TailscaleIPs {
		if ip.Is4() {
			blocked = append(blocked, netip.PrefixFrom(ip, 32))
		}
	}
	r.sites.mu.Lock()
	generation := r.sites.generation
	r.sites.mu.Unlock()
	cmd = cmd.withSiteBackups()
	routes := incomingFromPeers(st, blocked, cmd)
	routes, table := r.selectedSites(ctx, st, cmd, routes)
	r.sites.mu.Lock()
	defer r.sites.mu.Unlock()
	if generation != r.sites.generation || r.gateway.Load() != g || r.ctx.Err() != nil || ctx.Err() != nil {
		return []string{}, "", errors.New("Сеть изменилась во время проверки маршрутов")
	}
	if cmd.Action == "incomingRoutes" {
		if st.ExitNodeStatus != nil {
			table = nil
		}
		r.sites.table.Store(table)
	}
	return routes[:min(len(routes), maxIncomingRoutes)], own, nil
}

func (r *h2tRuntime) gatewayCommand(ctx context.Context, client *local.Client, cmd h2tCommand, lookup publicLookup) h2tReply {
	reply := h2tReply{IncomingRoutes: []string{}}
	write := cmd.Action == "wifiGateway"
	if write {
		if len(cmd.SiteKeys) == 0 {
			r.sites.reset()
		}
		if err := r.configureGateway(ctx, client, cmd, lookup); err != nil {
			reply.Error = err.Error()
			var partial publicRoutesUnavailable
			if !errors.As(err, &partial) {
				return reply
			}
			reply.PublicUnavailable = true
		}
	}
	// A temporary read failure is not an authoritative empty set. Conversely,
	// a failed status read must not undo an acknowledged preferences write.
	var err error
	reply.IncomingRoutes, reply.PublicRoutes, err = r.gatewayRoutes(ctx, client, cmd)
	if err != nil && !write {
		reply.Error = err.Error()
		return reply
	}
	if !write && err == nil {
		if t := r.sites.table.Load(); t != nil {
			reply.SiteDomains = t.Domains()
			reply.SiteUnavailable = t.Unavailable
			reply.SiteMissing = t.Missing
			reply.SiteConflicts = t.Conflicts
			reply.SiteFallback = t.Fallback
			reply.SiteLimited = t.Limited
		}
	}
	if reply.PublicUnavailable {
		reply.PublicRoutes = ""
	} else if g := r.gateway.Load(); write && g != nil && reply.PublicRoutes != "" {
		reply.PublicMissingCount = len(g.missing)
		reply.PublicMissing = g.missing[:min(3, len(g.missing))]
	}
	reply.OK = true
	return reply
}
