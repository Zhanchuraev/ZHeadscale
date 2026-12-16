package packetbridge

import (
	"bytes"
	"context"
	"errors"
	"io"
	"sync"
	"testing"
	"time"
)

func ipv4() []byte { p := make([]byte, 60); p[0] = 0x45; return p }
func ipv6() []byte { p := make([]byte, 60); p[0] = 0x60; return p }
func newBridge(t *testing.T, cap int) *Bridge {
	t.Helper()
	b, err := New("h2t0", 1280, cap)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = b.Close() })
	return b
}
func TestOSIntoEngineCopiesData(t *testing.T) {
	b := newBridge(t, 2)
	p := ipv4()
	expected := append([]byte(nil), p...)
	if err := b.InjectFromOS(p); err != nil {
		t.Fatal(err)
	}
	p[0] = 0
	bufs := [][]byte{make([]byte, 1600)}
	sizes := make([]int, 1)
	n, err := b.Read(bufs, sizes, 12)
	if err != nil || n != 1 || sizes[0] != len(expected) || !bytes.Equal(bufs[0][12:12+sizes[0]], expected) {
		t.Fatalf("read n=%d sizes=%v err=%v", n, sizes, err)
	}
}
func TestEngineIntoOSCopiesData(t *testing.T) {
	b := newBridge(t, 2)
	p := append(make([]byte, 8), ipv6()...)
	n, err := b.Write([][]byte{p}, 8)
	if err != nil || n != 1 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	p[8] = 0
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	actual, err := b.NextToOS(ctx)
	if err != nil || actual[0] != 0x60 {
		t.Fatalf("packet=%x err=%v", actual, err)
	}
}
func TestBackpressureAndPartialWrites(t *testing.T) {
	b := newBridge(t, 1)
	if err := b.InjectFromOS(ipv4()); err != nil {
		t.Fatal(err)
	}
	if err := b.InjectFromOS(ipv4()); !errors.Is(err, ErrBackpressure) {
		t.Fatalf("want backpressure, got %v", err)
	}
	n, err := b.Write([][]byte{ipv6(), ipv4()}, 0)
	if n != 1 || !errors.Is(err, ErrBackpressure) {
		t.Fatalf("n=%d err=%v", n, err)
	}
	s := b.Stats()
	if s.QueueFull != 2 || s.ReceivedFromOS != 1 || s.SentToOS != 1 {
		t.Fatal(s)
	}
}
func TestValidation(t *testing.T) {
	b := newBridge(t, 1)
	for _, p := range [][]byte{nil, {0x10, 0x00}, make([]byte, 1281), {0x45, 0x00}} {
		if err := b.InjectFromOS(p); !errors.Is(err, ErrInvalidPacket) {
			t.Fatalf("%x should be rejected: %v", p, err)
		}
	}
	if b.Stats().Invalid != 4 {
		t.Fatal(b.Stats())
	}
	if _, err := b.Read(nil, nil, 0); err == nil {
		t.Fatal("bad read buffers accepted")
	}
	if _, err := b.Write([][]byte{ipv4()}, -1); err == nil {
		t.Fatal("bad offset accepted")
	}
}
func TestShortReadBuffer(t *testing.T) {
	b := newBridge(t, 1)
	_ = b.InjectFromOS(ipv4())
	if _, err := b.Read([][]byte{make([]byte, 10)}, []int{0}, 0); !errors.Is(err, io.ErrShortBuffer) {
		t.Fatal(err)
	}
}
func TestCloseUnblocksReadAndWait(t *testing.T) {
	b := newBridge(t, 1)
	errCh := make(chan error, 2)
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); _, err := b.Read([][]byte{make([]byte, 1300)}, []int{0}, 0); errCh <- err }()
	go func() { defer wg.Done(); _, err := b.NextToOS(context.Background()); errCh <- err }()
	_ = b.Close()
	_ = b.Close()
	wg.Wait()
	close(errCh)
	for err := range errCh {
		if !errors.Is(err, ErrClosed) {
			t.Fatal(err)
		}
	}
	if err := b.InjectFromOS(ipv4()); !errors.Is(err, ErrClosed) {
		t.Fatal(err)
	}
}
func TestCancelledReadToOS(t *testing.T) {
	b := newBridge(t, 1)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err := b.NextToOS(ctx)
	if !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}
func TestConstruction(t *testing.T) {
	for _, tc := range []struct {
		name     string
		mtu, cap int
	}{{"", 1280, 1}, {"a", 1279, 1}, {"a", 9001, 1}, {"a", 1280, 0}} {
		if _, err := New(tc.name, tc.mtu, tc.cap); err == nil {
			t.Fatalf("accepted bad config %+v", tc)
		}
	}
}
