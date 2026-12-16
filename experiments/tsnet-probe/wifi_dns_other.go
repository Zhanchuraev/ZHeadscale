//go:build !darwin

package main

import (
	"context"
	"errors"
	"net/netip"
)

// The standalone test host is not an iOS network extension. Tests inject
// a local lookup, and production never falls back to a VPN-routed resolver.
func physicalLookup(string) publicLookup {
	return func(context.Context, string) ([]netip.Addr, error) {
		return nil, errors.New("Нет привязанного к сети DNS")
	}
}
