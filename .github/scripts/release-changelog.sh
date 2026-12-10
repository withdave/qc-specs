#!/bin/bash
# Write the changelog for a release: what changed in <spec> compared with the
# spec attached to the newest GitHub release older than <version>.
# Writes a short note instead when there is no earlier release to compare.
# Requires gh with GH_TOKEN set.
# Usage: release-changelog.sh <version> <spec> <output.md>
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 <version> <spec> <output.md>" >&2
  exit 2
fi
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
version="$1"
spec="$2"
output="$3"

if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: version '$version' is not in x.y.z format" >&2
  exit 1
fi

# Fetched on its own so that a GitHub API or auth failure stops the job
# instead of looking like "no earlier release".
tags=$(gh release list --limit 100 --json tagName --jq '.[].tagName')

# Newest vX.Y.Z tag that sorts below this version (ignores the release for
# this version itself, if it already exists). Empty when there is none.
previous=$(printf '%s\n' "$tags" \
  | sed -n 's/^v\([0-9]*\.[0-9]*\.[0-9]*\)$/\1/p' \
  | { cat; echo "$version"; } | sort -t. -k1,1n -k2,2n -k3,3n -u \
  | awk -v v="$version" '$0 == v { print prev; exit } { prev = $0 }')

if [[ -z "$previous" ]]; then
  echo "No earlier release found to compare with." > "$output"
  echo "No release before v$version; wrote placeholder changelog"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
gh release download "v$previous" --pattern "qlik-cloud.json" --output "$work/previous.json"

{
  echo "Compared with v$previous:"
  echo
  "$script_dir/changelog.sh" "$work/previous.json" "$spec"
} > "$output"
echo "Changelog v$previous -> v$version written to $output"
