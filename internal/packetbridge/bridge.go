// Package packetbridge provides a bounded, concurrency-safe raw IP packet
// interchange between an OS packet-tunnel API and a WireGuard-compatible
// tun.Device implementation. It does not implement encryption or a VPN.
package packetbridge

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
)

var (
	ErrClosed        = errors.New("packet bridge is closed")
	ErrBackpressure  = errors.New("packet bridge queue is full")
	ErrInvalidPacket = errors.New("invalid raw IP packet")
)

type Stats struct {
	ReceivedFromOS uint64
	SentToOS       uint64
	QueueFull      uint64
	Invalid        uint64
}

type Bridge struct {
	mtu       int
	name      string
	fromOS    chan []byte
	toOS      chan []byte
	spare     chan []byte
	done      chan struct{}
	once      sync.Once
	received  atomic.Uint64
	sent      atomic.Uint64
	queueFull atomic.Uint64
	invalid   atomic.Uint64
}

func New(name string, mtu, queueDepth int) (*Bridge, error) {
	if name == "" {
		return nil, errors.New("device name is required")
	}
	if mtu < 1280 || mtu > 9000 {
		return nil, errors.New("MTU must be between 1280 and 9000")
	}
	if queueDepth < 1 || queueDepth > 4096 {
		return nil, errors.New("queue depth must be between 1 and 4096")
	}
	return &Bridge{name: name, mtu: mtu, fromOS: make(chan []byte, queueDepth), toOS: make(chan []byte, queueDepth), spare: make(chan []byte, min(queueDepth, 64)), done: make(chan struct{})}, nil
}

func (b *Bridge) Name() string { return b.name }
func (b *Bridge) MTU() int     { return b.mtu }
func (b *Bridge) Close() error { b.once.Do(func() { close(b.done) }); return nil }
func (b *Bridge) Stats() Stats {
	return Stats{b.received.Load(), b.sent.Load(), b.queueFull.Load(), b.invalid.Load()}
}

// validIPPacket checks the network-layer payload, not the IP checksum.
func (b *Bridge) validIPPacket(p []byte) bool {
	if len(p) == 0 || len(p) > b.mtu {
		return false
	}
	switch p[0] >> 4 {
	case 4:
		return len(p) >= 20 && int(p[0]&0xf)*4 >= 20 && int(p[0]&0xf)*4 <= len(p)
	case 6:
		return len(p) >= 40
	default:
		return false
	}
}

func (b *Bridge) ensureOpen() error {
	select {
	case <-b.done:
		return ErrClosed
	default:
		return nil
	}
}

// Only recycle after the consumer has copied the data. A bounded free list
// avoids retaining a high-water allocation per CPU in a network extension.
// Buffers returned by NextToOS belong to the caller and never go back here.
func (b *Bridge) clonePacket(p []byte) []byte {
	var dst []byte
	select {
	case dst = <-b.spare:
	default:
		dst = make([]byte, b.mtu)
	}
	dst = dst[:len(p)]
	copy(dst, p)
	return dst
}

func (b *Bridge) release(p []byte) {
	select {
	case b.spare <- p[:0]:
	default:
	}
}

// InjectFromOS is called with packet-tunnel traffic headed into Tailscale.
// It makes a defensive copy because OS-provided packet buffers are reusable.
func (b *Bridge) InjectFromOS(packet []byte) error {
	if err := b.ensureOpen(); err != nil {
		return err
	}
	if !b.validIPPacket(packet) {
		b.invalid.Add(1)
		return ErrInvalidPacket
	}
	p := b.clonePacket(packet)
	select {
	case <-b.done:
		b.release(p)
		return ErrClosed
	case b.fromOS <- p:
		b.received.Add(1)
		return nil
	default:
		b.release(p)
		b.queueFull.Add(1)
		return ErrBackpressure
	}
}

// Read is the WireGuard tun.Device read direction: OS -> encrypted engine.
func (b *Bridge) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	if len(bufs) < 1 || len(sizes) < 1 || offset < 0 {
		return 0, errors.New("bad TUN read buffers")
	}
	if err := b.ensureOpen(); err != nil {
		return 0, err
	}
	var p []byte
	select {
	case <-b.done:
		return 0, ErrClosed
	case p = <-b.fromOS:
	}
	defer b.release(p)
	if offset > len(bufs[0]) || len(p) > len(bufs[0])-offset {
		return 0, io.ErrShortBuffer
	}
	copy(bufs[0][offset:], p)
	sizes[0] = len(p)
	return 1, nil
}

// Write is the WireGuard tun.Device write direction: decrypted engine -> OS.
// A partial write reports the number of packets successfully enqueued.
func (b *Bridge) Write(bufs [][]byte, offset int) (int, error) {
	if offset < 0 {
		return 0, errors.New("bad TUN write offset")
	}
	if err := b.ensureOpen(); err != nil {
		return 0, err
	}
	for i, buf := range bufs {
		if offset > len(buf) {
			return i, io.ErrShortBuffer
		}
		p := buf[offset:]
		if !b.validIPPacket(p) {
			b.invalid.Add(1)
			return i, fmt.Errorf("packet %d: %w", i, ErrInvalidPacket)
		}
		packet := b.clonePacket(p)
		select {
		case <-b.done:
			b.release(packet)
			return i, ErrClosed
		case b.toOS <- packet:
			b.sent.Add(1)
		default:
			b.release(packet)
			b.queueFull.Add(1)
			return i, ErrBackpressure
		}
	}
	return len(bufs), nil
}

// NextToOS blocks until a decrypted packet is available for iOS writePackets.
func (b *Bridge) NextToOS(ctx context.Context) ([]byte, error) {
	if err := b.ensureOpen(); err != nil {
		return nil, err
	}
	select {
	case <-b.done:
		return nil, ErrClosed
	case <-ctx.Done():
		return nil, ctx.Err()
	case p := <-b.toOS:
		return p, nil
	}
}

// ReadBatchToOS blocks only for the first packet. Each subsequent slot is
// filled only if a packet is already queued. Cancellation or Close wakes an
// idle reader without a per-packet timer. Never retain the foreign buffers.
func (b *Bridge) ReadBatchToOS(ctx context.Context, slab []byte, sizes []int32) (int, error) {
	if len(sizes) == 0 || len(sizes) > len(slab)/b.mtu {
		return 0, io.ErrShortBuffer
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	packet, err := b.NextToOS(ctx)
	if err != nil {
		return 0, err
	}
	for i := range sizes {
		if i != 0 {
			select {
			case packet = <-b.toOS:
			default:
				return i, nil
			}
		}
		sizes[i] = int32(copy(slab[i*b.mtu:(i+1)*b.mtu], packet))
		b.release(packet)
	}
	return len(sizes), nil
}
