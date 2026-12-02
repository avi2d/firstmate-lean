#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures/subquo/snapshot.sh
. "$ROOT/tests/fixtures/subquo/snapshot.sh"

LAB=$(fm_test_tmproot fm-procevent-quota)
FAKEBIN=$(fm_fakebin "$LAB")
TOOL="$ROOT/bin/fm-procevent-quota.sh"
export COUNT="$LAB/count" SNAPSHOT="$LAB/snapshot.json" HEALTHY="$LAB/healthy.json"
subquo_fixture '[
  {"provider":"codex","id":"codex","windows":[{"id":"weekly","scope":"all","percentLeft":40,"resetsAt":null}]},
  {"provider":"codex","id":"openai-codex-work","windows":[
    {"id":"weekly","scope":"all","percentLeft":80,"resetsAt":null},
    {"id":"model-weekly","scope":"gpt-5","percentLeft":0,"resetsAt":null}]},
  {"provider":"claude","id":"default","windows":[{"id":"weekly","scope":"all","percentLeft":5,"resetsAt":null}]}
]' > "$SNAPSHOT"
jq '(.accounts[].observation.windows[].percentLeft) = 10' "$SNAPSHOT" > "$HEALTHY"
cat > "$FAKEBIN/subquo" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'read --json' ] || exit 2
n=0
[ ! -f "$COUNT" ] || read -r n < "$COUNT"
echo "$((n+1))" > "$COUNT"
case "${MODE:-terminal}:$n" in
  moving:0) cat "$HEALTHY" ;;
  recovery:0|timeout:*) exec sleep 60 ;;
  malformed:*) echo '{' ;;
  *) cat "$SNAPSHOT" ;;
esac
SH
chmod +x "$FAKEBIN/subquo"

poll() {
  rm -f "$COUNT"
  PATH="$FAKEBIN:$PATH" "$TOOL" poll --interval 0.01 --threshold 10 --timeout 1 "$@"
}

out=$(MODE=moving poll --provider codex)
assert_contains "$out" 'status: exhausted' "an exhausted scoped window wakes the provider watch"
assert_contains "$out" 'condition_polls: 2' "an exact threshold remains healthy"
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
jq -e '
  (.summary | map(.accountKey)) == ["codex","openai-codex-work"] and
  .summary[0].best.effectivePercentRemaining == 40 and
  .summary[1].best.scope == "model:gpt-5" and
  .summary[1].best.runway.status == "exhausted_now"
' <<< "$detail" >/dev/null || fail "account-level evidence did not identify the triggering scope: $detail"

out=$(poll --provider claude)
assert_contains "$out" 'status: low' "a provider watch ignores another provider's exhausted account"
assert_contains "$out" '"effectivePercentRemaining":5' "detail keeps the triggering percentage"

out=$(poll)
assert_contains "$out" 'quota: quota' "no provider selects aggregate source"
assert_contains "$out" 'status: exhausted' "aggregate watches every account"

out=$(MODE=recovery poll --provider codex)
assert_contains "$out" 'condition_polls: 2' "one timeout does not terminate polling"
assert_contains "$out" 'status: exhausted' "the read after a timeout still wakes"

out=$(MODE=timeout poll --provider codex)
assert_contains "$out" 'condition_polls: 3' "consecutive timeouts are bounded"
assert_contains "$out" 'status: error' "timeout is not exhaustion"
assert_contains "$out" 'subquo read timed out' "the reported error preserves the cause"

out=$(MODE=malformed poll --provider codex)
assert_contains "$out" 'status: error' "an invalid snapshot is not considered healthy"
assert_contains "$out" 'could not be decoded as subquo.v1' "invalid JSON has a distinct cause"

out=$(poll --provider kimi)
assert_contains "$out" 'no matching subquo account' "absent account is reported, not measured"
out=$(FM_HOME="$LAB/retire-home" FM_STATE_OVERRIDE="$LAB/retire-state" "$TOOL" retire --provider codex)
assert_equals 'retired: quota-codex' "$out" "provider retire keeps its canonical source id"
for provider in -- codex-; do
  rc=0
  out=$("$TOOL" arm --provider "$provider" 2>&1) || rc=$?
  expect_code 1 "$rc" "invalid provider cannot register a watch"
  assert_contains "$out" "invalid provider: $provider" "the bad provider is named"
done
pass "quota polling wakes on measured subquo shortages and reports failures"
