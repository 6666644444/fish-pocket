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
]


def stage(destination):
    cache = Path(os.environ.get("FIREFLY_ARCHIVE_CACHE", Path.home() / ".cache" / "firefly-archives"))
    cache.mkdir(parents=True, exist_ok=True)
    for url, digest, packages in ARCHIVES:
        cached = cache / digest
        data = cached.read_bytes() if cached.exists() else b""
        if hashlib.sha256(data).hexdigest() != digest:
            data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", url])
            if hashlib.sha256(data).hexdigest() != digest:
                raise ValueError(f"Checksum mismatch for {url}")
            cached.write_bytes(data)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            for prefix, name in packages.items():
                manifest = json.load(archive.extractfile(f"{prefix}/package.json"))
                if manifest["name"] != name:
                    raise ValueError(f"Unexpected package at {prefix}")
                include = set(manifest["files"]) | {"package.json", "LICENSE", "NOTICE", "CHANGELOG.md"}
                for item in archive:
                    if not item.isfile() or not item.name.startswith(prefix + "/"):
                        continue
                    relative = PurePosixPath(item.name[len(prefix) + 1:])
                    if ".." in relative.parts or relative.parts[0] not in include:
                        continue
                    path = destination / name / relative
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(archive.extractfile(item).read())
                for required in ("package.json", "LICENSE", "lib/index.js", "cordis.patch.yml"):
                    if not (destination / name / required).is_file():
                        raise ValueError(f"Missing {required} in {name}")


if __name__ == "__main__":
    stage(Path(sys.argv[1]))
