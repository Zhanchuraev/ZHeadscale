package peerfeed

import (
	"context"
	"net/netip"
	"slices"
	"time"
)

// Resolve only a selected, already published suffix. Shared hosting
// and private DNS answers must not broaden the peer's routing grant.
func Respond(ctx context.Context, req Request, source string, lists []List, valid Valid, domain DomainCheck, lookup func(context.Context, string) ([]netip.Addr, error), learn func(string, string)) (Reply, error) {
	if !req.Valid(domain) || req.Target != source || Validate(lists, valid, domain) != nil {
		return Reply{}, Err
	}
	res := Reply{Source: source, Version: 1}
	if req.Domain == "" {
		res.Lists = lists
		return res, nil
	}
	for _, l := range lists {
		if l.Key != req.Key || !l.Matches(req.Domain) {
			continue
		}
		sub, cancel := context.WithTimeout(ctx, 1900*time.Millisecond)
		defer cancel()
		addrs, e := lookup(sub, req.Domain+".")
		if e != nil || len(addrs) == 0 || len(addrs) > 64 {
			return Reply{}, Err
		}
		for _, a := range addrs {
			a = a.Unmap()
			if !a.Is4() || !valid(netip.PrefixFrom(a, 32)) {
				return Reply{}, Err
			}
		}
		for _, a := range addrs {
			p := netip.PrefixFrom(a.Unmap(), 32)
			if l.Contains(p) && len(res.IPv4) < 32 && !slices.Contains(res.IPv4, p.Addr().String()) {
				res.IPv4 = append(res.IPv4, p.Addr().String())
			}
		}
		if learn != nil {
			learn(l.Key, req.Domain)
		}
		return res, nil
	}
	return Reply{}, Err
}
