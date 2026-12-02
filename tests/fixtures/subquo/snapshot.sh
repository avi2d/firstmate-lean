# shellcheck shell=bash
subquo_fixture() {
  jq -n --argjson accounts "$1" '
    def iso: todateiso8601 | sub("Z$"; ".000Z");
    (now | floor) as $now |
    {version: "subquo.v1", writtenAt: ($now | iso), accounts: ($accounts | map(
      if has("observation") then .
      else {id, provider, observation: {status: "fresh", source: "provider",
        observedAt: ($now | iso), validUntil: ([$now + 120,
          (.windows[] | .resetsAt // empty | sub("[.][0-9]+Z$"; "Z") | fromdateiso8601)] | min | iso), windows}}
      end))}
  '
}

fake_subquo_file() {
  cat > "$1/subquo" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'read --json' ] || exit 2
cat "$(dirname "$0")/subquo.json"
SH
  chmod +x "$1/subquo"
}
