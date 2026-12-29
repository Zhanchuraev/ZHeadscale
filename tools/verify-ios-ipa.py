"""Verify signing inputs and entry points without installing the IPA."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import struct
import zipfile


APP_ID = "tech.zhanchuraev.headtotailwifi"


def verify_binary(data, required, suffix=""):
    if len(data) < 32:
        raise ValueError("Truncated Mach-O header")
    magic, cpu, _, kind, commands, command_bytes = struct.unpack_from("<6I", data)
    if (magic, cpu, kind) != (0xFEEDFACF, 0x0100000C, 2):
        raise ValueError("Expected an arm64 Mach-O executable")
    offset = 32
    sections = {}
    entry = text_base = symtab = indirect = None
    has_platform = False
    end = offset + command_bytes
    if end > len(data):
        raise ValueError("Truncated Mach-O load commands")
    minimum_size = {0x19: 72, 0x80000028: 24, 0x32: 24, 0x2: 24, 0xB: 80}
    for _ in range(commands):
        if offset + 8 > end:
            raise ValueError("Truncated Mach-O load command")
        command, size = struct.unpack_from("<2I", data, offset)
        if size < minimum_size.get(command, 8) or offset + size > end:
            raise ValueError("Invalid Mach-O load command")
        if command == 0x1D:
            raise ValueError("IPA contains a code signature")
        if command == 0x19 and data[offset + 8:offset + 15] == b"__TEXT\0":
            vmaddr, _, fileoff = struct.unpack_from("<3Q", data, offset + 24)
            text_base = vmaddr - fileoff
            nsects, = struct.unpack_from("<I", data, offset + 64)
            if 72 + 80 * nsects > size:
                raise ValueError("Truncated __TEXT section table")
            for index in range(nsects):
                sec = offset + 72 + index * 80
                name = bytes(data[sec:sec + 16]).split(b"\0", 1)[0]
                length, start = struct.unpack_from("<QI", data, sec + 40)
                flags, first, stride = struct.unpack_from("<3I", data, sec + 64)
                if name in (b"__stubs", b"__swift5_entry", b"__text"):
                    if start + length > len(data) or name in sections:
                        raise ValueError(f"Invalid Mach-O section {name!r}")
                    sections[name] = (start, length, flags, first, stride)
        if command == 0x80000028:
            if entry is not None:
                raise ValueError("Duplicate LC_MAIN")
            entry, = struct.unpack_from("<Q", data, offset + 8)
        if command == 0x32:
            platform, minimum, sdk = struct.unpack_from("<3I", data, offset + 8)
            has_platform = platform == 2 and minimum == 0x1B0100 and sdk == 0x1B0100
        if command == 0x2:
            symtab = struct.unpack_from("<4I", data, offset + 8)
        if command == 0xB:
            indirect = struct.unpack_from("<2I", data, offset + 56)
        offset += size
    if (offset != end or entry is None or not 0 < entry < len(data) or text_base is None
            or not has_platform or symtab is None):
        raise ValueError("Missing or invalid Mach-O entry point, SDK or symbol table")
    symbol_offset, count, string_offset, string_size = symtab
    if symbol_offset + count * 16 > len(data) or string_offset + string_size > len(data):
        raise ValueError("Truncated Mach-O symbol table")
    strings = bytes(data[string_offset:string_offset + string_size])

    def symbol(index):
        if index >= count:
            raise ValueError("Invalid indirect symbol index")
        position, bits, value = struct.unpack_from("<IB3xQ", data, symbol_offset + index * 16)
        terminator = strings.find(b"\0", position)
        if terminator < 0:
            raise ValueError("Invalid Mach-O symbol name")
        return strings[position:terminator], bits, value

    defined = {}
    for index in range(count):
        name, bits, value = symbol(index)
        if (bits & 0xEE) == 0x0E and name in required:
            defined[name] = value
    if missing := set(required) - defined.keys():
        raise ValueError(f"Missing linked symbols: {missing}")
    if b"_main" in required:
        swift_main = defined[b"_main"] - text_base
        start, length, *_ = sections.get(b"__text", (0, 0))
        if not start <= swift_main < start + length:
            raise ValueError("Swift _main is outside __text")
        if not suffix and entry != swift_main:
            raise ValueError("App LC_MAIN does not point to Swift _main")
        if suffix == ".ZHeadscaleWidgets":
            start, length, *_ = sections.get(b"__swift5_entry", (0, 0))
            if length < 4 or start + struct.unpack_from("<i", data, start)[0] != swift_main:
                raise ValueError("WidgetKit __swift5_entry does not reference retained Swift _main")
    if suffix:
        # Resolve the exact stub selected by LC_MAIN. An unrelated import of
        # _NSExtensionMain is insufficient if the linker started Swift directly.
        start, length, flags, first, stride = sections.get(b"__stubs", (0,) * 5)
        delta = entry - start
        if (indirect is None or flags & 0xFF != 0x8 or not stride or delta < 0
                or delta + stride > length or delta % stride):
            raise ValueError(f"{suffix} LC_MAIN does not point to a valid __stubs entry")
        table, entries = indirect
        slot = first + delta // stride
        if slot >= entries or table + 4 * entries > len(data):
            raise ValueError("Invalid LC_DYSYMTAB indirect symbol table")
        symbol_index, = struct.unpack_from("<I", data, table + 4 * slot)
        name, bits, _ = symbol(symbol_index)
        if name != b"_NSExtensionMain" or bits != 0x01:
            raise ValueError(f"{suffix} LC_MAIN does not resolve to imported _NSExtensionMain")


def verify_bundle(ipa, folder, executable, suffix, principal, required):
    info_path = folder / "Info.plist"
    info = plistlib.loads(ipa.read(str(info_path)))
    if (info["CFBundleIdentifier"] != APP_ID + suffix or info["CFBundleExecutable"] != executable or
            "H2TAppGroup" in info or info["MinimumOSVersion"] != "27.2.1" or
            info["CFBundleShortVersionString"] != "0.30.0" or info["CFBundleVersion"] != "44" or
            info["CFBundleDevelopmentRegion"] != "ru"):
        raise ValueError(f"Bundle metadata does not match {folder}")
    if suffix == ".ZHeadscaleWidgets":
        if info.get("UIDeviceFamily") != [1, 2] or info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
            raise ValueError("Invalid WidgetKit device families or supported platforms")
        if info.get("NSExtension") != {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}:
            raise ValueError("Unexpected WidgetKit extension configuration")
    elif principal:
        extension = info["NSExtension"]
        if extension != {"NSExtensionPointIdentifier": "com.apple.networkextension.packet-tunnel",
                         "NSExtensionPrincipalClass": principal}:
            raise ValueError(f"Invalid extension configuration in {folder}")
    elif info.get("CFBundleDisplayName") != "ZHeadscale" or info.get("CFBundleLocalizations") != ["ru"]:
        raise ValueError("Unexpected app name or language")
    if not suffix:
        if (info.get("BGTaskSchedulerPermittedIdentifiers") != ["tech.zhanchuraev.zheadscale.router-refresh", "tech.zhanchuraev.zheadscale.photos"]
                or info.get("UIBackgroundModes") != ["fetch", "processing"] or not info.get("NSPhotoLibraryUsageDescription")):
            raise ValueError("Missing background or photo privacy configuration")
        if (info.get("NSSupportsLiveActivities") is not True or
                info.get("CFBundleURLTypes", [{}])[0].get("CFBundleURLSchemes") != ["zheadscale"]):
            raise ValueError("Live Activities or widget links are missing")
    binary = ipa.getinfo(str(folder / executable))
    if (binary.external_attr >> 16) & 0o111 != 0o111:
        raise ValueError(f"Executable permissions missing for {executable}")
    payload = ipa.read(binary)
    verify_binary(payload, required, suffix)
    if suffix in ("", ".PacketTunnel"):
        module = Path(__file__).resolve().parents[1] / "experiments/tsnet-probe/go.mod"
        versions = re.findall(rb"(?m)^\s*tailscale[.]com v(\d+\.\d+\.\d+)\s*$", module.read_bytes())
        if len(versions) != 1:
            raise ValueError("Missing or ambiguous Tailscale module version")
        expected = versions[0]
        if suffix == ".PacketTunnel":
            linked = set(re.findall(rb"\ndep\ttailscale[.]com\tv([^\t\n]+)", payload))
            if b"\xff Go buildinf:" not in payload or linked != {expected}:
                raise ValueError(f"Tailscale core mismatch: expected {expected}, found {linked}")
            print(f"PacketTunnel: Tailscale {expected.decode('ascii')} verified in Go build info")
        elif "Ядро Tailscale ".encode() + expected + b" " not in payload:
            raise ValueError("App displays an unexpected Tailscale version")
    if suffix == ".ZHeadscaleWidgets" and not all(marker in payload for marker in (
            b"WidgetKit.framework", b"ActivityKit.framework", b"ZHSExitActivity",
            b"ZHSVPNWidget", b"zheadscale://files", b"zheadscale://exit", b"AppIntents.framework")):
        raise ValueError("Missing widget, Live Activity or navigation link")
    if suffix in ("", ".ZHeadscaleWidgets"):
        index = folder / "Metadata.appintents"
        data = json.loads(ipa.read(str(index / "extract.actionsdata")))
        version = json.loads(ipa.read(str(index / "version.json")))
        if not version.get("version"):
            raise ValueError(f"{executable}: missing App Intents version")
        for command in ("Start", "Pause", "Resume", "Stop", "Connect", "Disconnect", "Refresh", "RouterNext", "RouterFilter", "RoutesPause", "RoutesResume", "ListPause", "ListResume"):
            name = f"ZHS{command}Intent"
            action = data["actions"][name]
            perform = b"_$s" + action["mangledTypeName"].encode("ascii") + b"7perform"
            if (perform not in payload or action["supportedModes"] != 1
                    or action["openAppWhenRun"] or action["isDiscoverable"]
                    or action["parameters"] or action["identifier"] != name or
                    action["systemProtocols"] != ["com.apple.link.systemProtocol.SessionStarting"]):
                raise ValueError(f"{executable}: incorrect control {name}")
            for mapping in ("mangledTypeNameByBundleIdentifier", "mangledTypeNameByBundleIdentifierV2"):
                types = action[mapping]
                if (set(types) != {APP_ID, APP_ID + ".ZHeadscaleWidgets"} or
                        types[info["CFBundleIdentifier"]] != action["mangledTypeName"]):
                    raise ValueError(f"{executable}: wrong target for {name}")
        print(f"{executable}: 7 background controls verified")
    print(f"{info['CFBundleIdentifier']} · ARM64 · unsigned · {binary.file_size:,} bytes")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("ipa", type=Path)
    args = parser.parse_args()
    with zipfile.ZipFile(args.ipa) as ipa:
        if ipa.testzip() is not None:
            raise ValueError("ZIP CRC check failed")
        names = ipa.namelist()
        if len(set(names)) != len(names):
            raise ValueError("Duplicate archive entry")
        for name in names:
            parts = PurePosixPath(name).parts
            if name.startswith("/") or ".." in parts or "_CodeSignature" in parts or "embedded.mobileprovision" in parts:
                raise ValueError(f"Unexpected archive entry: {name}")
        app = PurePosixPath("Payload/ZHeadscale.app")
        icon = ipa.read(str(app / "AppIcon.png"))
        master = Path(__file__).resolve().parents[1] / "experiments/tsnet-probe/ios-stageb/Host/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
        if icon != master.read_bytes() or struct.unpack(">IIBB", icon[16:26]) != (1024, 1024, 8, 2):
            raise ValueError("Unexpected app icon or format (expected opaque 1024px RGB PNG)")
        plugins = {p.split("/")[3] for p in names if p.startswith(str(app / "PlugIns") + "/") and len(p.split("/")) > 3 and p.split("/")[3]}
        if plugins != {"PacketTunnel.appex", "ZHeadscaleWidgets.appex"}:
            raise ValueError(f"Unexpected extensions: {plugins}")
        verify_bundle(ipa, app, "ZHeadscale", "", None, [b"_main"])
        verify_bundle(ipa, app / "PlugIns/ZHeadscaleWidgets.appex", "ZHeadscaleWidgets",
                      ".ZHeadscaleWidgets", None, [b"_main"])
        verify_bundle(ipa, app / "PlugIns/PacketTunnel.appex", "PacketTunnel", ".PacketTunnel",
                      "H2TWiFiPacketTunnelProvider",
                      [b"_OBJC_CLASS_$_H2TWiFiPacketTunnelProvider", b"_H2TManageJSON", b"_H2TSuspendGateway", b"_H2TStartAsync"])
    print(f"SHA256 {hashlib.sha256(args.ipa.read_bytes()).hexdigest()}")


if __name__ == "__main__":
    main()
