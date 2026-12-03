#!/usr/bin/env bash
# Robolectric android-all jar cache for the android-setup action.
#
# Usage: robolectric.sh validate|key|restore|save-check
#   validate    Checks the robolectric inputs.
#   key         Writes prefix, key and instance to GITHUB_OUTPUT.
#   restore     Runs after the cache restore: drops jars that fail their SHA-512 check and records the
#               surviving jars and ROBOLECTRIC_KEY as this job's baseline.
#   save-check  Runs before the cache save: writes save=true and the baseline key to GITHUB_OUTPUT when a jar
#               was added or changed since the baseline. Jars removed since then don't count.
#
# Environment:
#   ROBOLECTRIC_ENABLED    'true' or 'false'. validate only.
#   ROBOLECTRIC_VERSION    Part of the cache key. Required by key, and by validate when enabled.
#   ROBOLECTRIC_GROUP      Cache group. Default: default
#   ROBOLECTRIC_INSTANCE   Empty means GITHUB_JOB, plus the first 8 hex of the SHA-256 of MATRIX_JSON
#                          when the job has a matrix.
#   MATRIX_JSON            toJSON(matrix) of the job: 'null' or empty without a matrix.
#   ROBOLECTRIC_KEY        Primary cache key. restore only.
#   RUNNER_OS, RUNNER_TEMP, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_JOB, GITHUB_OUTPUT, HOME
set -euo pipefail

readonly SAFE_PATTERN='^[A-Za-z0-9._+-]+$'

repo="$HOME/.m2/repository"
jar_dirs=("$repo/org/robolectric/android-all-instrumented" "$repo/org/robolectric/android-all")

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

# require_safe <input name> <value>
require_safe() {
  [[ "$2" =~ $SAFE_PATTERN ]] || die "$1 may only contain letters, digits, '.', '_', '+' and '-', got '$2'"
}

# digest <bits>: hex digest of stdin
digest() {
  local out
  if command -v "sha$1sum" >/dev/null 2>&1; then
    out="$("sha$1sum")"
  else
    out="$(shasum -a "$1")"
  fi
  printf '%s\n' "${out%% *}"
}

# Sets group, instance and state_dir
resolve_inputs() {
  group="${ROBOLECTRIC_GROUP:-default}"
  require_safe robolectric-group "$group"
  if [[ -n "${ROBOLECTRIC_INSTANCE:-}" ]]; then
    require_safe robolectric-instance "$ROBOLECTRIC_INSTANCE"
    instance=$ROBOLECTRIC_INSTANCE
  else
    require_env GITHUB_JOB
    instance="${GITHUB_JOB//[^A-Za-z0-9._+-]/_}"
    local compact matrix_hash
    compact="$(tr -d '[:space:]' <<<"${MATRIX_JSON:-}")"
    if [[ -n "$compact" && "$compact" != 'null' && "$compact" != '{}' ]]; then
      matrix_hash="$(printf '%s' "$MATRIX_JSON" | digest 256)"
      instance="$instance-${matrix_hash:0:8}"
    fi
  fi
  require_env RUNNER_TEMP
  state_dir="$RUNNER_TEMP/android-setup-robolectric/$group-$instance"
}

# validate_jars <manifest>: removes every jar without a matching .sha512 sibling, together with that sibling,
# and writes sorted "<sha512> <path below ~/.m2/repository>" lines of the remaining jars to the manifest.
# Sets dropped.
validate_jars() {
  local jar sums expected actual
  local -a lines=()
  dropped=0
  mkdir -p -- "${jar_dirs[@]}"
  while IFS= read -r -d '' jar; do
    sums="$jar.sha512"
    if [[ -f "$sums" ]]; then
      expected="$(tr -d '[:space:]' <"$sums" | tr 'A-F' 'a-f')"
      actual="$(digest 512 <"$jar")"
      if [[ "$expected" == "$actual" ]]; then
        lines+=("$actual ${jar#"$repo/"}")
        continue
      fi
      echo "Dropping ${jar#"$repo/"}: its SHA-512 does not match ${sums##*/}"
    else
      echo "Dropping ${jar#"$repo/"}: ${sums##*/} is missing"
    fi
    rm -f -- "$jar" "$sums"
    dropped=$((dropped + 1))
  done < <(find "${jar_dirs[@]}" -type f -name '*.jar' -print0)
  if ((${#lines[@]})); then
    printf '%s\n' "${lines[@]}" | LC_ALL=C sort >"$1"
  else
    : >"$1"
  fi
}

count_lines() {
  local n
  n="$(wc -l <"$1")"
  echo $((n))
}

cmd_validate() {
  case "${ROBOLECTRIC_ENABLED:-}" in
    true | false) ;;
    *) die "robolectric must be 'true' or 'false', got '${ROBOLECTRIC_ENABLED:-}'" ;;
  esac
  require_safe robolectric-group "${ROBOLECTRIC_GROUP:-default}"
  if [[ -n "${ROBOLECTRIC_INSTANCE:-}" ]]; then
    require_safe robolectric-instance "$ROBOLECTRIC_INSTANCE"
  fi
  if [[ "$ROBOLECTRIC_ENABLED" == 'true' && -z "${ROBOLECTRIC_VERSION:-}" ]]; then
    die "robolectric-version is required when robolectric is 'true'"
  fi
  if [[ -n "${ROBOLECTRIC_VERSION:-}" ]]; then
    require_safe robolectric-version "$ROBOLECTRIC_VERSION"
  fi
}

cmd_key() {
  [[ -n "${ROBOLECTRIC_VERSION:-}" ]] || die "robolectric-version is required when robolectric is 'true'"
  require_safe robolectric-version "$ROBOLECTRIC_VERSION"
  resolve_inputs
  require_env RUNNER_OS GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_OUTPUT
  local prefix="$RUNNER_OS-robolectric-$group-$ROBOLECTRIC_VERSION-"
  local key="$prefix$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$instance"
  {
    echo "prefix=$prefix"
    echo "key=$key"
    echo "instance=$instance"
  } >>"$GITHUB_OUTPUT"
  echo "Robolectric cache key $key, restoring from prefix $prefix"
}

cmd_restore() {
  resolve_inputs
  require_env ROBOLECTRIC_KEY
  mkdir -p -- "$state_dir"
  validate_jars "$state_dir/baseline"
  printf '%s\n' "$ROBOLECTRIC_KEY" >"$state_dir/key"
  echo "Robolectric cache: $(count_lines "$state_dir/baseline") valid jars restored, $dropped dropped"
}

cmd_save_check() {
  resolve_inputs
  require_env GITHUB_OUTPUT
  if [[ ! -f "$state_dir/baseline" || ! -f "$state_dir/key" ]]; then
    echo "No Robolectric restore state for group '$group' and instance '$instance' in this job, not saving."
    echo "Setup mode with robolectric: 'true' and the same robolectric-group and robolectric-instance has to" \
      "run earlier in the same job; it didn't, or it failed before restoring the cache."
    echo "save=false" >>"$GITHUB_OUTPUT"
    return 0
  fi
  local key changed
  key="$(<"$state_dir/key")"
  validate_jars "$state_dir/current"
  changed="$state_dir/changed"
  LC_ALL=C comm -13 "$state_dir/baseline" "$state_dir/current" >"$changed"
  echo "Robolectric cache: $(count_lines "$state_dir/baseline") jars restored, $(count_lines "$state_dir/current") now" \
    "($dropped dropped as invalid), $(count_lines "$changed") added or changed"
  if [[ -s "$changed" ]]; then
    sed 's/^[^ ]* /  /' "$changed"
    echo "save=true" >>"$GITHUB_OUTPUT"
    echo "Saving as $key"
  else
    echo "save=false" >>"$GITHUB_OUTPUT"
    echo "Nothing new, not saving"
  fi
  echo "key=$key" >>"$GITHUB_OUTPUT"
}

case "${1:-}" in
  validate) cmd_validate ;;
  key) cmd_key ;;
  restore) cmd_restore ;;
  save-check) cmd_save_check ;;
  *) die "usage: robolectric.sh validate|key|restore|save-check" ;;
esac
