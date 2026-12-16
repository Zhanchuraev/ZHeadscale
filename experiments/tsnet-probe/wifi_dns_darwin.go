//go:build darwin

package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// Query outside utun. NetworkExtension supplies the physical interface chosen
// by NWPath. Never retry a failed bind on an unrestricted socket.
func physicalLookup(name string) publicLookup {
	return func(ctx context.Context, host string) ([]netip.Addr, error) {
		iface, err := net.InterfaceByName(name)
		if err != nil || iface.Index <= 0 || iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 ||
			!(strings.HasPrefix(name, "en") || strings.HasPrefix(name, "pdp_ip")) {
			return nil, errors.New("Нет активного сетевого интерфейса для DNS")
		}
		dialer := net.Dialer{Control: func(network, address string, c syscall.RawConn) error {
			var bindErr error
			if err := c.Control(func(fd uintptr) {
				level, opt := unix.IPPROTO_IP, unix.IP_BOUND_IF
				if strings.HasSuffix(network, "6") {
					level, opt = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
				}
				bindErr = unix.SetsockoptInt(int(fd), level, opt, iface.Index)
			}); err != nil {
				return err
			}
			return bindErr
		}}
		resolver := net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			server, err := netip.ParseAddrPort(address)
			// On iOS resolv.conf may be empty (the Go default is loopback) or
			// refer to MagicDNS. Use the same fallback pair as the embedded client.
			if err != nil || !server.Addr().IsGlobalUnicast() || tailnetIPv4Range.Contains(server.Addr().Unmap()) {
				address = "1.1.1.1:53"
				if server.Addr().Is6() {
					address = "1.0.0.1:53"
				}
			}
			return dialer.DialContext(ctx, network, address)
		}}
		return resolver.LookupNetIP(ctx, "ip4", host)
	}
}
