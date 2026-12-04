#!/usr/bin/env bash
# Hermetic tests for mirror-guard.sh, maven-mirror.init.gradle, robolectric.sh, validate-inputs.sh,
# check-pins.sh and check-save-conditions.sh.
# Fake repositories run on 127.0.0.1; Maven Central, the Gradle Plugin Portal and (if Gradle 9.5.0 is not
# downloaded yet) services.gradle.org are reached over the network.
# Gradle runs with a temporary GRADLE_USER_HOME that only shares wrapper/dists with ~/.gradle.
# KEEP_TEST_DIR=1 keeps the temporary directory (Gradle output, request logs) for debugging.
set -euo pipefail

ACTION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_DIR="$ACTION_DIR/tests"
GUARD="$ACTION_DIR/mirror-guard.sh"
GRADLEW="$ACTION_DIR/test-fixture/gradlew"
SCRIPT_NAME='d4rken-org-android-setup-maven-mirror.gradle'
CENTRAL='https://repo.maven.apache.org/maven2/'
PORTAL='https://plugins.gradle.org/m2'

WORK="$(mktemp -d)"
GUH="$WORK/gradle-user-home"
server_pids=()

cleanup() {
  if [[ -d "$GUH/daemon" ]]; then
    GRADLE_USER_HOME="$GUH" "$GRADLEW" --stop >/dev/null 2>&1 || true
  fi
  if ((${#server_pids[@]})); then
    kill "${server_pids[@]}" 2>/dev/null || true
    wait "${server_pids[@]}" 2>/dev/null || true
  fi
  if [[ -n "${KEEP_TEST_DIR:-}" ]]; then
    echo "Kept $WORK"
    return
  fi
  # A stopping daemon can still write to its GRADLE_USER_HOME for a moment
  local _
  for _ in $(seq 20); do
    rm -rf -- "$WORK" 2>/dev/null && return
    sleep 0.5
  done
  rm -rf -- "$WORK"
}
trap cleanup EXIT

started=$SECONDS
failures=0
assertions=0

pass() {
  assertions=$((assertions + 1))
  echo "PASS: $1"
}

fail() {
  assertions=$((assertions + 1))
  failures=$((failures + 1))
  echo "FAIL: $1"
}

# check <description> <command...>
check() {
  local description=$1
  shift
  if "$@"; then pass "$description"; else fail "$description"; fi
}

# check_line <description> <file> <expected line>: on failure also prints the lines with the same "PREFIX:"
check_line() {
  if has_line "$2" "$3"; then
    pass "$1"
  else
    fail "$1"
    echo "  expected: $3"
    grep -F -- "${3%%:*}:" "$2" | sed 's/^/  actual:   /' || true
  fi
}

has_line() { grep -qxF -- "$2" "$1"; }
# line_has <file> <text> <more text>: some line contains both
line_has() { grep -F -- "$2" "$1" | grep -qF -- "$3"; }
has_text() { grep -qF -- "$2" "$1"; }
lacks_text() { ! grep -qF -- "$2" "$1"; }
count_text() { grep -cF -- "$2" "$1" || true; }
# Every line of the log contains the text, and there is at least one line
only_text() { [[ -s "$1" ]] && ! grep -vqF -- "$2" "$1"; }

# make_artifact <repo dir> <group> <artifact> <version>
make_artifact() {
  local dir="$1/${2//.//}/$3/$4"
  mkdir -p "$dir"
  cat >"$dir/$3-$4.pom" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>$2</groupId>
  <artifactId>$3</artifactId>
  <version>$4</version>
</project>
EOF
  python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")' "$dir/$3-$4.jar"
}

# start_repo <name> <repo dir> [fake_maven.py options...]
# Sets server_url and server_log. Servers run until the script exits, so no port is reused by a later
# scenario and Gradle never sees the same repository URL twice.
start_repo() {
  local name=$1 root=$2
  shift 2
  local port_file="$WORK/servers/$name.port"
  server_log="$WORK/servers/$name.log"
  mkdir -p "$WORK/servers"
  : >"$server_log"
  python3 -I "$TESTS_DIR/fake_maven.py" --root "$root" --log "$server_log" --port-file "$port_file" "$@" &
  server_pids+=("$!")
  local _
  for _ in $(seq 100); do
    [[ -s "$port_file" ]] && break
    sleep 0.1
  done
  if [[ ! -s "$port_file" ]]; then
    echo "fake repository $name did not start" >&2
    exit 1
  fi
  server_url="http://127.0.0.1:$(<"$port_file")/"
}

free_port() {
  python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

# Fake repository content
MIRROR_REPO="$WORK/repos/mirror"
OTHER_REPO="$WORK/repos/other"
EXCLUSIVE_REPO="$WORK/repos/exclusive"
for name in buildscript-dep project-dep buildsrc-dep included-dep drm-dep; do
  make_artifact "$MIRROR_REPO" mirroronly "$name" 1.0
done
# The guard's default probe path; the junit pom itself stays missing so Gradle falls through to Central
mkdir -p "$MIRROR_REPO/junit/junit/4.13.2"
echo '4b8ac2d5a8a5d5ac2d53e10d3ebbed8c6e64cb47' >"$MIRROR_REPO/junit/junit/4.13.2/junit-4.13.2.pom.sha1"
make_artifact "$OTHER_REPO" filtered.group lib 1.0
make_artifact "$EXCLUSIVE_REPO" exclusive.group lib 1.0

echo "== Guard"

guard_out="$WORK/guard.out"
# run_guard <gradle user home or '-' for unset> <MIRROR_ENABLED> <MIRROR_URL> [extra env...]
run_guard() {
  local guh=$1 enabled=$2 url=$3
  shift 3
  local -a env_args=(MIRROR_ENABLED="$enabled" MIRROR_URL="$url" "$@")
  if [[ "$guh" == '-' ]]; then
    env_args=(-u GRADLE_USER_HOME "${env_args[@]}")
  else
    env_args+=(GRADLE_USER_HOME="$guh")
  fi
  guard_rc=0
  env "${env_args[@]}" "$GUARD" >"$guard_out" 2>&1 || guard_rc=$?
}

guard_home="$WORK/guard-home"
guard_init="$guard_home/init.d"
mkdir -p "$guard_init"
echo '// not ours' >"$guard_init/unrelated.gradle"
stale() { echo '// stale' >"$guard_init/$SCRIPT_NAME"; }

start_repo guard-ok "$MIRROR_REPO"
ok_url=$server_url
start_repo guard-503 "$MIRROR_REPO" --mode 503
url_503=$server_url
start_repo guard-probe-404 "$MIRROR_REPO" --missing junit/junit/4.13.2/junit-4.13.2.pom.sha1
url_404=$server_url
refused_url="http://127.0.0.1:$(free_port)/"

stale
run_guard "$guard_home" true "$url_503"
check "guard 503: exits 0" test "$guard_rc" -eq 0
check "guard 503: warns with the status" has_text "$guard_out" "::warning::Maven Central mirror probe of ${url_503}junit/junit/4.13.2/junit-4.13.2.pom.sha1 failed (HTTP 503)"
check "guard 503: removes the owned script" test ! -e "$guard_init/$SCRIPT_NAME"
check "guard 503: keeps the unrelated script" test -f "$guard_init/unrelated.gradle"

stale
run_guard "$guard_home" true "$refused_url"
check "guard connection refused: exits 0" test "$guard_rc" -eq 0
check "guard connection refused: warns with the curl error" has_text "$guard_out" "failed (curl exit 7: curl: (7)"
check "guard connection refused: removes the owned script" test ! -e "$guard_init/$SCRIPT_NAME"
check "guard connection refused: keeps the unrelated script" test -f "$guard_init/unrelated.gradle"

stale
run_guard "$guard_home" true "$url_404"
check "guard probe 404: exits 0" test "$guard_rc" -eq 0
check "guard probe 404: warns with the status" has_text "$guard_out" "::warning::Maven Central mirror probe of ${url_404}junit/junit/4.13.2/junit-4.13.2.pom.sha1 failed (HTTP 404)"
check "guard probe 404: removes the owned script" test ! -e "$guard_init/$SCRIPT_NAME"
check "guard probe 404: keeps the unrelated script" test -f "$guard_init/unrelated.gradle"

run_guard "$guard_home" true "${ok_url%/}"
check "guard 200: exits 0" test "$guard_rc" -eq 0
check "guard 200: no warning" lacks_text "$guard_out" "::warning::"
check "guard 200: installs the script" test -f "$guard_init/$SCRIPT_NAME"
check_line "guard 200: substitutes the URL with one trailing slash" "$guard_init/$SCRIPT_NAME" "def mirrorUrl = '$ok_url'"
check "guard 200: leaves no placeholder" lacks_text "$guard_init/$SCRIPT_NAME" "@MIRROR_URL@"
check "guard 200: keeps the unrelated script" test -f "$guard_init/unrelated.gradle"
check "guard 200: only the two scripts in init.d" test "$(find "$guard_init" -mindepth 1 | wc -l)" -eq 2

run_guard "$guard_home" true "${ok_url}//"
check_line "guard 200: collapses repeated trailing slashes" "$guard_init/$SCRIPT_NAME" "def mirrorUrl = '$ok_url'"

run_guard "$guard_home" false ""
check "guard disabled: exits 0" test "$guard_rc" -eq 0
check "guard disabled: removes the owned script" test ! -e "$guard_init/$SCRIPT_NAME"
check "guard disabled: keeps the unrelated script" test -f "$guard_init/unrelated.gradle"

run_guard "$guard_home" true "${ok_url}it's"
check "guard invalid URL: fails" test "$guard_rc" -ne 0
check "guard invalid URL: reports an error" has_text "$guard_out" "::error::MIRROR_URL"
check "guard invalid URL: installs nothing" test ! -e "$guard_init/$SCRIPT_NAME"

run_guard "$guard_home" yes "$ok_url"
check "guard invalid MIRROR_ENABLED: fails" test "$guard_rc" -ne 0

custom_home="$WORK/custom-gradle-home"
run_guard "$custom_home" true "$ok_url"
check "guard custom GRADLE_USER_HOME: installs there" test -f "$custom_home/init.d/$SCRIPT_NAME"

fake_home="$WORK/fake-home"
mkdir -p "$fake_home"
run_guard - true "$ok_url" HOME="$fake_home"
check "guard unset GRADLE_USER_HOME: installs to \$HOME/.gradle/init.d" test -f "$fake_home/.gradle/init.d/$SCRIPT_NAME"

echo "== Robolectric cache"

ROBO="$ACTION_DIR/robolectric.sh"
VALIDATE="$ACTION_DIR/validate-inputs.sh"
robo_home="$WORK/robo-home"
robo_temp="$WORK/robo-temp"
robo_output="$WORK/robo-github-output"
robo_out="$WORK/robo.out"
robo_repo="$robo_home/.m2/repository"
all_dir="$robo_repo/org/robolectric/android-all/14-robolectric-10818077"
instr_dir="$robo_repo/org/robolectric/android-all-instrumented/14-robolectric-10818077-i7"
mismatch_jar="$robo_repo/org/robolectric/android-all-instrumented/other/mismatch.jar"
ROBO_KEY='Linux-robolectric-default-4.16.1-123-1-unit'

# run_robo <subcommand> [VAR=value...]: GITHUB_OUTPUT is emptied first, output goes to $robo_out
run_robo() {
  local subcommand=$1
  shift
  : >"$robo_output"
  robo_rc=0
  env HOME="$robo_home" RUNNER_TEMP="$robo_temp" GITHUB_OUTPUT="$robo_output" RUNNER_OS=Linux \
    GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=unit MATRIX_JSON=null ROBOLECTRIC_GROUP=default \
    ROBOLECTRIC_VERSION=4.16.1 ROBOLECTRIC_INSTANCE='' ROBOLECTRIC_KEY="$ROBO_KEY" "$@" \
    "$ROBO" "$subcommand" >"$robo_out" 2>&1 || robo_rc=$?
}

# robo_output_value <name>: last value written to GITHUB_OUTPUT
robo_output_value() {
  sed -n "s/^$1=//p" "$robo_output" | tail -n 1
}

reset_robo() {
  rm -rf -- "$robo_home" "$robo_temp"
  mkdir -p "$robo_home" "$robo_temp"
}

# make_jar <path> [valid|missing|mismatch]: random content plus a .sha512 sibling in the given state
make_jar() {
  mkdir -p "$(dirname "$1")"
  head -c 4096 /dev/urandom >"$1"
  case "${2:-valid}" in
    # Surrounding whitespace is part of the test: it has to be ignored
    valid) printf '  %s \n' "$(sha512sum <"$1" | cut -d' ' -f1)" >"$1.sha512" ;;
    missing) rm -f -- "$1.sha512" ;;
    mismatch) printf '%s\n' "$(printf 'other' | sha512sum | cut -d' ' -f1)" >"$1.sha512" ;;
  esac
}

robo_save_value() {
  test "$(robo_output_value save)" = "$1"
}

matches() { [[ "$1" =~ $2 ]]; }

reset_robo
make_jar "$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar" valid
make_jar "$all_dir/android-all-14-robolectric-10818077.jar" missing
make_jar "$mismatch_jar" mismatch
run_robo restore
check "robolectric restore: exits 0" test "$robo_rc" -eq 0
check "robolectric restore: keeps the jar with a matching .sha512" test -f "$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar"
check "robolectric restore: keeps the matching .sha512" test -f "$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar.sha512"
check "robolectric restore: drops the jar without .sha512" test ! -e "$all_dir/android-all-14-robolectric-10818077.jar"
check "robolectric restore: drops the jar with a mismatched .sha512" test ! -e "$mismatch_jar"
check "robolectric restore: drops the mismatched .sha512" test ! -e "$mismatch_jar.sha512"
check "robolectric restore: reports 1 restored, 2 dropped" has_text "$robo_out" "1 valid jars restored, 2 dropped"

run_robo save-check
check "robolectric save-check without changes: exits 0" test "$robo_rc" -eq 0
check "robolectric save-check without changes: save=false" robo_save_value false
check "robolectric save-check: key from the restore state" test "$(robo_output_value key)" = "$ROBO_KEY"

make_jar "$robo_repo/org/robolectric/android-all/15-robolectric-12650502/android-all-15-robolectric-12650502.jar" valid
run_robo save-check
check "robolectric save-check after a new valid jar: save=true" robo_save_value true
check "robolectric save-check after a new valid jar: reports it" has_text "$robo_out" "1 added or changed"

reset_robo
make_jar "$all_dir/android-all-14-robolectric-10818077.jar" missing
run_robo restore
make_jar "$all_dir/android-all-14-robolectric-10818077.jar" valid
run_robo save-check
check "robolectric save-check after re-downloading a dropped jar: save=true" robo_save_value true

reset_robo
make_jar "$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar" valid
run_robo restore
head -c 100 /dev/urandom >"$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar"
run_robo save-check
check "robolectric save-check with a jar corrupted after restore: drops it" test ! -e "$instr_dir/android-all-instrumented-14-robolectric-10818077-i7.jar"
check "robolectric save-check with a jar corrupted after restore: save=false" robo_save_value false

reset_robo
run_robo save-check
check "robolectric save-check without restore state: exits 0" test "$robo_rc" -eq 0
check "robolectric save-check without restore state: save=false" robo_save_value false
check "robolectric save-check without restore state: explains" has_text "$robo_out" "No Robolectric restore state"

run_robo restore ROBOLECTRIC_GROUP=other
run_robo save-check
check "robolectric save-check with state for another group only: save=false" robo_save_value false

matrix_a=$'{\n  "api": 34,\n  "variant": "foss"\n}'
matrix_b=$'{\n  "api": 35,\n  "variant": "foss"\n}'
run_robo key MATRIX_JSON="$matrix_a"
check "robolectric key: exits 0" test "$robo_rc" -eq 0
instance_a=$(robo_output_value instance)
key_a=$(robo_output_value key)
check "robolectric key: matrix instance is the job plus 8 hex" matches "$instance_a" '^unit-[0-9a-f]{8}$'
check "robolectric key: no comma in the key" matches "$key_a" '^[^,]+$'
check "robolectric key: no newline in the key (prefix, key, instance: 3 output lines)" test "$(wc -l <"$robo_output")" -eq 3
check "robolectric key: prefix" test "$(robo_output_value prefix)" = 'Linux-robolectric-default-4.16.1-'
check "robolectric key: key is prefix, run id, attempt and instance" test "$key_a" = "Linux-robolectric-default-4.16.1-123-1-$instance_a"
run_robo key MATRIX_JSON="$matrix_a"
check "robolectric key: stable for the same matrix" test "$(robo_output_value key)" = "$key_a"
run_robo key MATRIX_JSON="$matrix_b"
check "robolectric key: differs for a different matrix" test "$(robo_output_value instance)" != "$instance_a"
run_robo key MATRIX_JSON=null
check "robolectric key: job id alone without a matrix" test "$(robo_output_value instance)" = unit
run_robo key MATRIX_JSON=''
check "robolectric key: job id alone for an empty matrix JSON" test "$(robo_output_value instance)" = unit
run_robo key ROBOLECTRIC_INSTANCE=shard-1 ROBOLECTRIC_GROUP=sdk35
check "robolectric key: explicit group and instance" test "$(robo_output_value key)" = 'Linux-robolectric-sdk35-4.16.1-123-1-shard-1'
run_robo key ROBOLECTRIC_INSTANCE='a,b'
check "robolectric key: rejects a comma in the instance" test "$robo_rc" -ne 0
run_robo key ROBOLECTRIC_VERSION='4.16,1'
check "robolectric key: rejects a comma in the version" test "$robo_rc" -ne 0

# run_validate [VAR=value...]: valid inputs unless overridden
run_validate() {
  validate_rc=0
  env HOME="$robo_home" SETUP_MODE=setup MAVEN_MIRROR=true ROBOLECTRIC_ENABLED=true ROBOLECTRIC_VERSION=4.16.1 \
    ROBOLECTRIC_GROUP=default ROBOLECTRIC_INSTANCE='' "$@" "$VALIDATE" >"$robo_out" 2>&1 || validate_rc=$?
}
run_validate
check "validate: accepts valid inputs" test "$validate_rc" -eq 0
run_validate ROBOLECTRIC_INSTANCE='a,b'
check "validate: rejects a comma in the instance" test "$validate_rc" -ne 0
check "validate: reports the instance" has_text "$robo_out" "::error::robolectric-instance"
run_validate ROBOLECTRIC_VERSION='4.16,1'
check "validate: rejects a comma in the version" test "$validate_rc" -ne 0
run_validate ROBOLECTRIC_VERSION=''
check "validate: rejects a missing version when robolectric is true" test "$validate_rc" -ne 0
run_validate ROBOLECTRIC_ENABLED=false ROBOLECTRIC_VERSION=''
check "validate: accepts a missing version when robolectric is false" test "$validate_rc" -eq 0
run_validate ROBOLECTRIC_GROUP='a/b'
check "validate: rejects a slash in the group" test "$validate_rc" -ne 0
run_validate SETUP_MODE=restore
check "validate: rejects an unknown mode" test "$validate_rc" -ne 0
run_validate MAVEN_MIRROR=yes
check "validate: rejects a non-boolean maven-mirror" test "$validate_rc" -ne 0

echo "== Failure summary"

SUMMARY="$TESTS_DIR/gradle-failure-summary.sh"
summary_dir="$WORK/summary"
summary_coordinate='Failed to fetch maven artifact org.robolectric:android-all-instrumented:16-robolectric-13921718-i7'
summary_url='https://maven-central.storage-download.googleapis.com/maven2/org/robolectric/android-all-instrumented/16-robolectric-13921718-i7/android-all-instrumented-16-robolectric-13921718-i7.pom'

# write_robolectric_failure <results dir> <root cause line>: the JUnit XML Gradle writes when Robolectric 4.16.1
# cannot download android-all, shaped like a real one (failure element plus the system-err copy)
write_robolectric_failure() {
  mkdir -p "$1"
  cat >"$1/TEST-eu.darken.fixture.PackageNameTest.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="eu.darken.fixture.PackageNameTest" tests="1" skipped="0" failures="1" errors="0">
  <properties/>
  <testcase name="classMethod" classname="eu.darken.fixture.PackageNameTest" time="0.005">
    <failure message="java.lang.AssertionError: $summary_coordinate" type="java.lang.AssertionError">java.lang.AssertionError: $summary_coordinate
	at org.robolectric.internal.dependency.MavenArtifactFetcher.fetchArtifact(MavenArtifactFetcher.java:129)
Caused by: java.util.concurrent.ExecutionException: $2
	at com.google.common.util.concurrent.AbstractFuture.getDoneValue(AbstractFuture.java:592)
Caused by: $2
	at java.base/sun.net.www.protocol.http.HttpURLConnection.getInputStream0(HttpURLConnection.java:2013)
</failure>
  </testcase>
  <system-out><![CDATA[]]></system-out>
  <system-err><![CDATA[ERROR: $summary_coordinate
java.util.concurrent.ExecutionException: $2
]]></system-err>
</testsuite>
EOF
}

# run_summary <name> <root cause line>: a failed Robolectric fetch as Gradle's default test logging prints it (exception
# classes only), plus its JUnit XML; writes the summary to $summary_out
run_summary() {
  local dir="$summary_dir/$1"
  mkdir -p "$dir"
  printf '%s\n' \
    '> Task :app:testFossDebugUnitTest FAILED' \
    'PackageNameTest > classMethod FAILED' \
    '    java.lang.AssertionError at MavenArtifactFetcher.java:129' \
    '        Caused by: java.util.concurrent.ExecutionException at AbstractFuture.java:292' >"$dir/gradle.log"
  write_robolectric_failure "$dir/test-results/testFossDebugUnitTest" "$2"
  summary_out="$dir/summary.md"
  : >"$summary_out"
  GITHUB_STEP_SUMMARY="$summary_out" GRADLE_TEST_RESULTS="$dir/test-results" \
    "$SUMMARY" "$dir/gradle.log" test-foss >/dev/null 2>&1 || true
}

run_summary http "java.io.IOException: Server returned HTTP response code: 429 for URL: $summary_url"
check "summary: names the coordinate of a Robolectric fetch the mirror refused" has_text "$summary_out" "$summary_coordinate"
check "summary: names the URL of a Robolectric fetch the mirror refused" has_text "$summary_out" "$summary_url"
run_summary refused "java.net.ConnectException: Connection refused"
check "summary: names the coordinate of a Robolectric fetch that could not connect" has_text "$summary_out" "$summary_coordinate"

echo "== Pin check"

CHECK_PINS="$TESTS_DIR/check-pins.sh"
pins_dir="$WORK/pins"
pins_out="$WORK/pins.out"
mkdir -p "$pins_dir"

# run_pins <file content> [file name]: writes the file and runs the pin check on it
run_pins() {
  pins_file="$pins_dir/${2:-workflow.yml}"
  printf 'jobs:\n  build:\n    steps:\n%s\n' "$1" >"$pins_file"
  pins_rc=0
  "$CHECK_PINS" "$pins_file" >"$pins_out" 2>&1 || pins_rc=$?
}

run_pins '      - uses: actions/checkout@v4'
check "pins: rejects a tag" test "$pins_rc" -ne 0
check "pins: reports file and line for a tag" has_text "$pins_out" "$pins_file:4: branch or tag ref"
run_pins '      - uses: actions/checkout@de0fac2 # v6.0.2'
check "pins: rejects a short SHA" test "$pins_rc" -ne 0
check "pins: reports file and line for a short SHA" has_text "$pins_out" "$pins_file:4: short SHA"
run_pins '      - uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd'
check "pins: rejects a SHA without a version comment" test "$pins_rc" -ne 0
check "pins: reports file and line for a missing version comment" has_text "$pins_out" "$pins_file:4: missing"
run_pins '      - uses: docker://alpine:3'
check "pins: rejects docker:// without a digest" test "$pins_rc" -ne 0
check "pins: reports file and line for docker://" has_text "$pins_out" "$pins_file:4: docker:// reference"
run_pins '      - uses: docker://alpine@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
check "pins: rejects a digest-pinned docker:// reference" test "$pins_rc" -ne 0
check "pins: reports file and line for a digest-pinned docker://" has_text "$pins_out" "$pins_file:4: docker:// reference"
run_pins '      - uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2'
check "pins: accepts a SHA with a version comment" test "$pins_rc" -eq 0
run_pins '      - uses: ./actions/android-setup'
check "pins: accepts a local action" test "$pins_rc" -eq 0
run_pins $'      - uses: ./actions/android-setup\n      - name: x\n        uses: actions/setup-java@v5' mixed.yml
check "pins: rejects a file with one bad uses among good ones" test "$pins_rc" -ne 0
check "pins: reports the bad line only" test "$(grep -c "^$pins_file:" "$pins_out")" -eq 1
check "pins: reports the line of the bad uses" has_text "$pins_out" "$pins_file:6: branch or tag ref"

pins_rc=0
"$CHECK_PINS" >"$pins_out" 2>&1 || pins_rc=$?
check "pins: the repository passes" test "$pins_rc" -eq 0
check "pins: the repository check finds the action's uses" lacks_text "$pins_out" "check-pins: 0 uses"
if [[ "$pins_rc" -ne 0 ]]; then cat "$pins_out"; fi

echo "== Save-mode conditions"

CHECK_SAVE="$TESTS_DIR/check-save-conditions.sh"
ACTION_YML="$ACTION_DIR/action.yml"
save_dir="$WORK/save-conditions"
save_out="$WORK/save-conditions.out"
mkdir -p "$save_dir"

# run_save_check <file>
run_save_check() {
  save_rc=0
  "$CHECK_SAVE" "$1" >"$save_out" 2>&1 || save_rc=$?
}

# mutate_action <name> <sed script>: writes a copy of action.yml edited by the sed script to save_file
mutate_action() {
  save_file="$save_dir/$1.yml"
  sed -e "$2" "$ACTION_YML" >"$save_file"
}

differs() { ! cmp -s -- "$1" "$2"; }

run_save_check "$ACTION_YML"
check "save conditions: action.yml passes" test "$save_rc" -eq 0
check "save conditions: action.yml has 4 steps that can run in save mode" has_text "$save_out" ", 4 can run in save mode, 0 rejected"
if [[ "$save_rc" -ne 0 ]]; then cat "$save_out"; fi

mutate_action save-without-cancelled '/- name: Save the Robolectric jars$/{n;s/!cancelled() && //}'
check "save conditions: the save step mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a save step without !cancelled()" test "$save_rc" -ne 0
check "save conditions: names the save step without !cancelled()" has_text "$save_out" "step 'Save the Robolectric jars' can run in save mode"

mutate_action check-without-if '/- name: Check the Robolectric jars for changes$/,/^      if:/{/^      if:/d}'
check "save conditions: the check step mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a check step without if:" test "$save_rc" -ne 0
check "save conditions: names the check step without if:" has_text "$save_out" "step 'Check the Robolectric jars for changes' can run in save mode"

mutate_action save-with-always '/- name: Save the Robolectric jars$/{n;s/!cancelled() && /always() \&\& /}'
check "save conditions: the always() mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: accepts a save step with always()" test "$save_rc" -eq 0
if [[ "$save_rc" -ne 0 ]]; then cat "$save_out"; fi

mutate_action validate-without-if '/- name: Validate inputs$/,/^      if:/{/^      if:/d}'
check "save conditions: the validate step mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a validate step without if: despite if: always() in the inputs" test "$save_rc" -ne 0
check "save conditions: names the validate step without if:" has_text "$save_out" "step 'Validate inputs' can run in save mode"

# insert_step <copy name> <name of the step to insert before> <lines file>: writes a copy of action.yml with the
# lines inserted before that step to save_file
insert_step() {
  save_file="$save_dir/$1.yml"
  awk -v before="    - name: $2" -v lines="$3" '$0 == before { while ((getline line < lines) > 0) print line } { print }' \
    "$ACTION_YML" >"$save_file"
}

mutate_action check-commented '/- name: Check the Robolectric jars for changes$/,/^      if:/{s/^\(      if: .*\)!cancelled() && \(.*\)$/\1\2 # !cancelled() handled by the caller/}'
check "save conditions: the commented-condition mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a status function that only appears in a comment" test "$save_rc" -ne 0
check "save conditions: names the step whose status function is only in a comment" has_text "$save_out" "step 'Check the Robolectric jars for changes' can run in save mode"

mutate_action check-quoted-commented '/- name: Check the Robolectric jars for changes$/,/^      if:/{s/^      if: \(.*\)!cancelled() && \(.*\)$/      if: "\1\2" # always()/}'
check "save conditions: the quoted-condition mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a quoted condition whose status function is only in a comment" test "$save_rc" -ne 0
check "save conditions: names the step with the quoted condition" has_text "$save_out" "step 'Check the Robolectric jars for changes' can run in save mode"

mutate_action save-block-scalar '/- name: Save the Robolectric jars$/{n;s/^      if: \(.*\)$/      if: >-\n        \1/}'
check "save conditions: the block-scalar mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: accepts a block-scalar condition with !cancelled()" test "$save_rc" -eq 0
if [[ "$save_rc" -ne 0 ]]; then cat "$save_out"; fi

mutate_action save-block-scalar-unsafe '/- name: Save the Robolectric jars$/{n;s/^      if: \(.*\)!cancelled() && \(.*\)$/      if: >-\n        \1\2/}'
check "save conditions: the unsafe block-scalar mutation changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a block-scalar condition without a status function" test "$save_rc" -ne 0
check "save conditions: names the step with the unsafe block-scalar condition" has_text "$save_out" "step 'Save the Robolectric jars' can run in save mode"

printf '%s\n' '    - name: Shared step' "      if: \${{ inputs.mode == 'setup' || inputs.mode == 'save' }}" \
  '      shell: bash' '      run: echo shared' >"$save_dir/shared-step.lines"
insert_step shared-step 'Skip saving' "$save_dir/shared-step.lines"
check "save conditions: the shared-step insertion changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a step that runs in either mode without a status function" test "$save_rc" -ne 0
check "save conditions: names the step that runs in either mode" has_text "$save_out" "step 'Shared step' can run in save mode"

printf '%s\n' '    - name: Negated step' "      if: \${{ !(inputs.mode == 'setup') }}" \
  '      shell: bash' '      run: echo negated' >"$save_dir/negated-step.lines"
insert_step negated-step 'Skip saving' "$save_dir/negated-step.lines"
check "save conditions: the negated-step insertion changed the copy" differs "$ACTION_YML" "$save_file"
run_save_check "$save_file"
check "save conditions: rejects a negated setup condition without a status function" test "$save_rc" -ne 0
check "save conditions: names the step with the negated setup condition" has_text "$save_out" "step 'Negated step' can run in save mode"

echo "== Gradle"

mkdir -p "$GUH/wrapper" "$HOME/.gradle/wrapper/dists"
ln -s "$HOME/.gradle/wrapper/dists" "$GUH/wrapper/dists"
cp -R "$TESTS_DIR/builds" "$WORK/builds"

# install_mirror <mirror url>: installs the init script into the test GRADLE_USER_HOME through the guard
install_mirror() {
  local rc=0
  MIRROR_ENABLED=true MIRROR_URL="$1" GRADLE_USER_HOME="$GUH" "$GUARD" >"$guard_out" 2>&1 || rc=$?
  if [[ "$rc" -ne 0 || ! -f "$GUH/init.d/$SCRIPT_NAME" ]]; then
    cat "$guard_out"
    echo "installing the init script for $1 failed" >&2
    exit 1
  fi
}

# run_gradle <build> <gradle args...>: output goes to $WORK/<build>.out
run_gradle() {
  local build=$1
  shift
  local out="$WORK/$build.out" rc=0
  GRADLE_USER_HOME="$GUH" \
    MIRROR_TEST_OTHER_URL="${other_url:-}" \
    MIRROR_TEST_EXCLUSIVE_URL="${exclusive_url:-}" \
    "$GRADLEW" -p "$WORK/builds/$build" --configuration-cache --warning-mode=fail --console=plain \
    -Dmaven.repo.local="$WORK/m2" "$@" >"$out" 2>&1 || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    pass "$build: build succeeds, no deprecation warnings"
  else
    fail "$build: build succeeds, no deprecation warnings"
    tail -n 80 "$out"
  fi
}

echo "-- main: every scope, plugins, buildSrc, included build"
start_repo main-mirror "$MIRROR_REPO"
mirror_url=$server_url
mirror_log=$server_log
start_repo main-other "$OTHER_REPO"
other_url=$server_url
other_log=$server_log
install_mirror "$mirror_url"
run_gradle main verify --info
out="$WORK/main.out"
check_line "main pluginManagement order" "$out" "REPOS main pluginManagement: $mirror_url $other_url $PORTAL $CENTRAL"
check_line "main dependencyResolutionManagement without Central unchanged" "$out" "REPOS main dependencyResolutionManagement: $other_url"
check_line "main buildscript order" "$out" "REPOS main buildscript: $mirror_url $other_url $CENTRAL"
check_line "main root project order" "$out" "REPOS main root project: $mirror_url $other_url $CENTRAL"
check_line "main :app project order (allprojects)" "$out" "REPOS main :app project: $mirror_url $other_url $CENTRAL"
check_line "main buildSrc project order" "$out" "REPOS main buildSrc project: $mirror_url $other_url $CENTRAL"
check_line "included build pluginManagement without Central unchanged" "$out" "REPOS included pluginManagement: $PORTAL"
check_line "included build project order" "$out" "REPOS included project: $mirror_url $other_url $CENTRAL"

foojay_marker='/org/gradle/toolchains/foojay-resolver-convention/org.gradle.toolchains.foojay-resolver-convention.gradle.plugin/1.0.0/'
download_marker='/de/undercouch/download/de.undercouch.download.gradle.plugin/5.6.0/'
retry_marker='/org/gradle/test-retry/org.gradle.test-retry.gradle.plugin/1.6.2/'
check "settings plugins {}: mirror asked for the portal plugin marker" has_text "$mirror_log" "$foojay_marker"
check "project plugins {}: mirror asked for the portal plugin marker" has_text "$mirror_log" "$download_marker"
check "buildSrc plugins {} (empty pluginManagement): mirror asked for the portal plugin marker" has_text "$mirror_log" "$retry_marker"
check "buildscript: mirror-only dependency resolved" has_text "$out" "buildscript-dep-1.0.jar"
check "buildscript: Central artifact resolved" has_text "$out" "jsr305-3.0.2.jar"
check "buildscript: mirror asked first for a Central artifact" has_text "$mirror_log" "/com/google/code/findbugs/jsr305/3.0.2/jsr305-3.0.2.pom"
check "buildscript: Central last at resolution time (repo declared after it was asked)" has_text "$other_log" "/com/google/code/findbugs/jsr305/3.0.2/jsr305-3.0.2.pom"
check "project repositories: mirror-only dependency resolved in :app" has_text "$out" "project-dep-1.0.jar"
check "project repositories: mirror asked first for a Central artifact" has_text "$mirror_log" "/junit/junit/4.13.2/junit-4.13.2.pom"
check "project repositories: Central last at resolution time (repo declared after it was asked)" has_text "$other_log" "/junit/junit/4.13.2/junit-4.13.2.pom"
check_line "fall-through: junit resolved from Central after the mirror's 404" "$out" "RESOLVED main :app: hamcrest-core-1.3.jar junit-4.13.2.jar project-dep-1.0.jar"
# buildSrc's runtime classpath also carries the Gradle API
check "buildSrc: mirror-only dependency resolved" line_has "$out" "RESOLVED main buildSrc: " " buildsrc-dep-1.0.jar"
check_line "included build: mirror-only dependency resolved" "$out" "RESOLVED included: included-dep-1.0.jar"
check "log: one line for the rewritten main pluginManagement" test "$(count_text "$out" "Maven Central mirror: build 'main' settings pluginManagement repositories: ${mirror_url}, ${other_url}, $PORTAL, $CENTRAL")" -eq 1
check "log: no line for the untouched main dependencyResolutionManagement" lacks_text "$out" "Maven Central mirror: build 'main' settings dependencyResolutionManagement"
check "log: one line for the rewritten :app repositories" test "$(count_text "$out" "Maven Central mirror: project ':app' repositories: ")" -eq 1

echo "-- drm: FAIL_ON_PROJECT_REPOS with dependencyResolutionManagement repositories"
start_repo drm-mirror "$MIRROR_REPO"
mirror_url=$server_url
mirror_log=$server_log
start_repo drm-other "$OTHER_REPO"
other_url=$server_url
other_log=$server_log
install_mirror "$mirror_url"
run_gradle drm resolveDeps
out="$WORK/drm.out"
check_line "drm dependencyResolutionManagement order" "$out" "REPOS drm dependencyResolutionManagement: $mirror_url $other_url $CENTRAL"
check_line "drm project repositories stay empty" "$out" "REPOS drm root project: "
check_line "drm: mirror-only and Central dependencies resolved" "$out" "RESOLVED drm: apiguardian-api-1.1.2.jar drm-dep-1.0.jar"
check "drm: mirror asked first for a Central artifact" has_text "$mirror_log" "/org/apiguardian/apiguardian-api/1.1.2/apiguardian-api-1.1.2.pom"
check "drm: Central last at resolution time (repo declared after it was asked)" has_text "$other_log" "/org/apiguardian/apiguardian-api/1.1.2/apiguardian-api-1.1.2.pom"

echo "-- empty-plugin-management: implicit Gradle Plugin Portal"
start_repo empty-mirror "$MIRROR_REPO"
mirror_url=$server_url
mirror_log=$server_log
other_url=''
install_mirror "$mirror_url"
run_gradle empty-plugin-management help
out="$WORK/empty-plugin-management.out"
check_line "empty pluginManagement becomes mirror, portal" "$out" "REPOS empty-plugin-management pluginManagement: $mirror_url $PORTAL"
check "empty pluginManagement: mirror asked first for the portal plugin marker" has_text "$mirror_log" "$download_marker"

echo "-- content-filters: content {} and exclusiveContent {}"
start_repo filters-mirror "$MIRROR_REPO"
mirror_url=$server_url
mirror_log=$server_log
start_repo filters-other "$OTHER_REPO"
other_url=$server_url
other_log=$server_log
start_repo filters-exclusive "$EXCLUSIVE_REPO"
exclusive_url=$server_url
exclusive_log=$server_log
install_mirror "$mirror_url"
run_gradle content-filters resolveDeps
out="$WORK/content-filters.out"
check_line "content-filters order" "$out" "REPOS content-filters project: $mirror_url $exclusive_url $other_url $CENTRAL"
check_line "content-filters: all dependencies resolved" "$out" "RESOLVED content-filters: apiguardian-api-1.1.2.jar lib-1.0.jar lib-1.0.jar"
check "exclusiveContent: mirror never asked for the exclusive group" lacks_text "$mirror_log" "/exclusive/group/"
check "exclusiveContent: exclusive repository only asked for its group" only_text "$exclusive_log" " /exclusive/group/"
check "content {}: filtered repository only asked for its group" only_text "$other_log" " /filtered/group/"
check "content-filters: mirror asked for the Central artifact" has_text "$mirror_log" "/org/apiguardian/apiguardian-api/1.1.2/"

echo "-- robolectric: robolectric.dependency.repo.url"
start_repo robolectric-mirror "$MIRROR_REPO"
mirror_url=$server_url
other_url=''
exclusive_url=''
install_mirror "$mirror_url"
run_gradle robolectric help
out="$WORK/robolectric.out"
check_line "robolectric: unset property gets the mirror URL without trailing slash" "$out" "ROBOLECTRIC :a: ${mirror_url%/}"
check_line "robolectric: configureEach value in the build wins" "$out" "ROBOLECTRIC :b: https://custom.example/maven2"
check_line "robolectric: eager task configuration in the build wins" "$out" "ROBOLECTRIC :c: https://eager.example/maven2"

echo "== $assertions assertions, $failures failed, $((SECONDS - started))s"
[[ "$failures" -eq 0 ]]
