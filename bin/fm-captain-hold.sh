#!/usr/bin/env bash
# Compatibility wrapper: fm-captain-hold.sh is now fm-person-hold.sh.
# Kept so running workers and existing checkouts keep working; new code calls fm-person-hold.sh.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-person-hold.sh" "$@"
