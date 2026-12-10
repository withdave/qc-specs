#!/bin/bash
# Check a Postman collection generated from the consolidated spec by
# openapi-to-postmanv2: every operation must be present, each request's auth
# must match its operation's effective OpenAPI security (inherit the
# collection bearer auth for /api, "No Auth" for /login, /oauth and other
# non-API paths, explicit source schemes kept), and representative requests
# must keep the parameters and response bodies from reusable components.
# Usage: check-postman.sh <postman-collection.json> <openapi.json>
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <postman-collection.json> <openapi.json>" >&2
  exit 2
fi
collection="$1"
spec="$2"

# Helpers prepended to every check expression ($spec is the OpenAPI document).
IFS= read -r -d '' defs <<'JQ' || true
def requests: [.. | objects | select((.request | type) == "object")];
def req($method; $path):
  [requests[] | select(.request.method == $method and ((.request.url.path // []) | join("/")) == $path)] | first;
def query_keys: [.request.url.query[]?.key];
def variable_keys: [.request.url.variable[]?.key];
def header_keys: [.request.header[]?.key | ascii_downcase];
def response($code): [.response[]? | select(.code == $code)] | first;
def body_json: .body | fromjson;
def http_methods: ["get", "put", "post", "delete", "options", "head", "patch", "trace"];
def spec_key($method; $path): "\($method | ascii_upcase) \($path | ltrimstr("/") | gsub("\\{(?<v>[^}]+)\\}"; ":\(.v)"))";
def request_key: "\(.request.method) \((.request.url.path // []) | join("/"))";
# Postman auth type each operation should produce; null means the request
# inherits the collection auth (the global BearerAuth).
def expected_auth:
  [$spec[0].paths | to_entries[] | .key as $p | .value | to_entries[]
    | select(.key as $k | http_methods | index($k))
    | {key: spec_key(.key; $p),
       value: (.value.security as $s
         | if $s == null then null
           elif $s == [{}] then "noauth"
           else [$s[] | keys[] | $spec[0].components.securitySchemes[.]
                  | if .type == "http" then .scheme | ascii_downcase
                    elif .type == "apiKey" then "apikey"
                    else .type | ascii_downcase end] | first end)}]
  | from_entries;
def deref($doc):
  if type == "object" and has("$ref")
  then (.["$ref"] | ltrimstr("#/") | split("/") | map(gsub("~1"; "/") | gsub("~0"; "~"))) as $p | $doc | getpath($p)
  else . end;
def spec_ops:
  [$spec[0].paths | to_entries[] | .key as $p | .value as $item | $item | to_entries[]
    | select(.key as $k | http_methods | index($k))
    | {key: spec_key(.key; $p), op: .value, item: $item}];
def spec_params($loc):
  . as $o | [($o.item.parameters // [])[], ($o.op.parameters // [])[]] | map(deref($spec[0])) | map(select(.in == $loc));
def requests_by_key: requests | map({key: request_key, value: .}) | from_entries;
def description_text: if type == "object" then .content // "" else . // "" end;
JQ

failures=0
check() {
  local description="$1" expression="$2"
  if jq -e --slurpfile spec "$spec" "$defs
      $expression" "$collection" >/dev/null 2>&1; then
    echo "PASS: $description"
  else
    echo "FAIL: $description" >&2
    failures=$((failures + 1))
  fi
}

check "collection uses bearer auth" '.auth.type == "bearer"'
check "tenant and region server variables reach the collection" '
  ([.variable[]? | select(.key == "baseUrl") | .value] | first) as $base
  | ($base | test("{{tenant}}") and test("{{region}}"))
  and ([.variable[]? | .key] | contains(["tenant", "region"]))'
check "every operation is present as a request" '
  (requests | length) == ([$spec[0].paths[] | to_entries[] | select(.key | IN("get","put","post","delete","options","head","patch","trace"))] | length)'
check "every request maps to an operation in the spec" '
  expected_auth as $e | [requests[] | request_key | select(. as $k | $e | has($k) | not)] | length == 0'
check "every request auth matches its operation security" '
  expected_auth as $e | [requests[] | select((.request.auth.type // null) != $e[request_key])] | length == 0'
check "all /api requests inherit the collection bearer auth" '
  [requests[] | select(.request.url.path[0] == "api")] as $api
  | ($api | length) > 0 and ([$api[] | .request.auth | select(. != null)] | length) == 0'
check "/login, /oauth and other non-API requests use No Auth" '
  [requests[] | select(.request.url.path[0] != "api")] as $other
  | ($other | length) > 0 and ([$other[] | select(.request.auth.type != "noauth")] | length) == 0'
check "OAuth token, login and well-known requests do not inherit bearer auth" '
  [req("POST"; "oauth/token"), req("GET"; "login"), req("POST"; "login/jwt-session"), req("GET"; ".well-known/oauth-authorization-server")]
  | all(. != null and .request.auth.type == "noauth")'
check "no request has an unnamed parameter" '
  [requests[] | .request.url.query[]?, .request.url.variable[]?, .request.header[]? | select((.key // "") == "")] | length == 0'

# Coverage: nothing the spec documents may be silently dropped by the conversion.
check "every query and path parameter reaches its request" '
  requests_by_key as $r
  | [spec_ops[] | . as $o | ($o | spec_params("query"), spec_params("path"))[] as $p
      | select(($r[$o.key] | ([.request.url.query[]?.key] + [.request.url.variable[]?.key]) | index($p.name)) == null)]
  | length == 0'
check "every documented response is present on its request" '
  requests_by_key as $r
  | [spec_ops[] | select((($r[.key].response // []) | length) != (.op.responses | length))] | length == 0'
check "required query parameters are enabled and optional ones disabled" '
  requests_by_key as $r
  | [spec_ops[] | . as $o | spec_params("query")[] as $p
      | ($r[$o.key].request.url.query[]? | select(.key == $p.name))
      | select((.disabled // false) != ($p.required != true))]
  | length == 0'
check "every request body in the spec is present on its request" '
  requests_by_key as $r
  | [spec_ops[] | select(.op.requestBody != null and (($r[.key].request.body.mode // null) == null))] | length == 0'
check "deprecated operations are flagged in their description" '
  requests_by_key as $r
  | [spec_ops[] | select(.op.deprecated == true)
      | select(($r[.key].request.description | description_text | test("Deprecated")) | not)] | length == 0'

# ML: parameters and responses come entirely from reusable components.
check "ML list deployments has component query parameters" '
  req("GET"; "api/v1/ml/deployments") | query_keys | contains(["filter", "sort", "limit", "offset"])'
check "ML list deployments 200 body follows DeploymentFindResponse" '
  req("GET"; "api/v1/ml/deployments") | response(200) | body_json | has("data") and has("meta")'
check "ML get deployment has deploymentId path variable" '
  req("GET"; "api/v1/ml/deployments/:deploymentId") | variable_keys | index("deploymentId") != null'
check "ML get deployment 400 body follows ML Failure (errors array)" '
  req("GET"; "api/v1/ml/deployments/:deploymentId") | response(400) | body_json | (.errors | type) == "array"'

# Apps: Filter must be the Apps definition, not the Users one with the same name.
check "Apps get app has appId path variable and NxApp body" '
  req("GET"; "api/v1/apps/:appId") | (variable_keys | index("appId") != null) and (response(200) | body_json | has("attributes"))'
check "Apps report filter body uses the Apps Filter schema" '
  req("GET"; "api/v1/apps/:appId/report-filters/:id") | response(200) | body_json | has("filterType") and (has("filter") | not)'

# Analytics change stores: parameters and responses via $ref components.
check "Change stores list has component query parameters" '
  req("GET"; "api/analytics/change-stores") | query_keys | contains(["page", "limit", "filter", "sort", "spaceId"])'
check "Change stores list 200 body comes from the reusable response" '
  req("GET"; "api/analytics/change-stores") | response(200) | body_json | has("data") and has("totalCount")'
check "Change store by id has storeId path variable" '
  req("GET"; "api/analytics/change-stores/:storeId") | variable_keys | index("storeId") != null'

if [[ $failures -gt 0 ]]; then
  echo "$failures Postman collection check(s) failed" >&2
  exit 1
fi
echo "All Postman collection checks passed"
