#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-remote-only-tests)
mkdir -p "$tmp/projects/listed/subdir" "$tmp/projects/unlisted"
printf 'listed\n' > "$tmp/remote-only-tests"
policy="$ROOT/bin/fm-remote-only-tests.mjs"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted)
listed_worker=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed)

hook() {
  jq -cn --arg cwd "$1" --arg command "$2" \
    '{tool_name:"Bash", $cwd, tool_input:{$command}}' | node "$policy" claude-hook "$3"
}

for command in \
  'bun test' 'tsc --noEmit' 'npx tsc -b' 'npm exec -- tsc --noEmit' \
  'env FOO=1 bun test' "bash -c 'bun test'" '(cd subdir && bun test)' \
  'if true; then bun test; fi' "echo \"\$(bun test)\"" \
  'pnpm run build' 'yarn test:unit' 'npm run typecheck' 'vitest' 'jest' \
  'docker compose -f compose.yml run --rm test' 'docker compose run app bun test' \
  'npx expo export' './gradlew app:assembleRelease' 'electron-builder'; do
  result=$(hook "$tmp/projects/listed" "$command" "$scope")
  assert_contains "$result" '"permissionDecision":"deny"' "a listed project allowed $command"
  assert_contains "$result" 'Use the remote runner or wait for the PR check.' "refusal omitted the default guidance for $command"
  [ -z "$(hook "$tmp/projects/unlisted" "$command" "$scope")" ] || fail "unlisted project refused $command"
done
pass "listed project refuses test and build commands without blocking the same commands in an unlisted project"

result=$(hook "$tmp/projects/unlisted" 'cd ../listed && bun test' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "compound command launched tests after entering a listed project"
result=$(hook "$tmp/projects/unlisted" "bash -c 'cd ../listed && tsc --noEmit'" "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "nested Bash entered a listed project and ran whole-project tsc"
result=$(hook "$tmp" '(cd projects && cd listed && bun test)' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "subshell missed a sequence that entered a listed project"
result=$(hook "$tmp" 'cd ../anything && bun test' "$listed_worker")
assert_contains "$result" '"permissionDecision":"deny"' "a listed worker dropped its policy outside the primary checkout"
pass "compound shell commands do not lose the policy when they change directory or open another shell"

for command in "rg 'bun test'" "echo 'tsc --noEmit'" 'command -v jest' 'npm run lint' \
  'tsc --noEmit example.ts' 'docker compose run app echo test' 'expo start'; do
  [ -z "$(hook "$tmp/projects/listed" "$command" "$scope")" ] || fail "listed project refused $command"
done
pass "quoted search text, command probes, and a standalone TypeScript file do not look like test or build execution"

if node "$policy" claude-launch 'claude --print --bare' "$listed_worker" >/dev/null 2>&1; then
  fail "a listed worker accepted a Claude launch that turns hooks off"
fi
pass "a listed Claude worker cannot launch in bare mode"

printf '%s\n' listed "message=Use the team's CI lane." > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed)
result=$(hook "$tmp/projects/listed" 'bun test' "$scope")
reason=$(jq -er '.hookSpecificOutput | select(.permissionDecision == "deny").permissionDecisionReason' <<< "$result")
[ "$reason" = "Firstmate: Local tests, project typechecks, and builds are disabled for listed. Use the team's CI lane." ] \
  || fail "configured guidance did not replace the default or preserve the denial"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted)
[ -z "$(hook "$tmp/projects/unlisted" 'bun test' "$scope")" ] \
  || fail "configured guidance treated an unlisted project as listed"
pass "home guidance replaces only the default text and does not change the project scope"

printf '%s\n' listed 'message=One' 'message=Two' > "$tmp/remote-only-tests"
if node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed >/dev/null 2>&1; then
  fail "duplicate guidance silently picked one of two messages"
fi
pass "duplicate guidance is refused rather than silently overridden"
