#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures/subquo/snapshot.sh
. "$ROOT/tests/fixtures/subquo/snapshot.sh"

LAB=$(fm_test_tmproot fm-quota-choose)
TOOL="$ROOT/bin/fm-quota-choose.sh"

subquo_fixture '[
  {"provider":"codex","id":"openai-codex","windows":[{"id":"weekly","scope":"all","percentLeft":0,"resetsAt":null}]},
  {"provider":"codex","id":"codex","windows":[
    {"id":"weekly","scope":"all","percentLeft":73,"resetsAt":null},
    {"id":"model-weekly","scope":"gpt-5","percentLeft":0,"resetsAt":null}]},
  {"provider":"codex","id":"openai-codex-work","observation":{"status":"unavailable","code":"auth_required"}}
]' > "$LAB/snapshot.json"

out=$("$TOOL" --provider codex --snapshot "$LAB/snapshot.json" \
  --candidate pi:openai-codex/gpt-5 --candidate pi:codex-native/gpt-5 --candidate pi-signed:codex-native/gpt-5-mini)
assert_equals 'pi-signed codex-native/gpt-5-mini' "$out" "an exhausted account or exact model is skipped, not its neighbors"

out=$("$TOOL" --provider codex pi:codex-native/gpt-5-mini < "$LAB/snapshot.json")
assert_equals 'pi codex-native/gpt-5-mini' "$out" "standard input uses the native Codex account"

for candidate in pi:openai-codex-work/gpt-5 pi:openai-codex-missing/gpt-5; do
  rc=0
  out=$("$TOOL" --provider codex --snapshot "$LAB/snapshot.json" "$candidate" 2>"$LAB/error") || rc=$?
  expect_code 1 "$rc" "missing or unavailable account evidence fails closed"
  assert_equals none "$out" "no other Codex account is substituted"
  case "$candidate" in
    *-work/*) assert_contains "$(cat "$LAB/error")" 'auth_required' "the reason from the account is kept" ;;
    *) assert_contains "$(cat "$LAB/error")" 'no matching subquo account' "the account did not match" ;;
  esac
done

jq '.accounts[1].observation.windows +=
  [{id:"five-hour",percentLeft:null,resetsAt:null,status:"not_returned"}]' \
  "$LAB/snapshot.json" > "$LAB/not-returned.json"
out=$("$TOOL" --provider codex --snapshot "$LAB/not-returned.json" pi:codex-native/gpt-5-mini)
assert_equals 'pi codex-native/gpt-5-mini' "$out" "an omitted five-hour window does not hide weekly quota"

jq '(.accounts[1].observation.windows[] | select(.scope == "all").percentLeft) = 0' \
  "$LAB/snapshot.json" > "$LAB/exhausted.json"
rc=0
out=$("$TOOL" --provider codex --snapshot "$LAB/exhausted.json" pi:codex-native/gpt-5-mini) || rc=$?
expect_code 1 "$rc" "an account-wide zero also blocks a model without its own window"
assert_equals none "$out" "an exhausted candidate is never chosen"

jq '.accounts += [.accounts[1]]' "$LAB/snapshot.json" > "$LAB/invalid.json"
rc=0
out=$("$TOOL" --provider codex --snapshot "$LAB/invalid.json" pi:codex-native/gpt-5-mini 2>&1) || rc=$?
expect_code 2 "$rc" "duplicate account ids fail at the snapshot boundary"
assert_contains "$out" 'invalid subquo.v1 snapshot' "an invalid snapshot is not treated as exhaustion"
pass "the quota chooser uses only exact, current subquo account evidence"
