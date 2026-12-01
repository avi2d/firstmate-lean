#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_MERGE_GUARD_LIVE pi node npm
version=$(pi --version)
pi_dir=$(dirname "$(command -v pi)")
package=''
for candidate in "${FM_PI_PACKAGE_DIR:-}" "$(npm root -g)/@earendil-works/pi-coding-agent" \
  "$pi_dir/../@earendil-works/pi-coding-agent"; do
  [ -f "$candidate/dist/index.js" ] || continue
  installed=$(node -p 'require(process.argv[1]).version' "$candidate/package.json")
  [ "$installed" = "$version" ] || continue
  package=$candidate
  break
done
[ -n "$package" ] || fail "Pi $version: SDK not found; set FM_PI_PACKAGE_DIR to its package directory"

TMP_ROOT=$(fm_test_tmproot fm-merge-guard-live)
mkdir -p "$TMP_ROOT/user"
if env -i PATH="$PATH" HOME="$TMP_ROOT/user" TERM=dumb NODE_NO_WARNINGS=1 \
  node "$ROOT/tests/fixtures/fm-merge-guard-sdk.mjs" "$ROOT" "$package" "$TMP_ROOT"; then
  pass "Pi $version: Code Mode cannot execute a denied merge in either role"
else
  fail "Pi $version: Code Mode merge protection failed"
fi
