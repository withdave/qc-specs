#!/bin/bash
# Describe what changed between two consolidated OpenAPI documents, as Markdown.
#
# Operations are matched by method and path (not operationId, which carries a
# source prefix that older releases do not have). An operation counts as
# changed when the operation itself, or any component it reaches through
# $ref (schemas, parameters, responses, ...), differs, including its
# operationId. The source prefix is removed only from the fields the
# consolidator namespaces, so namespacing alone is not reported as a change.
#
# Usage: changelog.sh <old.json> <new.json> [max items per section]
# Prints the Markdown to stdout. Exits 0 whether or not anything changed.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <old.json> <new.json> [max items per section]" >&2
  exit 2
fi
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
old="$1"
new="$2"
max_items="${3:-100}"

jq -n -r -L "$script_dir" --slurpfile old "$old" --slurpfile new "$new" --argjson max "$max_items" '
  include "openapi";

  # Every internal component reference string inside a value.
  def refs_in: [.. | strings | select(startswith("#/components/"))] | unique;

  # The component a (possibly deep) reference lives in: #/components/<type>/<name>.
  def component_of: capture("^(?<c>#/components/[^/]+/[^/]+)").c;

  # Components reachable from an operation, following references transitively.
  def closure($doc; $graph):
    {seen: {}, queue: (refs_in | map(component_of? // empty) | unique)}
    | until(.queue | length == 0;
        .queue[0] as $r | .queue |= .[1:]
        | if .seen[$r] then .
          else .seen[$r] = true | .queue += ($graph[$r] // [])
          end)
    | .seen | keys;

  # Built by the namespacing consolidator: every operationId and component
  # name carries a "<source>_" prefix.
  def namespaced:
    ([operations | .op.operationId | strings | test("^[a-z0-9-]+_")] | all)
    and ([.components.schemas // {} | keys[] | test("^[a-z0-9-]+_")] | all);

  # Undo the consolidator namespacing (see namespace_document in openapi.jq)
  # so documents built before and after it compare equal. Only the fields it
  # rewrites are touched: $ref values, discriminator mappings, operationIds,
  # link operationIds and security requirement names. Property names and
  # literal values are compared as they are. $src is null for a document
  # built before namespacing, which makes all of these no-ops.
  def un_name($src): if $src == null then . else sub("^" + $src + "_"; "") end;
  def un_ref($src):
    if $src == null then . else sub("^(?<a>#/components/[^/]+/)" + $src + "_"; "\(.a)") end;
  def un_links($src):
    if (.links | type) == "object" then
      .links |= map_values(if (.operationId | type) == "string" then .operationId |= un_name($src) else . end)
    else . end;
  def normalize($src):
    walk(
      if type == "object" then
        (if (.["$ref"] | type) == "string" then .["$ref"] |= un_ref($src) else . end)
        | (if (.discriminator | type) == "object" and (.discriminator.propertyName | type) == "string"
              and (.discriminator.mapping | type) == "object" then
             .discriminator.mapping |= map_values(if startswith("#") then un_ref($src) else un_name($src) end)
           else . end)
      else . end);
  # operationId stays in the comparison (minus the prefix): renaming it
  # renames generated client methods.
  def normalize_operation($src):
    del(.deprecated)
    | (if (.operationId | type) == "string" then .operationId |= un_name($src) else . end)
    | (if (.security | type) == "array" then .security |= map(with_entries(.key |= un_name($src))) else . end)
    | (if (.responses | type) == "object" then .responses |= map_values(un_links($src)) else . end)
    | normalize($src);
  def normalize_component($key; $src):
    (if ($key | startswith("#/components/responses/")) then un_links($src)
     elif ($key | startswith("#/components/links/")) and (.operationId | type) == "string" then .operationId |= un_name($src)
     else . end)
    | normalize($src);

  # One record per operation: summary, deprecation and a comparable signature.
  def index_ops:
    . as $doc
    | namespaced as $ns
    | ([.components // {} | to_entries[] | .key as $t | .value | to_entries[]
        | {key: "#/components/\($t)/\(.key)", value: (.value | refs_in | map(component_of? // empty) | unique)}]
       | from_entries) as $graph
    | [operations
       | (if $ns then (.op.operationId // "" | capture("^(?<s>[a-z0-9-]+)_").s? // null) else null end) as $src
       | ((.item.parameters // []) as $pp | .op + {"x-path-parameters": $pp}) as $op
       | {
           key: "\(.method | ascii_upcase) \(.path)",
           value: {
             summary: (.op.summary // ""),
             deprecated: (.op.deprecated == true),
             signature: {
               op: ($op | normalize_operation($src)),
               components: ([$op | closure($doc; $graph)[] as $c
                 | {key: ($c | un_ref($src)), value: ($c | resolve_pointer($doc) | normalize_component($c; $src))}]
                 | from_entries)
             }
           }
         }]
    | from_entries;

  def line: "- `\(.key)`" + (if .value.summary != "" then " — \(.value.summary)" else "" end);
  def section($title; $items):
    if ($items | length) == 0 then empty
    else
      "### \($title) (\($items | length))\n\n"
      + ([$items[:$max][] | line] | join("\n"))
      + (if ($items | length) > $max then "\n- …and \(($items | length) - $max) more" else "" end)
      + "\n"
    end;

  ($old[0] | index_ops) as $o
  | ($new[0] | index_ops) as $n
  | ($n | to_entries | map(select($o[.key] == null))) as $added
  | ($o | to_entries | map(select($n[.key] == null))) as $removed
  | ($n | to_entries | map(select($o[.key] != null))) as $common
  | ($common | map(select(.value.deprecated and ($o[.key].deprecated | not)))) as $deprecated
  | ($common | map(select((.value.deprecated | not) and $o[.key].deprecated))) as $undeprecated
  | ($common | map(select(.value.signature != $o[.key].signature))) as $changed
  # Before namespacing, same-named components from different APIs overwrote
  # each other, so most operations differ from an older document. Listing
  # them all would bury the real changes.
  | (($old[0] | namespaced | not) and ($new[0] | namespaced)) as $format_change
  | if ([$added, $removed, $deprecated, $undeprecated, $changed] | map(length) | add) == 0 then
      "No operations were added, removed or changed."
    else
      ([
        "\($added | length) added, \($removed | length) removed, \($changed | length) changed, \($deprecated | length) newly deprecated.\n",
        section("Added"; $added),
        section("Removed"; $removed),
        section("Newly deprecated"; $deprecated),
        section("No longer deprecated"; $undeprecated),
        if $format_change then
          "### Changed\n\nComponent names are now prefixed with their source API (for example `apps_Filter`), and components that previously collided across APIs are kept separate, so \($changed | length) operations reference different definitions than before. Code generated from earlier releases will need regenerating.\n"
        else section("Changed"; $changed) end
      ] | join("\n"))
    end
'
