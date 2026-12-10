#!/usr/bin/env bash
# Compatibility wrapper: fm-crew-state.sh is now fm-worker-state.sh.
# Kept so running workers and existing checkouts keep working; new code calls fm-worker-state.sh.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-worker-state.sh" "$@"
