#!/usr/bin/env bash
# Token-free installed Pi RPC check with a synthetic provider and fake tools.
# Enable FM_EXTENSION_RELOAD_LIVE=1 to require the installed tools.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_EXTENSION_RELOAD_LIVE pi node
if [ "$(uname -s)" != Linux ]; then
  printf 'skip: the fixture drives a Linux process group\n'
  exit 0
fi
TMP_ROOT=$(fm_test_tmproot fm-extension-reload-live)
PI_VERSION=$(pi --version)
if env -u FM_TASK_ID -u FM_TASK_INBOX node "$ROOT/tests/fixtures/fm-extension-reload-live.mjs" "$(command -v pi)" "$TMP_ROOT"; then
  pass "Pi $PI_VERSION supervisor stops refusing bash once the update that removed an extension's policy settles"
else
  fail "Pi $PI_VERSION supervisor kept running a removed extension's refusal after the update settled"
fi
