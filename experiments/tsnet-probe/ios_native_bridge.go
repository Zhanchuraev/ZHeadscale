package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	neturl "net/url"
	"os"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"headtotail.dev/stagea/internal/config"
	"headtotail.dev/stagea/internal/packetbridge"
	_ "tailscale.com/feature/taildrop" // Register PeerAPI and LocalAPI for the embedded node.
	"tailscale.com/tsnet"
)

type h2tRuntime struct {
	mu        sync.RWMutex
	state     string
	lastError string
	ips       []string
	peers     int

	authURL      string
	server       *tsnet.Server
	bridge       *packetbridge.Bridge
	cancel       context.CancelFunc
	ctx          context.Context
	recoveryMu   sync.Mutex
	gatewayMu    sync.Mutex
	gateway      atomic.Pointer[wifiGateway]
	gatewayEpoch atomic.Uint64
	gatewayLease *time.Timer // protected by gatewayMu
	taildrop     taildropStore
	sites        siteState
}

var (
	h2tMu sync.Mutex
	h2t   *h2tRuntime
)

type h2tStatus struct {
	State   string   `json:"state"`
	Error   string   `json:"error,omitempty"`
	IPs     []string `json:"ips,omitempty"`
	Peers   int      `json:"peers"`
	AuthURL string   `json:"authURL,omitempty"`
}

func (r *h2tRuntime) update(state, errText string, ips []string, peers int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.state, r.lastError, r.ips, r.peers = state, errText, ips, peers
	if state == "connected" {
		r.authURL = ""
	}
}

//export H2TStartAsync
func H2TStartAsync(control, hostname, stateDir, authKey *C.char) C.int {
	if control == nil || hostname == nil || stateDir == nil {
		return -1
	}
	_ = os.Setenv("TS_NO_LOGS_NO_SUPPORT", "1")
	url, err := config.NormalizeControlURL(C.GoString(control))
	if err != nil || C.GoString(hostname) == "" || C.GoString(stateDir) == "" {
		return -2
	}
	dir := C.GoString(stateDir)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return -3
	}
	bridge, err := packetbridge.New("head-to-tail-ios", 1280, 256)
	if err != nil {
		return -4
	}
	key := ""
	if authKey != nil {
		key = C.GoString(authKey)
	}
	server := &tsnet.Server{
		ControlURL: url,
		Hostname:   C.GoString(hostname),
		Dir:        dir,
		AuthKey:    key,
		Tun:        newTunAdapter(bridge),
	}
	ctx, cancel := context.WithCancel(context.Background())
	r := &h2tRuntime{state: "starting", server: server, bridge: bridge, cancel: cancel, ctx: ctx}
	r.taildrop.dir = dir
	server.SubnetForwardingAllowed = func(ip netip.Addr) bool {
		return r.gateway.Load().allows(ip)
	}
	server.UserLogf = func(format string, args ...any) {
		r.captureLoginLine(fmt.Sprintf(format, args...), url)
	}

	h2tMu.Lock()
	if h2t != nil {
		h2tMu.Unlock()
		cancel()
		_ = bridge.Close()
		return -5
	}
	h2t = r
	h2tMu.Unlock()

	go func() {
		status, err := server.Up(ctx)
		if err != nil {
			if ctx.Err() == nil {
				message := err.Error()
				if key != "" {
					message = strings.ReplaceAll(message, key, "[скрыто]")
				}
				r.update("error", "Не удалось подключиться к Headscale: "+message, nil, 0)
			}
			return
		}
		ips := make([]string, 0, len(status.TailscaleIPs))
		for _, ip := range status.TailscaleIPs {
			ips = append(ips, ip.String())
		}
		// A persisted advertisement from the previous network must not outlive
		// a fresh start. The extension revalidates the current path afterwards.
		if client, err := server.LocalClient(); err == nil {
			r.withdrawIfSuspended(client)
		}
		if ctx.Err() == nil {
			r.update("connected", "", ips, len(status.Peer))
			go r.serveSites()
		}
	}()
	return 0
}

//export H2TSuspendGateway
func H2TSuspendGateway() {
	if runtime := activeRuntime(); runtime != nil {
		runtime.gatewayEpoch.Add(1)
		previous := runtime.gateway.Swap(nil)
		runtime.sites.reset()
		if previous == nil {
			return
		}
		go func() {
			if client, err := runtime.server.LocalClient(); err == nil {
				runtime.withdrawIfSuspended(client)
			}
		}()
	}
}

//export H2TStatusJSON
func H2TStatusJSON() *C.char {
	h2tMu.Lock()
	r := h2t
	h2tMu.Unlock()
	status := h2tStatus{State: "idle"}
	if r != nil {
		r.mu.RLock()
		status = h2tStatus{State: r.state, Error: r.lastError, IPs: append([]string(nil), r.ips...), Peers: r.peers, AuthURL: r.authURL}
		r.mu.RUnlock()
	}
	b, _ := json.Marshal(status)
	return C.CString(string(b))
}

//export H2TFreeCString
func H2TFreeCString(str *C.char) {
	C.free(unsafe.Pointer(str))
}

//export H2TInjectPacket
func H2TInjectPacket(data unsafe.Pointer, length C.int) C.int {
	if data == nil || length < 20 || length > 9000 {
		return -1
	}
	h2tMu.Lock()
	r := h2t
	h2tMu.Unlock()
	if r == nil {
		return -2
	}
	// InjectFromOS copies synchronously before enqueuing. Borrow the caller's
	// buffer for this call only, instead of allocating two copies per packet.
	if err := r.bridge.InjectFromOS(unsafe.Slice((*byte)(data), int(length))); err != nil {
		return -3
	}
	return 0
}

//export H2TReadPackets
func H2TReadPackets(destination unsafe.Pointer, capacity C.int, sizes unsafe.Pointer, slots C.int) C.int {
	if destination == nil || sizes == nil || slots < 1 || slots > 16 {
		return -1
	}
	r := activeRuntime()
	if r == nil {
		return -2
	}
	if int(capacity) != int(slots)*r.bridge.MTU() || uintptr(sizes)%unsafe.Alignof(int32(0)) != 0 {
		return -1
	}
	n, err := r.bridge.ReadBatchToOS(r.ctx, unsafe.Slice((*byte)(destination), int(capacity)),
		unsafe.Slice((*int32)(sizes), int(slots)))
	if err != nil {
		return -3
	}
	return C.int(n)
}

//export H2TTrimMemory
func H2TTrimMemory() {
	// The provider calls this off its main queue and only on OS pressure.
	debug.FreeOSMemory()
}

//export H2TStop
func H2TStop() {
	h2tMu.Lock()
	r := h2t
	h2t = nil
	h2tMu.Unlock()
	if r == nil {
		return
	}
	r.gatewayEpoch.Add(1)
	if previous := r.gateway.Swap(nil); previous != nil && r.gatewayMu.TryLock() {
		r.stopLeaseLocked()
		if client, err := r.server.LocalClient(); err == nil {
			r.withdrawLocked(client)
		}
		r.gatewayMu.Unlock()
	}
	r.cancel()
	r.taildrop.close()
	_ = r.bridge.Close()
	_ = r.server.Close()
}

// captureLoginLine recognises only a Headscale registration URL at the
// configured control server. The auth URL is ephemeral and never logged here.
func (r *h2tRuntime) captureLoginLine(line, control string) {
	base, err := neturl.Parse(control)
	if err != nil {
		return
	}
	for _, field := range strings.Fields(line) {
		candidate := strings.Trim(field, " \t\r\n\"'<>(),")
		u, err := neturl.Parse(candidate)
		if err != nil || u.Scheme != "https" || u.Host != base.Host || !strings.HasPrefix(u.Path, "/register/") {
			continue
		}
		r.mu.Lock()
		r.authURL = u.String()
		r.mu.Unlock()
		return
	}
}
