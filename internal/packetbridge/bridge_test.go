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

func TestReadBatchToOS(t *testing.T) {
	b := newBridge(t, 8)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	dst := make([]byte, b.MTU()*2)
	var sizes [2]int32
	v4, v6 := ipv4(), ipv6()[:40]
	v4[19], v6[39] = 77, 88
	if n, err := b.Write([][]byte{v4, v6, v4}, 0); n != 3 || err != nil {
		t.Fatal(n, err)
	}
	v4[19] = 99
	if _, err := b.ReadBatchToOS(ctx, dst[:len(dst)-1], sizes[:]); !errors.Is(err, io.ErrShortBuffer) {
		t.Fatal(err)
	}
	if n, err := b.ReadBatchToOS(ctx, dst, sizes[:]); n != 2 || err != nil || sizes != [2]int32{60, 40} || dst[19] != 77 || dst[b.MTU()+39] != 88 {
		t.Fatal(n, err, sizes)
	}
	if n, err := b.ReadBatchToOS(ctx, dst, sizes[:]); n != 1 || err != nil || dst[19] != 77 {
		t.Fatal(n, err)
	}
	for _, stop := range []bool{false, true} {
		child, done := context.WithCancel(ctx)
		got := make(chan error, 1)
		go func() { _, err := b.ReadBatchToOS(child, dst, sizes[:]); got <- err }()
		want := context.Canceled
		if stop {
			_ = b.Close()
			want = ErrClosed
		} else {
			done()
		}
		select {
		case e := <-got:
			if !errors.Is(e, want) {
				t.Fatalf("stop %t: %v", stop, e)
			}
		case <-time.After(time.Second):
			t.Fatal("reader stuck on shutdown")
		}
		done()
	}
}

func TestBatchReuseAndIsolation(t *testing.T) {
	b := newBridge(t, 256)
	src, dst := ipv4(), make([]byte, b.MTU()*16)
	sizes := make([]int32, 16)
	ctx := context.Background()
	for i := range 2048 {
		for k := range sizes {
			src[10] = byte(i + k)
			if _, err := b.Write([][]byte{src}, 0); err != nil {
				t.Fatal(err)
			}
		}
		n, err := b.ReadBatchToOS(ctx, dst, sizes)
		if err != nil || n != 16 {
			t.Fatal(n, err)
		}
		for k := range sizes {
			if sizes[k] != int32(len(src)) || dst[k*b.MTU()+10] != byte(i+k) {
				t.Fatalf("damaged at %d, %d", i, k)
			}
		}
	}
	if len(b.spare) > 64 || b.Stats().SentToOS != 32768 {
		t.Fatal("bad buffer counts")
	}
}

func BenchmarkExtensionTransfer(b *testing.B) {
	q, err := New("test", 1280, 256)
	if err != nil {
		b.Fatal(err)
	}
	defer q.Close()
	p := make([]byte, 1280)
	p[0] = 0x45
	batch := make([][]byte, 16)
	for i := range batch {
		batch[i] = p
	}
	buf := make([]byte, len(p)*len(batch))
	sizes := make([]int32, len(batch))
	ctx := context.Background()
	b.ReportAllocs()
	b.SetBytes(int64(len(buf)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := q.Write(batch, 0); err != nil {
			b.Fatal(err)
		}
		if n, err := q.ReadBatchToOS(ctx, buf, sizes); n != len(batch) || err != nil {
			b.Fatal(n, err)
		}
	}
}
