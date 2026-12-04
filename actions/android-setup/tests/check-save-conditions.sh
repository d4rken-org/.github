#!/usr/bin/env bash
# Checks that every step of the composite action that can run in save mode has !cancelled() or always() in its
# if:. Inner steps of a composite action default to success(), and consumers call save mode from an
# `if: always()` step, so after an earlier failed step of the job a step without one is skipped silently:
#   if: ${{ inputs.mode == 'setup' }}                              skipped, can't run in save mode
#   if: ${{ !cancelled() && inputs.mode == 'save' }}               accepted
#   if: ${{ always() && inputs.mode == 'save' }}                   accepted
#   if: ${{ inputs.mode == 'save' }}                               rejected
#   if: ${{ inputs.mode == 'save' }} # !cancelled() in the caller  rejected, comments don't count
#   if: ${{ inputs.mode == 'setup' || inputs.mode == 'save' }}     rejected
#   (no if:)                                                       rejected
# Runtime proof that such steps run after a failure: fixture run
# https://github.com/d4rken-org/.github/actions/runs/47250525232, job save-after-failure-check.
#
# Usage: check-save-conditions.sh [action.yml]
# Without an argument it checks actions/android-setup/action.yml. Only the steps under runs: steps: are read.
# Needs docker: the YAML is parsed by yq in a container.
set -euo pipefail

# yq 4.54.3
readonly YQ_IMAGE='mikefarah/yq:4.54.3@sha256:7834187596ad56fd5a81436114e0b0b9dd54c91bb43946d1f7145b2be5f9c3d2'

# One line per step: name, line of its if: (0 without one), line of the step, decoded if: value. Tabs and line
# breaks inside a value become spaces, so every step stays on one line and only the last field can be empty.
readonly STEPS_QUERY='
  if (.runs.steps | tag) != "!!seq" then error("no runs: steps: list") else
    .runs.steps[]
    | [
        (((.name // "") | tostring | select(. != "")) // "<unnamed>"),
        ((.if | line) // 0 | tostring),
        (line | tostring),
        (.if // "" | tostring)
      ]
    | map(sub("[\t\r\n]"; " "))
    | join("\t")
  end
'

file=${1:-"$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/action.yml"}
if [[ ! -f "$file" ]]; then
  echo "$file: not a file"
  exit 1
fi

if ! steps_tsv=$(docker run --rm -i "$YQ_IMAGE" "$STEPS_QUERY" <"$file"); then
  echo "$file: reading the steps with yq failed"
  exit 1
fi
if [[ -z "$steps_tsv" ]]; then
  echo "$file: no steps found under runs: steps:"
  exit 1
fi

# trim <text>: prints the text without leading and trailing whitespace
trim() {
  local text=${1#"${1%%[![:space:]]*}"}
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# setup_only <expression>: succeeds when the expression has no || or !( and one of its && conjuncts is exactly
# inputs.mode == 'setup'
setup_only() {
  local rest=$1 conjunct
  if [[ "$rest" == *'||'* || "$rest" == *'!('* ]]; then return 1; fi
  while :; do
    conjunct=${rest%%&&*}
    if [[ "$(trim "$conjunct")" == "inputs.mode == 'setup'" ]]; then return 0; fi
    if [[ "$conjunct" == "$rest" ]]; then return 1; fi
    rest=${rest#*&&}
  done
}

steps=0
save=0
rejected=0
while IFS=$'\t' read -r name if_line step_line if_value; do
  steps=$((steps + 1))
  expression=$(trim "$if_value")
  if [[ "$expression" == "\${{"*'}}' ]]; then
    expression=${expression#"\${{"}
    expression=$(trim "${expression%'}}'}")
  fi
  if [[ -n "$expression" ]] && setup_only "$expression"; then continue; fi
  save=$((save + 1))
  if [[ "$expression" == *'!cancelled()'* || "$expression" == *'always()'* ]]; then continue; fi
  line=$if_line
  if [[ "$line" == 0 ]]; then line=$step_line; fi
  echo "$file:$line: step '$name' can run in save mode but its if: has neither !cancelled() nor always()"
  rejected=$((rejected + 1))
done <<<"$steps_tsv"

echo "check-save-conditions: $steps steps, $save can run in save mode, $rejected rejected"
[[ "$rejected" -eq 0 ]]
