#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job carry the real cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_reports_overwrite_refusal() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted the overwrite policy"
  pass "fm-brief.sh: --help reports that it refuses to overwrite a brief"
}

test_unknown_option_cannot_become_repo_name() {
  local home="$TMP_ROOT/unknown-option" err
  mkdir -p "$home/data"
  if err=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" unknown-option --unknown-option --mode direct-PR 2>&1); then
    fail "fm-brief.sh accepted an unknown flag as the repository name"
  fi
  assert_contains "$err" "unknown option '--unknown-option'" "fm-brief.sh did not name the invalid option"
  [ ! -e "$home/data/unknown-option" ] || fail "fm-brief.sh wrote a brief for an invalid command"
  pass "fm-brief.sh: an unknown option cannot become the repository name"
}

test_missing_positionals_are_usage_errors() {
  local home out status
  home="$TMP_ROOT/missing-positional-home"
  mkdir -p "$home/data"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-missing-repo --mode direct-PR --project projects/firstmate 2>&1)
  status=$?
  expect_code 2 "$status" "a ship brief with no <repo-name> must exit 2"
  assert_contains "$out" "missing <repo-name>" "the refusal did not name the missing project path"
  assert_absent "$home/data/brief-missing-repo/brief.md" "a refused scaffold still wrote a brief"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --mode direct-PR 2>&1)
  status=$?
  expect_code 2 "$status" "a brief with no <task-id> must exit 2"
  assert_contains "$out" "missing <task-id>" "the refusal did not name the missing task id"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-missing-repo-scout --scout 2>&1)
  status=$?
  expect_code 2 "$status" "a scout brief with no <repo-name> must exit 2"
  assert_contains "$out" "missing <repo-name>" "the scout refusal did not name the missing project path"
  assert_absent "$home/data/brief-missing-repo-scout/brief.md" "a refused scout scaffold still wrote a brief"

  pass "fm-brief.sh: a missing <task-id> or <repo-name> is a usage error naming the missing argument"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_grep "{ORCHESTRATOR_SPEC}" "$brief" "$id: brief missing the {ORCHESTRATOR_SPEC} placeholder"
    assert_grep "## Person's intent" "$brief" "$id: brief missing Captain's intent subsection"
    assert_grep "## Orchestrator spec" "$brief" "$id: brief missing Orchestrator spec subsection"
    assert_grep 'Why, What changed, How it fits, How it was checked, and Open review findings' "$brief" "$id: brief missing PR description headings"
    assert_grep 'Mermaid diagram only when the change alters a flow, structure, or boundary' "$brief" "$id: brief missing diagram condition"
    assert_grep 'Omit How it fits when no diagram is needed and Open review findings when none remain' "$brief" "$id: brief missing omission conditions"
    assert_grep 'plain sentences' "$brief" "$id: brief missing plain-sentence rule"
    assert_grep 'Never copy text from the task or this brief into the PR description, and on a public repository name no machines or people.' "$brief" "$id: brief missing PR text privacy rule"
    if [ "$mode" = no-mistakes ]; then
      assert_grep 'gh pr edit' "$brief" "$id: brief missing pipeline PR rewrite"
      assert_grep 'keep any text the pipeline needs' "$brief" "$id: brief missing pipeline text preservation"
    fi
    assert_grep 'never a bare number such as "PR 108"' "$brief" "$id: brief missing the full-PR-URL rule"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

# --forge forgejo is the Forgejo value of the project's registered forge binding
# (bin/fm-project-mode.sh --forge), passed at intake exactly like --mode. It
# names tea instead of gh-axi in the ship brief's forge-CLI rule and in the
# direct-PR Definition of done's own open-a-PR line, and it marks the delivery
# contract line so bin/fm-spawn.sh can check it against the registry. A brief
# with no --forge renders the unchanged gh-axi wording. The forge is a ship
# input only, and the closed set refuses anything else.
test_forge_selection_renders_correct_cli() {
  local home brief out rc
  home="$TMP_ROOT/forge-home"
  mkdir -p "$home/data"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-default some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "a ship brief with no --forge should still scaffold"
  brief="$home/data/brief-forge-default/brief.md"
  assert_grep "3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations." "$brief" \
    "a brief with no --forge must render the exact pre-existing gh-axi Rule 3 line"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `gh-axi`' "$brief" \
    "a direct-PR brief with no --forge must still tell the worker to open the PR with gh-axi"
  grep -qx "Delivery contract: mode=direct-PR" "$brief" \
    || fail "a brief with no --forge must keep the bare delivery contract line"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-forgejo some-proj --mode direct-PR --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a direct-PR ship brief"
  brief="$home/data/brief-forge-forgejo/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "--forge forgejo must render the tea Rule 3 line"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `tea`' "$brief" \
    "--forge forgejo's direct-PR DOD must tell the worker to open the PR with tea"
  grep -qx "Delivery contract: mode=direct-PR forge=forgejo" "$brief" \
    || fail "--forge forgejo must mark the delivery contract line for the spawn's registry check"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "--forge forgejo's direct-PR DOD must read the draft state back with tea"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'remove that prefix with `tea pulls edit <number>' "$brief" \
    "--forge forgejo's direct-PR DOD must clear a draft with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi to clear a draft"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-nm some-proj --mode no-mistakes --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a no-mistakes ship brief"
  brief="$home/data/brief-forge-nm/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "a no-mistakes --forge forgejo brief must render the tea Rule 3 line"
  grep -qx "Delivery contract: mode=no-mistakes forge=forgejo" "$brief" \
    || fail "a no-mistakes --forge forgejo brief must mark the delivery contract line"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "a no-mistakes --forge forgejo DOD must read the draft state back with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi to clear a draft"

  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-forge-bad/brief.md" ] || fail "$label left a brief behind"
  done <<'ROWS'
a value outside the closed set|--mode direct-PR --forge gitlab|expected none, gerrit, forgejo, or external
the removed github value|--mode direct-PR --forge github|expected none, gerrit, forgejo, or external
forgejo on local-only|--mode local-only --forge forgejo|cannot pair with mode=local-only
a shape on forgejo|--mode direct-PR --forge forgejo --shape squash|--shape applies only with --forge gerrit
forgejo on a scout|--scout --forge forgejo|apply only to worker briefs
ROWS

  pass "fm-brief.sh: --forge forgejo names tea in Rule 3, the direct-PR DOD, and the draft read-back, marks the delivery contract, and the closed set refuses everything else"
}

# --forge external renders the external review rail from bin/fm-dod-lib.sh: a
# first rule that forbids every task push, the review-tool contract, and the
# home's adapter body. It is direct-PR only, carries no base branch, and needs
# config/external-review.md; an adapter that tries to carry its own delivery
# contract line is refused.
test_forge_external_renders_the_review_rail() {
  local home brief out rc
  home="$TMP_ROOT/forge-external-home"
  mkdir -p "$home/data" "$home/config"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-noadapter some-proj --mode direct-PR --forge external 2>&1); rc=$?
  expect_code 1 "$rc" "--forge external without an adapter must be refused"
  assert_contains "$out" "external-review.md" "the missing-adapter refusal did not name the file"
  [ ! -e "$home/data/brief-ext-noadapter/brief.md" ] || fail "a refused external scaffold left a brief behind"

  printf '%s\n' 'Delivery contract: mode=direct-PR' > "$home/config/external-review.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-contract some-proj --mode direct-PR --forge external 2>&1); rc=$?
  expect_code 1 "$rc" "an adapter carrying a delivery contract line must be refused"
  assert_contains "$out" "must not carry a 'Delivery contract: mode=' line" "the adapter contract refusal did not say why"

  # shellcheck disable=SC2016 # Backticks are literal adapter text.
  printf '%s\n' 'Run `review-tool upload --draft`.' > "$home/config/external-review.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext some-proj --mode direct-PR --forge external >/dev/null 2>&1 \
    || fail "--forge external should scaffold a direct-PR ship brief"
  brief="$home/data/brief-ext/brief.md"
  grep -qx "Delivery contract: mode=direct-PR forge=external" "$brief" \
    || fail "--forge external must mark the delivery contract line for the spawn's registry check"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep '1. Never push to `origin`' "$brief" "--forge external must forbid the origin push in rule 1"
  assert_grep "Publish only through the review tool your Definition of done names" "$brief" \
    "--forge external must not send the worker to a forge CLI in rule 3"
  assert_grep "## Review tool instructions (instance configuration)" "$brief" "--forge external must render the adapter section"
  assert_grep "review-tool upload --draft" "$brief" "--forge external must render the adapter body"
  assert_no_grep "personal backup remote" "$brief" "--forge external offered a backup nobody configured"

  printf 'backup\n' > "$home/config/external-review-backup"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-backup some-proj --mode direct-PR --forge external >/dev/null 2>&1 \
    || fail "--forge external with a backup should scaffold"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep '`git push backup HEAD:refs/heads/backup/brief-ext-backup`' "$home/data/brief-ext-backup/brief.md" \
    "--forge external with a backup must name the durable copy"

  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-ext-bad/brief.md" ] || fail "$label left a brief behind"
  done <<'ROWS'
external on no-mistakes|--mode no-mistakes --forge external|allows direct-PR only for now
external on local-only|--mode local-only --forge external|cannot pair with mode=local-only
external with a base branch|--mode direct-PR --forge external --base-branch release|not supported on forge=external
ROWS
  pass "fm-brief.sh: --forge external renders the no-push rule, the review contract, and the adapter, and refuses every impossible shape"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||worker briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of no-mistakes, direct-PR, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|classify this task's surface
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "explicit no-mistakes brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=no-mistakes" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"
  assert_grep "After committing, immediately start \`/no-mistakes\`" "$brief" \
    "explicit no-mistakes brief did not render the automatic validation start"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's merge authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to worker briefs
ROWS
  pass "fm-brief.sh: --yolo and scout --mode are refused, never silently dropped"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "pass \`--intent\` as only this brief's \`## Person's intent\`" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "pass \`--intent\` as only this brief's \`## Person's intent\`" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# A PR-based ship must not report done on a draft, which cannot be merged; a
# lane that deliberately holds a draft declares a wait instead. local-only opens
# no PR, so it must not carry the requirement.
test_pr_based_dod_requires_non_draft() {
  local home mode id brief
  home="$TMP_ROOT/draft-dod-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="brief-draft-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$mode: brief was not scaffolded"
    if [ "$mode" = local-only ]; then
      assert_no_grep "isDraft" "$brief" "$mode: a branch-only delivery must not require a non-draft PR"
      continue
    fi
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`' "$brief" \
      "$mode: done must require reading the PR back from the forge as non-draft"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'mark it ready with `gh-axi pr ready <number>`' "$brief" \
      "$mode: a draft must be marked ready before done"
    assert_grep "If you deliberately keep the PR a draft, append \`paused" "$brief" \
      "$mode: a deliberate draft must declare a wait instead of done"
  done
  pass "fm-brief.sh: PR-based done requires a non-draft PR; a deliberate draft declares a wait"
}

# A worker that writes its own PR title must hold it to the repository's
# commitlint rules first; the pipeline's own pr step does that for its title.
test_hand_written_pr_title_brief_without_commitlint_step_is_refused() {
  local home id brief lint_step
  home="$TMP_ROOT/title-lint-home"
  mkdir -p "$home/data"
  lint_step="check the title against the repository's own commitlint rules when it has them - a commitlint config, or a CI step that lints the pull request title"
  for id in direct-PR no-mistakes-manual no-mistakes local-only; do
    case "$id" in
      no-mistakes-manual) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-title-$id" some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 ;;
      *) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-title-$id" some-proj --mode "$id" >/dev/null 2>&1 ;;
    esac
    brief="$home/data/brief-title-$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    case "$id" in
      direct-PR|no-mistakes-manual)
        assert_grep "Before you open the PR or change its title, $lint_step" "$brief" \
          "$id: a hand-written PR title must be linted with the repository's commitlint rules first"
        ;;
      *)
        assert_no_grep "$lint_step" "$brief" \
          "$id: a brief whose worker writes no PR title must not carry the title-lint step"
        ;;
    esac
  done
  pass "fm-brief.sh: direct-PR and pr=manual briefs lint the hand-written PR title with the repository's commitlint rules"
}

# The merge step refuses a GitHub PR whose title is a plain phrase, so a worker
# that writes its own title must be told the type(scope): subject rule and the
# checker for it, even when the repository has no commitlint.
test_hand_written_pr_title_brief_without_merge_gate_rule_is_refused() {
  local home id brief rule
  home="$TMP_ROOT/title-gate-home"
  mkdir -p "$home/data"
  rule="the orchestrator's merge step refuses a title that is a plain phrase: write it as \`<type>(<scope>): <lowercase subject>\`"
  for id in direct-PR no-mistakes-manual forgejo no-mistakes local-only; do
    case "$id" in
      no-mistakes-manual) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-gate-$id" some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 ;;
      forgejo) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-gate-$id" some-proj --mode direct-PR --forge forgejo >/dev/null 2>&1 ;;
      *) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-gate-$id" some-proj --mode "$id" >/dev/null 2>&1 ;;
    esac
    brief="$home/data/brief-gate-$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    case "$id" in
      direct-PR|no-mistakes-manual)
        assert_grep "$rule" "$brief" \
          "$id: a GitHub worker must be told the title rule the merge step enforces"
        assert_grep "$ROOT/bin/fm-pr-title-check.sh '<title>'" "$brief" \
          "$id: the brief must name the checker that exits 0 on a passing title"
        ;;
      *)
        assert_no_grep "firstmate's merge step refuses a title" "$brief" \
          "$id: a brief whose PR never reaches the GitHub merge step must not carry the GitHub title rule"
        ;;
    esac
  done
  "$ROOT/bin/fm-pr-title-check.sh" 'feat(brief): tell workers the title rule' >/dev/null \
    || fail "the title shape the brief teaches must pass the checker it names"
  if "$ROOT/bin/fm-pr-title-check.sh" 'Add the thing' >/dev/null; then
    fail "the checker the brief names must reject a plain-phrase title"
  fi
  pass "fm-brief.sh: GitHub hand-written PR title briefs carry the merge step's title rule and its checker"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief spelling
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  for spelling in 'Person:' "Person's words:" "Person's ask:" "Person's intent:" 'Person,' 'Captain:'; do
    assert_no_grep "$spelling" "$brief" "rendered intent contract still teaches operator-address labels"
  done
  assert_grep '[captain]' "$brief" "rendered intent contract must explain the neutral legacy provenance marker"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  assert_grep "After committing, immediately start \`/no-mistakes\`" "$brief" \
    "no-mistakes DOD must start validation without a firstmate handoff"
  assert_grep "do not report the committed step as \`done:\`" "$brief" \
    "no-mistakes DOD must reserve done for the green PR"
  assert_no_grep 'Firstmate will then instruct you to run /no-mistakes' "$brief" \
    "no-mistakes DOD still waits for a firstmate validation instruction"
  assert_no_grep 'When you believe it is complete, append `done' "$brief" \
    "no-mistakes DOD still reports committed work as done"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_grep "pass \`--intent\` as only this brief's \`## Person's intent\`" "$brief" \
    "no-mistakes DOD must require --intent to be the Captain's intent subsection"
  assert_grep "plus any later words the person actually said" "$brief" \
    "no-mistakes DOD must allow later captain words in --intent"
  assert_grep "Do not include \`## Orchestrator spec\`" "$brief" \
    "no-mistakes DOD must keep Orchestrator spec out of --intent"
  assert_grep "or your own decisions and tradeoffs" "$brief" \
    "no-mistakes DOD must keep worker tradeoffs out of --intent"
  assert_grep "This replaces the no-mistakes skill's advice to enrich \`--intent\`" "$brief" \
    "no-mistakes DOD must override the external skill's enrich-with-decisions guidance"
  # A bare reference cannot preserve the captain's ask, so the rendered DOD states
  # the self-sufficiency rule and requires referenced material to be resolved into
  # its substance.
  assert_grep "The \`--intent\` string you pass must be self-sufficient" "$brief" \
    "no-mistakes DOD must require a self-sufficient --intent string"
  assert_grep "write the substance of the referenced items into \`--intent\`" "$brief" \
    "no-mistakes DOD must tell the worker to resolve report, decision, and PR references into substance"

  # The --yes ban is a fleet-wide prohibition, not a preference, and it must not
  # claim an enforcement the tool does not provide: this is instruction only.
  assert_grep "NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned everywhere." "$brief" \
    "no-mistakes DOD must state the --yes ban as a prohibition"
  assert_grep "answering your own ask-user finding is a hard rule violation" "$brief" \
    "no-mistakes DOD must say why --yes is banned"
  assert_no_grep "Avoid \`--yes\`" "$brief" \
    "no-mistakes DOD still states the --yes ban as a preference"
  assert_no_grep "no-mistakes refuses" "$brief" \
    "no-mistakes DOD must not claim the tool itself refuses --yes"
  id="brief-wording-gerrit-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "After committing, immediately start" "$brief" "Gerrit no-mistakes DOD must start validation without a firstmate handoff"
  assert_grep "Pass \`--skip test,push,pr,ci\` on every \`no-mistakes axi run\`" "$brief" "Gerrit no-mistakes DOD must preserve its skipped publishing steps"
  assert_grep 'ends at a ready branch' "$brief" "Gerrit no-mistakes DOD must preserve its ready-branch result"
  assert_no_grep 'Firstmate will then instruct you to run /no-mistakes' "$brief" "Gerrit no-mistakes DOD still waits for a firstmate validation instruction"
  assert_no_grep "That first \`done:\` is the handoff" "$brief" "Gerrit no-mistakes DOD still reports committed work as done"
  pass "fm-brief.sh: no-mistakes DOD keeps its apostrophe prose and bans --yes outright"
}

test_captain_examples_are_verbatim_oracle() {
  local home id brief mode
  home="$TMP_ROOT/oracle-home"
  mkdir -p "$home/data"
  id="brief-oracle-nm"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "they are the test oracle" "$brief" \
    "no-mistakes DOD must name the captain's examples the test oracle"
  assert_grep "copy them into \`--intent\` verbatim" "$brief" \
    "no-mistakes DOD must pass the examples into --intent verbatim"
  assert_grep "never rewriting or correcting them" "$brief" \
    "no-mistakes DOD must forbid rewriting the examples"
  assert_grep "report the disagreement rather than resolving it by editing the example" "$brief" \
    "no-mistakes DOD must report an example that disagrees with the code"
  id="brief-oracle-gerrit"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1
  assert_grep "they are the test oracle" "$home/data/$id/brief.md" \
    "Gerrit no-mistakes DOD must keep the examples oracle"
  for mode in direct-PR local-only; do
    id="brief-oracle-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    assert_no_grep "test oracle" "$home/data/$id/brief.md" \
      "$mode brief must not carry the no-mistakes examples oracle"
  done
  pass "fm-brief.sh: the person's examples are the verbatim test oracle in no-mistakes DOD only"
}

# The green-PR report must not depend on a status poll: `axi status` never
# reports `checks-passed` while the ci step monitors the PR for merge, so a
# worker told to wait on it for the next gate or outcome never learned its PR
# went green (2026-09-22, PR #5317). The rendered DOD must make the drive
# call's own return the green signal and reattach after a bounded return.
test_no_mistakes_dod_green_detection() {
  local home id brief
  home="$TMP_ROOT/green-detection-home"
  mkdir -p "$home/data"
  id="brief-green-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Only a drive call's return reports the green PR" "$brief" \
    "no-mistakes DOD must make the drive call's return the green signal"
  assert_grep "never reports \`checks-passed\` while the ci step is still monitoring the PR for merge" "$brief" \
    "no-mistakes DOD must say axi status cannot show a green PR in merge monitoring"
  assert_grep "never wait on a status poll for the next gate or outcome" "$brief" \
    "no-mistakes DOD must forbid waiting on a status poll"
  assert_grep "reattach at once with \`no-mistakes axi run --wait 90s\`" "$brief" \
    "no-mistakes DOD must reattach the drive call after a bounded return"
  assert_grep "once checks are green it returns \`checks-passed\` immediately" "$brief" \
    "no-mistakes DOD must say a reattach reports an already-green PR"
  assert_no_grep "poll \`no-mistakes axi status\` from a separate call" "$brief" \
    "no-mistakes DOD still makes a status poll the wait for the next gate or outcome"
  pass "fm-brief.sh: no-mistakes DOD detects a green PR from the drive call, not a status poll"
}

test_ask_user_escalation_format() {
  local home id brief mode other_id other_brief
  home="$TMP_ROOT/ask-user-home"
  mkdir -p "$home/data"
  id="brief-ask-user-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"

  # A no-mistakes ask-user gate must escalate its ask-user findings as one status
  # event plus one verbatim findings snapshot file, using that same shape even
  # for a single finding, never paraphrased into the status line.
  assert_grep "escalate all ask-user findings as one event plus one snapshot file" "$brief" \
    "ship rule 6 lost the one-event-plus-snapshot-file ask-user contract"
  assert_grep "using that same shape even when the gate holds only a single ask-user finding" "$brief" \
    "ship rule 6 must require the same shape for a single finding"
  assert_grep "write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority)" "$brief" \
    "ship rule 6 must limit the verbatim axi slice to ask-user findings"
  # shellcheck disable=SC2016  # single quotes are deliberate: backticks and the key/findings/file tokens must stay literal
  assert_grep 'needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=data/'"$id"'/nm-<run>-findings.txt' "$brief" \
    "ship rule 6 announces the snapshot by an execution-host absolute path the supervising home cannot read"
  assert_grep "$home/data/$id/nm-<run>-findings.txt" "$brief" \
    "ship rule 6 must point the snapshot file under this task's own data directory"
  assert_grep "The status line only points at the file; it never restates or summarizes a finding's content." "$brief" \
    "ship rule 6 must forbid paraphrasing ask-user findings into the status line"

  # The DOD's own ask-user paragraph must point back at rule 6's format
  # (one-owner rule) rather than restating or bare-citing it.
  assert_grep "escalate to firstmate using rule 6's ask-user format" "$brief" \
    "no-mistakes DOD ask-user paragraph must point at rule 6's format instead of a bare citation"
  assert_no_grep "escalate to firstmate (rule 6) and stop." "$brief" \
    "no-mistakes DOD ask-user paragraph still uses the old bare rule-6 pointer"

  other_id="brief-no-ask-user-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --scout >/dev/null 2>&1
  other_brief="$home/data/$other_id/brief.md"
  assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
    "scout brief received a no-mistakes-only decision case"

  for mode in direct-PR local-only; do
    other_id="brief-no-ask-user-$(printf '%s' "$mode" | tr '[:upper:]' '[:lower:]')"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --mode "$mode" >/dev/null 2>&1
    other_brief="$home/data/$other_id/brief.md"
    assert_no_grep "nm-<run>-findings.txt" "$other_brief" \
      "$mode brief received a no-mistakes-only escalation format"
    assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
      "$mode brief received a no-mistakes-only decision case"
  done

  pass "fm-brief.sh: no-mistakes ask-user findings use one event plus a verbatim snapshot"
}

# The project-memory section bounds crewmate edits of a project's AGENTS.md or
# CLAUDE.md to corrections of factually wrong information - including wrong
# information the task itself introduced - and never invites additions of
# missing knowledge, because those files tax every agent session of the project.
test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "loaded into every agent session" "$brief" \
    "project-memory contract lost the per-session cost rationale"
  assert_grep "only to correct information that is factually wrong" "$brief" \
    "project-memory contract lost the corrections-only bound"
  assert_grep "including information your own change made wrong" "$brief" \
    "project-memory contract lost the self-inflicted correction case"
  assert_grep "never to add knowledge because it is missing" "$brief" \
    "project-memory contract still permits additions of missing knowledge"
  assert_no_grep "if this task produced durable project-intrinsic knowledge" "$brief" \
    "project-memory contract still invites additions for durable knowledge"
  assert_grep "A correction edits only the wrong text: do not run \`$ROOT/bin/fm-ensure-agents-md.sh\`" "$brief" \
    "project-memory contract no longer forbids the ensure helper on a correction"
  pass "fm-brief.sh: ship project-memory wording bounds edits to corrections of wrong information"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required \`--session \"\$HERDR_LAB_SESSION\"\` as a Herdr option, before any \`--\` delimiter" "$brief" \
    "Herdr lab brief missing the per-call session option contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "records every running fleet session before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

# Regression (issue #2575): AGENTS.md section 11 and this script's own help tell
# firstmate to fill `{TASK}` and `{ORCHESTRATOR_SPEC}`. The unguarded Herdr gate used
# to quote `{TASK}` in its own prose, so that documented global replace spliced
# the whole task body into the middle of the gate's sentence - silently
# destroying the one contract that exists precisely because the scaffold cannot
# see the task text. Each placeholder must exist only at its genuine fill site,
# so the documented fill leaves the gate intact and each body appears once.
test_documented_global_replace_leaves_the_herdr_gate_intact() {
  local home id brief kind count content filled body spec
  home="$TMP_ROOT/task-fill-site-home"
  mkdir -p "$home/data"
  body='Restart the herdr session, then profile it'
  spec='Use the isolated lab helper for every lifecycle call'
  for kind in ship scout; do
    id="brief-fill-site-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    count=$(grep -c -F '{TASK}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {TASK} fill site, found $count"
    count=$(grep -c -F '{ORCHESTRATOR_SPEC}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {ORCHESTRATOR_SPEC} fill site, found $count"
    content=$(cat "$brief")
    filled=${content//'{TASK}'/$body}
    filled=${filled//'{ORCHESTRATOR_SPEC}'/$spec}
    count=$(printf '%s\n' "$filled" | grep -c -F "$body")
    [ "$count" = 1 ] \
      || fail "$kind brief: the documented {TASK} replace duplicated the intent body $count times"
    count=$(printf '%s\n' "$filled" | grep -c -F "$spec")
    [ "$count" = 1 ] \
      || fail "$kind brief: the {ORCHESTRATOR_SPEC} replace duplicated the spec body $count times"
    printf '%s\n' "$filled" | grep -qF 'this scaffold cannot inspect the task text' \
      || fail "$kind brief: the Herdr safety gate did not survive the documented fill"
  done
  pass "fm-brief.sh: the documented {TASK} and {ORCHESTRATOR_SPEC} fills cannot corrupt the Herdr safety gate"
}

test_herdr_lab_contract_applies_to_scouts() {
  local home brief
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"
  pass "fm-brief.sh: Herdr lab contract covers scouts"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief append now epoch templates template line signals
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship:no-mistakes ship:direct-PR ship:local-only scout; do
    id="brief-pause-verb-${kind//:/-}"
    case "$kind" in
      ship:*)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode "${kind#ship:}" >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    # Fill the scaffold's generated status-append command the way a worker does
    # and run it. The stamp must be a value the worker supplies, so the command
    # may not carry an unevaluated substitution that a file-write tool would
    # copy through verbatim.
    # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
    append=$(sed -n '/`echo "{state}/s/.*`\(echo .*\)`.*/\1/p' "$brief")
    now=$(date +%s)
    append=${append//\{state\}/done}
    append=${append//\{one short line\}/test event}
    append=${append//<epoch>/$now}
    case "$append" in
      *"\$("*) fail "$kind scaffold left an unevaluated command in its status-append line" ;;
    esac
    mkdir -p "$home/state"
    bash -c "$append" || fail "generated status command failed"
    epoch=$(bash -c '. "$1"; status_line_at_epoch "$(cat "$2")"' _ \
      "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
    [ "$epoch" = "$now" ] || fail "$kind scaffold did not record the worker's event time"
    # Every status signal the brief instructs a worker to append is a template
    # the worker fills in and writes verbatim, with or without a shell, not only
    # rule 4's echo: substitute each one's named placeholders and read the stamp
    # back. Extracting by "append" as well as by the stamp means dropping a stamp
    # from any instruction fails here rather than shrinking the set.
    templates=$(grep -o -e "append \`[^\`]*: [^\`]*\`" \
      -e "\`[^\`]*\[at=<epoch>\][^\`]*\`" "$brief" \
      | sed 's/^append //' | tr -d '`' | sort -u)
    signals=0
    while IFS= read -r template; do
      [ -n "$template" ] || continue
      case "$template" in
        'echo "'*) template=${template#echo \"}; template=${template%%\" >>*} ;;
      esac
      case "$template" in
        *"\$("*) fail "$kind signal embeds an unevaluated command: $template" ;;
      esac
      now=$(date +%s)
      line=${template//\{state\}/done}
      line=${line//<epoch>/$now}
      line=$(printf '%s' "$line" \
        | sed -e 's/{[^}]*}/one short line/g' -e 's/<[^>]*>/slug/g')
      epoch=$(bash -c '. "$1"; status_line_at_epoch "$2"' _ \
        "$ROOT/bin/fm-classify-lib.sh" "$line")
      [ "$epoch" = "$now" ] || fail "$kind signal carries no worker-written stamp: $template"
      signals=$((signals + 1))
    done <<SIGNALS
$templates
SIGNALS
    [ "$signals" -ge 4 ] \
      || fail "$kind brief instructed only $signals stamped status signals"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'a blocker or wait clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
    assert_grep 'even when the answer is what started that work' "$brief" \
      "$kind brief did not warn that an answer-started done/working never closes a decision"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_ship_and_scout_teach_validation_round_pause() {
  local home kind id brief
  home="$TMP_ROOT/validation-round-pause-home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns"

  for kind in ship scout; do
    id="brief-validation-round-pause-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "your own validation round, which you declare once just before its blocking hold" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait before holding it"
    assert_grep "append \`paused:\` once just before its first blocking command, then stay in the command" "$brief" \
      "$kind brief's Waiting section does not declare the validation round once and then hold it"
    assert_no_grep "is not a \`paused:\` wait" "$brief" \
      "$kind brief still tells workers never to declare a wait they hold in a command"
    assert_no_grep "heavy-test slot" "$brief" \
      "$kind brief names a heavy-test slot that nothing defines"
    assert_grep "your own validation round" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait"
    assert_grep 'Before ending your turn with your own background shell or monitor still running' "$brief" \
      "$kind brief did not require declaring a background-work wait"
    assert_grep 'before waiting on your own pipeline run or a long foreground command' "$brief" \
      "$kind brief did not require declaring a pipeline or foreground wait"
    assert_grep 'The orchestrator may still raise one first-sight alert' "$brief" \
      "$kind brief incorrectly promised to suppress the first alert"
    assert_grep 'Do not declare active implementation or reasoning as a wait' "$brief" \
      "$kind brief did not limit the declaration to actual waits"
  done
  pass "fm-brief.sh: ship and scout scaffolds declare a validation-round pause once, then hold it"
}

test_scout_loads_decision_hold_policy() {
  local home scout
  home="$TMP_ROOT/decision-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/person-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the person-call policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

test_scout_completion_write_exception_is_task_scoped() {
  local home id brief command
  home="$TMP_ROOT/scout completion home"
  mkdir -p "$home/data"
  for id in inventory-alpha inventory-beta; do
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" sample --scout >/dev/null \
      || fail "scout completion scaffold failed"
    brief="$home/data/$id/brief.md"
    command="FM_HOME='$home' bash '$ROOT/bin/fm-person-hold.sh' complete '$id' --none"
    assert_grep "and the task's empty-inventory attestation through \`fm-person-hold.sh complete --none\`, exactly as specified under Definition of done." "$brief" \
      "scout outside-write rule did not name its exact completion gate"
    assert_grep "Only when the reviewed inventory is empty, run \`$command\`." "$brief" \
      "scout did not receive the empty-inventory command for its own task and home"
    assert_grep 'This exception permits only that command, not direct metadata edits, another task, or any backlog write.' "$brief" \
      "scout completion exception granted broader write authority"
    assert_grep 'If any person call remains, ask the orchestrator to register the inventory and attest completion before you report done.' "$brief" \
      "scout was instructed to write a non-empty inventory itself"
    assert_grep 'If the command refuses, report the refusal to the orchestrator and stop rather than bypassing the completion gate.' "$brief" \
      "scout was allowed to bypass a refused completion"
  done
  pass "fm-brief.sh: scouts may attest only their own empty inventory through the guarded command"
}

# A scout brief offers the Lavish review loop for every compatible board version,
# including older builds that use the legacy reply path.
test_scout_lavish_line_follows_presentation_floor() {
  local base label version expect case_dir fakebin brief n=0
  local hosting='use the lavish-axi rule'
  local text_only='deliver your findings as a text report without Lavish'
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  while IFS='^' read -r label version expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/scout-lavish-$n"
    mkdir -p "$case_dir/home/data"
    fakebin=$(fm_fakebin "$case_dir")
    [ "$version" = absent ] || fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION "$version"
    PATH="$fakebin:$base" FM_HOME="$case_dir/home" \
      "$ROOT/bin/fm-brief.sh" scout-lavish alpha --scout >/dev/null \
      || fail "$label: scout scaffold failed"
    brief="$case_dir/home/data/scout-lavish/brief.md"
    if [ "$expect" = hosting ]; then
      assert_grep "$hosting" "$brief" "$label: scout brief did not offer the Lavish review loop"
      assert_no_grep "$text_only" "$brief" "$label: scout brief withheld Lavish from a compatible build"
    else
      assert_grep "$text_only" "$brief" "$label: scout brief did not ask for a text report"
      assert_no_grep "$hosting" "$brief" "$label: scout brief offered a below-floor Lavish"
    fi
  done <<'ROWS'
lavish-axi at the board compatibility floor^0.1.77^hosting
lavish-axi below the reply feature floor^0.1.79^hosting
lavish-axi at the reply feature floor^0.1.80^hosting
lavish-axi above the reply feature floor^0.2.0^hosting
lavish-axi below the board compatibility floor^0.1.76^text
absent lavish-axi^absent^text
ROWS
  pass "fm-brief.sh: scout Lavish hosting follows the bootstrap lavish-axi floor"
}

test_scout_board_address_rejects_the_remote_forward_for_local_boards() {
  local base fakebin home brief
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  home="$TMP_ROOT/board-address-local/home"
  mkdir -p "$home/data"
  fakebin=$(fm_fakebin "$TMP_ROOT/board-address-local")
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.81
  PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" board-address-local alpha --scout >/dev/null \
    || fail "local scout scaffold failed"
  brief="$home/data/board-address-local/brief.md"
  assert_grep 'Mac-reachable board address 127.0.0.1:4387' "$brief" \
    "local scout brief did not name the local Lavish board address"
  assert_no_grep '127.0.0.1:14387' "$brief" \
    "local scout brief kept the remote forward as the board address"
  PATH="$fakebin:$base" LAVISH_AXI_PORT=4999 FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" board-address-port alpha --scout >/dev/null \
    || fail "port-override scout scaffold failed"
  assert_grep 'Mac-reachable board address 127.0.0.1:4999' \
    "$home/data/board-address-port/brief.md" \
    "local scout brief ignored the ambient Lavish port"
  mkdir -p "$home/config"
  printf 'lavish.example\n' > "$home/config/lavish-axi-host"
  PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" board-address-host alpha --scout >/dev/null \
    || fail "configured-host scout scaffold failed"
  assert_grep 'Mac-reachable board address lavish.example:4387' \
    "$home/data/board-address-host/brief.md" \
    "local scout brief ignored the configured Lavish server address"
  rm "$home/config/lavish-axi-host"
  home="$TMP_ROOT/board-address-local/home"
  if PATH="$fakebin:$base" LAVISH_AXI_PORT=bogus FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" board-address-bad-port alpha --scout >/dev/null 2>&1; then
    fail "scout scaffold accepted a non-numeric Lavish port"
  fi
  pass "fm-brief.sh: scout board address reaches the serving machine instead of the remote forward"
}

test_execution_home_scout_board_address_is_the_supervisor_address() {
  local base fakebin home brief supervisor_address=127.0.0.1:24387
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  home="$TMP_ROOT/board-address-exec/home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/.fm-exec-home"
  fakebin=$(fm_fakebin "$TMP_ROOT/board-address-exec")
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.81
  PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" exec-unconfigured alpha --scout >/dev/null \
    || fail "unconfigured execution-home scout scaffold failed"
  brief="$home/data/exec-unconfigured/brief.md"
  assert_no_grep 'Mac-reachable board address' "$brief" \
    "execution-home scout brief called the host's own Lavish address Mac-reachable"
  assert_grep "this address is the execution host's own Lavish server" "$brief" \
    "unconfigured execution-home scout brief did not warn that the board address is the host's"
  printf '%s\n' "$supervisor_address" > "$home/config/lavish-axi-supervisor-address"
  PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" exec-configured alpha --scout >/dev/null \
    || fail "configured execution-home scout scaffold failed"
  brief="$home/data/exec-configured/brief.md"
  assert_grep "supervisor-reachable board address $supervisor_address" "$brief" \
    "execution-home scout brief ignored config/lavish-axi-supervisor-address"
  assert_no_grep '127.0.0.1:4387' "$brief" \
    "execution-home scout brief still named the host's own Lavish address"
  printf 'not an address\n' > "$home/config/lavish-axi-supervisor-address"
  if PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" exec-malformed alpha --scout >/dev/null 2>&1; then
    fail "execution-home scout scaffold accepted a malformed supervisor address"
  fi
  assert_absent "$home/data/exec-malformed/brief.md" \
    "a malformed supervisor address still left a brief behind"
  rm "$home/.fm-exec-home"
  PATH="$fakebin:$base" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" exec-ordinary alpha --scout >/dev/null \
    || fail "an ordinary home read config/lavish-axi-supervisor-address"
  assert_grep 'Mac-reachable board address 127.0.0.1:4387' "$home/data/exec-ordinary/brief.md" \
    "an ordinary home took the execution-home supervisor address"
  pass "fm-brief.sh: an execution home's scout board address is its supervisor address, not the host's 4387"
}

# The scout path still scaffolds a well-formed brief.
test_scout_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"
  assert_grep "## Person's intent" "$brief" "scout brief missing Captain's intent subsection"
  assert_grep "## Orchestrator spec" "$brief" "scout brief missing Orchestrator spec subsection"
  assert_grep "{ORCHESTRATOR_SPEC}" "$brief" "scout brief missing the spec placeholder"
  pass "fm-brief: the scout code path still scaffolds a well-formed brief"
}

# Contract: the inbox listing the brief tells a worker to run succeeds silently
# on an empty or absent inbox and lists messages in numeric order, in bash and zsh.
test_inbox_listing_command_is_safe_on_empty_inbox() {
  local home brief cmd inbox shell_name out status
  home="$TMP_ROOT/inbox-listing-home"
  mkdir -p "$home/data" "$home/config"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-inbox-list some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  brief="$home/data/brief-inbox-list/brief.md"
  # shellcheck disable=SC2016
  cmd=$(sed -n 's/.*list them with `\(find [^`]*\)`.*/\1/p' "$brief" | head -1)
  [ -n "$cmd" ] || fail "the brief does not give a find-based inbox listing command"
  inbox="$home/state/brief-inbox-list.inbox"
  for shell_name in bash zsh; do
    command -v "$shell_name" >/dev/null 2>&1 || continue
    rm -rf "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: absent inbox listing was not silent success (exit $status): $out"
    mkdir -p "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: empty inbox listing was not silent success (exit $status): $out"
    : > "$inbox/1000.msg"
    : > "$inbox/999.msg"
    out=$("$shell_name" -c "$cmd" 2>&1 | sed 's#.*/##' | tr '\n' ' ')
    [ "$out" = "999.msg 1000.msg " ] || fail "$shell_name: messages not listed in numeric order: $out"
  done
  pass "fm-brief: inbox listing is silent on empty/absent inbox and numerically ordered"
}

test_workers_wait_without_spending_turns() {
  local home id brief
  home="$TMP_ROOT/wait-home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-ship some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-scout some-proj --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  for id in brief-wait-ship brief-wait-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "end your turn at once" "$brief" "$id: a decision wait must end the turn"
    assert_grep "Never hold a wait on CI in a long command" "$brief" \
      "$id: a CI wait may still be held in a long command"
    assert_no_grep "gh pr checks <pr> --watch" "$brief" "$id: the brief still offers a watched CI wait"
    assert_no_grep "is the sanctioned foreground wait" "$brief" "$id: the brief still offers an until-loop wait"
    assert_grep "append \`paused:\` naming it as \`CI run <id>\` with \`owner=CI\`" "$brief" \
      "$id: a CI wait does not name its run id"
    assert_grep "Keep driving the run with bounded waits" "$brief" \
      "$id: the pipeline is not driven through bounded waits"
    assert_grep "Send any ask-user finding to the orchestrator" "$brief" \
      "$id: an ask-user finding is not escalated"
    assert_grep "Never send the same \`respond\` again" "$brief" \
      "$id: a returned respond may be resent"
    assert_grep "a \`timeout\` of at most 2700 seconds" "$brief" "$id: the Pi ceiling for a validation round is missing"
    assert_grep "its maximum \`timeout\` of 600000 ms" "$brief" "$id: the Claude Code ceiling for a validation round is missing"
    assert_grep "empty \`write_stdin\` polls of up to 300000 ms" "$brief" "$id: the Codex ceiling for a validation round is missing"
    assert_grep "Do not poll or list the inbox while waiting; a waiting instruction rings." "$brief" \
      "$id: polling the inbox while waiting is not forbidden"
    assert_grep "natural checkpoint" "$brief" "$id: the flag dropped the natural-checkpoint inbox check"
  done
  brief="$home/data/brief-wait-ship/brief.md"
  assert_grep "Pass \`--wait 90s\` on every \`no-mistakes axi run\` and \`respond\` call" "$brief" \
    "the no-mistakes DOD does not bound each drive call"
  assert_grep "reattach at once with \`no-mistakes axi run --wait 90s\`" "$brief" \
    "the no-mistakes DOD does not reattach after an unfinished drive call"
  assert_no_grep "issue the same foreground call again" "$brief" \
    "the no-mistakes DOD still holds the pipeline in repeated foreground calls"
  assert_no_grep "background the drive call" "$brief" "the no-mistakes DOD still backgrounds the drive call"
  pass "fm-brief: workers drive pipeline waits and end the turn on decisions and CI"
}

test_wait_no_turns_absent_keeps_the_previous_brief() {
  local home brief
  home="$TMP_ROOT/wait-off"
  mkdir -p "$home/data"
  [ ! -e "$home/config/wait-no-turns" ]
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-off some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  brief="$home/data/brief-wait-off/brief.md"
  assert_no_grep "end your turn at once" "$brief" "an absent flag still added the waiting section"
  assert_grep "natural checkpoint" "$brief" "an absent flag dropped the unprompted inbox check"
  assert_no_grep "Do not poll or list the inbox while waiting" "$brief" "an absent flag still added the no-poll inbox line"
  assert_grep "Never background a drive call" "$brief" "an absent flag permits backgrounded drive calls"
  assert_no_grep "issue the same foreground call again" "$brief" \
    "an absent flag still asked for the foreground reattach"
  pass "fm-brief: without config/wait-no-turns the drive stays bounded"
}

scaffold_local_tests_variants() {  # <home>
  local home=$1
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-nm some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "no-mistakes ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-manual some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 \
    || fail "pr=manual ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-gerrit some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1 \
    || fail "gerrit ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-direct some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "direct-PR ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-local some-proj --mode local-only >/dev/null 2>&1 \
    || fail "local-only ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lt-scout some-proj --scout >/dev/null 2>&1 \
    || fail "scout scaffold exited non-zero"
}

test_no_local_tests_skips_test_step_instead_of_running_suites() {
  local home id brief
  home="$TMP_ROOT/no-local-tests-on"
  mkdir -p "$home/data" "$home/config"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep '# Local tests' "$brief" "$id: the flag left out the local tests section"
    assert_grep "The repository's own tests never run on this machine, in any repository" "$brief" \
      "$id: the local tests section does not forbid the repository's tests"
    assert_grep 'Tests, typechecks, and builds are all disabled; CI only.' "$brief" \
      "$id: the local tests section does not ban tests, typechecks, and builds"
    assert_grep 'Lint commands may still run.' "$brief" \
      "$id: the local tests section does not keep lint allowed"
    assert_no_grep 'Build, lint, and typecheck commands may still run.' "$brief" \
      "$id: the local tests section still allows builds and typechecks"
    assert_no_grep 'skip nothing else' "$brief" "$id: a drive instruction still tells the worker to skip nothing else"
  done
  assert_grep "Pass \`--skip test\` on every \`no-mistakes axi run\` that starts a run" "$home/data/lt-nm/brief.md" \
    "the plain no-mistakes run does not skip the test step"
  assert_grep "Pass \`--skip test,pr,ci\` on every \`no-mistakes axi run\`" "$home/data/lt-manual/brief.md" \
    "the pr=manual run does not skip the test step"
  assert_grep "drive a new run with the same \`--skip test,pr,ci\`" "$home/data/lt-manual/brief.md" \
    "the pr=manual rerun after a failed check drops the test skip"
  assert_no_grep "\`--skip pr,ci\`" "$home/data/lt-manual/brief.md" "the pr=manual brief still names a skip list without test"
  assert_grep "Pass \`--skip test,push,pr,ci\` on every \`no-mistakes axi run\`" "$home/data/lt-gerrit/brief.md" \
    "the gerrit run does not skip the test step"
  assert_no_grep "\`--skip push,pr,ci\`" "$home/data/lt-gerrit/brief.md" "the gerrit brief still names a skip list without test"
  pass "fm-brief: by default a brief forbids the repository's tests, keeps throwaway checks, and skips the pipeline test step"
}

test_brief_does_not_repeat_local_tests_or_ci_proof() {
  local home="$TMP_ROOT/deduplicate-tests" brief
  mkdir -p "$home/config"
  cat > "$home/config/brief-include.md" <<'EOF'
# Local tests
Tests, typechecks, and builds are all disabled; CI only.
In every compaction summary, repeat this ban: tests, typechecks, and builds are all disabled; CI only.
CI on the branch or pull request is proof in the real place. If the project's CI does not start on pull requests, dispatch it on the branch and name the run id, unless its instructions restrict CI to main. For a main-only project, run lint and typecheck locally, report the PR without waiting for CI, and identify the main run that will test it after merge.
Keep the proof visible.

```markdown
# Local tests
Tests, typechecks, and builds are all disabled; CI only.
```
EOF
  scaffold_local_tests_variants "$home"
  for brief in "$home/data/"*/brief.md; do
    [ "$(grep -cFx '# Local tests' "$brief")" -eq 2 ] \
      || fail "$brief did not keep one Local tests heading and its fenced example"
    [ "$(grep -cFx 'Tests, typechecks, and builds are all disabled; CI only.' "$brief")" -eq 2 ] \
      || fail "$brief repeated the local tests rule outside its fenced example"
    [ "$(grep -cF 'CI on the branch or pull request is proof in the real place.' "$brief")" -eq 1 ] \
      || fail "$brief repeated the CI proof paragraph"
    assert_grep 'Keep the proof visible.' "$brief" "deduplication dropped a distinct home rule"
  done
  pass "fm-brief: a stale include cannot repeat the Local tests section or CI proof"
}

test_no_local_tests_rejects_a_brief_that_drops_the_throwaway_check_allowance() {
  local home id brief
  home="$TMP_ROOT/no-local-tests-throwaway"
  mkdir -p "$home/data" "$home/config"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "A throwaway check is allowed: a small script you write in your temporary folder outside the repository and run once to see one behavior, such as running the built CLI once, calling a local server, or trying a snippet." "$brief" \
      "$id: the local tests section drops the throwaway check allowance"
    assert_grep "A throwaway check is never committed, never uses the repository's test setup, finishes in about a minute, and starts no browser, simulator, or App." "$brief" \
      "$id: the local tests section drops the throwaway check bounds"
  done
  pass "fm-brief: the default Local tests section keeps the throwaway check allowance"
}

test_no_local_tests_rejects_a_brief_that_allows_a_package_json_test_script() {
  local home id brief
  home="$TMP_ROOT/no-local-tests-package-json"
  mkdir -p "$home/data" "$home/config"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "and not a \`package.json\` test script such as \`test\`, \`e2e\`, \`pixel\`, \`browser\`, or \`mutation\`." "$brief" \
      "$id: the local tests section allows a package.json test script"
    assert_grep "Do not run any test runner, such as \`bun test\`, \`vitest\`, or \`playwright\`, on any file" "$brief" \
      "$id: the local tests section allows a test runner on some file"
  done
  pass "fm-brief: the default Local tests section forbids package.json test scripts and test runners"
}

test_absent_no_local_tests_keeps_the_test_step_running() {
  local home id brief
  home="$TMP_ROOT/no-local-tests-off"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/local-tests-allowed"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_no_grep '# Local tests' "$brief" "$id: config/local-tests-allowed still added the local tests section"
    assert_no_grep 'skip test' "$brief" "$id: config/local-tests-allowed still skips the test step"
  done
  assert_grep "Pass \`--skip pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else" \
    "$home/data/lt-manual/brief.md" "config/local-tests-allowed changed the pr=manual skip list"
  assert_grep "Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else" \
    "$home/data/lt-gerrit/brief.md" "config/local-tests-allowed changed the gerrit skip list"
  pass "fm-brief: config/local-tests-allowed keeps the pipeline test step"
}

# A worker that compacts must keep the inbox handled-through count and the
# full tests, typechecks, and builds ban, so a resumed worker never replays
# handled inbox ranges or retries a locally refused check.
test_brief_rejects_a_compaction_summary_that_drops_the_inbox_count_or_full_ban() {
  local home id brief
  home="$TMP_ROOT/compaction-keeps-inbox-and-ban"
  mkdir -p "$home/data" "$home/config"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep 'inbox handled through N' "$brief" \
      "$id: the inbox section names no handled-through count for the compaction summary"
    assert_grep 'repeat the Local tests ban' "$brief" \
      "$id: the inbox section does not carry the ban into the compaction summary"
    assert_grep 'tests, typechecks, and builds are all disabled; CI only' "$brief" \
      "$id: the compaction summary would keep only the test ban and retry typechecks and builds"
    assert_no_grep 'Build, lint, and typecheck commands may still run.' "$brief" \
      "$id: the brief still allows the builds and typechecks the compaction summary would retry"
  done
  pass "fm-brief: a compaction summary keeps the inbox handled-through count and the full ban"
}

# Contract: a worker never starts CI by hand on a head a pull-request run
# already tests, and reports a failure its change did not cause instead of
# rerunning it.
test_workers_never_rerun_ci_a_pull_request_run_covers() {
  local home id brief
  home="$TMP_ROOT/no-hand-ci"
  mkdir -p "$home/data"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-direct lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "Never start CI by hand on a head that a pull-request run already tests: no \`gh workflow run\` and no \`gh run rerun\` for it." \
      "$brief" "$id: a worker may still dispatch or rerun CI a pull-request run covers"
    assert_grep "append \`blocked:\` with the run URL and the failing check instead of rerunning it" \
      "$brief" "$id: a flaky failure may still be rerun instead of reported"
  done
  pass "fm-brief: workers report a flaky CI failure and never start CI a pull-request run covers"
}

# Contract: with config/main-at-merge a worker takes in its base branch only at
# merge time or on a conflict. A no-mistakes run skips its rebase step, whose
# merge strategy writes "Merge remote-tracking branch 'origin/main' into HEAD"
# on every run whose base moved, and no worker merges, rebases, pulls, or
# updates the branch from its base by hand.
test_main_at_merge_keeps_the_base_out_of_the_branch_until_merge() {
  local home id brief
  home="$TMP_ROOT/main-at-merge-on"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/main-at-merge"
  : > "$home/config/local-tests-allowed"
  scaffold_local_tests_variants "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" mam-nm-base some-proj --mode no-mistakes --base-branch release/1.2 >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch ship scaffold exited non-zero"
  for id in lt-nm lt-manual lt-direct mam-nm-base; do
    brief="$home/data/$id/brief.md"
    assert_grep "out of your branch until merge time: no \`git merge\`, \`git rebase\`, or \`git pull\` of it, and no update-branch request on the forge" \
      "$brief" "$id: a worker may still take in its base branch before merge"
  done
  assert_grep "Pass \`--skip rebase\` on every \`no-mistakes axi run\` that starts a run" "$home/data/lt-nm/brief.md" \
    "the no-mistakes run still merges the base branch into the worker's branch"
  assert_grep "while the pipeline still watches the PR, it merges the default branch in and revalidates by itself" \
    "$home/data/lt-nm/brief.md" "a no-mistakes worker may still resolve a conflict by hand while the pipeline repairs it"
  assert_grep "Pass \`--skip rebase,pr,ci\` on every \`no-mistakes axi run\`" "$home/data/lt-manual/brief.md" \
    "the pr=manual run still merges the base branch into the worker's branch"
  assert_grep "drive a new run with the same \`--skip rebase,pr,ci\`" "$home/data/lt-manual/brief.md" \
    "the pr=manual rerun after a failed check drops the rebase skip"
  assert_grep "The one exception is a merge conflict the PR shows: merge the default branch into your branch, resolve the conflict, and push." \
    "$home/data/lt-direct/brief.md" "a direct-PR worker has no way to resolve a conflict"
  assert_grep "so the pipeline reviews against, opens its PR against" "$home/data/mam-nm-base/brief.md" \
    "a base-branch run still says the pipeline rebases onto that branch"
  assert_grep "Leave the base branch \`release/1.2\` out of your branch until merge time" "$home/data/mam-nm-base/brief.md" \
    "a base-branch rule names the default branch instead of the task's base"
  assert_grep "Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else" \
    "$home/data/lt-gerrit/brief.md" "the flag changed the gerrit skip list, which starts no CI run"
  for id in lt-gerrit lt-local lt-scout; do
    assert_no_grep "until merge time" "$home/data/$id/brief.md" "$id: the rule reached a brief whose pushes start no CI run"
  done
  rm "$home/config/local-tests-allowed"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" mam-lt-nm some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "no-mistakes ship scaffold with both flags exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" mam-lt-manual some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 \
    || fail "pr=manual ship scaffold with both flags exited non-zero"
  assert_grep "Pass \`--skip rebase,test\` on every \`no-mistakes axi run\` that starts a run" "$home/data/mam-lt-nm/brief.md" \
    "by default the run drops one of the rebase and test skips"
  assert_grep "Pass \`--skip rebase,test,pr,ci\` on every \`no-mistakes axi run\`" "$home/data/mam-lt-manual/brief.md" \
    "by default the pr=manual run drops one of the rebase and test skips"
  pass "fm-brief: config/main-at-merge skips the pipeline rebase and keeps the base out of the branch until merge or a conflict"
}

test_absent_main_at_merge_keeps_the_pipeline_rebase() {
  local home id
  home="$TMP_ROOT/main-at-merge-off"
  mkdir -p "$home/data"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    assert_no_grep "until merge time" "$home/data/$id/brief.md" "$id: an absent flag still keeps the base out of the branch"
    assert_no_grep "rebase," "$home/data/$id/brief.md" "$id: an absent flag still skips the rebase step"
    assert_no_grep "skip rebase" "$home/data/$id/brief.md" "$id: an absent flag still skips the rebase step"
  done
  pass "fm-brief: without config/main-at-merge the pipeline rebase step still runs"
}

test_inbox_guidance_explains_marked_body_terminator() {
  local home brief kind id
  home="$TMP_ROOT/inbox-guidance"
  for kind in no-mistakes scout; do
    id="inbox-$kind"
    case "$kind" in
      no-mistakes)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null \
          || fail "ship scaffold failed"
        ;;
      scout)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null \
          || fail "scout scaffold failed"
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep 'fm_task_inbox_body' "$brief" "$kind scaffold omitted the format-aware inbox reader"
    assert_grep 'body-terminator=1' "$brief" "$kind scaffold omitted the body terminator marker"
    assert_grep 'not part of the logical message body' "$brief" "$kind scaffold omitted the synthetic terminator meaning"
    assert_grep 'preserve any intentional trailing newlines' "$brief" "$kind scaffold omitted trailing-newline preservation"
  done
  pass "fm-brief: inbox guidance explains marked synthetic terminators in every scaffold"
}

test_worker_role_scope() {
  local kind home brief
  home="$TMP_ROOT/worker-role"
  for kind in no-mistakes direct-PR local-only scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --scout >/dev/null || fail "scout scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --mode "$kind" >/dev/null || fail "$kind scaffold failed"
    fi
    brief="$home/data/$kind/brief.md"
    assert_no_grep '# Current worker role contract' "$brief" "$kind scaffolded a second owner of the role scope fm-spawn.sh delivers"
  done
  pass "fm-brief: scaffolds leave the worker role scope to the launch boundary"
}

# A home can carry standing worker instructions in its gitignored
# config/brief-include.md. The include must land last on ship and scout
# scaffolds, stay out of charters, change nothing when absent or blank, and stop
# the scaffold before anything is written when the path is unusable.
test_home_brief_include_is_appended_last() {
  local home config brief kind out rc last_heading task_count
  home="$TMP_ROOT/include-home"
  config="$home/config"
  mkdir -p "$config"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-absent some-proj --scout >/dev/null || fail "scout scaffold failed without an include"
  assert_no_grep '# Instance brief additions' "$home/data/include-absent/brief.md" "an absent include still added a section"
  printf ' \n\n' > "$config/brief-include.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-blank some-proj --scout >/dev/null || fail "scout scaffold failed with a blank include"
  assert_no_grep '# Instance brief additions' "$home/data/include-blank/brief.md" "a blank include still added a section"

  # shellcheck disable=SC2016 # The include is literal text and must never expand at scaffold time.
  printf '%s\n' '# Task' 'Run `house-tool $(id)` first.' > "$config/brief-include.md"
  for kind in ship scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --scout >/dev/null || fail "scout scaffold failed with an include"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --mode no-mistakes >/dev/null || fail "ship scaffold failed with an include"
    fi
    brief="$home/data/include-$kind/brief.md"
    # shellcheck disable=SC2016 # Literal include text.
    assert_grep 'Run `house-tool $(id)` first.' "$brief" "$kind brief did not carry the include verbatim"
    assert_grep 'every other section of this brief takes precedence' "$brief" "$kind include section lost its precedence line"
    last_heading=$(grep -n '^# ' "$brief" | grep -v -x '[0-9]*:# Task' | tail -n 1)
    [ "${last_heading#*:}" = '# Instance brief additions' ] \
      || fail "$kind include was not the last generated section (got: $last_heading)"
    task_count=$(sed -n '/^# Instance brief additions$/q;p' "$brief" | grep -c -x '# Task')
    [ "$task_count" = 1 ] || fail "$kind scaffold lost its own # Task section ahead of the include"
  done

  printf '%s\n' 'Delivery contract: mode=local-only' > "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-contract some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an include carrying a delivery contract line must stop the scaffold"
  assert_contains "$out" "must not carry a 'Delivery contract: mode=' line" "delivery-contract refusal did not explain itself"
  assert_absent "$home/data/include-contract" "a refused include left a partial scaffold behind"
  printf '%s\n' 'Prefer small commits.' > "$config/brief-include.md"

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$TMP_ROOT/include-empty-config" \
    "$ROOT/bin/fm-brief.sh" include-override some-proj --scout >/dev/null || fail "scout scaffold failed under FM_CONFIG_OVERRIDE"
  assert_no_grep '# Instance brief additions' "$home/data/include-override/brief.md" "FM_CONFIG_OVERRIDE did not select the config directory"

  rm -f "$config/brief-include.md"
  mkdir "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-unusable some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an unusable include path must stop the scaffold"
  assert_contains "$out" "brief-include.md must be a readable regular file" "unusable include refusal did not name the file"
  assert_absent "$home/data/include-unusable" "an unusable include left a partial scaffold behind"
  pass "fm-brief.sh: the home brief include lands last on ship and scout, verbatim, and fails closed"
}

# --base-branch names the branch a task starts from and a ship's PR targets. It is
# recorded as a Base branch line under # Setup, which fm-spawn reads back, and is
# refused where no pull request carries the work.
test_base_branch_is_rendered_and_bounded() {
  local home out rc brief base meta_base
  home="$TMP_ROOT/base-branch-home"
  mkdir -p "$home/data"
  # shellcheck source=bin/fm-dod-lib.sh
  . "$ROOT/bin/fm-dod-lib.sh"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-dp-b1 some-proj --mode direct-PR --base-branch feature/hub >/dev/null 2>&1 \
    || fail "direct-PR --base-branch should scaffold"
  brief="$home/data/brief-base-dp-b1/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = feature/hub ] || fail "the direct-PR brief recorded base '$base', not feature/hub"
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  assert_grep 'open a PR with `gh-axi` that is ready for review, not a draft, against the base branch `feature/hub` (`--base feature/hub`)' "$brief" \
    "the direct-PR definition of done does not target the base branch"
  # shellcheck disable=SC2016
  assert_grep 'Never push to the base branch `feature/hub` or the default branch' "$brief" \
    "the direct-PR safety rule does not protect the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-nm-b2 some-proj --mode no-mistakes --base-branch release/1.2 >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch should scaffold"
  brief="$home/data/brief-base-nm-b2/brief.md"
  # shellcheck disable=SC2016
  assert_grep 'pass `--base-branch release/1.2` on every `no-mistakes axi run`' "$brief" \
    "the no-mistakes definition of done does not pass the base branch to the pipeline"

  # A base git accepts but the shell would expand is quoted in worker commands.
  # shellcheck disable=SC2016  # the literal $HOTFIX is the point
  meta_base='release/$HOTFIX'
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b8 some-proj --mode no-mistakes --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch with a shell metacharacter should scaffold"
  brief="$home/data/brief-base-meta-b8/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = "$meta_base" ] || fail "the brief recorded base '$base', not $meta_base"
  # shellcheck disable=SC2016
  assert_grep 'pass `--base-branch release/\$HOTFIX` on every' "$brief" \
    "the no-mistakes command did not shell-quote the base branch"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b9 some-proj --mode direct-PR --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "direct-PR --base-branch with a shell metacharacter should scaffold"
  # shellcheck disable=SC2016
  assert_grep '(`--base release/\$HOTFIX`)' "$home/data/brief-base-meta-b9/brief.md" \
    "the direct-PR command did not shell-quote the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-scout-b3 some-proj --scout --base-branch feature/hub >/dev/null 2>&1 \
    || fail "scout --base-branch should scaffold"
  base=$(fm_brief_base_branches "$home/data/brief-base-scout-b3/brief.md")
  [ "$base" = feature/hub ] || fail "the scout brief recorded base '$base', not feature/hub"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-none-b4 some-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/brief-base-none-b4/brief.md"
  ! fm_brief_base_branches "$brief" >/dev/null || fail "a brief without --base-branch recorded a base"
  assert_grep 'at a detached HEAD on a clean default branch.' "$brief" \
    "a brief without --base-branch changed its default-branch setup line"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-lo-b5 some-proj --mode local-only --base-branch feature/hub 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "local-only --base-branch should be refused"
  assert_contains "$out" "mode=local-only" "the local-only refusal did not explain itself"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-bad-b6 some-proj --mode direct-PR --base-branch 'bad..name' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid base branch name should be refused"
  for id in brief-base-lo-b5 brief-base-bad-b6; do
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused --base-branch scaffold wrote $id"
  done
  pass "fm-brief.sh: --base-branch records the base, targets the PR at it, and is refused where no PR carries it"
}

# (a) An unregistered/default project - no --branch-prefix passed at all - must
# keep every generated ship mode's branch on the legacy "fm/<task-id>" name, byte
# for byte, so every existing firstmate installation is unaffected.
test_ship_branch_prefix_defaults_to_legacy_fm() {
  local home id mode brief
  home="$TMP_ROOT/branch-prefix-default-home"
  mkdir -p "$home/data"
  for id_mode in "brief-branch-nm-e1:no-mistakes" "brief-branch-dp-e2:direct-PR" "brief-branch-lo-e3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    # shellcheck disable=SC2016  # literal backticks around the branch name must stay unexpanded
    assert_grep "\`git checkout -b fm/$id --\`" "$brief" \
      "$mode: omitting --branch-prefix must still create the legacy fm/<task-id> branch"
  done
  pass "fm-brief.sh: --branch-prefix omitted defaults every ship mode to fm/<task-id>"
}

# (b) + (c) A configured override must replace "fm/" everywhere the branch name is
# rendered - the branch-creation command, the never-push rule text, the
# definition-of-done text, and the status-message text - never partially.
test_ship_branch_prefix_override_is_consistent_across_modes() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-override-home"
  mkdir -p "$home/data"

  id="brief-branch-override-nm-e4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "no-mistakes: branch-creation command did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "no-mistakes: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-dp-e5"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "direct-PR: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "push only your \`contrib/$id\` branch" "$brief" \
    "direct-PR: never-push rule text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "direct-PR: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-lo-e6"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "local-only: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "Work only on your \`contrib/$id\` branch" "$brief" \
    "local-only: never-push rule text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "committed on your branch \`contrib/$id\`" "$brief" \
    "local-only: definition-of-done text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "\`done [at=<epoch>]: ready in branch contrib/$id\`" "$brief" \
    "local-only: status-message text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "local-only: brief mixed the legacy fm/ prefix in with the configured override"
  pass "fm-brief.sh: a --branch-prefix override renders identically across every generated section"
}

# An empty override must still resolve to a valid, sensible branch name: the bare
# task id, never a leading slash and never an empty branch name.
test_ship_branch_prefix_empty_override_yields_bare_task_id() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-bare-home"
  mkdir -p "$home/data"
  id="brief-branch-bare-e7"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix '' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b $id --\`" "$brief" \
    "an empty --branch-prefix must yield a bare <task-id> branch"
  assert_no_grep "checkout -b /$id" "$brief" \
    "an empty --branch-prefix produced a leading-slash branch name"
  assert_no_grep "fm/$id" "$brief" \
    "an empty --branch-prefix left the legacy fm/ prefix in place"
  pass "fm-brief.sh: an empty --branch-prefix override resolves to a bare <task-id> branch"
}

test_branch_prefix_is_refused_where_it_does_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/branch-prefix-refused-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
    assert_absent "$home/data/${args%% *}/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
branch-prefix on a scout brief|brief-branchref-f1 some-proj --scout --branch-prefix fix/|--branch-prefix applies only to worker briefs
ROWS
  pass "fm-brief.sh: --branch-prefix is refused on scout scaffolds"
}

# A branch prefix is embedded verbatim into a `git checkout -b` command in the
# generated brief, so a space or a leading dash could corrupt or hijack that
# command; both must be rejected loudly rather than silently accepted.
test_branch_prefix_value_is_validated() {
  local home out status
  home="$TMP_ROOT/branch-prefix-validated-home"
  mkdir -p "$home/data"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g1 some-proj --mode no-mistakes --branch-prefix 'bad prefix/' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a space-containing --branch-prefix should be refused"
  assert_contains "$out" "must not contain a space" "space-containing --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g1/brief.md" "refused space-containing --branch-prefix still wrote a brief"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g2 some-proj --mode no-mistakes --branch-prefix=-oops 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a dash-leading --branch-prefix should be refused"
  assert_contains "$out" "must not start with '-'" "dash-leading --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g2/brief.md" "refused dash-leading --branch-prefix still wrote a brief"

  pass "fm-brief.sh: --branch-prefix value is validated against embedded spaces and a leading dash"
}

test_branch_prefix_command_is_shell_safe() {
  local home id prefix marker brief command repo branch
  home="$TMP_ROOT/branch-prefix-shell-safe-home"
  id='brief-branch-safe-g3'
  # shellcheck disable=SC2016 # The prefix's command substitution must stay literal.
  prefix='$(touch${IFS}shell-safe-marker)'
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix "$prefix" >/dev/null 2>&1 \
    || fail "a ref-format-valid metacharacter prefix should scaffold safely"
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016 # The sed expression intentionally contains literal backticks.
  command=$(sed -n 's/^1\. First action: create your branch: `\(.*\)`$/\1/p' "$brief")
  [ -n "$command" ] || fail "generated brief exposed no branch-creation command"
  repo="$TMP_ROOT/branch-prefix-shell-safe-repo"
  marker="$repo/shell-safe-marker"
  git init -q "$repo" || fail "could not initialize shell-safety fixture repository"
  ( cd "$repo" && eval "$command" ) || fail "generated branch-creation command did not run"
  assert_absent "$marker" "generated branch command executed the prefix's command substitution"
  branch=$(git -C "$repo" branch --show-current)
  [ "$branch" = "$prefix$id" ] \
    || fail "generated branch command did not create the literal configured branch (got '$branch')"
  pass "fm-brief.sh: ref-format-valid shell metacharacters stay literal in generated branch commands"
}

test_worker_role_scope

# Rule 2 governs file edits rather than pool administration, so every crewmate
# scaffold must prohibit the administrative act itself. The rule is emitted from
# one shared string so the ship and scout copies cannot drift apart.
test_crewmate_scaffolds_forbid_pool_administration() {
  local home id brief mode ship_rule scout_rule
  home="$TMP_ROOT/pool-admin-home"
  mkdir -p "$home/data"

  for mode in no-mistakes direct-PR local-only; do
    id="brief-pool-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "worktree pool" "$brief" \
      "$mode ship brief did not name the shared worktree pool"
    assert_grep "create, remove, return, prune, move, or reassign" "$brief" \
      "$mode ship brief did not state the prohibition around the act"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep 'git worktree add|remove|move|prune' "$brief" \
      "$mode ship brief did not name the concrete git worktree commands"
    assert_grep "treehouse" "$brief" \
      "$mode ship brief did not name the treehouse mutation commands"
    assert_grep "any other worktree provider" "$brief" \
      "$mode ship brief pinned one provider instead of covering every provider"
    assert_grep "sibling slot" "$brief" \
      "$mode ship brief did not forbid writing into a sibling slot"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" \
      "$mode ship brief gave the prohibition no exit for a genuine second-checkout need"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pool-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-pool-scout/brief.md"
  assert_grep "worktree pool" "$brief" "scout brief did not name the shared worktree pool"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" "scout brief gave the prohibition no exit"

  # One shared string, not two copies: the emitted rule must be byte-identical
  # across the ship and scout scaffolds so a later edit cannot fix one and miss
  # the other.
  ship_rule=$(awk '/^7\. Never administer/,/^$/' "$home/data/brief-pool-no-mistakes/brief.md")
  scout_rule=$(awk '/^7\. Never administer/,/^$/' "$brief")
  [ -n "$ship_rule" ] || fail "ship brief emitted no shared-infrastructure rule to compare"
  [ "$ship_rule" = "$scout_rule" ] \
    || fail "ship and scout shared-infrastructure rules have drifted apart"

  ship_cd_rule=$(awk '/^8\. Never start a shell command with/,/^$/' "$home/data/brief-pool-no-mistakes/brief.md")
  scout_cd_rule=$(awk '/^8\. Never start a shell command with/,/^$/' "$brief")
  [ -n "$ship_cd_rule" ] || fail "ship brief emitted no leading-cd rule"
  [ "$ship_cd_rule" = "$scout_cd_rule" ] \
    || fail "scout brief leading-cd rule is missing or differs from the ship brief"
  assert_grep "every sub-agent you launch" "$brief" "scout brief did not pass the leading-cd rule to sub-agents"

  # The daemon half of the rule survived the fold.
  assert_grep "no-mistakes" "$brief" "scout brief lost the shared no-mistakes daemon rule"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {the daemon error}' "$brief" \
    "scout brief lost the daemon-error reporting instruction"

  pass "fm-brief.sh: every worker scaffold forbids administering the shared worktree pool"
}

# A fixed scratch name under /tmp is shared with every concurrent worker.
test_ship_and_scout_name_the_per_task_scratch_root() {
  local home id brief
  home="$TMP_ROOT/scratch-root-home"
  mkdir -p "$home/data"
  id="brief-scratch-ship"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "ship brief was not scaffolded"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'Keep every scratch file, including any file holding a no-mistakes intent, under `/tmp/fm-'"$id"'/` and never under a fixed name in `/tmp`.' "$brief" \
    "ship brief did not pin scratch to the task's own temp root"
  id="brief-scratch-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'Keep every scratch file, including any file holding a no-mistakes intent, under `/tmp/fm-'"$id"'/` and never under a fixed name in `/tmp`.' "$brief" \
    "scout brief did not pin scratch to the task's own temp root"
  pass "fm-brief.sh: ship and scout briefs pin scratch to /tmp/fm-<id>/"
}

test_scout_brief_requires_references_section() {
  local home id brief teardown_pattern
  home="$TMP_ROOT/references-home"
  mkdir -p "$home/data"
  id="brief-references-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "End the report with a \`## References\` heading listing the sources" "$brief" \
    "scout brief must end the report with the References heading the teardown check accepts"
  teardown_pattern=$(sed -n "s/.*grep -Eq '\([^']*\)' \"\$REPORT\".*/\\1/p" "$ROOT/bin/fm-teardown.sh" | head -1)
  [ -n "$teardown_pattern" ] \
    || fail "could not read the teardown References pattern from bin/fm-teardown.sh"
  printf '## References\n' | grep -Eq "$teardown_pattern" \
    || fail "the brief heading does not satisfy the teardown check"
  pass "fm-brief.sh: scout brief ends the report with the teardown-accepted References heading"
}

test_simulator_guidance_does_not_leak_to_linux_or_drop_from_mac() {
  local home="$TMP_ROOT/simulator-home" fake="$TMP_ROOT/simulator-tools" os brief
  mkdir -p "$home/config" "$fake"
  cat > "$fake/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${BRIEF_TEST_OS:?}"
EOF
  chmod +x "$fake/uname"
  cat > "$home/config/brief-include.md" <<'EOF'
# Simulator
Boot through `/Users/example/bin/fm-sim-boot.sh`.
## Additional simulator notes
Keep the simulator warm.

# Other guidance
Keep this after the simulator notes.
EOF
  for os in Linux Darwin; do
    PATH="$fake:$PATH" BRIEF_TEST_OS="$os" FM_HOME="$home" \
      "$ROOT/bin/fm-brief.sh" "sim-$os" alpha --mode local-only >/dev/null
  done
  brief="$home/data/sim-Linux/brief.md"
  assert_no_grep '# Simulator' "$brief" "Linux kept the Simulator section"
  assert_no_grep '/Users/' "$brief" "Linux kept the Mac simulator path"
  assert_no_grep 'Keep the simulator warm.' "$brief" "Linux kept a Simulator subsection"
  assert_grep 'Keep this after the simulator notes.' "$brief" "Linux dropped the next home section"
  brief="$home/data/sim-Darwin/brief.md"
  [ "$(grep -cFx '# Simulator' "$brief")" -eq 1 ] || fail "Mac did not keep exactly one Simulator section"
  assert_grep 'Keep the simulator warm.' "$brief" "Mac dropped the home simulator rule"
  rm "$home/config/brief-include.md"
  PATH="$fake:$PATH" BRIEF_TEST_OS=Darwin FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" sim-default alpha --scout >/dev/null
  brief="$home/data/sim-default/brief.md"
  assert_grep '# Simulator' "$brief" "Mac without home additions did not get Simulator guidance"
  assert_grep "$ROOT/bin/fm-sim-boot.sh" "$brief" "Mac did not get the local simulator helper"
  pass "fm-brief: Linux omits Simulator guidance and Mac gets one section"
}

titled_heading_count() {  # <brief> <title>
  grep -ciE "^#{1,6} +$2 *$" "$1"
}

test_include_subheadings_do_not_repeat_local_tests_or_simulator() {
  local home="$TMP_ROOT/titled-home" fake="$TMP_ROOT/titled-tools" os brief
  mkdir -p "$home/config" "$fake"
  cat > "$fake/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${BRIEF_TEST_OS:?}"
EOF
  chmod +x "$fake/uname"
  cat > "$home/config/brief-include.md" <<'EOF'
## Local Tests
Never run the project's tests on this Mac; CI is the proof.

## simulator
Boot simulators only through ~/bin/fm-sim-boot.sh.

## Style
Prefer small commits.
EOF
  for os in Linux Darwin; do
    PATH="$fake:$PATH" BRIEF_TEST_OS="$os" FM_HOME="$home" \
      "$ROOT/bin/fm-brief.sh" "titled-$os" alpha --mode direct-PR >/dev/null \
      || fail "$os scaffold with a subheading include failed"
  done
  brief="$home/data/titled-Linux/brief.md"
  assert_equals 1 "$(titled_heading_count "$brief" 'local tests')" "Linux printed Local tests other than once"
  assert_equals 0 "$(titled_heading_count "$brief" simulator)" "Linux kept a lower-level Simulator section"
  assert_no_grep 'fm-sim-boot.sh' "$brief" "Linux kept the Simulator body"
  assert_grep 'Prefer small commits.' "$brief" "Linux dropped the section after Simulator"
  brief="$home/data/titled-Darwin/brief.md"
  assert_equals 1 "$(titled_heading_count "$brief" 'local tests')" "Mac printed Local tests other than once"
  assert_equals 1 "$(titled_heading_count "$brief" simulator)" "Mac printed Simulator other than once"
  assert_grep 'Boot simulators only through ~/bin/fm-sim-boot.sh.' "$brief" "Mac dropped the home Simulator rule"
  assert_grep "Never run the project's tests on this Mac; CI is the proof." "$brief" "Mac dropped a distinct home rule"
  pass "fm-brief: include sections at any level or case print Local tests and Simulator once"
}

test_brief_states_the_local_tests_rule_once_not_twice() {
  local home="$TMP_ROOT/scratch-line-home" brief id
  mkdir -p "$home/config"
  scaffold_local_tests_variants "$home"
  for id in lt-nm lt-manual lt-gerrit lt-direct lt-local lt-scout; do
    brief="$home/data/$id/brief.md"
    assert_equals 1 "$(grep -c "repository's own tests" "$brief")" "$id: the local tests rule appeared outside its one section"
    assert_equals 1 "$(grep -cF 'Tests run only in CI.' "$brief")" "$id: the brief did not say once that tests run only in CI"
    assert_no_grep 'see Local tests' "$brief" "$id: another line repeated the local tests rule by pointing at it"
    assert_no_grep 'a test runner, a shell' "$brief" "$id: the machine proof line still asks for a test runner change to be proven locally"
  done
  assert_grep "You may run a throwaway script or command under your task's scratch directory" "$home/data/lt-direct/brief.md" \
    "the scratch proof allowance went missing"
  pass "fm-brief: a brief states the local tests rule in its Local tests section only"
}

test_remote_brief_marks_task_for_host_scaffold() {
  local home="$TMP_ROOT/remote-home" brief
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" remote-scout project --scout --remote >/dev/null 2>&1 \
    || fail "remote scout scaffold was rejected"
  brief="$home/data/remote-scout/brief.md"
  assert_grep 'Remote worker brief: host-local scaffold' "$brief" "remote brief is not marked"
  pass "remote scout brief identifies host-local scaffolding"
}

test_demo_handoff_does_not_leave_ship_or_scout_to_publish_tunnels() {
  local brief task
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" demo-ship project --mode direct-PR >/dev/null \
    || fail "ship scaffold refused"
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" demo-scout project --scout --remote >/dev/null \
    || fail "remote scout scaffold refused"
  for task in demo-ship demo-scout; do
    brief="$BRIEF_HOME/data/$task/brief.md"
    grep -Fq 'working [at=<epoch>]: demo name=<name> port=<port> pid=<pid> path=<path>' "$brief" \
      || fail "$task lacks the demo handoff form"
    grep -Fq 'never put SSH tunnel commands in reports' "$brief" || fail "$task did not forbid tunnel commands"
  done
  pass "ship and remote scout briefs use a supervisor demo handoff instead of tunnels"
}

test_demo_handoff_does_not_leave_ship_or_scout_to_publish_tunnels
test_remote_brief_marks_task_for_host_scaffold
test_simulator_guidance_does_not_leak_to_linux_or_drop_from_mac
test_include_subheadings_do_not_repeat_local_tests_or_simulator
test_brief_states_the_local_tests_rule_once_not_twice
test_script_parses
test_no_heredoc_in_command_substitution
test_help_reports_overwrite_refusal
test_unknown_option_cannot_become_repo_name
test_missing_positionals_are_usage_errors
test_ship_modes_generate_clean_briefs
test_forge_selection_renders_correct_cli
test_forge_external_renders_the_review_rail
test_ship_mode_is_required_and_closed_set
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_faster_paths_use_configured_authority_without_stacked_review
test_no_mistakes_dod_wording
test_captain_examples_are_verbatim_oracle
test_no_mistakes_dod_green_detection
test_pr_based_dod_requires_non_draft
test_hand_written_pr_title_brief_without_commitlint_step_is_refused
test_hand_written_pr_title_brief_without_merge_gate_rule_is_refused
test_ask_user_escalation_format
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_documented_global_replace_leaves_the_herdr_gate_intact
test_herdr_lab_contract_applies_to_scouts
test_pause_verb_override_renders_all_brief_scaffolds
test_ship_and_scout_teach_validation_round_pause
test_scout_loads_decision_hold_policy
test_scout_completion_write_exception_is_task_scoped
test_scout_scaffold
test_scout_brief_requires_references_section
test_scout_lavish_line_follows_presentation_floor
test_scout_board_address_rejects_the_remote_forward_for_local_boards
test_execution_home_scout_board_address_is_the_supervisor_address
test_inbox_listing_command_is_safe_on_empty_inbox
test_workers_wait_without_spending_turns
test_wait_no_turns_absent_keeps_the_previous_brief
test_no_local_tests_skips_test_step_instead_of_running_suites
test_brief_does_not_repeat_local_tests_or_ci_proof
test_no_local_tests_rejects_a_brief_that_drops_the_throwaway_check_allowance
test_no_local_tests_rejects_a_brief_that_allows_a_package_json_test_script
test_absent_no_local_tests_keeps_the_test_step_running
test_brief_rejects_a_compaction_summary_that_drops_the_inbox_count_or_full_ban
test_workers_never_rerun_ci_a_pull_request_run_covers
test_main_at_merge_keeps_the_base_out_of_the_branch_until_merge
test_absent_main_at_merge_keeps_the_pipeline_rebase
test_inbox_guidance_explains_marked_body_terminator
test_home_brief_include_is_appended_last
test_base_branch_is_rendered_and_bounded
test_ship_branch_prefix_defaults_to_legacy_fm
test_ship_branch_prefix_override_is_consistent_across_modes
test_ship_branch_prefix_empty_override_yields_bare_task_id
test_branch_prefix_is_refused_where_it_does_not_apply
test_branch_prefix_value_is_validated
test_branch_prefix_command_is_shell_safe
test_crewmate_scaffolds_forbid_pool_administration
test_ship_and_scout_name_the_per_task_scratch_root

test_scout_report_type_carries_preset_template() {
  local home brief brief_text template
  home="$TMP_ROOT/report-type-scout"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-report-scout some-proj --scout --report-type plan >/dev/null 2>&1 || fail "a scout --report-type plan scaffold was refused"
  brief="$home/data/brief-report-scout/brief.md"
  [ -f "$brief" ] || fail "a scout --report-type plan scaffold left no brief behind"
  brief_text=$(cat "$brief")
  template=$("$ROOT/bin/fm-board-section-template.sh" plan) || fail "the template helper refused the plan type"
  assert_contains "$brief_text" "$template" "the scout brief did not carry the preset template block"
  pass "fm-brief.sh: a scout --report-type carries the preset template"
}

test_ship_report_type_carries_preset_template() {
  local home brief brief_text template
  home="$TMP_ROOT/report-type-ship"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-report-ship some-proj --mode direct-PR --report-type research >/dev/null 2>&1 || fail "a ship --report-type research scaffold was refused"
  brief="$home/data/brief-report-ship/brief.md"
  [ -f "$brief" ] || fail "a ship --report-type research scaffold left no brief behind"
  brief_text=$(cat "$brief")
  template=$("$ROOT/bin/fm-board-section-template.sh" research) || fail "the template helper refused the research type"
  assert_contains "$brief_text" "$template" "the ship brief did not carry the preset template block"
  pass "fm-brief.sh: a ship --report-type carries the preset template"
}

test_report_type_unknown_is_refused_before_writing() {
  local home out rc=0
  home="$TMP_ROOT/report-type-bogus"
  mkdir -p "$home/data"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-report-bogus some-proj --scout --report-type bogus 2>&1) || rc=$?
  expect_code 1 "$rc" "a scout --report-type bogus scaffold must be refused"
  assert_contains "$out" "unknown report type" "the refusal did not name the bad type"
  [ ! -e "$home/data/brief-report-bogus/brief.md" ] || fail "a refused --report-type scaffold left a brief behind"
  rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-report-bogus-ship some-proj --mode direct-PR --report-type bogus 2>&1) || rc=$?
  expect_code 1 "$rc" "a ship --report-type bogus scaffold must be refused"
  [ ! -e "$home/data/brief-report-bogus-ship/brief.md" ] || fail "a refused ship --report-type scaffold left a brief behind"
  pass "fm-brief.sh: an unknown --report-type is refused before writing"
}

test_scout_report_type_carries_preset_template
test_ship_report_type_carries_preset_template
test_report_type_unknown_is_refused_before_writing




fill_task_sections() {  # <brief> <intent> <spec>
  local brief=$1 intent=$2 spec=$3 text
  text=$(cat "$brief")
  text=${text/'{TASK}'/$intent}
  text=${text/'{ORCHESTRATOR_SPEC}'/$spec}
  printf '%s\n' "$text" > "$brief"
}

test_heading_line_in_task_text_does_not_cut_the_task_sections() {
  local home kind brief intent spec got
  local -a scaffold
  intent=$'Fix the report.\n# Notes\nIntent text after a level-one heading line.\n## Details\nIntent text after a level-two heading line.\n```\n# Fenced\n```'
  spec=$'Spec text.\n# Plan\nSpec text after a level-one heading line.\n## Check\nSpec text after a level-two heading line.'
  for kind in ship scout ship-herdr; do
    home="$TMP_ROOT/heading-line-$kind"
    mkdir -p "$home/data"
    case "$kind" in
      ship) scaffold=(--mode direct-PR) ;;
      scout) scaffold=(--scout) ;;
      ship-herdr) scaffold=(--mode direct-PR --herdr-lab) ;;
    esac
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" heading-task some-proj "${scaffold[@]}" >/dev/null 2>&1 || fail "$kind scaffold was refused"
    brief="$home/data/heading-task/brief.md"
    fill_task_sections "$brief" "$intent" "$spec"
    got=$(bash -c '. "$1"; fm_brief_task_intent_body "$2"' _ "$ROOT/bin/fm-brief-heading-lib.sh" "$brief")
    assert_equals "$intent" "$got" "$kind: a heading line in the intent cut the Captain's intent the worker sees"
    got=$(bash -c '. "$1"; fm_brief_task_spec_body "$2"' _ "$ROOT/bin/fm-brief-heading-lib.sh" "$brief")
    assert_equals "$spec" "$got" "$kind: a heading line in the task text cut or leaked into the Orchestrator spec"
  done
  pass "fm-brief.sh: a heading line inside the task text does not cut the task sections"
}

test_heading_line_in_task_text_does_not_cut_the_task_sections
