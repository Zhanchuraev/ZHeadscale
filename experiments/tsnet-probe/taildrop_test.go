package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"strconv"
	"strings"
	"testing"
	"time"

	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

const dropTestID = "40A620EC-F7F5-49D2-98DE-7B24F2CE39A1"

type dropTestClient struct {
	status *ipnstate.Status
	target *ipnstate.PeerStatus
	inbox  map[string][]byte
	push   func(context.Context, tailcfg.StableNodeID, int64, string, io.Reader) error
}

func newDropTestClient() *dropTestClient {
	p := &ipnstate.PeerStatus{
		ID: "peer", UserID: 9, HostName: "Рабочий ПК", Online: true,
		TaildropTarget: ipnstate.TaildropTargetAvailable, InNetworkMap: true,
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.7.8")},
	}
	return &dropTestClient{target: p, inbox: map[string][]byte{},
		status: &ipnstate.Status{BackendState: "Running", Self: &ipnstate.PeerStatus{ID: "self", UserID: 9},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{{}: p}},
	}
}

func (c *dropTestClient) Status(context.Context) (*ipnstate.Status, error) { return c.status, nil }
func (c *dropTestClient) WaitingFiles(context.Context) ([]apitype.WaitingFile, error) {
	var files []apitype.WaitingFile
	for name, body := range c.inbox {
		files = append(files, apitype.WaitingFile{Name: name, Size: int64(len(body))})
	}
	return files, nil
}
func (c *dropTestClient) GetWaitingFile(_ context.Context, name string) (io.ReadCloser, int64, error) {
	body, ok := c.inbox[name]
	if !ok {
		return nil, 0, errors.New("missing")
	}
	return io.NopCloser(bytes.NewReader(body)), int64(len(body)), nil
}
func (c *dropTestClient) DeleteWaitingFile(_ context.Context, name string) error {
	delete(c.inbox, name)
	return nil
}
func (c *dropTestClient) PushFile(ctx context.Context, id tailcfg.StableNodeID, n int64, name string, body io.Reader) error {
	if c.push == nil {
		panic("unapproved transfer")
	}
	return c.push(ctx, id, n, name, body)
}

func TestTaildropRecipients(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*ipnstate.PeerStatus)
	}{
		{"foreign", func(p *ipnstate.PeerStatus) { p.UserID = 22 }},
		{"expired", func(p *ipnstate.PeerStatus) { p.InNetworkMap = false }},
		{"offline", func(p *ipnstate.PeerStatus) { p.Online = false }},
		{"no API", func(p *ipnstate.PeerStatus) { p.TaildropTarget = ipnstate.TaildropTargetNoPeerAPI }},
		{"self", func(p *ipnstate.PeerStatus) { p.ID = "self" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := newDropTestClient()
			var s taildropStore
			defer s.close()
			c.target.HostName, c.target.DNSName = "localhost", "my-iphone.example.test."
			list := s.dispatch(t.Context(), c, "taildrop-list", taildropFields{})
			if !list.OK || len(list.Targets) != 1 || list.Targets[0].ID != "peer" || list.Targets[0].Name != "my-iphone" || list.Files == nil {
				t.Fatalf("bad list %+v", list)
			}
			tc.change(c.target)
			if list = s.dispatch(t.Context(), c, "taildrop-list", taildropFields{}); !list.OK || len(list.Targets) != 0 {
				t.Fatalf("unapproved target: %+v", list)
			}
			if s.dispatch(t.Context(), c, "taildrop-begin", taildropFields{ID: dropTestID, Name: "file", Target: "peer", Size: "1"}).OK {
				t.Fatal("accepted unavailable recipient")
			}
		})
	}
}

func waitForDrop(t *testing.T, s *taildropStore, c *dropTestClient) taildropReply {
	t.Helper()
	for limit := time.Now().Add(3 * time.Second); time.Now().Before(limit); {
		r := s.dispatch(t.Context(), c, "taildrop-progress", taildropFields{ID: strings.ToLower(dropTestID)})
		if r.State != "sending" {
			return r
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("transfer timed out")
	return taildropReply{}
}

func TestTaildropUpload(t *testing.T) {
	for _, size := range []int{0, 2*taildropChunk + 17} {
		t.Run(strconv.Itoa(size), func(t *testing.T) {
			c := newDropTestClient()
			var s taildropStore
			defer s.close()
			body := bytes.Repeat([]byte{0, 255, 42}, size/3+1)[:size]
			q := taildropFields{ID: dropTestID, Name: "проект 1.pdf", Target: "peer", Size: strconv.Itoa(size)}
			c.push = func(_ context.Context, id tailcfg.StableNodeID, n int64, name string, r io.Reader) error {
				got, err := io.ReadAll(r)
				if err != nil || id != "peer" || n != int64(size) || name != "проект 1.pdf" || !bytes.Equal(got, body) {
					return errors.New("payload mismatch")
				}
				return nil
			}
			if r := s.dispatch(t.Context(), c, "taildrop-begin", q); !r.OK || r.State != "staging" || r.Offset != 0 {
				t.Fatalf("begin: %+v", r)
			}
			if s.dispatch(t.Context(), c, "taildrop-begin", q).OK {
				t.Fatal("replaced an active transfer")
			}
			q.Offset = "1"
			q.Data = "QQ=="
			if s.dispatch(t.Context(), c, "taildrop-upload", q).OK {
				t.Fatal("wrong offset")
			}
			q.Offset = "0"
			q.Data = strings.Repeat("A", 65540)
			if s.dispatch(t.Context(), c, "taildrop-upload", q).OK {
				t.Fatal("oversized chunk")
			}
			if size > 0 && s.dispatch(t.Context(), c, "taildrop-send", q).OK {
				t.Fatal("sent an incomplete file")
			}
			for offset := 0; offset < size; offset += taildropChunk {
				end := min(size, offset+taildropChunk)
				q.Offset = strconv.Itoa(offset)
				q.Data = base64.StdEncoding.EncodeToString(body[offset:end])
				if r := s.dispatch(t.Context(), c, "taildrop-upload", q); !r.OK || r.Offset != int64(end) {
					t.Fatalf("upload: %+v", r)
				}
			}
			if r := s.dispatch(t.Context(), c, "taildrop-send", q); !r.OK || r.State != "sending" {
				t.Fatalf("start send: %+v", r)
			}
			if r := waitForDrop(t, &s, c); !r.OK || r.State != "done" || r.Offset != int64(size) {
				t.Fatalf("delivery: %+v", r)
			}
			if s.dispatch(t.Context(), c, "taildrop-send", q).OK {
				t.Fatal("replayed a completed send")
			}
			if !s.dispatch(t.Context(), c, "taildrop-cancel", q).OK || len(s.jobs) != 0 {
				t.Fatal("job not released")
			}
		})
	}
}

func TestTaildropRevalidatesBeforeDelivery(t *testing.T) {
	c := newDropTestClient()
	var s taildropStore
	defer s.close()
	q := taildropFields{ID: dropTestID, Name: "zero", Target: "peer", Size: "0"}
	if !s.dispatch(t.Context(), c, "taildrop-begin", q).OK {
		t.Fatal("begin")
	}
	c.target.InNetworkMap = false
	if !s.dispatch(t.Context(), c, "taildrop-send", q).OK {
		t.Fatal("dispatch")
	}
	if r := waitForDrop(t, &s, c); r.OK || r.State != "error" || r.Error == "" {
		t.Fatal("peer removed before delivery")
	}
}

func TestTaildropCancelInFlight(t *testing.T) {
	c := newDropTestClient()
	var s taildropStore
	defer s.close()
	started, stopped := make(chan struct{}), make(chan struct{})
	c.push = func(ctx context.Context, _ tailcfg.StableNodeID, _ int64, _ string, _ io.Reader) error {
		close(started)
		<-ctx.Done()
		close(stopped)
		return ctx.Err()
	}
	q := taildropFields{ID: dropTestID, Name: "zero", Target: "peer", Size: "0"}
	if !s.dispatch(t.Context(), c, "taildrop-begin", q).OK || !s.dispatch(t.Context(), c, "taildrop-send", q).OK {
		t.Fatal("start")
	}
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("not started")
	}
	s.dispatch(t.Context(), c, "taildrop-cancel", q)
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("not stopped")
	}
	if s.dispatch(t.Context(), c, "taildrop-progress", q).OK {
		t.Fatal("cancelled job persists")
	}
}

func TestTaildropReceiveAndExplicitDelete(t *testing.T) {
	for _, size := range []int{0, taildropChunk, taildropChunk + 1} {
		c := newDropTestClient()
		s := new(taildropStore)
		t.Cleanup(s.close)
		q := taildropFields{ID: dropTestID, Name: "файл.bin", Offset: "0"}
		c.inbox[q.Name] = bytes.Repeat([]byte{34}, size)
		var received []byte
		for {
			r := s.dispatch(t.Context(), c, "taildrop-read", q)
			buf, err := base64.StdEncoding.DecodeString(r.Data)
			if !r.OK || err != nil || len(buf) > taildropChunk || r.Size != int64(size) {
				t.Fatalf("read failed: %s", r.Error)
			}
			received = append(received, buf...)
			if r.Offset != int64(len(received)) || r.EOF != (int(r.Offset) == size) {
				t.Fatal("bad offset or eof")
			}
			encoded, _ := json.Marshal(r)
			for _, key := range []string{"data", "size", "offset", "eof"} {
				if !bytes.Contains(encoded, []byte("\""+key+"\"")) {
					t.Fatal("missing field", key)
				}
			}
			if r.EOF {
				break
			}
			q.Offset = strconv.FormatInt(r.Offset, 10)
		}
		if len(s.jobs) != 0 || len(c.inbox) != 1 || !bytes.Equal(received, c.inbox[q.Name]) {
			t.Fatal("transfer corrupted or removed original")
		}
		q.Size = strconv.Itoa(size + 1)
		if s.dispatch(t.Context(), c, "taildrop-delete", q).OK || len(c.inbox) != 1 {
			t.Fatal("stale file deleted")
		}
		q.Size = strconv.Itoa(size)
		if !s.dispatch(t.Context(), c, "taildrop-delete", q).OK || len(c.inbox) != 0 {
			t.Fatal("explicit delete failed")
		}
	}
}

func TestTaildropRejectsUnsafePathsAndCancelRead(t *testing.T) {
	c := newDropTestClient()
	var s taildropStore
	defer s.close()
	q := taildropFields{ID: dropTestID, Name: "a", Offset: "0", Target: "peer", Size: "0"}
	c.inbox["a"] = make([]byte, taildropChunk+1)
	if !s.dispatch(t.Context(), c, "taildrop-read", q).OK || !s.dispatch(t.Context(), c, "taildrop-cancel", q).OK || len(s.jobs) != 0 || len(c.inbox) != 1 {
		t.Fatal("download cancel")
	}
	for _, name := range []string{"", "..", "/a", "a/../b", "..\\a", "a.partial", "a.deleted", "a\x00b", " a", "a\nb", strings.Repeat("z", 256)} {
		q.Name = name
		for _, action := range []string{"taildrop-begin", "taildrop-read", "taildrop-delete"} {
			if s.dispatch(t.Context(), c, action, q).OK {
				t.Fatalf("accepted %s %q", action, name)
			}
		}
	}
}
