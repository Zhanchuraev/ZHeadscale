package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"tailscale.com/ipn"
)

type repairMock struct {
	calls      []string
	failPause  bool
	failResume bool
	cancel     context.CancelFunc
}

func (m *repairMock) DebugAction(ctx context.Context, action string) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	m.calls = append(m.calls, action)
	return nil
}
func (m *repairMock) EditPrefs(ctx context.Context, prefs *ipn.MaskedPrefs) (*ipn.Prefs, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if !prefs.WantRunningSet || prefs.ExitNodeIDSet || prefs.HostnameSet {
		panic("repair changed identity or routing")
	}
	if prefs.WantRunning {
		m.calls = append(m.calls, "on")
		if m.failResume {
			m.failResume = false
			if m.cancel != nil {
				m.cancel()
			}
			return nil, errors.New("resume interrupted")
		}
	} else {
		m.calls = append(m.calls, "off")
		if m.failPause {
			if m.cancel != nil {
				m.cancel()
			}
			return nil, context.DeadlineExceeded
		}
	}
	return &ipn.Prefs{}, nil
}

func TestRepairPreservesIdentityAndOrdersDiscovery(t *testing.T) {
	for _, reconnect := range []bool{false, true} {
		m := &repairMock{}
		if err := repairEngine(context.Background(), context.Background(), m, reconnect); err != nil {
			t.Fatal(err)
		}
		want := []string{"rebind", "restun"}
		if reconnect {
			want = append([]string{"off", "on"}, want...)
		}
		if !reflect.DeepEqual(m.calls, want) {
			t.Fatalf("calls %v want %v", m.calls, want)
		}
	}
}
func TestRepairRestoresRunningAfterFailedResume(t *testing.T) {
	m := &repairMock{failResume: true}
	if err := repairEngine(context.Background(), context.Background(), m, true); err == nil {
		t.Fatal("expected failure")
	}
	if !reflect.DeepEqual(m.calls, []string{"off", "on", "on"}) {
		t.Fatal(m.calls)
	}
}
func TestRepairRestoresRunningAfterLostPauseReply(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := &repairMock{failPause: true, cancel: cancel}
	err := repairEngine(ctx, context.Background(), m, true)
	if !errors.Is(err, context.DeadlineExceeded) || !reflect.DeepEqual(m.calls, []string{"off", "on"}) {
		t.Fatalf("pause timeout: calls %v, err %v", m.calls, err)
	}

	lifetime, stop := context.WithCancel(context.Background())
	defer stop()
	m = &repairMock{failPause: true, cancel: stop}
	_ = repairEngine(context.Background(), lifetime, m, true)
	if !reflect.DeepEqual(m.calls, []string{"off"}) {
		t.Fatalf("stopped tunnel resumed: %v", m.calls)
	}
	m = &repairMock{}
	_ = repairEngine(context.Background(), lifetime, m, true)
	if len(m.calls) != 0 {
		t.Fatal("repair started after tunnel shutdown")
	}
}
func TestRepairNeverRevivesStoppedTunnel(t *testing.T) {
	lifetime, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := &repairMock{failResume: true, cancel: cancel}
	_ = repairEngine(lifetime, lifetime, m, true)
	if !reflect.DeepEqual(m.calls, []string{"off", "on"}) {
		t.Fatal(m.calls)
	}
	m = &repairMock{}
	_ = repairEngine(lifetime, lifetime, m, true)
	if len(m.calls) != 0 {
		t.Fatal("stopped tunnel was touched")
	}
}
func TestProbeRequiresValidIPAndRejectsFailures(t *testing.T) {
	for _, body := range []string{"ip=145.241.199.87\n", "ip=not-an-ip\n", "login page"} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte(body)) }))
		got := probeHTTP(context.Background(), server.Client(), server.URL)
		server.Close()
		if got != (body == "ip=145.241.199.87\n") {
			t.Fatalf("accepted=%v body=%q", got, body)
		}
	}
	cancelled, cancel := context.WithCancel(context.Background())
	cancel()
	if probeHTTP(cancelled, http.DefaultClient, "http://127.0.0.1:1") {
		t.Fatal("cancelled probe succeeded")
	}
}

func TestHealthTargetsAreStableAndPreferSelectedExit(t *testing.T) {
	all := []healthPeer{{id: "other"}, {id: "backup"}, {id: "exit"}}
	first := healthTargets(all, "exit", false)
	if len(first) != 1 || first[0].id != "exit" {
		t.Fatal(first)
	}
	confirm := healthTargets(all, "exit", true)
	if len(confirm) != 2 || confirm[0].id != "exit" || confirm[1].id != "backup" {
		t.Fatal(confirm)
	}
	if result := healthTargets(nil, "", true); len(result) != 0 {
		t.Fatal(result)
	}
}
