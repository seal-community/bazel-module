#!/usr/bin/env bash
# Live end-to-end test of the seal_security module against Seal's backend and
# artifact servers: the real `seal fix --lockfile`, and Bazel downloading the
# sealed packages from npm.sealsecurity.io and maven.sealsecurity.io through the
# credential helper. No proxy, no stub. Then real `seal fix` on a Gradle project.
#
# Needs SEAL_TOKEN in the environment (skipped otherwise), and a Seal CLI with
# `seal fix --lockfile`: SEAL_CLI_PATH, or the CLI release the module pins.
# Not run in CI: this repository is public and has no Seal token.
#
#   SEAL_TOKEN=... [SEAL_PROJECT=bazel-e2e] [SEAL_CLI_PATH=/abs/seal] [USE_BAZEL_VERSION=8.x] ./live_test.sh
#
# Bazel runs in a copy of this workspace (LIVE_DIR) with seal.config(mode = "all"),
# so every available sealed version is applied. It also pins maven_install.json
# with rules_jvm_external 7.2 (lock format v3) and 6.9 (v2) and builds those
# through @sealed (LIVE_OLD_LOCK_FORMATS=0 skips that). Gradle runs in a copy of gradle/.
# Never prints the token.
set -euo pipefail
cd "$(dirname "$0")"
E2E="$PWD"
ROOT="$(cd .. && pwd)"

if [ -z "${SEAL_TOKEN:-}" ]; then
  echo "SKIP: SEAL_TOKEN is not set"
  exit 0
fi

BAZEL="${BAZEL:-bazelisk}"
VERSION="${USE_BAZEL_VERSION:-$(cat .bazelversion)}"
LIVE_DIR="${LIVE_DIR:-${TMPDIR:-/tmp}/seal-bazel-live/bazel-$VERSION}"
export USE_BAZEL_VERSION="$VERSION" SEAL_PROJECT="${SEAL_PROJECT:-bazel-e2e}"
export SEAL_TOKEN
unset SEAL_REQUIRED SEAL_EPOCH http_proxy https_proxy

step() { printf '\n=== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# --- The Seal CLI -----------------------------------------------------------
mkdir -p "$LIVE_DIR"
OUT="$LIVE_DIR/out"
rm -rf "$OUT"
mkdir -p "$OUT"
if [ -n "${SEAL_CLI_PATH:-}" ]; then
  CLI="$SEAL_CLI_PATH"
else
  # The CLI release the module pins, unpacked the way the module unpacks it.
  pinned=$(sed -n 's/^CLI_VERSION = "\(.*\)"/\1/p' "$ROOT/private/sealed_repository.bzl")
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) asset="seal-darwin-arm64-v$pinned.pkg" ;;
    Darwin-x86_64) asset="seal-darwin-amd64-v$pinned.pkg" ;;
    Linux-aarch64 | Linux-arm64) asset="seal-linux-arm64-v$pinned" ;;
    *) asset="seal-linux-amd64-v$pinned" ;;
  esac
  curl -fsSL -o "$OUT/$asset" "https://github.com/seal-community/cli/releases/download/v$pinned/$asset"
  if [[ "$asset" == *.pkg ]]; then
    pkgutil --expand-full "$OUT/$asset" "$OUT/pkg" >/dev/null
    CLI="$OUT/pkg/Payload/seal"
  else
    CLI="$OUT/$asset"
    chmod +x "$CLI"
  fi
fi
if ! "$CLI" fix --help 2>&1 | grep -- '--lockfile' >/dev/null; then
  echo "SKIP: $CLI ($("$CLI" version 2>/dev/null | head -1)) has no 'seal fix --lockfile'; set SEAL_CLI_PATH to a CLI that has it"
  exit 0
fi
echo "Seal CLI: $CLI ($("$CLI" version 2>/dev/null | head -1))"
echo "Bazel: $VERSION, workspace copy: $LIVE_DIR/ws, SEAL_PROJECT=$SEAL_PROJECT"

# A wrapper that counts the CLI runs. SEAL_CLI_PATH stays the same for the whole
# test, so it never re-runs @sealed by itself.
cat >"$LIVE_DIR/seal" <<EOF
#!/bin/sh
echo "\$(date +%s) \$*" >>"$OUT/cli.log"
exec "$CLI" "\$@"
EOF
chmod +x "$LIVE_DIR/seal"
export SEAL_CLI_PATH="$LIVE_DIR/seal"

# --- The workspace copy ------------------------------------------------------
WS="$LIVE_DIR/ws"
mkdir -p "$WS"
rsync -a --delete --exclude '/bazel-*' --exclude '/stub/out' --exclude '/gradle' --exclude '/MODULE.bazel.lock' "$E2E/" "$WS/"
# $1: extra seal.config attributes.
configure() {
  sed "s|^    path = \"..\",|    path = \"$ROOT\",|" "$E2E/MODULE.bazel" >"$WS/MODULE.bazel"
  printf '\nseal.config(mode = "all"%s)\n' "${1:-}" >>"$WS/MODULE.bazel"
}
configure
cd "$WS"

cli_runs() { if [ -f "$OUT/cli.log" ]; then wc -l <"$OUT/cli.log" | tr -d ' '; else echo 0; fi; }
expect_new_runs() { [ "$(cli_runs)" = $((BASE + $1)) ] || fail "expected $1 new seal CLI runs, got $(($(cli_runs) - BASE)) ($2)"; ok "$1 new seal CLI runs ($2)"; }
log() { echo "$OUT/$1.log"; }
quiet() { local name=$1; shift; "$@" >"$(log "$name")" 2>&1 || { cat "$(log "$name")" >&2; fail "command failed: $*"; }; }
run() { local name=$1; shift; "$BAZEL" run "$@" 2>"$(log "$name")" || { cat "$(log "$name")" >&2; fail "bazel run $* failed"; }; }
expect_output() {
  local out
  out=$(run "$1" "$2")
  echo "$out" | sed 's/^/  | /'
  grep -qxF "$3" <<<"$out" || fail "$2 should print '$3'"
}
no_lock_errors() {
  if grep -iE 'invalid signature|stale input metadata|lock file.*(invalid|out of date)|integrity|checksum' "$1" | grep -v 'Downloading\|Fetching'; then
    fail "rules_jvm_external or rules_js rejected a lockfile (see above, $1)"
  fi
}
sealed_dir() { echo "$("$BAZEL" info output_base 2>/dev/null)/external/seal_security++seal+sealed"; }
restart() { "$BAZEL" shutdown 2>/dev/null; }  # the credential helper's answers are cached per server

# --- No token ----------------------------------------------------------------
step "No SEAL_TOKEN: the lockfiles pass through unchanged"
restart
(
  unset SEAL_TOKEN
  expect_output no-token-web //apps/web 'lodash 4.17.21'
  expect_output no-token-java //java:app 'commons-lang3 version: 3.12.0'
  cmp "$(sealed_dir)/pnpm-lock.yaml" pnpm-lock.yaml || fail "@sealed//:pnpm-lock.yaml differs from the original"
  cmp "$(sealed_dir)/maven_install.json" maven_install.json || fail "@sealed//:maven_install.json differs from the original"
  ok "@sealed holds unchanged copies of pnpm-lock.yaml and maven_install.json"
  [ "$(cli_runs)" = 0 ] || fail "the CLI ran without a token"
  ok "the CLI did not run"

  step "SEAL_REQUIRED=1 without SEAL_TOKEN fails the build"
  if SEAL_REQUIRED=1 "$BAZEL" build //apps/web >"$(log required)" 2>&1; then fail "the build should fail"; fi
  grep -q 'SEAL_REQUIRED is set but SEAL_TOKEN is empty' "$(log required)" || { cat "$(log required)"; fail "missing error message"; }
  ok "$(grep -m1 -o 'SEAL_REQUIRED is set but SEAL_TOKEN is empty[^.]*' "$(log required)")"
)

# --- Sealed ------------------------------------------------------------------
step "With SEAL_TOKEN: seal fix --lockfile runs against Seal's backend"
restart
export SEAL_REQUIRED=1
quiet sealed-fetch "$BAZEL" build //apps/web //java:app
tr '\r' '\n' <"$(log sealed-fetch)" | grep -oE '[^ ]+ replaced with [^ ]+|CVE-[0-9-]+ remediated|Fixed [0-9]+ packages?' | sed 's/^/  | /'
[ "$(cli_runs)" = 2 ] || fail "expected 2 seal CLI runs (one per lockfile), got $(cli_runs)"
ok "2 seal CLI runs, one per lockfile"
SEALED="$(sealed_dir)"

step "@sealed//:pnpm-lock.yaml points lodash at Seal's tarball"
diff pnpm-lock.yaml "$SEALED/pnpm-lock.yaml" | sed 's/^/  | /' || true
lodash_resolution=$(grep -A1 '^  lodash@4.17.21:$' "$SEALED/pnpm-lock.yaml" | tail -1)
grep -qE 'integrity: sha512-[A-Za-z0-9+/=]+, tarball: https://npm\.sealsecurity\.io/lodash/-/lodash-4\.17\.21-sp1\.tgz' <<<"$lodash_resolution" ||
  fail "unexpected lodash resolution: $lodash_resolution"
ok "lodash resolution: $(sed 's/^ *//' <<<"$lodash_resolution")"
expect_output sealed-web //apps/web 'lodash 4.17.21-sp1'

step "@sealed//:maven_install.json has commons-lang3 3.12.0+sp1 under Seal's repository"
python3 -I - "$SEALED/maven_install.json" <<'EOF'
import json, sys
lock = json.load(open(sys.argv[1]))
rows = {row[0].rsplit(":", 1)[0]: row for row in lock["artifacts"]}
row = rows["org.apache.commons:commons-lang3"]
assert row[0] == "org.apache.commons:commons-lang3:3.12.0+sp1", row
assert "org.apache.commons:commons-lang3" in lock["repositories"]["https://maven.sealsecurity.io/"], lock["repositories"]
print(f"  | lock version {lock['version']}: {json.dumps(row)}")
print(f"  | https://maven.sealsecurity.io/: {lock['repositories']['https://maven.sealsecurity.io/']}")
EOF
expect_output sealed-java //java:app 'commons-lang3 version: 3.12.0+sp1'
for f in sealed-fetch sealed-web sealed-java; do no_lock_errors "$(log "$f")"; done
ok "rules_jvm_external and rules_js accepted the sealed lockfiles"

step "Bazel downloads the sealed artifacts from Seal, checked against the lockfile"
# An empty repository cache makes Bazel download them again.
empty_cache=$(mktemp -d)
lodash_repo=aspect_rules_js++npm+npm__lodash__4.17.21
lang3_repo=rules_jvm_external++maven+org_apache_commons_commons_lang3_3_12_0_sp1
quiet download "$BAZEL" fetch --force --repository_cache="$empty_cache" --repo="@@$lodash_repo" --repo="@@$lang3_repo"
repos=$("$BAZEL" mod show_repo "@@$lodash_repo" "@@$lang3_repo" 2>/dev/null)
grep -E '^  (url|urls|integrity|sha256) ' <<<"$repos" | sed 's/^/  | /'
grep -qF 'url = "https://npm.sealsecurity.io/lodash/-/lodash-4.17.21-sp1.tgz"' <<<"$repos" || fail "lodash is not fetched from npm.sealsecurity.io"
grep -qF '"https://maven.sealsecurity.io/org/apache/commons/commons-lang3/3.12.0+sp1/commons-lang3-3.12.0+sp1.jar"' <<<"$repos" || fail "commons-lang3 is not fetched from maven.sealsecurity.io"
external="$("$BAZEL" info output_base 2>/dev/null)/external"
# Bazel 8.3+ keeps repository contents in the repository cache and links them from external/.
jar=$(find -L "$external/$lang3_repo/" -name 'commons-lang3-3.12.0+sp1.jar' | head -1)
[ -n "$jar" ] || fail "the sealed jar was not downloaded"
echo "  | ${jar#"$external/"}"
unzip -p "$jar" META-INF/MANIFEST.MF | tr -d '\r' | grep -E '^Implementation-Version: 3\.12\.0\+sp1' | sed 's/^/  | /' || fail "the downloaded jar is not 3.12.0+sp1"
lodash_tgz="$external/$lodash_repo/package.tgz"
[ -f "$lodash_tgz" ] || fail "the sealed lodash was not downloaded"
tgz_integrity="sha512-$(openssl dgst -sha512 -binary "$lodash_tgz" | base64 | tr -d '\n')"
echo "  | $lodash_repo/package.tgz: $tgz_integrity, $(tar -xzOf "$lodash_tgz" package/package.json | grep -m1 '"version"' | sed 's/^ *//')"
grep -qF "integrity: $tgz_integrity, tarball:" <<<"$lodash_resolution" || fail "the downloaded lodash does not match the lockfile's integrity"
tar -xzOf "$lodash_tgz" package/package.json | grep '"version": "4.17.21-sp1"' >/dev/null || fail "the downloaded lodash is not 4.17.21-sp1"
rm -rf "$empty_cache"
# Fetch them again into the regular repository cache, since external/ linked into the one just deleted.
quiet refetch "$BAZEL" fetch --force --repo="@@$lodash_repo" --repo="@@$lang3_repo"
ok "Bazel downloaded both sealed artifacts from Seal and they matched the lockfile's integrity/sha256"

step "The rules_img image contains the sealed lodash"
quiet image "$BAZEL" build //apps/web:image --output_groups=+oci_layout \
  --@rules_img//img/settings:shallow_oci_layout=i_know_what_i_am_doing
found=""
for blob in bazel-bin/apps/web/image_oci_layout/blobs/sha256/*; do
  manifest=$(tar -tzf "$blob" 2>/dev/null | grep -E '/lodash@4\.17\.21/node_modules/lodash/package\.json$' || true)
  [ -n "$manifest" ] || continue
  found=$(tar -xzOf "$blob" "$manifest" | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')
  echo "  | $(basename "$blob"): $manifest"
done
[ "$found" = "4.17.21-sp1" ] || fail "image has lodash '$found', expected 4.17.21-sp1"
ok "image layer has lodash \"version\": \"$found\""

# --- Re-runs -----------------------------------------------------------------
step "SEAL_EPOCH: a new value runs the CLI again, the same one doesn't"
BASE=$(cli_runs)
SEAL_EPOCH=live-1 quiet epoch-1 "$BAZEL" build //apps/web //java:app
expect_new_runs 2 "new SEAL_EPOCH"
SEAL_EPOCH=live-1 quiet epoch-2 "$BAZEL" build //apps/web //java:app
expect_new_runs 2 "same SEAL_EPOCH"

# --- Bad token ---------------------------------------------------------------
step "A rejected token fails the build"
restart
BASE=$(cli_runs)
if SEAL_TOKEN=not-a-valid-token SEAL_REQUIRED= "$BAZEL" build //apps/web >"$(log bad-token)" 2>&1; then
  fail "a rejected token should fail the build"
fi
grep -E 'seal fix failed for|Error:' "$(log bad-token)" | head -5 | sed 's/^/  | /'
grep -q 'seal fix failed for' "$(log bad-token)" || fail "missing 'seal fix failed' error"
ok "the build failed with a clear error"

step "A rejected token with on_failure = \"passthrough\" uses the original lockfiles"
configure ', on_failure = "passthrough"'
(
  export SEAL_TOKEN=not-a-valid-token
  unset SEAL_REQUIRED
  expect_output bad-token-web //apps/web 'lodash 4.17.21'
  expect_output bad-token-java //java:app 'commons-lang3 version: 3.12.0'
  grep -h 'WARNING: seal fix failed for' "$(log bad-token-web)" "$(log bad-token-java)" | head -2 | sed 's/^/  | /'
  grep -q 'WARNING: seal fix failed for' "$(log bad-token-web)" "$(log bad-token-java)" || fail "missing passthrough warning"
  cmp "$(sealed_dir)/pnpm-lock.yaml" pnpm-lock.yaml || fail "@sealed//:pnpm-lock.yaml should be the original"
  ok "passthrough: the original lockfiles were used"
)
configure
restart

# --- Older rules_jvm_external lock formats ------------------------------------
# Pins maven_install.json with an older rules_jvm_external (its Bzlmod default file
# name), then builds it through @sealed. $1: rules_jvm_external version, $2: lock
# format it writes, $3: the rules_java version it needs (empty: unchanged).
old_lock_format() {
  local rje=$1 format=$2 rules_java=$3 ws="$LIVE_DIR/rje-$1" lock="rules_jvm_external++maven+maven_install.json"
  step "rules_jvm_external $rje: lock format v$format, pinned now, then sealed"
  mkdir -p "$ws"
  rsync -a --delete --exclude '/bazel-*' --exclude '/stub/out' --exclude '/gradle' --exclude '/MODULE.bazel.lock' \
    --exclude '/maven_install.json' "$E2E/" "$ws/"
  # $1: "pin" leaves lock_file out, so that rules_jvm_external pins to its default file.
  module() {
    python3 -I - "$E2E/MODULE.bazel" "$ws/MODULE.bazel" "$ROOT" "$rje" "$rules_java" "$lock" "$1" <<'PY'
import re, sys
src, dst, root, rje, rules_java, lock, phase = sys.argv[1:]
text = open(src).read().replace('    path = "..",', f'    path = "{root}",')
text = re.sub(r'"rules_jvm_external", version = "[^"]*"', f'"rules_jvm_external", version = "{rje}"', text)
if rules_java:
    text = re.sub(r'"rules_java", version = "[^"]*"', f'"rules_java", version = "{rules_java}"', text)
text = text.replace('seal.maven(lock = "//:maven_install.json")', f'seal.maven(lock = "//:{lock}")')
text = text.replace('    lock_file = "@sealed//:maven_install.json",\n', "" if phase == "pin" else f'    lock_file = "@sealed//:{lock}",\n')
open(dst, "w").write(text + '\nseal.config(mode = "all")\n')
PY
  }
  module pin
  (cd "$ws" && env -u SEAL_TOKEN -u SEAL_REQUIRED "$BAZEL" run @maven//:pin >"$(log "rje-$rje-pin")" 2>&1 && "$BAZEL" shutdown 2>/dev/null) ||
    { cat "$(log "rje-$rje-pin")" >&2; fail "could not pin with rules_jvm_external $rje"; }
  grep -q "\"version\": \"$format\"" "$ws/$lock" || fail "rules_jvm_external $rje did not write a v$format lock file"
  ok "rules_jvm_external $rje pinned $lock (v$format)"
  module sealed
  local out
  out=$(cd "$ws" && "$BAZEL" run //java:app 2>"$(log "rje-$rje")") || { cat "$(log "rje-$rje")" >&2; fail "the sealed build failed with rules_jvm_external $rje"; }
  echo "$out" | sed 's/^/  | /'
  grep -qxF 'commons-lang3 version: 3.12.0+sp1' <<<"$out" || fail "rules_jvm_external $rje: the Java binary does not run with the sealed commons-lang3"
  no_lock_errors "$(log "rje-$rje")"
  python3 -I - "$(cd "$ws" && "$BAZEL" info output_base 2>/dev/null)/external/seal_security++seal+sealed/$lock" "$format" <<'PY'
import json, sys
lock = json.load(open(sys.argv[1]))
assert lock["version"] == sys.argv[2], lock["version"]
entry = lock["artifacts"]["org.apache.commons:commons-lang3"]
assert entry["version"] == "3.12.0+sp1", entry
assert "org.apache.commons:commons-lang3" in lock["repositories"]["https://maven.sealsecurity.io/"]
print(f"  | @sealed lock v{lock['version']}: org.apache.commons:commons-lang3 {json.dumps(entry)}")
PY
  (cd "$ws" && "$BAZEL" shutdown 2>/dev/null)
  ok "rules_jvm_external $rje accepted the sealed v$format lock file"
}
if [ "${LIVE_OLD_LOCK_FORMATS:-1}" = 1 ]; then
  old_lock_format 7.2 3 9.3.0
  old_lock_format 6.9 2 ""
fi

# --- Gradle ------------------------------------------------------------------
step "Gradle: seal fix on a Gradle project"
"$E2E/gradle/live_test.sh" "$CLI" "$LIVE_DIR/gradle"

if grep -rqF "$SEAL_TOKEN" "$OUT" "$LIVE_DIR/gradle"/*.log; then fail "the token appears in the test logs under $OUT"; fi
ok "the token appears in none of the logs"

printf '\nAll live checks passed (Bazel %s).\n' "$VERSION"
