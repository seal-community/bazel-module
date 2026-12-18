"""Checks that the jars a build uses hold the bytes of the jar the lockfile (or a URL) points at.

usage: verify_jvm.py (--lock <maven_install.json> --artifact <group:artifact> | --url <jar URL>) <check>...

Downloads the reference jar (Seal's URL with the credential helper's header, or Maven Central) and,
with --lock, checks it against the lockfile's sha256 (lock formats v2, v3 and v4). Then each check:
  jar=<file>             the file is the reference jar, byte for byte (sha256)
  classpath=<launcher>   the artifact's jar on a java_binary launcher's CLASSPATH has every entry of the
                         reference jar but META-INF/MANIFEST.MF, which rules_jvm_external rewrites
  classes=<jar>          every .class of the reference jar is in <jar> with the same bytes (a deploy jar);
                         module-info.class is skipped, since a deploy jar keeps only one
Prints one line per check and exits 1 if any fails. Never prints credentials.
"""

import argparse
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import urllib.request
import zipfile

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "seal-credential-helper")


def fetch(url: str) -> bytes:
    request = urllib.request.Request(url)
    if ".sealsecurity.io/" in url:
        answer = subprocess.run([HELPER, "get"], input=json.dumps({"uri": url}), capture_output=True, text=True, check=True).stdout
        authorization = json.loads(answer).get("headers", {}).get("Authorization")
        if not authorization:
            sys.exit(f"no credentials for {url}: export SEAL_PROJECT and SEAL_TOKEN")
        request.add_header("Authorization", authorization[0])
    return urllib.request.urlopen(request, timeout=120).read()


def locked(lock_path: str, ga: str) -> tuple[str, str, str]:
    """(version, sha256, repository URL) of an artifact in a rules_jvm_external lock file."""
    lock = json.load(open(lock_path))
    if lock["version"] == "4":
        version, sha256 = next((row[0].rsplit(":", 1)[1], row[1]) for row in lock["artifacts"] if row[0].rsplit(":", 1)[0] == ga)
    else:
        entry = lock["artifacts"][ga]
        version, sha256 = entry["version"], entry["shasums"]["jar"]
    repository = next(url for url, members in lock["repositories"].items() if ga in members)
    return version, sha256, repository


def classpath_jar(launcher: str, artifact: str, version: str) -> str:
    classpath = re.search(r'CLASSPATH="(\$\{RUNPATH\}[^"]*)"', open(launcher).read()).group(1)
    runpath = launcher + ".runfiles/_main/"
    entries = [e for e in classpath.split(":") if f"/{artifact}/{version}/" in e and f"{artifact}-{version}" in os.path.basename(e)]
    if len(entries) != 1:
        sys.exit(f"expected one {artifact}-{version} jar on the CLASSPATH of {launcher}, found {entries}")
    return entries[0].replace("${RUNPATH}", runpath)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--lock")
    parser.add_argument("--artifact")
    parser.add_argument("--url")
    parser.add_argument("checks", nargs="+")
    args = parser.parse_args()

    if args.lock:
        version, want_sha256, repository = locked(args.lock, args.artifact)
        group, artifact = args.artifact.split(":")
        url = f"{repository.rstrip('/')}/{group.replace('.', '/')}/{artifact}/{version}/{artifact}-{version}.jar"
    else:
        url, want_sha256 = args.url, None
        artifact, version = url.rstrip("/").split("/")[-3:-1]
    data = fetch(url)
    sha256 = hashlib.sha256(data).hexdigest()
    reference = zipfile.ZipFile(io.BytesIO(data))
    manifest = reference.read("META-INF/MANIFEST.MF").decode(errors="replace") if "META-INF/MANIFEST.MF" in reference.namelist() else ""
    impl = (re.search(r"Implementation-Version: *(\S+)", manifest) or [None, "-"])[1]
    entries = [n for n in reference.namelist() if not n.endswith("/") and n != "META-INF/MANIFEST.MF"]
    classes = [n for n in entries if n.endswith(".class") and not n.endswith("module-info.class")]
    bad = 0
    if want_sha256 is not None:
        bad += sha256 != want_sha256
        print(f"{'MATCH   ' if sha256 == want_sha256 else 'MISMATCH'} reference {url} sha256={sha256} "
              f"lockfile sha256={'verified' if sha256 == want_sha256 else want_sha256} Implementation-Version={impl}")
    else:
        print(f"         reference {url} sha256={sha256} Implementation-Version={impl}")

    for check in args.checks:
        kind, path = check.split("=", 1)
        if kind == "jar":
            got = hashlib.sha256(open(path, "rb").read()).hexdigest()
            ok, detail = got == sha256, f"sha256={got}"
        elif kind == "classpath":
            path = classpath_jar(path, artifact, version)
            jar = zipfile.ZipFile(path)
            diff = [n for n in entries if n not in jar.namelist() or jar.read(n) != reference.read(n)]
            ok, detail = not diff, f"identical-entries={len(entries) - len(diff)}/{len(entries)} (all but META-INF/MANIFEST.MF)"
        elif kind == "classes":
            jar = zipfile.ZipFile(path)
            diff = [n for n in classes if n not in jar.namelist() or jar.read(n) != reference.read(n)]
            ok, detail = not diff, f"identical-classes={len(classes) - len(diff)}/{len(classes)}"
        else:
            sys.exit(f"unknown check {kind}")
        bad += not ok
        print(f"{'MATCH   ' if ok else 'MISMATCH'} {kind:9} {path} {detail}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
