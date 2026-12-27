package sitedns

import (
	"context"
	"fmt"
	"golang.org/x/net/dns/dnsmessage"
	"headtotail.dev/stagea/internal/peerfeed"
	"net"
	"net/netip"
	"testing"
	"time"
)

func TestScopedQueries(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	ln, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	domain := func(string) bool { return true }
	go peerfeed.Serve(ctx, ln, func(ctx context.Context, a net.Addr, q peerfeed.Request) (peerfeed.Reply, error) {
		return peerfeed.Reply{Version: 1, Source: q.Target, IPv4: []string{"8.8.8.8", "1.1.1.1"}}, nil
	}, domain)
	d := func(ctx context.Context, n, s string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, n, ln.Addr().String())
	}
	table := &Table{Until: time.Now().Add(time.Minute)}
	b := Binding{Peer: "14", IP: netip.MustParseAddr("100.64.0.1"), List: peerfeed.List{Key: peerfeed.Key("Test"), Domains: []string{"video.example"}}, Allowed: []netip.Prefix{netip.MustParsePrefix("8.8.8.8/32")}}
	table.Add(b)
	ask := func(host string, kind dnsmessage.Type, n int) {
		m := dnsmessage.Message{Header: dnsmessage.Header{ID: 33}, Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(host + "."), Type: kind, Class: dnsmessage.ClassINET}}}
		pkt, e := m.Pack()
		if e != nil {
			t.Fatal(e)
		}
		out, ok := table.Answer(ctx, pkt, d, func(netip.Prefix) bool { return true }, domain)
		if n < 0 {
			if ok {
				t.Fatal(host)
			}
			return
		}
		if !ok || m.Unpack(out) != nil || m.ID != 33 || len(m.Answers) != n {
			t.Fatal(host, ok, m)
		}
	}
	ask("a.video.example", dnsmessage.TypeA, 1)
	ask("video.example", dnsmessage.TypeAAAA, 0)
	ask("notvideo.example", dnsmessage.TypeA, -1)
	waiting := ""
	table.Pending = func(id string) { waiting = id }
	b.Allowed = nil
	table.Add(Binding{Peer: b.Peer, IP: b.IP, List: peerfeed.List{Key: peerfeed.Key("Sub"), Domains: []string{"pending.video.example"}}})
	ask("pending.video.example", dnsmessage.TypeA, -1)
	if waiting != b.Peer {
		t.Fatal("missing route did not schedule refresh")
	}
	b.Peer = "15"
	table.Add(b)
	ask("video.example", dnsmessage.TypeA, -1)
}

func TestCompactSuffixesKeepExactOwnership(t *testing.T) {
	table := &Table{Until: time.Now().Add(time.Minute)}
	table.Add(Binding{Peer: "one", List: peerfeed.List{Key: peerfeed.Key("A"), Domains: []string{"app.example", "abc.app.example"}}})
	table.Add(Binding{Peer: "two", List: peerfeed.List{Key: peerfeed.Key("B"), Domains: []string{"video.app.example", "notapp.example"}}})
	if roots := table.Domains(); len(roots) != 2 || roots[0] != "app.example" || roots[1] != "notapp.example" {
		t.Fatal(roots)
	}
	if b := table.Match("a.video.app.example"); b == nil || b.Peer != "two" {
		t.Fatal("wrong owner")
	}
	table.Add(Binding{Peer: "one", List: peerfeed.List{Key: peerfeed.Key("A"), Domains: []string{"video.app.example"}}})
	if table.Match("a.video.app.example") != nil || table.Conflicts != 1 {
		t.Fatal("conflicting subdomain fell back to parent")
	}
}

func TestOverflowCannotRedirectChild(t *testing.T) {
	table := &Table{Until: time.Now().Add(time.Minute)}
	names := []string{"example.org"}
	for i := 1; i < peerfeed.MaxDomains; i++ {
		names = append(names, fmt.Sprintf("name%d.example.org", i))
	}
	table.Add(Binding{Peer: "one", List: peerfeed.List{Key: peerfeed.Key("A"), Domains: names}})
	if table.Limited || len(table.Domains()) != 1 {
		t.Fatal("unexpected limit")
	}
	table.Add(Binding{Peer: "two", List: peerfeed.List{Key: peerfeed.Key("B"), Domains: []string{"new.example.org"}}})
	if !table.Limited || len(table.Domains()) != 0 || table.Match("new.example.org") != nil {
		t.Fatal("overflow leaked a domain")
	}
}
