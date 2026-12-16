package main

import (
	"strings"

	"tailscale.com/ipn/ipnstate"
)

// LocalAPI also merges transport and engine statistics into Status.Peer.
// Only the network map identifies current peers. Offline peers are valid.
func currentDevicePeer(p *ipnstate.PeerStatus) bool {
	if p == nil || !p.InNetworkMap || p.ID == "" {
		return false
	}
	for _, a := range p.TailscaleIPs {
		if a.IsValid() && !a.IsUnspecified() {
			return true
		}
	}
	return false
}

func devicePeerName(p *ipnstate.PeerStatus) string {
	host := strings.TrimSpace(p.HostName)
	label, _, _ := strings.Cut(strings.TrimSpace(p.DNSName), ".")
	// Headscale assigns unique DNS names even when several Apple devices
	// all report the same generic local hostname.
	switch strings.ToLower(host) {
	case "", "localhost", "localhost.localdomain", "iphone", "ipad", "apple-tv", "apple tv":
		if label != "" {
			return label
		}
	}
	return host
}

func currentDevicePeers(st *ipnstate.Status) []*ipnstate.PeerStatus {
	seen := make(map[string]bool, len(st.Peer))
	if st.Self != nil {
		seen[string(st.Self.ID)] = true
	}
	peers := make([]*ipnstate.PeerStatus, 0, len(st.Peer))
	for _, p := range st.Peer {
		if !currentDevicePeer(p) || seen[string(p.ID)] {
			continue
		}
		seen[string(p.ID)] = true
		peers = append(peers, p)
	}
	return peers
}
