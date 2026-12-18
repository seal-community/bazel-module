"""Repository rule behind `@sealed`: copies the lockfiles and runs `seal fix --manifest-only` on them."""

CLI_VERSION = "0.3.400"

# sha256 of the release assets of seal-community/cli at CLI_VERSION.
CLI_SHA256 = {
    "darwin-amd64": "21f66f57a9e299f45df87f7b037f949e5770ac900253a118c48e9f9130656c2d",
    "darwin-arm64": "79edb6e3dec7a5b2fe7bc2e153e13bff52fdf9d55f5cc5fdd0bd3285da45b3b2",
    "linux-amd64": "09f19e2941af26fe980497e637cdb4703720be88ac98d1aac41cbf500cc9e626",
    "linux-arm64": "12cc5adea08557eb8ed38905a6b96137772289a365a3877f3c3e1b6d3518e498",
    "windows-amd64": "fde9acbcf048866cfadf72ab09b244f38681f7dfa395eda4f0805c3826c091b4",
}

_WORK = ".seal"

def _platform(rctx):
    os = rctx.os.name.lower()
    os = "darwin" if os.startswith("mac") else "windows" if os.startswith("windows") else "linux"
    return os + "-" + ("arm64" if rctx.os.arch in ["aarch64", "arm64"] else "amd64")

def _seal_cli(rctx):
    local = rctx.getenv("SEAL_CLI_PATH")
    if local:
        return rctx.path(local)
    version = rctx.attr.cli_version or CLI_VERSION
    sha256 = (rctx.attr.cli_sha256 if rctx.attr.cli_version else CLI_SHA256).get(_platform(rctx), "")
    suffix = {"darwin": ".pkg", "windows": ".exe"}.get(_platform(rctx).split("-")[0], "")
    rctx.download(
        url = "https://github.com/seal-community/cli/releases/download/v{0}/seal-{1}-v{0}{2}".format(version, _platform(rctx), suffix),
        output = _WORK + "/cli/seal" + suffix,
        sha256 = sha256,
        executable = True,
    )
    if suffix != ".pkg":
        return rctx.path(_WORK + "/cli/seal" + suffix)

    # The macOS release is an installer package; pkgutil unpacks it without installing.
    result = rctx.execute(["pkgutil", "--expand-full", _WORK + "/cli/seal.pkg", _WORK + "/cli/pkg"])
    if result.return_code != 0:
        fail("Could not unpack the Seal CLI: " + result.stderr)
    return rctx.path(_WORK + "/cli/pkg/Payload/seal")

def _dest(label):
    return label.package + "/" + label.name if label.package else label.name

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

def _sealed_repository_impl(rctx):
    # Not rctx.getenv: Bazel would write the token to the repository's marker file, which
    # `bazel vendor` copies into the vendor directory, and print it when the value changes.
    token = rctx.os.environ.get("SEAL_TOKEN", "")
    required = rctx.getenv("SEAL_REQUIRED", "") in ["1", "true", "yes"]
    rctx.getenv("SEAL_EPOCH")  # Read only so that a new value runs this rule again.

    exported = {"": []}
    for label in list(rctx.attr.locks) + rctx.attr.siblings:
        path = rctx.path(label)
        rctx.watch(path)
        if path.exists:
            rctx.file(_dest(label), rctx.read(path), executable = False)
            exported.setdefault(label.package, []).append(label.name)

            # rules_js applies pnpm patches from the lockfile's repository, so they come along.
            if label.name.endswith((".yaml", ".yml")):
                for patch in _patch_paths(rctx.read(path)):
                    # A path, not a label: it may start with ./ or cross into a subpackage.
                    patch = patch.removeprefix("./")
                    patch_path = path.dirname.get_child(patch)
                    rctx.watch(patch_path)
                    if patch not in exported[label.package] and patch_path.exists:
                        rctx.file(_dest(label).removesuffix(label.name) + patch, rctx.read(patch_path), executable = False)
                        exported[label.package].append(patch)

    if rctx.attr.config_file:
        rctx.watch(rctx.attr.config_file)

    if not token and required:
        fail("SEAL_REQUIRED is set but SEAL_TOKEN is empty. Export SEAL_TOKEN and SEAL_PROJECT in the shell that runs Bazel to seal this build.")
    if token:
        cli = _seal_cli(rctx)
        env = {"SEAL_TOKEN": token, "SEAL_PROJECT": rctx.getenv("SEAL_PROJECT", ""), "SEAL_PROJECT_NAME": rctx.getenv("SEAL_PROJECT_NAME", "")}
        for i, (label, cli_name) in enumerate(rctx.attr.locks.items()):
            # The CLI names a new project after this folder, so it gets the name of the lockfile's folder in the repository.
            work = "{}/{}/{}".format(_WORK, i, label.package.split("/")[-1] or rctx.workspace_root.basename)
            rctx.file(work + "/" + cli_name, rctx.read(label), executable = False)
            if rctx.attr.actions_file:
                rctx.file(work + "/.seal-actions.yml", rctx.read(rctx.attr.actions_file), executable = False)

            # The CLI loads .seal-config.yml from the folder it fixes.
            if rctx.attr.config_file:
                rctx.file(work + "/.seal-config.yml", rctx.read(rctx.attr.config_file), executable = False)
            cmd = [cli, "fix", "--mode", rctx.attr.mode, "--manifest-only", str(rctx.path(work))]
            result = rctx.execute(cmd, environment = env, timeout = 600, quiet = False)
            if result.return_code == 0:
                rctx.file(_dest(label), rctx.read(work + "/" + cli_name), executable = False)
            elif required or rctx.attr.on_failure == "fail":
                fail("seal fix failed for {} (exit code {}):\n{}{}".format(label, result.return_code, result.stdout, result.stderr))
            else:
                print("WARNING: seal fix failed for {}; using it unsealed (exit code {}):\n{}{}".format(label, result.return_code, result.stdout, result.stderr))  # buildifier: disable=print
        rctx.delete(_WORK)

    for package, names in exported.items():
        rctx.file(
            package + "/BUILD.bazel" if package else "BUILD.bazel",
            "exports_files({}, visibility = [\"//visibility:public\"])\n".format(sorted(names)),
            executable = False,
        )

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
        "cli_sha256": attr.string_dict(),
    },
    doc = "Copies lockfiles and seals them with the Seal CLI when SEAL_TOKEN is set.",
)
