#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Add compiler-derived WidgetKit actions to a fresh, unsigned xtool IPA.

Run after xtool dev build and before IPA verification. See intent-index/PROVENANCE.md.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import tempfile
import zipfile


GEN = runpy.run_path(str(Path(__file__).parent / "intent-index/appintents-metadata.py"))
APP = "Payload/ZHeadscale.app"
BUNDLES = {"ZHeadscale": APP, "ZHeadscaleWidgets": APP + "/PlugIns/ZHeadscaleWidgets.appex"}
INTENTS = {f"ZHS{name}Intent" for name in ("Start", "Pause", "Resume", "Stop", "Connect", "Disconnect", "Refresh", "RouterNext", "RouterFilter", "RoutesPause", "RoutesResume", "ListPause", "ListResume")}
LIVE = "AppIntents.LiveActivityIntent"


def collect(project, module):
    directory = (project / ".build/out/Intermediates.noindex/ZHeadscale.build/Release-iphoneos"
                 / f"{module}-t.build/Objects-normal/arm64")
    primary = directory / f"{module}-primary.swiftconstvalues"
    files = [primary] if primary.is_file() else sorted(directory.glob("*.swiftconstvalues"))
    if not files:
        raise ValueError(f"{module}: Release build has no .swiftconstvalues")
    entries = {}
    for path in files:
        for record in json.loads(path.read_text(encoding="utf-8")):
            prefix, _, name = record.get("typeName", "").rpartition(".")
            if prefix != module or name not in INTENTS:
                continue  # The host also contains unrelated Siri intents with parameters.
            if name in entries and record != entries[name]:
                raise ValueError(f"{module}: conflicting compiler records for {name}")
            if LIVE not in record["conformances"]:
                raise ValueError(f"{name} must conform to LiveActivityIntent")
            if GEN["prop"](record, "authenticationPolicy") is not None:
                raise ValueError(f"{name}: explicit authentication policies require native indexing")
            if not re.fullmatch(r"[a-zA-Z0-9_]+", record["mangledTypeName"]):
                raise ValueError(f"{name}: unexpected Swift symbol")
            entries[name] = record
    if missing := INTENTS - entries.keys():
        raise ValueError(f"{module}: missing compiler records for {', '.join(sorted(missing))}")
    return entries


def render(project, archive):
    ids, records = {}, {}
    for module, bundle in BUNDLES.items():
        info = plistlib.loads(archive.read(bundle + "/Info.plist"))
        if info["CFBundleExecutable"] != module:
            raise ValueError(f"Unexpected executable for {module}")
        ids[module] = info["CFBundleIdentifier"]
        records[module] = collect(project, module)
    if ids["ZHeadscaleWidgets"] != ids["ZHeadscale"] + ".ZHeadscaleWidgets":
        raise ValueError("Unexpected widget bundle ID")
    symbols = {
        name: {ids[module]: records[module][name]["mangledTypeName"] for module in BUNDLES}
        for name in INTENTS
    }
    output = {}
    for module, bundle in BUNDLES.items():
        # Some compilers omit inherited AppIntent from the direct conformances.
        entries = []
        for record in records[module].values():
            if "AppIntents.AppIntent" not in record["conformances"]:
                record = dict(record, conformances=record["conformances"] + ["AppIntents.AppIntent"])
            entries.append(record)
        index = GEN["render"](entries)
        payload = json.loads(index["extract.actionsdata"])
        for name in INTENTS:
            action = payload["actions"][name]
            if (action["isDiscoverable"] or action["openAppWhenRun"] or action["parameters"]
                    or action["systemProtocols"] != [GEN["SYSTEM_PROTOCOLS"][LIVE]]
                    or len(set(symbols[name].values())) != 2):
                raise ValueError(f"{module}.{name} must be a private background action in both modules")
            action["mangledTypeNameByBundleIdentifier"] = symbols[name]
            action["mangledTypeNameByBundleIdentifierV2"] = symbols[name]
        index["extract.actionsdata"] = json.dumps(payload, sort_keys=True, ensure_ascii=False, indent=2) + "\n"
        for filename, contents in index.items():
            output[f"{bundle}/Metadata.appintents/{filename}"] = contents.encode("utf-8")
    return output


def install(project):
    ipa = project / "xtool/ZHeadscale.ipa"
    if ipa.is_symlink() or not ipa.is_file():
        raise ValueError("Expected a regular unsigned xtool/ZHeadscale.ipa")
    with zipfile.ZipFile(ipa) as source:
        original = source.namelist()
        if len(set(original)) != len(original) or any(
            "_CodeSignature" in name.split("/") or name.endswith("/embedded.mobileprovision") for name in original
        ):
            raise ValueError("Expected an unsigned IPA without duplicate entries")
        output = render(project, source)
        existing = {name for name in original if "Metadata.appintents" in name.split("/")}
        if existing:
            if existing == output.keys() and all(source.read(k) == v for k, v in output.items()):
                return
            raise ValueError("Existing intent metadata differs. Rebuild the unsigned IPA first.")

    # Append only to a private sibling copy. All original compressed payloads,
    # including extension executable modes, are preserved. No files are extracted.
    with tempfile.TemporaryDirectory(dir=ipa.parent) as temp:
        target = Path(temp) / ipa.name
        shutil.copyfile(ipa, target)
        with zipfile.ZipFile(target, "a") as result:
            for path, data in output.items():
                entry = zipfile.ZipInfo(path)
                entry.create_system = 3
                entry.external_attr = 0o100644 << 16
                result.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
        with zipfile.ZipFile(target) as check:
            if (check.namelist() != original + list(output) or check.testzip() is not None
                    or any(check.read(k) != v for k, v in output.items())):
                raise ValueError("Failed to verify updated IPA")
        shutil.copymode(ipa, target)
        os.replace(target, ipa)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    try:
        install(parser.parse_args().project.resolve())
    except (GEN["Unsupported"], ValueError, KeyError, zipfile.BadZipFile) as exc:
        raise SystemExit(f"Cannot index widget actions: {exc}")
    print(f"Verified {len(INTENTS)} widget actions in {len(BUNDLES)} bundles")
