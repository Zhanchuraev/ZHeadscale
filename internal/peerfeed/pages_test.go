package peerfeed

import (
	"bytes"
	"context"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"
	"testing"
)

func testCatalog(n int) []List {
	lists := make([]List, n)
	for i := range lists {
		name := fmt.Sprintf("item-%04d", i)
		lists[i] = List{Key(name), name, []string{name + ".example"}, []string{"8.8.8.8/32"}}
	}
	return lists
}

func TestCatalogPageBoundariesAndDNS(t *testing.T) {
	for _, n := range []int{255, 256, 257, 512, MaxLists} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			lists := testCatalog(n)
			ln, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			go Serve(ctx, ln, func(ctx context.Context, _ net.Addr, q Request) (Reply, error) {
				return Respond(ctx, q, "home", lists, testPublic, testDomain, func(context.Context, string) ([]netip.Addr, error) {
					return []netip.Addr{netip.MustParseAddr("8.8.8.8"), netip.MustParseAddr("1.1.1.1")}, nil
				}, nil)
			}, testDomain)
			dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
			}
			query := func(key, domain string) (Reply, error) {
				return Exchange(ctx, dial, netip.MustParseAddr("100.64.0.1"), Request{1, "home", key, domain}, testPublic, testDomain)
			}
			got, err := query("", "")
			if err != nil || len(got.Lists) != n || got.Source != "home" || got.Version != 1 {
				t.Fatal(len(got.Lists), err)
			}
			for i, l := range got.Lists {
				if l.Key != lists[i].Key || !slices.Equal(l.Domains, lists[i].Domains) || !slices.Equal(l.Routes, lists[i].Routes) {
					t.Fatal("mixed catalog", i)
				}
			}
			last := lists[n-1]
			ans, err := query(last.Key, "video."+last.Domains[0])
			if err != nil || !slices.Equal(ans.IPv4, []string{"8.8.8.8"}) {
				t.Fatal(ans, err)
			}
			if _, err := query(lists[0].Key, last.Domains[0]); err == nil {
				t.Fatal("cross-list DNS")
			}
		})
	}
}

func TestCatalogPeerCompatibility(t *testing.T) {
	q := Request{Version: 1, Target: "home"}
	var buf bytes.Buffer
	if write(&buf, wireQuery{q, true}, 1024) != nil {
		t.Fatal("query")
	}
	var old Request
	if read(&buf, &old, 1024) != nil || old != q {
		t.Fatal("old publisher did not accept optional paging", old)
	}
	r := Reply{Source: "home", Version: 1, Lists: testCatalog(256)}
	if write(&buf, r, maxResponse) != nil {
		t.Fatal("v1 reply")
	}
	got, err := readCatalog(&buf, "home", testPublic, testDomain)
	if err != nil || len(got.Lists) != 256 {
		t.Fatal("v1 publisher", err)
	}
	if write(&buf, q, 1024) != nil {
		t.Fatal("v1 request")
	}
	var modern wireQuery
	if read(&buf, &modern, 1024) != nil || modern.Paged || modern.Request != q {
		t.Fatal("old peer auto-opted in")
	}
	if writeCatalog(&buf, r, modern.Paged) != nil {
		t.Fatal("old reader")
	}
	var legacy Reply
	if read(&buf, &legacy, maxResponse) != nil || legacy.Version != 1 || len(legacy.Lists) != 256 || buf.Len() != 0 {
		t.Fatal("legacy framing")
	}
	r.Lists = testCatalog(257)
	if writeCatalog(&buf, r, false) == nil || buf.Len() != 0 {
		t.Fatal("old peer got a partial or unsupported feed")
	}
	r.Lists = testCatalog(MaxLists + 1)
	if writeCatalog(&buf, r, true) == nil || buf.Len() != 0 || Validate(r.Lists, testPublic, testDomain) == nil {
		t.Fatal("oversize catalog")
	}
}

func TestCatalogPageBudgetIsShared(t *testing.T) {
	lists := testCatalog(2 * PageSize)
	// Each page alone fits, the pair together exceeds 1 MiB.
	for i := range lists {
		lists[i].Domains = []string{strings.Repeat("x", 2100) + ".example"}
	}
	var buf bytes.Buffer
	for i := 0; i < len(lists); i += PageSize {
		p := page{Reply{Version: 2, Source: "home", Lists: lists[i : i+PageSize]}, i, len(lists)}
		if write(&buf, p, maxResponse) != nil {
			t.Fatal("single page should fit")
		}
	}
	if r, err := readCatalog(&buf, "home", testPublic, testDomain); err == nil || len(r.Lists) != 0 {
		t.Fatal("page count multiplied the byte budget")
	}
}

func TestCatalogRejectAmbiguousStream(t *testing.T) {
	lists := testCatalog(257)
	parts := []page{
		{Reply{Version: 2, Source: "home", Lists: lists[:256]}, 0, 257},
		{Reply{Version: 2, Source: "home", Lists: lists[256:]}, 256, 257},
	}
	for _, test := range []struct {
		name string
		edit func([]page)
	}{
		{"missing page", func(p []page) { p[1] = page{} }},
		{"missing offset", func(p []page) { p[1].Offset = 0 }},
		{"short page", func(p []page) { p[0].Lists = lists[:255] }},
		{"excess page", func(p []page) { p[1].Lists = lists[:2] }},
		{"different total", func(p []page) { p[1].Total = 258 }},
		{"different source", func(p []page) { p[1].Source = "work" }},
		{"invalid route", func(p []page) { p[1].Lists = []List{{Key("bad"), "bad", nil, []string{"10.0.0.0/8"}}} }},
		{"duplicate key", func(p []page) { p[1].Lists = lists[:1] }},
		{"downgrade", func(p []page) { p[1] = page{Reply: Reply{Version: 1, Source: "home", Lists: lists[256:]}} }},
		{"fake legacy", func(p []page) { p[0].Version = 1 }},
		{"oversize legacy", func(p []page) { p[0] = page{Reply: Reply{Version: 1, Source: "home", Lists: lists}} }},
		{"mixed DNS", func(p []page) { p[1].IPv4 = []string{"8.8.8.8"} }},
		{"unknown protocol", func(p []page) { p[0].Version = 3 }},
		{"unbounded", func(p []page) { p[0].Total = MaxLists + 1 }},
	} {
		t.Run(test.name, func(t *testing.T) {
			var buf bytes.Buffer
			frames := slices.Clone(parts)
			test.edit(frames)
			for _, p := range frames {
				if p.Version != 0 && write(&buf, p, maxResponse) != nil {
					t.Fatal("frame write")
				}
			}
			if r, err := readCatalog(&buf, "home", testPublic, testDomain); err == nil || len(r.Lists) > 0 {
				t.Fatal("returned partial result")
			}
		})
	}
}

func TestRouteIndexOverlaps(t *testing.T) {
	var owned, selected []string
	for i := range 256 {
		for _, width := range []int{16, 20, 24, 28, 32} {
			p := netip.MustParsePrefix(fmt.Sprintf("8.8.%d.%d/%d", i, i%19, width)).Masked().String()
			if (width+i)%3 == 0 {
				owned = append(owned, p)
			} else {
				selected = append(selected, p)
			}
		}
	}
	owned = append(owned, "9.9.9.9/32", "10.0.0.1/32")
	selected = append(selected, "9.9.9.0/24", "1.1.1.1/32", "10.0.0.1/32")
	index := Index(owned, testPublic)
	for i := 0; i < len(selected); i += 11 {
		batch := selected[i:min(i+11, len(selected))]
		want := map[string]bool{}
		for _, raw := range batch {
			p := netip.MustParsePrefix(raw)
			for _, peer := range owned {
				q := netip.MustParsePrefix(peer)
				if testPublic(p) && testPublic(q) && p.Overlaps(q) {
					if p.Bits() > q.Bits() {
						want[raw] = true
					} else {
						want[peer] = true
					}
				}
			}
		}
		got := index.Intersect(batch)
		if !slices.IsSorted(got) || len(got) != len(want) {
			t.Fatal(i, len(got), len(want))
		}
		for _, raw := range got {
			if !want[raw] {
				t.Fatal(i, raw)
			}
			delete(want, raw)
		}
	}
}
