#!/usr/bin/env bash
# End-to-end test of the seal_security module, with a stub `seal` CLI and a stub
# Seal artifact server (see stub/). Needs bazelisk (or BAZEL=bazel), python3 and
# network access to the npm registry and Maven Central.
#
# The stub server listens on 127.0.0.1 and Bazel reaches it through http_proxy
# under the host name bazel-stub.sealsecurity.io, so the credential helper is
# registered exactly as customers register it (*.sealsecurity.io).
set -euo pipefail
cd "$(dirname "$0")"

BAZEL="${BAZEL:-bazelisk}"
PORT="${SEAL_STUB_PORT:-18080}"
OUT="$PWD/stub/out"
PROJECT=e2e-project
TOKEN=e2e-token

unset SEAL_TOKEN SEAL_PROJECT SEAL_REQUIRED SEAL_EPOCH
export SEAL_CLI_PATH="$PWD/stub/seal"
export http_proxy="http://127.0.0.1:$PORT"

step() { printf '\n=== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$OUT"
rm -f "$OUT/cli.log" "$OUT/server.log"
python3 -I stub/make_fixtures.py "$OUT" "http://127.0.0.1:$PORT" http://bazel-stub.sealsecurity.io
python3 -I stub/server.py "$OUT" "$PORT" "$PROJECT" "$TOKEN" &
SERVER_PID=$!
sleep 1
kill -0 "$SERVER_PID" || fail "the stub server did not start"
cp pnpm-lock.yaml "$OUT/pnpm-lock.yaml.orig"
cp MODULE.bazel "$OUT/MODULE.bazel.orig"
cleanup() {
  local status=$?
  kill "$SERVER_PID"
  wait "$SERVER_PID" 2>/dev/null || true
  cp "$OUT/pnpm-lock.yaml.orig" pnpm-lock.yaml
  cp "$OUT/MODULE.bazel.orig" MODULE.bazel
  rm -rf .seal-config.yml patches
  exit "$status"
}
trap cleanup EXIT

cli_runs() { if [ -f "$OUT/cli.log" ]; then wc -l <"$OUT/cli.log" | tr -d ' '; else echo 0; fi; }
expect_runs() { [ "$(cli_runs)" = "$1" ] || fail "expected $1 seal CLI runs, got $(cli_runs) ($2)"; echo "ok: $(cli_runs) seal CLI runs ($2)"; }
expect_new_runs() { expect_runs $((BASE + $1)) "$2"; }
quiet() { "$@" >"$OUT/last.log" 2>&1 || { cat "$OUT/last.log" >&2; fail "command failed: $*"; }; }
run() { "$BAZEL" run "$@" 2>"$OUT/last.log" || { cat "$OUT/last.log" >&2; fail "bazel run $* failed"; }; }
build() { quiet "$BAZEL" build "$@" //apps/web //java:app; }
expect_output() {
  local out
  out=$(run "$1")
  echo "$out"
  grep -qxF "$2" <<<"$out" || fail "$1 should print '$2'"
}

step "No SEAL_TOKEN: the original lockfiles pass through"
expect_output //apps/web 'lodash 4.17.21'
expect_output //java:app 'commons-lang3 sealed: false'
expect_runs 0 "the CLI does not run without a token"

step "SEAL_REQUIRED=1 without SEAL_TOKEN fails the build"
if SEAL_REQUIRED=1 "$BAZEL" build //apps/web >"$OUT/required.log" 2>&1; then fail "build should fail"; fi
grep -q 'SEAL_REQUIRED is set but SEAL_TOKEN is empty' "$OUT/required.log" || fail "missing error message"
echo "ok: $(grep -m1 -o 'SEAL_REQUIRED is set[^.]*' "$OUT/required.log")"

# SEAL_E2E_PROBE: any SEAL_* variable in Bazel's environment reaches the CLI.
export SEAL_TOKEN="$TOKEN" SEAL_PROJECT="$PROJECT" SEAL_REQUIRED=1 SEAL_E2E_PROBE=reached

step "With SEAL_TOKEN: both lockfiles are sealed"
expect_output //apps/web 'lodash 4.17.21-sp1'
expect_output //apps/web 'Hello, Bazel!' >/dev/null
expect_output //java:app 'commons-lang3 sealed: true'
expect_runs 2 "one run per lockfile"
# The CLI names a new Seal project after the lockfile's folder: the workspace's, not a scratch folder.
[ "$(grep -c ' dir=e2e ' "$OUT/cli.log")" = 2 ] || fail "the CLI should run in a folder named after the workspace: $(cat "$OUT/cli.log")"
echo "ok: the CLI runs in a folder named e2e"
[ "$(grep -c ' probe=reached$' "$OUT/cli.log")" = 2 ] || fail "SEAL_E2E_PROBE did not reach the CLI: $(cat "$OUT/cli.log")"
echo "ok: SEAL_E2E_PROBE from Bazel's environment reached the CLI"

step "Bazel downloads the sealed artifacts with the credential helper's header"
# Fetch again with an empty repository cache so that Bazel has to download them.
empty_cache=$(mktemp -d)
quiet "$BAZEL" fetch --force --repository_cache="$empty_cache" --credential_helper_cache_duration=0 \
  --repo=@@aspect_rules_js++npm+npm__lodash__4.17.21 \
  --repo=@@rules_jvm_external++maven+org_apache_commons_commons_lang3_3_12_0_sp1
rm -rf "$empty_cache"
echo "seal CLI runs so far: $(cli_runs)"
grep 'user-agent=Bazel' "$OUT/server.log" || fail "Bazel never reached the stub server"
for path in /npm/lodash/-/lodash-4.17.21-sp1.tgz /maven/org/apache/commons/commons-lang3/3.12.0+sp1/commons-lang3-3.12.0+sp1.jar; do
  grep -q "^200 host=bazel-stub.sealsecurity.io path=$path authorization=valid user-agent=Bazel" "$OUT/server.log" ||
    fail "no authorized Bazel download of $path"
done
if grep 'user-agent=Bazel' "$OUT/server.log" | grep -qv '^200'; then fail "Bazel sent a request without valid credentials"; fi

step "The rules_img image contains the sealed lodash"
quiet "$BAZEL" build //apps/web:image --output_groups=+oci_layout \
  --@rules_img//img/settings:shallow_oci_layout=i_know_what_i_am_doing
found=""
for blob in bazel-bin/apps/web/image_oci_layout/blobs/sha256/*; do
  manifest=$(tar -tzf "$blob" 2>/dev/null | grep -E '/lodash@4\.17\.21/node_modules/lodash/package\.json$' || true)
  [ -n "$manifest" ] || continue
  found=$(tar -xzOf "$blob" "$manifest" | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')
  # grep without -q reads all of tar's output; with -q GNU tar fails on the closed pipe.
  tar -tzf "$blob" | grep '/lodash/SEALED_BY_SEAL_STUB$' >/dev/null || fail "sealed marker missing from the image"
done
[ "$found" = "4.17.21-sp1" ] || fail "image has lodash '$found', expected 4.17.21-sp1"
echo "ok: image layer has lodash $found"
echo "seal CLI runs so far: $(cli_runs)"

step "@sealed runs again only when its inputs change"
build
BASE=$(cli_runs)
build
expect_new_runs 0 "no change"
UNRELATED=1 build --repo_env=UNRELATED=1
expect_new_runs 0 "unrelated environment variable"
touch pnpm-lock.yaml maven_install.json package.json
build
expect_new_runs 0 "lockfiles touched, content unchanged"
SEAL_EPOCH=2 build
expect_new_runs 2 "SEAL_EPOCH changed"
SEAL_EPOCH=2 build
expect_new_runs 2 "SEAL_EPOCH unchanged"
echo "# e2e" >>pnpm-lock.yaml
SEAL_EPOCH=2 build
expect_new_runs 4 "pnpm-lock.yaml changed"
cp "$OUT/pnpm-lock.yaml.orig" pnpm-lock.yaml

echo 'project-name: e2e-from-config' >.seal-config.yml
printf '\nseal.config(config_file = "//:.seal-config.yml")\n' >>MODULE.bazel
SEAL_EPOCH=2 build
expect_new_runs 6 "pnpm-lock.yaml restored, config_file added"
[ "$(tail -2 "$OUT/cli.log" | grep -c "files=\['.seal-config.yml', ")" = 2 ] || fail "config_file was not copied next to the lockfiles: $(tail -2 "$OUT/cli.log")"
echo "ok: .seal-config.yml is next to each lockfile the CLI fixes"
echo '# edited' >>.seal-config.yml
SEAL_EPOCH=2 build
expect_new_runs 8 ".seal-config.yml edited"
touch .seal-config.yml
SEAL_EPOCH=2 build
expect_new_runs 8 ".seal-config.yml touched, content unchanged"
cp "$OUT/MODULE.bazel.orig" MODULE.bazel
rm .seal-config.yml
SEAL_EPOCH=2 build
expect_new_runs 10 "config_file removed"
# Bazel doesn't watch SEAL_TOKEN, so that its value is never recorded.
SEAL_EPOCH=2 SEAL_TOKEN=another-token build
expect_new_runs 10 "only SEAL_TOKEN changed"

# SEAL_REQUIRED changes here, which runs @sealed again, now with a rejected token.
SEAL_EPOCH=2 SEAL_TOKEN=wrong-token SEAL_REQUIRED= "$BAZEL" build //apps/web >"$OUT/wrong-token.log" 2>&1 && fail "a rejected token should fail the build"
grep -q 'seal (stub): could not download' "$OUT/wrong-token.log" || fail "the CLI did not run again with the rejected token"
expect_new_runs 10 "SEAL_REQUIRED changed, the CLI ran with a rejected token and failed before logging"
echo "ok: CLI failure fails the build by default"

step "pnpm patches are copied into @sealed, from a subpackage and with a leading ./"
mkdir -p patches
touch patches/BUILD.bazel
printf 'diff --git a/e2e.txt b/e2e.txt\nnew file mode 100644\n--- /dev/null\n+++ b/e2e.txt\n@@ -0,0 +1 @@\n+e2e\n' >patches/lodash.patch
printf '\npatchedDependencies:\n  lodash@4.17.21:\n    hash: e2e\n    path: ./patches/lodash.patch\n' >>pnpm-lock.yaml
SEAL_TOKEN= SEAL_REQUIRED= quiet "$BAZEL" fetch --repo=@sealed
sealed="$("$BAZEL" info output_base 2>/dev/null)/external/seal_security++seal+sealed"
cmp patches/lodash.patch "$sealed/patches/lodash.patch" || fail "the patch was not copied into @sealed"
grep -qF '"patches/lodash.patch"' "$sealed/BUILD.bazel" || fail "@sealed does not export patches/lodash.patch: $(cat "$sealed/BUILD.bazel")"
echo "ok: @sealed//:patches/lodash.patch is a copy of ./patches/lodash.patch, though patches/ is a package"
cp "$OUT/pnpm-lock.yaml.orig" pnpm-lock.yaml
rm -r patches

printf '\nAll checks passed.\n'
