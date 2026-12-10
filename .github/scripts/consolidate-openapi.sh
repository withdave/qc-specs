#!/bin/bash
# Merge every OpenAPI spec in a directory into a single consolidated document.
#
# Each source document is namespaced before merging: all component types
# (schemas, parameters, responses, headers, examples, ...) are renamed to
# "<source>_<Name>" and every reference in that source is rewritten to match,
# so same-named components from different APIs can never overwrite each other.
# operationIds and source security schemes are namespaced the same way. Path
# or component collisions abort the merge, and the result is validated before
# it is written.
#
# Security: security declared by a source (on an operation or at its root) is
# kept on each operation. Otherwise /api operations inherit the global
# BearerAuth, and all other operations (/login, /oauth, /.well-known, ...) get
# an explicit no-auth requirement, `security: [{}]`.
#
# Usage: consolidate-openapi.sh [specs_dir] [output_file]
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
specs_dir="${1:-specs}"
output_file="${2:-consolidated/qlik-cloud.json}"

mkdir -p "$(dirname "$output_file")"

# Get current version from the existing output (if any) and increment patch
default_version="1.0.0"
if [[ -f "$output_file" ]]; then
  current_version=$(jq -r '.info.version' "$output_file" 2>/dev/null || echo "$default_version")
else
  current_version="$default_version"
fi
echo "Detected current version: $current_version"
if [[ "$current_version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  new_version="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
else
  new_version="$default_version"
fi
echo "New version to be written: $new_version"

shopt -s nullglob
spec_files=()
while IFS= read -r file; do
  spec_files+=("$file")
done < <(printf '%s\n' "$specs_dir"/*.json | LC_ALL=C sort)
if [[ ${#spec_files[@]} -eq 0 ]]; then
  echo "ERROR: no specs found in $specs_dir" >&2
  exit 1
fi
for spec_file in "${spec_files[@]}"; do
  echo "Processing: $(basename "$spec_file" .json)"
done

tmp_output="$(mktemp)"
trap 'rm -f "$tmp_output"' EXIT

# The base document is a jq literal inside a single-quoted program, so nothing
# in it (e.g. Markdown backticks) is subject to shell expansion.
jq -n -L "$script_dir" --arg version "$new_version" '
  include "openapi";
  {
    openapi: "3.0.3",
    info: {
      title: "Qlik Cloud",
      description: "Consolidated OpenAPI specification for published Qlik Cloud APIs.\n\nSee [withdave/qc-specs](https://github.com/withdave/qc-specs) for detailed configuration steps.\n\n## Authentication\n\nEndpoints on the `/api` path in this collection support authentication via API key or OAuth2. Use API key authentication if you want to get started fast or access content as your interactive user, or OAuth2 Machine-to-Machine authentication for the best security and deeper integration.",
      version: $version,
      contact: {
        name: "Dave Channon",
        url: "https://github.com/withdave/qc-specs"
      }
    },
    servers: [
      {
        url: "https://{tenant}.{region}.qlikcloud.com",
        description: "Your Qlik Cloud tenant URL",
        variables: {
          region: {default: "us", description: "The region the tenant is hosted in"},
          tenant: {default: "your-tenant", description: "Name of the tenant that will be called"}
        }
      }
    ],
    security: [{BearerAuth: []}],
    paths: {},
    components: {
      securitySchemes: {
        BearerAuth: {type: "http", scheme: "bearer", bearerFormat: "JWT"}
      },
      schemas: {}
    }
  } as $base
  | reduce inputs as $doc ($base;
      merge_document(input_filename | split("/") | last | sub("\\.json$"; ""); $doc))
' "${spec_files[@]}" > "$tmp_output"

"$script_dir/validate-openapi.sh" "$tmp_output"

mv "$tmp_output" "$output_file"
trap - EXIT

echo "Consolidated OpenAPI specification created successfully"
echo "Files created:"
echo "  - $output_file"
