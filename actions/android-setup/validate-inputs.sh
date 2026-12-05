#!/usr/bin/env bash
# Validates the android-setup action inputs that the scripts depend on.
#
# Environment:
#   MAVEN_MIRROR   'true' or 'false'
set -euo pipefail

failed=0

case "${MAVEN_MIRROR:-}" in
  true | false) ;;
  *)
    echo "::error::maven-mirror must be 'true' or 'false', got '${MAVEN_MIRROR:-}'"
    failed=1
    ;;
esac

exit "$failed"
