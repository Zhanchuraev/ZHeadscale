package main

import (
	"net/netip"
	"slices"
	"strings"
	"testing"
)

func TestWiFiGatewayMultipleRoutes(t *testing.T) {
	gateway, err := parseConnectedWiFiGateway("192.168.50.7, 192.168.50.75/26,192.168.50.7/32", false, "192.168.50.0/24")
	if err != nil {
		t.Fatal(err)
	}
	want := []netip.Prefix{netip.MustParsePrefix("192.168.50.7/32"), netip.MustParsePrefix("192.168.50.64/26")}
	if got := gateway.routes(); !slices.Equal(got, want) {
		t.Fatalf("routes = %v, want %v", got, want)
	}
	for _, ip := range []string{"192.168.50.7", "192.168.50.64", "192.168.50.127"} {
		if !gateway.allows(netip.MustParseAddr(ip)) {
			t.Errorf("did not forward selected address %s", ip)
		}
	}
	for _, ip := range []string{"192.168.50.6", "192.168.50.63", "192.168.50.128", "1.1.1.1"} {
		if gateway.allows(netip.MustParseAddr(ip)) {
			t.Errorf("forwarded unselected address %s", ip)
		}
	}
}

func TestWiFiGatewayRejectsEntireInvalidSelection(t *testing.T) {
	for _, input := range []string{
		"192.168.50.7,192.168.51.1", "192.168.50.0/23", "192.168.50.7,192.168.50.0/25",
		"192.168.50.7,100.64.0.1", "192.168.50.7,", ",", "192.168.50.7,::1/128", "0.0.0.0/0",
		"192.168.50.1/33", "192.168.50.1/01", strings.Repeat("192.168.50.7,", maxWiFiRoutes) + "192.168.50.8",
	} {
		if got, err := parseConnectedWiFiGateway(input, false, "192.168.50.0/24"); err == nil || got != nil {
			t.Errorf("unexpected acceptance of %q", input)
		}
	}
	for _, local := range []string{"", "0.0.0.0/0", "::1/128", "192.168.51.0/24"} {
		if _, err := parseConnectedWiFiGateway("192.168.50.7", false, local); err == nil {
			t.Errorf("unexpected acceptance of current network %q", local)
		}
	}
	disabled, err := parseConnectedWiFiGateway("", false, "")
	if err != nil || len(disabled.routes()) != 0 || disabled.allows(netip.MustParseAddr("192.168.50.7")) {
		t.Fatal("disabling sharing did not clear forwarding")
	}
}

func TestExitWithoutLANSharing(t *testing.T) {
	want := []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")}
	for _, local := range []string{"", "192.0.2.0/24", "2001:db8::/64", "192.0.2.0/24, 198.51.100.5/24,2001:db8::/64"} {
		gateway, err := parseConnectedWiFiGateway("", true, local)
		if err != nil || !slices.Equal(gateway.routes(), want) {
			t.Fatalf("exit-only gateway for %q: %v, %v", local, gateway, err)
		}
		for _, ip := range []string{"1.1.1.1", "2606:4700:4700::1111"} {
			if !gateway.allows(netip.MustParseAddr(ip)) {
				t.Errorf("exit with %q refused %s", local, ip)
			}
		}
		for _, ip := range []string{
			"10.0.0.4", "172.16.0.1", "192.168.1.1", "100.64.0.1", "::ffff:100.64.0.1",
			"fd7a:115c:a1e0::1", "fe80::1", "169.254.1.1", "127.0.0.1", "::1", "224.0.0.1", "ff02::1",
		} {
			if gateway.allows(netip.MustParseAddr(ip)) {
				t.Errorf("exit with %q exposed %s", local, ip)
			}
		}
		for _, connected := range gateway.locals {
			if gateway.allows(connected.Addr().Next()) {
				t.Errorf("exit exposed an address in %v", connected)
			}
		}
	}
}

func TestExitAndSelectedEthernetNetwork(t *testing.T) {
	const connected = "192.0.2.0/24,198.51.100.0/24,2001:db8:1::/64"
	gateway, err := parseConnectedWiFiGateway("192.0.2.5,192.0.2.32/29", true, connected)
	if err != nil {
		t.Fatal(err)
	}
	if len(gateway.routes()) != 4 || !gateway.allows(netip.MustParseAddr("192.0.2.5")) ||
		!gateway.allows(netip.MustParseAddr("192.0.2.34")) || !gateway.allows(netip.MustParseAddr("1.1.1.1")) {
		t.Fatal("combined exit and selective LAN sharing lost an allowed destination")
	}
	for _, ip := range []string{"192.0.2.7", "198.51.100.2", "::ffff:198.51.100.2", "2001:db8:1::a"} {
		if gateway.allows(netip.MustParseAddr(ip)) {
			t.Errorf("exit exposed %s outside the selection", ip)
		}
	}
	if _, err := parseConnectedWiFiGateway("198.51.100.2", true, connected); err == nil {
		t.Fatal("accepted a route on a non-selected physical interface")
	}
	for _, local := range []string{"192.0.2.0/24,", "192.0.2.0/24,bad", "0.0.0.0/0", "::/0", "::ffff:192.0.2.0/120"} {
		if _, err := parseConnectedWiFiGateway("", true, local); err == nil {
			t.Errorf("ignored invalid local boundary %q", local)
		}
		if g, err := parseConnectedWiFiGateway("", false, local); err != nil || len(g.routes()) != 0 {
			t.Errorf("invalid local boundary %q prevented withdrawal", local)
		}
	}
}

func TestWiFiGatewayExitOnPubliclyAddressedLAN(t *testing.T) {
	gateway, err := parseConnectedWiFiGateway("192.0.2.7,192.0.2.128/28", true, "192.0.2.0/24")
	if err != nil {
		t.Fatal(err)
	}
	if len(gateway.routes()) != 4 || !gateway.allows(netip.MustParseAddr("1.1.1.1")) ||
		!gateway.allows(netip.MustParseAddr("192.0.2.7")) || gateway.allows(netip.MustParseAddr("192.0.2.8")) {
		t.Fatal("exit mode changed local Wi-Fi scope")
	}
}

func TestWiFiGatewayScope(t *testing.T) {
	gateway, err := parseWiFiGateway("192.168.50.20/24", false)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := gateway.routes(), []netip.Prefix{netip.MustParsePrefix("192.168.50.0/24")}; !slices.Equal(got, want) {
		t.Fatalf("routes = %v, want %v", got, want)
	}
	for _, sample := range []struct {
		ip      string
		allowed bool
	}{
		{"192.168.50.10", true},
		{"192.168.51.10", false},
		{"100.64.0.10", false},
		{"1.1.1.1", false},
	} {
		if got := gateway.allows(netip.MustParseAddr(sample.ip)); got != sample.allowed {
			t.Errorf("forward %s = %v, want %v", sample.ip, got, sample.allowed)
		}
	}
	if _, err := parseWiFiGateway("100.64.0.0/24", false); err == nil {
		t.Fatal("accepted a subnet that overlaps the tailnet")
	}
}

func TestWiFiGatewayExitAndSuspended(t *testing.T) {
	gateway, err := parseWiFiGateway("192.168.50.20/32", true)
	if err != nil {
		t.Fatal(err)
	}
	if len(gateway.routes()) != 3 || !gateway.allows(netip.MustParseAddr("1.1.1.1")) {
		t.Fatal("exit node did not enable internet traffic")
	}
	if gateway.allows(netip.MustParseAddr("192.168.50.21")) {
		t.Fatal("exit node exposed a LAN address outside the selected host route")
	}
	var suspended *wifiGateway
	if suspended.allows(netip.MustParseAddr("192.168.50.20")) {
		t.Fatal("forwarding continued after suspension")
	}
}
