#!/usr/bin/env bash

set -euo pipefail

# upgrade-openapi-spec.sh
#
# Converts swagger.json, in place, from Swagger 2.0 to OpenAPI 3.1.
#
# Stable releases of swag only emit Swagger 2.0, so `make codegen-openapi` runs
# this as the last step of producing the spec. It is not a general-purpose
# converter. It handles the constructs swag emits for this API and fails on any
# other, so that a newly used annotation cannot be dropped from the spec
# unnoticed. If it fails on something you have added, teach it to convert that
# construct.

SPEC_FILE="${1:?Usage: upgrade-openapi-spec.sh <swagger.json>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JQ="${SCRIPT_DIR}/../bin/jq"

if [[ ! -x "$JQ" ]]; then
    echo "Error: jq not found at $JQ -- run 'make install-jq' first" >&2
    exit 1
fi

# The spec is replaced only once the conversion has succeeded in full.
TMP_FILE="${SPEC_FILE}.tmp"
trap 'rm -f "${TMP_FILE}"' EXIT

# --- Step 1: Convert ----------------------------------------------------------

"$JQ" '
  # Fail if the input object has any key that is not in $known.
  def only($known; $where):
    (keys - $known) as $unknown |
    if ($unknown | length) > 0
    then error("\($where): cannot convert \($unknown | join(", "))")
    else . end;

  # Keep only the given keys, in the given order, skipping absent ones.
  def pick_keys($names):
    . as $in |
    reduce ($names[] | select(. as $n | $in | has($n))) as $n
      ({}; .[$n] = $in[$n]);

  # Schemas need two changes. Definitions have moved, and OpenAPI 3.1 replaced
  # the "byte" format with the JSON Schema contentEncoding keyword. The other
  # keywords allowed here mean the same in both versions.
  def convert_schema($where):
    only(
      ["$ref", "additionalProperties", "allOf", "default", "description",
       "enum", "format", "items", "maxItems", "maxLength", "maximum",
       "minItems", "minLength", "minimum", "pattern", "properties",
       "readOnly", "required", "title", "type", "uniqueItems",
       "x-enum-varnames"];
      "\($where) schema"
    ) |
    (if has("$ref")
     then .["$ref"] |= sub("^#/definitions/"; "#/components/schemas/")
     else . end) |
    (if .type == "string" and .format == "byte"
     then del(.format) | .contentEncoding = "base64"
     else . end) |
    (if has("properties")
     then .properties |= with_entries(
       .key as $name | .value |= convert_schema("\($where).\($name)")
     )
     else . end) |
    (if has("allOf")
     then .allOf |= map(convert_schema($where)) else . end) |
    (if has("items")
     then .items |= convert_schema($where) else . end) |
    (if (.additionalProperties | type) == "object"
     then .additionalProperties |= convert_schema($where) else . end);

  # Swagger 2.0 joins array values with commas by default. OpenAPI 3 repeats
  # the key by default, so "explode" is always written out.
  def convert_collection_format($where):
    if .type != "array" then {}
    elif .in != "query" then error("\($where): cannot convert array")
    elif (.collectionFormat // "csv") == "csv" then
      {style: "form", explode: false}
    elif .collectionFormat == "multi" then {style: "form", explode: true}
    else error("\($where): cannot convert \(.collectionFormat)") end;

  def convert_parameter($op):
    "\($op) parameter \(.name)" as $where |
    ["type", "format", "items", "enum", "default"] as $schema_keys |
    only(
      ["name", "in", "description", "required", "collectionFormat"]
        + $schema_keys;
      $where
    ) |
    if (.in | IN("path", "query", "header") | not)
    then error("\($where): cannot convert a parameter in \(.in)")
    else . end |
    pick_keys(["name", "in", "description", "required"])
      + convert_collection_format($where)
      + {schema: (pick_keys($schema_keys) | convert_schema($where))};

  # The Swagger 2.0 name of a body has no OpenAPI 3 equivalent. It is not part
  # of the wire format, but client generators name arguments after it.
  # x-codegen-request-body-name is the widely used way to preserve it.
  def convert_body($op; $media_types):
    "\($op) body" as $where |
    only(["name", "in", "description", "required", "schema"]; $where) |
    if ($media_types | length) == 0
    then error("\($where): no @Accept annotation")
    else . end |
    (.schema | convert_schema($where)) as $schema |
    pick_keys(["description", "required"])
      + {content: ($media_types | map({(.): {schema: $schema}}) | add)};

  def convert_response($op; $media_types):
    only(["description", "schema"]; "\($op) response") |
    pick_keys(["description"]) +
    if has("schema") then
      if ($media_types | length) == 0
      then error("\($op) response: no @Produce annotation")
      else . end |
      (.schema | convert_schema("\($op) response")) as $schema |
      {content: (
        $media_types | map({(.): {schema: $schema}}) | add
      )}
    else {} end;

  def convert_operation($op):
    only(
      ["description", "consumes", "produces", "tags", "summary", "operationId",
       "parameters", "responses", "security", "deprecated"];
      $op
    ) |
    (.consumes // []) as $consumes |
    (.produces // []) as $produces |
    [.parameters[]? | select(.in == "body")] as $bodies |
    [.parameters[]? | select(.in != "body")] as $parameters |
    if ($bodies | length) > 1
    then error("\($op): more than one body")
    else . end |
    pick_keys(["description", "tags", "summary", "operationId", "deprecated"])
      + (if ($parameters | length) > 0
         then {parameters: ($parameters | map(convert_parameter($op)))}
         else {} end)
      + (if ($bodies | length) > 0
         then {
           "x-codegen-request-body-name": $bodies[0].name,
           requestBody: ($bodies[0] | convert_body($op; $consumes))
         }
         else {} end)
      + {responses: (
          .responses | map_values(convert_response($op; $produces))
        )}
      + pick_keys(["security"]);

  if .swagger != "2.0"
  then error("expected a Swagger 2.0 spec")
  else . end |
  only(
    ["swagger", "info", "basePath", "paths", "definitions",
     "securityDefinitions", "tags"];
    "spec"
  ) |
  {
    openapi: "3.1.0",
    info,
    servers: [{url: (.basePath // "/")}],
    paths: (
      .paths | with_entries(
        .key as $path |
        .value |= with_entries(
          .key as $method |
          .value |= convert_operation("\($method | ascii_upcase) \($path)")
        )
      )
    ),
    components: {
      schemas: (
        .definitions | with_entries(
          .key as $name | .value |= convert_schema($name)
        )
      ),
      securitySchemes: (
        .securityDefinitions | map_values(
          if .type == "apiKey" then .
          else error("cannot convert a security scheme of type \(.type)") end
        )
      )
    },
    tags
  }
' "$SPEC_FILE" > "$TMP_FILE"

# --- Step 2: Validate no broken $ref pointers remain -------------------------

"$JQ" -e '
  [.. | objects | .["$ref"]? | strings] as $refs |
  (.components.schemas | keys | map("#/components/schemas/" + .)) as $schemas |
  ($refs - $schemas | unique) | if length > 0 then
    error("Broken $ref pointers found: \(join(", "))")
  else true end
' "$TMP_FILE" > /dev/null

mv "$TMP_FILE" "$SPEC_FILE"

echo "Converted spec to OpenAPI 3.1."
