package main

import (
	"context"
	"testing"
	"unsafe"

	"headtotail.dev/stagea/internal/packetbridge"
)

func TestStoppedRuntimeCannotReadAnotherSessionsStatus(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	old := &h2tRuntime{ctx: ctx}
	cancel()
	if got := old.managementSnapshot(context.Background()); got.OK || got.Error == "" || len(got.Devices) != 0 {
		t.Fatal("canceled runtime continued to report status")
	}
}

func TestPacketBridgeOwnsSubmittedPacket(t *testing.T) {
	bridge, err := packetbridge.New("test", 1280, 1)
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.Close()
	runtime := &h2tRuntime{ctx: context.Background(), bridge: bridge}
	h2tMu.Lock()
	if h2t != nil {
		h2tMu.Unlock()
		t.Fatal("expected an isolated runtime")
	}
	h2t = runtime
	h2tMu.Unlock()
	defer func() {
		h2tMu.Lock()
		h2t = nil
		h2tMu.Unlock()
	}()
	raw := make([]byte, 20)
	raw[0] = 0x45
	if code := H2TInjectPacket(unsafe.Pointer(&raw[0]), 20); code != 0 {
		t.Fatalf("inject failed: %d", code)
	}
	raw[0] = 0
	dst, sizes := make([]byte, 20), []int{0}
	if n, err := bridge.Read([][]byte{dst}, sizes, 0); err != nil || n != 1 || sizes[0] != 20 || dst[0] != 0x45 {
		t.Fatalf("queued packet changed after buffer reuse: %x %v", dst, err)
	}
}

func TestCaptureHeadscaleRegistrationURL(t *testing.T) {
	r := &h2tRuntime{}
	control := "https://headscale.example.net"
	valid := "https://headscale.example.net/register/hskey-authreq-example"
	r.captureLoginLine("To start this tsnet server, restart with TS_AUTHKEY set, or go to: "+valid, control)
	if r.authURL != valid {
		t.Fatalf("got registration URL %q, want %q", r.authURL, valid)
	}
	r.captureLoginLine("https://wrong.example.net/register/hskey-authreq-wrong", control)
	if r.authURL != valid {
		t.Fatal("replaced registration URL with one from an untrusted host")
	}
	r.captureLoginLine("https://headscale.example.net/other/endpoint", control)
	if r.authURL != valid {
		t.Fatal("accepted non-registration URL")
	}
}

func TestNativeReadBatch(t *testing.T) {
	bridge, err := packetbridge.New("test", 1280, 16)
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.Close()
	get := &h2tRuntime{ctx: context.Background(), bridge: bridge}
	h2tMu.Lock()
	if h2t != nil {
		h2tMu.Unlock()
		t.Fatal("runtime in use")
	}
	h2t = get
	h2tMu.Unlock()
	defer func() { h2tMu.Lock(); h2t = nil; h2tMu.Unlock() }()
	src := make([]byte, 1280)
	src[0] = 0x45
	src[1200] = 99
	if _, err = bridge.Write([][]byte{src, src[:40]}, 0); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 2*1280)
	if H2TReadPackets(unsafe.Pointer(&buf[0]), 2560, nil, 2) != -1 {
		t.Fatal("null sizes accepted")
	}
	// Use the same signed 32-bit slice layout as the Swift caller.
	var sizes [2]int32
	if H2TReadPackets(unsafe.Pointer(&buf[0]), 2559, unsafe.Pointer(&sizes[0]), 2) != -1 ||
		H2TReadPackets(unsafe.Pointer(&buf[0]), 2560, unsafe.Pointer(&sizes[0]), 2) != 2 || sizes[0] != 1280 || sizes[1] != 40 || buf[1200] != 99 || buf[1280] != 0x45 {
		t.Fatal("invalid batch", sizes)
	}
}
