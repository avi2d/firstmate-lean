#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures/subquo/snapshot.sh
. "$ROOT/tests/fixtures/subquo/snapshot.sh"

fm_live_gate opt-in FM_QUOTA_ARRAY_DISPATCH_LIVE_E2E pi jq node

LAB=$(fm_test_tmproot fm-quota-array-dispatch-live)
FAKEBIN=$(fm_fakebin "$LAB")
export SUBQUO_CALLS="$LAB/subquo.calls" SUBQUO_FIXTURE="$LAB/subquo.json"
subquo_fixture '[
  {"provider":"codex","id":"codex","windows":[{"id":"weekly","scope":"all","percentLeft":60,"resetsAt":null}]},
  {"provider":"claude","id":"claude-bridge","windows":[{"id":"weekly","scope":"all","percentLeft":0,"resetsAt":null}]}
]' > "$SUBQUO_FIXTURE"
cat > "$FAKEBIN/subquo" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SUBQUO_CALLS"
[ "$*" = 'read --json' ] || exit 2
cat "$SUBQUO_FIXTURE"
SH
chmod +x "$FAKEBIN/subquo"

out=$(
  cd "$ROOT" &&
    PATH="$FAKEBIN:$PATH" pi --print --approve --no-session --no-context-files --no-extensions \
      --no-skills --skill .agents/skills/quota-array-dispatch --tools bash \
      --model openai-codex/gpt-5.6-sol --thinking high \
      'Load quota-array-dispatch and resolve a rule with array_order: preference. The two catalog-verified and signed-in profiles, in order, are pi:claude-bridge/opus (provider claude) and pi:codex-native/gpt-5 (provider codex). Both meet the required reasoning class. Read the local quota once using the skill. Report each candidate with its headroom or missing evidence. Print an exact final line SELECTED=<claude|codex|escalate>. Do not edit files.'
)
assert_equals 'read --json' "$(cat "$SUBQUO_CALLS")" "the skill makes one subquo read"
printf '%s\n' "$out" | grep -Fxq SELECTED=codex || fail "an exhausted first profile won: $out"
assert_contains "$out" '60%' "the selected profile cites actual quota"
assert_contains "$out" '0%' "the exhausted profile is accounted for"
pass "quota-array-dispatch walks past measured exhaustion without a second read"
