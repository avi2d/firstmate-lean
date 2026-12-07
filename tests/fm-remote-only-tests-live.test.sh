#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-remote-only-tests-live)
mkdir -p "$TMP_ROOT"/{bin,user,pi}
for tool in bun tsc; do
  cat > "$TMP_ROOT/bin/$tool" <<'SH'
#!/bin/sh
printf 'fixture reached %s %s\n' "${0##*/}" "$*"
SH
  chmod +x "$TMP_ROOT/bin/$tool"
done

(
  fm_live_gate default-on FM_REMOTE_ONLY_TESTS_LIVE pi node npm
  pi_version=$(pi --version)
  pi_dir=$(dirname "$(command -v pi)")
  package=
  for candidate in "${FM_PI_PACKAGE_DIR:-}" "$(npm root -g)/@earendil-works/pi-coding-agent" \
    "$pi_dir/../@earendil-works/pi-coding-agent"; do
    [ -f "$candidate/dist/index.js" ] || continue
    installed=$(node -p 'require(process.argv[1]).version' "$candidate/package.json")
    [ "$installed" = "$pi_version" ] || continue
    package=$candidate
    break
  done
  [ -n "$package" ] || fail "Pi $pi_version: SDK not found; set FM_PI_PACKAGE_DIR to its package directory"
  env -i PATH="$TMP_ROOT/bin:$PATH" HOME="$TMP_ROOT/user" PI_VERSION="$pi_version" \
    node "$ROOT/tests/fixtures/fm-remote-only-tests-pi.mjs" "$ROOT" "$package" "$TMP_ROOT/pi" \
    || fail "Pi $pi_version: remote-only shell guard failed"
)

(
  fm_live_gate default-on FM_REMOTE_ONLY_TESTS_LIVE claude node
  claude_version=$(claude --version)
  env -i PATH="$TMP_ROOT/bin:$PATH" HOME="$TMP_ROOT/user" CLAUDE_VERSION="${claude_version%% *}" \
    node "$ROOT/tests/fixtures/fm-remote-only-tests-claude.mjs" "$ROOT" "$(command -v claude)" "$TMP_ROOT/claude" \
    || fail "Claude Code $claude_version: remote-only shell guard failed"
)
