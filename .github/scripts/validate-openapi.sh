#!/bin/bash
# Targeted structural validation of one or more OpenAPI 3.x JSON documents:
# resolvable local $refs and discriminator mappings, unique operationIds,
# defined security schemes, declared path parameters, valid parameters and
# responses, and the consolidation's security scoping (see openapi.jq). This is
# not full OpenAPI schema validation; lint-openapi.sh runs Redocly for that.
#
# Every problem fails validation unless its exact rule and JSON pointer are
# listed in the known-issues file (verified upstream defects that cannot be
# fixed here; tests/test-consolidate.sh checks each one exists in its source).
#
# Usage: validate-openapi.sh [--known-issues <file>] <spec.json> [<spec.json> ...]
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
known_issues="$script_dir/known-upstream-issues.json"
if [[ "${1:-}" == "--known-issues" ]]; then
  known_issues="$2"
  shift 2
fi

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 [--known-issues <file>] <spec.json> [<spec.json> ...]" >&2
  exit 2
fi

status=0
for spec in "$@"; do
  if ! report=$(jq -r -L "$script_dir" --slurpfile known "$known_issues" '
      include "openapi";
      [validation_problems] as $problems
      | ($known[0] | map("\(.rule) \(.pointer)")) as $allowed
      | ($problems[] | . as $p
          | if ($allowed | index("\($p.rule) \($p.pointer)")) then "KNOWN: [\(.rule)] \(.message) (\(.pointer))"
            else "ERROR: [\(.rule)] \(.message) (\(.pointer))" end),
        ($known[0][] | select(. as $k | $problems | map(select(.rule == $k.rule and .pointer == $k.pointer)) | length == 0)
          | "NOTE: known upstream issue no longer present, remove it from the known-issues file: [\(.rule)] \(.pointer)")
    ' "$spec"); then
    echo "INVALID: $spec (could not be processed)" >&2
    status=1
    continue
  fi
  errors=$(printf '%s\n' "$report" | grep '^ERROR: ' || true)
  others=$(printf '%s\n' "$report" | grep -E '^(KNOWN|NOTE): ' || true)
  if [[ -n "$others" ]]; then
    printf '%s\n' "$others" | sed "s|^|$spec: |"
  fi
  if [[ -n "$errors" ]]; then
    count=$(printf '%s\n' "$errors" | wc -l | tr -d ' ')
    echo "INVALID: $spec ($count error(s))" >&2
    printf '%s\n' "$errors" | head -n 50 | sed 's/^/  /' >&2
    status=1
  else
    echo "OK: $spec"
  fi
done

exit $status
