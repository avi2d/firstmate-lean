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

printf 'listed\n' > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted)
mkdir -p "$tmp/projects/listed/.github/release" "$tmp/projects/unlisted/.github/release"
cat > "$tmp/projects/listed/package.json" <<'JSON'
{
  "scripts": {
    "package:dev": "electron-builder",
    "package:pair": "bash .github/release/package-pair.sh",
    "build": "echo This is the host package script",
    "dev": "electron-vite dev --watch",
    "verify": "node scripts/opaque-checks.mjs",
    "checks": "npm run loop && npm run unit",
    "loop": "npm run checks",
    "unit": "node --test",
    "cycle": "npm run cycle",
    "lint": "oxlint"
  }
}
JSON
printf '%s\n' 'verify: package-dev' 'package-dev:' $'\t@npm run package:dev' \
  'lint:' $'\t@npm run lint' 'repeat:' $'\t@make repeat' 'run-dev:' $'\t@npm run dev' \
  > "$tmp/projects/listed/Makefile"
printf '#!/bin/bash\nelectron-builder\n' > "$tmp/projects/listed/.github/release/package-demo.sh"
printf '#!/bin/bash\noxlint\n' > "$tmp/projects/listed/.github/release/lint.sh"
printf '%s\n' '#!/bin/sh' \
  'docker run --rm --platform linux/amd64 fixture bash -lc "npm run build"' \
  > "$tmp/projects/listed/.github/release/package-pair.sh"
printf '%s\n' '#!/bin/sh' 'docker build -t fixture .' > "$tmp/projects/listed/.github/release/container-build"
cp "$tmp/projects/listed/package.json" "$tmp/projects/listed/Makefile" "$tmp/projects/unlisted/"
cp "$tmp/projects/listed/.github/release/"* "$tmp/projects/unlisted/.github/release/"

for command in 'npm run package:dev' 'npm run checks' 'pnpm run checks' 'pnpm checks' \
  'yarn run package:dev' 'yarn package:dev' 'bun run package:dev' 'make package-dev' 'make verify' \
  'bash .github/release/package-demo.sh' 'bash .github/release/package-*.sh' \
  'npm run package:pair' 'bash .github/release/package-pair.sh' 'sh .github/release/container-build' \
  'docker build -t fixture .' 'docker buildx build .' 'docker run --rm --entrypoint bash fixture -lc "npx electron-builder"' \
  'electron-vite build' 'vite build'; do
  result=$(hook "$tmp/projects/listed" "$command" "$scope")
  assert_contains "$result" '"permissionDecision":"deny"' "script or recipe body hid a restricted command: $command"
  [ -z "$(hook "$tmp/projects/unlisted" "$command" "$scope")" ] || fail "unlisted project refused $command"
done
result=$(hook "$tmp/projects/listed/subdir" 'npm run checks' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "running in a project subdirectory hid a package script"
result=$(hook "$tmp/projects/listed/subdir" 'make test' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a missing Makefile skipped the test target fallback"
pass "listed projects cannot hide a build or test in package scripts, Make recipes, or release scripts"

for command in 'npm run lint' 'pnpm lint' 'yarn lint' 'make lint' 'bash .github/release/lint.sh' \
  'npm run cycle' 'make repeat' 'make --version' 'docker run --rm fixture echo build' \
  'make run-dev' 'electron-vite dev --watch' 'vite dev' 'npm run verify'; do
  [ -z "$(hook "$tmp/projects/listed" "$command" "$scope")" ] || fail "benign body, cycle, or query refused: $command"
done
pass "lint, development mode, harmless container commands, cycles, and queries do not become test commands"

printf '%s\n' 'deny=scripts/opaque-checks.mjs' 'deny=node  another.mjs' >> "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted)
for command in 'npm run verify' 'node scripts/opaque-checks.mjs' 'node  another.mjs'; do
  result=$(hook "$tmp/projects/listed" "$command" "$scope")
  assert_contains "$result" '"permissionDecision":"deny"' "home deny text missed a command or its script body: $command"
  [ -z "$(hook "$tmp/projects/unlisted" "$command" "$scope")" ] || fail "home deny text restricted an unlisted project"
done
result=$(hook "$tmp/projects/unlisted" 'cd ../listed && node  another.mjs' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "changing into a listed project hid a literal deny match"
[ -z "$(hook "$tmp/projects/unlisted" 'node  another.mjs && cd ../listed && echo done' "$scope")" ] \
  || fail "a deny match before entering a listed project was treated as inside it"
[ -z "$(hook "$tmp/projects/listed" 'node another.mjs' "$scope")" ] \
  || fail "literal deny text treated a different whitespace sequence as a match"
printf 'deny=\n' >> "$tmp/remote-only-tests"
if node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed >/dev/null 2>&1; then
  fail "empty deny text could match every command"
fi
pass "nonempty literal deny patterns cover opaque runners only inside the listed scope"
