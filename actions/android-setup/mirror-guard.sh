#!/usr/bin/env bash
# Installs or removes the Gradle init script that puts a Maven Central mirror ahead of Maven Central.
# The mirror is probed first; an unreachable or broken mirror only produces a warning, never a failure.
#
# Environment:
#   MIRROR_ENABLED                 'true' installs the init script, 'false' removes it. Required.
#   MIRROR_URL                     Mirror base URL, http(s)://, no quotes, whitespace or backslashes.
#                                  Required when enabled. Normalized to one trailing slash.
#   MIRROR_PROBE_PATH              Path probed below MIRROR_URL. Default: junit/junit/4.13.2/junit-4.13.2.pom.sha1
#   MIRROR_PROBE_CONNECT_TIMEOUT   curl --connect-timeout in seconds. Default: 5
#   MIRROR_PROBE_MAX_TIME          curl --max-time in seconds. Default: 15
#   GRADLE_USER_HOME               The script goes to ${GRADLE_USER_HOME:-$HOME/.gradle}/init.d/.
set -euo pipefail

readonly SCRIPT_NAME='d4rken-org-android-setup-maven-mirror.gradle'
readonly PLACEHOLDER='@MIRROR_URL@'

template="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/maven-mirror.init.gradle"
init_dir="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"
target="$init_dir/$SCRIPT_NAME"

remove_script() {
  if [[ -e "$target" ]]; then
    rm -f -- "$target"
    echo "Removed $target"
  fi
}

case "${MIRROR_ENABLED:-}" in
  false)
    remove_script
    echo "Maven Central mirror disabled"
    exit 0
    ;;
  true) ;;
  *)
    echo "::error::MIRROR_ENABLED must be 'true' or 'false', got '${MIRROR_ENABLED:-}'"
    exit 1
    ;;
esac

url="${MIRROR_URL:-}"
url_pattern='^https?://[^/[:space:]"'"'"'\\][^[:space:]"'"'"'\\]*$'
if [[ ! "$url" =~ $url_pattern ]]; then
  echo "::error::MIRROR_URL must be an http(s) URL without quotes, whitespace or backslashes, got '$url'"
  exit 1
fi
while [[ "$url" == */ ]]; do
  url="${url%/}"
done
url="$url/"

probe_url="$url${MIRROR_PROBE_PATH:-junit/junit/4.13.2/junit-4.13.2.pom.sha1}"
curl_err="$(mktemp)"
trap 'rm -f -- "$curl_err"' EXIT

curl_rc=0
status="$(curl --silent --show-error --location --max-redirs 5 --output /dev/null \
  --write-out '%{http_code}' \
  --connect-timeout "${MIRROR_PROBE_CONNECT_TIMEOUT:-5}" \
  --max-time "${MIRROR_PROBE_MAX_TIME:-15}" \
  "$probe_url" 2>"$curl_err")" || curl_rc=$?

if [[ "$curl_rc" -ne 0 ]]; then
  reason="curl exit $curl_rc: $(head -n 1 "$curl_err")"
elif [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
  reason="HTTP $status"
else
  reason=''
fi

if [[ -n "$reason" ]]; then
  echo "::warning::Maven Central mirror probe of $probe_url failed ($reason), building without the mirror"
  remove_script
  exit 0
fi

content="$(<"$template")"
prefix="${content%%"$PLACEHOLDER"*}"
suffix="${content#*"$PLACEHOLDER"}"
if [[ "$prefix" == "$content" || "$suffix" == *"$PLACEHOLDER"* ]]; then
  echo "::error::$template must contain $PLACEHOLDER exactly once"
  exit 1
fi

mkdir -p -- "$init_dir"
tmp="$(mktemp "$init_dir/.$SCRIPT_NAME.XXXXXX")"
trap 'rm -f -- "$curl_err" "$tmp"' EXIT
printf '%s%s%s\n' "$prefix" "$url" "$suffix" >"$tmp"
chmod 644 "$tmp"
mv -f -- "$tmp" "$target"
echo "Maven Central mirror $url installed as $target"
