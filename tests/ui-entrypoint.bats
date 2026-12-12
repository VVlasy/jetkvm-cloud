#!/usr/bin/env bats
# Tests for build/cloud-ui/40-cloud-api-url.sh, the nginx entrypoint hook that
# swaps the build-time API URL placeholder for CLOUD_API_URL.

SCRIPT="$BATS_TEST_DIRNAME/../build/cloud-ui/40-cloud-api-url.sh"
PLACEHOLDER="https://__JETKVM_CLOUD_API__"

setup() {
  export CLOUD_UI_ROOT="$BATS_TEST_TMPDIR/html"
  mkdir -p "$CLOUD_UI_ROOT/assets/immutable"
  printf '<html><script src="/assets/immutable/index.js"></script></html>\n' > "$CLOUD_UI_ROOT/index.html"
  printf 'const a="%s/me";const b=`${"%s"}/devices`;\n' "$PLACEHOLDER" "$PLACEHOLDER" \
    > "$CLOUD_UI_ROOT/assets/immutable/index.js"
  printf 'x="%s"\n' "$PLACEHOLDER" > "$CLOUD_UI_ROOT/assets/immutable/chunk.js"
  unset CLOUD_API_URL
}

@test "replaces every placeholder in every file" {
  CLOUD_API_URL=https://api.example.test run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "cloud-ui: API URL set to https://api.example.test" ]
  run grep -rF "$PLACEHOLDER" "$CLOUD_UI_ROOT"
  [ "$status" -eq 1 ]
  grep -qF 'const a="https://api.example.test/me"' "$CLOUD_UI_ROOT/assets/immutable/index.js"
  grep -qF '"https://api.example.test"}/devices' "$CLOUD_UI_ROOT/assets/immutable/index.js"
  grep -qF 'x="https://api.example.test"' "$CLOUD_UI_ROOT/assets/immutable/chunk.js"
}

@test "strips one trailing slash so paths do not double up" {
  CLOUD_API_URL=https://api.example.test/ run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF 'const a="https://api.example.test/me"' "$CLOUD_UI_ROOT/assets/immutable/index.js"
}

@test "keeps sed metacharacters in the URL literal" {
  CLOUD_API_URL='http://h.test/p&q#r\s' run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF 'const a="http://h.test/p&q#r\s/me"' "$CLOUD_UI_ROOT/assets/immutable/index.js"
}

@test "leaves files without the placeholder untouched" {
  before=$(cat "$CLOUD_UI_ROOT/index.html")
  CLOUD_API_URL=https://api.example.test run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$CLOUD_UI_ROOT/index.html")" = "$before" ]
}

@test "fails when the placeholder is present and CLOUD_API_URL is unset" {
  run sh "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLOUD_API_URL is not set"* ]]
  grep -qF "$PLACEHOLDER" "$CLOUD_UI_ROOT/assets/immutable/index.js"
}

@test "fails on a URL without http(s) scheme" {
  CLOUD_API_URL=api.example.test run sh "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must start with http:// or https://"* ]]
  grep -qF "$PLACEHOLDER" "$CLOUD_UI_ROOT/assets/immutable/index.js"
}

@test "does nothing when a real URL was baked in at build time" {
  sed -i "s#$PLACEHOLDER#https://baked.example#g" "$CLOUD_UI_ROOT"/assets/immutable/*.js
  run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -qF 'https://baked.example/me' "$CLOUD_UI_ROOT/assets/immutable/index.js"
}

@test "is idempotent across container restarts" {
  CLOUD_API_URL=https://api.example.test run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  CLOUD_API_URL=https://other.example.test run sh "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -qF 'https://api.example.test/me' "$CLOUD_UI_ROOT/assets/immutable/index.js"
}
