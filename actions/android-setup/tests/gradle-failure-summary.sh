#!/usr/bin/env bash
# Writes the lines of a Gradle log that name unresolved coordinates or Maven Central URLs to the job summary.
#
# Usage: gradle-failure-summary.sh <gradle log> <title>
# Environment: GITHUB_STEP_SUMMARY
set -euo pipefail

if (($# != 2)); then
  echo "usage: gradle-failure-summary.sh <gradle log> <title>" >&2
  exit 2
fi
log=$1
title=$2
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is not set}"

readonly PATTERN='Could not resolve|Could not find|Could not GET|Could not HEAD|repo\.maven\.apache\.org|repo1\.maven\.org|Failed to fetch maven artifact'
readonly MAX_LINES=200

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
      total="$(wc -l <<<"$matches")"
      if ((total > MAX_LINES)); then
        echo "$((total)) matching lines, the first $MAX_LINES:"
      else
        echo "$((total)) matching lines:"
      fi
      echo
      echo '````'
      head -n "$MAX_LINES" <<<"$matches"
      echo '````'
    fi
  fi
} | tee -a "$GITHUB_STEP_SUMMARY"
