package main

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net/netip"
	"time"

	"headtotail.dev/stagea/internal/packetbridge"
)

// checkSum computes the Internet checksum over an IPv4 header or ICMP message.
func checkSum(p []byte) uint16 {
	var sum uint32
	for len(p) >= 2 {
		sum += uint32(binary.BigEndian.Uint16(p))
		p = p[2:]
	}
	if len(p) == 1 {
		sum += uint32(p[0]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}

func makeEcho(src, dst netip.Addr, id, seq uint16) []byte {
	const msg = "head-to-tail"
	p := make([]byte, 20+8+len(msg))
	p[0] = 0x45 // IPv4, header length 20 bytes
	binary.BigEndian.PutUint16(p[2:4], uint16(len(p)))
	p[8], p[9] = 64, 1 // TTL, ICMP
	src4, dst4 := src.As4(), dst.As4()
	copy(p[12:16], src4[:])
	copy(p[16:20], dst4[:])
	binary.BigEndian.PutUint16(p[10:12], checkSum(p[:20]))
	icmp := p[20:]
	icmp[0] = 8 // ICMP echo request
	binary.BigEndian.PutUint16(icmp[4:6], id)
	binary.BigEndian.PutUint16(icmp[6:8], seq)
	copy(icmp[8:], msg)
	binary.BigEndian.PutUint16(icmp[2:4], checkSum(icmp))
	return p
}

func matchesEchoReply(p []byte, src, dst netip.Addr, id, seq uint16) bool {
	if len(p) < 28 || p[0]>>4 != 4 {
		return false
	}
	headerLen := int(p[0]&15) * 4
	if headerLen < 20 || len(p) < headerLen+8 || p[9] != 1 {
		return false
	}
	if netip.AddrFrom4([4]byte{p[12], p[13], p[14], p[15]}) != src ||
		netip.AddrFrom4([4]byte{p[16], p[17], p[18], p[19]}) != dst {
		return false
	}
	icmp := p[headerLen:]
	return icmp[0] == 0 && icmp[1] == 0 &&
		binary.BigEndian.Uint16(icmp[4:6]) == id &&
		binary.BigEndian.Uint16(icmp[6:8]) == seq &&
		checkSum(icmp) == 0
}

func runRawICMP(parent context.Context, bridge *packetbridge.Bridge, assigned []netip.Addr, target string) error {
	dst, err := netip.ParseAddr(target)
	if err != nil || !dst.Is4() {
		return fmt.Errorf("-ping requires an IPv4 address (e.g. 100.101.102.2)")
	}
	var src netip.Addr
	for _, addr := range assigned {
		if addr.Is4() {
			src = addr
			break
		}
	}
	if !src.IsValid() {
		return errors.New("Headscale has not assigned an IPv4 address")
	}

	var nonce [4]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return err
	}
	id := binary.BigEndian.Uint16(nonce[:2])
	seq := binary.BigEndian.Uint16(nonce[2:])
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	packet := makeEcho(src, dst, id, seq)
	fmt.Printf("Injecting %d-byte IPv4 ICMP echo %s -> %s via custom TUN...\n", len(packet), src, dst)
	start := time.Now()
	if err := bridge.InjectFromOS(packet); err != nil {
		return fmt.Errorf("packet injection: %w", err)
	}
	for {
		response, err := bridge.NextToOS(ctx)
		if err != nil {
			return fmt.Errorf("no matching ICMP reply (%w); the remote device might block ping", err)
		}
		if matchesEchoReply(response, dst, src, id, seq) {
			fmt.Printf("SUCCESS: Received real ICMP echo reply through custom TUN in %s\n", time.Since(start).Round(time.Millisecond))
			return nil
		}
		fmt.Printf("Other decrypted TUN packet received (%d bytes); awaiting our ICMP reply...\n", len(response))
	}
}
