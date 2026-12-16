package main

import (
	"io"
	"os"
	"sync"

	"github.com/tailscale/wireguard-go/tun"
	"headtotail.dev/stagea/internal/packetbridge"
)

// tunAdapter is an experimental implementation of the wireguard-go tun.Device
// boundary, backed by our locally tested packet queue. No packets will arrive
// from an OS until a platform-specific packet provider calls InjectFromOS.
// The counterpart calls NextToOS and forwards packets to the OS.
type tunAdapter struct {
	bridge *packetbridge.Bridge
	events chan tun.Event
	once   sync.Once
}

var _ tun.Device = (*tunAdapter)(nil)

func newTunAdapter(bridge *packetbridge.Bridge) *tunAdapter {
	a := &tunAdapter{bridge: bridge, events: make(chan tun.Event, 2)}
	a.events <- tun.EventUp
	return a
}
func (a *tunAdapter) File() *os.File { return nil }
func (a *tunAdapter) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	const spacing = tun.ReadPacketSpacing
	if len(packets) == 0 || len(slab) < 2*spacing {
		return 0, io.ErrShortBuffer
	}
	sizes := [1]int{}
	n, err := a.bridge.Read(
		[][]byte{slab[spacing : len(slab)-spacing]},
		sizes[:],
		0,
	)
	if n > 0 {
		packets[0] = tun.ReadPacket{
			Offset: spacing,
			Size:   sizes[0],
		}
	}
	return n, err
}
func (a *tunAdapter) Write(bufs [][]byte, offset int) (int, error) {
	return a.bridge.Write(bufs, offset)
}
func (a *tunAdapter) MTU() (int, error)        { return a.bridge.MTU(), nil }
func (a *tunAdapter) Name() (string, error)    { return a.bridge.Name(), nil }
func (a *tunAdapter) Events() <-chan tun.Event { return a.events }
func (a *tunAdapter) BatchSize() int           { return 1 }
func (a *tunAdapter) Close() error {
	a.once.Do(func() {
		_ = a.bridge.Close()
		a.events <- tun.EventDown
		close(a.events)
	})
	return nil
}
