"""Prepare the iOS app and extension bundles for an unsigned xtool build."""

import os
from pathlib import Path
import plistlib
import shutil
import sys


project = Path(sys.argv[1]).resolve()
archive = Path(sys.argv[2]).resolve()
root = Path(__file__).resolve().parents[1]
app_id = "tech.zhanchuraev.headtotailwifi"
support = project / "BuildSupport"
bridge = support / "GoTunnelBridge"
headers = bridge / "include"
headers.mkdir(parents=True, exist_ok=True)
shutil.copyfile(archive / "libheadtotail.h", headers / "GoTunnelBridge.h")
(bridge / "GoTunnelBridge.c").write_text('#include "GoTunnelBridge.h"\n')
shutil.copyfile(project / "PacketTunnel/ExitNodePolicy.swift", project / "Host/ExitNodePolicy.swift")
shutil.copyfile(project / "PacketTunnel/HeadscaleServer.swift", project / "Host/HeadscaleServer.swift")
shutil.copyfile(project / "PacketTunnel/VPNConfiguration.swift", project / "Host/VPNConfiguration.swift")
shutil.copyfile(project / "PacketTunnel/VPNStartup.swift", project / "Host/VPNStartup.swift")
for folder in ("Host", "Widgets", "PacketTunnel"):
    shutil.copyfile(project / "Shared/ZHSWidgetState.swift", project / folder / "ZHSWidgetState.swift")
for folder in ("Host", "Widgets"):
    shutil.copyfile(project / "Shared/ZHSControls.swift", project / folder / "ZHSControls.swift")
licenses = project / "Host/Notices"
licenses.mkdir(exist_ok=True)
shutil.copyfile(root / "LICENSE", licenses / "Head-to-Tail-License.txt")
shutil.copytree(root / "licenses", licenses / "ThirdParty", dirs_exist_ok=True)

for folder, product, bundle in (
    ("Host", "ZHeadscale", app_id),
    ("Widgets", "ZHeadscaleWidgets", f"{app_id}.ZHeadscaleWidgets"),
    ("PacketTunnel", "PacketTunnel", f"{app_id}.PacketTunnel"),
):
    source = project / folder / "Info.plist"
    info = plistlib.loads(source.read_bytes())
    info.update(MinimumOSVersion="27.2.1", CFBundleName=product, CFBundleExecutable=product, CFBundleIdentifier=bundle,
                CFBundleShortVersionString="0.18.1", CFBundleVersion="31",
                CFBundleDevelopmentRegion="ru", CFBundleLocalizations=["ru"])
    info.update(CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1, 2])
    if folder == "Host":
        info["CFBundleDisplayName"] = "ZHeadscale"
        info["CFBundleURLTypes"][0]["CFBundleURLName"] = app_id + ".widget"
        info["NSLocalNetworkUsageDescription"] = "ZHeadscale подключается к выбранным устройствам по Wi-Fi или Ethernet для передачи трафика VPN и диагностики."
        if personal_server := os.getenv("ZHEADSCALE_PERSONAL_SERVER"):
            info["ZHeadscalePersonalServer"] = personal_server
    (support / f"{product}-Info.plist").write_bytes(plistlib.dumps(info))
    template = "HeadToTail.entitlements" if folder == "Host" else f"{product}.entitlements"
    entitlements = plistlib.loads((project / folder / template).read_bytes())
    (support / f"{product}.entitlements").write_bytes(plistlib.dumps(entitlements))

manifest = """// swift-tools-version: 6.0
import PackageDescription
import Foundation

let sdkVersion = "27.1"
let linker: [LinkerSetting] = [.unsafeFlags([
    "-Xlinker", "-headerpad", "-Xlinker", "1000", "-Xlinker", "-no_adhoc_codesign",
    "-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "27.1", "-Xlinker", sdkVersion
])]
let archive = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("build/ios-arm64").path

let package = Package(
    name: "ZHeadscale",
    defaultLocalization: "ru",
    platforms: [.iOS("27.1")],
    products: [
        .library(name: "ZHeadscale", targets: ["ZHeadscale"]),
        .library(name: "ZHeadscaleWidgets", targets: ["ZHeadscaleWidgets"]),
        .library(name: "PacketTunnel", targets: ["PacketTunnel"])
    ],
    targets: [
        .target(name: "ZHeadscale", path: "Host",
                exclude: ["Info.plist", "HeadToTail.entitlements", "Assets.xcassets"],
                resources: [.copy("Notices")], linkerSettings: linker),
        .target(name: "ZHeadscaleWidgets", path: "Widgets",
                exclude: ["Info.plist", "ZHeadscaleWidgets.entitlements"],
                swiftSettings: [.define("ZHS_WIDGET"), .unsafeFlags(["-application-extension"])],
                // xtool enters through Foundation. Keep the Swift WidgetBundle as well.
                linkerSettings: linker + [.unsafeFlags(["-Xlinker", "-u", "-Xlinker", "_main",
                                                        "-Xlinker", "-application_extension"])]),
        .target(name: "GoTunnelBridge", path: "BuildSupport/GoTunnelBridge"),
        .target(name: "PacketTunnel", dependencies: ["GoTunnelBridge"], path: "PacketTunnel",
                exclude: ["Info.plist", "PacketTunnel.entitlements", "GoBridge.h"],
                linkerSettings: linker + [
                    .unsafeFlags(["-L", archive, "-Xlinker", "-application_extension",
                                  "-Xlinker", "-u", "-Xlinker", "_OBJC_CLASS_$_H2TWiFiPacketTunnelProvider"]),
                    .linkedLibrary("headtotail"),
                    .linkedFramework("CoreFoundation"), .linkedFramework("Security"),
                    .linkedFramework("SystemConfiguration"), .linkedFramework("Network")
                ])
    ],
    swiftLanguageModes: [.v5]
)
"""
expected_archive = project.parent / "build/ios-arm64"
if not os.path.samefile(archive, expected_archive):
    raise SystemExit("Unexpected Go archive location")
(project / "Package.swift").write_text(manifest)
(project / "xtool.yml").write_text(f"""version: 1
bundleID: {app_id}
product: ZHeadscale
infoPath: BuildSupport/ZHeadscale-Info.plist
iconPath: Host/Assets.xcassets/AppIcon.appiconset/AppIcon.png
skipLSP: true
extensions:
  - product: ZHeadscaleWidgets
    bundleID: {app_id}.ZHeadscaleWidgets
    infoPath: BuildSupport/ZHeadscaleWidgets-Info.plist
  - product: PacketTunnel
    bundleID: {app_id}.PacketTunnel
    infoPath: BuildSupport/PacketTunnel-Info.plist
""")
