#!/bin/bash
# Regression tests for changelog.sh, run against the consolidated fixtures.
# Usage: .github/scripts/tests/test-changelog.sh
set -euo pipefail

tests_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(dirname "$tests_dir")"
fixtures="$tests_dir/fixtures/specs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }

# Assert that changelog output contains (or, with !, lacks) a literal line.
assert_line() {
  local description="$1" file="$2" negate="" line="$3"
  if [[ "$line" == "!"* ]]; then negate=1; line="${line:1}"; fi
  if grep -qxF -- "$line" "$file"; then
    if [[ -z "$negate" ]]; then pass "$description"; else fail "$description"; fi
  else
    if [[ -n "$negate" ]]; then pass "$description"; else fail "$description"; fi
  fi
}

base="$work/base.json"
"$scripts_dir/consolidate-openapi.sh" "$fixtures" "$base" >/dev/null

# Identical documents.
"$scripts_dir/changelog.sh" "$base" "$base" > "$work/same.md"
assert_line "identical documents report no changes" "$work/same.md" \
  "No operations were added, removed or changed."

# Added, removed, deprecated and changed (through a referenced schema).
jq '
  .paths["/api/v1/alpha/new"] = {get: {operationId: "alpha_newThing", summary: "New thing", responses: {"200": {description: "OK"}}}}
  | del(.paths["/api/v1/beta/things"].get)
  | .paths["/api/v1/shared"].post.deprecated = true
  | .components.schemas.alpha_Filter.properties.extra = {type: "string"}
' "$base" > "$work/next.json"
"$scripts_dir/changelog.sh" "$base" "$work/next.json" > "$work/next.md"
assert_line "summary line counts each kind" "$work/next.md" \
  "1 added, 1 removed, 2 changed, 1 newly deprecated."
assert_line "added operation is listed with its summary" "$work/next.md" \
  '- `GET /api/v1/alpha/new` — New thing'
assert_line "removed operation is listed" "$work/next.md" \
  '- `GET /api/v1/beta/things`'
assert_line "newly deprecated operation is listed" "$work/next.md" \
  '- `POST /api/v1/shared`'
assert_line "operation using a changed schema is listed as changed" "$work/next.md" \
  '- `GET /api/v1/alpha/items`'
assert_line "operation using a deep ref into a changed schema is listed as changed" "$work/next.md" \
  '- `GET /api/v1/shared`'
assert_line "unaffected operation is not listed" "$work/next.md" \
  '!- `POST /api/v1/beta/things/copy`'
if [[ $(grep -cxF -- '- `POST /api/v1/shared`' "$work/next.md") -eq 1 ]]; then
  pass "deprecation alone is not also reported as a change"
else
  fail "deprecation alone is not also reported as a change"
fi

# Only namespaced fields lose the source prefix: a property or literal value
# that merely starts with "alpha_" is compared as is.
jq '.components.schemas.alpha_Filter.properties.alpha_id = .components.schemas.alpha_Filter.properties.id
    | del(.components.schemas.alpha_Filter.properties.id)' "$base" > "$work/prop-renamed.json"
"$scripts_dir/changelog.sh" "$base" "$work/prop-renamed.json" > "$work/prop.md"
assert_line "renaming a property to a prefixed name is a change" "$work/prop.md" \
  '- `GET /api/v1/alpha/items`'
jq '.paths["/api/v1/alpha/items"].get.summary = "alpha_list"' "$base" > "$work/literal-a.json"
jq '.paths["/api/v1/alpha/items"].get.summary = "list"' "$base" > "$work/literal-b.json"
"$scripts_dir/changelog.sh" "$work/literal-a.json" "$work/literal-b.json" > "$work/literal.md"
assert_line "a literal value losing the prefix is a change" "$work/literal.md" \
  '- `GET /api/v1/alpha/items` — list'

# operationId is part of the comparison (it names generated client methods).
jq '.paths["/api/v1/alpha/items"].get.operationId = "alpha_fetchItems"' "$base" > "$work/opid.json"
"$scripts_dir/changelog.sh" "$base" "$work/opid.json" > "$work/opid.md"
assert_line "an operationId rename is a change" "$work/opid.md" \
  '- `GET /api/v1/alpha/items`'

# Section lists are capped.
"$scripts_dir/changelog.sh" "$base" "$work/next.json" 1 > "$work/capped.md"
assert_line "long sections are truncated" "$work/capped.md" "- …and 1 more"

# A document built before namespacing (single source, so no collisions) is
# the same API: removing the prefix must not show up as a change.
mkdir -p "$work/alpha-only"
cp "$fixtures/alpha.json" "$work/alpha-only/"
"$scripts_dir/consolidate-openapi.sh" "$work/alpha-only" "$work/alpha-ns.json" >/dev/null
jq '
  walk(
    if type == "object" then with_entries(.key |= sub("^alpha_"; ""))
    elif type == "string" then sub("^(?<a>#/components/[^/]+/)alpha_"; "\(.a)") | sub("^alpha_"; "")
    else . end)
' "$work/alpha-ns.json" > "$work/alpha-plain.json"
"$scripts_dir/changelog.sh" "$work/alpha-plain.json" "$work/alpha-ns.json" > "$work/prefix.md"
assert_line "namespacing alone is not reported as a change" "$work/prefix.md" \
  "No operations were added, removed or changed."

# Moving from a pre-namespacing document with real differences summarises
# instead of listing every operation.
jq '.components.schemas.Filter.properties.extra = {type: "string"}' "$work/alpha-plain.json" > "$work/alpha-plain-old.json"
"$scripts_dir/changelog.sh" "$work/alpha-plain-old.json" "$work/alpha-ns.json" > "$work/format.md"
if grep -qF "Component names are now prefixed with their source API" "$work/format.md" \
  && ! grep -qF -- '- `GET /api/v1/alpha/items`' "$work/format.md"; then
  pass "format change is summarised, not listed"
else
  fail "format change is summarised, not listed"
fi

if [[ $failures -gt 0 ]]; then
  echo "$failures test(s) failed" >&2
  exit 1
fi
echo "All changelog tests passed"
