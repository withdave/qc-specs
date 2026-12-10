#!/bin/bash
# Regression tests for consolidate-openapi.sh and validate-openapi.sh. If
# openapi2postmanv2 is on PATH, the fixture output is also converted to check
# Postman auth behaviour.
# Usage: .github/scripts/tests/test-consolidate.sh
set -euo pipefail

tests_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(dirname "$tests_dir")"
repo_root="$(cd "$scripts_dir/../.." && pwd)"
fixtures="$tests_dir/fixtures/specs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }

# Assert a jq expression evaluates to true against a JSON file.
assert_jq() {
  local description="$1" file="$2" expression="$3"
  if jq -e "$expression" "$file" >/dev/null 2>&1; then pass "$description"; else fail "$description"; fi
}

out="$work/out.json"
if "$scripts_dir/consolidate-openapi.sh" "$fixtures" "$out" >"$work/log" 2>&1; then
  pass "consolidation of fixtures succeeds and validates"
else
  cat "$work/log" >&2
  fail "consolidation of fixtures succeeds and validates"
  exit 1
fi

# Conflicting schema names stay separate and each source keeps its own definition.
assert_jq "conflicting Filter schemas are both preserved" "$out" '
  (.components.schemas.alpha_Filter.properties | keys) == ["id", "name"] and
  (.components.schemas.beta_Filter.properties | keys) == ["filter"] and
  (.components.schemas | has("Filter") | not)'
assert_jq "conflicting Errors schemas keep their types" "$out" '
  .components.schemas.alpha_Errors.type == "array" and
  .components.schemas.alpha_Errors.items["$ref"] == "#/components/schemas/alpha_Error" and
  .components.schemas.beta_Errors.type == "object"'
assert_jq "operations reference their own source schemas" "$out" '
  .paths["/api/v1/alpha/items"].get.responses["200"].content["application/json"].schema.items["$ref"] == "#/components/schemas/alpha_Filter" and
  .paths["/api/v1/beta/things"].get.responses["200"].content["application/json"].schema["$ref"] == "#/components/schemas/beta_Filter"'
assert_jq "deep component references are rewritten" "$out" '
  .paths["/api/v1/shared"].get.responses["200"].content["application/json"].schema["$ref"] == "#/components/schemas/alpha_Filter/properties/name"'

# Reusable parameters, responses, headers and examples are kept and referenced.
assert_jq "reusable parameters are preserved per source" "$out" '
  .components.parameters.alpha_Limit.schema.maximum == 100 and
  .components.parameters.beta_Limit.schema.maximum == 1000 and
  .paths["/api/v1/alpha/items"].get.parameters == [{"$ref": "#/components/parameters/alpha_Limit"}] and
  .paths["/api/v1/beta/things"].get.parameters == [{"$ref": "#/components/parameters/beta_Limit"}]'
assert_jq "path-level parameters are rewritten" "$out" '
  .paths["/api/v1/alpha/items/{itemId}"].parameters == [{"$ref": "#/components/parameters/alpha_ItemId"}]'
assert_jq "reusable responses are preserved per source" "$out" '
  .components.responses.alpha_NotFound.description == "Not found" and
  .components.responses.beta_NotFound.description == "Beta not found" and
  .paths["/api/v1/alpha/items"].get.responses["404"]["$ref"] == "#/components/responses/alpha_NotFound" and
  .paths["/api/v1/beta/things"].get.responses["404"]["$ref"] == "#/components/responses/beta_NotFound" and
  .components.responses.beta_NotFound.content["application/json"].schema["$ref"] == "#/components/schemas/beta_Errors"'
assert_jq "reusable headers are preserved per source" "$out" '
  .components.headers.alpha_RequestId.schema.type == "string" and
  .components.headers.beta_RequestId.schema.type == "integer" and
  .components.responses.alpha_NotFound.headers["x-request-id"]["$ref"] == "#/components/headers/alpha_RequestId" and
  .components.responses.beta_NotFound.headers["x-request-id"]["$ref"] == "#/components/headers/beta_RequestId"'
assert_jq "reusable examples are preserved" "$out" '
  .components.examples.alpha_FilterExample.value[0].name == "first" and
  .paths["/api/v1/alpha/items"].get.responses["200"].content["application/json"].examples.one["$ref"] == "#/components/examples/alpha_FilterExample"'
assert_jq "implicit discriminator mapping is made explicit" "$out" '
  .components.schemas.alpha_Shape.discriminator.mapping == {
    "Circle": "#/components/schemas/alpha_Circle",
    "Square": "#/components/schemas/alpha_Square"}'

# Paths and operations.
assert_jq "all paths are present" "$out" '
  (.paths | keys) == ["/api/v1/alpha/items", "/api/v1/alpha/items/{itemId}", "/api/v1/beta/things", "/api/v1/beta/things/copy", "/api/v1/shared", "/login/alpha", "/oauth/beta/token"]'
assert_jq "same path from different sources merges disjoint methods" "$out" '
  (.paths["/api/v1/shared"] | keys) == ["get", "post"] and
  .paths["/api/v1/shared"].post.responses["201"].content["application/json"].schema["$ref"] == "#/components/schemas/beta_Errors"'
assert_jq "operationIds are namespaced and unique" "$out" '
  [.paths[][] | objects | .operationId | strings] | sort == ["alpha_alphaLogin", "alpha_getItem", "alpha_getShared", "alpha_listItems", "beta_betaToken", "beta_getThing", "beta_getThing_2", "beta_listItems", "beta_postShared"]'
# Generated suffixes must not collide with an operationId that already exists.
dedupe_out="$(jq -n -c -L "$scripts_dir" 'include "openapi";
  {paths: {"/a": {get: {operationId: "foo"}, post: {operationId: "foo"}, put: {operationId: "foo_2"}, delete: {operationId: "foo"}}}}
  | dedupe_operation_ids | [.paths["/a"][].operationId]')"
if [[ "$dedupe_out" == '["foo","foo_3","foo_2","foo_4"]' ]]; then
  pass "generated operationId suffixes skip ids that already exist"
else
  fail "generated operationId suffixes skip ids that already exist (got $dedupe_out)"
fi
# Postman preparation touches only what the converter would otherwise drop.
prep_out="$work/prep.json"
jq -n -L "$scripts_dir" 'include "openapi";
  {openapi: "3.0.3", info: {title: "t", version: "1"}, paths: {
    "/a": {get: {deprecated: true, description: "Old.",
      parameters: [{name: "p", in: "query", schema: {type: "array", items: {type: "string"}, default: []}},
                   {name: "q", in: "query", schema: {type: "array", items: {type: "string"}, default: ["x"]}}],
      responses: {"200": {description: "ok", content: {"application/json": {}}},
                  "201": {description: "ok", content: {"application/json": {schema: {type: "object", properties: {content: {type: "string"}}}}}}}},
     post: {requestBody: {content: {"application/json": {}}}, responses: {"204": {description: "none"}}}}},
   components: {schemas: {S: {type: "object", properties: {content: {type: "object", properties: {name: {type: "string"}}}}}}}}
  | postman_prepare' > "$prep_out"
assert_jq "Postman prep gives schema-less media types an empty schema" "$prep_out" '
  .paths["/a"].get.responses["200"].content["application/json"].schema == {} and
  .paths["/a"].post.requestBody.content["application/json"].schema == {}'
assert_jq "Postman prep leaves schemas, including properties named content, untouched" "$prep_out" '
  .paths["/a"].get.responses["201"].content["application/json"].schema.properties.content == {type: "string"} and
  .components.schemas.S.properties.content == {type: "object", properties: {name: {type: "string"}}}'
assert_jq "Postman prep drops only empty-array parameter defaults" "$prep_out" '
  (.paths["/a"].get.parameters[0].schema | has("default") | not) and
  .paths["/a"].get.parameters[1].schema.default == ["x"]'
assert_jq "Postman prep flags deprecated operations" "$prep_out" '
  (.paths["/a"].get.description | startswith("**Deprecated.**") and endswith("Old.")) and
  (.paths["/a"].post | has("description") | not)'
assert_jq "link operationIds follow the renamed operation" "$out" '
  .paths["/api/v1/alpha/items"].get.responses["200"].links.self.operationId == "alpha_getItem"'

# Security.
assert_jq "global bearer auth scheme is defined" "$out" '
  .security == [{"BearerAuth": []}] and .components.securitySchemes.BearerAuth.scheme == "bearer"'
assert_jq "source security schemes are namespaced" "$out" '
  .components.securitySchemes.alpha_ApiKey.type == "apiKey"'
assert_jq "source-level security is pushed down to its operations, including non-/api paths" "$out" '
  .paths["/api/v1/alpha/items"].get.security == [{"alpha_ApiKey": []}] and
  .paths["/api/v1/shared"].get.security == [{"alpha_ApiKey": []}] and
  .paths["/login/alpha"].get.security == [{"alpha_ApiKey": []}]'
assert_jq "explicit no-auth operation override is preserved as [{}]" "$out" '
  .paths["/api/v1/alpha/items/{itemId}"].get.security == [{}]'
assert_jq "unsecured /api operations inherit the global bearer scheme" "$out" '
  [.paths["/api/v1/beta/things"][], .paths["/api/v1/shared"].post | has("security")] | any | not'
assert_jq "unsecured non-/api operations explicitly require no auth" "$out" '
  .paths["/oauth/beta/token"].post.security == [{}]'

# Metadata is not subject to shell expansion.
assert_jq "info.description keeps literal Markdown" "$out" '
  .info.description | contains("Endpoints on the `/api` path")'

# A path+method defined by two sources must abort the merge.
mkdir -p "$work/collide"
cp "$fixtures"/*.json "$work/collide/"
jq '.paths = {"/api/v1/alpha/items": {"get": {"responses": {"200": {"description": "OK"}}}}}' \
  "$fixtures/beta.json" > "$work/collide/gamma.json"
if "$scripts_dir/consolidate-openapi.sh" "$work/collide" "$work/collide-out.json" >"$work/log" 2>&1; then
  fail "duplicate path+method aborts the merge"
elif grep -q "Path collision: /api/v1/alpha/items" "$work/log" && [[ ! -f "$work/collide-out.json" ]]; then
  pass "duplicate path+method aborts the merge"
else
  cat "$work/log" >&2
  fail "duplicate path+method aborts the merge"
fi

# The validator must reject the defects produced by the previous merge.
jq '.components = {schemas: .components.schemas}
    | .paths["/api/v1/beta/things"].post.operationId = "alpha_listItems"' "$out" > "$work/broken.json"
if "$scripts_dir/validate-openapi.sh" "$work/broken.json" >"$work/log" 2>&1; then
  fail "validator rejects dangling refs, schemes and duplicate operationIds"
elif grep -q "Unresolved \$ref #/components/parameters/alpha_Limit" "$work/log" &&
     grep -q "Unresolved \$ref #/components/responses/beta_NotFound" "$work/log" &&
     grep -q "undefined scheme BearerAuth" "$work/log" &&
     grep -q "Duplicate operationId alpha_listItems" "$work/log"; then
  pass "validator rejects dangling refs, schemes and duplicate operationIds"
else
  cat "$work/log" >&2
  fail "validator rejects dangling refs, schemes and duplicate operationIds"
fi

# Validation problems are errors unless their exact rule + pointer is a known
# upstream issue; newly introduced defects of the same kind still fail.
expect_invalid() {
  local description="$1" pattern="$2"
  shift 2
  if "$scripts_dir/validate-openapi.sh" "$@" >"$work/log" 2>&1; then
    fail "$description"
  elif grep -q -- "$pattern" "$work/log"; then
    pass "$description"
  else
    cat "$work/log" >&2
    fail "$description"
  fi
}
jq '.paths["/api/v1/beta/things/{thingId}"] = {"get": {"responses": {"200": {"description": "OK"}}}}' "$out" > "$work/path-param.json"
expect_invalid "new undefined path parameter fails validation" \
  'ERROR: \[path-parameters-defined\] GET /api/v1/beta/things/{thingId}' "$work/path-param.json"
param_pointer='#/paths/~1api~1v1~1beta~1things~1{thingId}/get/parameters'
jq -n --arg p "$param_pointer" '[{rule: "path-parameters-defined", pointer: $p}]' > "$work/known.json"
if "$scripts_dir/validate-openapi.sh" --known-issues "$work/known.json" "$work/path-param.json" >"$work/log" 2>&1 &&
   grep -q "KNOWN: \[path-parameters-defined\]" "$work/log"; then
  pass "exactly matching known issue is reported but does not fail"
else
  cat "$work/log" >&2
  fail "exactly matching known issue is reported but does not fail"
fi
jq '.paths["/api/v1/beta/other/{otherId}"] = {"get": {"responses": {"200": {"description": "OK"}}}}' "$work/path-param.json" > "$work/path-param2.json"
expect_invalid "known issue does not excuse the same rule elsewhere" \
  'ERROR: \[path-parameters-defined\] GET /api/v1/beta/other/{otherId}' --known-issues "$work/known.json" "$work/path-param2.json"
jq '.components.schemas.alpha_Shape.discriminator.mapping.Triangle = "#/components/schemas/alpha_Triangle"' "$out" > "$work/mapping.json"
expect_invalid "new unresolved discriminator mapping fails validation" \
  'ERROR: \[no-unresolved-refs\] Unresolved discriminator mapping #/components/schemas/alpha_Triangle' "$work/mapping.json"
jq 'del(.paths["/oauth/beta/token"].post.security)' "$out" > "$work/leak.json"
expect_invalid "non-/api operation inheriting global bearer fails validation" \
  'ERROR: \[qc-operation-security\] POST /oauth/beta/token' "$work/leak.json"
jq '.paths["/api/v1/beta/things"].get.security = []' "$out" > "$work/empty-security.json"
expect_invalid "empty operation security array fails validation" \
  'ERROR: \[qc-operation-security\] GET /api/v1/beta/things: empty security array' "$work/empty-security.json"

# Each allowed upstream issue must genuinely exist in its unmodified source spec.
while IFS=$'\t' read -r source rule pointer; do
  description="known issue [$rule] $pointer exists in specs/$source.json"
  if jq -e -L "$scripts_dir" --arg rule "$rule" --arg pointer "$pointer" \
      'include "openapi"; [validation_problems | select(.rule == $rule and .pointer == $pointer)] | length > 0' \
      "$repo_root/specs/$source.json" >/dev/null 2>&1; then
    pass "$description"
  else
    fail "$description"
  fi
done < <(jq -r '.[] | [.source, .rule, .sourcePointer] | @tsv' "$scripts_dir/known-upstream-issues.json")

# Postman auth: /api inherits collection bearer, non-API is No Auth, explicit
# source schemes are kept.
if command -v openapi2postmanv2 >/dev/null 2>&1; then
  "$scripts_dir/generate-postman.sh" "$out" "$work/postman.json" >/dev/null
  assert_jq "Postman request auth follows each operation's security" "$work/postman.json" '
    .auth.type as $collection_auth
    | [.. | objects | select((.request | type) == "object")
      | {key: "\(.request.method) \(.request.url.path | join("/"))", value: (.request.auth.type // "inherit")}]
    | from_entries as $a
    | $collection_auth == "bearer" and
      $a["GET api/v1/beta/things"] == "inherit" and
      $a["POST api/v1/shared"] == "inherit" and
      $a["POST oauth/beta/token"] == "noauth" and
      $a["GET api/v1/alpha/items/:itemId"] == "noauth" and
      $a["GET api/v1/alpha/items"] == "apikey" and
      $a["GET login/alpha"] == "apikey"'
else
  echo "SKIP: Postman auth round-trip (openapi2postmanv2 not installed)"
fi

if [[ $failures -gt 0 ]]; then
  echo "$failures test(s) failed" >&2
  exit 1
fi
echo "All tests passed"
