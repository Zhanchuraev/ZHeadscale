package main

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"strings"
	"testing"
)

func TestPublicRouteResolution(t *testing.T) {
	lookup := func(_ context.Context, name string) ([]netip.Addr, error) {
		if name != "news.example.org." {
			return nil, errors.New("not an exact domain")
		}
		return []netip.Addr{netip.MustParseAddr("9.9.9.9"), netip.MustParseAddr("1.1.1.1")}, nil
	}
	g, err := parseConnectedWiFiGateway("192.168.9.42", false, "192.168.9.0/24")
	if err != nil {
		t.Fatal(err)
	}
	g.public, err = resolvePublicRoutes(t.Context(), "News.EXAMPLE.org, 1.1.1.1, 8.8.8.0/24", g.locals, 63, lookup)
	if err != nil || !slices.Equal(routeNames(g.routes()), []string{"192.168.9.42/32", "1.1.1.1/32", "8.8.8.0/24", "9.9.9.9/32"}) {
		t.Fatalf("routes %+v %v", g, err)
	}
	for _, ip := range []string{"192.168.9.42", "1.1.1.1", "8.8.8.5", "9.9.9.9"} {
		if !g.allows(netip.MustParseAddr(ip)) {
			t.Fatalf("did not allow %s", ip)
		}
	}
	for _, ip := range []string{"192.168.9.43", "100.64.0.4", "8.8.9.5", "9.9.9.8", "::1", "2606:4700:4700::1111"} {
		if g.allows(netip.MustParseAddr(ip)) {
			t.Fatalf("unexpected forwarding %s", ip)
		}
	}
}

func TestPublicRoutesRejectLocalAndMalformed(t *testing.T) {
	blocked := []netip.Prefix{netip.MustParsePrefix("9.9.9.0/25")}
	for _, input := range []string{"0.0.0.0/0", "8.8.8.0/23", "8.8.8.1/24", "::1", "::ffff:9.9.9.9", "9.9.9.0/24", "9.9.9.7", "127.0.0.1",
		"192.168.4.1", "100.100.100.100", "172.16.0.1", "10.0.0.1", "192.0.2.3", "192.0.0.43", "169.254.1.1", "198.18.255.3", "198.51.100.2",
		"203.0.113.0/24", "224.0.0.1", "240.0.0.1", "255.255.255.255", "*.example.org", "https://example.org", "host.ts.net", "test.home",
		"a..b", "x.local", "localhost", "site.org:80", "foo.lan", "8.8.8.8,", strings.Repeat("x.org,", maxPublicEntries) + "a.org"} {
		got, err := resolvePublicRoutes(t.Context(), input, blocked, 64, func(_ context.Context, name string) ([]netip.Addr, error) {
			t.Errorf("queried malformed name %q", name)
			return nil, nil
		})
		if got != nil || err == nil {
			t.Errorf("accepted %q: %+v", input, got)
		}
	}
}

func TestPublicRoutesRejectPartialDNS(t *testing.T) {
	for _, tc := range []struct {
		name      string
		answers   []string
		available int
	}{
		{"no answer", nil, 63}, {"local and public", []string{"8.8.8.8", "192.168.1.1"}, 63},
		{"LAN using public addresses", []string{"8.8.8.8", "9.9.9.9"}, 63},
		{"too many routes", []string{"8.8.8.8", "8.8.4.4"}, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := resolvePublicRoutes(t.Context(), "1.1.1.1,example.org", []netip.Prefix{netip.MustParsePrefix("9.9.9.0/24")}, tc.available,
				func(context.Context, string) ([]netip.Addr, error) {
					var out []netip.Addr
					for _, s := range tc.answers {
						out = append(out, netip.MustParseAddr(s))
					}
					return out, nil
				})
			if err == nil || got != nil {
				t.Fatalf("partial selection published: %+v", got)
			}
		})
	}
}

func TestIncomingRouteScope(t *testing.T) {
	blocked := []netip.Prefix{netip.MustParsePrefix("192.168.3.0/24"), netip.MustParsePrefix("8.8.8.8/32")}
	for _, prefix := range []string{"0.0.0.0/0", "10.0.0.0/7", "192.168.0.0/16", "192.168.3.8/32", "100.64.0.2/32", "8.8.8.0/24", "::/0", "8.8.0.0/16", "224.0.0.0/4", "127.0.0.1/32"} {
		if incomingAllowed(netip.MustParsePrefix(prefix), blocked) {
			t.Fatalf("accepted %s", prefix)
		}
	}
	for _, prefix := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.4.0/24", "9.9.9.9/32", "1.1.1.0/24"} {
		if !incomingAllowed(netip.MustParsePrefix(prefix), blocked) {
			t.Fatalf("rejected %s", prefix)
		}
	}
}

func TestPublicationMatchesPanelBudget(t *testing.T) {
	var values []string
	for i := range 64 {
		values = append(values, netip.AddrFrom4([4]byte{8, 8, 8, byte(i)}).String())
	}
	text := strings.Join(values, ",")
	got, err := resolvePublicRoutes(t.Context(), text, nil, 64, nil)
	if err != nil || len(got) != 64 {
		t.Fatalf("full list: %d %v", len(got), err)
	}
	if got, err := resolvePublicRoutes(t.Context(), text, nil, 62, nil); err == nil || len(got) > 0 {
		t.Fatal("LAN slots were not reserved")
	}
	if got, err := resolvePublicRoutes(t.Context(), text+",9.9.9.9", nil, 65, nil); err == nil || len(got) > 0 {
		t.Fatal("accepted more than 64 inputs")
	}
}
