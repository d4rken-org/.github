#!/usr/bin/env bash
# Hermetic tests for mirror-guard.sh and maven-mirror.init.gradle.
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
