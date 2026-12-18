package sitedns

import (
	"context"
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
	b.Peer = "15"
	table.Add(b)
	ask("video.example", dnsmessage.TypeA, -1)
}
