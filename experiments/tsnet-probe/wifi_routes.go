package main

import (
	"errors"
	"headtotail.dev/stagea/internal/peerfeed"
	"net/netip"
	"slices"
	"strings"
)

// The tunnel pins user-selected routes to the current physical interface.
// This immutable snapshot controls both the advertisement and packet forwarding.
type gatewaySites struct {
	owner, link, scope string
	readers            []string
	lists              []peerfeed.List
}
type wifiGateway struct {
	site    *gatewaySites
	subnets []netip.Prefix
	locals  []netip.Prefix
	public  []netip.Prefix
	missing []string
	accept  bool
	exit    bool
}

var tailnetIPv4Range = netip.MustParsePrefix("100.64.0.0/10")

const maxWiFiRoutes = 64

func parseConnectedWiFiGateway(value string, exit bool, localCIDRs string) (*wifiGateway, error) {
	gateway, err := parseWiFiGateway(value, exit)
	if err != nil || (!exit && len(gateway.subnets) == 0) {
		return gateway, err
	}
	// With an Ethernet adapter and Wi-Fi active at once, only the first
	// network is selected for sharing. The rest are exclusions for exit
	// traffic. Cellular-only exit does not require a connected LAN.
	if strings.TrimSpace(localCIDRs) != "" {
		for _, cidr := range strings.Split(localCIDRs, ",") {
			local, err := netip.ParsePrefix(strings.TrimSpace(cidr))
			if err != nil || local.Bits() == 0 || local.Addr().Is4In6() {
				return nil, errors.New("Не удалось определить границы локальной сети")
			}
			gateway.locals = append(gateway.locals, local.Masked())
		}
	}
	if len(gateway.subnets) == 0 {
		return gateway, nil
	}
	if len(gateway.locals) == 0 || !gateway.locals[0].Addr().Is4() {
		return nil, errors.New("Не удалось определить выбранную локальную сеть IPv4")
	}
	local := gateway.locals[0]
	for _, prefix := range gateway.subnets {
		if prefix.Bits() < local.Bits() || !local.Contains(prefix.Addr()) {
			return nil, errors.New("Выбранный маршрут выходит за пределы локальной сети")
		}
	}
	return gateway, nil
}

func parseWiFiGateway(value string, exit bool) (*wifiGateway, error) {
	gateway := &wifiGateway{exit: exit}
	value = strings.TrimSpace(value)
	if value == "" {
		return gateway, nil
	}
	if strings.Count(value, ",") >= maxWiFiRoutes {
		return nil, errors.New("Выберите не более 64 сетей и адресов")
	}
	for _, item := range strings.Split(value, ",") {
		cidr := strings.TrimSpace(item)
		if !strings.Contains(cidr, "/") {
			cidr += "/32"
		}
		prefix, err := netip.ParsePrefix(cidr)
		if err != nil || !prefix.Addr().Is4() || prefix.Bits() == 0 {
			return nil, errors.New("Укажите IPv4-адрес или подсеть, например 192.168.50.0/24")
		}
		prefix = prefix.Masked()
		if prefix.Overlaps(tailnetIPv4Range) {
			return nil, errors.New("Подсеть пересекается с диапазоном адресов Tailscale")
		}
		if slices.Contains(gateway.subnets, prefix) {
			continue
		}
		for _, earlier := range gateway.subnets {
			if prefix.Overlaps(earlier) {
				return nil, errors.New("Указанные маршруты пересекаются")
			}
		}
		gateway.subnets = append(gateway.subnets, prefix)
	}
	return gateway, nil
}

func (gateway *wifiGateway) routes() []netip.Prefix {
	routes := slices.Clone(gateway.subnets)
	routes = append(routes, gateway.public...)
	if gateway.exit {
		routes = append(routes, netip.PrefixFrom(netip.IPv4Unspecified(), 0), netip.PrefixFrom(netip.IPv6Unspecified(), 0))
	}
	return routes
}

func (gateway *wifiGateway) allows(destination netip.Addr) bool {
	if gateway == nil {
		return false
	}
	destination = destination.Unmap()
	if !destination.IsGlobalUnicast() || tailnetIPv4Range.Contains(destination) {
		return false
	}
	for _, prefix := range gateway.subnets {
		if prefix.Contains(destination) {
			return true
		}
	}
	if (!gateway.exit && len(gateway.public) == 0) || destination.IsPrivate() {
		return false
	}
	// Exit must not implicitly expose unselected hosts, even on LANs
	// using globally routable addresses.
	for _, local := range gateway.locals {
		if local.Contains(destination) {
			return false
		}
	}
	for _, prefix := range gateway.public {
		if prefix.Contains(destination) {
			return true
		}
	}
	return gateway.exit
}
