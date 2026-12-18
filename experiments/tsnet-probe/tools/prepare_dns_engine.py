#!/usr/bin/env python3
"""Build an isolated pinned engine copy without modifying Go's module cache."""
import hashlib
import os
import json
from pathlib import Path
import subprocess
import shutil
import tempfile
import stat
import sys

# Verify the public upstream modules before applying our two app-specific
# integrations (Headscale DNS fallback and scoped subnet forwarding).
def pinned_module(name, version, checksum):
    info = json.loads(subprocess.check_output(['go', 'mod', 'download', '-json', name]))
    if (info.get('Path'), info.get('Version'), info.get('Sum')) != (name, version, checksum):
        raise SystemExit(f'Unexpected module version or checksum: {name}')
    return info

module = pinned_module('tailscale.com', 'v1.106.6', 'h1:B74p2QKw74hoeP8ZMTW33+xxdfD81ZA6IQrC5pWStM4=')
pinned_module('github.com/tailscale/wireguard-go', 'v0.0.0-20261204003109-5d2f71d36889',
              'h1:+09PwX5hiw7SSqiZfQ186I4e/UGLeml0ocuyd1F84xQ=')
if (Path(module['Dir']) / 'VERSION.txt').read_text().strip() != module['Version'][1:]:
    raise SystemExit('Tailscale VERSION.txt differs from the module pin')
for name, expected in {
    'tsnet/tsnet.go': 'c9882b4de500a16bb1b4df7318185336a006114c759ef67d44b8b2a10af03613',
    'wgengine/netstack/netstack.go': '3bab30512626b9fc6bec7c798aa3123725ddecc08bebd5f8370986c0df2f3635',
}.items():
    if hashlib.sha256((Path(module['Dir']) / name).read_bytes()).hexdigest() != expected:
        raise SystemExit(f'Unexpected source file: {name}')
source = Path(module['Dir']) / 'ipn/ipnlocal/node_backend.go'
original = source.read_bytes()
if hashlib.sha256(original).hexdigest() != 'eb3f8571649664163334a8370814501e2865724a36a97af387a09891cf8a9833':
    raise SystemExit('Unexpected Tailscale source: DNS compatibility fix requires review')
anchor = '\t\taddDefault(nm.DNS.FallbackResolvers)'
replacement = '''\t\t// Head to Tail: Headscale can advertise an exit node without a peerAPI
\t\t// DNS proxy and omit fallback resolvers. Retain control-provided DNS
\t\t// when present; supply the app's public fallback only when absent.
\t\tfallback := nm.DNS.FallbackResolvers
\t\tif len(fallback) == 0 {
\t\t\tfallback = []*dnstype.Resolver{{Addr: "1.1.1.1"}, {Addr: "1.0.0.1"}}
\t\t}
\t\taddDefault(fallback)'''
text = original.decode()
if text.count(anchor) != 1:
    raise SystemExit('DNS compatibility anchor changed')
out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
engine = Path(tempfile.mkdtemp(prefix='tailscale-', dir=out))
shutil.copytree(module['Dir'], engine, dirs_exist_ok=True)
for directory in [engine, *[p for p in engine.rglob('*') if p.is_dir()]]:
    directory.chmod(directory.stat().st_mode | stat.S_IWUSR)
patched = engine / 'ipn/ipnlocal/node_backend.go'
patched.chmod(0o644)
patched.write_text(text.replace(anchor, replacement))
# Some Headscale peers advertise DNS capability without a reachable peerAPI
# service. Do not turn an empty service base into a relative /dns-query URL.
local = engine / 'ipn/ipnlocal/local.go'
local_bytes = local.read_bytes()
if hashlib.sha256(local_bytes).hexdigest() != '10e67c2d21d457fb24fc95f70a6da49c839f020ef03c22517592f5882ef15ee7':
    raise SystemExit('Unexpected Tailscale local.go: DNS fix requires review')
old = '\t\t\treturn peerAPIBase(nm, p) + "/dns-query", true'
new = '\t\t\tif base := peerAPIBase(nm, p); base != "" {\n\t\t\t\treturn base + "/dns-query", true\n\t\t\t}'
local_text = local_bytes.decode()
if local_text.count(old) != 1:
    raise SystemExit('Peer DNS compatibility anchor changed')
local.chmod(0o644)
local.write_text(local_text.replace(old, new))

def patch_engine_file(relative_path, replacements):
    path = engine / relative_path
    content = path.read_text(encoding='utf-8')
    for before, after in replacements:
        if content.count(before) != 1:
            raise SystemExit(f'Embedded engine anchor changed in {relative_path}: {before[:70]!r}')
        content = content.replace(before, after)
    path.chmod(0o644)
    path.write_text(content, encoding='utf-8')


# Attach split DNS only inside this pinned build. Tailscale handles
# unmatched questions and its standard TCP and UDP DNS transports.
manager = engine / 'net/dns/manager.go'
if hashlib.sha256(manager.read_bytes()).hexdigest() != '1bb4e1e72fd5a1ce79f49b89a3af3cc6fe17a82c4eecd295432fd8379bc1feec':
    raise SystemExit('Tailscale DNS manager changed')
patch_engine_file('net/dns/manager.go', [
    ('func (m *Manager) Query(ctx context.Context,', 'var ZHSQuery func(context.Context, []byte) ([]byte, bool)\n\nfunc (m *Manager) Query(ctx context.Context,'),
    ('\tres, err := m.resolver.Query(ctx, bs, family, from)', '\tif ZHSQuery != nil { if reply, ok := ZHSQuery(ctx, bs); ok { return reply, nil } }\n\tres, err := m.resolver.Query(ctx, bs, family, from)'),
])

# The custom iOS TUN normally sends subnet packets to the host's network
# stack. Install a per-instance gate so only the selected subnet is proxied.
patch_engine_file('tsnet/tsnet.go', [
    ('\n\tControlURL string\n', '''
\tControlURL string

\t// SubnetForwardingAllowed enables userspace subnet forwarding with a
\t// caller-owned TUN. It decides which non-local destinations may be proxied.
\tSubnetForwardingAllowed func(netip.Addr) bool
'''),
    ('\n\tns.GetTCPHandlerForFlow = s.getTCPHandlerForFlow', '''
\tif s.Tun != nil && s.SubnetForwardingAllowed != nil {
\t\tns.ProcessSubnets = true
\t\tns.SubnetForwardingAllowed = s.SubnetForwardingAllowed
\t}
\tns.GetTCPHandlerForFlow = s.getTCPHandlerForFlow'''),
    ('\nfunc (s *Server) getTCPHandlerForFlow(', '''
func (s *Server) forwardSubnetDestination(dst netip.Addr) bool {
\tif s.SubnetForwardingAllowed == nil || !s.SubnetForwardingAllowed(dst) {
\t\treturn false
\t}
\tip4, ip6 := s.TailscaleIPs()
\treturn dst != ip4 && dst != ip6
}

func (s *Server) getTCPHandlerForFlow('''),
    ('\n\t\treturn nil, true // don\'t handle, don\'t forward to localhost\n\t}\n\treturn ln.handle, true', '''
\t\treturn nil, !s.forwardSubnetDestination(dst.Addr())
\t}
\treturn ln.handle, true'''),
    ('\n\t\treturn nil, true // don\'t handle, don\'t forward to localhost\n\t}\n\treturn func(c nettype.ConnPacketConn)', '''
\t\treturn nil, !s.forwardSubnetDestination(dst.Addr())
\t}
\treturn func(c nettype.ConnPacketConn)'''),
])
patch_engine_file('wgengine/netstack/netstack.go', [
    ('\n\tProcessSubnets bool\n', '''
\tProcessSubnets bool

\t// SubnetForwardingAllowed optionally narrows forwarded destinations.
\tSubnetForwardingAllowed func(netip.Addr) bool
'''),
    ('\n\tif !ns.shouldProcessInbound(p, t) {', '''
\tdst := p.Dst.Addr()
\tif ns.SubnetForwardingAllowed != nil && !ns.isLocalIP(dst) &&
\t\t!ns.isVIPServiceIP(dst) && !ns.SubnetForwardingAllowed(dst) {
\t\treturn filter.DropSilently, gro
\t}

\tif !ns.shouldProcessInbound(p, t) {'''),
])
test = Path(__file__).resolve().with_name('dns_fallback_test.go.txt')
test_text = test.read_text(encoding='utf-8')
if test_text.count('t.Logf, "ios")') != 2:
    raise SystemExit('Adjust DNS compatibility test for the new extraRoutes argument')
patched.with_name('headtotail_dns_test.go').write_text(
    test_text.replace('t.Logf, "ios")', 't.Logf, "ios", nil)'), encoding='utf-8')
root = Path(__file__).resolve().parent.parent
mod = out / 'headtotail.mod'
shutil.copyfile(root / 'go.mod', mod)
shutil.copyfile(root / 'go.sum', mod.with_suffix('.sum'))
subprocess.check_call(['go', 'mod', 'edit', '-modfile='+str(mod),
    '-replace=tailscale.com=./'+os.path.relpath(engine, root),
    '-replace=headtotail.dev/stagea=../..'])
print(mod)
