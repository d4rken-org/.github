#!/usr/bin/env bash
# Writes the lines of a Gradle log that name unresolved coordinates or Maven Central URLs to the job summary.
#
# Usage: gradle-failure-summary.sh <gradle log> <title>
# Environment: GITHUB_STEP_SUMMARY
#   GRADLE_TEST_RESULTS  optional; a directory of JUnit XML reports. Gradle's default test logging prints only
#                        exception classes, so a failed Robolectric fetch names its coordinate and URL only there.
set -euo pipefail

if (($# != 2)); then
  echo "usage: gradle-failure-summary.sh <gradle log> <title>" >&2
  exit 2
fi
log=$1
title=$2
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is not set}"

readonly PATTERN='Could not resolve|Could not find|Could not GET|Could not HEAD|repo\.maven\.apache\.org|repo1\.maven\.org|Failed to fetch maven artifact'
readonly TEST_PATTERN='Failed to fetch maven artifact|Server returned HTTP response code|https?://|Could not resolve|Could not find|repo\.maven\.apache\.org|repo1\.maven\.org'
readonly MAX_LINES=200

# print_matches <matches>: the count, then at most MAX_LINES of them in a fenced block
print_matches() {
  local total
  total="$(wc -l <<<"$1")"
  if ((total > MAX_LINES)); then
    echo "$((total)) matching lines, the first $MAX_LINES:"
  else
    echo "$((total)) matching lines:"
  fi
  echo
  echo '````'
  head -n "$MAX_LINES" <<<"$1"
  echo '````'
}

{
  echo "### Gradle resolution failures: $title"
  echo
  if [[ ! -f "$log" ]]; then
    echo "No Gradle log at \`$log\`: the build did not start."
  else
    # Unique lines in log order
    matches="$(grep -E -- "$PATTERN" "$log" | awk '!seen[$0]++' || true)"
    if [[ -z "$matches" ]]; then
      echo "No line in the Gradle log names an unresolved coordinate, a Maven Central URL or a failed Robolectric fetch."
    else
      print_matches "$matches"
    fi
  fi
  if [[ -n "${GRADLE_TEST_RESULTS:-}" && -d "$GRADLE_TEST_RESULTS" ]]; then
    echo
    echo "#### Test failures"
    echo
    # Unique lines in report order
    matches="$(
      find "$GRADLE_TEST_RESULTS" -name '*.xml' -print0 | sort -z |
        while IFS= read -r -d '' report; do
          grep -E -- "$TEST_PATTERN" "$report" || true
        done | awk '!seen[$0]++'
    )"
    if [[ -z "$matches" ]]; then
      echo "No line in the test reports under \`$GRADLE_TEST_RESULTS\` names a failed fetch, an HTTP error or a URL."
    else
      print_matches "$matches"
    fi
  fi
} | tee -a "$GITHUB_STEP_SUMMARY"
