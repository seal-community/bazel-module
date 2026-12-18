#!/usr/bin/env bash
# Live test of the Seal CLI's Gradle flow (plain `seal fix`, no Bazel) on a copy
# of this project. Run by ../live_test.sh; needs SEAL_TOKEN, SEAL_PROJECT, a JDK
# and `gradle` on PATH (or GRADLE) to generate the wrapper the CLI requires.
#
#   live_test.sh <seal CLI> <work dir>
#
# What `seal fix` does for Gradle: it builds a private Gradle home in
# .seal-gradle (links into ~/.gradle), writes the sealed jar's bytes over the
# cached commons-lang3-3.12.0.jar there, records `version: 3.12.0+sp1` in a
# .seal-metadata.yaml next to it, and patches ./gradlew to export
# GRADLE_USER_HOME=.seal-gradle. The coordinate stays 3.12.0.
set -euo pipefail
CLI="$1"
WORK="$2"
SRC="$(cd "$(dirname "$0")" && pwd)"
GRADLE="${GRADLE:-gradle}"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
quiet() { local name=$1; shift; "$@" >"$WORK/$name.log" 2>&1 || { cat "$WORK/$name.log" >&2; fail "command failed: $*"; }; }

rm -rf "$WORK"
mkdir -p "$WORK"
cp -R "$SRC/." "$WORK/project"
rm -f "$WORK/project/live_test.sh"
cd "$WORK/project"
quiet wrapper "$GRADLE" wrapper --no-daemon
echo "  | $(./gradlew --version --console plain | grep '^Gradle ')"

# The CLI fixes jars in Gradle's cache, so they must be downloaded first.
quiet build ./gradlew build --no-daemon --console plain
out=$(./gradlew run --no-daemon --console plain -q)
echo "$out" | sed 's/^/  | /'
grep -qxF 'commons-lang3 version: 3.12.0' <<<"$out" || fail "the unsealed build should use commons-lang3 3.12.0"

"$CLI" fix --mode all >"$WORK/fix.log" 2>&1 || { cat "$WORK/fix.log" >&2; fail "seal fix failed"; }
tr '\r' '\n' <"$WORK/fix.log" | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'replaced with|remediated|Fixed [0-9]+ package|\.seal-gradle/' | sed 's/^ *//; s/^/  | /'
grep -q 'org.apache.commons:commons-lang3@3.12.0 replaced with org.apache.commons:commons-lang3@3.12.0+sp1' "$WORK/fix.log" ||
  fail "seal fix did not seal commons-lang3"

home="$PWD/.seal-gradle"
grep -qxF "export GRADLE_USER_HOME=\"$home\"" gradlew || fail "gradlew does not use the private Gradle home"
ok "gradlew exports GRADLE_USER_HOME=$home"
jars=("$home"/caches/modules-2/files-2.1/org.apache.commons/commons-lang3/3.12.0/*/commons-lang3-3.12.0.jar)
[ "${#jars[@]}" = 1 ] && [ -f "${jars[0]}" ] && [ ! -L "${jars[0]}" ] || fail "expected one sealed commons-lang3 jar in $home, got: ${jars[*]}"
unzip -p "${jars[0]}" META-INF/MANIFEST.MF | tr -d '\r' | grep -E '^Implementation-Version: 3\.12\.0\+sp1$' >/dev/null ||
  fail "${jars[0]} is not the sealed jar"
grep -qxF 'version: 3.12.0+sp1' "$(dirname "${jars[0]}")/.seal-metadata.yaml" || fail "missing .seal-metadata.yaml with the sealed version"
ok "${jars[0]#"$PWD/"} is the sealed jar (Implementation-Version: 3.12.0+sp1, .seal-metadata.yaml: version: 3.12.0+sp1)"

# The next build, through the patched wrapper, uses the sealed jar.
# Gradle prints real paths ($TMPDIR is often a symlink).
jar_real="$(cd "$(dirname "${jars[0]}")" && pwd -P)/$(basename "${jars[0]}")"
out=$(./gradlew printClasspath run --offline --no-daemon --console plain -q)
echo "$out" | sed "s|$(pwd -P)/||; s/^/  | /"
grep -qxF "classpath: $jar_real" <<<"$out" || fail "the Gradle build does not take commons-lang3 from .seal-gradle"
grep -qxF 'commons-lang3 version: 3.12.0+sp1' <<<"$out" || fail "the Gradle build does not run with the sealed commons-lang3"
ok "the Gradle build runs with the sealed commons-lang3"

# The jar on Gradle's runtime classpath is Seal's jar, byte for byte.
sealed_url=https://maven.sealsecurity.io/org/apache/commons/commons-lang3/3.12.0+sp1/commons-lang3-3.12.0+sp1.jar
python3 -I "$SRC/../tools/verify_jvm.py" --url "$sealed_url" jar="$jar_real" classes="$jar_real" >"$WORK/verify.log" 2>&1 ||
  { cat "$WORK/verify.log" >&2; fail "the jar on Gradle's runtime classpath is not Seal's commons-lang3 3.12.0+sp1"; }
sed "s|$(pwd -P)/||; s/^/  | /" "$WORK/verify.log"
ok "the jar on Gradle's runtime classpath is $sealed_url, byte for byte"
