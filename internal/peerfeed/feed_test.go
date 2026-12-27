package peerfeed

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"
)

func testPublic(p netip.Prefix) bool {
	return p.Addr().Is4() && p.Bits() >= 14 && !p.Addr().IsPrivate()
}
func testDomain(s string) bool { return strings.HasSuffix(s, ".example") }
func TestNamedGrant(t *testing.T) {
	list := NewList("Test", []string{"video.example", "1.1.1.0/24", "2001:4860::/32"}, map[string][]string{"video.example": {"8.8.8.8", "10.0.0.1"}}, []string{"8.8.0.0/16", "1.1.1.2/32"}, testPublic)
	if !slices.Equal(list.Routes, []string{"1.1.1.2/32", "8.8.8.8/32"}) || !slices.Equal(list.Domains, []string{"video.example"}) {
		t.Fatal(list)
	}
	if !list.Matches("v.video.example") || list.Matches("notvideo.example") {
		t.Fatal("suffix")
	}
	if Validate([]List{list, list}, testPublic, testDomain) == nil {
		t.Fatal("duplicates")
	}
	counter := 0
	lookup := func(_ context.Context, s string) ([]netip.Addr, error) {
		counter++
		return []netip.Addr{netip.MustParseAddr("8.8.8.8"), netip.MustParseAddr("1.0.0.1")}, nil
	}
	check := func(s string) (Reply, error) {
		return Respond(context.Background(), Request{1, "14", list.Key, s}, "14", []List{list}, testPublic, testDomain, lookup, nil)
	}
	if _, e := check("notvideo.example"); e == nil || counter != 0 {
		t.Fatal("leaked")
	}
	if reply, e := check("v.video.example"); e != nil || !slices.Equal(reply.IPv4, []string{"8.8.8.8"}) {
		t.Fatal(reply, e)
	}
	d := &Discoveries{}
	d.Learn("a", list.Key, "v.video.example")
	if len(d.For("b", list.Key)) != 0 || len(d.For("a", list.Key)) != 1 {
		t.Fatal("wrong scope")
	}
}
func TestRoundtrip(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	ln, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	go Serve(ctx, ln, func(ctx context.Context, a net.Addr, q Request) (Reply, error) {
		return Reply{Version: 1, Source: "14", Lists: []List{{Key("List"), "List", []string{"video.example"}, []string{}}}}, nil
	}, testDomain)
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr != "100.64.0.1:"+Port {
			t.Fatal(addr)
		}
		return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
	}
	query := func(id string) (Reply, error) {
		return Exchange(ctx, dial, netip.MustParseAddr("100.64.0.1"), Request{Version: 1, Target: id}, testPublic, testDomain)
	}
	if r, e := query("14"); e != nil || len(r.Lists) != 1 {
		t.Fatal(r, e)
	}
	if _, e := query("15"); e == nil {
		t.Fatal("wrong source")
	}
}

func TestLargeCatalogExactIntersection(t *testing.T) {
	var names, hosts []string
	for i := range 5000 {
		names = append(names, fmt.Sprintf("video-%d.example", i))
		hosts = append(hosts, fmt.Sprintf("8.9.%d.%d/32", i/256, i%256))
	}
	list := List{Key("Large"), "Large", names, hosts}
	if err := Validate([]List{list}, testPublic, testDomain); err != nil {
		t.Fatal(err)
	}
	got := Intersect([]List{list}, []string{list.Key}, append(slices.Clone(hosts[:4000]), "8.9.18.0/24"), testPublic)
	expected := append(slices.Clone(hosts[:4000]), hosts[18*256:19*256]...)
	slices.Sort(expected)
	if !slices.Equal(got, expected) {
		t.Fatal("intersection changed", len(got))
	}
	list.Domains = []string{strings.Repeat("x", maxResponse) + ".example"}
	if Validate([]List{list}, testPublic, testDomain) == nil {
		t.Fatal("oversized feed")
	}
}
