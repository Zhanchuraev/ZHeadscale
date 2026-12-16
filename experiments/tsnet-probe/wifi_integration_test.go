//go:build wifiintegration

package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"tailscale.com/derp/derpserver"
	"tailscale.com/ipn"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/net/netns"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/net/tstun"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/nettype"
)

func TestHeadToTailWiFiTUNForwarding(t *testing.T) {
	t.Run("LAN", func(t *testing.T) { testGatewayForwarding(t, false) })
	t.Run("ExitOnly", func(t *testing.T) { testGatewayForwarding(t, true) })
}

func testGatewayForwarding(t *testing.T, exitOnly bool) {
	t.Setenv("TS_NO_LOGS_NO_SUPPORT", "1")
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	// All three documentation addresses exist only inside this test's
	// network namespace. Exit mode has no connected or selected LAN.
	target, secondTarget := "192.0.2.48", "192.0.2.81"
	selected, connected := target+",192.0.2.80/29", "192.0.2.0/24"
	if exitOnly {
		selected, connected = "", ""
		target = "198.51.100.13"
	}
	selection, err := parseConnectedWiFiGateway(selected, exitOnly, connected)
	if err != nil || len(selection.routes()) != 2 {
		t.Fatalf("expected two test routes: %v", err)
	}
	derp := derpserver.New(key.NewNode(), logger.Discard)
	relay := httptest.NewTLSServer(derpserver.Handler(derp))
	stunAddress, closeSTUN := stuntest.ServeWithPacketListener(t, nettype.Std{})
	t.Cleanup(closeSTUN)
	t.Cleanup(func() { relay.Close(); derp.Close() })
	control := &testcontrol.Server{
		AllOnline: true,
		DERPMap: &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{
			1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{
				{Name: "test", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
					STUNPort: stunAddress.Port, DERPPort: relay.Listener.Addr().(*net.TCPAddr).Port,
					InsecureForTests: true, STUNTestIP: "127.0.0.1"},
			}},
		}},
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	runtime := &h2tRuntime{ctx: ctx}
	httpIP, udpIP := netip.MustParseAddr(target), netip.MustParseAddr(secondTarget)
	var httpAllowed, udpAllowed, httpBlocked atomic.Uint64
	gateway := &tsnet.Server{
		Dir: t.TempDir(), ControlURL: control.HTTPTestServer.URL, Hostname: "wifi-gateway",
		Ephemeral: true, Store: new(mem.Store), Tun: tstun.NewFake(),
		SubnetForwardingAllowed: func(ip netip.Addr) bool {
			permit := runtime.gateway.Load().allows(ip)
			switch {
			case ip == httpIP && permit:
				httpAllowed.Add(1)
			case ip == udpIP && permit:
				udpAllowed.Add(1)
			case ip == httpIP:
				httpBlocked.Add(1)
			}
			return permit
		},
	}
	t.Cleanup(func() { gateway.Close() })
	status, err := gateway.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	local, err := gateway.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	if err := runtime.setWiFiGateway(ctx, local, selection); err != nil {
		t.Fatal(err)
	}
	prefs, err := local.GetPrefs(ctx)
	if err != nil || !slices.Equal(prefs.AdvertiseRoutes, selection.routes()) || prefs.AdvertisesExitNode() != exitOnly {
		t.Fatalf("gateway did not retain the requested routes (exit=%t): %v", exitOnly, err)
	}
	control.SetSubnetRoutes(status.Self.PublicKey, prefs.AdvertiseRoutes)

	peer := &tsnet.Server{
		Dir: t.TempDir(), ControlURL: control.HTTPTestServer.URL, Hostname: "wifi-client",
		Ephemeral: true, Store: new(mem.Store),
	}
	t.Cleanup(func() { peer.Close() })
	if _, err := peer.Up(ctx); err != nil {
		t.Fatal(err)
	}
	peerLocal, err := peer.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = peerLocal.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{RouteAll: true}, RouteAllSet: true}); err != nil {
		t.Fatal(err)
	}
	peerRuntime := &h2tRuntime{ctx: ctx}
	if exitOnly {
		if status.Self.ID == "" {
			t.Fatal("test control did not assign an exit node ID")
		}
		if err := peerRuntime.selectExitNode(ctx, peerLocal, status.Self.ID); err != nil {
			t.Fatalf("select remote exit: %v", err)
		}
		if err := peerRuntime.setWiFiGateway(ctx, peerLocal, selection); err == nil {
			t.Fatal("a remote exit user was also allowed to advertise as an exit")
		}
	}
	heartbeat, err := peerLocal.Ping(ctx, status.TailscaleIPs[0], tailcfg.PingTSMP)
	if err != nil || heartbeat == nil || heartbeat.Err != "" {
		t.Fatalf("local test tailnet did not connect: %v, %v", heartbeat, err)
	}

	listener, err := net.Listen("tcp4", target+":0")
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, "wifi-ok")
	})}
	go server.Serve(listener)
	t.Cleanup(func() { server.Close() })
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true, DialContext: peer.Dial}, Timeout: 5 * time.Second}
	url := "http://" + listener.Addr().String() + "/health"
	response, err := client.Get(url)
	if err != nil {
		t.Fatalf("TCP across custom TUN: %v", err)
	}
	body, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || string(body) != "wifi-ok" || httpAllowed.Load() == 0 {
		t.Fatalf("forwarded HTTP body = %q, err = %v, forwarded packets = %d", body, err, httpAllowed.Load())
	}

	packet, err := net.ListenPacket("udp4", secondTarget+":0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { packet.Close() })
	go func() {
		buffer := make([]byte, 128)
		n, from, err := packet.ReadFrom(buffer)
		if err == nil {
			packet.WriteTo(buffer[:n], from)
		}
	}()
	beforeUDP := udpAllowed.Load()
	udp, err := peer.Dial(ctx, "udp", packet.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	udp.SetDeadline(time.Now().Add(4 * time.Second))
	if _, err := udp.Write([]byte("wifi-udp")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, 32)
	n, err := udp.Read(got)
	if err != nil || string(got[:n]) != "wifi-udp" || udpAllowed.Load() <= beforeUDP {
		t.Fatalf("forwarded UDP reply = %q, err = %v, forwarded packets = %d", got[:n], err, udpAllowed.Load())
	}
	t.Logf("TCP to %s and UDP to %s passed through the gateway (exit=%t)", target, secondTarget, exitOnly)
	runtime.gateway.Store(nil)
	beforeBlock := httpBlocked.Load()
	client.Timeout = 1200 * time.Millisecond
	if response, err := client.Get(url); err == nil {
		response.Body.Close()
		t.Fatal("the advertised route forwarded traffic after suspension")
	}
	if httpBlocked.Load() <= beforeBlock {
		t.Fatal("no traffic reached the suspended gateway, so the rejection was not verified")
	}
	if exitOnly {
		if err := peerRuntime.selectExitNode(ctx, peerLocal, ""); err != nil {
			t.Fatalf("clear selected exit: %v", err)
		}
	}
	if err := runtime.setWiFiGateway(ctx, local, &wifiGateway{}); err != nil {
		t.Fatalf("withdraw advertisements: %v", err)
	}
	if prefs, err := local.GetPrefs(ctx); err != nil || len(prefs.AdvertiseRoutes) != 0 {
		t.Fatalf("gateway still advertises routes after disabling: %v", err)
	}
}
