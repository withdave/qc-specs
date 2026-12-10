# Shared jq helpers for consolidating and validating OpenAPI 3.0 documents.
# Used by consolidate-openapi.sh and validate-openapi.sh via `jq -L .github/scripts 'include "openapi"; ...'`.

def http_methods: ["get", "put", "post", "delete", "options", "head", "patch", "trace"];
def is_method: . as $k | http_methods | index($k) != null;

def pointer_decode: gsub("~1"; "/") | gsub("~0"; "~");

# Prefix applied to every component name from a given source document.
def ns_name($api): "\($api)_\(.)";

# Rewrite a local component reference (including deep references such as
# #/components/schemas/Role/properties/id) into the source's namespace.
def ns_ref($api):
  if type == "string" and test("^#/components/[^/]+/[^/]+") then
    capture("^#/components/(?<t>[^/]+)/(?<n>[^/]+)(?<r>.*)$") as $m
    | "#/components/\($m.t)/\($m.n | ns_name($api))\($m.r)"
  else . end;

# Discriminator mapping values are references (or bare schema names), not $ref
# objects, so they need explicit rewriting. An implicit mapping is resolved by
# schema name, which namespacing would break, so it is made explicit from the
# oneOf/anyOf references using the original names as discriminator values.
def ns_discriminators($api):
  walk(
    if type == "object" and (.discriminator | type) == "object"
       and (.discriminator.propertyName | type) == "string" then
      if (.discriminator.mapping | type) == "object" then
        .discriminator.mapping |= map_values(
          if startswith("#") then ns_ref($api)
          elif test("^[A-Za-z0-9._-]+$") then ns_name($api)
          else . end)
      else
        [(.oneOf // .anyOf // [])[] | .["$ref"]? | strings
          | select(startswith("#/components/schemas/"))] as $refs
        | if ($refs | length) > 0 then
            .discriminator.mapping = ($refs | map({
              key: (ltrimstr("#/components/schemas/") | split("/")[0] | pointer_decode),
              value: ns_ref($api)
            }) | from_entries)
          else . end
      end
    else . end);

def ns_refs($api):
  walk(if type == "object" and (.["$ref"] | type) == "string" then .["$ref"] |= ns_ref($api) else . end);

def ns_security_requirements($api): map(with_entries(.key |= ns_name($api)));

def ns_links($api):
  if (.links | type) == "object" then
    .links |= map_values(if (.operationId | type) == "string" then .operationId |= ns_name($api) else . end)
  else . end;

# Only /api operations use the consolidated document's global BearerAuth.
def is_api_path: . == "/api" or startswith("/api/");

# OpenAPI's "no authentication" requirement. An empty array means the same,
# but openapi-to-postmanv2 ignores it and lets the request inherit the
# collection's bearer auth, so [{}] is used instead (converted to "No Auth").
def no_auth: [{}];

def ns_operation_security($api; $top_security; $path):
  if has("security") then
    .security |= (if . == [] then no_auth else ns_security_requirements($api) end)
  elif $top_security != null then
    .security = ($top_security | if . == [] then no_auth else ns_security_requirements($api) end)
  elif ($path | is_api_path) then .
  else .security = no_auth end;

# Security precedence: an operation's own declaration, then the source
# document's root declaration (both namespaced, never overridden), then the
# consolidated default: global BearerAuth for /api paths, none elsewhere.
def ns_operation($api; $top_security; $path):
  (if (.operationId | type) == "string" then .operationId |= ns_name($api) else . end)
  | ns_operation_security($api; $top_security; $path)
  | (if (.responses | type) == "object" then .responses |= map_values(ns_links($api)) else . end);

# operationIds must be unique; a source that repeats one gets a deterministic
# numeric suffix on later occurrences (document order). Generated suffixes skip
# every id already used in the document, so they cannot collide with an
# existing operationId such as foo_2.
def dedupe_operation_ids:
  [.paths | to_entries[] | .key as $p | .value | to_entries[]
    | select((.key | is_method) and (.value.operationId | type) == "string")
    | [$p, .key, .value.operationId]] as $ops
  | reduce $ops[] as $o
      ({doc: ., seen: {}, used: ($ops | map({key: .[2], value: true}) | from_entries)};
       . as $st
       | if $st.seen[$o[2]] then
           first(range(2; 1000000) | "\($o[2])_\(.)" | select($st.used[.] | not)) as $new
           | .doc.paths[$o[0]][$o[1]].operationId = $new
           | .used[$new] = true
         else .seen[$o[2]] = true end)
  | .doc;

# Namespace every component, reference, operationId and security scheme of one
# source document so it can be merged without collisions. Every operation's
# effective security is made explicit where it differs from the consolidated
# global BearerAuth (see ns_operation).
def namespace_document($api):
  .security as $top_security
  | ns_discriminators($api)
  | ns_refs($api)
  | .paths |= with_entries(.key as $path | .value |= with_entries(
      if (.key | is_method) then .value |= ns_operation($api; $top_security; $path) else . end))
  | dedupe_operation_ids
  | .components = ((.components // {}) | with_entries(
      .key as $type
      | .value |= with_entries(
          .key |= ns_name($api)
          | if $type == "responses" then .value |= ns_links($api)
            elif $type == "links" then .value |= (if (.operationId | type) == "string" then .operationId |= ns_name($api) else . end)
            else . end)));

def merge_path($api; $path; $item):
  if (.paths | has($path)) | not then
    .paths[$path] = $item
  else
    .paths[$path] as $existing
    | ([$item | keys[] | select(is_method)] - [$existing | keys[] | select(is_method)]) as $new_methods
    | if ($new_methods | length) != ([$item | keys[] | select(is_method)] | length) then
        error("Path collision: \($path) from \($api) redefines an existing operation")
      elif ($item | with_entries(select(.key | is_method | not))) != ($existing | with_entries(select(.key | is_method | not))) then
        error("Path collision: \($path) from \($api) has conflicting path-level fields")
      else
        .paths[$path] += ($item | with_entries(select(.key | is_method)))
      end
  end;

def merge_document($api; $doc):
  ($doc | namespace_document($api)) as $src
  | reduce ($src.paths // {} | to_entries[]) as $p (.; merge_path($api; $p.key; $p.value))
  | reduce ($src.components | to_entries[]) as $type (.;
      reduce ($type.value | to_entries[]) as $c (.;
        if (.components[$type.key] // {}) | has($c.key) then
          error("Component collision: components.\($type.key).\($c.key) from \($api)")
        else .components[$type.key][$c.key] = $c.value end))
  | if ($src.tags | type) == "array" then .tags = ((.tags // []) + $src.tags | unique_by(.name)) else . end;

# ---------------------------------------------------------------------------
# Validation: emits one human-readable string per problem found.

def resolve_pointer($doc):
  if startswith("#/") | not then null
  else
    reduce (ltrimstr("#/") | split("/") | map(pointer_decode))[] as $seg ($doc;
      if type == "object" then .[$seg]
      elif type == "array" and ($seg | test("^[0-9]+$")) then .[$seg | tonumber]
      else null end)
  end;

def deref($doc): if (.["$ref"] | type) == "string" then (.["$ref"] | resolve_pointer($doc)) else . end;

def operations:
  .paths // {} | to_entries[] | .key as $path | .value as $item
  | $item | to_entries[] | select(.key | is_method)
  | {path: $path, method: .key, op: .value, item: $item};

def pointer_escape: gsub("~"; "~0") | gsub("/"; "~1");
def to_pointer: "#/" + (map(tostring | pointer_escape) | join("/"));

def problem($rule; $path; $message): {rule: $rule, pointer: ($path | to_pointer), message: $message};

# Targeted structural checks for defects a merge can introduce (this is not a
# full OpenAPI schema validation; lint-openapi.sh runs Redocly for that).
# Emits one {rule, pointer, message} object per problem; rule names and
# pointers match Redocly's so known-upstream-issues.json can serve both tools.
def validation_problems:
  . as $doc
  | (if (.openapi | type) != "string" or (.openapi | startswith("3.") | not) then problem("struct"; ["openapi"]; "openapi version must be 3.x") else empty end),
    (if (.info.title | type) != "string" or (.info.version | type) != "string" then problem("struct"; ["info"]; "info.title and info.version are required") else empty end),
    (if (.paths | type) != "object" then problem("struct"; ["paths"]; "paths must be an object") else empty end),
    (.components // {} | to_entries[] | .key as $t | .value
      | if type != "object" then problem("struct"; ["components", $t]; "components.\($t) must be an object")
        else to_entries[] | select(.value | type != "object") | problem("struct"; ["components", $t, .key]; "components.\($t).\(.key) must be an object") end),
    (paths(type == "object" and has("$ref")) as $p | $doc | getpath($p) | .["$ref"]
      | if type != "string" then problem("struct"; $p + ["$ref"]; "Non-string $ref")
        elif (resolve_pointer($doc) == null) then problem("no-unresolved-refs"; $p + ["$ref"]; "Unresolved $ref \(.)")
        else empty end),
    (paths(type == "object" and (.discriminator | type) == "object" and (.discriminator.mapping | type) == "object") as $p
      | $doc | getpath($p) | .discriminator.mapping | to_entries[] | select(.value | type == "string")
      | select(.value as $v
          | if ($v | startswith("#")) then ($v | resolve_pointer($doc)) == null
            else ($doc.components.schemas // {} | has($v)) | not end)
      | problem("no-unresolved-refs"; $p + ["discriminator", "mapping", .key]; "Unresolved discriminator mapping \(.value)")),
    ([operations | select(.op.operationId | type == "string") | [.path, .method, .op.operationId]]
      | group_by(.[2])[] | select(length > 1) | .[1:][]
      | problem("operation-operationId-unique"; ["paths", .[0], .[1], "operationId"]; "Duplicate operationId \(.[2])")),
    (($doc.components.securitySchemes // {}) as $schemes
      | ((if ($doc.security | type) == "array" then $doc.security | to_entries[] | {path: ["security", .key], req: .value} else empty end),
         (operations | . as $o | .op.security // [] | to_entries[] | {path: ["paths", $o.path, $o.method, "security", .key], req: .value}))
      | .path as $sp | .req | keys[] | select(. as $name | ($schemes | has($name)) | not)
      | problem("security-defined"; $sp; "Security requirement references undefined scheme \(.)")),
    (operations
      | . as $o
      | ["paths", $o.path, $o.method] as $op_path
      | "\($o.method | ascii_upcase) \($o.path)" as $where
      | ([($o.item.parameters // [])[], ($o.op.parameters // [])[] | deref($doc)]) as $params
      | (($params[] | select(type != "object" or (.name | type) != "string" or (.in | type) != "string")
          | problem("struct"; $op_path + ["parameters"]; "\($where): parameter without name/in")),
         ([$o.path | scan("\\{([^}]+)\\}")[]] - [$params[] | objects | select(.in == "path") | .name] | .[]
          | problem("path-parameters-defined"; $op_path + ["parameters"]; "\($where): path parameter {\(.)} is not defined")),
         (if ($o.op.responses | type) != "object" or ($o.op.responses | length) == 0
          then problem("struct"; $op_path + ["responses"]; "\($where): no responses") else empty end),
         ($o.op.responses // {} | to_entries[] | .key as $code | .value | deref($doc)
          | if type != "object" or (.description | type) != "string"
            then problem("struct"; $op_path + ["responses", $code]; "\($where): response \($code) is not a valid response object") else empty end),
         (if ($o.op.security | type) == "array" and ($o.op.security | length) == 0 then
            problem("qc-operation-security"; $op_path + ["security"]; "\($where): empty security array is ignored by openapi-to-postmanv2; use [{}] for no authentication")
          elif (($doc.security // []) | length) > 0 and ($o.path | is_api_path | not) and ($o.op | has("security") | not) then
            problem("qc-operation-security"; $op_path; "\($where): non-/api operation would inherit the global security requirement")
          else empty end)));

# ---------------------------------------------------------------------------
# Postman preparation. These transforms are applied only to the copy of the
# consolidated spec that is fed to openapi-to-postmanv2; the published
# consolidated spec is left untouched. Each works around something the
# converter would otherwise silently drop:
#   - a response/request media type with no schema loses its whole response, so
#     it gets the equivalent empty schema ({} accepts any content);
#   - a parameter whose schema has an empty-array default (default: []) is
#     dropped entirely, so the (equivalent to absent) empty default is removed;
#   - Postman has no "deprecated" flag, so deprecated operations say so in their
#     description.
def media_types_have_schema:
  if type == "object" and (.content | type) == "object" then
    .content |= map_values(if type == "object" and has("schema") | not then . + {schema: {}} else . end)
  else . end;

def drop_empty_array_default:
  if type == "object" and (.schema | type) == "object" and .schema.default == [] then del(.schema.default) else . end;

def flag_deprecated:
  if type == "object" and .deprecated == true then
    .description = "**Deprecated.** This operation is deprecated and may be removed in future.\n\n" + (.description // "")
  else . end;

def postman_prepare_operation:
  (if (.responses | type) == "object" then .responses |= map_values(media_types_have_schema) else . end)
  | (if (.requestBody | type) == "object" then .requestBody |= media_types_have_schema else . end)
  | (if (.parameters | type) == "array" then .parameters |= map(drop_empty_array_default) else . end)
  | flag_deprecated;

def postman_prepare:
  (if (.paths | type) == "object" then
     .paths |= map_values(
       if type == "object" then
         (if (.parameters | type) == "array" then .parameters |= map(drop_empty_array_default) else . end)
         | with_entries(if (.key | is_method) then .value |= postman_prepare_operation else . end)
       else . end)
   else . end)
  | (if (.components.responses | type) == "object" then .components.responses |= map_values(media_types_have_schema) else . end)
  | (if (.components.requestBodies | type) == "object" then .components.requestBodies |= map_values(media_types_have_schema) else . end)
  | (if (.components.parameters | type) == "object" then .components.parameters |= map_values(drop_empty_array_default) else . end);
