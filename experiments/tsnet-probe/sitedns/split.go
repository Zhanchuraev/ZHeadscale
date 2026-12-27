// Package sitedns handles only questions in the selected public suffixes.
// Other requests, including MagicDNS and local names, keep their original path.
package sitedns

import (
	"context"
	"golang.org/x/net/dns/dnsmessage"
	"headtotail.dev/stagea/internal/peerfeed"
	"net/netip"
	"slices"
	"strings"
	"time"
)

type Binding struct {
	Peer    string
	IP      netip.Addr
	List    peerfeed.List
	Allowed []netip.Prefix
}
type Table struct {
	BySuffix                                  map[string]*Binding
	Until                                     time.Time
	Unavailable, Missing, Conflicts, Fallback int
	Limited                                   bool
	// A validated source answer can arrive before the corresponding
	// prefix appears in the next Headscale network map.
	Pending func(string)
}

func (t *Table) Add(b Binding) {
	if t.Limited {
		return
	}
	if t.BySuffix == nil {
		t.BySuffix = map[string]*Binding{}
	}
	// A DNS record only needs the source, key and actually granted prefixes.
	// Avoid retaining the source's full catalog in every table generation.
	domains := b.List.Domains
	b.List.Domains = nil
	b.List.Routes = nil
	for _, host := range domains {
		if old, ok := t.BySuffix[host]; ok {
			if old != nil && (old.Peer != b.Peer || old.List.Key != b.List.Key) {
				t.BySuffix[host] = nil
				t.Conflicts++
			}
		} else if len(t.BySuffix) < peerfeed.MaxDomains {
			t.BySuffix[host] = &b
		} else {
			// Dropping just the overflowing children would send their
			// questions to a less-specific parent from another publisher.
			t.Limited = true
			t.BySuffix = nil
			return
		}
	}
}

func (t *Table) Match(host string) *Binding {
	if t == nil || time.Now().After(t.Until) {
		return nil
	}
	for {
		if b, ok := t.BySuffix[host]; ok {
			return b
		}
		i := strings.IndexByte(host, '.')
		if i < 1 {
			return nil
		}
		host = host[i+1:]
	}
}
func (t *Table) Domains() []string {
	a := []string{}
	if t != nil {
		for k, b := range t.BySuffix {
			if b == nil {
				continue
			}
			// iOS uses suffix matching. Avoid changing its DNS settings for
			// each subdomain when the parent is already selected. Match()
			// still chooses the most specific peer and rejects ambiguity.
			covered := false
			for name := k; ; {
				_, suffix, ok := strings.Cut(name, ".")
				if !ok {
					break
				}
				if t.BySuffix[suffix] != nil {
					covered = true
					break
				}
				name = suffix
			}
			if !covered {
				a = append(a, k)
			}
		}
	}
	slices.Sort(a)
	return a
}

// Return no alternate transport hints for a selected IPv4-only site.
// Never invent or forward an address that lacks an allowed primary route.
func (t *Table) Answer(ctx context.Context, packet []byte, dial peerfeed.Dial, valid peerfeed.Valid, domain peerfeed.DomainCheck) ([]byte, bool) {
	if t == nil || len(packet) > 4096 || len(packet) < 12 || packet[4] != 0 || packet[5] != 1 {
		return nil, false
	}
	var parser dnsmessage.Parser
	h, e := parser.Start(packet)
	if e != nil || h.Response || h.OpCode != 0 || h.Truncated {
		return nil, false
	}
	q, e := parser.Question()
	if e != nil || q.Class != dnsmessage.ClassINET {
		return nil, false
	}
	host := strings.TrimSuffix(strings.ToLower(q.Name.String()), ".")
	b := t.Match(host)
	if b == nil || !domain(host) {
		return nil, false
	}
	msg := dnsmessage.Message{Header: dnsmessage.Header{ID: h.ID, Response: true, RecursionDesired: h.RecursionDesired, RecursionAvailable: true}, Questions: []dnsmessage.Question{q}}
	switch q.Type {
	case dnsmessage.TypeAAAA, 64, 65:
	case dnsmessage.TypeA:
		ctx, cancel := context.WithTimeout(ctx, 2400*time.Millisecond)
		defer cancel()
		reply, err := peerfeed.Exchange(ctx, dial, b.IP, peerfeed.Request{Version: 1, Target: b.Peer, Key: b.List.Key, Domain: host}, valid, domain)
		if err != nil || time.Now().After(t.Until) {
			return nil, false
		}
		for _, s := range reply.IPv4 {
			a, e := netip.ParseAddr(s)
			if e != nil || !a.Is4() || !slices.ContainsFunc(b.Allowed, func(p netip.Prefix) bool { return p.Contains(a) }) {
				continue
			}
			msg.Answers = append(msg.Answers, dnsmessage.Resource{Header: dnsmessage.ResourceHeader{Name: q.Name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET, TTL: 20}, Body: &dnsmessage.AResource{A: a.As4()}})
			if len(msg.Answers) >= 12 {
				break
			}
		}
		if len(msg.Answers) == 0 {
			if t.Pending != nil {
				t.Pending(b.Peer)
			}
			return nil, false
		}
	default:
		return nil, false
	}
	wire, e := msg.Pack()
	return wire, e == nil && len(wire) <= 512
}
