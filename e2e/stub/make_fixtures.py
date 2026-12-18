"""Builds the "sealed" artifacts that the stub Seal server serves.

Downloads lodash 4.17.21 and commons-lang3 3.12.0, marks each one so a build can
tell it got the sealed copy, and writes out/fixtures.json for the stub CLI.

Usage: make_fixtures.py <out dir> <server url> <public base url>
"""

import base64
import hashlib
import io
import json
import os
import sys
import tarfile
import urllib.request
import zipfile

MARKER = "SEALED_BY_SEAL_STUB"

def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read()

def seal_npm_tarball(original: bytes, sealed_version: str) -> bytes:
    out = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(original), mode="r:gz") as src, tarfile.open(fileobj=out, mode="w:gz") as dst:
        for member in src.getmembers():
            data = src.extractfile(member).read() if member.isfile() else None
            if member.name == "package/package.json":
                manifest = json.loads(data)
                manifest["version"] = sealed_version
                data = json.dumps(manifest, indent=2).encode()
                member.size = len(data)
            dst.addfile(member, io.BytesIO(data) if data is not None else None)
        marker = tarfile.TarInfo(f"package/{MARKER}")
        marker.size = 0
        dst.addfile(marker, io.BytesIO(b""))
    return out.getvalue()

def seal_jar(original: bytes) -> bytes:
    out = io.BytesIO(original)
    with zipfile.ZipFile(out, mode="a") as jar:
        jar.writestr(f"META-INF/{MARKER}", "")
    return out.getvalue()

def main(out_dir: str, server: str, public: str) -> None:
    npm_path = "/npm/lodash/-/lodash-4.17.21-sp1.tgz"
    tarball = seal_npm_tarball(fetch("https://registry.npmjs.org/lodash/-/lodash-4.17.21.tgz"), "4.17.21-sp1")
    jar_path = "/maven/org/apache/commons/commons-lang3/3.12.0+sp1/commons-lang3-3.12.0+sp1.jar"
    jar = seal_jar(fetch("https://repo1.maven.org/maven2/org/apache/commons/commons-lang3/3.12.0/commons-lang3-3.12.0.jar"))

    files = {npm_path: tarball, jar_path: jar}
    for path, data in files.items():
        target = f"{out_dir}/files{path}"
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as f:
            f.write(data)

    fixtures = {
        "server": server,
        "npm": {
            "lodash@4.17.21": {
                "integrity": "sha512-" + base64.b64encode(hashlib.sha512(tarball).digest()).decode(),
                "tarball": public + npm_path,
            }
        },
        "maven": {
            "org.apache.commons:commons-lang3:3.12.0": {
                "version": "3.12.0+sp1",
                "sha256": hashlib.sha256(jar).hexdigest(),
                "repository": public + "/maven/",
            }
        },
    }
    with open(f"{out_dir}/fixtures.json", "w") as f:
        json.dump(fixtures, f, indent=2)

if __name__ == "__main__":
    main(*sys.argv[1:4])
