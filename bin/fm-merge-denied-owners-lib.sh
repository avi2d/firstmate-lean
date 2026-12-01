#!/usr/bin/env bash

fm_merge_denied_owners() {
  local file=$1/merge-denied-owners
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 0
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf 'Firstmate merge policy: cannot read %s; refusing the operation.\n' "$file" >&2
    return 1
  fi
  LC_ALL=C awk '
    { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
    /^($|#)/ { next }
    /^[A-Za-z0-9._-]+$/ { print tolower($0); next }
    { bad = 1; exit }
    END { exit bad }
  ' "$file" || {
    printf 'Firstmate merge policy: cannot read a valid owner list from %s; refusing the operation.\n' "$file" >&2
    return 1
  }
}

fm_merge_owner_allowed() {
  local config=$1 owner=$2 owners normalized
  owners=$(fm_merge_denied_owners "$config") || return 1
  [ -n "$owner" ] && [ -n "$owners" ] || return 0
  normalized=$(printf '%s' "$owner" | LC_ALL=C tr '[:upper:]' '[:lower:]')
  if grep -Fqx -- "$normalized" <<<"$owners"; then
    printf 'Firstmate merge policy: owner %s is denied by %s/merge-denied-owners.\n' "$owner" "$config" >&2
    return 1
  fi
}
