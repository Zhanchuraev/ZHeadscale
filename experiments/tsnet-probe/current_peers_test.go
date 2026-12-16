package main

import (
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

func TestCurrentPeersKeepOfflineButDropRemovedAndDuplicates(t *testing.T) {
	offline := ipnstate.PeerStatus{ID: "kept", InNetworkMap: true, HostName: "localhost", DNSName: "my-tablet.example.", TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.94.0.8")}}
	removed := offline
	removed.ID, removed.InNetworkMap, removed.InEngine, removed.Online = "stale", false, true, true
	self := offline
	self.ID = "self"
	st := &ipnstate.Status{Self: &self, Peer: map[key.NodePublic]*ipnstate.PeerStatus{
		key.NewNode().Public(): &offline, key.NewNode().Public(): &removed, key.NewNode().Public(): &offline, key.NewNode().Public(): &self, key.NewNode().Public(): nil,
		key.NewNode().Public(): {ID: "invalid", InNetworkMap: true}, key.NewNode().Public(): {InNetworkMap: true, TailscaleIPs: offline.TailscaleIPs},
	}}
	peers := currentDevicePeers(st)
	if len(peers) != 1 || peers[0] != &offline || devicePeerName(peers[0]) != "my-tablet" {
		t.Fatalf("unexpected current peers: %v", peers)
	}
	offline.HostName = "Office PC"
	if devicePeerName(&offline) != offline.HostName {
		t.Fatal("custom device name was lost")
	}
	offline.InNetworkMap = false
	if len(currentDevicePeers(st)) != 0 {
		t.Fatal("a withdrawn peer survived the next snapshot")
	}
}

func TestHealthProbesUseDistinctCurrentOnlinePeers(t *testing.T) {
	addr := netip.MustParseAddr("100.94.0.8")
	active := &ipnstate.PeerStatus{ID: "current", InNetworkMap: true, Online: true, TailscaleIPs: []netip.Addr{{}, netip.IPv4Unspecified(), addr}}
	st := &ipnstate.Status{Peer: map[key.NodePublic]*ipnstate.PeerStatus{
		key.NewNode().Public(): {ID: "removed", InEngine: true, Online: true, TailscaleIPs: []netip.Addr{addr}},
		key.NewNode().Public(): {ID: "offline", InNetworkMap: true, TailscaleIPs: []netip.Addr{addr}},
		key.NewNode().Public(): active,
		key.NewNode().Public(): active,
	}}
	got := onlineHealthPeers(st)
	if len(got) != 1 || got[0].id != "current" || got[0].address != addr {
		t.Fatalf("unexpected probe set: %+v", got)
	}
	active.InNetworkMap = false
	if len(onlineHealthPeers(st)) != 0 {
		t.Fatal("continued probing a removed or offline peer")
	}
}
