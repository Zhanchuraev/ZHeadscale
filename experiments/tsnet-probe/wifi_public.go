package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"
)

const maxPublicEntries = 64
const maxIncomingRoutes = 256

// Private LANs are still valid for the separate, explicitly selected LAN
// publisher and for receiving subnet routes. A public entry may never cover one.
var specialNetworks = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), tailnetIPv4Range, netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("169.254.0.0/16"), netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"), netip.MustParsePrefix("192.31.196.0/24"),
	netip.MustParsePrefix("192.52.193.0/24"), netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("192.175.48.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("224.0.0.0/4"), netip.MustParsePrefix("240.0.0.0/4"),
}

func intersects(p netip.Prefix, blocked []netip.Prefix) bool {
	for _, other := range blocked {
		if p.Overlaps(other) {
			return true
		}
	}
	return false
}

func publicIPv4(p netip.Prefix, blocked []netip.Prefix) bool {
	return p.Addr().Is4() && p.Bits() >= 24 && p == p.Masked() && !p.Addr().IsPrivate() &&
		!intersects(p, specialNetworks) && !intersects(p, blocked)
}

// Include the interface snapshot supplied by NetworkExtension and actual
// assigned addresses, including a cellular uplink on a globally numbered LAN.
func localExclusions(cidrs string) ([]netip.Prefix, error) {
	var out []netip.Prefix
	if strings.TrimSpace(cidrs) != "" {
		for _, item := range strings.Split(cidrs, ",") {
			p, err := netip.ParsePrefix(strings.TrimSpace(item))
			if err != nil || p.Bits() == 0 || p.Addr().Is4In6() {
				return nil, errors.New("Не удалось определить границы локальной сети")
			}
			out = append(out, p.Masked())
		}
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, errors.New("Не удалось проверить интерфейсы устройства")
	}
	for _, addr := range addrs {
		if p, e := netip.ParsePrefix(addr.String()); e == nil && p.Addr().Is4() && p.Bits() > 0 && !slices.Contains(out, p.Masked()) {
			out = append(out, p.Masked())
		}
	}
	return out, nil
}

func exactPublicDomain(s string) string {
	if len(s) > 254 {
		return ""
	}
	for _, c := range s {
		if c > 127 {
			return ""
		}
	}
	s = strings.TrimSuffix(strings.ToLower(s), ".")
	parts := strings.Split(s, ".")
	if len(s) > 253 || len(parts) < 2 {
		return ""
	}
	for _, part := range parts {
		if part == "" || len(part) > 63 || part[0] == '-' || part[len(part)-1] == '-' {
			return ""
		}
		for _, c := range part {
			if c != '-' && (c < 'a' || c > 'z') && (c < '0' || c > '9') {
				return ""
			}
		}
	}
	suffix := parts[len(parts)-1]
	if strings.Trim(suffix, "0123456789-") == "" {
		return ""
	}
	switch suffix {
	case "local", "localhost", "internal", "invalid", "home", "lan", "arpa", "ts", "onion", "test", "example":
		return ""
	}
	if strings.HasSuffix(s, ".ts.net") || s == "ts.net" {
		return ""
	}
	return s
}

type publicLookup func(context.Context, string) ([]netip.Addr, error)

func resolvePublicRoutes(ctx context.Context, value string, blocked []netip.Prefix, available int, lookup publicLookup) ([]netip.Prefix, error) {
	if strings.TrimSpace(value) == "" {
		return nil, nil
	}
	if len(value) > maxPublicEntries*256 || strings.Count(value, ",") >= maxPublicEntries {
		return nil, errors.New("Укажите не более 64 адресов, сетей или доменов")
	}
	var prefixes []netip.Prefix
	var names []string
	add := func(p netip.Prefix) error {
		if !publicIPv4(p, blocked) {
			return errors.New("Нужен публичный IPv4 или сеть /24–/32 без пересечений с локальными и служебными сетями")
		}
		if slices.Contains(prefixes, p) {
			return nil
		}
		if len(prefixes) >= available {
			return errors.New("Получилось больше 64 маршрутов с учётом локальной сети")
		}
		prefixes = append(prefixes, p)
		return nil
	}
	for _, raw := range strings.Split(value, ",") {
		item := strings.TrimSpace(raw)
		if ip, err := netip.ParseAddr(item); err == nil {
			if err := add(netip.PrefixFrom(ip, ip.BitLen())); err != nil {
				return nil, err
			}
		} else if p, err := netip.ParsePrefix(item); err == nil {
			if err := add(p); err != nil {
				return nil, err
			}
		} else if name := exactPublicDomain(item); name != "" {
			if !slices.Contains(names, name) {
				names = append(names, name)
			}
		} else {
			return nil, errors.New("Введите публичный IPv4, сеть /24–/32 или точное имя сайта без маски, порта и пути")
		}
	}
	if len(names) > 0 {
		// Resolve only exact A records. A failed lookup or a mixed public/local
		// answer invalidates the whole public batch, including previously cached IPs.
		dns, cancel := context.WithTimeout(ctx, 4*time.Second)
		defer cancel()
		var wg sync.WaitGroup
		results := make([][]netip.Addr, len(names))
		workers := make(chan struct{}, 6)
		for i, name := range names {
			wg.Go(func() {
				select {
				case workers <- struct{}{}:
				case <-dns.Done():
					return
				}
				defer func() { <-workers }()
				ips, err := lookup(dns, name+".")
				if err != nil || len(ips) == 0 {
					cancel()
					return
				}
				results[i] = ips
			})
		}
		wg.Wait()
		if dns.Err() != nil {
			return nil, errors.New("Не удалось определить все адреса сайтов в текущей сети")
		}
		for _, ips := range results {
			for _, ip := range ips {
				if err := add(netip.PrefixFrom(ip.Unmap(), 32)); err != nil {
					return nil, err
				}
			}
		}
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	slices.SortFunc(prefixes, func(a, b netip.Prefix) int { return a.Compare(b) })
	return prefixes, nil
}

func routeNames(routes []netip.Prefix) []string {
	names := make([]string, 0, len(routes))
	for _, p := range routes {
		names = append(names, p.String())
	}
	return names
}

func incomingAllowed(p netip.Prefix, blocked []netip.Prefix) bool {
	if !p.Addr().Is4() || p.Bits() <= 0 || p != p.Masked() || intersects(p, specialNetworks) || intersects(p, blocked) {
		return false
	}
	// A public advertisement can only install narrow site routes. An RFC 1918
	// route must be entirely contained in one of the private address ranges.
	if !p.Addr().IsPrivate() {
		return p.Bits() >= 24
	}
	ip := p.Addr().As4()
	return ip[0] == 10 && p.Bits() >= 8 || ip[0] == 172 && p.Bits() >= 12 || ip[0] == 192 && p.Bits() >= 16
}
