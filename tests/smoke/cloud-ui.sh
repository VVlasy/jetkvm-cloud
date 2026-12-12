#!/usr/bin/env bash
# Smoke test for the cloud-ui image: starts it the way the chart does and checks
# that nginx serves the SPA with the API URL substituted.
#
#   tests/smoke/cloud-ui.sh ghcr.io/vvlasy/jetkvm-cloud-ui:<tag>
set -euo pipefail
IMAGE=${1:?usage: cloud-ui.sh IMAGE}
# shellcheck source=tests/smoke/lib.sh
. "$(dirname "$0")/lib.sh"

API_URL=https://api.smoke.test
PORT=${SMOKE_UI_PORT:-18080}
NAME=smoke-cloud-ui-$$
BASE=http://127.0.0.1:$PORT

cleanup() {
  docker logs "$NAME" >"${RUNNER_TEMP:-/tmp}/cloud-ui.log" 2>&1 || true
  docker rm -f "$NAME" "$NAME-nourl" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Same securityContext as the chart: allowPrivilegeEscalation=false
docker run -d --name "$NAME" --security-opt no-new-privileges \
  -e CLOUD_API_URL="$API_URL/" -p "127.0.0.1:$PORT:80" "$IMAGE" >/dev/null

wait_http "$BASE/healthz" 30 || { docker logs "$NAME" >&2; fail "cloud-ui: /healthz never answered 200"; }
pass "healthz answers 200"

# Read logs into a variable first: `docker logs | grep -q` under pipefail fails
# whenever grep exits before docker logs finishes writing (SIGPIPE).
logs=$(docker logs "$NAME" 2>&1)
grep -qF "cloud-ui: API URL set to $API_URL" <<<"$logs" \
  || { echo "$logs" >&2; fail "cloud-ui: start script did not report the API URL"; }
pass "start script substituted the API URL (trailing slash stripped)"

if docker exec "$NAME" grep -rlF "https://__JETKVM_CLOUD_API__" /usr/share/nginx/html; then
  fail "cloud-ui: placeholder still present in the files above"
fi
docker exec "$NAME" grep -rqF "$API_URL" /usr/share/nginx/html/assets \
  || fail "cloud-ui: API URL not found in the JS bundle"
pass "bundle contains the API URL and no placeholder"

sha=$(docker exec "$NAME" cat /usr/share/nginx/html/.git-sha)
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail "cloud-ui: .git-sha is not a commit SHA: '$sha'"
pass "built from jetkvm/kvm $sha"

index=$(curl -fsS "$BASE/")
grep -q '<div id="root"' <<<"$index" || fail "cloud-ui: / does not look like the SPA index.html"
[ "$(header "$BASE/index.html" Cache-Control)" = "no-cache" ] \
  || fail "cloud-ui: index.html must be served with Cache-Control: no-cache"
pass "index.html served, not cached"

deep=$(curl -fsS "$BASE/devices/0123456789abcdef/settings")
[ "$deep" = "$index" ] || fail "cloud-ui: deep link did not fall back to index.html"
pass "SPA deep links fall back to index.html"

asset=$(grep -oE '/assets/immutable/[^"]+\.js' <<<"$index" | head -n1)
[ -n "$asset" ] || fail "cloud-ui: index.html references no /assets/immutable/*.js"
[ "$(status "$BASE$asset")" = 200 ] || fail "cloud-ui: $asset not served"
[[ "$(header "$BASE$asset" Cache-Control)" == *immutable* ]] \
  || fail "cloud-ui: $asset must be served with an immutable Cache-Control"
pass "hashed assets served with long-lived cache headers"

# Missing CLOUD_API_URL must stop the container instead of serving a broken UI.
if docker run --name "$NAME-nourl" "$IMAGE" >/dev/null 2>&1; then
  fail "cloud-ui: container started without CLOUD_API_URL"
fi
logs=$(docker logs "$NAME-nourl" 2>&1)
grep -qF "CLOUD_API_URL is not set" <<<"$logs" \
  || fail "cloud-ui: no clear error when CLOUD_API_URL is missing"
pass "refuses to start without CLOUD_API_URL"
