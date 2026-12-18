# Seal Security module for Bazel

Seal Security module for Bazel: seal your open-source dependencies at build time.

The module adds one repository, `@sealed`. It copies your lockfiles, runs the
[Seal CLI](https://github.com/seal-community/cli) on the copies
(`seal fix --lockfile`), and exports the result. Point your package rules at
`@sealed` instead of at your own lockfiles. Then every build uses Seal's sealed
versions of vulnerable packages, and you never commit a change per fix. All the
sealing logic stays in the CLI: modes, rules, `.seal-actions.yml`, silencing,
malicious-package checks, signature checks and reporting.

Your own lockfiles are never edited. Without `SEAL_TOKEN` (for example on a
developer laptop), `@sealed` holds unchanged copies, so builds work as before.

## Supported lockfiles

| Lockfile | Bazel rules | What the CLI changes in the copy |
| --- | --- | --- |
| `pnpm-lock.yaml` | [`rules_js`](https://github.com/aspect-build/rules_js) `npm_translate_lock` | The sealed package's `resolution`, which becomes the Seal tarball URL and its integrity hash. Package keys and the dependency graph stay the same. |
| `maven_install.json` | [`rules_jvm_external`](https://github.com/bazel-contrib/rules_jvm_external) `maven.install` | The artifact's version (`+spN`) and checksum. The artifact is also listed under Seal's repository. |

Container images built from these targets, for example with `rules_img` or
`rules_oci`, contain the sealed packages without any extra setup.

## Setup

### `MODULE.bazel`

```starlark
bazel_dep(name = "seal_security", version = "0.1.0")

seal = use_extension("@seal_security//:extensions.bzl", "seal")
seal.pnpm(lock = "//:pnpm-lock.yaml")
seal.maven(lock = "//:maven_install.json")
use_repo(seal, "sealed")

npm = use_extension("@aspect_rules_js//npm:extensions.bzl", "npm")
npm.npm_translate_lock(
    name = "npm",
    pnpm_lock = "@sealed//:pnpm-lock.yaml",  # was "//:pnpm-lock.yaml"
    # ... your other attributes stay the same
)
use_repo(npm, "npm")

maven = use_extension("@rules_jvm_external//:extensions.bzl", "maven")
maven.install(
    lock_file = "@sealed//:maven_install.json",  # was "//:maven_install.json"
    # ... your other attributes stay the same
)
use_repo(maven, "maven")
```

Add one `seal.pnpm` or `seal.maven` tag per lockfile, in the root module (tags in other modules are ignored). Each lockfile keeps its
path and name inside `@sealed`, so `//frontend:pnpm-lock.yaml` becomes
`@sealed//frontend:pnpm-lock.yaml`. Any file name works, including
rules_jvm_external's default `rules_jvm_external++maven+maven_install.json`. For pnpm, the module also copies the
`package.json` and `pnpm-workspace.yaml` next to the lockfile, because
`rules_js` reads pnpm settings such as `onlyBuiltDependencies` from them.
Workspace packages still link from your own repository.

Before the module is in the Bazel Central Registry, use a release archive:

```starlark
bazel_dep(name = "seal_security", version = "0.1.0")
archive_override(
    module_name = "seal_security",
    integrity = "sha256-...",
    strip_prefix = "bazel-module-0.1.0",
    urls = ["https://github.com/seal-community/bazel-module/archive/refs/tags/v0.1.0.tar.gz"],
)
```

### `.bazelrc`: credentials for Seal's artifact servers

Bazel downloads sealed packages from Seal's artifact servers, which need your
Seal credentials. Copy [`seal-credential-helper`](seal-credential-helper) into
your repository (for example to `tools/seal-credential-helper`, executable) and
register it for Seal's hosts only:

```
common --credential_helper=*.sealsecurity.io=%workspace%/tools/seal-credential-helper
```

Bazel runs the helper with the environment of the shell that started the
`bazel` command. The helper reads `SEAL_PROJECT` and `SEAL_TOKEN` from it and
answers with `Authorization: Basic base64(SEAL_PROJECT:SEAL_TOKEN)`. It returns
no credentials for hosts outside `sealsecurity.io`, or when `SEAL_TOKEN` is not
set. It is a POSIX shell script, so it does not run on Windows.

Bazel caches each helper answer for 30 minutes (`--credential_helper_cache_duration`).
If you set or change `SEAL_TOKEN` while a Bazel server is running, run
`bazel shutdown` first.

Build machines must reach `npm.sealsecurity.io` and `maven.sealsecurity.io`
(Bazel downloads the sealed packages from there), and the Seal endpoints the CLI
uses (`cli.sealsecurity.io`, `authorization.sealsecurity.io`).

### CI

Set the variables in the environment of the `bazel` command. No flags are
needed:

```sh
export SEAL_TOKEN=...      # from your CI secret store
export SEAL_PROJECT=...
export SEAL_REQUIRED=1
export SEAL_EPOCH="$(date -u +%F)"   # optional: picks up new sealed versions daily
bazel build //...
```

Don't pass the token as `--repo_env=SEAL_TOKEN=<value>`. The credential helper
doesn't see `--repo_env` values, so downloads from Seal fail with 401, and the
token is written to the build logs. If you want to list the variables
explicitly, use the name-only form, which reads the value from the environment:
`--repo_env=SEAL_TOKEN`.

## Environment variables

| Variable | Effect |
| --- | --- |
| `SEAL_TOKEN` | Seal access token. When it is not set, `@sealed` holds unchanged copies of the lockfiles. |
| `SEAL_PROJECT` | Seal project ID. The CLI uses it to report and pick fixes, and the credential helper uses it as the user name. |
| `SEAL_PROJECT_NAME` | Name for a new Seal project. Without it, the CLI names the project after the lockfile's folder, or your workspace folder for a lockfile at the root. |
| `SEAL_REQUIRED` | `1` fails the build when `SEAL_TOKEN` is missing or the CLI fails. Set it in CI, so a misconfigured job can't ship an unsealed build. |
| `SEAL_EPOCH` | Any value. A new value runs the CLI again, which picks up versions Seal sealed since the last run. |
| `SEAL_CLI_PATH` | Absolute path to a local `seal` binary to use instead of the pinned release. For development. |

Every other `SEAL_*` variable in the environment of the `bazel` command also
reaches the CLI, so CLI settings can be set the way the CLI documents them.
They can also come from a `.seal-config.yml` (see `config_file` below).
Environment variables take precedence over it.

`@sealed` runs again only when a lockfile's content (or the copied
`package.json` / `pnpm-workspace.yaml`, or `config_file`) changes, or when one
of the variables above other than `SEAL_TOKEN` changes. Otherwise Bazel reuses
the result, including after a server restart. Changing another `SEAL_*`
variable doesn't run it again.

Changing only `SEAL_TOKEN` doesn't run `@sealed` again. Bazel records the value
of each variable it watches in its marker files, which `bazel vendor` copies,
and prints it when it changes, so the module deliberately doesn't watch the
token. After you add a token on a machine that already built without one, change
`SEAL_EPOCH` or run `bazel fetch --force` to seal the next build. With
`SEAL_REQUIRED=1`, a build without a token fails, so there is no unsealed
result to reuse.

## Settings

Optional, in the root module:

```starlark
seal.config(
    mode = "remote",        # seal fix --mode: "remote" (rules set in Seal), "local" or "all"
    actions_file = "//:.seal-actions.yml",  # for mode = "local"
    config_file = "//:.seal-config.yml",    # the CLI's settings file
    on_failure = "fail",    # or "passthrough": use the original lockfile when the CLI fails
    cli_version = "0.3.401",
    cli_sha256 = {
        "darwin-amd64": "...",
        "darwin-arm64": "...",
        "linux-amd64": "...",
        "linux-arm64": "...",
        "windows-amd64": "...",
    },
)
```

- `config_file` is copied next to each lockfile as `.seal-config.yml`, where the
  CLI loads it, and an edit to it runs `@sealed` again. Without it, the CLI
  sees no `.seal-config.yml`, because it runs on copies of the lockfiles. Don't
  put the token in it: the file is copied into Bazel's output base.
- `on_failure` applies when Seal is unreachable or the CLI fails. With
  `SEAL_REQUIRED=1` the build fails either way.
- Each module release pins a CLI version and its checksums. Set `cli_version`
  and `cli_sha256` to use another CLI release without waiting for a module
  release. The macOS release is a `.pkg`. The module unpacks it with `pkgutil`
  and doesn't install anything.

## Local development

- With no `SEAL_TOKEN`, builds use your lockfiles unchanged, as they did before.
- With `SEAL_TOKEN` and `SEAL_PROJECT` exported, builds are sealed like in CI.
  The CLI's output is printed while `@sealed` is fetched.
- To try a CLI build, export `SEAL_CLI_PATH=/abs/path/to/seal`.

## Notes

- Bzlmod only, Bazel 7.1 or later.
- `@sealed` is not recorded in `MODULE.bazel.lock`, so tokens and sealed
  versions never end up in it.
- Re-pinning works as before: `REPIN=1 bazel run @maven//:pin` resolves from
  `maven.install` and writes your own `maven_install.json` (the same path in
  your repository), never a sealed one.
- `npm_translate_lock(update_pnpm_lock = True)` is not supported with a lockfile
  from `@sealed`. Update `pnpm-lock.yaml` with `pnpm install --lockfile-only`.

## Limitations

- A pnpm patch (`patchedDependencies`) whose lines changed in the sealed
  version doesn't apply, and the fetch fails.
- A sealed Maven artifact gets a new version (`+spN`), so versioned labels such
  as `@maven//:<group>_<artifact>_<version>` change. Use the unversioned labels
  (`@maven//:<group>_<artifact>`).
- Only plain jars are sealed in `maven_install.json`. Shaded copies of a
  package inside another jar are not sealed.
- Silence rules are not applied in lockfile mode.

## Testing

[`e2e/`](e2e) is a Bzlmod workspace that uses the module: a pnpm workspace
(an app that depends on a workspace library) through `rules_js`, a Java binary
through `rules_jvm_external`, and an image of the app built with `rules_img`.
[`e2e/test.sh`](e2e/test.sh) runs it with a stub `seal` CLI and a stub Seal
artifact server that requires the credential helper's header. It checks the
unsealed and sealed builds, the image contents, and when `@sealed` runs again.

```sh
cd e2e && ./test.sh
```

[`e2e/live_test.sh`](e2e/live_test.sh) runs the same workspace against Seal's
real backend and artifact servers with your token: no stub. It checks what
ships, not only the lockfiles: [`e2e/tools`](e2e/tools) downloads the sealed
packages independently and compares them byte for byte with the app's runfiles,
the Java classpath and `_deploy.jar`, and the JS and Java images. It also checks
`rules_jvm_external` lock formats v2 and v3, `config_file`, and the CLI's
Gradle flow on [`e2e/gradle`](e2e/gradle). It needs a CLI with
`seal fix --lockfile`, and it doesn't run in CI.

```sh
export SEAL_TOKEN=... SEAL_PROJECT=...
cd e2e && SEAL_CLI_PATH=/abs/path/to/seal ./live_test.sh
```

## License

[MIT](LICENSE)
