package main

import (
	"context"
	"errors"
	"io"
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
			g.public, publicErr = resolvePublicRoutes(ctx, cmd.GatewayPublic, blocked, maxWiFiRoutes-len(g.subnets), lookup)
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
	return cmd.AcceptRoutes || cmd.AcceptLAN || (cmd.XKeenSourceID != "" && cmd.XKeenOwnerID != "")
}

func incomingFromPeers(st *ipnstate.Status, blocked []netip.Prefix, cmd h2tCommand) []string {
	routes := []netip.Prefix{}
	if st == nil || st.BackendState != "Running" || !cmd.receivesRoutes() {
		return []string{}
	}
	// Legacy all-peers access is never a fallback for an incomplete selection.
	legacy := cmd.AcceptRoutes && !cmd.AcceptLAN && cmd.XKeenSourceID == "" && cmd.XKeenOwnerID == ""
	source := cmd.XKeenSourceID
	if st.Self == nil || cmd.XKeenOwnerID == "" || cmd.XKeenOwnerID != string(st.Self.ID) || source == cmd.XKeenOwnerID {
		source = ""
	}
	var competing []netip.Prefix
	if source != "" {
		matches := 0
		for _, peer := range st.Peer {
			if !currentDevicePeer(peer) {
				continue
			}
			if string(peer.ID) == source {
				matches++
				continue
			}
			if peer.PrimaryRoutes == nil {
				continue
			}
			for _, other := range peer.PrimaryRoutes.All() {
				if other.Addr().Is4() && other.Bits() > 0 {
					competing = append(competing, other)
				}
			}
		}
		if matches != 1 {
			source = ""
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
			if p.String() == xkeenPool {
				if source == "" || string(peer.ID) != source || cmd.XKeenMask&7 == 0 || intersects(p, competing) {
					continue
				}
			} else if !legacy {
				if p.Addr().IsPrivate() {
					if !cmd.AcceptLAN {
						continue
					}
				} else if source == "" || string(peer.ID) != source || slices.ContainsFunc(competing, func(other netip.Prefix) bool {
					return other.Bits() >= p.Bits() && other.Overlaps(p)
				}) {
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
	return routeNames(routes[:min(len(routes), maxIncomingRoutes)])
}

func (r *h2tRuntime) gatewayRoutes(ctx context.Context, client *local.Client, cmd h2tCommand) ([]string, string, error) {
	g := r.gateway.Load()
	if g == nil || ctx.Err() != nil || r.ctx.Err() != nil || cmd.receivesRoutes() && !g.accept {
		return []string{}, "", errors.New("Настройки маршрутов ещё не подтверждены")
	}
	own := strings.Join(routeNames(g.public), ",")
	if !g.accept || !cmd.receivesRoutes() {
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
	routes := incomingFromPeers(st, blocked, cmd)
	if r.gateway.Load() != g || r.ctx.Err() != nil || ctx.Err() != nil {
		return []string{}, "", errors.New("Сеть изменилась во время проверки маршрутов")
	}
	return routes, own, nil
}

const xkeenPool = "10.253.240.0/20"

// Ask the selected node over the encrypted tailnet. Never import arbitrary
// resolvers, networks or suffixes from the other end.
func (r *h2tRuntime) verifiedSites(ctx context.Context, client *local.Client, cmd h2tCommand) int {
	if r.server == nil {
		return 0
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	st, err := client.Status(ctx)
	if err != nil || st == nil || !slices.Contains(incomingFromPeers(st, nil, cmd), xkeenPool) {
		return 0
	}
	for _, peer := range currentDevicePeers(st) {
		if string(peer.ID) != cmd.XKeenSourceID {
			continue
		}
		for _, ip := range peer.TailscaleIPs {
			if !ip.Is4() || !netip.MustParsePrefix("100.64.0.0/10").Contains(ip) {
				continue
			}
			conn, err := r.server.Dial(ctx, "tcp", ip.String()+":18531")
			if err != nil {
				return 0
			}
			defer conn.Close()
			limit, _ := ctx.Deadline()
			conn.SetDeadline(limit)
			var reply [5]byte
			if _, err = io.ReadFull(conn, reply[:]); err == nil && string(reply[:4]) == "TSK1" && ctx.Err() == nil {
				return int(reply[4]) & cmd.XKeenMask & 7
			}
			return 0
		}
	}
	return 0
}

func (r *h2tRuntime) gatewayCommand(ctx context.Context, client *local.Client, cmd h2tCommand, lookup publicLookup) h2tReply {
	reply := h2tReply{IncomingRoutes: []string{}}
	write := cmd.Action == "wifiGateway"
	if write {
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
	if !write && err == nil && slices.Contains(reply.IncomingRoutes, xkeenPool) {
		reply.XKeenMask = r.verifiedSites(ctx, client, cmd)
		if reply.XKeenMask == 0 {
			reply.IncomingRoutes = slices.DeleteFunc(reply.IncomingRoutes, func(route string) bool { return route == xkeenPool })
		}
	}
	if err != nil && !write {
		reply.Error = err.Error()
		return reply
	}
	if reply.PublicUnavailable {
		reply.PublicRoutes = ""
	}
	reply.OK = true
	return reply
}
