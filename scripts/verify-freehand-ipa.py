"""Inspect a Firefly free-Apple-ID IPA without extracting or signing it."""
import argparse
import hashlib
import json
import plistlib
import re
import zipfile
from pathlib import Path


def verify(ipa: Path, bundle_id: str) -> dict:
    with zipfile.ZipFile(ipa) as archive:
        corrupt = archive.testzip()
        if corrupt is not None:
            raise ValueError(f"IPA checksum failed for {corrupt}")
        names = archive.namelist()
        if len(set(names)) != len(names):
            raise ValueError("IPA has duplicate entries")
        [info_path] = [name for name in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        root = info_path.removesuffix("Info.plist")
        info = plistlib.loads(archive.read(info_path))
        if info["CFBundleIdentifier"] != bundle_id:
            raise ValueError("Unexpected app bundle identifier")
        extension_ids = [plistlib.loads(archive.read(name))["CFBundleIdentifier"] for name in names
                         if re.fullmatch(re.escape(root) + r"PlugIns/[^/]+\.appex/Info\.plist", name)]
        if sorted(extension_ids) != sorted([bundle_id + ".Share", bundle_id + ".LiveActivity"]):
            raise ValueError("Unexpected IPA extensions")
        if any(name.startswith(root + "Watch/") for name in names):
            raise ValueError("Unexpected Watch bundle in the free Apple ID variant")
        engine = root + "nodejs-project/"
        for name in (root + info["CFBundleExecutable"], engine + "plugins/freehand-context/index.mjs",
                     *(engine + "runtime/" + module for module in (
                         "freehand-context.mjs", "freehand-rates.mjs", "freehand-admission.mjs", "freehand-workspace.mjs",
                     ))):
            if archive.getinfo(name).file_size < 1:
                raise ValueError(f"Empty IPA member: {name}")
        config = archive.read(engine + "ios.patch.yml").decode("utf-8")
        if not re.search(r"id: freehand-context\s+name: [^\r\n]+\s+config:\s+enabled: false", config):
            raise ValueError("IPA is missing the expected default-off FreeHand configuration")
        native_packages = root + "python/native-packages/"
        for package in ("/PIL/", "/lxml/"):
            if not any(name.startswith(native_packages) and package in name for name in names):
                raise ValueError(f"Missing Python package {package}")
        details = {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
                   "bundleId": bundle_id, "extensions": sorted(extension_ids), "freehandDefault": "off"}
    with ipa.open("rb") as handle:
        details["sha256"] = hashlib.file_digest(handle, "sha256").hexdigest()
    details["bytes"] = ipa.stat().st_size
    return details


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("ipa", type=Path)
    cli.add_argument("--bundle-id", required=True)
    args = cli.parse_args()
    print(json.dumps(verify(args.ipa, args.bundle_id), indent=2))
