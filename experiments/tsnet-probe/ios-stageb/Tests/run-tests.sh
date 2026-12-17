#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
TMP="$(mktemp -d /private/tmp/h2t-tests.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
(cd "$REPO" && go test -race ./...)
(cd "$ROOT" && python3 tools/prepare_dns_engine.py "$TMP")
(cd "$ROOT" && go test -race -modfile="$TMP/headtotail.mod" ./...)
(cd "$ROOT" && go test -modfile="$TMP/headtotail.mod" tailscale.com/ipn/ipnlocal -run '^TestHeadToTail' -count=1)
TESTS="$ROOT/ios-stageb/Tests"
HOST="$ROOT/ios-stageb/Host"
TUNNEL="$ROOT/ios-stageb/PacketTunnel"
xcrun swiftc "$ROOT/ios-stageb/Shared/ZHSWidgetState.swift" "$ROOT/ios-stageb/Shared/ZHSControls.swift" "$TESTS/WidgetStateTests.swift" -o "$TMP/widget-tests"
"$TMP/widget-tests"
xcrun swiftc "$HOST/DeviceDirectory.swift" "$TESTS/DeviceDirectoryTests.swift" -o "$TMP/directory-tests"
"$TMP/directory-tests"
xcrun swiftc "$TUNNEL/RecoveryPolicy.swift" "$TESTS/RecoveryPolicyTests.swift" -o "$TMP/recovery-tests"
"$TMP/recovery-tests"
xcrun swiftc "$TUNNEL/ExitNodePolicy.swift" "$TESTS/ExitNodePolicyTests.swift" -o "$TMP/policy-tests"
"$TMP/policy-tests"
xcrun swiftc "$TUNNEL/ExitNodePolicy.swift" "$TUNNEL/VPNConfiguration.swift" "$HOST/RouteCatalog.swift" "$TESTS/VPNConfigurationTests.swift" -o "$TMP/vpn-configuration-tests"
"$TMP/vpn-configuration-tests"
xcrun swiftc "$TUNNEL/VPNStartup.swift" "$TESTS/VPNStartupTests.swift" -o "$TMP/vpn-startup-tests"
"$TMP/vpn-startup-tests"
xcrun swiftc "$TUNNEL/ExitNodePolicy.swift" "$TUNNEL/VPNConfiguration.swift" "$TUNNEL/TunnelNetworkSettings.swift" "$TESTS/TunnelNetworkSettingsTests.swift" -o "$TMP/dns-tests"
"$TMP/dns-tests"
xcrun swiftc "$HOST/ConnectivityProbe.swift" "$TESTS/ConnectivityProbeTests.swift" -o "$TMP/connectivity-tests"
"$TMP/connectivity-tests"
xcrun swiftc "$HOST/HeadscaleAdminAPI.swift" "$HOST/AdminCredentials.swift" "$TESTS/HeadscaleAdminAPITests.swift" -o "$TMP/admin-tests"
"$TMP/admin-tests"
xcrun swiftc -parse-as-library -emit-module -module-name HeadscaleAdminCore \
 "$HOST/HeadscaleAdminAPI.swift" "$HOST/AdminCredentials.swift" "$HOST/AdminStore.swift" \
 -emit-module-path "$TMP/HeadscaleAdminCore.swiftmodule"
xcrun swiftc "$TUNNEL/HeadscaleServer.swift" "$TESTS/HeadscaleServerTests.swift" -o "$TMP/server-tests"
"$TMP/server-tests"
echo 'All automated checks passed. Physical device/network validation is separate.'
