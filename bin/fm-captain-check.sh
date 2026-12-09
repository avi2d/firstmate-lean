#!/usr/bin/env bash
# Compatibility wrapper: fm-captain-check.sh is now fm-user-check.sh.
# Kept so running workers and existing checkouts keep working; new code calls fm-user-check.sh.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-user-check.sh" "$@"
