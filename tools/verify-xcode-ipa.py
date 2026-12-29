#!/usr/bin/env python3
"""Check the unsigned Xcode product before distribution, without signing credentials."""
from pathlib import Path, PurePosixPath
import plistlib
import struct
import sys
import zipfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def check_macho(data, name):
    require(len(data) >= 32, name)
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", data)
    require((magic, cpu, kind) == (0xfeedfacf, 0x0100000c, 2), f"Expected arm64 executable: {name}")
    offset = 32
    ios = False
    for _ in range(count):
        command, length = struct.unpack_from("<II", data, offset)
        require(length >= 8 and offset + length <= len(data), "Invalid load command")
        if command == 0x32:
            ios = struct.unpack_from("<I", data, offset + 8)[0] == 2
        require(command != 0x1d, f"Unexpected code signature: {name}")
        offset += length
    require(ios and offset == size + 32, f"Not an iOS device build: {name}")


def verify(path):
    base = "Payload/HeadToTail.app/"
    app_id = "tech.zhanchuraev.headtotailwifi"
    targets = [
        ("", "", None),
        ("PlugIns/PacketTunnel.appex/", ".PacketTunnel", "com.apple.networkextension.packet-tunnel"),
        ("PlugIns/ZHeadscaleWidgets.appex/", ".ZHeadscaleWidgets", "com.apple.widgetkit-extension"),
    ]
    with zipfile.ZipFile(path) as ipa:
        members = set(ipa.namelist())
        require(len(members) == len(ipa.namelist()) and ipa.testzip() is None, "Damaged IPA")
        for item in members:
            require(item.startswith("Payload/") and ".." not in PurePosixPath(item).parts, item)
            require(not any(s in item for s in ("_CodeSignature/", ".mobileprovision", ".p12", ".p8", ".pem", ".key", ".env")), item)
        require({f.split("/")[3] for f in members if f.startswith(base+"PlugIns/") and len(f.split("/"))>4}
                == {"PacketTunnel.appex", "ZHeadscaleWidgets.appex"}, "Wrong extension set")
        for folder, suffix, point in targets:
            sub = base + folder
            info = plistlib.loads(ipa.read(sub + "Info.plist"))
            require(info["CFBundleIdentifier"] == app_id + suffix, sub)
            require((info["CFBundleShortVersionString"], info["CFBundleVersion"]) == ("0.30.0", "44"), sub)
            require(info.get("UIDeviceFamily") == [1, 2], "iPhone/iPad family mismatch")
            require(info["MinimumOSVersion"] == "27.2.1", "Unexpected minimum OS")
            require("ZHeadscalePersonalServer" not in info, "Personal server preset")
            if point:
                require(info["NSExtension"]["NSExtensionPointIdentifier"] == point, sub)
            else:
                require("UILaunchScreen" in info and len(info.get("UISupportedInterfaceOrientations~ipad", [])) == 4,
                        "iPad launch screen or rotation missing")
                require(info["CFBundleDisplayName"] == "ZHeadscale", sub)
                require(info.get("BGTaskSchedulerPermittedIdentifiers") == ["tech.zhanchuraev.zheadscale.router-refresh", "tech.zhanchuraev.zheadscale.photos"]
                        and info.get("UIBackgroundModes") == ["fetch", "processing"] and bool(info.get("NSPhotoLibraryUsageDescription")), "Missing background or photo privacy configuration")
                require(info["NSSupportsLiveActivities"] and sub + "Assets.car" in members, sub)
            name = info["CFBundleExecutable"]
            require(PurePosixPath(name).name == name, sub)
            data = ipa.read(sub + name)
            check_macho(data, name)
            if suffix != ".PacketTunnel":
                metadata = ipa.read(sub + "Metadata.appintents/extract.actionsdata")
                for command in ("Connect", "Disconnect", "Start", "Pause", "Resume", "Stop",
                                "Refresh", "RouterNext", "RouterFilter", "RoutesPause", "RoutesResume", "ListPause", "ListResume"):
                    intent = f"ZHS{command}Intent"
                    require(intent.encode("ascii") in metadata, f"{name}: missing {intent}")
            if suffix == ".PacketTunnel":
                require(b"\xff Go buildinf:" in data and b"tailscale.com\tv1.106.6" in data, "Tailscale engine mismatch")
            print("Verified", name, info["CFBundleShortVersionString"], info["CFBundleVersion"])
        for notice in ("LICENSE", "Tailscale-BSD-3-Clause.txt", "Tailscale-PATENTS.txt", "wireguard-go-LICENSE.txt"):
            require(len(ipa.read(base + "Notices/" + notice)) > 0, notice)


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
