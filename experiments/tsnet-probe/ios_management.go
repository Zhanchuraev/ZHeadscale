package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"regexp"
	"sort"
	"strings"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
)

type h2tDevice struct {
	ID             string   `json:"id"`
	Name           string   `json:"name"`
	DNSName        string   `json:"dnsName"`
	IPs            []string `json:"ips"`
	OS             string   `json:"os"`
	Online         bool     `json:"online"`
	RxBytes        int64    `json:"rxBytes"`
	TxBytes        int64    `json:"txBytes"`
	Relay          string   `json:"relay"`
	DirectAddress  string   `json:"directAddress"`
	ExitNodeOption bool     `json:"exitNodeOption"`
	ExitNode       bool     `json:"exitNode"`
	Self           bool     `json:"self"`
}
type h2tSnapshot struct {
	OK         bool        `json:"ok"`
	Error      string      `json:"error,omitempty"`
	Devices    []h2tDevice `json:"devices"`
	ExitNodeID string      `json:"exitNodeID"`
	Hostname   string      `json:"hostname"`
	RxBytes    int64       `json:"rxBytes"`
	TxBytes    int64       `json:"txBytes"`
	DNSDomains []string    `json:"dnsDomains"`
	DNSServers []string    `json:"dnsServers"`
	MagicDNS   bool        `json:"magicDNS"`
}

func activeRuntime() *h2tRuntime {
	h2tMu.Lock()
	defer h2tMu.Unlock()
	return h2t
}

func (r *h2tRuntime) managementSnapshot(ctx context.Context) h2tSnapshot {
	out := h2tSnapshot{Devices: []h2tDevice{}}
	if r == nil || r.ctx.Err() != nil {
		out.Error = "VPN отключён"
		return out
	}
	lc, err := r.server.LocalClient()
	if err != nil {
		out.Error = err.Error()
		return out
	}
	st, err := lc.Status(ctx)
	if err != nil {
		out.Error = err.Error()
		return out
	}
	appendPeer := func(id string, name string, dns string, ips []string, os string, online, exitOption, exitSelected, self bool) {
		out.Devices = append(out.Devices, h2tDevice{ID: id, Name: name, DNSName: strings.TrimSuffix(dns, "."), IPs: ips, OS: os, Online: online, ExitNodeOption: exitOption, ExitNode: exitSelected, Self: self})
	}
	if st.Self != nil {
		ips := []string{}
		for _, v := range st.Self.TailscaleIPs {
			ips = append(ips, v.String())
		}
		appendPeer(string(st.Self.ID), st.Self.HostName, st.Self.DNSName, ips, st.Self.OS, true, false, false, true)
		out.Hostname = st.Self.HostName
	}
	for _, peer := range currentDevicePeers(st) {
		ips := []string{}
		for _, v := range peer.TailscaleIPs {
			ips = append(ips, v.String())
		}
		appendPeer(string(peer.ID), devicePeerName(peer), peer.DNSName, ips, peer.OS, peer.Online, peer.ExitNodeOption, peer.ExitNode, false)
		last := &out.Devices[len(out.Devices)-1]
		last.RxBytes, last.TxBytes = peer.RxBytes, peer.TxBytes
		last.Relay, last.DirectAddress = peer.Relay, peer.CurAddr
		out.RxBytes += peer.RxBytes
		out.TxBytes += peer.TxBytes
		if peer.ExitNode {
			out.ExitNodeID = string(peer.ID)
		}
	}
	if dns, dnsErr := lc.DNSConfig(ctx); dnsErr == nil && dns != nil {
		out.DNSDomains = append([]string(nil), dns.Domains...)
		for domain := range dns.Routes {
			if suffix := strings.TrimSuffix(domain, "."); suffix != "" {
				out.DNSDomains = append(out.DNSDomains, suffix)
			}
		}
		out.MagicDNS = dns.Proxied
		// Do not put the virtual MagicDNS address into global resolvers.
		// Its custom-TUN packet path is not yet verified on iOS.
		for _, ip := range dns.Nameservers {
			if ip.Is4() {
				out.DNSServers = append(out.DNSServers, ip.String())
			}
		}
		for _, resolver := range dns.Resolvers {
			if resolver == nil {
				continue
			}
			if ip, err := netip.ParseAddr(resolver.Addr); err == nil && ip.Is4() {
				out.DNSServers = append(out.DNSServers, ip.String())
			}
		}
	}
	sort.Slice(out.Devices, func(i, j int) bool {
		if out.Devices[i].Self != out.Devices[j].Self {
			return out.Devices[i].Self
		}
		return strings.ToLower(out.Devices[i].Name) < strings.ToLower(out.Devices[j].Name)
	})
	out.OK = true
	return out
}

type h2tCommand struct {
	SiteBackups map[string]string   `json:"siteBackups"`
	SiteKeys    map[string][]string `json:"siteKeys"`
	SiteLists   map[string][]string `json:"siteLists"`
	SiteReaders []string            `json:"siteReaders"`
	taildropFields
	Action           string   `json:"action"`
	Value            string   `json:"value"`
	ExitID           string   `json:"exitID,omitempty"`
	GatewayExit      bool     `json:"gatewayExit,omitempty"`
	GatewayLAN       string   `json:"gatewayLAN,omitempty"`
	GatewayPublic    string   `json:"gatewayPublic,omitempty"`
	GatewayInterface string   `json:"gatewayInterface,omitempty"`
	AcceptRoutes     bool     `json:"acceptRoutes,omitempty"`
	AcceptLAN        bool     `json:"acceptLAN,omitempty"`
	RouteSources     []string `json:"routeSources,omitempty"`
	RouteOwnerID     string   `json:"routeOwnerID,omitempty"`
}
type h2tReply struct {
	SiteDomains        []string       `json:"siteDomains,omitempty"`
	SiteUnavailable    int            `json:"siteUnavailable,omitempty"`
	SiteFallback       int            `json:"siteFallback,omitempty"`
	SiteConflicts      int            `json:"siteConflicts,omitempty"`
	SiteMissing        int            `json:"siteMissing,omitempty"`
	SiteLimited        bool           `json:"siteLimited,omitempty"`
	SiteCatalog        any            `json:"siteCatalog,omitempty"`
	OK                 bool           `json:"ok"`
	Error              string         `json:"error,omitempty"`
	Snapshot           h2tSnapshot    `json:"snapshot"`
	FullTunnel         bool           `json:"fullTunnel"`
	Ping               *h2tPingResult `json:"ping,omitempty"`
	Health             *h2tHealth     `json:"health,omitempty"`
	IncomingRoutes     []string       `json:"incomingRoutes"`
	PublicRoutes       string         `json:"publicRoutes"`
	PublicUnavailable  bool           `json:"publicUnavailable,omitempty"`
	PublicMissingCount int            `json:"publicMissingCount,omitempty"`
	PublicMissing      []string       `json:"publicMissing,omitempty"`
}

type h2tPingResult struct {
	IP        string  `json:"ip"`
	LatencyMS float64 `json:"latencyMS"`
	Path      string  `json:"path"`
	DERP      string  `json:"derp,omitempty"`
}

var hostnamePattern = regexp.MustCompile(`^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)

//export H2TManageJSON
func H2TManageJSON(raw *C.char) *C.char {
	reply := h2tReply{IncomingRoutes: []string{}}
	fail := func(err error) *C.char {
		reply.Error = err.Error()
		data, _ := json.Marshal(reply)
		return C.CString(string(data))
	}
	if raw == nil {
		return fail(errors.New("Не указана команда"))
	}
	var cmd h2tCommand
	if err := json.Unmarshal([]byte(C.GoString(raw)), &cmd); err != nil {
		return fail(err)
	}
	// Pin the command and all its follow-up snapshots to one lifetime. A
	// delayed ping/rename must not query a newly connected profile.
	r := activeRuntime()
	if r == nil || r.ctx.Err() != nil {
		return fail(errors.New("VPN отключён"))
	}
	if strings.HasPrefix(cmd.Action, "taildrop-") {
		lc, err := r.server.LocalClient()
		if err != nil {
			return fail(errors.New("Служба Tailscale недоступна"))
		}
		response := r.taildrop.dispatch(r.ctx, lc, cmd.Action, cmd.taildropFields)
		data, _ := json.Marshal(response)
		return C.CString(string(data))
	}
	timeout := 8 * time.Second
	if cmd.Action == "wifiGateway" && cmd.GatewayPublic != "" {
		timeout = 22 * time.Second
	}
	if cmd.Action == "health" {
		timeout = 16 * time.Second
	}
	if cmd.Action == "ping" {
		timeout = 15 * time.Second
	}
	ctx, cancel := context.WithTimeout(r.ctx, timeout)
	defer cancel()
	if cmd.Action == "status" {
		reply.Snapshot = r.managementSnapshot(ctx)
		reply.OK = reply.Snapshot.OK
		if !reply.OK {
			reply.Error = reply.Snapshot.Error
		}
	} else {
		lc, err := r.server.LocalClient()
		if err != nil {
			return fail(err)
		}
		switch cmd.Action {
		case "siteCatalog":
			lists, err := r.siteCatalog(ctx, lc, cmd.Value)
			if err != nil {
				return fail(errors.New("Нет доступа к спискам. Проверьте разрешение на источнике и обновите его версию."))
			}
			reply.SiteCatalog = lists
			reply.OK = true
			data, _ := json.Marshal(reply)
			return C.CString(string(data))
		case "wifiGateway", "incomingRoutes":
			reply = r.gatewayCommand(ctx, lc, cmd, physicalLookup(cmd.GatewayInterface))
			data, _ := json.Marshal(reply)
			return C.CString(string(data))
		case "health", "rebind", "reconnect":
			r.recoveryMu.Lock()
			defer r.recoveryMu.Unlock()
			if ctx.Err() != nil || activeRuntime() != r {
				return fail(errors.New("Туннель отключён"))
			}
			if cmd.Action == "health" {
				health := engineHealth(ctx, r, lc, cmd.Value, cmd.ExitID)
				reply.Health = &health
			} else {
				err = repairEngine(ctx, r.ctx, lc, cmd.Action == "reconnect")
			}
		case "ping":
			ip, parseErr := netip.ParseAddr(cmd.Value)
			if parseErr != nil {
				return fail(errors.New("Некорректный IP-адрес устройства"))
			}
			peerAllowed := false
			for _, peer := range r.managementSnapshot(ctx).Devices {
				if peer.Self {
					continue
				}
				for _, address := range peer.IPs {
					if address == ip.String() {
						peerAllowed = true
					}
				}
			}
			if !peerAllowed {
				return fail(errors.New("Устройство не найдено в сети Headscale"))
			}
			// Try discovery first; it reveals direct-versus-DERP routing. A
			// peer can be reachable over WireGuard even if disco probes get
			// no answer, so retry with TSMP using an independent deadline.
			var pingFailure string
			for _, attempt := range []struct {
				name string
				kind tailcfg.PingType
				wait time.Duration
			}{
				{"disco", tailcfg.PingDisco, 6 * time.Second},
				{"TSMP", tailcfg.PingTSMP, 7 * time.Second},
			} {
				probeCtx, done := context.WithTimeout(ctx, attempt.wait)
				result, pingErr := lc.Ping(probeCtx, ip, attempt.kind)
				done()
				if pingErr == nil && result != nil && result.Err == "" {
					path := attempt.name
					if result.Endpoint != "" {
						path = "напрямую"
					} else if result.DERPRegionCode != "" {
						path = "DERP"
					}
					reply.Ping = &h2tPingResult{IP: ip.String(), LatencyMS: result.LatencySeconds * 1000, Path: path, DERP: result.DERPRegionCode}
					break
				}
				if pingErr != nil {
					if errors.Is(pingErr, context.DeadlineExceeded) {
						pingFailure = attempt.name + " timed out"
					} else {
						pingFailure = attempt.name + ": " + pingErr.Error()
					}
				} else if result != nil {
					pingFailure = attempt.name + ": " + result.Err
				}
			}
			if reply.Ping == nil {
				return fail(errors.New("Устройство не ответило на пинг (" + pingFailure + "). Доступ к его сервисам можно проверить отдельно."))
			}
		case "rename":
			name := strings.TrimSpace(cmd.Value)
			if !hostnamePattern.MatchString(name) {
				return fail(errors.New("Имя узла должно содержать 1–63 буквы латиницы, цифры или дефиса"))
			}
			_, err = lc.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{Hostname: name}, HostnameSet: true})
		case "profileStatus":
			reply.Snapshot = r.managementSnapshot(ctx)
			if !reply.Snapshot.OK {
				return fail(errors.New(reply.Snapshot.Error))
			}
			prefs, prefErr := lc.GetPrefs(ctx)
			if prefErr != nil {
				return fail(prefErr)
			}
			reply.Snapshot.ExitNodeID = string(prefs.ExitNodeID)
			reply.OK = true
			b, _ := json.Marshal(reply)
			return C.CString(string(b))
		case "profileExit":
			// The extension validates against the current network map before
			// submitting this internal action. Return the preference ACK itself.
			err = r.selectExitNode(ctx, lc, tailcfg.StableNodeID(cmd.Value))
			if err != nil {
				return fail(err)
			}
			reply.OK = true
			b, _ := json.Marshal(reply)
			return C.CString(string(b))
		case "exitNode":
			snapshot := r.managementSnapshot(ctx)
			if !snapshot.OK {
				return fail(errors.New(snapshot.Error))
			}
			if cmd.Value != "" {
				valid := false
				for _, p := range snapshot.Devices {
					if p.ID == cmd.Value && p.ExitNodeOption && !p.Self {
						valid = true
						break
					}
				}
				if !valid {
					return fail(errors.New("Выбранный узел выхода недоступен"))
				}
			}
			err = r.selectExitNode(ctx, lc, tailcfg.StableNodeID(cmd.Value))
			reply.FullTunnel = cmd.Value != ""
		default:
			return fail(errors.New("Неизвестная команда управления"))
		}
		if err != nil {
			return fail(err)
		}
		if cmd.Action == "health" || cmd.Action == "rebind" || cmd.Action == "reconnect" {
			reply.OK = true
		} else if cmd.Action == "ping" {
			// A ping is a standalone diagnostic. Do not perform another
			// LocalAPI status round trip on the nearly expired ping context.
			reply.OK = reply.Ping != nil
		} else {
			reply.Snapshot = r.managementSnapshot(ctx)
			reply.OK = reply.Snapshot.OK
			if !reply.OK {
				reply.Error = reply.Snapshot.Error
			}
		}
	}
	data, _ := json.Marshal(reply)
	return C.CString(string(data))
}
