#!/usr/bin/env bash
# Checks that every step of the composite action that can run in save mode has !cancelled() or always() in its
# if:. Inner steps of a composite action default to success(), and consumers call save mode from an
# `if: always()` step, so after an earlier failed step of the job a step without one is skipped silently:
#   if: ${{ inputs.mode == 'setup' }}                              skipped, can't run in save mode
#   if: ${{ !cancelled() && inputs.mode == 'save' }}               accepted
#   if: ${{ always() && inputs.mode == 'save' }}                   accepted
#   if: ${{ inputs.mode == 'save' }}                               rejected
#   (no if:)                                                       rejected
# Runtime proof that such steps run after a failure: fixture run
# https://github.com/d4rken-org/.github/actions/runs/47250525232, job save-after-failure-check.
#
# Usage: check-save-conditions.sh [action.yml]
# Without an argument it checks actions/android-setup/action.yml. Only the steps under runs: steps: are read.
set -euo pipefail

file=${1:-"$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/action.yml"}
if [[ ! -f "$file" ]]; then
  echo "$file: not a file"
  exit 1
fi

runs_re='^runs:[[:space:]]*(#.*)?$'
steps_re='^[[:space:]]+steps:[[:space:]]*(#.*)?$'
skip_re='^[[:space:]]*(#.*)?$'
top_level_re='^[^[:space:]#]'
indent_re='^([[:space:]]*)(.*)$'
item_re='^-([[:space:]]+)(.*)$'
name_re='^name:[[:space:]]*(.*[^[:space:]])[[:space:]]*$'
if_re='^if:[[:space:]]*(.*)$'
double_quoted_re='^"(.*)"$'
single_quoted_re="^'(.*)'\$"

steps=0
save=0
rejected=0
have_step=0
name=''
name_line=0
have_if=0
if_value=''
if_line=0

# finish_step: classifies the step collected so far
finish_step() {
  local line
  if ((!have_step)); then return 0; fi
  steps=$((steps + 1))
  if ((have_if)) && [[ "$if_value" == *"inputs.mode == 'setup'"* ]]; then return 0; fi
  save=$((save + 1))
  if ((have_if)) && [[ "$if_value" == *'!cancelled()'* || "$if_value" == *'always()'* ]]; then return 0; fi
  line=$name_line
  if ((have_if)); then line=$if_line; fi
  echo "$file:$line: step '$name' can run in save mode but its if: has neither !cancelled() nor always()"
  rejected=$((rejected + 1))
}

in_runs=0
in_steps=0
item_indent=-1
key_indent=-1
lineno=0
while IFS= read -r line || [[ -n "$line" ]]; do
  lineno=$((lineno + 1))
  if ((!in_runs)); then
    if [[ "$line" =~ $runs_re ]]; then in_runs=1; fi
    continue
  fi
  if [[ "$line" =~ $top_level_re ]]; then break; fi
  if ((!in_steps)); then
    if [[ "$line" =~ $steps_re ]]; then in_steps=1; fi
    continue
  fi
  if [[ "$line" =~ $skip_re ]]; then continue; fi

  [[ "$line" =~ $indent_re ]]
  indent=${#BASH_REMATCH[1]}
  rest=${BASH_REMATCH[2]}
  if ((item_indent < 0)); then
    if [[ ! "$rest" =~ $item_re ]]; then break; fi
    item_indent=$indent
  fi
  if ((indent < item_indent)); then break; fi
  if ((indent == item_indent)); then
    # A key at the indent of the list items ends the steps list
    if [[ ! "$rest" =~ $item_re ]]; then break; fi
    finish_step
    have_step=1
    name='<unnamed>'
    name_line=$lineno
    have_if=0
    if_value=''
    if_line=0
    key_indent=$((item_indent + 1 + ${#BASH_REMATCH[1]}))
    indent=$key_indent
    rest=${BASH_REMATCH[2]}
  fi
  if ((indent != key_indent)); then continue; fi

  if [[ "$rest" =~ $name_re ]]; then
    name=${BASH_REMATCH[1]}
    if [[ "$name" =~ $double_quoted_re || "$name" =~ $single_quoted_re ]]; then name=${BASH_REMATCH[1]}; fi
  elif [[ "$rest" =~ $if_re ]]; then
    have_if=1
    if_value=${BASH_REMATCH[1]}
    if_line=$lineno
  fi
done <"$file"
finish_step

if ((steps == 0)); then
  echo "$file: no steps found under runs: steps:"
  exit 1
fi

echo "check-save-conditions: $steps steps, $save can run in save mode, $rejected rejected"
[[ "$rejected" -eq 0 ]]
