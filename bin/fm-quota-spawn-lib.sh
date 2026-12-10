# shellcheck shell=bash

fm_quota_spawn_profiles() {
  local path=$1 harness=$2 model=$3 effort=$4 account=$5
  jq -c --arg harness "$harness" --arg model "$model" --arg effort "$effort" --arg account "$account" '
    def profiles($value): if ($value | type) == "array" then $value elif ($value | type) == "object" then [$value] else [] end;
    ([((.rules // [])[] | profiles(.use))[], profiles(.default // null)[]] |
      map(select(.harness == $harness and
        ((has("model") | not) or .model == $model) and
        ((has("effort") | not) or .effort == $effort) and
        ((.claude_account // "") as $named | $named == "" or $named == $account))))
  ' "$path"
}

fm_quota_spawn_assess() {
  local row=$1 model=$2 floor=$3
  jq -c --arg model "$model" --argjson floor "$floor" "$(fm_quota_assessment_jq)"'
    . as $row |
    (quota_applicable_rows($row; $model)) as $rows |
    (quota_runway_exhausted_rows($rows)) as $exhausted |
    (quota_profile_floor_state($floor; $row)) as $floor_state |
    ([quota_rows($row)[] | select(.scope == $floor.scope)] | first) as $floor_row |
    (if ($exhausted | length) > 0 then
       {blocked: true, reason: "quota exhausted now at \($exhausted[0].scope)", scope: $exhausted[0].scope}
     elif any($rows[]; .status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0) then
       ([$rows[] | select(.status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0)][0]) as $bad |
       {blocked: true, reason: "quota exhausted now at \($bad.scope)", scope: $bad.scope}
     elif $floor_state == "below" then
       {blocked: true, reason: "quota at \($floor.scope) below \($floor.min_percent)%", scope: $floor.scope, remaining: $floor_row.effectivePercentRemaining}
     elif $floor_state == "skipped" then
       (quota_floor_reset($floor; $row)) as $reset |
       {blocked: false, floor_state: $floor_state, floor_skipped: "profile floor \($floor.scope) below \($floor.min_percent)% skipped: window \($reset.windows | join(",")) resets at \($reset.resetsAt)"}
     else {blocked: false, floor_state: $floor_state} end) as $decision |
    ([quota_rows($row)[] | select(.scope == $decision.scope)] | first) as $blocking |
    (if $decision.remaining != null then $blocking.boundedBy
     elif $decision.blocked then [$exhausted[].limitingWindowIds[]] | unique
     else [] end) as $window_ids |
    ([$row.windows[] | select(.id as $id | $window_ids | index($id)) |
      select($decision.remaining == null or .percentRemaining < $floor.min_percent) | .resetsAt | values] | max) as $resets_at |
    $decision + {resetsAt: $resets_at, unmeasured: ($row == null or $floor_state == "unknown" or ($rows | length) == 0 or any($rows[]; .status != "known"))}
  ' <<< "$row"
}

fm_quota_spawn_gate_note() {
  printf '%s' "${FM_QUOTA_GATE_NOTE:-}"
}
fm_quota_spawn_gate() {
  local config=$1 harness=$2 model=$3 effort=$4 account=$5 override=$6
  local profiles count profile provider lane floor row missing assessment blocked=0 unmeasured=0 result reason reset floor_note='' skipped=''
  FM_QUOTA_GATE_NOTE=
  if [ ! -e "$config" ] && [ ! -L "$config" ]; then
    FM_QUOTA_GATE_NOTE='skipped:no dispatch profile file'
    printf '%s\n' 'quota gate skipped: config/worker-dispatch.json is absent' >&2
    return 0
  fi
  [ -f "$config" ] && [ -r "$config" ] || {
    echo "error: quota gate cannot read dispatch profiles at $config" >&2
    return 2
  }
  profiles=$(fm_quota_spawn_profiles "$config" "$harness" "$model" "$effort" "$account") || {
    echo "error: quota gate could not parse dispatch profiles at $config" >&2
    return 2
  }
  count=$(jq 'length' <<< "$profiles")
  if [ "$count" -eq 0 ]; then
    FM_QUOTA_GATE_NOTE='skipped:no matching dispatch profile'
    printf 'warning: this launch was not quota-checked: no profile in config/worker-dispatch.json matches harness=%s model=%s effort=%s%s; report it to the person unless a recorded person override chose this profile\n' \
      "$harness" "$model" "$effort" "${account:+ claude_account=$account}" >&2
    return 0
  fi
  local resolved_profiles='[]'
  while IFS= read -r profile; do
    if ! jq -e '
      ((has("provider") | not) or (.provider | type == "string" and test("^[a-z0-9]+(-[a-z0-9]+)*$"))) and
      ((has("floor") | not) or (.floor | type == "object" and (.scope | type == "string" and length > 0) and (.min_percent | type == "number" and . >= 0 and . <= 100)))
    ' <<< "$profile" >/dev/null; then
      echo 'error: a matching dispatch profile has a malformed provider or quota floor' >&2
      return 2
    fi
    provider=$(jq -r '.provider // empty' <<< "$profile")
    [ -n "$provider" ] || case "$harness" in
      claude|codex) provider=$harness ;;
      pi|pi-signed) provider=pi ;;
    esac
    [ -n "$provider" ] || {
      echo 'error: a matching profile has no provider mapping' >&2
      return 2
    }
    resolved_profiles=$(jq -cn --argjson profiles "$resolved_profiles" --argjson profile "$profile" --arg provider "$provider" '$profiles + [($profile + {_quota_provider: $provider})]') || return 2
  done < <(jq -c '.[]' <<< "$profiles")
  profiles=$(jq -c --argjson all "$resolved_profiles" '$all | map(. as $profile | if $profile.floor then .floor.min_percent = ([$all[] | select(._quota_provider == $profile._quota_provider and .floor.scope == $profile.floor.scope) | .floor.min_percent] | max) else . end)' <<< "$resolved_profiles") || return 2
  local subquo
  subquo=$(fm_subquo_snapshot)
  while IFS= read -r profile; do
    [ -n "$profile" ] || continue
    provider=$(jq -r '._quota_provider' <<< "$profile")
    lane=$(jq -rn --arg h "$harness" --arg m "$model" "$(fm_subquo_row_jq)"'subquo_lane($h; $m)')
    floor=$(jq -c '.floor // null' <<< "$profile")
    if [ -n "$account" ]; then
      provider=claude
      lane=$account
    fi
    row=$(fm_subquo_lookup "$subquo" "$provider" "$lane") || return 2
    missing=$(jq -r '.unavailable // empty' <<< "$row")
    if [ -n "$missing" ]; then
      printf 'quota gate could not measure %s%s: %s\n' "$provider" "${lane:+/$lane}" "$missing" >&2
      unmeasured=1
      continue
    fi
    assessment=$(fm_quota_spawn_assess "$row" "$model" "$floor") || {
      echo 'error: quota assessment rejected a matching profile or quota row' >&2
      return 2
    }
    [ "$(jq -r '.unmeasured' <<< "$assessment")" != true ] || unmeasured=1
    floor_note=$(jq -r '.floor_skipped // empty' <<< "$assessment")
    if [ -n "$floor_note" ] && [ "$floor_note" != "$skipped" ]; then
      skipped=$floor_note
      printf 'quota gate: %s\n' "$floor_note" >&2
    fi
    if [ "$(jq -r '.blocked' <<< "$assessment")" = true ]; then
      blocked=1
      reason=$(jq -r '.reason' <<< "$assessment")
      reset=$(jq -r '.resetsAt // "reset time unavailable"' <<< "$assessment")
      result="$reason; resets at $reset"
      break
    fi
  done < <(jq -c '.[]' <<< "$profiles")
  if [ "$blocked" = 1 ]; then
    if [ -n "$override" ]; then
      FM_QUOTA_GATE_NOTE="overridden:$override"
      printf 'quota gate override: %s (%s)\n' "$result" "$override" >&2
      return 0
    fi
    FM_QUOTA_GATE_NOTE="refused:$result"
    printf 'error: %s; provide --quota-override-reason with a concrete reason to proceed\n' "$result" >&2
    return 1
  fi
  if [ "$unmeasured" = 1 ]; then
    FM_QUOTA_GATE_NOTE='checked:unmeasured'
  elif [ -n "$skipped" ]; then
    FM_QUOTA_GATE_NOTE="checked:$skipped"
  else
    FM_QUOTA_GATE_NOTE='checked:available'
  fi
  return 0
}
