#!/bin/bash
# Full OpenAPI validation of a JSON document with a pinned Redocly CLI
# (structural schema validation plus the rules in redocly.yaml). Error-level
# problems fail unless their exact rule and JSON pointer are listed in the
# known-issues file; warnings are summarised by rule.
# Requires Node.js (npx).
# Usage: lint-openapi.sh [--known-issues <file>] <spec.json>
set -euo pipefail

redocly_version="2.86.0"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
known_issues="$script_dir/known-upstream-issues.json"
if [[ "${1:-}" == "--known-issues" ]]; then
  known_issues="$2"
  shift 2
fi
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 [--known-issues <file>] <spec.json>" >&2
  exit 2
fi
spec="$1"

result="$(mktemp)"
trap 'rm -f "$result"' EXIT
# Redocly exits non-zero when it finds errors; the JSON report is reconciled below.
npx --yes "@redocly/cli@$redocly_version" lint --config "$script_dir/redocly.yaml" \
  --format=json --max-problems=100000 "$spec" > "$result" 2>/dev/null || true
if ! jq -e '.problems | type == "array"' "$result" >/dev/null 2>&1; then
  echo "INVALID: $spec (Redocly lint did not produce a report)" >&2
  exit 1
fi

jq -r --slurpfile known "$known_issues" '
  ($known[0] | map("\(.rule) \(.pointer)")) as $allowed
  | [.problems[] | {rule: .ruleId, severity, message, pointer: (.location[0].pointer // "")}] as $problems
  | ($problems | map(select(.severity == "warn")) | group_by(.rule)[] | "WARNING: [\(.[0].rule)] \(length) problem(s)"),
    ($problems[] | select(.severity == "error")
      | . as $p | if ($allowed | index("\($p.rule) \($p.pointer)")) then "KNOWN: [\(.rule)] \(.message) (\(.pointer))"
        else "ERROR: [\(.rule)] \(.message) (\(.pointer))" end)
' "$result" > "$result.report"

sed "s|^|$spec: |" < <(grep -E '^(WARNING|KNOWN): ' "$result.report" || true)
errors=$(grep '^ERROR: ' "$result.report" || true)
rm -f "$result.report"
if [[ -n "$errors" ]]; then
  count=$(printf '%s\n' "$errors" | wc -l | tr -d ' ')
  echo "INVALID: $spec ($count Redocly error(s))" >&2
  printf '%s\n' "$errors" | head -n 50 | sed 's/^/  /' >&2
  exit 1
fi
echo "OK (Redocly $redocly_version): $spec"
