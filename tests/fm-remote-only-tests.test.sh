#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-remote-only-tests)
mkdir -p "$tmp/projects/listed/subdir" "$tmp/projects/unlisted"
printf 'listed\n' > "$tmp/remote-only-tests"
policy="$ROOT/bin/fm-remote-only-tests.mjs"
tests_guard_off=0
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted "$tests_guard_off")
listed_worker=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off")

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
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off")
result=$(hook "$tmp/projects/listed" 'bun test' "$scope")
reason=$(jq -er '.hookSpecificOutput | select(.permissionDecision == "deny").permissionDecisionReason' <<< "$result")
[ "$reason" = "Firstmate: Local tests, project typechecks, and builds are disabled for listed. Use the team's CI lane. Ask firstmate for a one-time grant to run this command." ] \
  || fail "configured guidance did not replace the default or preserve the denial"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted "$tests_guard_off")
[ -z "$(hook "$tmp/projects/unlisted" 'bun test' "$scope")" ] \
  || fail "configured guidance treated an unlisted project as listed"
pass "home guidance replaces only the default text and does not change the project scope"

printf '%s\n' listed 'message=One' 'message=Two' > "$tmp/remote-only-tests"
if node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed >/dev/null 2>&1; then
  fail "duplicate guidance silently picked one of two messages"
fi
pass "duplicate guidance is refused rather than silently overridden"

printf 'listed\n' > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted "$tests_guard_off")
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
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" unlisted "$tests_guard_off")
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

default=$(node "$policy" scope '' "$tmp/projects" '')
allowed=$(node "$policy" scope '' "$tmp/projects" '' "$tests_guard_off")
repo="$tmp/repo"
mkdir -p "$repo/.git" "$repo/tests/unit" "$repo/bin" "$tmp/scratch"
printf '#!/bin/sh\necho ok\n' > "$repo/tests/x.test.sh"
printf '#!/bin/sh\nsh tests/unit/a.sh\n' > "$repo/tests/run.sh"
printf '#!/bin/sh\necho ok\n' > "$repo/bin/fm-test-run.sh"
printf '%s\n' '#!/bin/sh' 'shellcheck tests/x.test.sh bin/fm-test-run.sh' 'bash -n tests/x.test.sh' > "$repo/bin/fm-lint.sh"
printf '#!/bin/sh\nbash tests/run.sh\n' > "$repo/bin/ci.sh"
printf '#!/bin/sh\necho ok\n' > "$tmp/scratch/test.sh"
cat > "$repo/package.json" <<'JSON'
{"scripts": {"test": "node x.js", "ci": "bash tests/x.test.sh", "typecheck": "tsc --noEmit", "build": "vite build", "lint": "oxlint"}}
JSON
printf '%s\n' 'test:' $'\tsh tests/run.sh' 'lint:' $'\tbin/fm-lint.sh' > "$repo/Makefile"
for command in 'bash tests/x.test.sh' 'tests/x.test.sh' './tests/x.test.sh' 'sh tests/run.sh' \
  'timeout 600 bash tests/x.test.sh' "bash -c 'tests/x.test.sh'" 'cd tests && bash x.test.sh' 'bash tests/*.test.sh' \
  'bin/fm-test-run.sh' 'bin/fm-test-run.sh tests/x.test.sh' 'bash bin/fm-test-run.sh --changed' 'bin/ci.sh' \
  'npm test' 'npm run ci' 'bun run test' 'make test' 'bun test' 'go test ./...' 'cargo test' \
  'python3 -m pytest' 'node --test' 'node tests/unit/a.mjs' 'npx vitest run' 'docker compose run --rm test'; do
  result=$(hook "$repo" "$command" "$default")
  assert_contains "$result" '"permissionDecision":"deny"' "the default guard allowed the repository's own test: $command"
  assert_contains "$result" "The repository's own tests run only in CI, never on this machine. Push your branch and read the pull request's checks." \
    "the default refusal did not send the worker to CI for $command"
  [ -z "$(hook "$repo" "$command" "$allowed")" ] || fail "a home that allows local tests refused $command"
done
pass "the default guard refuses test folder scripts, test tools, and package, Make, and runner tests in any repository"

for command in 'bin/fm-lint.sh' 'make lint' 'npm run lint' 'npm run typecheck' 'npm run build' 'tsc --noEmit' \
  'bash -n tests/x.test.sh' 'shellcheck tests/x.test.sh' 'cat tests/x.test.sh' 'git status' \
  "rg 'bun test' tests" "node -e 'console.log(1)'"; do
  [ -z "$(hook "$repo" "$command" "$default")" ] || fail "the default guard refused a command that runs no test: $command"
done
for command in 'bash test.sh' './test.sh' 'sh test.sh'; do
  [ -z "$(hook "$tmp/scratch" "$command" "$default")" ] || fail "the default guard refused a throwaway check outside every repository: $command"
done
pass "lint, typecheck, build, syntax checks, and throwaway checks outside a repository stay allowed"

for command in 'bin/fm-test-run.sh tests/fm-brief.test.sh' 'bash tests/fm-brief.test.sh' 'tests/fm-brief.test.sh'; do
  assert_contains "$(hook "$ROOT" "$command" "$default")" '"permissionDecision":"deny"' "this repository's test ran by default: $command"
done
for command in 'bin/fm-lint.sh' 'bun run typecheck' 'bash -n tests/fm-brief.test.sh'; do
  [ -z "$(hook "$ROOT" "$command" "$default")" ] || fail "this repository's lint or typecheck was refused: $command"
done
pass "this repository's tests are refused while its lint and typecheck still run"

printf 'message=Use the team CI lane.\n' > "$tmp/message-only"
result=$(hook "$repo" 'npm test' "$(node "$policy" scope "$tmp/message-only" "$tmp/projects" '')")
assert_contains "$result" "never on this machine. Use the team CI lane." "home guidance did not replace the default CI direction"
launch=$(node "$policy" claude-launch 'claude --print' "$default")
assert_contains "$launch" "'--settings'" "a raw Claude launch did not receive the default test guard"
[ "$(node "$policy" claude-launch 'claude --print' "$allowed")" = 'claude --print' ] \
  || fail "a home that allows local tests still changed a raw Claude launch"
pass "home guidance and raw Claude launches follow the default guard"

printf 'listed allow=build,typecheck\n' > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off")
for command in 'npm run build:runtime' 'npx tsc -p tsconfig.build.json' 'vite build' 'docker build -t fixture .'; do
  [ -z "$(hook "$tmp/projects/listed" "$command" "$scope")" ] || fail "a build and typecheck allow refused an allowed lane: $command"
done
for command in 'bun test' 'npm test' 'vitest run'; do
  result=$(hook "$tmp/projects/listed" "$command" "$scope")
  assert_contains "$result" '"permissionDecision":"deny"' "a build and typecheck allow opened a test: $command"
done
pass "a build and typecheck allow does not open tests"

printf 'listed allow=build\n' > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off")
[ -z "$(hook "$tmp/projects/listed" 'npm run build' "$scope")" ] || fail "a build-only allow refused a build"
result=$(hook "$tmp/projects/listed" 'npx tsc --noEmit' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a build-only allow opened typecheck"
pass "a build-only allow does not open typecheck"

cat > "$tmp/projects/listed/package.json" <<'JSON'
{"scripts": {"test": "npm run build:test && npm run test:contract && npm run test:integration", "build:test": "tsc -p tsconfig.build.json", "test:contract": "vitest run", "test:integration": "vitest run"}}
JSON
printf 'listed allow=build,typecheck\n' > "$tmp/remote-only-tests"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off")
result=$(hook "$tmp/projects/listed" 'bun run test' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a build allow opened a test script that starts with a build step"
[ -z "$(hook "$tmp/projects/listed" 'npm run build:test' "$scope")" ] || fail "a build allow refused the pure build step inside a mixed test script"
pass "a build allow does not open a test script that mixes a build step with test steps"

printf 'listed allow=test\n' > "$tmp/remote-only-tests"
if node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed >/dev/null 2>&1; then
  fail "an allow token naming tests was accepted"
fi
pass "an allow token naming tests is refused"

printf 'listed\n' > "$tmp/remote-only-tests"
grant_home="$tmp/grant-home"
mkdir -p "$grant_home/state"
touch "$grant_home/state/8.status" "$grant_home/state/7.status" "$grant_home/state/9.status"
FM_HOME="$grant_home" "$ROOT/bin/fm-grant.sh" 8 'npm run build:runtime' >/dev/null
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off" 8 "$grant_home/state")
[ -z "$(hook "$tmp/projects/listed" 'npm run build:runtime' "$scope")" ] || fail "a fresh grant refused the approved build"
result=$(hook "$tmp/projects/listed" 'npm run build:runtime' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a one-time grant survived its use"
assert_contains "$result" "Ask firstmate for a one-time grant" "a heavy refusal did not name the grant remedy"
pass "a one-time grant allows the approved build once and the refusal names the remedy"

FM_HOME="$grant_home" "$ROOT/bin/fm-grant.sh" 7 'bun test' >/dev/null
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed 1 7 "$grant_home/state")
result=$(hook "$tmp/projects/listed" 'bun test' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a grant without tests opened a test"
pass "a grant without tests never covers tests"

FM_HOME="$grant_home" "$ROOT/bin/fm-grant.sh" 7 'bun test' --tests >/dev/null
[ -z "$(hook "$tmp/projects/listed" 'bun test' "$scope")" ] || fail "a tests grant refused the named test"
result=$(hook "$tmp/projects/listed" 'bun test' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "a one-time tests grant survived its use"
pass "a tests grant covers the named test exactly once"

printf '{"grants":[{"pattern":"npm run build:runtime","uses":1,"expires":1000,"tests":false}]}' > "$grant_home/state/9.grants.json"
scope=$(node "$policy" scope "$tmp/remote-only-tests" "$tmp/projects" listed "$tests_guard_off" 9 "$grant_home/state")
result=$(hook "$tmp/projects/listed" 'npm run build:runtime' "$scope")
assert_contains "$result" '"permissionDecision":"deny"' "an expired grant allowed the command"
pass "an expired grant stays refused"

if FM_HOME="$grant_home" FM_TASK_ID=8 "$ROOT/bin/fm-grant.sh" 8 'npm run build:runtime' >/dev/null 2>&1; then
  fail "a worker recorded a grant for its own task"
fi
pass "a worker cannot record a grant for its own task"

