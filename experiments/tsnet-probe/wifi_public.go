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

const (
	maxPublicEntries   = 1024
	maxPublishedRoutes = 256 // includes advertised LAN prefixes
	maxIncomingRoutes  = 1024
	minSiteBits        = 14
)

var privateRanges = []netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("172.16.0.0/12"), netip.MustParsePrefix("192.168.0.0/16"),
}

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
	return p.Addr().Is4() && p.Bits() >= minSiteBits && p == p.Masked() && !intersects(p, privateRanges) &&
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

// Resolve only selected exact names. Empty DNS answers may be skipped, but
// malformed entries, blocked destinations and over-budget sets fail as a unit.
func resolvePublicRoutes(ctx context.Context, value string, blocked []netip.Prefix, available int, lookup publicLookup) ([]netip.Prefix, []string, error) {
	if strings.TrimSpace(value) == "" {
		return nil, nil, nil
	}
	if len(value) > maxPublicEntries*256 || strings.Count(value, ",") >= maxPublicEntries {
		return nil, nil, errors.New("Включите до 1024 адресов, сетей или доменов")
	}
	available = min(available, maxPublishedRoutes)
	var names []string
	unique := make(map[string]bool)
	var prefixes []netip.Prefix
	add := func(p netip.Prefix) error {
		if !publicIPv4(p, blocked) {
			return errors.New("Нужен публичный IPv4 или сеть /14–/32 без пересечений с локальными и служебными сетями")
		}
		// Never fabricate a wider network. A previously supplied network
		// covers a contained entry even if the host was entered first.
		for _, other := range prefixes {
			if other.Bits() <= p.Bits() && other.Contains(p.Addr()) {
				return nil
			}
		}
		if p.Bits() < 32 {
			prefixes = slices.DeleteFunc(prefixes, func(other netip.Prefix) bool {
				return other.Bits() > p.Bits() && p.Contains(other.Addr())
			})
		}
		prefixes = append(prefixes, p)
		return nil
	}
	for _, raw := range strings.Split(value, ",") {
		item := strings.TrimSpace(raw)
		if ip, err := netip.ParseAddr(item); err == nil {
			if err := add(netip.PrefixFrom(ip, ip.BitLen())); err != nil {
				return nil, nil, err
			}
		} else if p, err := netip.ParsePrefix(item); err == nil {
			if err := add(p); err != nil {
				return nil, nil, err
			}
		} else if name := exactPublicDomain(item); name != "" {
			if !unique[name] {
				names = append(names, name)
				unique[name] = true
			}
		} else {
			return nil, nil, errors.New("Введите публичный IPv4, сеть /14–/32 или точное имя сайта без маски, порта и пути")
		}
	}
	limit := errors.New("Получилось больше 256 маршрутов с учётом локальных сетей. Отключите часть списков")
	if len(prefixes) > available {
		return nil, nil, limit
	}
	var missing []string
	if len(names) > 0 {
		dns, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		results := make([][]netip.Addr, len(names))
		jobs := make(chan int, len(names))
		for i := range names {
			jobs <- i
		}
		close(jobs)
		var wg sync.WaitGroup
		for range min(8, len(names)) {
			wg.Go(func() {
				for i := range jobs {
					if dns.Err() != nil {
						return
					}
					request, done := context.WithTimeout(dns, 3*time.Second)
					ips, err := lookup(request, names[i]+".")
					done()
					if err == nil {
						results[i] = ips
					}
				}
			})
		}
		wg.Wait()
		if dns.Err() != nil {
			return nil, nil, errors.New("Проверка DNS не завершилась. Попробуйте меньший список")
		}
		for i, ips := range results {
			if len(ips) == 0 {
				missing = append(missing, names[i])
				continue
			}
			if len(ips) > 64 {
				return nil, nil, errors.New("Слишком много адресов для одного домена")
			}
			for _, ip := range ips {
				if err := add(netip.PrefixFrom(ip.Unmap(), 32)); err != nil {
					return nil, nil, err
				}
				if len(prefixes) > available {
					return nil, nil, limit
				}
			}
		}
		if len(prefixes) == 0 {
			return nil, missing, errors.New("Не удалось определить IPv4 для выбранных доменов")
		}
	}
	if ctx.Err() != nil {
		return nil, nil, ctx.Err()
	}
	slices.SortFunc(prefixes, func(a, b netip.Prefix) int { return a.Compare(b) })
	return prefixes, missing, nil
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
	// A public route must pass the same checks as a local publication. An RFC 1918
	// route must be entirely contained in one of the private address ranges.
	if !p.Addr().IsPrivate() {
		return publicIPv4(p, nil)
	}
	ip := p.Addr().As4()
	return ip[0] == 10 && p.Bits() >= 8 || ip[0] == 172 && p.Bits() >= 12 || ip[0] == 192 && p.Bits() >= 16
}
