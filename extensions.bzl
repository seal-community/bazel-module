"""The `seal` module extension: creates the `@sealed` repository with sealed copies of lockfiles."""

load("//private:sealed_repository.bzl", "sealed_repository")

_lock = tag_class(attrs = {"lock": attr.label(mandatory = True, doc = "The lockfile to seal.")})

_config = tag_class(attrs = {
    "mode": attr.string(default = "remote", values = ["local", "remote", "all"], doc = "`seal fix --mode`."),
    "actions_file": attr.label(doc = "`.seal-actions.yml`, for `mode = \"local\"`."),
    "config_file": attr.label(doc = "`.seal-config.yml` for the CLI. Environment variables (`SEAL_*`) take precedence over it."),
    "on_failure": attr.string(default = "fail", values = ["fail", "passthrough"], doc = "What to do when the CLI fails and SEAL_REQUIRED is not set."),
    "cli_version": attr.string(doc = "Seal CLI release to use instead of the latest one, e.g. \"0.3.401\". 0.3.398 or later."),
    "verify_cli_signature": attr.bool(default = True, doc = "Verify Seal's signature on the downloaded CLI. `False` skips the check and prints a warning."),
})

def _seal_impl(mctx):
    # Each lockfile maps to the file name the Seal CLI looks for.
    # Only the root module's tags count: @sealed mirrors the root repository's paths,
    # so a dependency's `//:pnpm-lock.yaml` would replace the root's.
    locks, siblings, config = {}, [], None
    for mod in [mod for mod in mctx.modules if mod.is_root]:
        for tag in mod.tags.pnpm:
            locks[tag.lock] = "pnpm-lock.yaml"

            # rules_js reads pnpm settings from the files next to the lockfile.
            # Each only once: Bazel 8 and earlier reject a label listed twice.
            siblings += [s for s in [tag.lock.same_package_label("package.json"), tag.lock.same_package_label("pnpm-workspace.yaml")] if s not in siblings]
        locks |= {tag.lock: "maven_install.json" for tag in mod.tags.maven}
        if mod.tags.config:
            config = mod.tags.config[0]
    sealed_repository(
        name = "sealed",
        locks = locks,
        siblings = siblings,
        mode = config.mode if config else "remote",
        actions_file = config.actions_file if config else None,
        config_file = config.config_file if config else None,
        on_failure = config.on_failure if config else "fail",
        cli_version = config.cli_version if config else "",
        verify_cli_signature = config.verify_cli_signature if config else True,
    )

    # The sealed lockfiles depend on SEAL_TOKEN and on Seal's current fixes, so the
    # result must not be recorded in MODULE.bazel.lock. In Bazel's terms, an extension
    # that is safe to leave out of the lockfile is a "reproducible" one.
    return mctx.extension_metadata(reproducible = True)

seal = module_extension(
    implementation = _seal_impl,
    tag_classes = {"pnpm": _lock, "maven": _lock, "config": _config},
)
