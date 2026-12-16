//go:build taildropintegration

package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"net"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"testing"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/derp/derpserver"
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

// Run in an isolated network namespace with loopback up. Both control and
// relay are test servers. No existing profile, API key or peer is used.
func TestTaildropEmbeddedExchange(t *testing.T) {
	t.Setenv("TS_NO_LOGS_NO_SUPPORT", "1")
	ctx, cancel := context.WithTimeout(t.Context(), 55*time.Second)
	defer cancel()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	derp := derpserver.New(key.NewNode(), logger.Discard)
	relay := httptest.NewTLSServer(derpserver.Handler(derp))
	t.Cleanup(func() { relay.Close(); derp.Close() })
	stun, closeSTUN := stuntest.ServeWithPacketListener(t, nettype.Std{})
	t.Cleanup(closeSTUN)
	control := &testcontrol.Server{
		AllNodesSameUser: true,
		AllOnline:        true,
		DERPMap: &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{
			1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{
				{Name: "test", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
					STUNPort: stun.Port, DERPPort: relay.Listener.Addr().(*net.TCPAddr).Port,
					InsecureForTests: true, STUNTestIP: "127.0.0.1"},
			}},
		}},
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	type endpoint struct {
		id    string
		api   *local.Client
		store *taildropStore
	}
	start := func(name string, customTUN bool) endpoint {
		t.Helper()
		dir := t.TempDir()
		node := &tsnet.Server{Dir: dir, ControlURL: control.HTTPTestServer.URL, Hostname: name,
			Logf: logger.Discard, UserLogf: logger.Discard}
		if customTUN {
			// Exercise the same externally supplied TUN path as PacketTunnel,
			// with forwarding disabled for all local networks.
			node.Tun = tstun.NewFake()
			node.SubnetForwardingAllowed = func(netip.Addr) bool { return false }
		}
		t.Cleanup(func() { node.Close() })
		st, err := node.Up(ctx)
		if err != nil {
			t.Fatalf("start %s: %v", name, err)
		}
		if st.Self == nil || st.Self.ID == "" {
			t.Fatalf("missing node ID for %s", name)
		}
		lc, err := node.LocalClient()
		if err != nil {
			t.Fatal(err)
		}
		store := &taildropStore{dir: dir}
		t.Cleanup(store.close)
		return endpoint{id: string(st.Self.ID), api: lc, store: store}
	}
	phone := start("test-phone", true)
	pc := start("test-pc", false)
	exchange := func(from, to endpoint, name string, body []byte) {
		t.Helper()
		for {
			list := from.store.dispatch(ctx, from.api, "taildrop-list", taildropFields{})
			if list.OK && len(list.Targets) == 1 && list.Targets[0].ID == to.id {
				break
			}
			select {
			case <-ctx.Done():
				st, _ := from.api.Status(t.Context())
				if st != nil {
					for _, p := range st.Peer {
						t.Logf("online=%t inNetworkMap=%t user=%d taildrop=%d", p.Online, p.InNetworkMap, p.UserID, p.TaildropTarget)
					}
				}
				t.Fatalf("test recipient unavailable: %v", list.Error)
			case <-time.After(100 * time.Millisecond):
			}
		}
		q := taildropFields{ID: dropTestID, Target: to.id, Name: name, Size: strconv.Itoa(len(body))}
		do := func(e endpoint, action string, q taildropFields) taildropReply {
			t.Helper()
			r := e.store.dispatch(ctx, e.api, "taildrop-"+action, q)
			if !r.OK {
				t.Fatalf("%s (%s): %s", action, name, r.Error)
			}
			return r
		}
		do(from, "begin", q)
		for off := 0; off < len(body); off += taildropChunk {
			end := min(off+taildropChunk, len(body))
			q.Offset, q.Data = strconv.Itoa(off), base64.StdEncoding.EncodeToString(body[off:end])
			if r := do(from, "upload", q); r.Offset != int64(end) {
				t.Fatal("wrong upload offset")
			}
		}
		q.Data, q.Offset = "", "0"
		do(from, "send", q)
		for {
			r := do(from, "progress", q)
			if r.State == "done" && r.Offset == int64(len(body)) {
				break
			}
			select {
			case <-ctx.Done():
				t.Fatalf("no delivery, state=%q bytes=%d", r.State, r.Offset)
			case <-time.After(50 * time.Millisecond):
			}
		}
		do(from, "cancel", q)
		list := do(to, "list", taildropFields{})
		if len(list.Files) != 1 || list.Files[0].Name != name || list.Files[0].Size != int64(len(body)) {
			t.Fatalf("unexpected inbox %+v", list.Files)
		}
		var got []byte
		for {
			r := do(to, "read", q)
			b, err := base64.StdEncoding.DecodeString(r.Data)
			if err != nil || len(b) > taildropChunk {
				t.Fatal("bad payload framing")
			}
			got = append(got, b...)
			if r.Offset != int64(len(got)) || r.Size != int64(len(body)) {
				t.Fatal("wrong receive offset or size")
			}
			if r.EOF {
				break
			}
			if len(b) == 0 || len(got) >= len(body) {
				t.Fatal("missing end of file")
			}
			q.Offset = strconv.Itoa(len(got))
		}
		if !bytes.Equal(got, body) {
			t.Fatal("byte mismatch after transfer")
		}
		if files, err := to.api.WaitingFiles(ctx); err != nil || len(files) != 1 {
			t.Fatal("read removed the original")
		}
		do(to, "delete", q)
		if files, err := to.api.WaitingFiles(ctx); err != nil || len(files) != 0 {
			t.Fatal("file still in inbox")
		}
		t.Logf("%s: verified %d bytes through real PeerAPI, read and explicit delete", name, len(body))
	}
	exchange(phone, pc, "пример 1.bin", bytes.Repeat([]byte{0, 2, 128, 254, 255}, 22001))
	exchange(pc, phone, "return.bin", bytes.Repeat([]byte{0, 255, 1}, 21001))
	exchange(phone, pc, "empty.bin", nil)
}
