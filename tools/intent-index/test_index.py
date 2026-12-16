#!/usr/bin/env python3
"""Offline tests using synthetic swiftconstvalues and an unsigned IPA fixture."""
import json
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
import zipfile


INDEX = runpy.run_path(str(Path(__file__).resolve().parents[1] / "index-widget-intents.py"))


class IndexTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ipa = self.root / "xtool/ZHeadscale.ipa"
        self.ipa.parent.mkdir()
        self.paths = {}
        self.ids = {}
        with zipfile.ZipFile(self.ipa, "w") as archive:
            for module, bundle in INDEX["BUNDLES"].items():
                identifier = "test.example" + ("" if module == "ZHeadscale" else "." + module)
                self.ids[module] = identifier
                archive.writestr(bundle + "/Info.plist", plistlib.dumps({
                    "CFBundleIdentifier": identifier, "CFBundleExecutable": module
                }))
                executable = zipfile.ZipInfo(bundle + "/" + module)
                executable.external_attr = 0o100755 << 16
                archive.writestr(executable, b"binary")
                folder = (self.root / ".build/out/Intermediates.noindex/ZHeadscale.build/Release-iphoneos"
                          / f"{module}-t.build/Objects-normal/arm64")
                folder.mkdir(parents=True)
                self.paths[module] = folder / f"{module}-primary.swiftconstvalues"
                entries = [{
                    "file": "/private/developer/example.swift",
                    "typeName": f"{module}.{name}",
                    "mangledTypeName": f"{len(module)}{module}{len(name)}{name}V",
                    "conformances": [INDEX["LIVE"], "Swift.Sendable"],
                    "properties": [
                        {"label": "title", "valueKind": "RawLiteral", "value": "Проверка"},
                        {"label": "isDiscoverable", "valueKind": "RawLiteral", "value": "false"},
                    ]
                } for name in sorted(INDEX["INTENTS"])]
                entries.append({"typeName": f"{module}.H2TApplyProfileIntent"})
                self.paths[module].write_text(json.dumps(entries), encoding="utf-8")

    def test_roundtrip(self):
        INDEX["install"](self.root)
        first = self.ipa.read_bytes()
        INDEX["install"](self.root)
        self.assertEqual(self.ipa.read_bytes(), first)
        with zipfile.ZipFile(self.ipa) as result:
            for module, bundle in INDEX["BUNDLES"].items():
                self.assertEqual(result.getinfo(bundle + "/" + module).external_attr >> 16, 0o100755)
                self.assertEqual(result.read(bundle + "/" + module), b"binary")
                data = result.read(bundle + "/Metadata.appintents/extract.actionsdata")
                self.assertNotIn(b"/private/", data)
                actions = json.loads(data)["actions"]
                self.assertEqual(actions.keys(), INDEX["INTENTS"])
                for name, action in actions.items():
                    expected = {bid: f"{len(m)}{m}{len(name)}{name}V" for m, bid in self.ids.items()}
                    self.assertEqual(action["mangledTypeNameByBundleIdentifier"], expected)
                    self.assertEqual(action["mangledTypeNameByBundleIdentifierV2"], expected)
                    self.assertEqual(action["mangledTypeName"], expected[self.ids[module]])
                    self.assertFalse(action["isDiscoverable"])
                    self.assertFalse(action["openAppWhenRun"])

    def test_invalid_input_never_replaces_ipa(self):
        before = self.ipa.read_bytes()
        path = self.paths["ZHeadscaleWidgets"]
        records = json.loads(path.read_text(encoding="utf-8"))
        records[0]["properties"].append({"label": "authenticationPolicy"})
        for value in (records, records[1:]):
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaises(ValueError):
                INDEX["install"](self.root)
            self.assertEqual(self.ipa.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
