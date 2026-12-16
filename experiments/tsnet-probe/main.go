// tsnet-probe exercises real Tailscale/Headscale registration once upstream
// dependencies are fetched. It is NOT part of the offline-tested build.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"headtotail.dev/stagea/internal/config"
	"headtotail.dev/stagea/internal/packetbridge"
	"tailscale.com/tsnet"
)

func run() error {
	var rawControl, hostname, stateDir, dialTarget string
	var pingTarget string
	var pingCount int
	var customTunnel bool
	flag.StringVar(&rawControl, "control", "", "Headscale origin URL, e.g. https://headscale.example.org")
	flag.StringVar(&hostname, "hostname", "head-to-tail-probe", "temporary Headscale node name")
	flag.StringVar(&stateDir, "state", "./.state", "local persistent Tailscale node state directory")
	flag.StringVar(&dialTarget, "dial", "", "optional host:port to probe over tailnet")
	flag.BoolVar(&customTunnel, "custom-tun", false, "experimental: attach in-memory TUN adapter (not system VPN)")
	flag.StringVar(&pingTarget, "ping", "", "inject ICMP echo into custom TUN toward IPv4 tailnet peer")
	flag.IntVar(&pingCount, "ping-count", 1, "number of sequential TUN ICMP probes")
	flag.Parse()

	controlURL, err := config.NormalizeControlURL(rawControl)
	if err != nil {
		return err
	}
	if hostname == "" {
		return errors.New("hostname must not be empty")
	}
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return err
	}
	stateDir, err = filepath.Abs(stateDir)
	if err != nil {
		return err
	}

	s := &tsnet.Server{
		ControlURL: controlURL,
		Hostname:   hostname,
		Dir:        stateDir,
		AuthKey:    os.Getenv("H2T_AUTHKEY"),
		UserLogf:   log.Printf,
	}
	var bridgeForStats *packetbridge.Bridge
	if customTunnel {
		bridge, err := packetbridge.New("h2t-memory", 1280, 128)
		if err != nil {
			return err
		}
		bridgeForStats = bridge
		adapter := newTunAdapter(bridge)
		s.Tun = adapter
		defer adapter.Close()
	}
	defer s.Close()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	fmt.Printf("Starting %s against %s\n", hostname, controlURL)
	fmt.Println("This probe creates a Headscale node, not a system-wide VPN")
	status, err := s.Up(ctx)
	if err != nil {
		return fmt.Errorf("joining tailnet: %w", err)
	}
	fmt.Printf("Connected. Assigned IPs: %v. Known peers: %d\n", status.TailscaleIPs, len(status.Peer))
	if dialTarget != "" {
		dialCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		conn, err := s.Dial(dialCtx, "tcp", dialTarget)
		if err != nil {
			return fmt.Errorf("tailnet dial %s: %w", dialTarget, err)
		}
		fmt.Printf("Connected to %s over the tailnet\n", dialTarget)
		_ = conn.Close()
	}
	if pingTarget != "" {
		if bridgeForStats == nil {
			return errors.New("-ping requires -custom-tun")
		}
		if pingCount < 1 || pingCount > 100 {
			return errors.New("-ping-count must be between 1 and 100")
		}
		succeeded := 0
		for i := 1; i <= pingCount; i++ {
			fmt.Printf("ICMP test %d/%d: ", i, pingCount)
			if err := runRawICMP(ctx, bridgeForStats, status.TailscaleIPs, pingTarget); err != nil {
				fmt.Printf("FAILED: %v\n", err)
			} else {
				succeeded++
			}
		}
		fmt.Printf("ICMP burst result: %d/%d passed\n", succeeded, pingCount)
		if succeeded != pingCount {
			return fmt.Errorf("%d out of %d ICMP TUN probes failed", pingCount-succeeded, pingCount)
		}
	}
	if bridgeForStats != nil {
		fmt.Printf("Custom TUN counters: %+v\n", bridgeForStats.Stats())
	}
	fmt.Println("Press Ctrl-C to disconnect. State is preserved in the chosen directory.")
	<-ctx.Done()
	return nil
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
