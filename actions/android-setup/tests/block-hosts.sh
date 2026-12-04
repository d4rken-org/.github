#!/usr/bin/env bash
# Points every host at 0.0.0.0 and :: in /etc/hosts, then fails unless HTTPS to each of them fails.
# CI only: needs passwordless sudo.
#
# Usage: block-hosts.sh <host>...
set -euo pipefail

if (($# == 0)); then
  echo "usage: block-hosts.sh <host>..." >&2
  exit 2
fi

for host in "$@"; do
  printf '0.0.0.0 %s\n:: %s\n' "$host" "$host"
done | sudo tee -a /etc/hosts >/dev/null

failed=0
for host in "$@"; do
  addresses="$(getent ahosts "$host" | awk '{ print $1 }' | sort -u | tr '\n' ' ' || true)"
  echo "$host resolves to: ${addresses:-nothing}"
  # Any HTTP response, even an error status, means the host is still reachable.
  if curl -sS --max-time 10 -o /dev/null "https://$host/"; then
    echo "::error::$host is still reachable after blocking it in /etc/hosts"
    failed=1
  else
    echo "$host is blocked"
  fi
done
exit "$failed"
