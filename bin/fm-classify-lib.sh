#!/usr/bin/env bash
# Shared wake classifier: the common source of truth for captain-relevant status
# tests, declared-external-wait vocabulary, and the working/paused absorb
# classification that makes no-verb signal and stale-pane wakes safe to absorb.
# Sourced by the always-on watcher (bin/fm-watch.sh).
#
# Most functions are pure, side-effect-free reads of status files: each takes
# what it needs as arguments and touches no globals beyond the optional
# FM_CAPTAIN_RE override. Consumers layer their own dedup/marker state on top (the
# daemon keeps its escalation-digest seen-markers; the watcher keeps its .seen-*
# signatures).
# Status-span classification captures one file endpoint and reports every
# actionable event through that endpoint before the endpoint may be committed.
# An absent status file is a successful empty span, while an existing status
# object that cannot be read or identified is a classification failure with no
# committable endpoint.
# A presentation marker independently stores the last reported file signature
# and the last successfully classified position.
# Successful classification advances both facts through the captured endpoint;
# after a failure is reported, only the reported signature advances, so the same
# observed state alarms once while every unclassified byte remains for recovery.
# The reported signature includes path type, mode, symlink target, and observable
# failure kind, so a readability change is a new state that triggers another read.
# A missing, malformed, identity-mismatched, or past-end classified position reads
# from byte 0, preferring a bounded duplicate over a lost event.
#
# There are four documented exceptions. The absorb classification
# (crew_absorb_class and its working/paused wrappers) is NOT a pure status-file
# read: it reuses bin/fm-worker-state.sh, which may make a bounded no-mistakes call,
# to decide whether a crew that just stopped its turn or went stale is working,
# deliberately paused, or neither. Callers run it ONLY on no-verb signal handling
# and first sighting of a stale hash, never on every wake, so the per-wake triage
# stays cheap. status_open_decisions_incremental (see "incremental (cursor-backed)
# open-decisions fold" below) also writes: it persists a per-status-file byte
# cursor and folded open-set as a side effect, so a per-drain fleet-wide scan
# stays bounded by new appends instead of re-reading each task's whole lifetime
# log every time. status_home_appends_record writes the per-task home-owned
# append ledger (see "home-owned status-append ledger" below) so the wake scan
# can treat this home's own bookkeeping bytes as already owned.
# crew_worktree_written_since reads the task's meta file and walks a bounded slice
# of its worktree instead of a status file, so callers run it only at the moment
# they would otherwise escalate.

# Directory of this library, used to locate the sibling fm-worker-state.sh reader.
# Resolved at source time from BASH_SOURCE so it works whether sourced by a
# bin/ script (which sets its own SCRIPT_DIR) or directly by a test.
_FM_CLASSIFY_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd 2>/dev/null)" || _FM_CLASSIFY_LIB_DIR="."

# The kernel name, read once at source time rather than forked by every status
# stat helper below. These helpers mostly run inside $() subshells, where a lazy
# cache would never persist. fm-wake-lib.sh's _FM_UNAME is reused when it is
# already loaded; either value is compared only against Darwin.
_FM_CLASSIFY_UNAME_S=${_FM_UNAME:-$(uname -s 2>/dev/null)}

# The crew current-state reader used for the "provably working" decision.
# Overridable so tests can stub the run-step/pane verdict without a real worktree
# or no-mistakes install; absent, it points at the real sibling script.
FM_CREW_STATE_BIN="${FM_CREW_STATE_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-worker-state.sh}"

# fm_run_timed, the shared hard bound the worktree write probe below puts around
# its one filesystem walk. bin/fm-timeout-lib.sh owns bounded execution for this
# repo, so nothing here re-derives the coreutils/BSD/perl selection. That library
# declares `set -u` for its own hygiene, which a sourced sibling must not impose on
# THIS library's consumers - several of them deliberately run without it - so the
# caller's setting is restored around the source.
case $- in *u*) _fm_classify_nounset=on ;; *) _fm_classify_nounset=off ;; esac
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$_FM_CLASSIFY_LIB_DIR/fm-timeout-lib.sh"
[ "$_fm_classify_nounset" = on ] || set +u
unset _fm_classify_nounset

# Captain-relevant status verbs. A status line carrying any of these is work
# firstmate must see. Lines without these verbs are no-verb signals: the watcher
# absorbs them only with positive provably-working evidence, while the daemon uses
# its away-mode classification. FM_CAPTAIN_RE overrides the whole set when a home
# needs a custom verb vocabulary; absent, this default applies.
#
# Free-text tokens (PR ready, checks green, ready in branch, merged) exist only for
# legacy lines that lack a standard terminal verb. status_is_captain_relevant is
# verb-aware: a nonterminal working: or paused: line never becomes captain-relevant
# merely because its prose contains one of those tokens (for example
# "working: rebased onto merged #76").
# An unknown status verb remains visible instead of hiding behind the prior event.
FM_CLASSIFY_CAPTAIN_RE_DEFAULT='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'

# The declared-wait verb. A crew (or firstmate steering it) appends
#   paused: <reason>
# to declare a known wait expected to clear on its own. The legacy "external
# wait" name and "awaiting external" reason also cover the worker's own work;
# they do not identify a separate classification or liveness source.
# bin/fm-brief.sh owns worker-facing declaration and resolution instructions.
# Unlike `blocked:` (stuck, firstmate must help), an idle `paused:` pane is EXPECTED, so
# the stale path bounds repeats instead of escalating a possible wedge; a live
# idle worker can still surface a first-sight stale alert. It is
# deliberately NOT in the captain-relevant set above: a pause is a "stop
# wedge-nagging this idle pane" signal, not work to keep surfacing. This constant
# is the ONE definition of the verb; both the watcher and the daemon read it here
# (status_is_paused) rather than hardcoding the literal, so the vocabulary cannot
# drift between the two consumers. FM_CLASSIFY_PAUSED_VERB overrides it.
FM_CLASSIFY_PAUSED_VERB_DEFAULT='paused'

# Bounded re-surface cadence for a declared external-wait pause.
# Far longer than the wedge threshold (FM_STALE_ESCALATE_SECS, default 240s), it
# avoids nagging a deliberate wait while ensuring a forgotten wait cannot rot
# invisibly - it re-surfaces once for a recheck every window. Four hours by
# default: a declared wait is by definition expected to clear on its own, so a
# recheck is a backstop, not progress, and an hourly one only produced nagging
# (the 2026-09-07 away-window audit). A worker that knows when its wait clears
# names it with `until` (status_paused_until below) and is rechecked at that
# time or this cadence bound, whichever comes first. Consumers read
# FM_PAUSE_RESURFACE_SECS with this default so
# the cadence has one owner.
# shellcheck disable=SC2034 # Read by fm-watch.sh, not this lib.
FM_PAUSE_RESURFACE_SECS_DEFAULT=14400

# A paused wait that no-mistakes, the pipeline or the worker itself must clear is
# raised this long after the watcher first sees it, whatever recheck the worker
# wrote, because a worker that misreads its own run can name a recheck hours out.
# Only a CI-owned wait naming its CI run id keeps a longer declared recheck.
FM_PAUSE_AGENT_RECHECK_SECS_DEFAULT=1200

# fm_utc_iso_to_epoch <YYYY-MM-DDTHH:MM[:SS]Z>: the one portable UTC ISO 8601
# reader for the declared-wait vocabulary.
# Prints epoch seconds; returns 1 on any other shape
# so a malformed time is refused rather than read as "now".
fm_utc_iso_to_epoch() {  # <timestamp>
  local ts=$1
  case "$ts" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]Z) ts="${ts%Z}:00Z" ;;
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
    *) return 1 ;;
  esac
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null \
    || date -u -d "$ts" +%s 2>/dev/null \
    || return 1
}

# The resolution verb and durable-backlog-transfer verb that CLOSE a keyed
# status decision opened by needs-decision or blocked. See status_open_decisions
# below for the status-fold contract. The transfer verb is written only after
# fm-person-hold.sh has verified the corresponding captain-held backlog item.
FM_CLASSIFY_RESOLVE_VERB_DEFAULT='resolved'
FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT='captain-held'

# How many trailing lines the latest-event read parses before it widens to the
# whole file. A status record and its continuation prose sit within a few lines
# of the log's end, so this bounds the watcher's per-poll read on a long-lived
# log while a log whose tail holds no event still gets a full pass.
FM_CLASSIFY_EVENT_WINDOW_LINES=200

# Return the last recognized status event, ignoring continuation prose and blanks
# (empty if missing/blank), and with <previous-event-var> the event before it.
# The optional previous event is what this reader returned before the latest one
# was appended, so a consumer can name the head it is superseding; asking for it
# always reads the whole file, since a bounded window cannot bound two events.
# This is an event read; status_current_line below reconciles open decisions.
last_status_line() {  # <status-file> [<previous-event-var>]
  local f=$1 scan=''
  [ -f "$f" ] && [ -r "$f" ] || return 0
  if [ "$#" -gt 1 ]; then
    scan=$(_fm_status_event_scan < "$f") || :
  elif ! scan=$(tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES" "$f" 2>/dev/null | _fm_status_event_scan); then
    scan=$(_fm_status_event_scan < "$f") || :
  fi
  [ "$#" -lt 2 ] || printf -v "$2" '%s' "${scan%%$'\n'*}"
  printf '%s\n' "${scan##*$'\n'}"
}

# 0 when <verb> is exactly one recognized status verb, with no leftover token.
_fm_status_verb_recognized() {  # <verb>
  case "$1" in
    working|needs-decision|blocked|done|failed|note|followup|\
    "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}"|\
    "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}"|\
    "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}")
      return 0
      ;;
  esac
  return 1
}

status_prefix_unrecognized() {  # <status-line>
  local line verb
  _fm_status_unstamped "$1" line
  case "$line" in *:*) ;; *) return 1 ;; esac
  case "${line#*:}" in ''|[[:space:]]*) ;; *) return 1 ;; esac
  status_line_verb "$line" verb
  _fm_status_verb_recognized "$verb" && return 1
  case "$verb" in
    [[:lower:]]*) case "$verb" in *[![:lower:]-]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}

# Print "<previous event>\n<latest event>" for the status lines on stdin, and
# return 1 when the stream holds no event at all, so a caller reading a bounded
# window knows to widen it. A stream without events keeps its last nonblank
# line as the latest, matching the read this replaced.
# Keep decision-closing events: skipping a resolved line would revive its opener.
# A bare legacy free-text line counts as an event only when a captain token leads
# it, so continuation prose that merely mentions one cannot hide a declaration.
# An unrecognized status prefix is an event too, so that declaration is the
# latest line instead of disappearing behind an earlier recognized one.
_fm_status_event_scan() {
  local line last='' prev='' fallback='' legacy_re
  legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *[![:space:]]*) fallback=$line ;; *) continue ;; esac
    _fm_status_line_is_event "$line" "$legacy_re" && { prev=$last; last=$line; }
  done
  printf '%s\n%s\n' "$prev" "${last:-$fallback}"
  [ -n "$last" ]
}

# 0 when a nonblank <line> is a recognized status event for the scan above.
_fm_status_line_is_event() {  # <line> <legacy-captain-re>
  local verb unstamped
  case "$1" in *:*) status_line_verb "$1" verb ;; *) verb='' ;; esac
  _fm_status_verb_recognized "$verb" && return 0
  # Unrecognized verb-shaped prefixes (parked:, holding:) stay
  # events so a bad declaration cannot vanish behind an earlier recognized line.
  status_prefix_unrecognized "$1" && return 0
  _fm_status_unstamped "$1" unstamped
  _fm_classify_matches "$unstamped" "$2"
}

# 0 when <line> matches the extended regex <pattern> case-insensitively, leaving
# the caller's nocasematch setting untouched.
_fm_classify_matches() {  # <line> <pattern>
  local matched=1 restore_case=0
  shopt -q nocasematch || { shopt -s nocasematch; restore_case=1; }
  [[ "$1" =~ $2 ]] && matched=0
  [ "$restore_case" -eq 0 ] || shopt -u nocasematch
  return "$matched"
}

# 0 if the given (last) status line's leading verb is a real terminal captain verb
# (done, needs-decision, blocked, failed). Free-text tokens alone never count here;
# callers that need legacy free-text matching use status_is_captain_relevant.
status_is_terminal_verb() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  case "$verb" in
    done|needs-decision|blocked|failed) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 if the given (last) status line matches a captain-relevant verb.
# Verb-aware by default: terminal verbs always match; nonterminal progress verbs
# (working, resolved, captain-held) and paused never match from free-text prose;
# only lines without those leading verbs may still match free-text tokens for
# legacy bare lines such as "merged" or "PR ready".
# Regex matching ignores any emission-time tag before the first colon - here and
# in the shared event scan, the module's two FM_CAPTAIN_RE sites - so an override
# keeps matching a stamped event however the worker spelled the stamp; other
# metadata and note text remain intact, as do the stored and surfaced event bytes.
status_is_captain_relevant() {
  local line=$1 verb unstamped
  [ -n "$line" ] || return 1
  status_line_verb "$line" verb
  case "$verb" in
    working|resolved|captain-held|"${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}")
      return 1
      ;;
  esac
  # An unrecognized prefix is surfaced as itself. The check sits after the
  # recognized nonterminal verbs, so working, paused, resolved, and captain-held
  # keep their existing non-relevant classification.
  status_prefix_unrecognized "$line" && return 0
  if [ -z "${FM_CAPTAIN_RE+x}" ]; then
    case "$verb" in
      done|needs-decision|blocked|failed) return 0 ;;
    esac
  fi
  _fm_status_unstamped "$line" unstamped
  _fm_classify_matches "$unstamped" "${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT}"
}

# 0 if a status line's leading verb is the pause verb (paused: <reason>). A pure
# read of the line itself, so the daemon's classify_stale can reuse the last line
# it already read without a fm-worker-state.sh call. Matches only the verb before the
# first colon, so a reason mentioning "paused" elsewhere does not false-match.
status_is_paused() {  # <status-line>
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]
}

# 0 if a status line's leading verb is the verified captain-held transfer verb.
# The same pure verb read as status_is_paused, and the discriminator a supervisor
# needs once a declared wait has already been recognized: the two declarations get
# the same bounded cadence, but they block on DIFFERENT humans, so a recheck that
# names an external dependency for a hold points the captain away from the fact
# that they are the one who can clear it.
status_is_captain_held() {  # <status-line>
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ]
}

# 0 if a status line declares either an external-wait pause or a verified
# captain-held transfer.
# Both declarations can intentionally leave a crew's endpoint idle, so both
# supervisors give them one cadence: the away-mode daemon defers the wedge and
# ages a pause marker instead, and the watcher applies its bounded pause cadence
# once pause_state_class has admitted the wait (fm-watch.sh owns which liveness
# evidence each kind of crew must supply for that).
status_is_paused_or_captain_held() {  # <status-line>
  local line=$1
  status_is_paused "$line" || status_is_captain_held "$line"
}

# The status line that holds a crew in a declared wait, or nothing when it is in
# none. Supervisors decide the wait from this line, never from the raw latest
# event: a resolved line is also how firstmate answers a decision (fm-send
# --resolve-key), and one that lands after a pause for a different phase key -
# including the stated default key a keyless decision shares - does not end the
# pause. Only a resolved line for the pause's own phase key (the keyed
# activity fold's key, where a keyless line is its own phase) retracts it, as
# does any other later event. A captain-held line counts only while it is the
# latest event. Bounded like last_status_line: only a tail window made wholly of
# resolved events widens the read to the whole file.
status_declared_wait_line() {  # <status-file>
  local f=$1 last verb resolve legacy_re
  if [ "$#" -ge 2 ]; then last=$2; else last=$(last_status_line "$f"); fi
  if status_is_paused_or_captain_held "$last"; then
    printf '%s\n' "$last"
    return 0
  fi
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  status_line_verb "$last" verb
  [ "$verb" = "$resolve" ] || return 0
  legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES" "$f" 2>/dev/null \
    | _fm_status_declared_wait_scan "$resolve" "$legacy_re" \
    || _fm_status_declared_wait_scan "$resolve" "$legacy_re" < "$f" || :
}

# Walk the status lines on stdin back from the newest event past resolved lines
# to the first other event, and print it when it is a pause none of those
# resolved lines share a phase key with. Returns 1 when every event is a
# resolved line, so a caller reading a bounded window knows to widen it.
_fm_status_declared_wait_scan() {  # <resolve-verb> <legacy-captain-re>
  local resolve=$1 legacy_re=$2 line verb key keys=$'\n' i=0
  local -a lines=()
  while IFS= read -r line || [ -n "$line" ]; do
    lines[i]=$line
    i=$((i + 1))
  done
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    line=${lines[i]}
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    _fm_status_line_is_event "$line" "$legacy_re" || continue
    status_line_verb "$line" verb
    case "$verb" in
      "$resolve") ;;
      "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}") ;;
      *) return 0 ;;
    esac
    key=$(_fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE") || key=
    if [ "$verb" = "$resolve" ]; then
      keys="$keys$key"$'\n'
      continue
    fi
    case "$keys" in *$'\n'"$key"$'\n'*) return 0 ;; esac
    printf '%s\n' "$line"
    return 0
  done
  return 1
}

# A condition-aware declared wait: a `paused:` line may say WHEN it expects to
# clear with `until <YYYY-MM-DDTHH:MM[:SS]Z>` anywhere in its text (UTC only, so
# no local-zone guess is ever recorded). Prints that time as epoch seconds so a
# supervisor rechecks the wait when the worker said it would clear instead of on
# the flat cadence; returns 1 when the line is not a pause or declares no time,
# or the time is malformed, so a bad token falls back to the cadence rather than
# silencing the wait.
status_paused_until() {  # <status-line> -> epoch on stdout
  local line=$1 token
  status_is_paused "$line" || return 1
  token=$(printf '%s' "$line" \
    | sed -n 's/.*[[:space:]][Uu][Nn][Tt][Ii][Ll][[:space:]]\{1,\}\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]Z\).*/\1/p; s/.*[[:space:]][Uu][Nn][Tt][Ii][Ll][[:space:]]\{1,\}\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\).*/\1/p' \
    | head -1)
  [ -n "$token" ] || return 1
  fm_utc_iso_to_epoch "$token"
}

# --- optional event emission time -------------------------------------------
# New writers may append "[at=<epoch>]" before the first colon, alongside key
# and other tags in any order. Epoch is UTC Unix seconds: canonical unsigned
# decimal, at most 12 digits (bounded for safe shell arithmetic). For example:
#   resolved [key=api-shape] [at=1788576000]: answered: use REST
# No colons appear inside this field, so existing verb/key/note readers retain
# their grammar. Missing, malformed, or duplicate time fields mean UNKNOWN time;
# never infer emission time from file mtime, a wake, or observation time. Relays
# preserve source tags and leave legacy source events unstamped. Time describes
# event history only and must never decide current state or decision closure.
# This parser owns that grammar; every reader below is a thin adapter over it,
# so no second spelling of "well-formed" can drift against this one.
# Internals carry a reserved prefix: bash locals are dynamically scoped, so a
# plain name here would shadow the caller's out-var of the same name.
_fm_status_at_epoch() {  # <status-line> <out-var> -> 0 and the epoch when known
  local __fm_at_head __fm_at_value __fm_at_rest
  printf -v "$2" '%s' ''
  case "$1" in *:*) __fm_at_head=${1%%:*} ;; *) return 1 ;; esac
  case "$__fm_at_head" in *\[at=*\]*) ;; *) return 1 ;; esac
  __fm_at_rest=${__fm_at_head#*\[at=}
  __fm_at_value=${__fm_at_rest%%\]*}
  case "${__fm_at_rest#*\]}" in *\[at=*) return 1 ;; esac
  case "$__fm_at_value" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  [ "${#__fm_at_value}" -le 12 ] || return 1
  printf -v "$2" '%s' "$__fm_at_value"
}

status_line_at_epoch() {  # <status-line> -> epoch; nonzero when unknown
  local epoch
  _fm_status_at_epoch "$1" epoch || return 1
  printf '%s' "$epoch"
}

# Stamp only a newly emitted event. Preserve an existing tag, even malformed,
# and preserve the event itself if the clock cannot be read. Never use this to
# timestamp a copied historical line.
status_stamp_line() {  # <new-status-line> -> line (without newline)
  local head epoch
  case "$1" in
    *:*) head=${1%%:*} ;;
    *) printf '%s' "$1"; return 0 ;;
  esac
  case "$head" in *\[at=*) printf '%s' "$1"; return 0 ;; esac
  if epoch=$(date +%s); then
    printf '%s [at=%s]:%s' "$head" "$epoch" "${1#*:}"
  else
    printf '%s' "$1"
  fi
}

# Characters status_stamp_line would insert into a line it stamps: the space,
# the "[at=" and "]" delimiters, and the clock's own digit width. A writer that
# caps a status line BEFORE the append stamps it must subtract this from its
# cap, or the bytes actually appended overrun the cap that writer enforces and
# every capped rendering downstream loses that much real note text. Zero when
# the clock cannot be read, because then nothing is stamped either.
status_stamp_width() {  # -> characters a stamp adds to a line
  local epoch tag
  epoch=$(date +%s) || { printf 0; return 0; }
  case "$epoch" in ''|*[!0-9]*) printf 0; return 0 ;; esac
  tag=" [at=$epoch]"
  printf '%s' "${#tag}"
}

# Strip the one well-formed time tag _fm_status_at_epoch accepts, for readers
# that need a stamped line as the exact bytes it carried before stamping:
# retry-dedup identity.
# Every other [at=...] byte run - malformed, duplicate, or outside the canonical
# bounds - is ordinary line bytes here, never a time tag, so a retry of it stays
# a distinct event. A reader that instead asks where the HEAD ends owns a more
# tolerant rule in _fm_status_unstamped below and must route through that one;
# do not route such a reader through this one. It reads the grammar from that
# single parser rather than a second spelling of it, and a sweep that normalizes
# a line at a time never pays a fork for the match it prepares.
_fm_status_untimed() {  # <status-line> <out-var> -> line without a time tag
  local __fm_untimed_epoch __fm_untimed_head __fm_untimed_tag __fm_untimed_before
  if _fm_status_at_epoch "$1" __fm_untimed_epoch; then
    __fm_untimed_head=${1%%:*}
    __fm_untimed_tag="[at=$__fm_untimed_epoch]"
    __fm_untimed_before=${__fm_untimed_head%%"$__fm_untimed_tag"*}
    printf -v "$2" '%s%s:%s' "${__fm_untimed_before% }" \
      "${__fm_untimed_head#*"$__fm_untimed_tag"}" "${1#*:}"
    return 0
  fi
  printf -v "$2" '%s' "$1"
}

# Strip every time-tag-shaped run a worker could have written as the stamp,
# however malformed its value. This is the shared head-boundary rule for every
# reader that asks where a line's head ends rather than what its stamp means:
# captain-relevance, the event scan, and the note, key, and decision-fold
# readers. A tag is metadata a worker appended, so it must never decide whether
# a terminal event reaches its supervisor, which note or key that event carries,
# or whether a decision opens or closes - not when the worker left the brief's
# <epoch> placeholder unsubstituted, and not when they wrote a readable time
# whose colons swallow the head/note separator.
# A run is the stamp only while nothing before it holds a colon; once one does,
# the head has ended and every later [at=...] is note text the override may
# legitimately match on, so scanning stops there. The caller's own bytes are
# untouched: this writes a throwaway copy used for matching only.
_fm_status_unstamped() {  # <status-line> <out-var> -> line with its stamp removed
  local __fm_unstamped_rest=$1 __fm_unstamped_keep='' __fm_unstamped_before
  while :; do
    case "$__fm_unstamped_rest" in *\[at=*\]*) ;; *) break ;; esac
    __fm_unstamped_before=${__fm_unstamped_rest%%\[at=*}
    case "$__fm_unstamped_before" in *:*) break ;; esac
    __fm_unstamped_keep=$__fm_unstamped_keep${__fm_unstamped_before% }
    __fm_unstamped_rest=${__fm_unstamped_rest#*\[at=}
    __fm_unstamped_rest=${__fm_unstamped_rest#*\]}
  done
  printf -v "$2" '%s' "$__fm_unstamped_keep$__fm_unstamped_rest"
}

# Retry deduplication ignores only a well-formed optional numeric time tag;
# all other bytes still identify the event.
# Both sides normalize through _fm_status_untimed, so a stamped retry of an
# already-recorded event can never read as a new one.
# A match stays recorded for the life of the file, whatever follows it: a
# later resolved line for the same key does not make the line new again, so a
# caller that re-reads an unchanged source after an operator resolve appends
# nothing. A caller that owns evidence of a new episode decides that itself.
status_event_recorded() {  # <status-file> <new-status-line>
  local wanted line untimed
  [ -f "$1" ] || return 1
  _fm_status_untimed "$2" wanted
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_status_untimed "$line" untimed
    [ "$untimed" != "$wanted" ] || return 0
  done < "$1"
  return 1
}

# --- durable keyed decisions ------------------------------------------------
#
# The status stream is an append-only EVENT log. Reading it last-event-wins
# (last_status_line above) cannot represent "an earlier decision is still open
# after a later, unrelated event": a subsequent done/paused/working line silently
# masks a still-open needs-decision. status_open_decisions is the ONE authoritative
# statement of the status-fold contract that fixes this - a needs-decision/blocked
# line OPENS a keyed decision, and an explicit resolution or a verified
# captain-held backlog transfer referencing that key CLOSES it.
# Ship and scout terminal declarations supersede stale decisions.
# Who WRITES the closing line is owned elsewhere: the answering firstmate closes
# at answer time through fm-send's --resolve-key (bin/fm-send.sh header), and a
# worker self-closes only a blocker that cleared without an answer (bin/fm-brief.sh
# rule 6), so closure never depends on a busy worker's discipline.
#
# Decision key grammar (backward-compatible with the existing "<verb>: <note>"
# format): an OPTIONAL "[key=<slug>]" token names the decision. Its documented
# position sits between the verb and the colon, and a complete token at the
# head of the note is accepted as an EQUIVALENT position, because that
# misplaced-colon shape is common real worker output whose stated key must
# never silently collapse into the shared "default" bucket (issue #2109):
#   needs-decision [key=api-shape]: <summary>
#   needs-decision: [key=api-shape] <summary>
#   resolved       [key=api-shape]: <how it was decided>
# Both positions state the same key and yield the same note (a consumed
# note-head token is key metadata, stripped from the note); when both positions
# carry a token, the documented before-colon one wins and the note-head token
# stays note text. A token deeper inside the note is prose, never a stated key,
# so a summary merely MENTIONING "[key=x]" cannot open or close that decision.
# A line with no token in either position uses the key "default", preserving
# the historical one-open-decision-per-task behavior (a bare "resolved:" closes
# "default"). A stated key whose slug fails the charset below is rejected (the
# folds skip the line), never rewritten to "default".
# The parsers are pure reads of a single line. Status metadata may contain any
# number of "[name=value]" tags before the colon, in any order, so verb parsing
# ends at the first tag rather than special-casing "[key=...]".
#
# Printed, or assigned to <out-var> when one is given, so a per-line caller on a
# hot path can take the verb without forking a command substitution. Under bash's
# dynamic scope an <out-var> named like one of this function's own locals (v, out,
# word) would be assigned here and lost, so callers pass a distinct name.
status_line_verb() {  # <status-line> [<out-var>] -> leading verb word
  local v=${1%%:*} out='' word
  v=${v%%\[*}
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  out=$v
  # A leading bare epoch is a stamp spelling, not part of the verb.
  case "$out" in
    [0-9]*[[:space:]]*)
      word=${out%%[[:space:]]*}
      case "$word" in *[!0-9]*) ;; *)
        v=${out#"$word"}
        v=${v#"${v%%[![:space:]]*}"}
        word=${v%%[[:space:]]*}
        _fm_status_verb_recognized "$word" && out=$v
        ;;
      esac
      ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$out"; else printf '%s' "$out"; fi
}
# 0 when a complete "[key=...]" token sits in the documented position before
# the line's first colon (or anywhere on a line that has no colon at all).
_fm_key_before_colon() {  # <status-line>
  case "${1%%:*}" in
    *\[key=*\]*) return 0 ;;
    *) return 1 ;;
  esac
}
# Raw slug of a complete "[key=<slug>]" token at the head of the note (the
# first thing after the line's first colon, ignoring whitespace). Fails when
# the line has no colon or no complete token there; slug charset validity is
# the caller's check via _fm_decision_slug_ok, exactly as for the before-colon
# position.
_fm_key_at_note_head() {  # <status-line> [<out-var>] -> raw slug
  local __fm_nh_rest
  case "$1" in
    *:*) __fm_nh_rest=${1#*:} ;;
    *) return 1 ;;
  esac
  __fm_nh_rest=${__fm_nh_rest#"${__fm_nh_rest%%[![:space:]]*}"}
  case "$__fm_nh_rest" in
    \[key=*\]*) __fm_nh_rest=${__fm_nh_rest#\[key=}; __fm_nh_rest=${__fm_nh_rest%%\]*} ;;
    *) return 1 ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_nh_rest"; else printf '%s' "$__fm_nh_rest"; fi
}
# 0 when a stated key slug is well-formed: nonempty, A-Za-z0-9._- only.
_fm_decision_slug_ok() {  # <slug>
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}
# Both readers below locate the head/note separator on an unstamped copy, so a
# worker-written stamp cannot move it: a readable time like [at=10:30] carries
# colons that would otherwise end the head mid-tag and hand the caller a note
# and a key sliced out of the timestamp. The line's own bytes are never altered.
status_line_note() {  # <status-line> [<out-var>] -> text after the first colon, trimmed
  local __fm_note_n __fm_note_k __fm_note_unstamped
  _fm_status_unstamped "$1" __fm_note_unstamped
  case "$__fm_note_unstamped" in
    *:*)
      __fm_note_n=${__fm_note_unstamped#*:}
      __fm_note_n=${__fm_note_n#"${__fm_note_n%%[![:space:]]*}"}
      # A note-head token that states this line's key (no before-colon token,
      # valid slug) is key metadata, not note text: strip it so both stated-key
      # positions yield the same note.
      if ! _fm_key_before_colon "$__fm_note_unstamped" \
        && _fm_key_at_note_head "$__fm_note_unstamped" __fm_note_k \
        && _fm_decision_slug_ok "$__fm_note_k"; then
        __fm_note_n=${__fm_note_n#"[key=$__fm_note_k]"}
        __fm_note_n=${__fm_note_n#"${__fm_note_n%%[![:space:]]*}"}
      fi
      ;;
    *) __fm_note_n=$__fm_note_unstamped ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_note_n"; else printf '%s' "$__fm_note_n"; fi
}
_fm_decision_key() {  # <status-line> [<keyless>] [<out-var>] -> key slug, or <keyless> (default "default") when no token
  local __fm_dk_k __fm_dk_unstamped
  _fm_status_unstamped "$1" __fm_dk_unstamped
  if _fm_key_before_colon "$__fm_dk_unstamped"; then
    __fm_dk_k=${__fm_dk_unstamped%%:*}
    __fm_dk_k=${__fm_dk_k#*\[key=}
    __fm_dk_k=${__fm_dk_k%%\]*}
    _fm_decision_slug_ok "$__fm_dk_k" || return 1
  elif _fm_key_at_note_head "$__fm_dk_unstamped" __fm_dk_k; then
    _fm_decision_slug_ok "$__fm_dk_k" || return 1
  else
    __fm_dk_k=${2-default}
  fi
  if [ "$#" -gt 2 ]; then printf -v "$3" '%s' "$__fm_dk_k"; else printf '%s' "$__fm_dk_k"; fi
}
# Drop the record for <key> from a newline-terminated "<key>\t<verb>\t<note>" set.
# Portable (no associative arrays) so the fold runs on bash 3.2 as well as 4+.
# An <out-var> receives the set without its final newline, as a command
# substitution of the printed form would.
_fm_decision_drop() {  # <open-set> <key> [<out-var>]
  local __fm_drop_line __fm_drop_out=''
  while IFS= read -r __fm_drop_line; do
    [ -n "$__fm_drop_line" ] || continue
    case "$__fm_drop_line" in
      "$2"$'\t'*) : ;;
      *) __fm_drop_out="${__fm_drop_out}${__fm_drop_line}"$'\n' ;;
    esac
  done <<EOF
$1
EOF
  if [ "$#" -gt 2 ]; then
    printf -v "$3" '%s' "${__fm_drop_out%$'\n'}"
  else
    printf '%s' "$__fm_drop_out"
  fi
}
# Fold ONE status line into an existing "<key>\t<verb>\t<note>\n"-per-line open
# set, applying the same needs-decision/blocked-opens, resolved/captain-held-closes
# rule status_open_decisions documents above. Pure text transform, no file I/O.
# This is the ONE place the per-line open/resolved rule is written; both the
# whole-file fold (status_open_decisions) and the incremental cursor-backed fold
# (status_open_decisions_incremental) below call this instead of re-deriving the
# rule, so the two consumption strategies can never drift apart on semantics.
# Reserved decision-key namespaces, and the rule that makes them mean something.
#
# Only a note with the namespace prefix may change a reserved key.
FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT=''

# 0 when <key> is not reserved, or is reserved and <note> speaks its vocabulary.
_fm_decision_key_transition_allowed() {  # <key> <note>
  local key=$1 note=$2 prefix
  for prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}; do
    case "$key" in
      "$prefix"*)
        case "$note" in
          "$prefix"*:*) return 0 ;;
          *) return 1 ;;
        esac
        ;;
    esac
  done
  return 0
}


_fm_status_kind() {
  local meta=${1%.status}.meta kind=${2:-} line
  if [ -z "$kind" ]; then
    [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ] || { printf unknown; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in kind=*) kind=${line#kind=} ;; esac
    done < "$meta"
    kind=${kind:-ship}
  fi
  case "$kind" in ship|scout) printf '%s' "$kind" ;; *) printf unknown ;; esac
}

_fm_decision_fold_line() {  # <open-set> <status-line> <resolve-verb> <held-verb> <kind> [timed]
  local __fm_fold_result
  _fm_decision_fold_line_into __fm_fold_result "$@"
  printf '%s' "$__fm_fold_result"
}

# Assigns to <out-var> what $(_fm_decision_fold_line ...) captures: the set's
# records joined by newlines, with no trailing newline. A per-line fold calls
# this directly, because a command substitution forks once per line. Locals
# carry a reserved prefix since callers pass their own set's name as <out-var>.
_fm_decision_fold_line_into() {  # <out-var> <open-set> <status-line> <resolve-verb> <held-verb> <kind> [timed]
  local __fm_fold_var=$1 __fm_fold_open=$2 __fm_fold_line=$3 __fm_fold_resolve=$4
  local __fm_fold_held=$5 __fm_fold_kind=$6 __fm_fold_timed=${7:-}
  local __fm_fold_verb __fm_fold_key __fm_fold_note __fm_fold_unstamped
  local __fm_fold_epoch __fm_fold_keyed=''
  while :; do
    case "$__fm_fold_open" in
      *$'\n') __fm_fold_open=${__fm_fold_open%$'\n'} ;;
      *) break ;;
    esac
  done
  # Both colon tests below ask where the head ends, the same question the note
  # and key readers ask, so they read the same unstamped copy those readers do.
  # A worker-written time tag must never decide whether a decision opens or
  # closes: a readable [at=10:30] carries colons that would otherwise make bare
  # prose look like a transition, or make a keyless line open a phantom
  # decision no later line could close. The stored and surfaced bytes stay the
  # caller's own.
  _fm_status_unstamped "$__fm_fold_line" __fm_fold_unstamped
  # Declaration guard. A transition's verb ends at a colon, or - in the colonless
  # form _fm_decision_key still accepts below - at a complete "[key=...]" token.
  # A line holding neither is continuation prose, a bare word, or blank, and can
  # never move the set. A `case` glob answers that in one pattern match; the
  # equivalent parameter expansion costs tens of milliseconds per line under bash
  # 3.2's global bracket-class substitution, which is the whole per-line cost of
  # both folds on a status log of ordinary width. Same verdict, bounded cost.
  case "$__fm_fold_unstamped" in
    *:*|*\[key=*\]*) ;;
    *) printf -v "$__fm_fold_var" '%s' "$__fm_fold_open"; return 0 ;;
  esac
  status_line_verb "$__fm_fold_line" __fm_fold_verb
  case "$__fm_fold_unstamped" in
    *:*)
      case "$__fm_fold_verb:$__fm_fold_kind" in
        done:ship|done:scout|failed:ship|failed:scout) printf -v "$__fm_fold_var" '%s' ''; return 0 ;;
      esac
      ;;
  esac
  case "$__fm_fold_verb" in
    needs-decision|blocked|"$__fm_fold_resolve"|"$__fm_fold_held") ;;
    *) printf -v "$__fm_fold_var" '%s' "$__fm_fold_open"; return 0 ;;
  esac
  _fm_decision_key "$__fm_fold_line" default __fm_fold_key \
    || { printf -v "$__fm_fold_var" '%s' "$__fm_fold_open"; return 0; }
  status_line_note "$__fm_fold_line" __fm_fold_note
  _fm_decision_key_transition_allowed "$__fm_fold_key" "$__fm_fold_note" \
    || { printf -v "$__fm_fold_var" '%s' "$__fm_fold_open"; return 0; }
  case "$__fm_fold_verb" in
    needs-decision|blocked)
      if [ "$__fm_fold_timed" = timed ]; then
        # The timed view adds an emission-time column, without changing any
        # open/closed rule. Keyless or unstamped events have unknown age.
        __fm_fold_epoch=unknown
        if _fm_decision_key "$__fm_fold_line" '' __fm_fold_keyed && [ -n "$__fm_fold_keyed" ]; then
          _fm_status_at_epoch "$__fm_fold_line" __fm_fold_epoch || __fm_fold_epoch=unknown
        fi
        __fm_fold_note="$__fm_fold_epoch"$'\t'"$__fm_fold_note"
      fi
      _fm_decision_drop "$__fm_fold_open" "$__fm_fold_key" __fm_fold_open
      [ -n "$__fm_fold_open" ] && __fm_fold_open="${__fm_fold_open}"$'\n'
      __fm_fold_open="${__fm_fold_open}${__fm_fold_key}"$'\t'"${__fm_fold_verb}"$'\t'"${__fm_fold_note}"
      ;;
    "$__fm_fold_resolve"|"$__fm_fold_held")
      _fm_decision_drop "$__fm_fold_open" "$__fm_fold_key" __fm_fold_open
      ;;
  esac
  printf -v "$__fm_fold_var" '%s' "$__fm_fold_open"
}
# Fold the WHOLE status stream into the set of decisions still open. Prints one
# TAB-separated "<key>\t<verb>\t<summary>" line per still-open decision, in
# most-recently-opened-last order; prints nothing when none are open. Reads the
# status file, plus its sibling `.meta` for the task kind the terminal rule needs
# when the caller passes no <kind>; no globals beyond the optional
# FM_CLASSIFY_RESOLVE_VERB override. This is the durable open-set the fleet
# snapshot and any point-in-time consumer must use instead of trusting the last
# status line.
# The scan_open_decisions wrapper below enumerates a whole directory rather than
# a single caller-chosen path, so a status file that is itself a symlink (e.g.
# escaping the state directory) is rejected outright with a plain [ -L ] check
# before any read - a cheap builtin, unlike fm_wake_latest_event's O_NOFOLLOW
# subprocess read, which exists for that function's much narrower payload-driven
# path resolution rather than this directory-local glob.
status_open_decisions() {  # <status-file> [<kind>]
  local f=$1 kind=${2:-} line resolve held open='' verb
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  kind=$(_fm_status_kind "$f" "$kind")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|blocked|done|failed|"$resolve"|"$held")
        _fm_decision_fold_line_into open "$open" "$line" "$resolve" "$held" "$kind"
        ;;
    esac
  done < "$f"
  printf '%s' "$open"
}

# Resolve the log's current declaration at one boundary for crew-state consumers.
# Any decision the fold still holds open wins over unrelated events, and the
# fold's most recently opened record supplies it; a standing declared wait, then
# the latest recognized event, stands when nothing is open.
# Actual run/pane evidence is still reconciled by fm-worker-state.sh.
status_current_line() {  # <status-file> <kind>
  local open key verb note current=''
  open=$(status_open_decisions "$1" "$2")
  while IFS=$'\t' read -r key verb note; do
    case "$verb" in ?*) current="$verb [key=$key]: $note" ;; esac
  done <<EOF
$open
EOF
  [ -n "$current" ] || current=$(status_declared_wait_line "$1")
  [ -n "$current" ] || current=$(last_status_line "$1")
  printf '%s\n' "$current"
}

# Supervisor-owned keys do not mean the worker is waiting for an answer.
status_own_open_decisions() {  # <status-file>
  status_open_decisions "$1" | _fm_open_set_own_rows
}

_fm_open_set_own_rows() {  # stdin: a folded open set
  local line prefix
  while IFS= read -r line || [ -n "$line" ]; do
    for prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT} captain-hold-; do
      case "$line" in "$prefix"*) continue 2 ;; esac
    done
    printf '%s\n' "$line"
  done
}

# The rows status_own_open_decisions prints, folding only the bytes appended
# since the last call. It reads the timed cursor because the untimed one seeds
# the drain's presentation offset.
status_own_open_decisions_incremental() {  # <status-file>
  local open line key rest verb
  if ! open=$(status_open_decisions_incremental "$1" '' timed); then
    status_own_open_decisions "$1"
    return
  fi
  [ -n "$open" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%$'\t'*}; rest=${line#*$'\t'}
    verb=${rest%%$'\t'*}; rest=${rest#*$'\t'}
    printf '%s\t%s\t%s\n' "$key" "$verb" "${rest#*$'\t'}"
  done <<EOF | _fm_open_set_own_rows
$open
EOF
}

# 0 when the fold above still holds at least one decision OPENED by
# `needs-decision` - the status side's own record that a human was asked
# something and has not answered. A `blocked` record is deliberately not this: a
# blocker is an obstacle the crew reported, not an unanswered question, and a
# different action clears it. Whole-file and cursor-free on purpose: this answers
# a point-in-time question for a caller that holds no cursor and must not write
# one, so it reads status_open_decisions rather than the incremental fold.
# An unreadable, missing or symlinked status file folds to nothing and answers 1,
# which is the safe answer for every caller: no evidence, no exception.
# Given a <run-id>, only a decision whose key is exactly `nm-<run-id>-<step>` for
# a non-empty step counts - the key shape the brief mandates for a gate
# escalation - so an unrelated question left open earlier in the same task is
# never read as firstmate being told about THIS run's gate.
status_has_open_needs_decision() {  # <status-file> [<run-id>]
  local run=${2-} open line key verb
  open=$(status_open_decisions "$1")
  [ -n "$open" ] || return 1
  if [ $# -ge 2 ] && [ -z "$run" ]; then return 1; fi
  while IFS= read -r line; do
    key=${line%%$'\t'*}
    verb=${line#*$'\t'}; verb=${verb%%$'\t'*}
    [ "$verb" = needs-decision ] || continue
    [ $# -ge 2 ] || return 0
    case "$key" in "nm-$run-"?*) return 0 ;; esac
  done <<EOF
$open
EOF
  return 1
}

# 0, printing `blocked` or `needs-decision`, when the task's newest status event
# is a line of that verb that the worker wrote and that is still open: its key
# must hold that verb in status_own_open_decisions, so a supervisor-reserved key
# never counts. Only the newest event is read, so any later line ends it - a
# resolved line for any key included - and so does a steering-inbox record the
# worker acknowledged that was written after it (bin/fm-task-inbox-lib.sh owns
# that handled/ layout), which is an answer that arrived without a closing
# resolved line.
status_worker_wait_verb() {  # <status-file>
  local f=$1 last verb key own rec
  last=$(last_status_line "$f")
  [ -n "$last" ] || return 1
  status_line_verb "$last" verb
  case "$verb" in blocked|needs-decision) ;; *) return 1 ;; esac
  key=$(_fm_decision_key "$last") || return 1
  own=$(status_own_open_decisions "$f")
  case "$own" in
    "$key"$'\t'"$verb"$'\t'*|*$'\n'"$key"$'\t'"$verb"$'\t'*) ;;
    *) return 1 ;;
  esac
  for rec in "${f%.status}.inbox/handled"/*.msg; do
    [ "$rec" -nt "$f" ] && return 1
  done
  printf '%s' "$verb"
}

# 0 when <key> has a record in a folded "<key>\t<verb>\t<note>" open set.
_fm_open_set_has() {  # <open-set> <key>
  case "$1" in
    "$2"$'\t'*|*$'\n'"$2"$'\t'*) return 0 ;;
    *) return 1 ;;
  esac
}

# The verb stored for <key> in a folded open set (empty when it has no record).
_fm_open_set_verb() {  # <open-set> <key>
  local line
  while IFS= read -r line; do
    case "$line" in
      "$2"$'\t'*) line=${line#*$'\t'}; printf '%s' "${line%%$'\t'*}"; return 0 ;;
    esac
  done <<EOF
$1
EOF
  return 0
}

# The verb that last moved <key> in a status stream, which is what tells a
# consumer HOW the status side currently reads that key. Prints the opening verb
# (needs-decision or blocked) while the key is still open, the closing verb
# (resolved, or the captain-held durable-transfer verb) once it is closed, and
# nothing at all when no line in the stream ever stated a transition for it.
#
# The distinction between the two closing verbs is the whole point: a
# `captain-held` close is the VERIFIED handoff to a durable captain-held task
# (fm-person-hold.sh complete writes it only after verifying that task), so the
# structured row staying open afterwards is correct. A `resolved` close claims
# the question is settled outright, so a structured row still open behind it is a
# contradiction between the two records - see fm-person-hold.sh's `diverged`.
#
# Semantics are not re-derived here: every candidate line goes through the same
# _fm_decision_fold_line rule the two folds use, and the reported verb is read
# off the transitions that rule produces.
#
# One `grep` pre-selects those candidates so the bash fold below costs the log's
# TRANSITIONS rather than its whole lifetime length - status files are only ever
# appended to, and this runs per open task on every supervision presentation.
# The pre-select deliberately over-includes: it takes any line whose leading word
# could be a fold verb (including the ship/scout terminals, which carry no key
# token), and the fold alone decides which of them really moves the set. A line
# whose leading word is followed by neither whitespace, a colon, nor a bracket
# tag cannot be a transition, because the fold's own declaration guard rejects it.
status_key_closing_verb() {  # <status-file> <key>
  local f=$1 want=$2 line resolve held open='' was verb='' kind event candidates
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  [ -n "$want" ] || return 0
  kind=$(_fm_status_kind "$f")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  candidates=$(grep -E \
    "^[[:space:]]*(needs-decision|blocked|done|failed|$resolve|$held)[[:space:]:[]" \
    "$f") || [ "$?" -eq 1 ] || candidates=$(cat "$f")
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" event
    case "$event:$kind" in
      done:ship|done:scout|failed:ship|failed:scout) ;;
      *)
        case "$event" in
          needs-decision|blocked|"$resolve"|"$held") ;;
          *) continue ;;
        esac
        if [ "$want" != default ]; then
          case "$line" in *"[key=$want]"*) ;; *) continue ;; esac
        fi
        ;;
    esac
    was=0
    _fm_open_set_has "$open" "$want" && was=1
    _fm_decision_fold_line_into open "$open" "$line" "$resolve" "$held" "$kind"
    if [ "$was" = 1 ] && ! _fm_open_set_has "$open" "$want"; then
      verb=$event
    fi
  done <<EOF
$candidates
EOF
  if _fm_open_set_has "$open" "$want"; then
    _fm_open_set_verb "$open" "$want"
    return 0
  fi
  printf '%s' "$verb"
}

# Fleet-wide wrapper around status_open_decisions: scans every task's status
# log under <state> and prefixes each still-open decision with its owning task
# id, so a per-wake or per-session surface can print the consolidated open set
# without re-walking the fold itself. A thin directory scan only - the fold
# above remains the ONE place the open/resolved semantics are decided. Prints
# one "<task>\t<key>\t<verb>\t<note>" line per open decision, in glob (task id)
# order; prints nothing when none are open.
scan_open_decisions() {  # <state>
  local state=$1 f task open line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    open=$(status_open_decisions "$f") || continue
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done
  return 0
}

# --- stalled question/answer backstop ---------------------------------------
#
# Position-deduped spans never re-fire an already-surfaced question, and the
# inbox ladder needs a recorded window. This fold is the time-based twin the
# heartbeat reviews consume instead: an open question with no answer past the
# bound, and a recorded answer its worker never acknowledged. Window-free, so
# every home runs it identically.

status_captain_wait_decision() {
  local rows row
  rows=$(status_open_decisions_incremental "$1" '' timed) || return 1
  while IFS= read -r row; do
    case "$row" in "$2"$'\t'needs-decision$'\t'*|"$2"$'\t'blocked$'\t'*)
      printf '%s\n' "$row"
      return 0 ;;
    esac
  done <<EOF
$rows
EOF
  return 1
}

status_captain_wait_retirable() {
  local note=$1 what owner recheck
  _fm_wait_declaration_fields "$note" what owner recheck
  case "$owner" in
    firstmate|captain) ! status_paused_until "paused: $note" >/dev/null ;;
    *) return 1 ;;
  esac
}

status_captain_wait_load() {
  local state=$1 task=$2 answering=${3:-0} identity_out=${4:-}
  local receipt wanted_ident wanted_hold effective_hold file count
  FM_CAPTAIN_WAIT_KIND='' FM_CAPTAIN_WAIT_KEY='' FM_CAPTAIN_WAIT_DECISION='' FM_CAPTAIN_WAIT_PAUSE=''
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  receipt="$state/$task.captain-wait"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  {
    IFS= read -r FM_CAPTAIN_WAIT_KIND &&
    IFS= read -r wanted_ident &&
    IFS= read -r wanted_hold &&
    IFS= read -r FM_CAPTAIN_WAIT_KEY &&
    IFS= read -r FM_CAPTAIN_WAIT_DECISION &&
    IFS= read -r FM_CAPTAIN_WAIT_PAUSE
  } < "$receipt" || return 1
  case "$FM_CAPTAIN_WAIT_KIND" in bound|unmatched) ;; *) return 1 ;; esac
  file="$state/$task.status"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  [ "$(_fm_open_decisions_file_ident "$file")" = "$wanted_ident" ] || return 1
  effective_hold=$(FM_STATE_OVERRIDE="$state" "$_FM_CLASSIFY_LIB_DIR/fm-person-hold.sh" open "$task" --identity 2>/dev/null) || return 1
  if [ -n "$identity_out" ]; then
    printf -v "$identity_out" '%s:%s' "$wanted_ident" "$wanted_hold"
  fi
  [ "$effective_hold" = "$wanted_hold" ] && return 0
  [ "$answering" = 1 ] || return 1
  count=${wanted_hold##*#}
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#count}" -le 9 ] || return 1
  [ "$effective_hold" = "${wanted_hold%#*}#$((10#$count + 1))" ]
}

status_captain_wait_records_decision() {
  local state=$1 task=$2 key=$3
  [ -n "$key" ] && [ "$FM_CAPTAIN_WAIT_KEY" = "$key" ] \
    && [ -n "$FM_CAPTAIN_WAIT_DECISION" ] \
    && [ "$(status_captain_wait_decision "$state/$task.status" "$key")" = "$FM_CAPTAIN_WAIT_DECISION" ]
}

status_captain_wait_matches() {
  status_captain_wait_load "$1" "$2" && [ "$FM_CAPTAIN_WAIT_KIND" = bound ] \
    && status_captain_wait_records_decision "$1" "$2" "$3"
}

status_captain_wait_internal_decision() {
  status_captain_wait_load "$1" "$2" && status_captain_wait_records_decision "$1" "$2" "$3"
}

status_captain_wait_matches_pause() {
  local state=$1 task=$2 line=$3
  status_captain_wait_load "$state" "$task" || return 1
  [ "$FM_CAPTAIN_WAIT_PAUSE" = "$line" ]
}

status_captain_wait_records_keyed_pause() {
  local state=$1 task=$2 key=$3
  [ "$FM_CAPTAIN_WAIT_KIND" = bound ] && [ "$FM_CAPTAIN_WAIT_KEY" = "$key" ] \
    && [ -n "$FM_CAPTAIN_WAIT_PAUSE" ] \
    && [ "$(status_declared_wait_line "$state/$task.status")" = "$FM_CAPTAIN_WAIT_PAUSE" ]
}

status_captain_wait_matches_latest() {
  local state=$1 task=$2 f="$1/$2.status" line key
  line=$(last_status_line "$f")
  case "$(status_line_verb "$line")" in
    blocked|needs-decision)
      key=$(_fm_decision_key "$line") || return 1
      status_captain_wait_internal_decision "$state" "$task" "$key"
      ;;
    *) return 1 ;;
  esac
}

STALLED_QA_ESCALATE_SECS_DEFAULT=3600

stalled_qa_escalate_secs() {  # bound past which a stall is raised
  local s=${FM_STALLED_QA_ESCALATE_SECS:-$STALLED_QA_ESCALATE_SECS_DEFAULT}
  case "$s" in ''|*[!0-9]*) s=$STALLED_QA_ESCALATE_SECS_DEFAULT ;; esac
  printf '%s' "$s"
}

stalled_qa_marker() {  # <state> <task> <tag> <name> -> marker path for one escalated episode
  local safe
  safe=$(printf '%s--%s' "$2" "$4" | tr '/' '_')
  printf '%s/.stalled-%s-%s' "$1" "$3" "$safe"
}

status_decision_opened_epoch() {  # <status-file> <key> -> epoch of the latest opener, or fail
  local line verb key epoch latest=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    status_line_verb "$line" verb
    case "$verb" in needs-decision|blocked) ;; *) continue ;; esac
    key=$(_fm_decision_key "$line") || continue
    [ "$key" = "$2" ] || continue
    epoch=$(status_line_at_epoch "$line") || continue
    latest=$epoch
  done < "$1"
  [ -n "$latest" ] || return 1
  printf '%s' "$latest"
}

stalled_qa_msg_mtime() {  # <path> -> mtime epoch, or fail
  case "${_FM_CLASSIFY_UNAME_S}" in
    Darwin) stat -f %m "$1" 2>/dev/null ;;
    *) stat -c %Y "$1" 2>/dev/null ;;
  esac
}

stalled_qa_sweep_markers() {  # <state> -> drop markers whose episode ended
  local marker name prefix f dir task key msg open found line
  local okey overb
  for marker in "$1"/.stalled-q-*; do
    [ -e "$marker" ] || continue
    name=${marker##*/}
    found=1
    for f in "$1"/*.status; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      task=$(basename "$f"); task=${task%.status}
      prefix=".stalled-q-$task--"
      case "$name" in "$prefix"*)
        key=${name#"$prefix"}
        open=$(status_own_open_decisions_incremental "$f") || open=
        while IFS=$'\t' read -r okey overb line; do
          [ "$okey" = "$key" ] || continue
          case "$overb" in needs-decision|blocked) found=0 ;; esac
        done <<EOF
$open
EOF
        ;;
      esac
      [ "$found" -eq 0 ] && break
    done
    [ "$found" -eq 0 ] || rm -f "$marker"
  done
  for marker in "$1"/.stalled-a-*; do
    [ -e "$marker" ] || continue
    name=${marker##*/}
    found=1
    for dir in "$1"/*.inbox; do
      [ -d "$dir" ] && [ ! -L "$dir" ] || continue
      task=$(basename "$dir"); task=${task%.inbox}
      prefix=".stalled-a-$task--"
      case "$name" in "$prefix"*)
        msg=${name#"$prefix"}
        [ -f "$dir/$msg" ] && found=0
        ;;
      esac
      [ "$found" -eq 0 ] && break
    done
    [ "$found" -eq 0 ] || rm -f "$marker"
  done
  return 0
}

scan_stalled_qa() {  # <state> [now] -> one TAB-separated line per stall due for escalation
  local state=$1 now=${2:-} bound f task key verb note epoch age open line
  local dir oldest oldest_age oldest_file given_up marker
  [ -n "$now" ] || now=$(date +%s)
  bound=$(stalled_qa_escalate_secs)
  if ! command -v fm_task_inbox_oldest_unhandled >/dev/null 2>&1; then
    # shellcheck source=bin/fm-task-inbox-lib.sh
    . "$_FM_CLASSIFY_LIB_DIR/fm-task-inbox-lib.sh"
  fi
  for f in "$state"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f"); task=${task%.status}
    open=$(status_own_open_decisions_incremental "$f") || continue
    [ -n "$open" ] || continue
    while IFS=$'\t' read -r key verb note; do
      [ -n "$key" ] || continue
      case "$verb" in needs-decision|blocked) ;; *) continue ;; esac
      epoch=$(status_decision_opened_epoch "$f" "$key") || continue
      age=$(( now - epoch ))
      [ "$age" -ge "$bound" ] || continue
      marker=$(stalled_qa_marker "$state" "$task" q "$key")
      [ "$(cat "$marker" 2>/dev/null)" = "$epoch" ] && continue
      status_captain_wait_internal_decision "$state" "$task" "$key" && continue
      [ "${#note}" -le 200 ] || note="${note:0:200}..."
      printf 'question\t%s\t%s\t%s\t%s\t%s\t%s\n' "$task" "$key" "$verb" "$epoch" "$age" "$note"
    done <<EOF
$open
EOF
  done
  for dir in "$state"/*.inbox; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    task=$(basename "$dir"); task=${task%.inbox}
    oldest_file=$(fm_task_inbox_oldest_unhandled "$state" "$task" 2>/dev/null) || continue
    oldest=${oldest_file##*/}
    oldest_age=$(stalled_qa_msg_mtime "$oldest_file") || continue
    age=$(( now - oldest_age ))
    [ "$age" -ge "$bound" ] || continue
    # The ladder owns delivery while it has budget: this record is a stall only
    # once the ladder gave up on it and marked it escalated.
    given_up=$(cat "$dir/.escalated" 2>/dev/null) || continue
    [ "$given_up" = "$oldest" ] || continue
    marker=$(stalled_qa_marker "$state" "$task" a "$oldest")
    [ -e "$marker" ] && continue
    printf 'answer\t%s\t%s\t%s\n' "$task" "$oldest" "$age"
  done
  stalled_qa_sweep_markers "$state"
  return 0
}

stalled_qa_record_escalated() {  # <state> <scan item> -> remember the escalation so it fires once per episode
  local state=$1 item=$2 type task name f4 f5 marker tmp content
  [ -d "$state" ] || return 1
  IFS=$'\t' read -r type task name f4 f5 rest <<EOF
$item
EOF
  case "$type" in
    question) marker=$(stalled_qa_marker "$state" "$task" q "$name"); content=$f5 ;;
    answer) marker=$(stalled_qa_marker "$state" "$task" a "$name"); content=$f4 ;;
    *) return 1 ;;
  esac
  [ -n "$marker" ] && [ -n "$content" ] || return 1
  tmp=$(umask 077; mktemp "$state/.stalled-XXXXXX") || return 1
  printf '%s' "$content" >"$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" || { rm -f "$tmp"; return 1; }
  return 0
}

stalled_qa_item_reason() {  # <scan item> -> the human line both heartbeat reviews raise
  local type task name verb epoch age note msg item=$1
  IFS=$'\t' read -r type task name verb epoch age note <<EOF
$item
EOF
  case "$type" in
    question)
      printf 'worker question unanswered %ss: %s [key=%s] %s: %s' "$age" "$task" "$name" "$verb" "$note" ;;
    answer)
      msg=$name; age=$verb
      printf 'recorded answer undelivered %ss: %s/%s is still unhandled' "$age" "$task" "$msg" ;;
    *) return 1 ;;
  esac
  return 0
}

# --- declared-wait owner and recheck -----------------------------------------

wait_recheck_due_epoch() {  # <recheck> -> epoch the wait falls due; nonzero when unreadable
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9])
      local midnight
      midnight=$(fm_utc_iso_to_epoch "${1}T00:00Z") || return 1
      printf '%s' "$(( midnight + 86400 ))" ;;
    *) fm_utc_iso_to_epoch "$1" ;;
  esac
}

wait_overdue_text() {  # <seconds> -> 1d 9h, 2h 5m or 7m
  local s=$1
  if [ "$s" -ge 86400 ]; then
    printf '%sd %sh' "$(( s / 86400 ))" "$(( s % 86400 / 3600 ))"
  elif [ "$s" -ge 3600 ]; then
    printf '%sh %sm' "$(( s / 3600 ))" "$(( s % 3600 / 60 ))"
  else
    printf '%sm' "$(( s / 60 ))"
  fi
}

# Reserved-prefix locals: bash's dynamic scope would shadow a caller's out-var of the same name.
_fm_wait_declaration_fields() {  # <note> <what-var> <owner-var> <recheck-var>
  local __fm_w_rest=$1 __fm_w_seg __fm_w_what='' __fm_w_owner='' __fm_w_recheck=''
  while :; do
    __fm_w_seg=${__fm_w_rest%%|*}
    __fm_w_seg=${__fm_w_seg#"${__fm_w_seg%%[![:space:]]*}"}
    __fm_w_seg=${__fm_w_seg%"${__fm_w_seg##*[![:space:]]}"}
    case "$__fm_w_seg" in
      owner=*) __fm_w_owner=${__fm_w_seg#owner=} ;;
      recheck=*) __fm_w_recheck=${__fm_w_seg#recheck=} ;;
      ?*) __fm_w_what="${__fm_w_what:+$__fm_w_what | }$__fm_w_seg" ;;
    esac
    case "$__fm_w_rest" in *'|'*) __fm_w_rest=${__fm_w_rest#*|} ;; *) break ;; esac
  done
  __fm_w_owner=${__fm_w_owner#"${__fm_w_owner%%[![:space:]]*}"}
  __fm_w_recheck=${__fm_w_recheck#"${__fm_w_recheck%%[![:space:]]*}"}
  printf -v "$2" '%s' "$__fm_w_what"
  printf -v "$3" '%s' "$__fm_w_owner"
  printf -v "$4" '%s' "$__fm_w_recheck"
}

wait_declaration_marker() {  # <state> <task> <wait> -> marker path for one declared wait
  printf '%s/.wait-flag-%s' "$1" "$(printf '%s--%s' "$2" "$3" | tr '/' '_')"
}

wait_nudge_marker() {  # <state> <task> <wait> -> marker path for one worker nudge
  printf '%s/.wait-nudge-%s' "$1" "$(printf '%s--%s' "$2" "$3" | tr '/' '_')"
}

wait_nudge_name_for_flag() {  # <flag-basename> -> nudge basename
  case "$1" in .wait-flag-*) printf '.wait-nudge-%s' "${1#.wait-flag-}" ;; *) return 1 ;; esac
}

wait_owner_is_agent_side() {  # <owner>
  local word words
  words=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' ' ')
  for word in $words; do
    case "$word" in
      no-mistakes|nomistakes|nm|pipeline|agent|worker|crewmate|self|me|myself) return 0 ;;
    esac
  done
  return 1
}

wait_owner_is_ci() {  # <owner>
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    ci|*' ci'|ci' '*) return 0 ;;
  esac
  return 1
}

wait_recheck_is_bounded() {  # <owner> <note>
  wait_owner_is_agent_side "$1" || return 1
  if wait_owner_is_ci "$1" && [ -n "$(wait_ci_run_id "$2")" ]; then return 1; fi
  return 0
}

wait_agent_recheck_secs() {
  local secs=${FM_PAUSE_AGENT_RECHECK_SECS:-$FM_PAUSE_AGENT_RECHECK_SECS_DEFAULT}
  case "$secs" in ''|0|*[!0-9]*) secs=$FM_PAUSE_AGENT_RECHECK_SECS_DEFAULT ;; esac
  printf '%s' "$secs"
}

# Epoch the scan first saw this exact paused line for <task>, recorded on first sight.
wait_first_seen() {  # <state> <task> <identity> <now>
  local marker sig recorded tmp
  marker=$(wait_declaration_marker "$1" "$2" seen)
  sig=$(printf '%s' "$3" | cksum); sig=${sig%% *}
  recorded=$(cat "$marker" 2>/dev/null) || recorded=
  case "$recorded" in
    "$sig:"*[0-9])
      printf '%s' "${recorded#"$sig:"}"
      return 0
      ;;
  esac
  tmp=$(umask 077; mktemp "$1/.wait-flag-tmp.XXXXXX") || { printf '%s' "$4"; return 0; }
  if printf '%s:%s' "$sig" "$4" >"$tmp" && mv -f "$tmp" "$marker"; then :; else rm -f "$tmp"; fi
  printf '%s' "$4"
}

_fm_wait_declaration_item() {  # <marker> <task> <verb> <note> <identity> <now> [first-seen]
  local marker=$1 task=$2 verb=$3 note=$4 now=$6 seen=${7:-} sig what owner recheck previous raised due='' missing='' bound=''
  sig=$(printf '%s' "$5" | cksum); sig=${sig%% *}
  _fm_wait_declaration_fields "$note" what owner recheck
  [ -n "$what" ] || what='-'
  [ "${#what}" -le 200 ] || what="${what:0:200}..."
  [ -z "$recheck" ] || due=$(wait_recheck_due_epoch "$recheck") || due=
  if [ -z "$owner" ] && [ -z "$due" ]; then missing='owner or recheck date'
  elif [ -z "$owner" ]; then missing=owner
  elif [ -z "$due" ]; then missing='recheck date'
  fi
  if [ -z "$missing" ] && [ "$verb" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]; then
    if wait_owner_is_ci "$owner" && [ -z "$(wait_ci_run_id "$note")" ]; then missing='CI run id'; fi
  fi
  if [ -n "$missing" ]; then
    [ "$(cat "$marker" 2>/dev/null)" = "undated:$sig" ] && return 0
    printf 'undated\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$task" "${marker##*/}" "undated:$sig" "$verb" "$missing" "$what"
    return 0
  fi
  if [ -n "$seen" ] && wait_recheck_is_bounded "$owner" "$note"; then
    bound=$(wait_agent_recheck_secs)
    if [ "$(( seen + bound ))" -lt "$due" ]; then due=$(( seen + bound )); else bound=''; fi
  fi
  # An empty field would collapse into its neighbour when a reader splits on tabs.
  [ -n "$bound" ] || bound=-
  [ "$now" -ge "$due" ] || return 0
  previous=$(cat "$marker" 2>/dev/null) || previous=
  case "$previous" in
    "overdue:$sig:"*)
      raised=${previous##*:}
      case "$raised" in *[!0-9]*|'') raised=0 ;; esac
      [ "$now" -ge "$((raised + 3600))" ] || return 0 ;;
  esac
  printf 'overdue\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$task" "${marker##*/}" "overdue:$sig" "$verb" "$owner" "$recheck" "$(( now - due ))" "$bound" "$what"
}

progress_deadline_item() {
  local marker=$1 task=$2 line=$3 now=$4 note what owner recheck due recorded
  case "$line" in *$'\t'*) return 0 ;; esac
  note=$(status_line_note "$line")
  _fm_wait_declaration_fields "$note" what owner recheck
  case "$owner" in worker|agent|self|me|crewmate|pipeline|no-mistakes) ;; *) return 0 ;; esac
  [ -n "$what" ] || return 0
  recorded=$(cat "$marker" 2>/dev/null) || recorded=
  case "$recorded" in
    *$'\t'"$line")
      due=${recorded%%$'\t'*}
      due=${due#nudged:}
      case "$due" in settled) return 0 ;; ''|*[!0-9]*) ;; *) [ "$now" -ge "$due" ] || return 0 ;; esac ;;
  esac
  due=$(wait_recheck_due_epoch "$recheck") || return 0
  [ "$now" -ge "$due" ] || return 0
  printf 'progress\t%s\t%s\n' "$task" "$note"
}

scan_wait_declarations() {  # <state> [now] -> one TAB-separated line per wait to flag or raise
  local state=$1 now=${2:-} f task line latest paused open key verb note opened marker marker_seen seen nudge live=$'\n'
  [ -n "$now" ] || now=$(date +%s)
  paused=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  for f in "$state"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f"); task=${task%.status}
    latest=$(last_status_line "$f")
    line=$(status_declared_wait_line "$f" "$latest")
    if status_is_paused "$line" && ! status_captain_wait_matches_pause "$state" "$task" "$line"; then
      marker=$(wait_declaration_marker "$state" "$task" "$paused")
      seen=$(wait_first_seen "$state" "$task" "$line" "$now")
      marker_seen=$(wait_declaration_marker "$state" "$task" seen)
      nudge=$(wait_nudge_marker "$state" "$task" "$paused")
      live="$live${marker##*/}"$'\n'"${marker_seen##*/}"$'\n'"${nudge##*/}"$'\n'
      _fm_wait_declaration_item "$marker" "$task" "$paused" \
        "$(status_line_note "$line")" "$line" "$now" "$seen"
    fi
    open=$(status_own_open_decisions_incremental "$f") || open=
    case "$latest" in
      working*'|'*owner=*'|'*recheck=*)
        if [ -z "$open" ] && [ "$(status_line_verb "$latest")" = working ]; then
          marker=$(wait_declaration_marker "$state" "$task" progress)
          live="$live${marker##*/}"$'\n'
          progress_deadline_item "$marker" "$task" "$latest" "$now"
        fi ;;
    esac
    while IFS=$'\t' read -r key verb note; do
      [ "$verb" = blocked ] || continue
      status_captain_wait_internal_decision "$state" "$task" "$key" && continue
      opened=$(status_decision_opened_epoch "$f" "$key") || opened=
      marker=$(wait_declaration_marker "$state" "$task" "blocked-$key")
      live="$live${marker##*/}"$'\n'
      _fm_wait_declaration_item "$marker" "$task" blocked "$note" \
        "$key"$'\t'"$opened"$'\t'"$note" "$now"
    done <<EOF
$open
EOF
  done
  for marker in "$state"/.wait-flag-*; do
    [ -e "$marker" ] || continue
    case "$live" in *$'\n'"${marker##*/}"$'\n'*) ;; *) rm -f "$marker" ;; esac
  done
  for marker in "$state"/.wait-nudge-*; do
    [ -e "$marker" ] || continue
    case "$live" in *$'\n'"${marker##*/}"$'\n'*) ;; *) rm -f "$marker" ;; esac
  done
  return 0
}

wait_declaration_record_raised() {
  local state=$1 type task name sig rest tmp now=${3:-$(date +%s)}
  [ -d "$state" ] || return 1
  IFS=$'\t' read -r type task name sig rest <<EOF
$2
EOF
  case "$name" in .wait-flag-*) ;; *) return 1 ;; esac
  case "$name" in */*) return 1 ;; esac
  [ -n "$sig" ] || return 1
  tmp=$(umask 077; mktemp "$state/.wait-flag-tmp.XXXXXX") || return 1
  if [ "$type" = overdue ]; then sig="$sig:$now"; fi
  printf '%s' "$sig" >"$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$state/$name" || { rm -f "$tmp"; return 1; }
}

wait_ci_run_id() {
  local line=$1
  if [[ $line =~ ci_run=([0-9]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ $line =~ [Cc][Ii][[:space:]]+run[[:space:]]*[:#=]?[[:space:]]*#?([0-9]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ $line =~ https://github\.com/[^/[:space:]]+/[^/[:space:]]+/actions/runs/([0-9]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

wait_ci_repository() {
  local meta=$1 project url
  project=$(sed -n 's/^project=//p' "$meta" | tail -1)
  [ -n "$project" ] || return 1
  url=$(git -C "$project" remote get-url origin 2>/dev/null) || return 1
  url=${url%/}; url=${url%.git}
  case "$url" in
    https://github.com/*) url=${url#https://github.com/} ;;
    git@github.com:*) url=${url#git@github.com:} ;;
    ssh://git@github.com/*) url=${url#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  [[ $url =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s' "$url"
}

wait_ci_task_repository() {
  local state=$1 task=$2 meta="$1/$2.meta" route repo
  if [ -z "$(sed -n 's/^remote_host=//p' "$meta" | tail -1)" ]; then
    wait_ci_repository "$meta"
    return
  fi
  route=$(sed -n 's/^remote_route=//p' "$meta" | tail -1)
  [ -n "$route" ] || return 1
  repo=$(fm_run_timed 15 "$_FM_CLASSIFY_LIB_DIR/fm-on.sh" "$route" fm-remote-worker-control.sh ci-repository "$task") || return 1
  [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s' "$repo"
}

wait_ci_answered() {  # <state> <key> <declaration-sum>
  local recorded
  [ -e "$1/.wait-ci-$2" ] || return 1
  recorded=$(cat "$1/.wait-ci-$2" 2>/dev/null)
  [ -z "$recorded" ] || [ "$recorded" = "$3" ]
}

scan_wait_ci_completions() {
  local state=$1 f task line run repo key sum response conclusion attempt
  command -v gh-axi >/dev/null 2>&1 || return 0
  for f in "$state"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    task=${f##*/}; task=${task%.status}
    line=$(status_declared_wait_line "$f")
    status_is_paused "$line" || continue
    run=$(wait_ci_run_id "$line")
    [ -n "$run" ] || continue
    repo=$(wait_ci_task_repository "$state" "$task" 2>/dev/null) || continue
    key=$(printf '%s' "$repo/$run" | cksum); key=${key%% *}
    sum=$(printf '%s' "$line" | cksum); sum=${sum%% *}
    wait_ci_answered "$state" "$key" "$sum" && continue
    response=$(fm_run_timed 5 gh-axi api "repos/$repo/actions/runs/$run" --jq .status 2>/dev/null) || continue
    printf '%s\n' "$response" | grep -Eq '^[[:space:]]*body: "?completed"?[[:space:]]*$' || continue
    response=$(fm_run_timed 5 gh-axi api "repos/$repo/actions/runs/$run" --jq .conclusion 2>/dev/null) || continue
    conclusion=$(printf '%s\n' "$response" | sed -n 's/^[[:space:]]*body: "\{0,1\}\([a-z_]*\)"\{0,1\}[[:space:]]*$/\1/p')
    case "$conclusion" in success|failure|cancelled|timed_out|action_required|neutral|skipped|stale|startup_failure) ;; *) continue ;; esac
    response=$(fm_run_timed 5 gh-axi api "repos/$repo/actions/runs/$run" --jq .run_attempt 2>/dev/null) || continue
    attempt=$(printf '%s\n' "$response" | sed -n 's/^[[:space:]]*\(body: \)\{0,1\}"\{0,1\}\([0-9]\{1,\}\)"\{0,1\}[[:space:]]*$/\2/p')
    [ -n "$attempt" ] || continue
    [ "$(status_declared_wait_line "$f")" = "$line" ] || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$task" "$repo" "$run" "$key" "$conclusion" "$sum" "$attempt"
  done
}

wait_ci_pr_grace_secs() {  # -> seconds a CI wait stands before missing runs end it
  local secs=${FM_WAIT_CI_PR_GRACE_SECS:-300}
  case "$secs" in ''|*[!0-9]*) secs=300 ;; esac
  if [ "$secs" -lt 60 ]; then secs=60; fi
  if [ "$secs" -gt 3600 ]; then secs=3600; fi
  printf '%s' "$secs"
}

wait_ci_line_pr_url() {  # <paused line> -> first https://<host>/<owner>/<repo>/pull/<n> URL
  local line=$1 token
  token=$(printf '%s' "$line" | grep -oE 'https://[^[:space:]]+/pull/[0-9]+' | head -n 1) || token=
  token=$(printf '%s' "$token" | sed "s/[).,;:'\">]*$//") || return 1
  case "$token" in https://*/pull/[0-9]*) ;; *) return 1 ;; esac
  printf '%s' "$token"
}

wait_ci_task_branch() {  # <state> <task> -> ship branch from task metadata
  local branch
  branch=$(sed -n 's/^branch=//p' "$1/$2.meta" 2>/dev/null | tail -1) || return 1
  [ -n "$branch" ] || return 1
  printf '%s' "$branch"
}

wait_ci_task_pr_url() {  # <state> <task> <paused line> -> PR URL from the line, else recorded pr=
  local state=$1 task=$2 line=$3 url
  if url=$(wait_ci_line_pr_url "$line"); then printf '%s' "$url"; return 0; fi
  url=$(sed -n 's/^pr=//p' "$state/$task.meta" 2>/dev/null | tail -1) || url=
  case "$url" in *'/pull/'*) printf '%s' "$url"; return 0 ;; esac
  return 1
}

wait_ci_pr_answered() {  # <state> <key> <row-sum>
  local recorded
  [ -e "$1/.wait-ci-pr-$2" ] || return 1
  recorded=$(cat "$1/.wait-ci-pr-$2" 2>/dev/null)
  [ -z "$recorded" ] || [ "$recorded" = "$3" ]
}

wait_ci_pr_host() {  # <pr url> -> https host
  printf '%s' "$1" | sed -n 's#^https://\([^/]*\)/.*#\1#p'
}

wait_ci_blocked_message() {  # <kind> <repo> <pr> <head> <base> [lower] -> worker steer text
  local kind=$1 repo=$2 pr=$3 head=$4 base=$5 lower=${6:-}
  case "$kind" in
    conflict)
      printf 'PR #%s in %s is CONFLICTING with base %s, so GitHub creates no pull_request runs for head %s. Rebase onto origin/%s and push, then wait on the new CI run.' "$pr" "$repo" "$base" "$head" "$base"
      ;;
    no-runs)
      printf 'No CI runs exist for head %s on PR #%s in %s, so there is nothing to wait on. Rebase onto origin/%s and push, then wait on the new CI run. If CI should run on this head, check that pull_request workflows are enabled for the branch.' "$head" "$pr" "$repo" "$base"
      ;;
    stack)
      printf 'PR #%s in %s waits on stacked PR #%s, which is CONFLICTING with base %s, so its CI cannot run. Rebase onto origin/%s and push, starting with #%s, then wait on the new CI runs.' "$pr" "$repo" "$lower" "$base" "$base" "$lower"
      ;;
    *) return 1 ;;
  esac
}

wait_ci_blocked_reason() {  # <kind> <task> <repo> <pr> <head> <base> [lower] -> wake text
  local kind=$1 task=$2 repo=$3 pr=$4 head=$5 base=$6 lower=${7:-}
  case "$kind" in
    conflict)
      printf 'check: wait-ci: %s PR #%s in %s is CONFLICTING with %s; Rebase onto origin/%s and push' "$task" "$pr" "$repo" "$base" "$base"
      ;;
    no-runs)
      printf 'check: wait-ci: %s PR #%s in %s has no CI runs for its head; Rebase onto origin/%s and push' "$task" "$pr" "$repo" "$base"
      ;;
    stack)
      printf 'check: wait-ci: %s PR #%s in %s waits on stacked CONFLICTING PR #%s; Rebase onto origin/%s and push, starting with #%s' "$task" "$pr" "$repo" "$lower" "$base" "$lower"
      ;;
    *) return 1 ;;
  esac
}

scan_wait_ci_pr_blocked() {  # <state> [now] -> TAB rows for CI waits whose PR blocks CI
  local state=$1 now=${2:-} f task line note what owner recheck repo branch url num st mergeable mstate head href base
  local view list resp count first age grace key sum kind extra rows conflicts cur lower lower_base n host
  [ -n "$state" ] || return 0
  [ -n "$now" ] || now=$(date +%s)
  command -v gh >/dev/null 2>&1 || return 0
  command -v gh-axi >/dev/null 2>&1 || return 0
  grace=$(wait_ci_pr_grace_secs)
  rows=
  conflicts=
  for f in "$state"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    task=${f##*/}; task=${task%.status}
    line=$(status_declared_wait_line "$f")
    status_is_paused "$line" || continue
    note=$(status_line_note "$line") || continue
    _fm_wait_declaration_fields "$note" what owner recheck
    wait_owner_is_ci "$owner" || continue
    repo=$(wait_ci_task_repository "$state" "$task" 2>/dev/null) || continue
    url=
    if ! url=$(wait_ci_task_pr_url "$state" "$task" "$line"); then
      branch=$(wait_ci_task_branch "$state" "$task") || continue
      list=$(fm_run_timed 10 gh pr list --head "$branch" --repo "$repo" --json number,url --limit 1 \
        -q '.[0] | "\(.number)\t\(.url // "")"' 2>/dev/null) || continue
      [ -n "$list" ] || continue
      IFS=$'\t' read -r num url <<EOF
$list
EOF
      case "$num" in ''|*[!0-9]*) continue ;; esac
      case "$url" in *'/pull/'*) ;; *) continue ;; esac
    fi
    host=$(wait_ci_pr_host "$url") || host=
    case "$host" in ''|github.com) host= ;; esac
    if [ -n "$host" ]; then
      view=$(fm_run_timed 10 env "GH_HOST=$host" gh pr view "$url" --json number,state,mergeable,mergeStateStatus,headRefOid,headRefName,baseRefName \
        -q '[.number, .state, (.mergeable // ""), (.mergeStateStatus // ""), (.headRefOid // ""), (.headRefName // ""), (.baseRefName // "")] | map(tostring) | join("\t")' 2>/dev/null) || continue
    else
      view=$(fm_run_timed 10 gh pr view "$url" --json number,state,mergeable,mergeStateStatus,headRefOid,headRefName,baseRefName \
        -q '[.number, .state, (.mergeable // ""), (.mergeStateStatus // ""), (.headRefOid // ""), (.headRefName // ""), (.baseRefName // "")] | map(tostring) | join("\t")' 2>/dev/null) || continue
    fi
    [ -n "$view" ] || continue
    IFS=$'\t' read -r num st mergeable mstate head href base <<EOF
$view
EOF
    case "$num" in ''|*[!0-9]*) continue ;; esac
    [ "$st" = OPEN ] || continue
    case "$head" in ''|*[!0-9a-f]*) continue ;; esac
    [ -n "$href" ] || continue
    [ -n "$base" ] || continue
    if [ "$mergeable" = CONFLICTING ] || [ "$mstate" = DIRTY ]; then
      kind=conflict
    else
      first=$(wait_first_seen "$state" "$task" "$line" "$now") || first=$now
      case "$first" in ''|*[!0-9]*) first=$now ;; esac
      age=$((now - first))
      if [ "$age" -lt "$grace" ]; then continue; fi
      if [ -n "$host" ]; then
        resp=$(fm_run_timed 5 env "GH_HOST=$host" gh-axi api "repos/$repo/actions/runs?head_sha=$head&per_page=1" --jq .total_count 2>/dev/null) || continue
      else
        resp=$(fm_run_timed 5 gh-axi api "repos/$repo/actions/runs?head_sha=$head&per_page=1" --jq .total_count 2>/dev/null) || continue
      fi
      count=$(printf '%s\n' "$resp" | sed -n 's/^[[:space:]]*body:[[:space:]]*"\{0,1\}\([0-9]\{1,\}\)"\{0,1\}[[:space:]]*$/\1/p')
      [ -n "$count" ] || continue
      [ "$count" = 0 ] || continue
      kind=no-runs
    fi
    [ "$(status_declared_wait_line "$f")" = "$line" ] || continue
    key=$(printf '%s' "$repo#$num" | cksum); key=${key%% *}
    rows=$(printf '%s%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rows" "$task" "$repo" "$num" "$kind" "$head" "$base" "$key")
    if [ "$kind" = conflict ]; then
      conflicts=$(printf '%s%s\t%s\t%s\n' "$conflicts" "$href" "$num" "$base")
    fi
  done
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r task repo num kind head base key; do
    [ -n "$task" ] && [ -n "$repo" ] && [ -n "$num" ] && [ -n "$kind" ] && [ -n "$head" ] && [ -n "$base" ] && [ -n "$key" ] || continue
    extra=
    if [ "$kind" = no-runs ] && [ -n "$conflicts" ]; then
      cur=$base
      n=0
      while [ "$n" -lt 10 ] && [ -n "$cur" ]; do
        lower=$(printf '%s' "$conflicts" | awk -F'\t' -v want="$cur" '$1 == want { print $2; exit }')
        if [ -n "$lower" ]; then
          lower_base=$(printf '%s' "$conflicts" | awk -F'\t' -v want="$cur" '$1 == want { print $3; exit }')
          kind=stack
          extra=$lower
          base=$lower_base
          break
        fi
        cur=$(printf '%s\n' "$rows" | awk -F'\t' -v want="$cur" '$5 == want { print $6; exit }')
        n=$((n + 1))
      done
      [ -n "$base" ] || continue
    fi
    sum=$(printf '%s' "$task|$repo|$num|$kind|$head|$base|$extra" | cksum); sum=${sum%% *}
    wait_ci_pr_answered "$state" "$key" "$sum" && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$task" "$repo" "$num" "$kind" "$head" "$base" "$key" "$sum" "$extra"
  done <<EOF
$rows
EOF
}

wait_declaration_item_bounded_task() {  # <scan item> -> task; 0 when the agent recheck bound raised it
  local type task name sig verb f6 f7 f8 f9 rest
  IFS=$'\t' read -r type task name sig verb f6 f7 f8 f9 rest <<EOF
$1
EOF
  [ "$type" = overdue ] && [ -n "$f9" ] && [ "$f9" != - ] || return 1
  printf '%s' "$task"
}

wait_declaration_item_reason() {  # <scan item> -> the human line both supervisors raise
  local type task name sig verb f6 f7 f8 f9 f10
  IFS=$'\t' read -r type task name sig verb f6 f7 f8 f9 f10 <<EOF
$1
EOF
  case "$type" in
    undated) printf 'wait names no %s: %s %s: %s' "$f6" "$task" "$verb" "$f7" ;;
    overdue)
      if [ "$f9" != - ]; then
        printf 'wait overdue: %s %s waiting on %s, still standing %s after first seen, past the %s limit for a no-mistakes, pipeline or agent wait (declared recheck %s): %s' \
          "$task" "$verb" "$f6" "$(wait_overdue_text "$(( f9 + f8 ))")" "$(wait_overdue_text "$f9")" "$f7" "$f10"
      else
        printf 'wait overdue: %s %s waiting on %s, recheck %s passed %s ago: %s' \
          "$task" "$verb" "$f6" "$f7" "$(wait_overdue_text "$f8")" "$f10"
      fi
      ;;
    *) return 1 ;;
  esac
}

# --- incremental (cursor-backed) open-decisions fold ------------------------
#
# status_open_decisions above re-reads and re-folds a status file's ENTIRE
# lifetime on every call, so its cost grows with total log size. A per-drain
# fleet-wide scan using that whole-file function would pay that cost for every
# task on every wake, which grows unbounded as tasks run longer and accumulate
# status history. status_open_decisions_incremental and scan_open_decisions_incremental
# below are the bounded-cost siblings used for that per-drain path: each call
# reads only the bytes appended to a status file since its own last call (a
# persisted per-file byte cursor) and folds just those new lines into a
# persisted running open-set, via the exact same _fm_decision_fold_line rule
# status_open_decisions uses - so the two strategies can never disagree on what
# is open. Cost is bounded by NEW appends since the last drain, not by the
# status file's total lifetime size.
#
# Correctness invariant (unchanged from the whole-file fold): cursor advancement,
# age, and being buried under later appends never drop an open decision - the
# persisted open-set carries every still-open key forward across calls regardless
# of how much new unrelated log content has since been folded in. Only a line the
# shared fold rule retires removes one.
#
# The cursor format is `version` (FM_OPEN_DECISIONS_FOLD_VERSION plus the task
# kind, as `<n>:<kind>`), `offset`, `ident`, then the folded open set.
# The optional timed view uses a separate `.timed` cursor and adds `:timed`
# to the version; status_open_decisions_incremental owns its row format.
# FM_OPEN_DECISIONS_FOLD_VERSION must be bumped whenever
# _fm_decision_fold_line semantics change, so persisted state from an older
# interpretation is discarded and rebuilt from byte 0; the kind suffix does the
# same when a task kind changes, because kind changes the fold below.
#
# Cursor invalidation is deliberately minimal, matching how status files are
# ACTUALLY used in this repo: every one is created once (`>`) and only ever
# appended to (`>>`) - never replaced, renamed, or rewritten in place. So the
# ways a cursor can go stale are a fold-version mismatch, a shrink (truncated),
# or the file at this path being a different file than before
# (replaced/rotated/recreated), which a changed device+inode makes an O(1) check
# via a single `stat` call - no content hashing, no re-reading the consumed
# prefix. Any signal falls back to a full re-fold of the whole current file from
# byte 0 - byte for byte what status_open_decisions itself would compute - and
# rewrites the cursor from that clean baseline. A same-inode, same-size,
# in-place byte edit is NOT detected; that is a deliberately accepted gap
# because no code path in this repo ever does that to a status file.
#
# The other real failure mode is OUR OWN read failing (a stat/wc/tail I/O
# error), not a malformed writer: every such read here is checked, and on
# failure this reports the already-trusted persisted set unchanged rather than
# risking a silent invalidation that would wipe it - never a bare "empty" as if
# nothing were open.
#
# Not a pure status-file read: this writes/rewrites the sibling cursor file as a
# side effect (state/.<task>.open-decisions-cursor), the library's second
# documented exception to the pure-read rule after crew_absorb_class. The write
# is atomic (temp file + rename), so a crash between calls leaves either the
# prior cursor or the new one, never a partial one. bin/fm-wake-drain.sh calls
# this only after releasing the wake-queue lock, so a hypothetical race between
# two overlapping drains can at worst redo a little folding work twice - never
# drop an open decision - because a losing writer's offset can only ever be
# equal to or behind an already-recorded byte position, and the next call
# re-derives from whatever offset actually landed on disk.
_fm_open_decisions_cursor_path() {  # <status-file>
  local f=$1 dir base
  dir=$(dirname "$f")
  base=$(basename "$f")
  printf '%s/.%s.open-decisions-cursor' "$dir" "${base%.status}"
}

# A cursor is valid only under the grammar that folded it.
FM_OPEN_DECISIONS_FOLD_VERSION=10

# Portable device:inode identity for the rotation/recreation check below.
_fm_open_decisions_file_ident() {  # <file> -> strongest available identity
  local f=$1 epoch birth ident
  if [ -n "${FM_STATUS_IDENTITY_READER:-}" ]; then
    "$FM_STATUS_IDENTITY_READER" "$f"
    return
  fi
  _fm_status_stat_fields "$f" || return 1
  printf '%s' "$_FM_STAT_IDENTITY"
}

# One stat exec sets _FM_STAT_IDENTITY and _FM_STAT_SIZE for <file>, because
# the drain reads identity and size of every status file several times and
# each exec is slow on a loaded host.
_fm_status_stat_fields() {  # <file>
  local out dev_ino epoch birth rest
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    out=$(LC_ALL=C /usr/bin/stat -f '%d:%i%t%z%t%B%t%FB' "$1" 2>/dev/null) || return 1
  else
    out=$(LC_ALL=C stat -c $'%d:%i\t%s\t%W\t%w' "$1" 2>/dev/null) || return 1
  fi
  dev_ino=${out%%$'\t'*}; rest=${out#*$'\t'}
  _FM_STAT_SIZE=${rest%%$'\t'*}; rest=${rest#*$'\t'}
  epoch=${rest%%$'\t'*}; birth=${rest#*$'\t'}
  [ "$epoch" != 0 ] || birth=''
  case "$dev_ino$birth" in *$'\t'*|*$'\n'*|'') return 1 ;; esac
  if [ -n "$birth" ]; then
    _FM_STAT_IDENTITY="strong:$dev_ino:$birth"
  else
    _FM_STAT_IDENTITY="weak:$dev_ino"
  fi
}

# Set _FM_STAT_IDENTITY and _FM_STAT_SIZE for one status file with one stat
# exec. Injected test readers are honored, identity first and size second.
_fm_status_read_ident_size() {  # <status-file>
  if [ -n "${FM_STATUS_IDENTITY_READER:-}" ] || [ -n "${FM_STATUS_SIZE_READER:-}" ]; then
    _FM_STAT_IDENTITY=$(_fm_open_decisions_file_ident "$1") || return 1
    _FM_STAT_SIZE=$(_fm_status_file_size "$1") || return 1
    return 0
  fi
  _fm_status_stat_fields "$1"
}

_fm_status_file_size() {  # <status-file>
  local f=$1
  if [ -n "${FM_STATUS_SIZE_READER:-}" ]; then
    "$FM_STATUS_SIZE_READER" "$f"
    return
  fi
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    LC_ALL=C /usr/bin/stat -f '%z' "$f" 2>/dev/null
  else
    LC_ALL=C stat -c '%s' "$f" 2>/dev/null
  fi
}

_fm_status_file_mtime() {  # <status-file>
  local f=$1
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    LC_ALL=C /usr/bin/stat -f '%m' "$f" 2>/dev/null
  else
    LC_ALL=C stat -c '%Y' "$f" 2>/dev/null
  fi
}

# Private scratch path for a one-shot span read, alongside the status file the
# same way the cursor above is, and PID-scoped so concurrent readers of one log
# (the watcher and the away-mode daemon both classify the same stream) never
# truncate each other's chunk.
_fm_status_span_scratch() {  # <status-file>
  printf '%s.span.%s' "$(_fm_open_decisions_cursor_path "$1")" "$$"
}

_fm_status_read_span() {  # <status-file> <start-offset> <byte-length>
  local f=$1 start=$2 length=$3
  if [ -n "${FM_STATUS_SPAN_READER:-}" ]; then
    "$FM_STATUS_SPAN_READER" "$f" "$start" "$length"
    return
  fi
  perl -MFcntl=:DEFAULT -e '
    my ($path, $start, $length) = @ARGV;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    sysseek($file, $start, 0) == $start or exit 1;
    while ($length > 0) {
      my $want = $length > 65536 ? 65536 : $length;
      my $read = sysread($file, my $chunk, $want);
      defined($read) && $read > 0 or exit 1;
      print $chunk or exit 1;
      $length -= $read;
    }
  ' "$f" "$start" "$length"
}

status_open_decisions_incremental() {  # <status-file> [<captured-end-offset>] [timed]
  local f=$1 captured_end=${2:-} cf offset ident open='' trusted_open='' cursor_data first rest offset_line ident_line
  local version='' size actual_size cur_ident resolve held chunk_file chunk_size line cursor_dirty=0
  local target_cursor kind fold_version timed=${3:-}
  case "$timed" in ''|timed) ;; *) return 2 ;; esac
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  kind=$(_fm_status_kind "$f")
  fold_version="$FM_OPEN_DECISIONS_FOLD_VERSION:$kind"
  cf=$(_fm_open_decisions_cursor_path "$f")
  # A separate cursor keeps the ordinary presentation view byte-compatible.
  # Timed rows are <key> TAB <verb> TAB <epoch-or-unknown> TAB <note>.
  if [ "$timed" = timed ]; then cf="$cf.timed"; fold_version="$fold_version:timed"; fi
  offset=0
  ident=''
  if [ -f "$cf" ] && [ -r "$cf" ] && [ ! -L "$cf" ]; then
    cursor_data=$(LC_ALL=C command cat "$cf" 2>/dev/null) || cursor_data=''
  fi
  if [ -n "${cursor_data:-}" ]; then
      first=${cursor_data%%$'\n'*}
      case "$first" in
        version=*)
          version=${first#version=}
          [ "$version" = "$fold_version" ] || version=''
          rest=${cursor_data#*$'\n'}
          offset_line=${rest%%$'\n'*}
          case "$offset_line" in
            offset=*) offset=${offset_line#offset=} ;;
            *) offset=0; version='' ;;
          esac
          case "$offset" in
            ''|*[!0-9]*) offset=0; version='' ;;
            *)
              case "$rest" in
                *$'\n'*)
                  rest=${rest#*$'\n'}
                  ident_line=${rest%%$'\n'*}
                  case "$ident_line" in
                    ident=*)
                      ident=${ident_line#ident=}
                      case "$rest" in
                        *$'\n'*) open=${rest#*$'\n'} ;;
                      esac
                      if [ -n "$version" ] && [ -n "$ident" ]; then trusted_open=$open; fi
                      ;;
                    *) offset=0; version='' ;;
                  esac
                  ;;
                *) offset=0; version='' ;;
              esac
              ;;
          esac
          ;;
      esac
  fi

  # A stat/size-read failure is a genuine I/O error, not "the file is empty" -
  # report the already-trusted persisted set unchanged rather than risking a
  # silent invalidation that would wipe it.
  _fm_status_read_ident_size "$f" || { printf '%s' "$trusted_open"; return 0; }
  cur_ident=$_FM_STAT_IDENTITY actual_size=$_FM_STAT_SIZE
  [ -n "$cur_ident" ] || { printf '%s' "$trusted_open"; return 0; }
  actual_size=${actual_size//[[:space:]]/}
  case "$actual_size" in ''|*[!0-9]*) printf '%s' "$trusted_open"; return 0 ;; esac
  if [ -n "$captured_end" ]; then
    case "$captured_end" in
      ''|*[!0-9]*) printf '%s' "$trusted_open"; return 0 ;;
    esac
    [ "$captured_end" -le "$actual_size" ] || { printf '%s' "$trusted_open"; return 0; }
    size=$captured_end
  else
    size=$actual_size
  fi

  if [ -z "$version" ] || [ -z "$ident" ] || [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$actual_size" ]; then
    offset=0
    open=''
    trusted_open=''
    cursor_dirty=1
  fi

  if [ "$offset" -lt "$size" ]; then
    chunk_file="$cf.read.$$"
    _fm_status_read_span "$f" "$offset" "$((size - offset))" > "$chunk_file" 2>/dev/null \
      || { rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0; }
    chunk_size=$(LC_ALL=C wc -c < "$chunk_file" 2>/dev/null) \
      || { rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0; }
    chunk_size=${chunk_size//[[:space:]]/}
    case "$chunk_size" in
      ''|*[!0-9]*) rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0 ;;
    esac
    # Test-only observability seam (off by default, no production behavior
    # change): when set, records exactly how many bytes THIS call folded, so a
    # test can assert the incremental path stays bounded by new appends rather
    # than re-reading the whole file, without relying on timing or source text.
    [ -n "${FM_OPEN_DECISIONS_READ_PROBE:-}" ] \
      && printf '%s\t%s\n' "$f" "$chunk_size" >> "$FM_OPEN_DECISIONS_READ_PROBE"
    resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
    held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
    while IFS= read -r line || [ -n "$line" ]; do
      _fm_decision_fold_line_into open "$open" "$line" "$resolve" "$held" "$kind" "$timed"
    done < "$chunk_file"
    rm -f "$chunk_file"
    offset=$size
    cursor_dirty=1
  fi
  if [ "$cursor_dirty" -eq 1 ]; then
    target_cursor="$cf.tmp.$$"
    {
      printf 'version=%s\n' "$fold_version"
      printf 'offset=%s\n' "$offset"
      printf 'ident=%s\n' "$cur_ident"
      if [ -n "$open" ]; then printf '%s' "$open"; fi
    } > "$target_cursor" || return 1
    mv -f "$target_cursor" "$cf" || return 1
  fi
  printf '%s' "$open"
}

# Prints exactly what `status_open_decisions <copy> <kind>` prints.
# Precondition: <cursor-copy> is the live log's open-decisions cursor, read
# while the live log had identity <ident> both before and after <copy> was
# taken from it. Never writes the cursor.
status_open_decisions_from_cursor() {  # <copy> <kind> <cursor-copy> <ident>
  local f=$1 kind=$2 open
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  kind=$(_fm_status_kind "$f" "$kind")
  if open=$(_fm_open_decisions_resume_cursor "$f" "$kind" "$3" "$4"); then
    printf '%s' "$open"
  else
    status_open_decisions "$f" "$kind"
  fi
}

# Folds <copy> onward from the cursor's offset, or returns 1 having printed
# nothing when the cursor cannot vouch for the copy's first <offset> bytes. The
# log is append-only, so a cursor for the copy's identity whose offset fits in
# the copy and ends a line has folded exactly those bytes. The cursor records
# no verb overrides, so an override makes it untrusted.
_fm_open_decisions_resume_cursor() {  # <copy> <kind> <cursor-copy> <ident>
  local f=$1 kind=$2 cursor=$3 ident=$4 data rest offset open='' size span line verb resolve held
  [ -z "${FM_CLASSIFY_RESOLVE_VERB:-}${FM_CLASSIFY_CAPTAIN_HELD_VERB:-}" ] && [ -n "$ident" ] || return 1
  [ -f "$cursor" ] && data=$(LC_ALL=C command cat "$cursor" 2>/dev/null) || return 1
  case "$data" in "version=$FM_OPEN_DECISIONS_FOLD_VERSION:$kind"$'\n'offset=*$'\n'*) ;; *) return 1 ;; esac
  rest=${data#*$'\n'}
  offset=${rest%%$'\n'*}
  offset=${offset#offset=}
  rest=${rest#*$'\n'}
  [ "${rest%%$'\n'*}" = "ident=$ident" ] || return 1
  case "$rest" in *$'\n'*) open=${rest#*$'\n'} ;; esac
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$offset:$size" in *[!0-9:]*|:*|*:|0:*) return 1 ;; esac
  [ "$offset" -le "$size" ] || return 1
  # The sentinel keeps command substitution from stripping the span's newlines.
  span=$(_fm_status_read_span "$f" "$((offset - 1))" "$((size - offset + 1))" && printf x) || return 1
  case "$span" in $'\n'*x) ;; *) return 1 ;; esac
  span=${span#$'\n'}
  span=${span%x}
  resolve=$FM_CLASSIFY_RESOLVE_VERB_DEFAULT
  held=$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|blocked|done|failed|"$resolve"|"$held")
        _fm_decision_fold_line_into open "$open" "$line" "$resolve" "$held" "$kind"
        ;;
    esac
  done <<EOF
$span
EOF
  printf '%s' "$open"
}

# Incremental sibling of scan_open_decisions: same fleet-wide directory walk and
# output shape ("<task>\t<key>\t<verb>\t<note>" per open decision), but folds
# each task's status log through status_open_decisions_incremental instead of
# the whole-file status_open_decisions, so a fleet-wide per-drain scan stays
# bounded by new appends rather than total lifetime log size across every task.
scan_open_decisions_incremental() {  # <state>
  local state=$1 f task open line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    open=$(status_open_decisions_incremental "$f") || continue
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done
  return 0
}

status_presentation_snapshot() {  # <state>
  local state=$1 f task size ident
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    size=$(_fm_status_file_size "$f") || return 1
    size=${size//[[:space:]]/}
    ident=$(_fm_open_decisions_file_ident "$f") || return 1
    case "$size" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$ident" ] || return 1
    printf '%s\t%s\t%s\n' "$task" "$size" "$ident" || return 1
  done
}

# Read the latest non-blank event through one captured presentation endpoint.
# This is the bounded latest-event owner for fleet-wide backstops: at most the
# final 64 KiB is inspected, and a file that changes during the read is deferred
# to the next snapshot instead of combining a line from one state with the mtime
# from another. The status log is append-only and ordinary event lines are far
# below this bound. A pathological latest line that crosses the fixed bound is
# intentionally unclassifiable and omitted: bounded memory and never presenting
# a possibly routine line as person-facing take precedence on that edge.
FM_STATUS_SNAPSHOT_EVENT_LINE=
FM_STATUS_SNAPSHOT_EVENT_MTIME=
FM_STATUS_SNAPSHOT_EVENT_ENDPOINT=
# shellcheck disable=SC2034 # Output globals are consumed by sourcing drain scripts.
status_snapshot_latest_event() {  # <status-file> <captured-endpoint> <captured-identity>
  local f=$1 endpoint=$2 expected_ident=$3 limit=65536 start length scratch record line event_endpoint
  local before_mtime after_mtime before_size after_size before_ident after_ident skip_first=0
  FM_STATUS_SNAPSHOT_EVENT_LINE=
  FM_STATUS_SNAPSHOT_EVENT_MTIME=
  FM_STATUS_SNAPSHOT_EVENT_ENDPOINT=
  case "$endpoint" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -n "$expected_ident" ] || return 1

  before_mtime=$(_fm_status_file_mtime "$f") || return 1
  before_size=$(_fm_status_file_size "$f") || return 1
  before_size=${before_size//[[:space:]]/}
  before_ident=$(_fm_open_decisions_file_ident "$f") || return 1
  case "$before_mtime:$before_size" in *[!0-9:]*) return 1 ;; esac
  [ "$before_size" -eq "$endpoint" ] && [ "$before_ident" = "$expected_ident" ] || return 1

  if [ "$endpoint" -gt "$limit" ]; then
    start=$((endpoint - limit))
    skip_first=1
  else
    start=0
  fi
  length=$((endpoint - start))
  scratch="$(_fm_status_span_scratch "$f").latest"
  _fm_status_read_span "$f" "$start" "$length" > "$scratch" 2>/dev/null \
    || { rm -f "$scratch"; return 1; }
  if record=$(LC_ALL=C perl -e '
    my ($path, $start, $skip_first) = @ARGV;
    open my $file, "<", $path or exit 1;
    binmode $file;
    scalar(<$file>) if $skip_first;
    my ($latest, $end);
    while (defined(my $line = <$file>)) {
      next unless $line =~ /[^\s]/;
      $line =~ s/[\r\n]+\z//;
      ($latest, $end) = ($line, $start + tell($file));
    }
    exit 1 unless defined $end;
    print "$end\t$latest";
  ' "$scratch" "$start" "$skip_first"); then :; else rm -f "$scratch"; return 1; fi
  rm -f "$scratch"
  event_endpoint=${record%%$'\t'*}
  line=${record#*$'\t'}
  case "$event_endpoint" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$line" ] || return 1

  after_mtime=$(_fm_status_file_mtime "$f") || return 1
  after_size=$(_fm_status_file_size "$f") || return 1
  after_size=${after_size//[[:space:]]/}
  after_ident=$(_fm_open_decisions_file_ident "$f") || return 1
  case "$after_mtime:$after_size" in *[!0-9:]*) return 1 ;; esac
  [ "$after_mtime" = "$before_mtime" ] \
    && [ "$after_size" -eq "$endpoint" ] \
    && [ "$after_ident" = "$expected_ident" ] \
    || return 1

  FM_STATUS_SNAPSHOT_EVENT_LINE=$line
  FM_STATUS_SNAPSHOT_EVENT_MTIME=$before_mtime
  FM_STATUS_SNAPSHOT_EVENT_ENDPOINT=$event_endpoint
}

status_presentation_cursor_offset() {  # <status-file>
  local f=$1 state task manifest data row_task offset ident backstop extra cur_ident size legacy
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  state=${f%/*}
  task=${f##*/}; task=${task%.status}
  manifest="$state/.status-presentation-cursor"
  if [ -e "$manifest" ] || [ -L "$manifest" ]; then
    [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] || return 1
    data=$(LC_ALL=C command cat "$manifest" 2>/dev/null) || return 1
    offset=
    while IFS=$'\t' read -r row_task ident legacy backstop extra; do
      [ -n "$row_task" ] || continue
      [ -z "$extra" ] || return 1
      case "$legacy:$backstop" in *[!0-9:]*) return 1 ;; esac
      [ -n "$legacy" ] && [ -n "$ident" ] || return 1
      if [ "$row_task" = "$task" ]; then
        [ -z "$offset" ] || return 1
        offset=$legacy
        cur_ident=$ident
      fi
    done <<EOF
$data
EOF
    if [ -z "$offset" ]; then
      printf '0'
      return 0
    fi
    ident=$cur_ident
  else
    legacy=$(_fm_open_decisions_cursor_path "$f")
    if [ -e "$legacy" ] || [ -L "$legacy" ]; then
      status_open_decisions_cursor_offset "$f"
      return
    fi
    offset=0
    ident=$(_fm_open_decisions_file_ident "$f") || return 1
  fi
  _fm_status_read_ident_size "$f" || return 1
  cur_ident=$_FM_STAT_IDENTITY size=${_FM_STAT_SIZE//[[:space:]]/}
  case "$size:$offset" in *[!0-9:]*) return 1 ;; esac
  if [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$size" ]; then offset=0; fi
  printf '%s' "$offset"
}

status_outcome_backstop_cursor_offset() {  # <status-file>
  local f=$1 state task manifest data row_task ident presented row_backstop backstop extra current size
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  state=${f%/*}
  task=${f##*/}; task=${task%.status}
  manifest="$state/.status-presentation-cursor"
  [ -e "$manifest" ] || { printf '0'; return 0; }
  [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] || return 1
  data=$(LC_ALL=C command cat "$manifest" 2>/dev/null) || return 1
  backstop=0
  while IFS=$'\t' read -r row_task ident presented row_backstop extra; do
    [ -n "$row_task" ] || continue
    [ -z "$extra" ] || return 1
    case "$presented:$row_backstop" in *[!0-9:]*) return 1 ;; esac
    [ -n "$presented" ] && [ -n "$ident" ] || return 1
    if [ "$row_task" = "$task" ]; then
      _fm_status_read_ident_size "$f" || return 1
      current=$_FM_STAT_IDENTITY size=${_FM_STAT_SIZE//[[:space:]]/}
      case "$size" in ''|*[!0-9]*) return 1 ;; esac
      [ "$ident" = "$current" ] || { printf '0'; return 0; }
      backstop=${row_backstop:-0}
      [ "$backstop" -le "$size" ] || backstop=0
      printf '%s' "$backstop"
      return 0
    fi
  done <<EOF
$data
EOF
  printf '0'
}

status_signal_seen_marker_path() {  # <state> <task-id>
  printf '%s/.seen-%s' "$1" "$(printf '%s.status' "$2" | tr '.' '_')"
}

status_heartbeat_seen_marker_path() {  # <state> <task-id>
  printf '%s/.hb-surfaced-%s' "$1" "$(printf '%s' "$2" | tr ':/.' '___')"
}


_status_presentation_signature_valid() {
  local value=$1 size ident encoded
  [ "$value" = unverifiable ] && return 0
  case "$value" in
    r1:*)
      encoded=${value#r1:}
      case "$encoded" in ''|*[!0-9a-f]*) return 1 ;; esac
      return 0
      ;;
  esac
  case "$value" in *@*) size=${value%%@*}; ident=${value#*@} ;; *) return 1 ;; esac
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  case "$ident" in ''|*$'\t'*|*$'\n'*) return 1 ;; esac
}

STATUS_PRESENTATION_REPORTED=
STATUS_PRESENTATION_CLASSIFIED=
status_presentation_marker_parse() {
  local raw=$1 rest reported classified
  STATUS_PRESENTATION_REPORTED=
  STATUS_PRESENTATION_CLASSIFIED=
  case "$raw" in
    v2$'\t'*)
      rest=${raw#v2$'\t'}
      case "$rest" in *$'\t'*) reported=${rest%%$'\t'*}; classified=${rest#*$'\t'} ;; *) return 1 ;; esac
      case "$classified" in *$'\t'*) return 1 ;; esac
      _status_presentation_signature_valid "$reported" || return 1
      if [ "$classified" != - ]; then
        _status_presentation_signature_valid "$classified" || return 1
        case "$classified" in unverifiable|r1:*) return 1 ;; esac
      fi
      ;;
    *)
      _status_presentation_signature_valid "$raw" || return 1
      case "$raw" in unverifiable|r1:*) return 1 ;; esac
      reported=$raw
      classified=$raw
      ;;
  esac
  STATUS_PRESENTATION_REPORTED=$reported
  STATUS_PRESENTATION_CLASSIFIED=$classified
}

_status_observed_path_state() {
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    LC_ALL=C /usr/bin/stat -f '%HT:%p' "$1" 2>/dev/null
  else
    LC_ALL=C stat -c '%F:%f' "$1" 2>/dev/null
  fi
}

status_observed_signature() {
  local f=$1 size=${2-} ident=${3-} path_state link_target=- access kind encoded
  path_state=$(_status_observed_path_state "$f") || path_state=stat-error
  if [ -L "$f" ]; then
    link_target=$(readlink "$f" 2>/dev/null) || link_target=readlink-error
    kind=symlink
  elif [ ! -e "$f" ]; then
    kind=absent
  elif [ ! -f "$f" ]; then
    kind=nonregular
  elif [ -r "$f" ]; then
    kind=readable
  else
    kind=unreadable
  fi
  if [ -z "$size" ]; then
    size=$(_fm_status_file_size "$f") || size='size-error'
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size='size-error' ;; esac
  fi
  if [ -z "$ident" ]; then
    ident=$(_fm_open_decisions_file_ident "$f") || ident=identity-error
    [ -n "$ident" ] || ident=identity-error
  fi
  if [ -r "$f" ]; then access=readable; else access=unreadable; fi
  encoded=$(printf '%s\0%s\0%s\0%s\0%s\0%s' \
    "$size" "$ident" "$path_state" "$link_target" "$access" "$kind" \
    | LC_ALL=C od -An -v -tx1 | tr -d ' \n') || return 1
  printf 'r1:%s' "$encoded"
}

status_presentation_marker_reported_matches() {
  local raw
  raw=$(cat "$1" 2>/dev/null) || return 1
  status_presentation_marker_parse "$raw" || return 1
  [ "$STATUS_PRESENTATION_REPORTED" = "$2" ]
}

status_presentation_marker_offset() {
  local raw classified offset ident current
  raw=$(cat "$1" 2>/dev/null) || { printf '0'; return 0; }
  status_presentation_marker_parse "$raw" || { printf '0'; return 0; }
  classified=$STATUS_PRESENTATION_CLASSIFIED
  [ "$classified" != - ] || { printf '0'; return 0; }
  offset=${classified%%@*}; ident=${classified#*@}
  current=$(_fm_open_decisions_file_ident "$2") || { printf '0'; return 0; }
  [ "$ident" = "$current" ] || { printf '0'; return 0; }
  printf '%s' "$offset"
}

status_presentation_marker_report() {
  local marker=$1 reported=$2 raw classified=-
  _status_presentation_signature_valid "$reported" || return 1
  if raw=$(cat "$marker" 2>/dev/null) && status_presentation_marker_parse "$raw"; then
    classified=$STATUS_PRESENTATION_CLASSIFIED
  fi
  printf 'v2\t%s\t%s' "$reported" "$classified" > "$marker"
}

status_presentation_marker_commit() {
  local marker=$1 file=$2 endpoint=$3 ident=$4 current reported classified
  case "$endpoint" in ''|*[!0-9]*) return 1 ;; esac
  current=$(_fm_open_decisions_file_ident "$file") || return 1
  [ -n "$ident" ] && [ "$ident" = "$current" ] || return 1
  reported=$(status_observed_signature "$file" "$endpoint" "$ident") || return 1
  classified="${endpoint}@${ident}"
  printf 'v2\t%s\t%s' "$reported" "$classified" > "$marker"
}

# An optional archive filename is supplied only by teardown. The caller owns
# path selection and retention; publication also checks for unsafe collisions.
# No status consumer reads that archive.
# Without a filename the log is kept under the state status-archive directory.
status_retire_presentation_task() {  # <state> <task-id> [<archive-file>]
  local state=$1 task=$2 lock manifest tmp data row_task ident offset backstop extra rc=0 found=0 archive_published=0
  local signal_marker heartbeat_marker home_appends home_appends_lock archive_file archive_stamp archive_suffix archive=${3:-} archive_tmp=
  lock="$state/.status-presentation-lock"
  manifest="$state/.status-presentation-cursor"
  tmp="$manifest.tmp.$$"
  signal_marker=$(status_signal_seen_marker_path "$state" "$task")
  heartbeat_marker=$(status_heartbeat_seen_marker_path "$state" "$task")
  home_appends="$state/.$task.home-appends"
  home_appends_lock="$home_appends.lock"
  local -a task_records=("$state/.$task.open-decisions-cursor" "$state/.$task.open-decisions-cursor.timed"
    "$home_appends" "$signal_marker" "$heartbeat_marker"
    "$state/$task.captain-wait" "$state/$task.captain-wait.reported")

  # A remote-home teardown can legitimately retire an endpoint ID that has no
  # status log in that home. Do not contend with that home's unrelated status
  # presenter in this no-op case. A concurrent presenter cannot add this task
  # without its status file, so a valid manifest with no matching row is a
  # durable proof that there is nothing to retire.
  if [ ! -e "$state/$task.status" ] && [ ! -L "$state/$task.status" ] \
    && [ ! -e "$state/.$task.open-decisions-cursor" ] \
    && [ ! -L "$state/.$task.open-decisions-cursor" ] \
    && [ ! -e "$state/.$task.open-decisions-cursor.timed" ] \
    && [ ! -L "$state/.$task.open-decisions-cursor.timed" ] \
    && [ ! -e "$home_appends" ] && [ ! -L "$home_appends" ] \
    && [ ! -e "$home_appends_lock" ] && [ ! -L "$home_appends_lock" ] \
    && [ ! -e "$signal_marker" ] && [ ! -L "$signal_marker" ] \
    && [ ! -e "$heartbeat_marker" ] && [ ! -L "$heartbeat_marker" ]; then
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
      return 0
    fi
    if [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] \
      && data=$(LC_ALL=C command cat "$manifest" 2>/dev/null); then
      while IFS=$'\t' read -r row_task ident offset backstop extra; do
        [ -n "$row_task" ] || continue
        if [ -n "$extra" ] || [ -z "$ident" ]; then rc=1; break; fi
        case "$offset:$backstop" in *[!0-9:]*) rc=1; break ;; esac
        [ -n "$offset" ] || { rc=1; break; }
        [ "$row_task" != "$task" ] || found=1
      done <<EOF
$data
EOF
      [ "$rc" -ne 0 ] || [ "$found" -ne 0 ] || return 0
      rc=0
    fi
  fi

  fm_lock_acquire_wait "$lock" || return 1
  # Publish before changing live records so a failed archive leaves the cursor
  # and watcher signatures intact. The existing removal below retires the log
  # only after its presentation row, and before its watcher markers disappear.
  if [ -n "$archive" ] && { [ -e "$state/$task.status" ] || [ -L "$state/$task.status" ]; }; then
    if [ -L "$state/$task.status" ] || [ ! -f "$state/$task.status" ] \
      || [ -e "$archive" ] || [ -L "$archive" ]; then
      rc=1
    # A fresh copy starts retention without touching the watched live inode.
    # A same-directory hard link publishes atomically without overwriting.
    elif ! archive_tmp=$(mktemp "${archive%/*}/.status-archive.XXXXXX") \
      || ! cp -- "$state/$task.status" "$archive_tmp" \
      || ! ln -n -- "$archive_tmp" "$archive" \
      || [ -L "$archive" ] || [ ! "$archive_tmp" -ef "$archive" ]; then
      rc=1
    else
      archive_published=1
    fi
  fi
  if [ "$rc" -eq 0 ] && { [ -e "$manifest" ] || [ -L "$manifest" ]; }; then
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ] || [ -L "$manifest" ]; then
      rc=1
    elif ! data=$(LC_ALL=C command cat "$manifest" 2>/dev/null); then
      rc=1
    elif ! : > "$tmp"; then
      rc=1
    else
      while IFS=$'\t' read -r row_task ident offset backstop extra; do
        [ -n "$row_task" ] || continue
        if [ -n "$extra" ] || [ -z "$ident" ]; then rc=1; break; fi
        case "$offset:$backstop" in *[!0-9:]*) rc=1; break ;; esac
        [ -n "$offset" ] || { rc=1; break; }
        if [ "$row_task" != "$task" ]; then
          printf '%s\t%s\t%s\t%s\n' "$row_task" "$ident" "$offset" "${backstop:-0}" >> "$tmp" \
            || { rc=1; break; }
        fi
      done <<EOF
$data
EOF
      if [ "$rc" -eq 0 ]; then mv -f "$tmp" "$manifest" || rc=1; fi
      [ "$rc" -eq 0 ] || rm -f "$tmp"
    fi
  fi
  if [ "$rc" -eq 0 ] && [ -z "$archive" ]; then
    archive="$state/status-archive"
    if [ -L "$archive" ] || { [ -e "$archive" ] && [ ! -d "$archive" ]; } \
      || ! mkdir -p "$archive"; then
      rc=1
    fi
    if [ "$rc" -eq 0 ] && { [ -e "$state/$task.status" ] || [ -L "$state/$task.status" ]; }; then
      if [ ! -f "$state/$task.status" ] || [ -L "$state/$task.status" ] \
        || [ -L "$archive/$task" ] \
        || { [ -e "$archive/$task" ] && [ ! -d "$archive/$task" ]; } \
        || ! mkdir -p "$archive/$task"; then
        rc=1
      else
        archive_stamp=$(date +%s) || rc=1
        archive_file="$archive/$task/$archive_stamp.$$.status"
        archive_suffix=0
        while [ "$rc" -eq 0 ] && { [ -e "$archive_file" ] || [ -L "$archive_file" ]; }; do
          archive_suffix=$((archive_suffix + 1))
          archive_file="$archive/$task/$archive_stamp.$$.$archive_suffix.status"
        done
        if [ "$rc" -eq 0 ]; then
          touch "$state/$task.status" \
            && mv -- "$state/$task.status" "$archive_file" || rc=1
        fi
      fi
    fi
    if [ "$rc" -eq 0 ]; then
      find "$archive" -type f -name '*.status' -mtime +14 -exec rm -f -- {} + || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
      rm -f -- "${task_records[@]}" || rc=1
      fm_lock_remove_path "$home_appends_lock" 2>/dev/null || true
    fi
  fi
  if [ "$archive_published" -eq 1 ] && [ "$rc" -eq 0 ]; then
    rm -f -- "$state/$task.status" "${task_records[@]}" || rc=1
    fm_lock_remove_path "$home_appends_lock" 2>/dev/null || true
  fi
  if [ "$archive_published" -eq 1 ] && [ "$rc" -ne 0 ] \
    && { [ -e "$state/$task.status" ] || [ -L "$state/$task.status" ]; } \
    && [ -n "$archive_tmp" ] && [ "$archive_tmp" -ef "$archive" ]; then
    rm -f -- "$archive"
  fi
  [ -z "$archive_tmp" ] || rm -f -- "$archive_tmp"
  fm_lock_release "$lock" || rc=1
  return "$rc"
}

status_acknowledge_presented_snapshot() {  # <state> <snapshot> [<fully-presented-task-ids>]
  local state=$1 snapshot=$2 fully_presented=${3:-} task endpoint ident f offset lines line safe
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    safe=false
    case "
$fully_presented
" in *$'\n'"$task"$'\n'*) safe=true ;; esac
    if [ "$safe" = false ]; then
      f="$state/$task.status"
      offset=$(status_presentation_cursor_offset "$f") || return 1
      lines=$(status_new_lines_since_cursor "$f" "$endpoint") || return 1
      # Once any informational line in this span is presented fleet-wide, the
      # contiguous cursor may advance through the captured endpoint. Routine
      # lines remain unacknowledged only while they are the sole unread content,
      # preserving delayed signal annotations without replaying a handled note
      # that happened to follow a routine line.
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          *[![:space:]]*)
            if status_line_is_unread_surface "$line"; then safe=true; break; fi
            ;;
        esac
      done <<EOF
$lines
EOF
      if [ "$safe" = false ]; then endpoint=$offset; fi
    fi
    printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" || return 1
  done <<EOF
$snapshot
EOF
}

status_commit_presentation_snapshot() {  # <state> <snapshot>
  local state=$1 snapshot=$2 task endpoint ident f cur_ident size tmp backstop acknowledged_task acknowledged_endpoint
  tmp="$state/.status-presentation-cursor.tmp.$$"
  : > "$tmp" || return 1
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    case "$endpoint" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ -n "$ident" ] || { rm -f "$tmp"; return 1; }
    f="$state/$task.status"
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || { rm -f "$tmp"; return 1; }
    _fm_status_read_ident_size "$f" || { rm -f "$tmp"; return 1; }
    cur_ident=$_FM_STAT_IDENTITY size=${_FM_STAT_SIZE//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ "$cur_ident" = "$ident" ] && [ "$endpoint" -le "$size" ] \
      || { rm -f "$tmp"; return 1; }
    backstop=$(status_outcome_backstop_cursor_offset "$f") || { rm -f "$tmp"; return 1; }
    while IFS=$'\t' read -r acknowledged_task acknowledged_endpoint; do
      if [ "$acknowledged_task" = "$task" ]; then backstop=$acknowledged_endpoint; fi
    done <<EOF
${STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED:-}
EOF
    case "$backstop" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ "$backstop" -le "$size" ] || { rm -f "$tmp"; return 1; }
    printf '%s\t%s\t%s\t%s\n' "$task" "$ident" "$endpoint" "$backstop" >> "$tmp" \
      || { rm -f "$tmp"; return 1; }
  done <<EOF
$snapshot
EOF
  mv -f "$tmp" "$state/.status-presentation-cursor" || { rm -f "$tmp"; return 1; }
}

scan_open_decisions_snapshot() {  # <state> <task-and-endpoint-snapshot>
  local state=$1 snapshot=$2 task endpoint ident f open line
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    open=$(status_open_decisions_incremental "$f" "$endpoint") || return 1
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done <<EOF
$snapshot
EOF
}

# --- unread status lines since the presentation cursor ----------------------
#
# The drain annotation historically printed only the newest status line, so a
# substantive `note:` answer immediately followed by a routine `note:` (or a
# reserved-key resolution buried under a later unrelated append) never reached
# the supervisor. Those verbs also never enter the OPEN DECISIONS fold, so they
# had no other surfacing path.
# These helpers are the ONE owner of "what is still unread since the last drain
# presentation": one fleet manifest records each status identity and last-
# presented byte offset, and one atomic replacement commits only the contiguous
# status spans that were successfully presented. A quiet fleet scan leaves
# routine working/done bytes unacknowledged so a subsequently published signal
# can still annotate them. A missing manifest row or changed file identity is
# offset 0 for the current file, while malformed or unreadable cursor state
# aborts presentation without advancing any offset. A trusted cursor at EOF
# prints nothing, so already-presented bytes are not replayed as new. Teardown
# retires a task's manifest row with its status file, so reusing a task ID starts
# the replacement log unread at byte 0. Informational `note:` lines and
# reserved-key resolutions are the fleet-wide unread surface;
# they are not open decisions and are not persisted in the folded open-set.

# Read the legacy per-task open-decisions cursor used to seed the presentation
# offset before the fleet manifest exists. A fold-version mismatch, identity
# mismatch, or offset past the current size falls back to 0. Never writes unless
# a caller explicitly requests a migration snapshot.
status_open_decisions_cursor_offset() {  # <status-file>
  local f=$1 cf offset=0 ident='' version='' cursor_data first rest open=''
  local offset_line ident_line cur_ident size fold_version
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  fold_version="$FM_OPEN_DECISIONS_FOLD_VERSION:$(_fm_status_kind "$f")"
  cf=$(_fm_open_decisions_cursor_path "$f")
  if [ -e "$cf" ] || [ -L "$cf" ]; then
    [ -f "$cf" ] && [ -r "$cf" ] && [ ! -L "$cf" ] || return 1
    if cursor_data=$(LC_ALL=C command cat "$cf" 2>/dev/null); then
      first=${cursor_data%%$'\n'*}
      case "$first" in
        version=*)
          version=${first#version=}
          [ "$version" = "$fold_version" ] || version=''
          rest=${cursor_data#*$'\n'}
          offset_line=${rest%%$'\n'*}
          case "$offset_line" in
            offset=*) offset=${offset_line#offset=} ;;
            *) offset=0; version='' ;;
          esac
          case "$offset" in
            ''|*[!0-9]*) offset=0; version='' ;;
            *)
              case "$rest" in
                *$'\n'*)
                  rest=${rest#*$'\n'}
                  ident_line=${rest%%$'\n'*}
                  case "$ident_line" in
                    ident=*)
                      ident=${ident_line#ident=}
                      case "$rest" in *$'\n'*) open=${rest#*$'\n'} ;; esac
                      ;;
                    *) offset=0; version='' ;;
                  esac
                  ;;
                *) offset=0; version='' ;;
              esac
              ;;
          esac
          ;;
      esac
    else
      return 1
    fi
  fi
  _fm_status_read_ident_size "$f" || return 1
  cur_ident=$_FM_STAT_IDENTITY size=${_FM_STAT_SIZE//[[:space:]]/}
  [ -n "$cur_ident" ] || return 1
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$version" ] || [ -z "$ident" ] || [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$size" ]; then
    offset=0
    open=''
  fi
  if [ -n "${FM_STATUS_CURSOR_SNAPSHOT_FILE:-}" ]; then
    {
      printf 'version=%s\n' "$fold_version"
      printf 'offset=%s\n' "$offset"
      printf 'ident=%s\n' "$cur_ident"
      if [ -n "$open" ]; then printf '%s' "$open"; fi
    } > "$FM_STATUS_CURSOR_SNAPSHOT_FILE" || return 1
  fi
  printf '%s' "$offset"
}

# Print every non-blank status line whose bytes begin at or after the persisted
# presentation offset. Does not write the cursor. A missing manifest row or
# changed status identity reads the current file from offset 0; malformed or
# unreadable cursor state fails the scan. Symlinks and unreadable status files
# print nothing.
status_new_lines_since_cursor() {  # <status-file> [<captured-end-offset>]
  local f=$1 captured_end=${2:-} cf offset size actual_size chunk_file line rc=0
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  cf=$(_fm_open_decisions_cursor_path "$f")
  chunk_file="$cf.unread.$$"
  offset=$(status_presentation_cursor_offset "$f") || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  actual_size=$(_fm_status_file_size "$f") || return 1
  actual_size=${actual_size//[[:space:]]/}
  case "$actual_size" in ''|*[!0-9]*) return 1 ;; esac
  if [ -n "$captured_end" ]; then
    case "$captured_end" in ''|*[!0-9]*) return 1 ;; esac
    [ "$captured_end" -le "$actual_size" ] || return 1
    size=$captured_end
  else
    size=$actual_size
  fi
  [ "$offset" -lt "$size" ] || return 0
  _fm_status_read_span "$f" "$offset" "$((size - offset))" > "$chunk_file" 2>/dev/null \
    || { rm -f "$chunk_file"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *[![:space:]]*) printf '%s\n' "$line" || { rc=1; break; } ;;
    esac
  done < "$chunk_file"
  rm -f "$chunk_file"
  return "$rc"
}

# 0 when a status line is an informational `note:`, a `followup:`, or a
# reserved-key resolution. Those lines never fold into OPEN
# DECISIONS, so the drain's unread-status surface is their only guaranteed
# presentation.
status_line_is_unread_surface() {  # <status-line>
  local line=$1 verb key note resolve held prefix
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  case "$verb" in note|followup) return 0 ;; esac
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  case "$verb" in
    "$resolve"|"$held") ;;
    *) return 1 ;;
  esac
  key=$(_fm_decision_key "$line") || return 1
  note=$(status_line_note "$line")
  for prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}; do
    case "$key" in
      "$prefix"*)
        _fm_decision_key_transition_allowed "$key" "$note"
        return
        ;;
    esac
  done
  return 1
}

# Fleet-wide unread informational lines: one "<task>\t<status-line>" row per
# still-unread `note:`, `followup:`, or reserved-key resolution, in glob (task id) order.
# Prints nothing when none are unread. Directory scan rejects status symlinks
# the same way scan_open_decisions does.
scan_unread_surface_lines() {  # <state>
  local state=$1 f task lines line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    lines=$(status_new_lines_since_cursor "$f") || return 1
    [ -n "$lines" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      status_line_is_unread_surface "$line" || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$lines
EOF
  done
  return 0
}

scan_unread_surface_snapshot() {  # <state> <task-and-endpoint-snapshot>
  local state=$1 snapshot=$2 task endpoint ident f lines line
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    lines=$(status_new_lines_since_cursor "$f" "$endpoint") || return 1
    [ -n "$lines" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      status_line_is_unread_surface "$line" || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$lines
EOF
  done <<EOF
$snapshot
EOF
}

# Fold material routed-work phases in the same keyed event stream.
# A working or declared-pause event opens or replaces one phase for its key.
# A later done, failed, needs-decision, blocked, or resolved event carrying that
# key closes the phase, because it has moved to a terminal or separately tracked
# state.
# A bare legacy event prints as the default key, preserving one-phase behavior.
# That printed key is not the decision fold's shared default bucket: a line with
# no stated key is a different phase from an explicit "[key=default]" line, so a
# stated default-key retraction cannot cancel an unrelated keyless wait, while a
# keyless retraction still closes only the keyless phase.
# This fold is evidence about whether a parent event was explicitly superseded.
# It is never authoritative current crew state, and consumers must not let an open
# phase outrank a structured home snapshot or fm-crew-state result.
# Internal stand-in for a keyless phase. Outside the decision-key charset so it
# cannot collide with a stated slug, and rewritten to "default" only on output.
_FM_CLASSIFY_KEYLESS_PHASE=$'\036default'

# Rewrite the keyless stand-in back to the public "default" key. Only the key
# field is rewritten, so a note that happens to contain the stand-in stays put.
_fm_activity_publish_keys() {  # <open-set>
  local line key rest
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=${line%%$'\t'*}
    rest=${line#*$'\t'}
    [ "$key" = "$_FM_CLASSIFY_KEYLESS_PHASE" ] && key=default
    printf '%s\t%s\n' "$key" "$rest"
  done <<EOF
$1
EOF
}

_fm_status_open_activities_stream() {
  local line verb key note resolve held open='' pause
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  pause=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    # Blank-line guard; see _fm_decision_fold_line for why this is a glob.
    case "$line" in
      *[![:space:]]*) ;;
      *) continue ;;
    esac
    verb=$(status_line_verb "$line")
    key=$(_fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE") || continue
    case "$verb" in
      working|"$pause")
        note=$(status_line_note "$line")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
        ;;
      done|failed|needs-decision|blocked|"$resolve"|"$held")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        ;;
    esac
  done
  _fm_activity_publish_keys "$open"
}

status_open_activities() {  # <status-file-or-dash>
  local f=$1
  if [ "$f" = - ]; then
    _fm_status_open_activities_stream
    return 0
  fi
  [ -f "$f" ] || return 0
  _fm_status_open_activities_stream < "$f"
}

# task id from a recorded window target, falling back to the tmux-shaped
# "<session>:fm-<id>" form when no metadata state is available.
window_to_task() {
  local w=$1 state=${2:-${STATE:-${FM_STATE_OVERRIDE:-}}} meta mw mt t3_thread t line
  if [ -n "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || continue
      # The last endpoint values, read in one pass without the
      # grep | tail -1 | cut -d= -f2- pipelines this once forked per key.
      mw=
      mt=
      t3_thread=
      {
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in
            window=*) mw=${line#window=} ;;
            terminal=*) mt=${line#terminal=} ;;
            t3_thread_id=*) t3_thread=${line#t3_thread_id=} ;;
          esac
        done < "$meta"
      } 2>/dev/null
      [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || [ "$t3_thread" = "$w" ] || continue
      t=${meta##*/}
      t=${t%.meta}
      printf '%s' "$t"
      return 0
    done
  fi
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}

# --- home-owned status-append ledger ----------------------------------------
#
# This home's bookkeeping closes (fm_wake_status_append_self_announced) record
# the exact byte range they appended so the wake scan can tell this home's own
# growth from a foreign write. That is the multi-answer path: two distinct
# --resolve-key closes must not each force a person-facing wake solely because
# each one appended a status line, while a worker-authored line that is not in
# this ledger still signals.
# fm_wake_signal_seen_current (bin/fm-wake-lib.sh) is the ONLY consumer. The
# ledger decides whether growth wakes this home and nothing else: it never
# removes a line from presentation, so the drain's signal annotation and its
# UNREAD STATUS section both still print these bytes.
# The ledger does not use lag verbs to hide a worker `resolved` line; only
# bytes this home itself recorded as owned are ever treated as owned.
#
# Path: state/.<task>.home-appends
# Format:
#   v1
#   ident=<file-ident>
#   <start><TAB><end>
# Ranges are half-open [start, end), written in the order they were appended.
# The only writer is fm_wake_status_append_self_announced, which records the
# pre- and post-append size of an append-only log it just grew, so each new
# start is at or after the last recorded end; a new range that begins exactly
# where the last one ended extends that line instead of adding another.
# status_home_appends_covers depends on that ascending order: it walks the
# ledger once and ignores any range starting past the point it has reached, so
# a ledger written out of order would refuse to prove coverage and fail toward
# waking, never toward silence.
# An identity mismatch (file rotated) discards the ledger. Teardown deletes it.
# Not a pure status-file read: status_home_appends_record writes this sidecar.
# That read-merge-write serializes through bin/fm-wake-lib.sh's fm_lock_*
# helpers, exactly as status_retire_presentation_task above does, so a caller
# that touches this ledger must have sourced that library first.

status_home_appends_path() {  # <status-file>
  local f=$1 dir base
  dir=$(dirname "$f")
  base=$(basename "$f")
  printf '%s/.%s.home-appends' "$dir" "${base%.status}"
}

status_home_appends_ranges() {  # <status-file> -> start<TAB>end lines
  local f=$1 path ident data first rest line start end extra
  path=$(status_home_appends_path "$f")
  [ -f "$path" ] && [ -r "$path" ] && [ ! -L "$path" ] || return 0
  ident=$(_fm_open_decisions_file_ident "$f") || return 0
  data=$(LC_ALL=C command cat "$path" 2>/dev/null) || return 0
  first=${data%%$'\n'*}
  [ "$first" = v1 ] || return 0
  rest=${data#*$'\n'}
  [ "$rest" != "$data" ] || return 0
  line=${rest%%$'\n'*}
  case "$line" in ident=*) ;; *) return 0 ;; esac
  [ "${line#ident=}" = "$ident" ] || return 0
  case "$rest" in
    *$'\n'*) rest=${rest#*$'\n'} ;;
    *) return 0 ;;
  esac
  while IFS=$'\t' read -r start end extra || [ -n "$start" ]; do
    [ -n "$start" ] || continue
    [ -z "$extra" ] || continue
    case "$start:$end" in *[!0-9:]*) continue ;; esac
    [ "$end" -gt "$start" ] || continue
    printf '%s\t%s\n' "$start" "$end" || return 1
  done <<EOF
$rest
EOF
}

status_home_appends_covers() {  # <status-file> <start> <end>
  local start=$2 end=$3 range_start range_end
  case "$start:$end" in *[!0-9:]*) return 1 ;; esac
  [ "$end" -ge "$start" ] || return 1
  while IFS=$'\t' read -r range_start range_end; do
    [ -n "$range_start" ] || continue
    case "$range_start:$range_end" in *[!0-9:]*) continue ;; esac
    [ "$range_start" -le "$start" ] || continue
    if [ "$range_end" -gt "$start" ]; then
      start=$range_end
    fi
    if [ "$start" -ge "$end" ]; then
      return 0
    fi
  done <<EOF
$(status_home_appends_ranges "$1")
EOF
  [ "$start" -ge "$end" ]
}

status_home_appends_record() {  # <status-file> <start> <end>
  local f=$1 start=$2 end=$3 path lock rc=0
  case "$start:$end" in *[!0-9:]*) return 1 ;; esac
  [ "$end" -gt "$start" ] || return 1
  path=$(status_home_appends_path "$f")
  lock="$path.lock"
  fm_lock_acquire_wait "$lock" || return 1
  _fm_status_home_appends_merge_locked "$f" "$path" "$start" "$end" || rc=1
  fm_lock_release "$lock" || rc=1
  return "$rc"
}

_fm_status_home_appends_merge_locked() {  # <status-file> <ledger-path> <start> <end>
  local f=$1 path=$2 start=$3 end=$4 ident tmp line last='' body='' coalesced=0
  local LC_ALL=C
  ident=$(_fm_open_decisions_file_ident "$f") || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ -n "$last" ]; then body="${body}${last}"$'\n'; fi
    last=$line
  done <<EOF
$(status_home_appends_ranges "$f")
EOF
  if [ -n "$last" ]; then
    if [ "${last#*$'\t'}" = "$start" ]; then
      last="${last%%$'\t'*}"$'\t'"$end"
      coalesced=1
    fi
    body="${body}${last}"$'\n'
  fi
  if [ "$coalesced" -eq 0 ]; then
    body="${body}${start}"$'\t'"${end}"$'\n'
  fi
  tmp="$path.tmp.$$"
  printf 'v1\nident=%s\n%s' "$ident" "$body" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

# Capture the bytes of an append-only status log at or after <start-offset> under
# one size-and-identity snapshot.
# The record form produces `<endpoint>\t<identity>\t<events>` and returns 0 when
# the span has actionable events, joining every such event in source order with
# ` ; ` so callers report the complete captured span before committing it.
# With optional <record-var>, it assigns that record instead of printing it; with
# optional <needs-decision-var>, it also assigns 1 when the span newly surfaces a
# needs-decision, captain-held declaration, or reserved-key blocker, otherwise
# 0. This side-band classification never changes the event text.
# It returns 1 after a successful classification with no actionable event; an
# existing log still produces its committable endpoint and identity, while an absent
# log is the ordinary empty case and produces no record.
# It returns 2 with no committable endpoint when an existing status object cannot
# be classified.
# The simpler wrapper prints only the event field, and the predicate discards the
# record; all three inherit the library-header contract above.
#
# A keyed `needs-decision` or `blocked` opening is included only when the
# captured span's fold still names that exact opening as live.
# Earlier log lines cannot change whether an opening in the span survives:
# only later lines can close or supersede it. Folding only the span therefore
# gives the same verdict for its openings without rereading the log's history.
# A transition rejected by the reserved-key vocabulary is surfaced instead as a
# reconciliation signal and never treated here as an open decision.
# status_open_decisions remains the single owner of open/closed semantics,
# including same-key reopening and reserved-key handling.
# Every other captain-relevant event is terminal and always actionable.
_fm_decision_origin_drop() {  # <origins> <key>
  local origin
  while IFS= read -r origin; do
    case "$origin" in "$2"$'\t'*) ;; *) [ -n "$origin" ] && printf '%s\n' "$origin" ;; esac
  done <<EOF
$1
EOF
}

_fm_status_open_decision_origins() {  # <status-file> [<kind>]
  local f=$1 line open='' after key verb note number=0 origins=''
  local resolve held kind
  kind=$(_fm_status_kind "$f" "${2:-}")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    _fm_decision_fold_line_into after "$open" "$line" "$resolve" "$held" "$kind"
    [ -n "$after" ] || origins=''
    key=$(_fm_decision_key "$line") || { open=$after; continue; }
    verb=$(status_line_verb "$line")
    note=$(status_line_note "$line")
    case "$verb" in
      needs-decision|blocked)
        if _fm_open_set_has "$after" "$key" \
          && [ "$(_fm_open_set_verb "$after" "$key")" = "$verb" ]; then
          case "$after" in
            "$key"$'\t'"$verb"$'\t'"$note"|*$'\n'"$key"$'\t'"$verb"$'\t'"$note")
              origins=$(_fm_decision_origin_drop "$origins" "$key")
              [ -n "$origins" ] && origins="${origins}"$'\n'
              origins="${origins}${key}"$'\t'"${number}"
              ;;
          esac
        fi
        ;;
      "$resolve"|"$held")
        _fm_open_set_has "$after" "$key" || origins=$(_fm_decision_origin_drop "$origins" "$key")
        ;;
    esac
    open=$after
  done < "$f"
  printf '%s' "$origins"
}

status_span_first_actionable_record() {  # <status-file> <start-offset> [record-var] [needs-decision-var]
  local f=$1 start=${2:-0} output_var=${3-} needs_var=${4-} size ident cur_ident scratch chunk_file result
  local span_state span_task
  span_state=${f%/*}
  span_task=${f##*/}
  span_task=${span_task%.status}
  local line verb key origins='' folded=0 rc=1 failed=0 line_number=0 live_line='' events='' _line _key _fm_span_needs_decision=0
  [ -e "$f" ] || { [ -L "$f" ] && return 2; return 1; }
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 2
  ident=$(_fm_open_decisions_file_ident "$f") || return 2
  size=$(_fm_status_file_size "$f") || return 2
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 2 ;; esac
  case "$start" in ''|*[!0-9]*) start=0 ;; esac
  [ "$start" -le "$size" ] || start=0
  if [ "$start" -ge "$size" ]; then
    result="${size}"$'\t'"${ident}"
    if [ -n "$output_var" ]; then
      printf -v "$output_var" '%s' "$result"
      [ -z "$needs_var" ] || printf -v "$needs_var" '%s' 0
    else
      printf '%s' "$result"
    fi
    return 1
  fi
  scratch=$(_fm_status_span_scratch "$f") || return 2
  chunk_file="${scratch}.span"
  _fm_status_read_span "$f" "$start" "$((size - start))" > "$chunk_file" 2>/dev/null \
    || { rm -f "$chunk_file"; return 2; }
  cur_ident=$(_fm_open_decisions_file_ident "$f") || {
    rm -f "$chunk_file"; return 2;
  }
  [ "$cur_ident" = "$ident" ] || { rm -f "$chunk_file"; return 2; }
  # shellcheck disable=SC2094 # The loop and the origin fold below only read the span scratch.
  while IFS= read -r line || [ -n "$line" ]; do
    line_number=$((line_number + 1))
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    if status_is_captain_held "$line"; then
      # A transfer closes the status-log decision and remains non-actionable to
      # stale classification. The side-band marker lets signal routing surface
      # the person-owned hold without changing that established stale verdict.
      _fm_span_needs_decision=1
      continue
    fi
    status_is_captain_relevant "$line" || continue
    verb=$(status_line_verb "$line")
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$line") || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}${line}"
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          rc=0
          continue
        }
        _fm_decision_key_transition_allowed "$key" "$(status_line_note "$line")" || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}reconciliation-required: ${line}"
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          rc=0
          continue
        }
        if [ "$folded" -eq 0 ]; then
          origins=$(_fm_status_open_decision_origins "$chunk_file" "$(_fm_status_kind "$f")") || { failed=1; break; }
          folded=1
        fi
        live_line=$(while IFS=$'\t' read -r _key _line; do
          [ "$_key" = "$key" ] && { printf '%s' "$_line"; break; }
        done <<EOF
$origins
EOF
)
        [ -n "$live_line" ] && [ "$line_number" -eq "$live_line" ] || continue
        status_captain_wait_internal_decision "$span_state" "$span_task" "$key" && continue
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"
        if [ "$verb" = needs-decision ]; then
          _fm_span_needs_decision=1
        fi
        rc=0
        ;;
      *)
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"
        rc=0
        ;;
    esac
  done < "$chunk_file"
  rm -f "$chunk_file"
  [ "$failed" -eq 0 ] || return 2
  if [ "$rc" -eq 0 ]; then result="${size}"$'\t'"${ident}"$'\t'"${events}"; else result="${size}"$'\t'"${ident}"; fi
  if [ -n "$output_var" ]; then
    printf -v "$output_var" '%s' "$result"
    [ -z "$needs_var" ] || printf -v "$needs_var" '%s' "$_fm_span_needs_decision"
  else
    printf '%s' "$result"
  fi
  return "$rc"
}

status_span_first_actionable() {  # <status-file> <start-offset>
  local record rc rest
  record=$(status_span_first_actionable_record "$1" "${2:-0}")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    rest=${record#*$'\t'}
    printf '%s' "${rest#*$'\t'}"
  fi
  return "$rc"
}

status_span_has_actionable() {  # <status-file> <start-offset>
  status_span_first_actionable_record "$1" "${2:-0}" > /dev/null
}

# Classify WHY an idle/stale crew MIGHT be safely absorbed instead of surfaced,
# from bin/fm-worker-state.sh's one authoritative current-state line
# ("state: <s> · source: <src> · <detail>"). Prints exactly one token:
#   working - an actively-running no-mistakes step (running/fixing/ci) or a busy
#             pane; the crew is legitimately mid-work on a static-looking pane
#             (e.g. waiting on CI);
#   paused  - the crew's authoritative current state is a declared external-wait
#             pause (paused:), which is EXPECTED to idle;
#   none    - neither, so the wake must surface (a stopped/finished/parked/failed/
#             torn-down/unknown crew, or an unreadable verdict).
# One fm-worker-state.sh read serves BOTH absorb reasons at once. Reading the state
# authoritatively (not the status log) is what keeps run-step precedence: a crew
# that appended paused: but then STARTED a run reports working, never paused.
# NOT a pure read: fm-worker-state.sh may make a bounded no-mistakes call, so callers
# run it only on no-verb signal and first-sighting stale paths, never every wake.
# FM_CREW_STATE_BIN lets tests stub the verdict.
crew_absorb_class() {  # <id>
  local id=$1 line state src
  [ -n "$id" ] || { printf 'none'; return; }
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) printf 'none'; return ;; esac
  state=${line#state: }; state=${state%% *}
  if [ "$state" = paused ]; then printf 'paused'; return; fi
  if [ "$state" = working ]; then
    src=${line#*source: }; src=${src%% *}
    case "$src" in run-step|pane) printf 'working'; return ;; esac
  fi
  printf 'none'
}

# 0 if crew <id> shows POSITIVE evidence it is still working (crew_absorb_class
# reports `working`). This is the "provably working" predicate at the heart of
# absorb-only-on-positive-evidence. This is the sole proof for stale wakes and the
# shared authoritative proof for no-verb signals. Where a home opts in, fm-watch.sh
# may additionally absorb a bare turn-end on bounded pane churn, while every other
# failed verdict surfaces
# because the crew may be done, waiting on a decision, or wedged. For stale panes
# it is checked before trusting the status log so a pre-validation captain-relevant
# line does not override an active run. See crew_absorb_class for the exact
# working/paused/none decision.
crew_is_provably_working() {  # <id>
  [ "$(crew_absorb_class "$1")" = working ]
}

# 0 if crew <id>'s authoritative current state is a declared external-wait pause.
# The stale path absorbs such a crew (on a long re-surface cadence) instead of
# escalating a possible wedge.
crew_is_paused() {  # <id>
  [ "$(crew_absorb_class "$1")" = paused ]
}

# The one spelling of the verdict component that says a parked gate's answer is
# owed by a HUMAN. bin/fm-worker-state.sh mints it (nm_gate_awaits_human_decision
# owns the derivation: the findings table's `action` column, read by position);
# crew_gate_awaits_human_decision below is its only consumer.
FM_GATE_HUMAN_DECISION='ask-user: authority decision'

# 0 if crew <id>'s authoritative current state is a no-mistakes gate whose answer
# is owed by a human rather than by the crewmate itself.
#
# `parked` alone cannot answer this: the gate's shape (awaiting_approval,
# fix_review, awaiting_agent) is reported parked in every case and does not by
# itself say who owes the answer; only a findings row whose `action` column is
# exactly `ask-user` does. A crewmate that goes quiet before answering its OWN
# gate is precisely the wedge the escalation ladder exists to catch, so only the
# minted component above - never the parked verdict, the gate name, or the
# finding text - admits a lane here.
#
# The whole component is compared for equality rather than searched for, so a
# gate name or a reconciliation note that happens to contain the words cannot
# mint it downstream either.
# On success it prints the reported run id, read from the line's whole
# `run: <id>` component, so the caller can bind the gate to the decision that
# names that run; a line carrying no run id is not evidence, since nothing could
# then tie a decision to this gate.
# Same cost and the same caveat as crew_absorb_class: one fm-worker-state.sh read,
# which may make a bounded no-mistakes call, so callers take it only where they
# already accept that cost.
crew_gate_awaits_human_decision() {  # <id> -> <run-id> on stdout
  local id=$1 line state src rest part human='' run=''
  [ -n "$id" ] || return 1
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) return 1 ;; esac
  state=${line#state: }; state=${state%% *}
  [ "$state" = parked ] || return 1
  src=${line#*source: }; src=${src%% *}
  [ "$src" = run-step ] || return 1
  rest="$line · "
  while [ -n "$rest" ]; do
    part=${rest%% · *}
    rest=${rest#* · }
    [ "$part" = "$FM_GATE_HUMAN_DECISION" ] && human=1
    case "$part" in "run: "?*) run=${part#run: } ;; esac
  done
  [ -n "$human" ] && [ -n "$run" ] || return 1
  case "$run" in *[[:space:]]*) return 1 ;; esac
  printf '%s\n' "$run"
}

# 0 if crew <id>'s authoritative current state is an attributed no-mistakes run
# whose step is running or fixing: the pipeline itself is executing a round, and
# the worker is correctly idle behind its own drive call.
# Only the whole `validating (running)` or `validating (fixing)` component that
# bin/fm-worker-state.sh mints for an id-addressed run step counts, together with
# its whole `run: <id>` component. A parked, terminal, ci-monitoring, coarse
# `validating (background run)`, runless or unreadable verdict is not this
# evidence, because none of them proves a round is executing for a named run.
# On success it prints `<run-id> <running|fixing>`.
# Same cost and caveat as crew_absorb_class: one fm-worker-state.sh read.
crew_run_is_validating() {  # <id> -> "<run-id> <step>" on stdout
  local id=$1 line state src rest part step='' run=''
  [ -n "$id" ] || return 1
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) return 1 ;; esac
  state=${line#state: }; state=${state%% *}
  [ "$state" = working ] || return 1
  src=${line#*source: }; src=${src%% *}
  [ "$src" = run-step ] || return 1
  rest="$line · "
  while [ -n "$rest" ]; do
    part=${rest%% · *}
    rest=${rest#* · }
    case "$part" in
      'validating (running)') step=running ;;
      'validating (fixing)') step=fixing ;;
      "run: "?*) run=${part#run: } ;;
    esac
  done
  [ -n "$step" ] && [ -n "$run" ] || return 1
  case "$run" in *[[:space:]]*) return 1 ;; esac
  printf '%s %s\n' "$run" "$step"
}

# Directories excluded from the worktree write probe below, and the depth it walks.
# The excluded set is everything a supervisor read or a package manager can write
# without the crew doing any work - .git first, so firstmate's own read-only git
# commands against the worktree can never make the probe self-fulfilling - plus the
# large generated trees that would make the walk expensive. Both are overridable so
# a home with an unusual layout can widen or narrow the probe. The list is a skip
# list, so clearing it skips nothing and widens the walk to the whole depth-bounded
# tree; it never disables the probe, which would quietly cost the wedge detector a
# liveness input on a home that meant to widen it. Defaulted with the plain form so
# an explicitly empty value stays empty: clearing the knob in the environment is the
# documented way to ask for that wider walk, and treating empty as unset would hand
# the default skip list back to exactly the home that asked for more coverage.
FM_WORKTREE_WRITE_PRUNE=${FM_WORKTREE_WRITE_PRUNE-'.git node_modules .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox target dist build .next .cache vendor'}
FM_WORKTREE_WRITE_MAXDEPTH=${FM_WORKTREE_WRITE_MAXDEPTH:-6}

# Wall-clock seconds the probe's single walk may take. The walk runs synchronously
# inside the caller's poll loop at the exact moment an escalation would otherwise
# fire, and -xdev keeps it out of a nested mount but cannot help when the worktree
# root ITSELF sits on a hung network or container mount; unbounded, such a walk
# would wedge the very supervisor that exists to notice a wedge, stalling its
# heartbeat instead of escalating. Hitting the bound is a negative outcome like
# every other: it reads as no evidence, so the caller's escalation schedule is
# untouched and a stall that writes nothing still escalates on the existing
# schedule. The shared runner's bound contract is owned by bin/fm-timeout-lib.sh.
# Invalid values use the default; the check lives at the point of use so an
# in-process override gets it too.
FM_WORKTREE_WRITE_TIMEOUT=${FM_WORKTREE_WRITE_TIMEOUT:-10}

# 0 when some regular file under <id>'s recorded worktree is newer than
# <anchor-file>: positive evidence the crew is still producing work even though its
# rendered pane has gone quiet. This is the third liveness input the wedge detector
# has, after pane quietness and the run step, and it exists because neither of
# those can see a crew that is writing source, then tests, then documentation
# behind a static pane - the 2026-08-14 case of eight consecutive possible-wedge
# escalations against a crew that was demonstrably working the whole time.
#
# 1 for every other outcome, including an id with no recorded worktree, a worktree
# that is gone, a missing anchor, and a walk that fails or finds nothing. Absence of
# evidence therefore always leaves the caller's existing escalation schedule
# untouched, so a crew that writes nothing still escalates exactly as before.
#
# The anchor is the caller's own idle-window timer file, whose mtime already marks
# when the quiet window opened, so `-newer` needs no clock arithmetic, no temp
# file, and no portable mtime-setting. Not a pure status-file read (see the header):
# one pruned, depth-bounded, wall-clock-bounded walk per call, which callers must
# reach only when they are otherwise about to escalate, never on every poll. A walk
# that outlives FM_WORKTREE_WRITE_TIMEOUT is killed and reported as no evidence, so
# a hung mount costs the escalation nothing but the bound. -xdev holds that walk to the
# worktree's own filesystem rather than descending into a nested network or container
# mount, so a write that lands only under such a mount is one more negative outcome.
crew_worktree_written_since() {  # <id> <state> <anchor-file>
  local id=$1 state=$2 anchor=$3 wt kind name hit bound
  local -a names=() prune=()
  [ -n "$id" ] || return 1
  [ -f "$anchor" ] || return 1
  wt=$(grep '^worktree=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  kind=$(grep '^kind=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  case "$kind" in ""|ship|scout) ;; *) return 1 ;; esac
  read -r -a names <<< "$FM_WORKTREE_WRITE_PRUNE"
  for name in ${names[@]+"${names[@]}"}; do
    [ "${#prune[@]}" -eq 0 ] || prune+=( -o )
    prune+=( -name "$name" )
  done
  bound=$FM_WORKTREE_WRITE_TIMEOUT
  case "$bound" in ''|*[!0-9]*|0) bound=10 ;; esac
  if [ "${#prune[@]}" -gt 0 ]; then
    hit=$(fm_run_timed "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      \( "${prune[@]}" \) -prune -o -type f -newer "$anchor" -print -quit 2>/dev/null || true)
  else
    hit=$(fm_run_timed "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      -type f -newer "$anchor" -print -quit 2>/dev/null || true)
  fi
  [ -n "$hit" ]
}

# 0 (benign/absorb) if EVERY task referenced by a no-verb "signal:" wake is provably
# working; 1 (actionable/surface) if any is not, or no task can be resolved. Pass the
# same space-separated file list the caller classified with the span read above.
# Files are mapped to task ids by stripping the .status / .turn-ended suffix;
# a no-verb wake with nothing
# provably working must surface, so an empty/unresolvable list returns 1.
signal_crew_provably_working() {  # <file> ...
  local f base dir task seen=""
  for f in "$@"; do
    base=${f##*/}
    dir=${f%/*}
    [ "$dir" != "$f" ] || dir=.
    case "$base" in
      *.status)     task=${base%.status} ;;
      *.turn-ended) task=${base%.turn-ended} ;;
      *)            continue ;;
    esac
    [ -n "$task" ] || continue
    case " $seen " in *" $task "*) continue ;; esac
    seen="$seen $task"
    crew_is_provably_working "$task" || return 1
  done
  [ -n "$seen" ] || return 1
  return 0
}

# 0 (terminal/actionable) if a stale window's latest recognized status event is
# captain-relevant; 1 otherwise, including the no-status case. A 1 only means
# "non-terminal"; the always-on watcher then applies crew_is_provably_working,
# while the away-mode daemon applies its persistence recheck.
stale_is_terminal() {  # <window> <state>
  local win=$1 state=$2 last
  last=$(last_status_line "$state/$(window_to_task "$win" "$state").status")
  [ -n "$last" ] && status_is_captain_relevant "$last"
}
