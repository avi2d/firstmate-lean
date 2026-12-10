#!/usr/bin/env bash
# Compatibility wrapper: fm-captain-check.sh is now fm-person-check.sh.
# Kept so running workers and existing checkouts keep working; new code calls fm-person-check.sh.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-person-check.sh" "$@"
