"""Inspect a Firefly free-Apple-ID IPA without extracting or signing it."""
import argparse
import hashlib
import io
import json
import plistlib
import re
import stat
import struct
import subprocess
import zipfile
from pathlib import Path


SOURCE_MEMBERS = (
    "ios.patch.yml",
    "plugins/freehand-context/index.mjs",
    "runtime/freehand-context.mjs",
    "runtime/freehand-rates.mjs",
    "runtime/freehand-admission.mjs",
    "runtime/freehand-workspace.mjs",
    "runtime/freehand-route.mjs",
    "runtime/package-compatibility.mjs",
)
# scripts/build-engine.sh copies these paths verbatim before installing npm
# packages. package-lock.json is excluded because npm may rewrite it in staging.
V3_RAW_FILES = ("package.json", "main.mjs", "boot.mjs", "ios.patch.yml")
V3_RAW_DIRS = ("plugins/", "shims/", "runtime/", "skills/")
ENGINE_ADAPTER_PACKAGES = ("@deepseek-ai/dsh-agent-loop", "@deepseek-ai/dsh-llm", "@deepseek-ai/dsh-llm-pi-ai",
                           "@earendil-works/pi-ai", "openai")


def source_blobs(source_ref: str, *, v3: bool = False) -> tuple[str, dict[str, bytes]]:
    repo = Path(__file__).resolve().parent.parent
    commit = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options", f"{source_ref}^{{commit}}"], cwd=repo,
    ).decode("ascii").strip()
    if not v3:
        return commit, {name: subprocess.check_output(["git", "show", f"{commit}:engine/{name}"], cwd=repo)
                        for name in SOURCE_MEMBERS}
    tree = subprocess.check_output(["git", "ls-tree", "-rz", commit, "--",
                                    *("engine/" + name for name in V3_RAW_FILES + V3_RAW_DIRS)], cwd=repo)
    entries = {}
    for record in tree.split(b"\0"):
        if not record:
            continue
        header, name = record.split(b"\t", 1)
        mode, kind, digest = header.split()
        if mode not in (b"100644", b"100755") or kind != b"blob":
            raise ValueError(f"Expected a tracked regular engine source: {name!r}")
        entries[name.decode("utf-8").removeprefix("engine/")] = digest
    if not set(V3_RAW_FILES).issubset(entries) or any(not any(name.startswith(prefix) for name in entries) for prefix in V3_RAW_DIRS):
        raise ValueError("Pinned source is missing a required engine file or directory")
    # Pass object IDs to one Git process, without filters or worktree conversion.
    blobs = io.BytesIO(subprocess.check_output(["git", "cat-file", "--batch"], cwd=repo,
                                               input=b"\n".join(entries.values()) + b"\n"))
    sources = {}
    for name, digest in entries.items():
        blob_id, kind, size = blobs.readline().split()
        if blob_id != digest or kind != b"blob":
            raise ValueError(f"Could not read pinned engine source: {name}")
        count = int(size)
        sources[name] = blobs.read(count)
        if len(sources[name]) != count or blobs.read(1) != b"\n":
            raise ValueError(f"Truncated pinned engine source: {name}")
    return commit, sources


def regular_member(archive: zipfile.ZipFile, path: str) -> zipfile.ZipInfo:
    member = archive.getinfo(path)
    # Windows ZIP writers can omit Unix file type bits. Reject explicit
    # links and other special entries even if their ZIP payload parses.
    if member.is_dir() or stat.S_IFMT(member.external_attr >> 16) not in (0, stat.S_IFREG):
        raise ValueError(f"Expected a regular IPA member: {path}")
    return member


def verify_ios_binding(archive: zipfile.ZipFile, engine: str, names: set[str], sources: dict[str, bytes]) -> None:
    """Node resolves a bare file (including a flattened link) before a package directory."""
    package = "node-addon-require-builtin-ios-arm64"
    installed = engine + "node_modules/" + package
    if any(installed + suffix in names for suffix in ("", ".js", ".json", ".node")):
        raise ValueError(f"File shadows the installed iOS binding: {package}")
    for leaf in ("package.json", "index.js"):
        path = installed + "/" + leaf
        if path not in names:
            raise ValueError(f"Missing installed iOS binding file: {path}")
        member = regular_member(archive, path)
        expected = sources[f"shims/{package}/{leaf}"]
        if member.file_size != len(expected) or archive.read(member) != expected:
            raise ValueError(f"Installed iOS binding differs from pinned source: {path}")


def verify_engine_manifests(archive: zipfile.ZipFile, engine: str, commit: str, names: set[str]) -> dict[str, str]:
    # Read the lock at the verified checkout, not npm's possibly rewritten copy in the IPA.
    repo = Path(__file__).resolve().parent.parent
    locked = json.loads(subprocess.check_output(["git", "show", f"{commit}:engine/package-lock.json"], cwd=repo))
    versions = {}
    for package in ENGINE_ADAPTER_PACKAGES:
        directory = "node_modules/" + package
        path = engine + directory + "/package.json"
        version = locked["packages"].get(directory, {}).get("version")
        if not isinstance(version, str) or not version:
            raise ValueError(f"Missing engine package version in pinned lock: {package}")
        if path not in names:
            raise ValueError(f"Missing engine package manifest: {package}")
        member = regular_member(archive, path)
        if not 0 < member.file_size <= 1024 * 1024:
            raise ValueError(f"Invalid engine package manifest size: {package}")
        manifest = json.loads(archive.read(member))
        if not isinstance(manifest, dict) or (manifest.get("name"), manifest.get("version")) != (package, version):
            raise ValueError(f"Engine package manifest differs from pinned lock: {package}")
        versions[package] = version
    # These are on-disk manifests, not a claim about JS bytes or runtime patch application.
    return versions


def verify_device_binary(archive: zipfile.ZipFile, path: str, expected_filetype: int) -> None:
    member = regular_member(archive, path)
    with archive.open(member) as handle:
        header = handle.read(32)
        if len(header) != 32:
            raise ValueError(f"Truncated Mach-O header: {member.filename}")
        magic, cpu, _, filetype, count, size, _, _ = struct.unpack("<8I", header)
        # This workflow explicitly builds a thin arm64 executable for iPhoneOS.
        if (magic, cpu, filetype) != (0xFEEDFACF, 0x0100000C, expected_filetype):
            raise ValueError(f"Unexpected arm64 Mach-O header: {member.filename}")
        if not 0 < count <= size // 8 or size > min(1024 * 1024, member.file_size - len(header)):
            raise ValueError(f"Invalid Mach-O load command table: {member.filename}")
        commands = handle.read(size)
    offset = 0
    platforms = []
    for _ in range(count):
        if offset + 8 > len(commands):
            raise ValueError(f"Truncated Mach-O load command: {member.filename}")
        command, length = struct.unpack_from("<2I", commands, offset)
        if length < 8 or length % 8 or offset + length > len(commands):
            raise ValueError(f"Invalid Mach-O load command: {member.filename}")
        if command == 0x32:  # LC_BUILD_VERSION
            if length < 24:
                raise ValueError(f"Truncated Mach-O build version: {member.filename}")
            platforms.append(struct.unpack_from("<I", commands, offset + 8)[0])
        offset += length
    if offset != size or platforms != [2]:
        raise ValueError(f"Expected the iOS device platform: {member.filename}")


def verify_device_executable(archive: zipfile.ZipFile, plist_path: str, info: dict) -> None:
    name = info["CFBundleExecutable"]
    if not isinstance(name, str) or not name or name in (".", "..") or any(c in name for c in "/\\"):
        raise ValueError(f"Invalid executable name in {plist_path}")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
        raise ValueError(f"Expected the iOS device platform: {plist_path}")
    verify_device_binary(archive, plist_path.removesuffix("Info.plist") + name, 2)


def verify_python_modules(archive: zipfile.ZipFile, root: str, names: set[str]) -> list[str]:
    verified = []
    for package, module in (("PIL", "_imaging"), ("lxml", "etree"), ("lxml", "objectify")):
        qualified = f"{package}.{module}"
        source = root + f"python/native-packages/{package}/{module}"
        pattern = re.escape(source) + r"(?:\.[^/]+)?\.fwork"
        pointers = [name for name in names if re.fullmatch(pattern, name)]
        target = f"Frameworks/{qualified}.framework/{qualified}"
        if len(pointers) != 1 or root + target not in names:
            raise ValueError(f"Missing or ambiguous Python native module: {qualified}")
        pointer = regular_member(archive, pointers[0])
        if pointer.file_size > 256 or archive.read(pointer).strip() != target.encode("ascii"):
            raise ValueError(f"Unexpected Python framework pointer: {qualified}")
        verify_device_binary(archive, root + target, 6)  # MH_DYLIB
        verified.append(qualified)
    return verified


def verify(ipa: Path, bundle_id: str, source_ref: str | None = None, app_group: str | None = None, *, v3: bool = False) -> dict:
    if v3 and not source_ref:
        raise ValueError("V3 verification requires a pinned source commit")
    with zipfile.ZipFile(ipa) as archive:
        corrupt = archive.testzip()
        if corrupt is not None:
            raise ValueError(f"IPA checksum failed for {corrupt}")
        names = archive.namelist()
        name_set = set(names)
        if len(name_set) != len(names):
            raise ValueError("IPA has duplicate entries")
        [info_path] = [name for name in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        root = info_path.removesuffix("Info.plist")
        info = plistlib.loads(archive.read(regular_member(archive, info_path)))
        if info["CFBundleIdentifier"] != bundle_id:
            raise ValueError("Unexpected app bundle identifier")
        declared_group = info.get("DshAppGroup")
        if app_group is not None and declared_group != app_group:
            raise ValueError("Unexpected app group in the main Info.plist")
        verify_device_executable(archive, info_path, info)
        extension_ids = []
        for name in names:
            if not re.fullmatch(re.escape(root) + r"PlugIns/[^/]+\.appex/Info\.plist", name):
                continue
            extension = plistlib.loads(archive.read(regular_member(archive, name)))
            extension_ids.append(extension["CFBundleIdentifier"])
            if extension.get("DshAppGroup") != declared_group:
                raise ValueError(f"App group differs from the main Info.plist: {name}")
            verify_device_executable(archive, name, extension)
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
                   "bundleId": bundle_id, "extensions": sorted(extension_ids), "freehandDefault": "off",
                   "executablePlatform": "iPhoneOS arm64", "declaredAppGroup": declared_group,
                   "signingVerified": False}
        if v3:
            details["verifiedPythonModules"] = verify_python_modules(archive, root, name_set)
            office_files = ("docx/__init__.py", "docx/templates/default.docx", "openpyxl/__init__.py",
                            "pptx/__init__.py", "pptx/templates/default.pptx", "et_xmlfile/__init__.py",
                            "xlsxwriter/__init__.py", "typing_extensions.py")
            for name in office_files:
                member = native_packages + name
                if member not in name_set or regular_member(archive, member).file_size < 1:
                    raise ValueError(f"Missing or empty Office runtime file: {name}")
            details["verifiedOfficeFiles"] = list(office_files)
        if source_ref:
            commit, sources = source_blobs(source_ref, v3=v3)
            if v3:
                extra = sorted(name.removeprefix(engine) for name in names
                               if name.startswith(engine) and not name.endswith("/")
                               and name.removeprefix(engine).startswith(V3_RAW_DIRS)
                               and name.removeprefix(engine) not in sources)
                if extra:
                    raise ValueError("IPA contains untracked bundled engine files: " + ", ".join(extra))
            mismatched = [name for name, content in sources.items()
                          if engine + name not in name_set
                          or stat.S_ISLNK(archive.getinfo(engine + name).external_attr >> 16)
                          or archive.getinfo(engine + name).file_size != len(content)
                          or archive.read(engine + name) != content]
            if mismatched:
                raise ValueError("IPA engine files differ from pinned source: " + ", ".join(mismatched))
            details["matchedSourceCommit"] = commit
            details["matchedSourceFiles"] = len(sources)
            if v3:
                verify_ios_binding(archive, engine, name_set, sources)
                details["verifiedEngineManifestVersions"] = verify_engine_manifests(archive, engine, commit, name_set)
    with ipa.open("rb") as handle:
        details["sha256"] = hashlib.file_digest(handle, "sha256").hexdigest()
    details["bytes"] = ipa.stat().st_size
    return details


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("ipa", type=Path)
    cli.add_argument("--bundle-id", required=True)
    cli.add_argument("--source-ref", help="Verify the bundled FreeHand sources against this local git commit or ref")
    cli.add_argument("--app-group", help="Check the declared App Group in every bundle. Does not verify entitlements.")
    cli.add_argument("--acceptance-run", help="Record the CI run ID checked by the packaging workflow")
    cli.add_argument("--acceptance-attempt", type=int, help="Record the CI run attempt checked by the packaging workflow")
    cli.add_argument("--v3", action="store_true", help="Match all verbatim engine sources staged from the V3 checkout")
    args = cli.parse_args()
    if bool(args.acceptance_run) != (args.acceptance_attempt is not None) or (args.acceptance_attempt is not None and args.acceptance_attempt < 1):
        cli.error("--acceptance-run and a positive --acceptance-attempt are required together")
    evidence = verify(args.ipa, args.bundle_id, args.source_ref, args.app_group, v3=args.v3 or bool(args.acceptance_run))
    if args.acceptance_run:
        evidence["acceptanceRunId"] = args.acceptance_run
        evidence["acceptanceRunAttempt"] = args.acceptance_attempt
    print(json.dumps(evidence, indent=2))
