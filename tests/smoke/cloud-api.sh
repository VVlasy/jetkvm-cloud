#!/usr/bin/env bash
# Smoke test for the cloud-api image against a throwaway PostgreSQL, run the way
# the chart runs it: `prisma migrate deploy` as an init step, then the API as
# uid 1000 with all capabilities dropped.
#
#   tests/smoke/cloud-api.sh ghcr.io/vvlasy/jetkvm-cloud-api:<tag>
set -euo pipefail
IMAGE=${1:?usage: cloud-api.sh IMAGE}
# shellcheck source=tests/smoke/lib.sh
. "$(dirname "$0")/lib.sh"

PG_IMAGE=${SMOKE_PG_IMAGE:-postgres:16-alpine}   # same as values-vvlasy.yaml
PORT=${SMOKE_API_PORT:-13000}
NET=smoke-api-$$
PG=$NET-pg
API=$NET-api
BASE=http://127.0.0.1:$PORT
DATABASE_URL="postgresql://jetkvm:smoke@$PG:5432/jetkvm?schema=public"
ALLOWED_ORIGIN=https://app.smoke.test

cleanup() {
  docker logs "$API" >"${RUNNER_TEMP:-/tmp}/cloud-api.log" 2>&1 || true
  docker rm -f "$API" "$PG" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$NET" >/dev/null
docker run -d --name "$PG" --network "$NET" \
  -e POSTGRES_USER=jetkvm -e POSTGRES_PASSWORD=smoke -e POSTGRES_DB=jetkvm "$PG_IMAGE" >/dev/null
for _ in $(seq 60); do
  docker exec "$PG" pg_isready -U jetkvm -d jetkvm -h 127.0.0.1 >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$PG" pg_isready -U jetkvm -d jetkvm -h 127.0.0.1 >/dev/null || fail "postgres did not start"

run_api() {
  docker run --network "$NET" --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_URL="$DATABASE_URL" "$@"
}

out=$(run_api --rm "$IMAGE" npx prisma migrate deploy 2>&1) || { echo "$out" >&2; fail "prisma migrate deploy failed on an empty database"; }
pass "migrations apply to an empty database"
out=$(run_api --rm "$IMAGE" npx prisma migrate deploy 2>&1) || { echo "$out" >&2; fail "second prisma migrate deploy failed"; }
grep -q "No pending migrations" <<<"$out" || { echo "$out" >&2; fail "migrate deploy is not idempotent"; }
pass "migrations are idempotent (init container restarts are safe)"

run_api -d --name "$API" -p "127.0.0.1:$PORT:3000" \
  -e PORT=3000 \
  -e API_HOSTNAME=https://api.smoke.test \
  -e APP_HOSTNAME=$ALLOWED_ORIGIN \
  -e CORS_ORIGINS=$ALLOWED_ORIGIN \
  -e COOKIE_SECRET=smoke-cookie-secret \
  -e GOOGLE_CLIENT_ID=smoke.apps.googleusercontent.com \
  -e GOOGLE_CLIENT_SECRET=smoke \
  -e ICE_SERVERS=stun:stun.l.google.com:19302 \
  -e REAL_IP_HEADER=x-real-ip \
  -e R2_ENDPOINT=https://r2.invalid \
  -e R2_ACCESS_KEY_ID=smoke -e R2_SECRET_ACCESS_KEY=smoke \
  -e R2_BUCKET=smoke -e R2_CDN_URL=https://cdn.invalid \
  "$IMAGE" >/dev/null

wait_http "$BASE/healthz" 60 || { docker logs "$API" >&2; fail "cloud-api: /healthz never answered 200"; }
health=$(curl -fsS "$BASE/healthz")
grep -q '"ready":true' <<<"$health" || fail "cloud-api: unexpected /healthz body: $health"
pass "healthz answers ready"

[ "$(curl -fsS "$BASE/")" = OK ] || fail "cloud-api: / did not answer OK"
pass "root answers OK"

[ "$(status "$BASE/me")" = 401 ] || fail "cloud-api: /me without a session must be 401"
[ "$(status "$BASE/devices")" = 401 ] || fail "cloud-api: /devices without a session must be 401"
pass "authenticated routes reject anonymous requests"

# A DB-backed public route: 200 or 404 means Prisma reached PostgreSQL; 5xx does not.
code=$(status "$BASE/releases?deviceId=smoke&appVersion=0.0.1&systemVersion=0.0.1")
case "$code" in
  200 | 404) pass "release lookup queries the database (HTTP $code)" ;;
  *) docker logs "$API" >&2; fail "cloud-api: release lookup returned HTTP $code" ;;
esac

acao=$(curl -s -D - -o /dev/null -X OPTIONS "$BASE/me" -H "Origin: $ALLOWED_ORIGIN" \
  -H "Access-Control-Request-Method: GET" | tr -d '\r' | grep -i '^access-control-allow-origin:' || true)
[ "$acao" = "Access-Control-Allow-Origin: $ALLOWED_ORIGIN" ] || [ "${acao,,}" = "access-control-allow-origin: $ALLOWED_ORIGIN" ] \
  || fail "cloud-api: CORS preflight from the app origin not allowed (got '$acao')"
other=$(curl -s -D - -o /dev/null -X OPTIONS "$BASE/me" -H "Origin: https://evil.test" \
  -H "Access-Control-Request-Method: GET" | tr -d '\r' | grep -i '^access-control-allow-origin:' || true)
[ -z "$other" ] || fail "cloud-api: CORS allows a foreign origin ($other)"
pass "CORS allows only CORS_ORIGINS"

# The image runs the tsc output (not ts-node) as the unprivileged node user.
docker exec "$API" node -e 'process.exit(require("fs").existsSync("dist/index.js") ? 0 : 1)' \
  || fail "cloud-api: dist/index.js missing (tsc build did not run)"
docker exec "$API" sh -c 'test "$(id -u)" = 1000' || fail "cloud-api: not running as uid 1000"
pass "compiled build runs as uid 1000"

sleep 3
[ "$(docker inspect -f '{{.State.Running}}' "$API")" = true ] || { docker logs "$API" >&2; fail "cloud-api exited after start"; }
pass "still running after the first release-sync tick"
