package config

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"strings"
)

var ErrInvalidControlURL = errors.New("invalid Headscale control URL")

// NormalizeControlURL explicitly disallows accidentally enrolling against
// Tailscale's public control server. Plain HTTP is only permitted for local tests.
func NormalizeControlURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", fmt.Errorf("%w: URL is required", ErrInvalidControlURL)
	}
	u, err := url.Parse(raw)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrInvalidControlURL, err)
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" || u.Hostname() == "" || u.Path != "" && u.Path != "/" {
		return "", fmt.Errorf("%w: provide an origin URL without credentials, path, query or fragment", ErrInvalidControlURL)
	}
	switch u.Scheme {
	case "https":
	case "http":
		host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
		ip := net.ParseIP(host)
		if host != "localhost" && (ip == nil || !ip.IsLoopback()) {
			return "", fmt.Errorf("%w: HTTP is only allowed for loopback tests", ErrInvalidControlURL)
		}
	default:
		return "", fmt.Errorf("%w: HTTPS is required", ErrInvalidControlURL)
	}
	u.Path = ""
	u.RawPath = ""
	u.ForceQuery = false
	return strings.TrimSuffix(u.String(), "/"), nil
}
