#!/bin/bash
set -euo pipefail

unset ZHEADSCALE_PERSONAL_SERVER
export COPYFILE_DISABLE=1
root="$(cd "$(dirname "$0")/.." && pwd)"
module="$root/experiments/tsnet-probe"
project="$module/ios-stageb"
work="$(mktemp -d "$module/.ios-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# The optional standard Mac runner ships an older SDK. The minimum installation
# version is enforced for all three products after packing and by the verifier.
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
case "$sdk_version" in
    27.*) export ZHS_BUILD_TARGET=27.1 ;;
    26.*) export ZHS_BUILD_TARGET=26.0 ;;
    *) echo "Unsupported iOS SDK: $sdk_version" >&2; exit 1 ;;
esac
cat > "$work/clang-ios" <<'CLANG'
#!/bin/bash
exec "$(xcrun --sdk iphoneos --find clang)" -arch arm64 \
    -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -miphoneos-version-min="$ZHS_BUILD_TARGET" "$@"
CLANG
chmod +x "$work/clang-ios"
mkdir -p "$module/build/ios-arm64" "$project/dist"
(
    cd "$module"
    python3 tools/prepare_dns_engine.py "$work"
    engines=("$work"/tailscale-*)
    engine="${engines[0]#"$module"/}"
    # Go's build info records replacements. Keep them relative to this module.
    go mod edit -modfile="$work/headtotail.mod" \
        -replace="tailscale.com=./$engine" -replace="headtotail.dev/stagea=../.."
    GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$work/clang-ios" \
        go build -trimpath -modfile="$work/headtotail.mod" -buildmode=c-archive \
        -o build/ios-arm64/libheadtotail.a .
)
xcrun xcodebuild -project "$project/HeadToTail.xcodeproj" -scheme HeadToTail \
    -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$project/DerivedData" IPHONEOS_DEPLOYMENT_TARGET="$ZHS_BUILD_TARGET" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" LD_AD_HOC_CODE_SIGNING_ALLOWED=NO build

app="$project/DerivedData/Build/Products/Release-iphoneos/HeadToTail.app"
mkdir "$work/Payload"
ditto "$app" "$work/Payload/HeadToTail.app"
# The binary targets the SDK available on the build host. Raise the
# installation floor on all three unsigned bundles, as for the Linux build.
for bundle in "$work/Payload/HeadToTail.app" "$work/Payload/HeadToTail.app/PlugIns/"*.appex; do
    /usr/bin/plutil -replace MinimumOSVersion -string 27.2.1 "$bundle/Info.plist"
done
# Remove local debug paths from the binaries that ship in the unsigned archive.
xcrun strip -S "$work/Payload/HeadToTail.app/HeadToTail"
xcrun strip -S "$work/Payload/HeadToTail.app/PlugIns/PacketTunnel.appex/PacketTunnel"
xcrun strip -S "$work/Payload/HeadToTail.app/PlugIns/ZHeadscaleWidgets.appex/ZHeadscaleWidgets"
notices="$work/Payload/HeadToTail.app/Notices"
mkdir -p "$notices"
cp "$root/LICENSE" "$root"/licenses/*.txt "$notices/"
output="$project/dist/ZHeadscale-0.22.1-unsigned.ipa"
(cd "$work" && ditto -c -k --norsrc --keepParent Payload "$work/product.ipa")
python3 "$root/tools/verify-xcode-ipa.py" "$work/product.ipa"
mv "$work/product.ipa" "$output"
(cd "$project/dist" && shasum -a 256 "$(basename "$output")" > "$(basename "$output").sha256")
printf '%s\n' "$output"
