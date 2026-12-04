#!/usr/bin/env bash
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-classify-event-time-tests)

test_optional_event_time() {
  local line stamped epoch before after dir
  dir=$(make_case event-time)
  before=$(date +%s)
  line="needs-decision [key=timed]: choose: A or B"
  stamped=$(status_stamp_line "$line") || fail "status writer could not stamp an event"
  after=$(date +%s)
  epoch=$(status_line_at_epoch "$stamped") || fail "new event has no emission time"
  [ "$epoch" -ge "$before" ] && [ "$epoch" -le "$after" ] || fail "event time is not append time"
  [ "$(status_line_verb "$stamped")" = needs-decision ] || fail "time changed verb"
  [ "$(_fm_decision_key "$stamped")" = timed ] || fail "time changed key"
  [ "$(status_line_note "$stamped")" = 'choose: A or B' ] || fail "time changed note"
  [ "$(status_stamp_line "$stamped")" = "$stamped" ] || fail "restamping changed emission time"
  line='done [at=1700000000]: old event'
  [ "$(status_stamp_line "$line")" = "$line" ] || fail "writer replaced an old emission time"
  (
    # shellcheck disable=SC2329 # status_stamp_line invokes this clock stub indirectly.
    date() { return 1; }
    [ "$(status_stamp_line 'done: clock unavailable')" = 'done: clock unavailable' ]
  ) || fail "clock failure lost the event"
  for line in 'done: legacy' 'done: [at=1700000000] prose' \
    'done [at=]: empty' "done [at=\$(date +%s)]: literal substitution" \
    'done [at=<epoch>]: unsubstituted placeholder' \
    'done [at=bad]: malformed' 'done [at=17:00]: malformed colon' 'done [at=-1]: negative' \
    'done [at=01700000000]: noncanonical' 'done [at=99999999999999999999]: overflow' \
    'done [at=1] [at=2]: ambiguous'; do
    if status_line_at_epoch "$line" >/dev/null; then fail "invented time for $line"; fi
  done
  # A readable time a worker wrote instead of epoch seconds carries colons that
  # must not move the head/note separator, in either metadata order.
  for line in "needs-decision [key=api-shape] [at=10:30]: choose: A or B" \
    "needs-decision [at=10:30] [key=api-shape]: choose: A or B" \
    "needs-decision [key=api-shape] [at=2026-09-20T14:03:00Z]: choose: A or B"; do
    [ "$(_fm_decision_key "$line")" = api-shape ] \
      || fail "a colon-bearing time hid the decision key: [$(_fm_decision_key "$line")] from $line"
    [ "$(status_line_note "$line")" = 'choose: A or B' ] \
      || fail "a colon-bearing time garbled the note: [$(status_line_note "$line")] from $line"
  done
  for line in "done [at=1700000000] [build=preview]: finished" \
    "done [build=preview] [at=1700000000]: finished" \
    "done[at=1700000000] [build=preview]: finished"; do
    [ "$(status_line_at_epoch "$line")" = 1700000000 ] || fail "metadata order changed time"
  done
  stamped=$(status_stamp_line "needs-decision [key=timed]: choose: A or B")
  printf '%s\n' "$stamped" 'working [at=1700000000]: unrelated progress' > "$dir/state/task.status"
  [ -n "$(status_open_decisions "$dir/state/task.status")" ] || fail "time cleared an open decision"
  printf '%s\n' 'resolved [at=1700000001] [key=timed]: answered' >> "$dir/state/task.status"
  [ -z "$(status_open_decisions "$dir/state/task.status")" ] || fail "timed resolution did not close decision"
  pass "optional event time preserves parsing and legacy unknown time"
}

test_captain_override_ignores_event_time() {
  local dir verb line event
  local -x FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:'
  dir=$(make_case captain-override-time)
  for verb in 'done' needs-decision blocked failed; do
    for line in "$verb: audit complete" "$verb [at=1700000000]: audit complete" \
      "${verb}[at=1700000000]: audit complete"; do
      status_is_captain_relevant "$line" || fail "override missed actionable event: $line"
      printf '%s\n' "$line" > "$dir/state/task.status"
      event=$(status_span_first_actionable "$dir/state/task.status" 0) \
        || fail "override hid actionable status span: $line"
      [ "$event" = "$line" ] || fail "classification changed surfaced event bytes: $event"
      [ "$(cat "$dir/state/task.status")" = "$line" ] || fail "classification rewrote stored event"
    done
  done
  FM_CAPTAIN_RE='done:'
  for line in 'blocked: waiting' 'blocked [at=1700000000]: waiting'; do
    status_is_captain_relevant "$line" && fail "override admitted excluded event: $line"
    printf '%s\n' "$line" > "$dir/state/task.status"
    status_span_has_actionable "$dir/state/task.status" 0 \
      && fail "override surfaced excluded event: $line"
  done
  for verb in working paused resolved captain-held; do
    for line in "$verb: done: mentioned" "$verb [at=1700000000]: done: mentioned"; do
      status_is_captain_relevant "$line" && fail "override bypassed nonterminal suppression: $line"
    done
  done
  FM_CAPTAIN_RE='^custom-verb: audit complete$'
  for line in 'custom-verb: audit complete' 'custom-verb [at=1700000000]: audit complete' \
    'custom-verb [at=<epoch>]: audit complete'; do
    status_is_captain_relevant "$line" || fail "timestamp broke custom verb override: $line"
    printf '%s\n' 'working: started' "$line" > "$dir/state/task.status"
    [ "$(last_status_line "$dir/state/task.status")" = "$line" ] \
      || fail "event scan skipped the stamped custom-verb event: $line"
  done
  for line in "done [build=preview]: literal [at=1700000000]" \
    "done [at=1700000000] [build=preview]: literal [at=1700000000]" \
    "done [build=preview] [at=1700000000]: literal [at=1700000000]"; do
    FM_CAPTAIN_RE="^done \\[corr=$CORR\\]: literal \\[at=1700000000\\]$" status_is_captain_relevant "$line" || fail "normalization changed other metadata or note: $line"
  done
  pass "captain regex overrides preserve timed and legacy relevance and event bytes"
}

# A malformed time tag is never read as a time: relevance, verb, and note all see
# the same ordinary bytes, so a FM_CAPTAIN_RE override matching "<verb>:" does not
# find a separator the line does not have, while the terminal-verb default still
# surfaces the event.
test_malformed_event_time_is_ordinary_bytes() {
  local dir verb line event
  dir=$(make_case malformed-event-time)
  for verb in 'done' needs-decision blocked failed; do
    for line in "$verb [at=]: audit complete" "$verb [at=bad]: audit complete" \
      "$verb [at=17:00]: audit complete" "$verb [at=bad] [at=17:00]: audit complete" \
      "$verb [at=2026-09-20T14:03:00Z]: audit complete" "$verb [at=10:30]: audit complete" \
      "$verb [at=\$(date +%s)]: audit complete" \
      "$verb [at=<epoch>]: audit complete" \
      "$verb [at=1] [at=2]: audit complete" \
      "$verb [at=01700000000]: audit complete" \
      "$verb [at=99999999999999999999]: audit complete"; do
      if status_line_at_epoch "$line" >/dev/null; then fail "invented time for $line"; fi
      [ "$(status_line_verb "$line")" = "$verb" ] || fail "malformed time changed verb: $line"
      [ "$(status_line_note "$line")" = 'audit complete' ] \
        || fail "malformed time garbled the note: [$(status_line_note "$line")] from $line"
      [ "$(_fm_decision_key "$line")" = default ] \
        || fail "malformed time invented a decision key: [$(_fm_decision_key "$line")] from $line"
      status_is_captain_relevant "$line" \
        || fail "default vocabulary lost an actionable event: $line"
      printf '%s\n' "$line" > "$dir/state/task.status"
      event=$(status_span_first_actionable "$dir/state/task.status" 0) \
        || fail "default vocabulary hid actionable status span: $line"
      [ "$event" = "$line" ] || fail "classification changed surfaced event bytes: $event"
      # A tag the worker spelled wrong is still a tag, so it must not decide
      # whether the supervisor sees a terminal event - including a readable
      # timestamp whose colons would otherwise swallow the head/note separator.
      FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:' status_is_captain_relevant "$line" \
        || fail "override lost a terminal event to a malformed tag: $line"
      printf '%s\n' "$line" > "$dir/state/scan.status"
      event=$(FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:' last_status_line "$dir/state/scan.status")
      [ "$event" = "$line" ] || fail "event scan lost a terminal event to a malformed tag: $line"
    done
  done
  pass "malformed event times stay ordinary line bytes without hiding the event"
}

# The decision fold reads the head/note separator on the same unstamped copy the
# note and key readers use, so a worker's mis-spelled time tag cannot decide
# whether a captain's decision survives. Without that, a readable "[at=17:00]"
# hands the fold a colon it never wrote: a colonless terminal line closes every
# open decision, and a colonless declaration opens a phantom one no later line
# can close.
test_malformed_event_time_never_moves_the_decision_fold() {
  local dir status tag
  dir=$(make_case fold-malformed-event-time)
  status="$dir/state/task.status"
  printf 'kind=ship\n' > "$dir/state/task.meta"
  for tag in '[at=17:00]' '[at=10:30]' '[at=2026-09-20T14:03:00Z]' '[at=<epoch>]' '[at=bad]'; do
    printf '%s\n%s\n' \
      'needs-decision [key=api-shape] [at=1700000000]: REST or gRPC?' \
      "done $tag finished the audit" > "$status"
    case "$(status_open_decisions "$status")" in
      'api-shape'$'\t''needs-decision'$'\t''REST or gRPC?') : ;;
      *) fail "malformed tag $tag closed an open decision: [$(status_open_decisions "$status")]" ;;
    esac
    printf '%s\n' "needs-decision $tag which base branch" > "$status"
    [ -z "$(status_open_decisions "$status")" ] \
      || fail "malformed tag $tag opened a phantom decision: [$(status_open_decisions "$status")]"
  done
  # The real separator still closes, so the tolerance above did not disarm the
  # terminal rule itself.
  printf '%s\n%s\n' \
    'needs-decision [key=api-shape] [at=1700000000]: REST or gRPC?' \
    'done [at=1700000001]: finished the audit' > "$status"
  [ -z "$(status_open_decisions "$status")" ] \
    || fail "a well-formed terminal event stopped closing the decision"
  pass "malformed event times never open or close a decision"
}

test_captain_override_ignores_event_time
test_malformed_event_time_is_ordinary_bytes
test_malformed_event_time_never_moves_the_decision_fold
test_optional_event_time
