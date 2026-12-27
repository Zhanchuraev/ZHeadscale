package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"headtotail.dev/stagea/internal/peerfeed"
	"io"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/views"
)

func gatewayClient(t *testing.T, prefs *ipn.Prefs) *local.Client {
	t.Helper()
	return &local.Client{OmitAuth: true, Transport: gatewayTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.Path != "/localapi/v0/prefs" {
			return nil, fmt.Errorf("unexpected request %s", req.URL.Path)
		}
		switch req.Method {
		case http.MethodPatch:
			var mask ipn.MaskedPrefs
			if err := json.NewDecoder(req.Body).Decode(&mask); err != nil {
				return nil, err
			}
			if mask.AdvertiseRoutesSet {
				prefs.AdvertiseRoutes = mask.AdvertiseRoutes
			}
			if mask.RouteAllSet {
				prefs.RouteAll = mask.RouteAll
			}
		case http.MethodGet:
		default:
			return nil, errors.New("unexpected method")
		}
		body, err := json.Marshal(prefs)
		if err != nil {
			return nil, err
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(string(body)))}, nil
	})}
}

func TestGatewayPublicRollover(t *testing.T) {
	r := &h2tRuntime{ctx: t.Context()}
	t.Cleanup(r.stopLeaseLocked)
	prefs := ipn.Prefs{}
	client := gatewayClient(t, &prefs)
	cmd := h2tCommand{Value: "192.168.9.4", GatewayLAN: "192.168.9.0/24", GatewayPublic: "example.org", AcceptRoutes: true}
	set := func(answer string) error {
		return r.configureGateway(t.Context(), client, cmd, func(ctx context.Context, domain string) ([]netip.Addr, error) {
			if answer == "" {
				return nil, errors.New("no DNS")
			}
			return []netip.Addr{netip.MustParseAddr(answer)}, nil
		})
	}
	if err := set("9.9.9.9"); err != nil || !prefs.RouteAll || prefs.AdvertisesExitNode() || !r.gateway.Load().allows(netip.MustParseAddr("9.9.9.9")) {
		t.Fatalf("publish: %v %+v", err, prefs)
	}
	prior := r.gateway.Load()
	if err := set("8.8.8.8"); err != nil {
		t.Fatal(err)
	}
	r.expirePublic(client, prior)
	if !slices.Equal(routeNames(prefs.AdvertiseRoutes), []string{"192.168.9.4/32", "8.8.8.8/32"}) || r.gateway.Load().allows(netip.MustParseAddr("9.9.9.9")) {
		t.Fatal("old DNS answer or stale timer survived")
	}
	if err := set(""); err == nil || !slices.Equal(routeNames(prefs.AdvertiseRoutes), []string{"192.168.9.4/32"}) || !prefs.RouteAll || r.gateway.Load().allows(netip.MustParseAddr("8.8.8.8")) {
		t.Fatal("failed DNS retained a public address or disturbed LAN acceptance")
	}
	if err := set("9.9.9.9"); err != nil {
		t.Fatal(err)
	}
	r.expirePublic(client, r.gateway.Load())
	if !slices.Equal(routeNames(prefs.AdvertiseRoutes), []string{"192.168.9.4/32"}) || !prefs.RouteAll {
		t.Fatal("lease expiry did not preserve LAN")
	}
	cmd = h2tCommand{}
	if err := set(""); err != nil || len(prefs.AdvertiseRoutes) > 0 || prefs.RouteAll {
		t.Fatalf("disable failed: %v", err)
	}
}

func TestGatewayCommandPartialDNS(t *testing.T) {
	r := &h2tRuntime{ctx: t.Context()}
	t.Cleanup(r.stopLeaseLocked)
	prefs := ipn.Prefs{AdvertiseRoutes: []netip.Prefix{netip.MustParsePrefix("9.9.9.9/32")}}
	client := gatewayClient(t, &prefs)
	cmd := h2tCommand{Action: "wifiGateway", GatewayLAN: "192.168.9.0/24", Value: "192.168.9.4", GatewayPublic: "example.org", AcceptRoutes: true}
	reply := r.gatewayCommand(t.Context(), client, cmd, func(context.Context, string) ([]netip.Addr, error) {
		return nil, errors.New("no DNS")
	})
	if !reply.OK || !reply.PublicUnavailable || reply.PublicRoutes != "" || reply.Error == "" {
		t.Fatalf("partial application not reported: %+v", reply)
	}
	if !prefs.RouteAll || !slices.Equal(routeNames(prefs.AdvertiseRoutes), []string{"192.168.9.4/32"}) ||
		!r.gateway.Load().allows(netip.MustParseAddr("192.168.9.4")) || r.gateway.Load().allows(netip.MustParseAddr("9.9.9.9")) {
		t.Fatal("partial result did not match applied routes")
	}
	b, err := json.Marshal(reply)
	if err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{`"ok":true`, `"publicUnavailable":true`, `"publicRoutes":""`, `"incomingRoutes":[]`} {
		if !strings.Contains(string(b), field) {
			t.Fatalf("missing field %s in %s", field, b)
		}
	}
	// This client accepts preference writes but rejects every status request.
	cmd.GatewayPublic = ""
	reply = r.gatewayCommand(t.Context(), client, cmd, nil)
	if !reply.OK || reply.PublicUnavailable || reply.Error != "" {
		t.Fatalf("status failure masked successful preferences write: %+v", reply)
	}
	cmd.Value = "192.168.8.1"
	reply = r.gatewayCommand(t.Context(), client, cmd, nil)
	if reply.OK || reply.PublicUnavailable || reply.Error == "" {
		t.Fatalf("invalid LAN treated as partial write: %+v", reply)
	}
}

func TestIncomingRouteReadErrors(t *testing.T) {
	for _, tc := range []struct {
		name, lan, body string
		ok              bool
	}{
		{"unconfirmed local network", "bad", "", false},
		{"failed status", "", "", false},
		{"starting", "", `{"BackendState":"Starting","Self":{}}`, false},
		{"missing self", "", `{"BackendState":"Running"}`, false},
		{"running with no peers", "", `{"BackendState":"Running","Self":{"ID":"self"},"Peer":{}}`, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &h2tRuntime{ctx: t.Context()}
			r.gateway.Store(&wifiGateway{accept: true})
			client := &local.Client{OmitAuth: true, Transport: gatewayTransport(func(req *http.Request) (*http.Response, error) {
				if tc.lan != "" || req.Method != http.MethodGet || req.URL.Path != "/localapi/v0/status" {
					t.Fatalf("unexpected request %s %s", req.Method, req.URL.Path)
				}
				if tc.body == "" {
					return nil, errors.New("status unavailable")
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
			})}
			cmd := h2tCommand{Action: "incomingRoutes", AcceptRoutes: true, GatewayLAN: tc.lan}
			reply := r.gatewayCommand(t.Context(), client, cmd, nil)
			if reply.OK != tc.ok || (reply.Error == "") != tc.ok || reply.IncomingRoutes == nil || len(reply.IncomingRoutes) != 0 {
				t.Fatalf("invalid read reply: %+v", reply)
			}
		})
	}
}

func TestGatewaySuspensionDuringLookup(t *testing.T) {
	r := &h2tRuntime{ctx: t.Context()}
	t.Cleanup(r.stopLeaseLocked)
	prefs := ipn.Prefs{AdvertiseRoutes: []netip.Prefix{netip.MustParsePrefix("9.9.9.9/32")}}
	client := gatewayClient(t, &prefs)
	err := r.configureGateway(t.Context(), client, h2tCommand{GatewayPublic: "example.org"}, func(context.Context, string) ([]netip.Addr, error) {
		r.gatewayEpoch.Add(1)
		r.gateway.Store(nil)
		return []netip.Addr{netip.MustParseAddr("8.8.8.8")}, nil
	})
	if err == nil || len(prefs.AdvertiseRoutes) > 0 || r.gateway.Load() != nil {
		t.Fatalf("stale gateway: %v", err)
	}
}

func TestScopedIncomingRoutes(t *testing.T) {
	makePeer := func(id string, routes ...string) *ipnstate.PeerStatus {
		list := []netip.Prefix{}
		for _, cidr := range routes {
			list = append(list, netip.MustParsePrefix(cidr))
		}
		primary := views.SliceOf(list)
		return &ipnstate.PeerStatus{ID: tailcfg.StableNodeID(id), HostName: "same-name", Online: true, InNetworkMap: true,
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.17")}, PrimaryRoutes: &primary}
	}
	wide := makePeer("chosen", "64.15.112.0/20", "8.8.0.0/14")
	probe := &ipnstate.Status{BackendState: "Running", Self: makePeer("phone"), Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NewNode().Public(): wide}}
	pick := h2tCommand{RouteOwnerID: "phone", RouteSources: []string{"chosen"}}
	if got := incomingFromPeers(probe, nil, pick); !slices.Equal(got, []string{"8.8.0.0/14", "64.15.112.0/20"}) {
		t.Fatal(got)
	}
	if got := incomingFromPeers(probe, nil, h2tCommand{AcceptRoutes: true}); len(got) != 0 {
		t.Fatal("legacy grant enlarged")
	}
	many := []string{"192.168.32.0/24"}
	for i := range 1030 {
		many = append(many, fmt.Sprintf("8.5.%d.%d/32", i/256, i%256))
	}
	probe.Peer = map[key.NodePublic]*ipnstate.PeerStatus{key.NewNode().Public(): makePeer("chosen", many...)}
	pick.AcceptLAN = true
	if got := incomingFromPeers(probe, nil, pick); len(got) != 1024 || !slices.Contains(got, "192.168.32.0/24") {
		t.Fatal("LAN displaced", len(got))
	}
	t.Run("select before trimming", func(t *testing.T) {
		list := peerfeed.List{Name: "Selected", Key: peerfeed.Key("Selected"), Domains: []string{"video.example"}, Routes: []string{many[len(many)-1], "9.9.9.9/32"}}
		keys := []string{list.Key, peerfeed.Key("Removed")}
		selection := pick
		selection.SiteKeys = map[string][]string{"chosen": keys}
		r := &h2tRuntime{ctx: t.Context()}
		r.sites.cache = map[string]siteCache{"chosen": {address: netip.MustParseAddr("100.64.0.17"), owner: "phone", at: time.Now(), selection: peerfeed.Key(strings.Join(keys, ",")), lists: []peerfeed.List{list}}}
		got, table := r.selectedSites(t.Context(), probe, selection, incomingFromPeers(probe, nil, selection))
		if table == nil || table.Missing != 1 || table.Unavailable != 0 || len(got) != 2 || !slices.Contains(got, many[len(many)-1]) || !slices.Contains(got, many[0]) {
			t.Fatal(got, table)
		}
		if b := table.Match("a.video.example"); b == nil || len(b.Allowed) != 1 || b.Allowed[0].String() != many[len(many)-1] {
			t.Fatal(b)
		}
		r.sites.table.Store(table)
		table.Pending("chosen")
		if !r.sites.cache["chosen"].pending {
			t.Fatal("missed pending grant")
		}
		r.sites.reset()
		table.Pending("chosen")
		if r.sites.cache != nil || r.sites.table.Load() != nil {
			t.Fatal("retained stale link")
		}
		selection.SiteKeys = map[string][]string{"chosen": {""}}
		got, table = r.selectedSites(t.Context(), probe, selection, incomingFromPeers(probe, nil, selection))
		if len(got) != 1 || got[0] != many[0] || table.Unavailable != 1 {
			t.Fatal(got, table)
		}
	})
	t.Run("named standby without broadening", func(t *testing.T) {
		scoped := *probe
		primary := makePeer("chosen", "8.8.8.8/32")
		backup := makePeer("backup", "9.9.9.9/32", "1.1.1.1/32")
		backup.TailscaleIPs = []netip.Addr{netip.MustParseAddr("100.64.0.18")}
		scoped.Peer = map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): primary, key.NewNode().Public(): backup,
		}
		k := peerfeed.Key("Video")
		cmd := pick
		cmd.SiteKeys = map[string][]string{"chosen": {k}}
		cmd.SiteBackups = map[string]string{"chosen": "backup"}
		cmd = cmd.withSiteBackups()
		r := &h2tRuntime{ctx: t.Context()}
		r.sites.cache = map[string]siteCache{}
		for _, peer := range []*ipnstate.PeerStatus{primary, backup} {
			list := peerfeed.List{Key: k, Name: "Video", Domains: []string{"video.example"}, Routes: []string{peer.PrimaryRoutes.At(0).String()}}
			r.sites.cache[string(peer.ID)] = siteCache{owner: "phone", address: peer.TailscaleIPs[0], at: time.Now(), selection: peerfeed.Key(k), lists: []peerfeed.List{list}}
		}
		for _, tc := range []struct {
			on          bool
			want, owner string
			fallback    int
		}{{true, "8.8.8.8/32", "chosen", 0}, {false, "9.9.9.9/32", "backup", 1}, {true, "8.8.8.8/32", "chosen", 0}} {
			primary.Online = tc.on
			got, table := r.selectedSites(t.Context(), &scoped, cmd, incomingFromPeers(&scoped, nil, cmd))
			b := table.Match("m.video.example")
			if !slices.Equal(got, []string{tc.want}) || b == nil || b.Peer != tc.owner || table.Fallback != tc.fallback {
				t.Fatal(tc, got, table)
			}
		}
		backup.Online = false
		primary.Online = false
		if got, _ := r.selectedSites(t.Context(), &scoped, cmd, incomingFromPeers(&scoped, nil, cmd)); len(got) != 0 {
			t.Fatal(got)
		}
	})
	t.Run("ambiguous prefixes do not affect siblings", func(t *testing.T) {
		scoped := *probe
		scoped.Peer = map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): makePeer("chosen", "8.8.8.0/24", "8.8.8.1/32", "8.8.8.2/32"),
			key.NewNode().Public(): makePeer("other", "8.8.8.1/32"),
		}
		if got := incomingFromPeers(&scoped, nil, pick); !slices.Equal(got, []string{"8.8.8.2/32"}) {
			t.Fatal(got)
		}
	})
	source := makePeer("chosen", "10.3.0.0/16", "8.8.8.0/24", "8.8.4.4/32", "9.9.9.9/32", "1.1.1.0/24", "8.0.0.0/12", "192.0.2.0/24", "100.64.0.1/32", "0.0.0.0/0", "::/0")
	other := makePeer("other", "192.168.33.0/24", "1.0.0.1/32")
	st := &ipnstate.Status{BackendState: "Running", Self: makePeer("phone", "9.9.9.9/32"),
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NewNode().Public(): source, key.NewNode().Public(): other}}
	blocked := []netip.Prefix{netip.MustParsePrefix("1.1.1.20/32")}
	check := func(cmd h2tCommand, want ...string) {
		t.Helper()
		if got := incomingFromPeers(st, blocked, cmd); !slices.Equal(got, want) {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
	var selected h2tCommand
	if err := json.Unmarshal([]byte(`{"action":"incomingRoutes","routeOwnerID":"phone","routeSources":["chosen"]}`), &selected); err != nil {
		t.Fatal(err)
	}
	if !selected.receivesRoutes() {
		t.Fatal("External routes without LAN must enable split route reception")
	}
	check(h2tCommand{})
	check(selected, "8.8.4.4/32", "8.8.8.0/24")
	check(h2tCommand{AcceptLAN: true}, "10.3.0.0/16", "192.168.33.0/24")
	check(h2tCommand{RouteOwnerID: "phone", RouteSources: []string{"phone"}})
	check(h2tCommand{RouteOwnerID: "different-owner", RouteSources: []string{"chosen"}})
	check(h2tCommand{RouteOwnerID: "phone", RouteSources: []string{"missing"}, AcceptRoutes: true})
	check(h2tCommand{RouteSources: []string{"chosen"}})
	multi := selected
	multi.RouteSources = []string{"chosen", "other"}
	check(multi, "1.0.0.1/32", "8.8.4.4/32", "8.8.8.0/24")
	both := selected
	both.AcceptLAN = true
	check(both, "8.8.4.4/32", "8.8.8.0/24", "10.3.0.0/16", "192.168.33.0/24")
	source.Online = false
	check(multi, "1.0.0.1/32")
	check(selected)
	check(both, "192.168.33.0/24")
	source.Online = true
	source.Expired = true
	check(selected)
	source.Expired = false
	source.InNetworkMap = false
	check(selected)
	source.InNetworkMap = true
	set := source.PrimaryRoutes
	source.PrimaryRoutes = nil
	source.AllowedIPs = set
	check(selected)
	source.PrimaryRoutes = set
	st.Peer[key.NewNode().Public()] = makePeer("conflict", "8.8.8.42/32")
	check(selected, "8.8.4.4/32")
	st.Peer[key.NewNode().Public()] = makePeer("chosen", "8.8.4.4/32")
	check(selected)
}

func TestIncomingPrimaryRoutes(t *testing.T) {
	legacy := h2tCommand{AcceptRoutes: true}
	prefixes := []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("8.8.8.8/32"), netip.MustParsePrefix("192.168.1.0/24"), netip.MustParsePrefix("10.0.4.0/24")}
	primary := views.SliceOf(prefixes)
	online := &ipnstate.PeerStatus{ID: "router", Online: true, InNetworkMap: true, TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.8")}, PrimaryRoutes: &primary}
	st := &ipnstate.Status{BackendState: "Running", Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NewNode().Public(): online}}
	blocked := []netip.Prefix{netip.MustParsePrefix("192.168.1.40/32")}
	if got := incomingFromPeers(st, blocked, legacy); !slices.Equal(got, []string{"8.8.8.8/32", "10.0.4.0/24"}) {
		t.Fatalf("routes %v", got)
	}
	online.Online = false
	if len(incomingFromPeers(st, blocked, legacy)) != 0 {
		t.Fatal("offline routes kept")
	}
	online.Online = true
	online.Expired = true
	if len(incomingFromPeers(st, blocked, legacy)) != 0 {
		t.Fatal("expired routes kept")
	}
	online.Expired = false
	online.PrimaryRoutes = nil
	online.AllowedIPs = &primary
	if len(incomingFromPeers(st, blocked, legacy)) != 0 {
		t.Fatal("AllowedIPs treated as primary routes")
	}
	many := []netip.Prefix{}
	for i := range maxIncomingRoutes + 1 {
		many = append(many, netip.MustParsePrefix(fmt.Sprintf("10.%d.%d.0/24", i/256, i%256)))
	}
	primary = views.SliceOf(many)
	online.PrimaryRoutes = &primary
	if len(incomingFromPeers(st, nil, legacy)) != maxIncomingRoutes {
		t.Fatal("missing route cap")
	}
}
