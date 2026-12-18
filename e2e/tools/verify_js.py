"""Checks that the npm packages rules_js linked into a build are byte for byte the tarballs the lockfile pins.

usage: verify_js.py <node_modules dir> <pnpm-lock.yaml rules_js used>

For each package under <node_modules dir>/.aspect_rules_js, downloads the tarball its lockfile entry
resolves to (Seal's URL with the credential helper's header, or the npm registry), checks the
download against the entry's integrity, and compares every file with the linked copy. Prints one
line per package and exits 1 if any differs. Never prints credentials.
"""

import base64
import fnmatch
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "seal-credential-helper")

# Files rules_js leaves out of a linked package by default (exclude_package_contents "basic" preset).
EXCLUDED_NAMES = ["Makefile", "Gulpfile.js", "Gruntfile.js", "appveyor.yml", "circle.yml", "codeship-services.yml",
                  "codeship-steps.yml", "wercker.yml", ".tern-project", ".gitattributes", ".editorconfig", ".*ignore",
                  ".eslintrc", ".jshintrc", ".flowconfig", ".documentup.json", ".yarn-metadata.json", ".travis.yml", "*.md"]
EXCLUDED_DIRS = ["__tests__", "test", "tests", "powered-test", "docs", "doc", "website", "images", "assets", "example",
                 "examples", "coverage", ".nyc_output"]


def excluded(rel: str) -> bool:
    parts = rel.split("/")
    return any(fnmatch.fnmatchcase(parts[-1], g) for g in EXCLUDED_NAMES) or any(d in parts[:-1] for d in EXCLUDED_DIRS)


def resolutions(lock_text: str) -> dict[str, dict[str, str]]:
    """`name@version` -> {integrity, tarball} from the lockfile's packages (lockfile v6 and v9)."""
    found = {}
    for m in re.finditer(r"^  '?/?([^\s']+?)'?:\n    resolution: \{([^}]*)\}", lock_text, re.M):
        fields = dict(f.strip().split(": ", 1) for f in m.group(2).split(","))
        found.setdefault(m.group(1).split("(")[0], fields)
    return found


def fetch(url: str) -> bytes:
    request = urllib.request.Request(url)
    if ".sealsecurity.io/" in url:
        answer = subprocess.run([HELPER, "get"], input=json.dumps({"uri": url}), capture_output=True, text=True, check=True).stdout
        authorization = json.loads(answer).get("headers", {}).get("Authorization")
        if not authorization:
            sys.exit(f"no credentials for {url}: export SEAL_PROJECT and SEAL_TOKEN")
        request.add_header("Authorization", authorization[0])
    return urllib.request.urlopen(request, timeout=120).read()


def files_of(root: str) -> dict[str, str]:
    out = {}
    for d, _, names in os.walk(root):
        for name in names:
            path = os.path.join(d, name)
            if os.path.isfile(path):
                out[os.path.relpath(path, root).replace(os.sep, "/")] = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return out


def main(node_modules: str, lock_path: str) -> int:
    locked = resolutions(open(lock_path).read())
    store = os.path.join(node_modules, ".aspect_rules_js")
    bad = 0
    for key in sorted(os.listdir(store)):
        m = re.match(r"^(@?[^@]+)@([^_@]+)(?:_.*)?$", key)
        if not m:
            continue
        name, version = m.group(1).replace("+", "/", 1) if key.startswith("@") else m.group(1), m.group(2)
        resolution = locked.get(f"{name}@{version}", {})
        if "integrity" not in resolution:
            print(f"SKIP     {key}: not a registry package")
            continue
        url = resolution.get("tarball") or f"https://registry.npmjs.org/{name}/-/{name.split('/')[-1]}-{version}.tgz"
        data = fetch(url)
        algorithm, expected = resolution["integrity"].split("-", 1)
        integrity_ok = base64.b64encode(hashlib.new(algorithm, data).digest()).decode() == expected
        linked_dir = os.path.join(store, key, "node_modules", name)
        with tempfile.TemporaryDirectory() as tmp:
            tarfile.open(fileobj=io.BytesIO(data)).extractall(tmp, filter="data")
            tarball = files_of(os.path.join(tmp, os.listdir(tmp)[0]))
        linked = files_of(linked_dir)
        linked.pop("aspect_rules_js_metadata.json", None)  # written by rules_js for packages with lifecycle hooks
        expected_files = {f: h for f, h in tarball.items() if f in linked or not excluded(f)}
        diff = sorted(f for f in set(expected_files) | set(linked) if expected_files.get(f) != linked.get(f))
        linked_version = json.load(open(os.path.join(linked_dir, "package.json"))).get("version")
        ok = integrity_ok and not diff
        bad += not ok
        print(f"{'MATCH   ' if ok else 'MISMATCH'} {key} version={linked_version} identical-files={len(linked) - len(diff)}/{len(linked)}"
              f" tarball={url} integrity={'verified' if integrity_ok else 'MISMATCH'}" + (f" differing={diff[:5]}" if diff else ""))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:3]))
