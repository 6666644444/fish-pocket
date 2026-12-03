"""Stage the published runtime files for offline installation on the device."""
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tarfile


TONE = "b22b071644379ae8abb2640c412eef9ea2de49ee"
MEME = "588ec315a3c231e38e59ee00a79316d8eea2b3cb"
ARCHIVES = [
    ("https://registry.npmjs.org/dsh-feiyu-mood/-/dsh-feiyu-mood-0.9.6.tgz",
     "388079cab27acfdfdd07d6b6fd01be39ad3aa521c55b2d8290394eb74e091bc4",
     {"package": "dsh-feiyu-mood"}),
    (f"https://codeload.github.com/thawline/dsh-memewiki/tar.gz/{MEME}",
     "039c49827ad6e22c4adeaa735d997c98b2d054e78b49affeca7d9c10a1d75099",
     {f"dsh-memewiki-{MEME}": "dsh-memewiki"}),
    (f"https://codeload.github.com/MX3a48c5/dsh-fish-tone/tar.gz/{TONE}",
     "954e44fb5d5536519a0ccc20b5a9024c09f98ee11d651998366915758789e353",
     {f"dsh-fish-tone-{TONE}/packages/{name}": name
      for name in ("dsh-fish-tone", "dsh-fish-tone-flavor")}),
    ("https://registry.npmjs.org/@ssamurias/dsh-fish/-/dsh-fish-1.1.7.tgz",
     "72f99585ac3bbc78af42731db6ecbe7844fc062b990fbf4b1edf0c42fc43e7be",
     {"package": "@ssamurias/dsh-fish"}),
    ("https://registry.npmjs.org/@kanadego/dsh-heartbeat/-/dsh-heartbeat-2.3.0.tgz",
     "75f84106be52410d8dd8ce7ea556fca03c1c19b2b5df681b8de1ef2dfe9c17d8",
     {"package": "@kanadego/dsh-heartbeat"}),
]

# Pure-JS runtime dependencies vendored inside @kanadego/dsh-heartbeat/node_modules so
# the plugin stays 100% self-contained offline without touching engine/node_modules.
VENDORED_DEPS = [
    ("@kanadego/dsh-heartbeat", "@deepseek-ai/schemastery",
     "https://registry.npmjs.org/@deepseek-ai/schemastery/-/schemastery-3.19.0.tgz",
     "f702ce152aba393497c5d8d1258c6e602c7d85a22c3071b5fee6ccf0503e39e0"),
    ("@kanadego/dsh-heartbeat", "@deepseek-ai/cosmokit",
     "https://registry.npmjs.org/@deepseek-ai/cosmokit/-/cosmokit-1.9.0.tgz",
     "6225043dbc7f6ff6c7cb104bc381b74c972577967ad827af26180719e17ff71d"),
    ("@kanadego/dsh-heartbeat", "@standard-schema/spec",
     "https://registry.npmjs.org/@standard-schema/spec/-/spec-1.1.0.tgz",
     "a7cb7268be280ab518d450f8c3b07c86f23417225c0ab53691ed59b3067cceaf"),
    ("@kanadego/dsh-heartbeat", "qrcode",
     "https://registry.npmjs.org/qrcode/-/qrcode-1.5.4.tgz",
     "0c7274f0c299f39c2fddf54a2e0039b785977b0173c02d0b3f65fad68923e2b0"),
    ("@kanadego/dsh-heartbeat", "dijkstrajs",
     "https://registry.npmjs.org/dijkstrajs/-/dijkstrajs-1.0.3.tgz",
     "07149886ab98299c227b8de61912770b24b8a17b250996a4b5727c9f8bff4c00"),
    ("@kanadego/dsh-heartbeat", "pngjs",
     "https://registry.npmjs.org/pngjs/-/pngjs-5.0.0.tgz",
     "4d960bbbe078022d7a36822e2874f884c7410ead111f3603d69d70fc7af36f20"),
]


def fetch_archive(cache, url, digest):
    cached = cache / digest
    data = cached.read_bytes() if cached.exists() else b""
    if hashlib.sha256(data).hexdigest() != digest:
        data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", url])
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"Checksum mismatch for {url}")
        cached.write_bytes(data)
    return data


def stage(destination):
    cache = Path(os.environ.get("FIREFLY_ARCHIVE_CACHE", Path.home() / ".cache" / "firefly-archives"))
    cache.mkdir(parents=True, exist_ok=True)
    for url, digest, packages in ARCHIVES:
        data = fetch_archive(cache, url, digest)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            for prefix, name in packages.items():
                manifest = json.load(archive.extractfile(f"{prefix}/package.json"))
                if manifest["name"] != name:
                    raise ValueError(f"Unexpected package at {prefix}")
                raw_files = [f.rstrip("/") for f in manifest.get("files", []) if not f.startswith("!")]
                include = {f.split("/")[0] for f in raw_files} | {"package.json", "LICENSE", "NOTICE", "CHANGELOG.md"}
                for item in archive:
                    if not item.isfile() or not item.name.startswith(prefix + "/"):
                        continue
                    relative = PurePosixPath(item.name[len(prefix) + 1:])
                    if ".." in relative.parts or relative.parts[0] not in include:
                        continue
                    if relative.suffix == ".map" or relative.name.endswith(".d.ts"):
                        continue
                    path = destination / name / relative
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(archive.extractfile(item).read())
                entry = manifest.get("main") or "lib/index.js"
                for required in ("package.json", "LICENSE", entry, "cordis.patch.yml"):
                    if not (destination / name / required).is_file():
                        raise ValueError(f"Missing {required} in {name}")

    for parent, dep_name, url, digest in VENDORED_DEPS:
        data = fetch_archive(cache, url, digest)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            target_root = destination / parent / "node_modules" / dep_name
            for item in archive:
                if not item.isfile() or not item.name.startswith("package/"):
                    continue
                relative = PurePosixPath(item.name[len("package/"):])
                if ".." in relative.parts:
                    continue
                if relative.parts[0] in ("test", "tests", "examples", "example", "bin"):
                    continue
                if relative.suffix == ".map" or relative.name.endswith(".d.ts"):
                    continue
                out_path = target_root / relative
                out_path.parent.mkdir(parents=True, exist_ok=True)
                out_path.write_bytes(archive.extractfile(item).read())
            if not (target_root / "package.json").is_file():
                raise ValueError(f"Missing package.json for vendored {dep_name}")


if __name__ == "__main__":
    stage(Path(sys.argv[1]))
