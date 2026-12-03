#!/usr/bin/env bash
# Checks that every `uses:` is pinned to a full commit SHA with a version comment:
#   uses: actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd # v6.0.2   accepted
#   uses: ./actions/android-setup                                              accepted
#   uses: docker://alpine@sha256:<64 hex>                                      accepted
#   uses: actions/checkout@v6                                                  rejected
#
# Usage: check-pins.sh [file...]
# Without arguments it checks actions/android-setup/**/*.yml (except test-fixture/ and tests/builds/) and
# .github/workflows/android-setup-*.yml in this repository; patterns that match nothing are fine.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

files=()
if (($#)); then
  files=("$@")
else
  action_dir="$root/actions/android-setup"
  if [[ -d "$action_dir" ]]; then
    while IFS= read -r -d '' file; do
      files+=("$file")
    done < <(find "$action_dir" \( -path "$action_dir/test-fixture" -o -path "$action_dir/tests/builds" \) -prune \
      -o -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | LC_ALL=C sort -z)
  fi
  shopt -s nullglob
  files+=("$root"/.github/workflows/android-setup-*.yml)
  shopt -u nullglob
fi

uses_re='^[[:space:]]*(-[[:space:]]+)?uses:(.*)$'
trim_re='^[[:space:]]*(.*[^[:space:]])?[[:space:]]*$'
double_quoted_re='^"(.*)"$'
single_quoted_re="^'(.*)'\$"
docker_re='^docker://[^@[:space:]]+@sha256:[0-9a-f]{64}$'
remote_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[^@[:space:]]+)?@([^@[:space:]]+)$'
version_re='^v[0-9]+(\.[0-9]+)*$'

# classify <text after "uses:">: sets reason, empty when accepted
classify() {
  local value=$1 comment='' ref
  if [[ "$value" == *'#'* ]]; then
    comment=${value#*#}
    value=${value%%#*}
  fi
  [[ "$value" =~ $trim_re ]] && value=${BASH_REMATCH[1]}
  [[ "$comment" =~ $trim_re ]] && comment=${BASH_REMATCH[1]}
  if [[ "$value" =~ $double_quoted_re || "$value" =~ $single_quoted_re ]]; then
    value=${BASH_REMATCH[1]}
  fi

  reason=''
  if [[ -z "$value" ]]; then
    reason="empty uses value"
  elif [[ "$value" == ./* ]]; then
    return 0
  elif [[ "$value" == docker://* ]]; then
    [[ "$value" =~ $docker_re ]] || reason="docker image not pinned by @sha256:<64 hex>: $value"
  elif [[ "$value" =~ $remote_re ]]; then
    ref=${BASH_REMATCH[2]}
    if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
      [[ "$comment" =~ $version_re ]] || reason="missing '# v<version>' comment after the SHA: $value"
    elif [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
      reason="commit SHA is not lowercase: $value"
    elif [[ "$ref" =~ ^[0-9a-fA-F]{7,39}$ ]]; then
      reason="short SHA instead of the full 40-character commit SHA: $value"
    else
      reason="branch or tag ref instead of a commit SHA: $value"
    fi
  else
    reason="not a ./ path, owner/repo[/path]@<sha> or docker://…@sha256: reference: $value"
  fi
}

checked=0
rejected=0
for file in "${files[@]}"; do
  name=${file#"$root/"}
  if [[ ! -f "$file" ]]; then
    echo "$name: not a file"
    rejected=$((rejected + 1))
    continue
  fi
  lineno=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    [[ "$line" =~ $uses_re ]] || continue
    checked=$((checked + 1))
    classify "${BASH_REMATCH[2]}"
    if [[ -n "$reason" ]]; then
      echo "$name:$lineno: $reason"
      rejected=$((rejected + 1))
    fi
  done <"$file"
done

echo "check-pins: $checked uses in ${#files[@]} files, $rejected rejected"
[[ "$rejected" -eq 0 ]]
