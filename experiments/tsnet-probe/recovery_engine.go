package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

// These calls target our in-process LocalAPI, never an external daemon. The
// engine is pinned: rebind resets UDP/DERP and restun rediscovers endpoints.
type recoveryClient interface {
	DebugAction(context.Context, string) error
	EditPrefs(context.Context, *ipn.MaskedPrefs) (*ipn.Prefs, error)
}

func repairEngine(ctx, lifetime context.Context, lc recoveryClient, reconnect bool) error {
	if err := lifetime.Err(); err != nil {
		return err
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if reconnect {
		// Register this before pausing. The engine can accept WantRunning=false
		// even if the acknowledgement is lost when the request times out.
		restored := false
		defer func() {
			if !restored && lifetime.Err() == nil {
				restore, cancel := context.WithTimeout(lifetime, 3*time.Second)
				defer cancel()
				_, _ = lc.EditPrefs(restore, &ipn.MaskedPrefs{Prefs: ipn.Prefs{WantRunning: true}, WantRunningSet: true})
			}
		}()
		if _, err := lc.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{WantRunning: false}, WantRunningSet: true}); err != nil {
			return err
		}
		if err := lifetime.Err(); err != nil {
			return err
		}
		if _, err := lc.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{WantRunning: true}, WantRunningSet: true}); err != nil {
			return err
		}
		restored = true
	}
	for _, action := range []string{"rebind", "restun"} {
		if err := lc.DebugAction(ctx, action); err != nil {
			return err
		}
	}
	return nil
}

type h2tHealth struct {
	Internet   bool     `json:"internet"`
	Named      string   `json:"named"`
	PeerOK     []string `json:"peerOK,omitempty"`
	PeerFailed []string `json:"peerFailed,omitempty"`
	Exit       string   `json:"exit"`
	Confirmed  bool     `json:"confirmed"`
	Control    string   `json:"control"`
	Complete   bool     `json:"complete"`
}

func probeHTTP(ctx context.Context, client *http.Client, url string) bool {
	return traceResult(ctx, client, url) == "ok"
}

func traceResult(ctx context.Context, client *http.Client, url string) string {
	req, err := http.NewRequestWithContext(ctx, "GET", url, nil)
	if err != nil {
		return "failed"
	}
	req.Header.Set("Cache-Control", "no-cache")
	response, err := client.Do(req)
	if err != nil {
		var dns *net.DNSError
		if errors.As(err, &dns) {
			return "dnsFailed"
		}
		return "failed"
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, 4096))
	if err != nil || response.StatusCode != 200 {
		return "failed"
	}
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, "ip=") {
			_, err := netip.ParseAddr(strings.TrimSpace(strings.TrimPrefix(line, "ip=")))
			if err == nil {
				return "ok"
			}
			return "failed"
		}
	}
	return "failed"
}

// Numeric HTTPS requests use the engine route. On a confirmation round an
// independent provider prevents one trace-service outage from vetoing repair.
func alternateInternet(ctx context.Context, client *http.Client) bool {
	req, err := http.NewRequestWithContext(ctx, "GET", "https://8.8.8.8/resolve?name=example.com&type=A", nil)
	if err != nil {
		return false
	}
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	var answer struct {
		Status *int
		Answer []struct{ Type int }
	}
	if resp.StatusCode != 200 || json.NewDecoder(io.LimitReader(resp.Body, 8192)).Decode(&answer) != nil || answer.Status == nil || *answer.Status != 0 {
		return false
	}
	for _, a := range answer.Answer {
		if a.Type == 1 {
			return true
		}
	}
	return false
}

// Check only the existing control server. Its provider-origin connection is
// separate evidence from the exit-routed probes. No user payload or credential
// is sent. Failure is inconclusive when the control server itself is down.
func controlReachable(ctx context.Context, address string) bool {
	if !strings.HasPrefix(address, "https://") {
		return false
	}
	req, err := http.NewRequestWithContext(ctx, "GET", strings.TrimRight(address, "/")+"/health", nil)
	if err != nil {
		return false
	}
	tr := &http.Transport{DisableKeepAlives: true}
	client := &http.Client{Transport: tr, CheckRedirect: rejectHealthRedirect}
	defer client.CloseIdleConnections()
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

func rejectHealthRedirect(*http.Request, []*http.Request) error {
	return errors.New("unexpected redirect")
}

func engineHealth(ctx context.Context, r *h2tRuntime, lc *local.Client, mode, exitID string) h2tHealth {
	confirm := strings.HasSuffix(mode, "-confirm")
	light := strings.HasSuffix(mode, "-light")
	limit := 5 * time.Second
	if strings.HasPrefix(mode, "cellular") {
		limit = 9 * time.Second
	}
	if confirm {
		limit += 3 * time.Second
	}
	probe, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	out := h2tHealth{Named: "unchecked", Control: "unchecked", Exit: "unavailable", Confirmed: confirm}
	client := r.server.HTTPClient()
	defer client.CloseIdleConnections()
	client.CheckRedirect = rejectHealthRedirect
	var wg sync.WaitGroup
	var primary, alternate bool
	wg.Go(func() { primary = probeHTTP(probe, client, "https://1.1.1.1/cdn-cgi/trace") })
	if confirm {
		wg.Go(func() { alternate = alternateInternet(probe, client) })
		if exitID != "" {
			wg.Go(func() {
				out.Control = "failed"
				if controlReachable(probe, r.server.ControlURL) {
					out.Control = "ok"
				}
			})
		}
	}
	if !light {
		wg.Go(func() { out.Named = traceResult(probe, client, "https://www.cloudflare.com/cdn-cgi/trace") })
		wg.Go(func() {
			status, err := lc.Status(probe)
			if err != nil {
				return
			}
			selected := ""
			if status.ExitNodeStatus != nil {
				selected = string(status.ExitNodeStatus.ID)
			}
			if selected != exitID {
				return
			}
			peers := healthTargets(onlineHealthPeers(status), exitID, confirm)
			ok := make([]bool, len(peers))
			var probes sync.WaitGroup
			for i, p := range peers {
				probes.Go(func() {
					result, err := lc.Ping(probe, p.address, tailcfg.PingTSMP)
					ok[i] = err == nil && result != nil && result.Err == ""
				})
			}
			probes.Wait()
			for i, p := range peers {
				if ok[i] {
					out.PeerOK = append(out.PeerOK, p.id)
				} else {
					out.PeerFailed = append(out.PeerFailed, p.id)
				}
				if p.id == exitID {
					if ok[i] {
						out.Exit = "ok"
					} else {
						out.Exit = "failed"
					}
				}
			}
			out.Complete = true
		})
	}
	wg.Wait()
	out.Internet = primary || alternate
	return out
}

type healthPeer struct {
	id      string
	address netip.Addr
}

// Only probe distinct devices still in the network map. Transport counters
// can outlive a removed peer or appear twice during key rotation.
func onlineHealthPeers(status *ipnstate.Status) []healthPeer {
	var peers []healthPeer
	for _, p := range currentDevicePeers(status) {
		if !p.Online {
			continue
		}
		for _, addr := range p.TailscaleIPs {
			if addr.IsValid() && !addr.IsUnspecified() {
				peers = append(peers, healthPeer{string(p.ID), addr})
				break
			}
		}
	}
	return peers
}

func healthTargets(peers []healthPeer, exitID string, confirm bool) []healthPeer {
	sort.Slice(peers, func(i, j int) bool {
		if peers[i].id == exitID {
			return peers[j].id != exitID
		}
		if peers[j].id == exitID {
			return false
		}
		return peers[i].id < peers[j].id
	})
	limit := 1
	if confirm {
		limit = 2
	}
	if len(peers) > limit {
		return peers[:limit]
	}
	return peers
}
