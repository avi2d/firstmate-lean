#!/usr/bin/env bash
# Read and account for the local startup-memory budget; --help has the usage.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-startup-memory-budget-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-budget-lib.sh"

usage() {
  cat <<'EOF'
Read and account for the local startup-memory budget.
Usage:
  fm-startup-memory-budget.sh read
  fm-startup-memory-budget.sh report

`read` prints the one validated effective budget from
config/startup-memory-budget.  `report` prints the stable local estimate for
each startup-memory file, and their total. The registry counts the JSON file
the digest renders as one line per project.
Bootstrap owns default materialization; this command never creates or repairs
configuration, so an absent, malformed, symlinked, hardlinked, or otherwise
unsafe value is a concrete error rather than an inferred default.
EOF
}

print_error() {
  printf 'startup-memory-budget: %s\n' "$1" >&2
}

read_budget() {
  if ! fm_startup_memory_budget_read "$CONFIG" >/dev/null; then
    print_error "invalid config/$FM_STARTUP_MEMORY_BUDGET_FILE - $FM_STARTUP_MEMORY_BUDGET_ERROR"
    return 1
  fi
  printf '%s\n' "$FM_STARTUP_MEMORY_BUDGET_VALUE"
}

report() {
  local budget file total=0
  if ! budget=$(read_budget); then
    return 2
  fi

  printf 'estimator=ceil(UTF-8 bytes / 3) conservative-local-estimate\n'
  printf 'role=primary\n'
  printf 'effective_budget_tokens=%s\n' "$budget"
  for file in "${FM_STARTUP_MEMORY_FILES[@]}"; do
    if ! fm_startup_memory_measure_file "$(fm_startup_memory_file_path "$file" "$FM_ROOT" "$DATA")" >/dev/null; then
      print_error "$FM_STARTUP_MEMORY_BUDGET_ERROR"
      return 2
    fi
    total=$((total + FM_STARTUP_MEMORY_MEASURE_TOKENS))
    printf 'file=%s bytes=%s estimated_tokens=%s status=%s\n' \
      "$file" "$FM_STARTUP_MEMORY_MEASURE_BYTES" "$FM_STARTUP_MEMORY_MEASURE_TOKENS" \
      "$FM_STARTUP_MEMORY_MEASURE_PRESENCE"
  done
  printf 'total_estimated_tokens=%s\n' "$total"
  if fm_startup_memory_decimal_le "$total" "$budget"; then
    printf 'budget_status=within-budget\n'
  else
    printf 'budget_status=over-budget\n'
  fi
}

case "${1:-}" in
  read)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    read_budget
    ;;
  report)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    report
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
