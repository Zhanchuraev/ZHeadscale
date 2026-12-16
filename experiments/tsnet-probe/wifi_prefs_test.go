package main

import (
	"context"
	"io"
	"net/http"
	"net/netip"
	"strings"
	"testing"

	"tailscale.com/client/local"
)

type gatewayTransport func(*http.Request) (*http.Response, error)

func (f gatewayTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	return f(request)
}

// A successful LocalAPI HTTP response alone does not confirm the requested
// preferences. The network can also change before the response arrives.
func TestGatewayRequiresMatchingAcknowledgement(t *testing.T) {
	for _, tc := range []struct {
		name, response string
		suspended      bool
	}{
		{"missing routes", "{}", false},
		{"IPv4 default only", `{"AdvertiseRoutes":["0.0.0.0/0"]}`, false},
		{"suspended during update", `{"AdvertiseRoutes":["0.0.0.0/0","::/0"]}`, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &h2tRuntime{ctx: context.Background()}
			patches := 0
			client := &local.Client{OmitAuth: true, Transport: gatewayTransport(func(req *http.Request) (*http.Response, error) {
				body := "{}"
				if req.Method == http.MethodPatch {
					patches++
					body = tc.response
					if tc.suspended {
						r.gateway.Store(nil)
					}
				}
				return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(body))}, nil
			})}
			if err := r.setWiFiGateway(r.ctx, client, &wifiGateway{exit: true}); err == nil || patches != 1 {
				t.Fatalf("expected an unconfirmed update to fail (patches=%d, err=%v)", patches, err)
			}
			if r.gateway.Load().allows(netip.MustParseAddr("1.1.1.1")) {
				t.Fatal("traffic was forwarded without a valid acknowledgement")
			}
		})
	}
}

func TestRemoteExitRequiresMatchingAcknowledgement(t *testing.T) {
	r := &h2tRuntime{ctx: context.Background()}
	client := &local.Client{OmitAuth: true, Transport: gatewayTransport(func(req *http.Request) (*http.Response, error) {
		if req.Method != http.MethodPatch || req.URL.Path != "/localapi/v0/prefs" {
			t.Fatalf("unexpected LocalAPI request: %s %s", req.Method, req.URL.Path)
		}
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(`{"ExitNodeID":"other-node"}`))}, nil
	})}
	if err := r.selectExitNode(r.ctx, client, "wanted-node"); err == nil {
		t.Fatal("wrong remote exit node acknowledged as the requested peer")
	}
	if err := r.selectExitNode(r.ctx, client, "other-node"); err != nil {
		t.Fatalf("rejected a matching remote exit node: %v", err)
	}
}
