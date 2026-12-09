#!/usr/bin/env bash
# A spawn names its project as a bare name or as projects/<name>; both reach the same clone.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-project-arg)
fm_git_identity fmtest fmtest@example.invalid

make_project_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home proj wt fakebin outside
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$home/projects/alpha"
  wt="$case_dir/wt"
  outside="$case_dir/outside"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake" timeout)
  fm_test_spawn_home "$home" pi
  mkdir -p "$outside"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_fake_exit0 "$fakebin" pi
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' "$home|$wt|$fakebin|$outside"
}

test_project_argument_form_reaches_the_same_clone() {  # <argument-form> <slug>
  local form=$1 slug=$2 rec id out status home wt fakebin outside
  id="projarg-$slug-q1"
  rec=$(make_project_case "form-$slug" "$id")
  IFS='|' read -r home wt fakebin outside <<EOF
$rec
EOF
  out=$(cd "$outside" && fm_test_run_spawn "$home" "$wt" "$fakebin" \
    "$id" "$form" --scout)
  status=$?
  expect_code 0 "$status" "a spawn naming the project as '$form' should launch"$'\n'"$out"
  assert_contains "$out" "spawned $id" "the spawn naming '$form' did not report success"
  assert_not_contains "$out" "No such file or directory" \
    "the spawn naming '$form' resolved the project against the caller's directory"
  pass "a project named '$form' resolves against the home's projects directory"
}

test_project_argument_form_reaches_the_same_clone alpha bare
test_project_argument_form_reaches_the_same_clone projects/alpha prefixed

echo "all fm-spawn-project-arg tests passed"
