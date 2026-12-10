#!/bin/bash
# Convert an OpenAPI document to a Postman collection with openapi-to-postmanv2.
# The document is first passed through postman_prepare (see openapi.jq) so the
# converter does not drop responses or parameters, and optional query
# parameters are generated disabled so a request sent as-is does not carry
# placeholder values such as limit=<integer>. Required parameters stay enabled.
# If a changelog (Markdown, from release-changelog.sh) is given, it is added to
# the collection description under "Latest changes".
# Requires openapi2postmanv2 (npm install -g openapi-to-postmanv2).
# Usage: generate-postman.sh <openapi.json> <postman.json> [changelog.md]
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <openapi.json> <postman.json> [changelog.md]" >&2
  exit 2
fi
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
spec="$1"
output="$2"
changelog="${3:-}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [[ -n "$changelog" ]]; then
  jq -L "$script_dir" --rawfile changelog "$changelog" '
    include "openapi";
    postman_prepare
    | .info.description += "\n\n## Latest changes (v\(.info.version))\n\n\($changelog)"
  ' "$spec" > "$work/postman-spec.json"
else
  jq -L "$script_dir" 'include "openapi"; postman_prepare' "$spec" > "$work/postman-spec.json"
fi
openapi2postmanv2 -s "$work/postman-spec.json" -o "$output" \
  -O enableOptionalParameters=false >/dev/null

if ! jq -e '(.item | type == "array") and (.item | length) > 0' "$output" >/dev/null 2>&1; then
  echo "ERROR: openapi2postmanv2 did not produce a collection for $spec" >&2
  exit 1
fi
echo "Postman collection written to $output"
