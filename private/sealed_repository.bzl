"""Repository rule behind `@sealed`: copies the lockfiles and runs `seal fix --manifest-only` on them."""

# The newest release, unless seal.config(cli_version = ...) pins one.
CLI_VERSION = "latest"

_RELEASES = "https://github.com/seal-community/cli/releases/download"

# Seal's ECC NIST P-384 release signing key. Each Linux and Windows release asset
# has a Sigstore bundle signed with it, `<asset>.p384.sigstore.json`.
_CLI_PUBLIC_KEY = """-----BEGIN PUBLIC KEY-----
MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEQIcQ7AuO4Sv0g9O4H75eQ81/pBb8S2E1
GPMkUvM8sNKzfXxI7xMwecnZkulxS9TjJMBq41JI1bhXWDZHT8xe7uNa1NH1NY7V
ZRK5c7HA1EHYCsE74TEp8QgU5GWicAF/
-----END PUBLIC KEY-----
"""

# Seal's Apple Developer ID team, which signs the macOS installer and binary.
_APPLE_TEAM_ID = "SNZS6SJMFA"
_CODESIGN_REQUIREMENT = (
    "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and " +
    "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"{}\""
).format(_APPLE_TEAM_ID)

_WORK = ".seal"
_CLI_DIR = _WORK + "/cli"

# Where a tool usually is when it is not on PATH.
_TOOL_PATHS = {
    "codesign": ["/usr/bin/codesign"],
    "openssl": [
        "C:/Program Files/Git/usr/bin/openssl.exe",
        "C:/Program Files/Git/ucrt64/bin/openssl.exe",
        "C:/Program Files/Git/mingw64/bin/openssl.exe",
    ],
    "pkgutil": ["/usr/sbin/pkgutil"],
}

_INSTALL_HINTS = {
    "codesign": "It is part of macOS, in /usr/bin",
    "openssl": "Install OpenSSL (for example `apt-get install openssl`, `dnf install openssl` or `apk add openssl`; on Windows, Git for Windows includes it)",
    "pkgutil": "It is part of macOS, in /usr/sbin",
}

def _run(rctx, cmd, error):
    result = rctx.execute(cmd)
    if result.return_code != 0:
        fail("{}:\n{}{}".format(error, result.stdout, result.stderr))
    return result.stdout

def _copy(rctx, src, dest):
    rctx.file(dest, rctx.read(src), executable = False)

def _dest(label):
    return label.package + "/" + label.name if label.package else label.name

# --- Downloading and verifying the Seal CLI -----------------------------------

def _platform(rctx):
    """The OS and architecture in the CLI's release asset names."""
    os = rctx.os.name.lower()
    os = "darwin" if os.startswith("mac") else "windows" if os.startswith("windows") else "linux"
    return os, ("arm64" if rctx.os.arch in ["aarch64", "arm64"] else "amd64")

def _find_tool(rctx, name):
    tool = rctx.which(name)
    if tool:
        return tool
    for path in _TOOL_PATHS.get(name, []):
        if rctx.path(path).exists:
            return rctx.path(path)
    return None

def _verification_tool(rctx, name):
    tool = _find_tool(rctx, name)
    if not tool:
        fail("The Seal CLI's signature is verified with {}, which was not found on PATH. {}, or skip the check with seal.config(verify_cli_signature = False).".format(name, _INSTALL_HINTS[name]))
    return tool

def _bundle_signature(rctx, url, output, version):
    """Returns the SHA-384 digest and the signature from the asset's P-384 Sigstore bundle."""
    bundle = output + ".p384.sigstore.json"
    if not rctx.download(url = url + ".p384.sigstore.json", output = bundle, allow_fail = True).success:
        fail("Could not download the signature of Seal CLI {} ({}.p384.sigstore.json). Releases before 0.3.398 have none.".format(version, url))
    signature = json.decode(rctx.read(bundle)).get("messageSignature", {})
    digest = signature.get("messageDigest", {})
    if digest.get("algorithm") != "SHA2_384" or not digest.get("digest") or not signature.get("signature"):
        fail("The signature bundle of Seal CLI {} has no SHA-384 message signature.".format(version))
    return digest["digest"], signature["signature"]

def _verify_p384(rctx, openssl, asset, signature):
    """The signature is ECDSA over the asset's SHA-384 digest."""
    rctx.file(_CLI_DIR + "/seal-cli.pub", _CLI_PUBLIC_KEY, executable = False)
    rctx.file(_CLI_DIR + "/signature.b64", signature + "\n", executable = False)
    error = "The Seal CLI download does not match Seal's signature"
    _run(rctx, [openssl, "base64", "-d", "-A", "-in", _CLI_DIR + "/signature.b64", "-out", _CLI_DIR + "/signature.der"], error)
    out = _run(rctx, [openssl, "dgst", "-sha384", "-verify", _CLI_DIR + "/seal-cli.pub", "-signature", _CLI_DIR + "/signature.der", asset], error)
    if out.strip() != "Verified OK":
        fail("{}:\n{}".format(error, out))

def _download_verified_binary(rctx, url, output, version):
    """Linux and Windows: the release asset is the binary."""
    openssl = _verification_tool(rctx, "openssl")
    digest, signature = _bundle_signature(rctx, url, output, version)

    # The download fails unless the asset's SHA-384 is the digest the bundle signs.
    rctx.download(url = url, output = output, integrity = "sha384-" + digest, executable = True)
    _verify_p384(rctx, openssl, output, signature)
    return output

def _check_pkg_signature(rctx, pkgutil, pkg):
    error = "The Seal CLI installer is not signed by Seal Security and notarized by Apple"
    lines = [line.strip() for line in _run(rctx, [pkgutil, "--check-signature", pkg], error).splitlines()]
    signed_by_seal = [line for line in lines if line.startswith("1. Developer ID Installer: ") and line.endswith(" ({})".format(_APPLE_TEAM_ID))]
    if ("Status: signed by a developer certificate issued by Apple for distribution" not in lines or
        "Notarization: trusted by the Apple notary service" not in lines or not signed_by_seal):
        fail("{}:\n{}".format(error, "\n".join(lines)))

def _unpack_pkg(rctx, pkgutil, pkg):
    # pkgutil unpacks the installer without installing it.
    _run(rctx, [pkgutil, "--expand-full", pkg, _CLI_DIR + "/pkg"], "Could not unpack the Seal CLI")
    return _CLI_DIR + "/pkg/Payload/seal"

def _download_verified_pkg(rctx, url, output):
    """macOS: the release asset is an installer package with the binary inside."""
    pkgutil = _verification_tool(rctx, "pkgutil")
    codesign = _verification_tool(rctx, "codesign")
    rctx.download(url = url, output = output)
    _check_pkg_signature(rctx, pkgutil, output)
    cli = _unpack_pkg(rctx, pkgutil, output)
    _run(rctx, [codesign, "--verify", "--strict", "-R=" + _CODESIGN_REQUIREMENT, cli], "The Seal CLI binary is not signed with Seal's Apple Developer ID")
    return cli

def _download_unverified(rctx, url, output, version):
    print("WARNING: seal.config(verify_cli_signature = False): running Seal CLI {} ({}) without verifying Seal's signature.".format(version, url))  # buildifier: disable=print
    rctx.download(url = url, output = output, executable = True)
    if output.endswith(".pkg"):
        return _unpack_pkg(rctx, _find_tool(rctx, "pkgutil") or "pkgutil", output)
    return output

def _release_url(version, os, arch, suffix):
    """The `latest` release names its assets `seal-<os>-<arch>-latest`, a versioned one `seal-<os>-<arch>-v<version>`."""
    tag = version if version == "latest" else "v" + version
    return "{}/{}/seal-{}-{}-{}{}".format(_RELEASES, tag, os, arch, tag, suffix)

def _download_cli(rctx):
    version = rctx.attr.cli_version or CLI_VERSION
    os, arch = _platform(rctx)
    suffix = {"darwin": ".pkg", "windows": ".exe"}.get(os, "")
    url = _release_url(version, os, arch, suffix)
    output = _CLI_DIR + "/seal" + suffix
    if not rctx.attr.verify_cli_signature:
        return _download_unverified(rctx, url, output, version)
    if os == "darwin":
        return _download_verified_pkg(rctx, url, output)
    return _download_verified_binary(rctx, url, output, version)

def _seal_cli(rctx):
    local = rctx.getenv("SEAL_CLI_PATH")
    return rctx.path(local or _download_cli(rctx))

# --- Copying the lockfiles -----------------------------------------------------

def _patch_paths(text):
    """Files under `patchedDependencies`: `path:` in pnpm-lock.yaml (pnpm 10 and earlier), values in pnpm-workspace.yaml (pnpm 11)."""
    paths, inside = [], False
    for line in text.splitlines():
        if line and not line[0].isspace():
            inside = line.rstrip() == "patchedDependencies:"
            continue
        key, _, value = line.strip().partition(":")
        value = value.strip().strip("'\"")
        if inside and value.endswith(".patch") and key.strip("'\"") != "hash":
            paths.append(value)
    return paths

def _copy_patches(rctx, label, path, exported):
    """rules_js applies pnpm patches from the lockfile's repository, so they come along."""
    for patch in _patch_paths(rctx.read(path)):
        # A path, not a label: it may start with ./ or cross into a subpackage.
        patch = patch.removeprefix("./")
        patch_path = path.dirname.get_child(patch)
        rctx.watch(patch_path)
        if patch not in exported and patch_path.exists:
            _copy(rctx, patch_path, _dest(label).removesuffix(label.name) + patch)
            exported.append(patch)

def _copy_inputs(rctx):
    """Copies the lockfiles and their siblings. Returns the copied file names per package."""
    exported = {"": []}
    for label in list(rctx.attr.locks) + rctx.attr.siblings:
        path = rctx.path(label)
        rctx.watch(path)
        if not path.exists:
            continue
        _copy(rctx, path, _dest(label))
        exported.setdefault(label.package, []).append(label.name)
        if label.name.endswith((".yaml", ".yml")):
            _copy_patches(rctx, label, path, exported[label.package])
    return exported

# --- Running the Seal CLI ------------------------------------------------------

def _prepare_work_dir(rctx, index, label, cli_name):
    # The CLI names a new project after this folder, so it gets the name of the lockfile's folder in the repository.
    work = "{}/{}/{}".format(_WORK, index, label.package.split("/")[-1] or rctx.workspace_root.basename)
    _copy(rctx, label, work + "/" + cli_name)
    if rctx.attr.actions_file:
        _copy(rctx, rctx.attr.actions_file, work + "/.seal-actions.yml")

    # The CLI loads .seal-config.yml from the folder it fixes.
    if rctx.attr.config_file:
        _copy(rctx, rctx.attr.config_file, work + "/.seal-config.yml")
    return work

def _seal_lockfile(rctx, cli, env, required, index, label, cli_name):
    work = _prepare_work_dir(rctx, index, label, cli_name)
    cmd = [cli, "fix", "--mode", rctx.attr.mode, "--manifest-only", str(rctx.path(work))]
    result = rctx.execute(cmd, environment = env, timeout = 600, quiet = False)
    if result.return_code == 0:
        _copy(rctx, work + "/" + cli_name, _dest(label))
    elif required or rctx.attr.on_failure == "fail":
        fail("seal fix failed for {} (exit code {}):\n{}{}".format(label, result.return_code, result.stdout, result.stderr))
    else:
        print("WARNING: seal fix failed for {}; using it unsealed (exit code {}):\n{}{}".format(label, result.return_code, result.stdout, result.stderr))  # buildifier: disable=print

def _seal_lockfiles(rctx, token, required):
    cli = _seal_cli(rctx)
    env = {"SEAL_TOKEN": token, "SEAL_PROJECT": rctx.getenv("SEAL_PROJECT", ""), "SEAL_PROJECT_NAME": rctx.getenv("SEAL_PROJECT_NAME", "")}
    for index, (label, cli_name) in enumerate(rctx.attr.locks.items()):
        _seal_lockfile(rctx, cli, env, required, index, label, cli_name)
    rctx.delete(_WORK)

def _write_build_files(rctx, exported):
    for package, names in exported.items():
        rctx.file(
            package + "/BUILD.bazel" if package else "BUILD.bazel",
            "exports_files({}, visibility = [\"//visibility:public\"])\n".format(sorted(names)),
            executable = False,
        )

def _sealed_repository_impl(rctx):
    # Not rctx.getenv: Bazel would write the token to the repository's marker file, which
    # `bazel vendor` copies into the vendor directory, and print it when the value changes.
    token = rctx.os.environ.get("SEAL_TOKEN", "")
    required = rctx.getenv("SEAL_REQUIRED", "") in ["1", "true", "yes"]
    rctx.getenv("SEAL_EPOCH")  # Read only so that a new value runs this rule again.
    exported = _copy_inputs(rctx)
    if rctx.attr.config_file:
        rctx.watch(rctx.attr.config_file)
    if not token and required:
        fail("SEAL_REQUIRED is set but SEAL_TOKEN is empty. Export SEAL_TOKEN and SEAL_PROJECT in the shell that runs Bazel to seal this build.")
    if token:
        _seal_lockfiles(rctx, token, required)
    _write_build_files(rctx, exported)

sealed_repository = repository_rule(
    implementation = _sealed_repository_impl,
    attrs = {
        "locks": attr.label_keyed_string_dict(),
        "siblings": attr.label_list(),
        "mode": attr.string(),
        "actions_file": attr.label(),
        "config_file": attr.label(),
        "on_failure": attr.string(),
        "cli_version": attr.string(),
        "verify_cli_signature": attr.bool(default = True),
    },
    doc = "Copies lockfiles and seals them with the Seal CLI when SEAL_TOKEN is set.",
)
