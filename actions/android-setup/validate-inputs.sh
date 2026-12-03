#!/usr/bin/env bash
# Validates the android-setup action inputs that the scripts and step conditions depend on.
#
# Environment:
#   SETUP_MODE     'setup' or 'save'
#   MAVEN_MIRROR   'true' or 'false'
#   ROBOLECTRIC_ENABLED, ROBOLECTRIC_VERSION, ROBOLECTRIC_GROUP, ROBOLECTRIC_INSTANCE: see robolectric.sh
set -euo pipefail

failed=0

case "${SETUP_MODE:-}" in
  setup | save) ;;
  *)
    echo "::error::mode must be 'setup' or 'save', got '${SETUP_MODE:-}'"
    failed=1
    ;;
esac

case "${MAVEN_MIRROR:-}" in
  true | false) ;;
  *)
    echo "::error::maven-mirror must be 'true' or 'false', got '${MAVEN_MIRROR:-}'"
    failed=1
    ;;
esac

"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/robolectric.sh" validate || failed=1

exit "$failed"
