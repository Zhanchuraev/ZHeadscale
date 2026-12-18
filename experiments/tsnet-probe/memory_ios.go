//go:build ios

package main

import "runtime/debug"

// Leave room for Swift, NetworkExtension, native stacks and packet buffers.
// This is a soft target for the Go runtime only. Never loosen a tighter one.
func init() {
	const target = 26 << 20
	if debug.SetMemoryLimit(-1) > target {
		debug.SetMemoryLimit(target)
	}
}
