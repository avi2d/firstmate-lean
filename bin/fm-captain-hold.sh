#!/usr/bin/env bash
# Compatibility wrapper: fm-captain-hold.sh is now fm-user-hold.sh.
# Kept so running workers and existing checkouts keep working; new code calls fm-user-hold.sh.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-user-hold.sh" "$@"
