#!/usr/bin/env bash
# Queries the Actions caches of one ref for the android-setup fixture workflow.
#
# Usage:
#   caches.sh expect-some <prefix>   Fails unless at least one entry's key starts with prefix.
#   caches.sh expect-none <prefix>   Fails if any entry's key starts with prefix.
#   caches.sh report                 Writes the entries of this run attempt and the gradle-* entries to the job
#                                    summary, with per-shape totals of the asfx- entries.
#
# Environment:
#   GH_TOKEN      Token with actions: read
#   REPO          owner/repo
#   REF           Full Git ref whose caches are listed, e.g. refs/pull/12/merge
#   RUN_ID, RUN_ATTEMPT, RUNNER_OS, GITHUB_STEP_SUMMARY   report only
set -euo pipefail

die() {
  echo "::error::$*"
  exit 1
}

require_env() {
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || die "$name is not set"
  done
}

uri() {
  jq -rn --arg s "$1" '$s | @uri'
}

# list_entries [key prefix]: prints one JSON array of every cache entry of REF, optionally narrowed by the API's
# key prefix filter
list_entries() {
  local url
  url="repos/$REPO/actions/caches?ref=$(uri "$REF")&per_page=100"
  if [[ -n "${1:-}" ]]; then
    url="$url&key=$(uri "$1")"
  fi
  gh api --paginate "$url" | jq -s '[.[].actions_caches[]]'
}

# indent <text>: prints each line of text indented by two spaces
indent() {
  local line
  while IFS= read -r line; do
    printf '  %s\n' "$line"
  done <<<"$1"
}

# matching_keys <prefix>
matching_keys() {
  list_entries "$1" | jq -r --arg prefix "$1" '.[] | select(.key | startswith($prefix)) | .key'
}

cmd_expect_some() {
  local prefix=$1 keys
  keys="$(matching_keys "$prefix")"
  [[ -n "$keys" ]] || die "No cache entry of $REF has a key starting with $prefix"
  echo "Cache entries of $REF starting with $prefix:"
  indent "$keys"
}

cmd_expect_none() {
  local prefix=$1 keys
  keys="$(matching_keys "$prefix")"
  if [[ -n "$keys" ]]; then
    echo "Cache entries of $REF starting with $prefix:"
    indent "$keys"
    die "Expected no cache entry of $REF with a key starting with $prefix"
  fi
  echo "No cache entry of $REF has a key starting with $prefix"
}

cmd_report() {
  require_env RUN_ID RUN_ATTEMPT RUNNER_OS GITHUB_STEP_SUMMARY
  local run_prefix="asfx-$RUN_ID-$RUN_ATTEMPT-"
  local robolectric_prefix="$RUNNER_OS-robolectric-asfx-$RUN_ID-$RUN_ATTEMPT"
  local entries
  entries="$(list_entries | jq --arg run "$run_prefix" --arg robo "$robolectric_prefix" '
    [.[] | select(.key | startswith($run) or startswith($robo) or startswith("gradle-"))] | sort_by(.key)')"

  local totals
  totals="$(jq -r --arg run "$run_prefix" '
    [.[] | select(.key | startswith($run))
      | {shape: (.key | ltrimstr($run) | sub("-gradle-.*$"; "")), size: .size_in_bytes}]
    | group_by(.shape)[]
    | "\(.[0].shape)\t\(length)\t\(map(.size) | add / 1048576 * 10 | round / 10)"' <<<"$entries")"

  echo "Per-shape totals of the $run_prefix entries (shape, entries, MiB):"
  if [[ -n "$totals" ]]; then
    printf '%s\n' "$totals"
  else
    echo "  none"
  fi

  {
    echo "### Cache entries of \`$REF\`"
    echo
    echo "Keys starting with \`$run_prefix\`, \`$robolectric_prefix\` or \`gradle-\`."
    echo
    if [[ "$(jq length <<<"$entries")" -eq 0 ]]; then
      echo "None."
    else
      echo "| Key | MiB | Created | Note |"
      echo "| --- | ---: | --- | --- |"
      jq -r --arg run "$run_prefix" --arg robo "$robolectric_prefix" '
        def cell: gsub("\\|"; "\\|");
        .[]
        | (if (.key | startswith("gradle-")) then
             "setup-gradle content-addressed entry, deduplicated across runs: may be shared with other runs or older than this one"
           elif (.key | startswith($run)) then
             "Gradle home of shape \(.key | ltrimstr($run) | sub("-gradle-.*$"; ""))"
           else
             "Robolectric jars"
           end) as $note
        | "| `\(.key | cell)` | \(.size_in_bytes / 1048576 * 10 | round / 10) | \(.created_at) | \($note) |"' <<<"$entries"
    fi
    echo
    echo "#### Per-shape totals of the \`$run_prefix\` entries"
    echo
    if [[ -n "$totals" ]]; then
      echo "| Shape | Entries | MiB |"
      echo "| --- | ---: | ---: |"
      awk -F '\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }' <<<"$totals"
    else
      echo "None."
    fi
  } >>"$GITHUB_STEP_SUMMARY"
}

require_env GH_TOKEN REPO REF
case "${1:-}" in
  expect-some | expect-none)
    (($# == 2)) || die "usage: caches.sh $1 <prefix>"
    [[ -n "$2" ]] || die "the prefix must not be empty"
    if [[ "$1" == expect-some ]]; then cmd_expect_some "$2"; else cmd_expect_none "$2"; fi
    ;;
  report) cmd_report ;;
  *) die "usage: caches.sh expect-some <prefix> | expect-none <prefix> | report" ;;
esac
