#!/usr/bin/env bash
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-worker-post-compaction)
test_post_compaction_injects_one_message() {
  local id=postcompact-1
  local case_dir=$TMP_ROOT/case1
  local home=$case_dir/home
  local proj=$case_dir/project
  local wt=$case_dir/wt
  local fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" pi
  fm_git_worktree "$proj" "$wt" wt-postcompact
  fm_test_spawn_brief "$home" "$id"
  local out=pending
  out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --harness pi --mode no-mistakes --yolo off)
  local code=$?
  expect_code 0 "$code" "pi spawn should succeed: $out"
  local state="$home/state"
  local ext="$state/$id.pi-ext.ts"
  assert_present "$ext" "pi spawn did not write the per-task extension"
  assert_grep session_compact "$ext" "generated worker extension is missing the post-compaction hook"
  echo "postcompaction-status-marker-7" >> "$state/$id.status"
  mkdir -p "$state/$id.inbox/handled"
  echo "steer-body" > "$state/$id.inbox/001.msg"
  echo "old" > "$state/$id.inbox/handled/000.msg"
  echo "postcompaction-work" > "$wt/postcompaction.txt"
  EXT_PATH="$ext" node --input-type=module <<'NODEJS'
import { pathToFileURL } from "node:url";
const handlers = {};
const sent = [];
const pi = {
  on: (name, fn) => { handlers[name] = fn; },
  events: { on: () => {} },
  sendUserMessage: async (content) => { sent.push(content); },
  sendMessage: async (content) => { sent.push(typeof content === "string" ? content : content.content); }
};
const mod = await import(pathToFileURL(process.env.EXT_PATH));
await mod.default(pi);
if (!handlers["session_compact"]) throw new Error("missing session_compact handler");
await handlers["session_compact"]({}, {});
if (sent.length !== 1) throw new Error("expected one message, got " + sent.length);
const content = sent[0];
if (!content.includes("status tail:")) throw new Error("missing status tail label");
if (!content.includes("postcompaction-status-marker-7")) throw new Error("missing status tail body");
if (!content.includes("inbox:")) throw new Error("missing inbox label");
if (!content.includes("001.msg")) throw new Error("missing pending inbox listing");
if (!content.includes("handled-through: 1")) throw new Error("missing handled-through count");
if (!content.includes("git status:")) throw new Error("missing git status label");
if (!content.includes("postcompaction.txt")) throw new Error("missing git status body");
await handlers["session_shutdown"]({}, {});
await handlers["session_compact"]({}, {});
if (sent.length !== 1) throw new Error("post-shutdown compaction must stay silent");
NODEJS
  local nodecode=$?
  expect_code 0 "$nodecode" "compaction event must yield one message with the three parts"
  pass "compaction yields one injected message carrying status tail, inbox listing with handled-through count, and git status"
}
test_post_compaction_injects_one_message
echo "all fm-worker-post-compaction tests passed"
