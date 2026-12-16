#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
module="$root/experiments/tsnet-probe"
project="$module/ios-stageb"
build="$root/.ios-build"
mode="${1:-all}"

: "${IOS_SDKROOT:?Set IOS_SDKROOT to the installed iPhoneOS SDK}"
mkdir -p "$build" "$module/build/ios-arm64"

cat > "$build/clang-ios" <<'CLANG'
#!/usr/bin/env bash
exec clang -target arm64-apple-ios27.1 -isysroot "$IOS_SDKROOT" -Qunused-arguments -fuse-ld=lld "$@"
CLANG
chmod +x "$build/clang-ios"

if [[ "$mode" != swift ]]; then
    (cd "$root" && go test -count=1 -p=2 ./...)
    cd "$module"
    go mod download
    modfile="$(python3 tools/prepare_dns_engine.py "$build")"
    gofmt -w wifi_gateway.go ios_management.go ios_native_bridge.go
    CGO_ENABLED=1 CC=clang go test -count=1 -p=2 -modfile="$modfile" ./...
    CGO_ENABLED=1 CC=clang go test -count=1 -p=2 -modfile="$modfile" tailscale.com/ipn/ipnlocal -run '^TestHeadToTail'
    if [[ "${H2T_TEST_FORWARDING:-0}" == 1 ]]; then
        CGO_ENABLED=1 CC=clang go test -p=2 -mod=mod -modfile="$modfile" -tags wifiintegration,taildropintegration -c -o "$build/wifi-forwarding.test" .
    fi
    GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$build/clang-ios" \
        go build -p=2 -trimpath -modfile="$modfile" -buildmode=c-archive \
        -o build/ios-arm64/libheadtotail.a .
    llvm-nm --defined-only build/ios-arm64/libheadtotail.a | grep -E ' _H2T(StartAsync|ManageJSON|SuspendGateway)$'
    if [[ "$mode" == go ]]; then exit 0; fi
fi

cd "$project"
swiftc Host/DeviceDirectory.swift Tests/DeviceDirectoryTests.swift -o "$build/directory-tests"
"$build/directory-tests"
swiftc Host/HeadscaleAdminAPI.swift Tests/HeadscaleAdminAPITests.swift -o "$build/admin-tests"
"$build/admin-tests"
swiftc PacketTunnel/RecoveryPolicy.swift Tests/RecoveryPolicyTests.swift -o "$build/recovery-tests"
"$build/recovery-tests"
swiftc Host/ConnectivityProbe.swift Tests/ConnectivityProbeTests.swift -o "$build/connectivity-tests"
"$build/connectivity-tests"
swiftc Shared/ZHSWidgetState.swift Shared/ZHSControls.swift Tests/WidgetStateTests.swift -o "$build/widget-tests"
"$build/widget-tests"
swiftc PacketTunnel/HeadscaleServer.swift Tests/HeadscaleServerTests.swift -o "$build/headscale-server-tests"
"$build/headscale-server-tests"
swiftc PacketTunnel/ExitNodePolicy.swift Tests/ExitNodePolicyTests.swift -o "$build/profile-tests"
"$build/profile-tests"
swiftc PacketTunnel/ExitNodePolicy.swift PacketTunnel/VPNConfiguration.swift Tests/VPNConfigurationTests.swift -o "$build/vpn-configuration-tests"
"$build/vpn-configuration-tests"
python3 "$root/tools/prepare-ios-linux.py" "$project" "$module/build/ios-arm64"
xtool dev build -c release --ipa
python3 "$root/tools/intent-index/test_index.py" -v
python3 "$root/tools/index-widget-intents.py" "$project"
bash "$root/tools/link-ios-widget.sh"
