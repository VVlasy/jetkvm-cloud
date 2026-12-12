#!/usr/bin/env bash
# Runs jetkvm/cloud-api's own vitest suite inside the built image, i.e. against
# the exact source, local patches and dependency tree that get deployed.
# The suite expects PostgreSQL at localhost:5432 with jetkvm/jetkvm/jetkvm
# (test/setup.ts), so both containers share one network namespace.
#
#   tests/smoke/cloud-api-upstream-tests.sh ghcr.io/vvlasy/jetkvm-cloud-api:<tag>
set -euo pipefail
IMAGE=${1:?usage: cloud-api-upstream-tests.sh IMAGE}
# shellcheck source=tests/smoke/lib.sh
. "$(dirname "$0")/lib.sh"

PG_IMAGE=${SMOKE_PG_IMAGE:-postgres:16-alpine}
PG=upstream-tests-pg-$$
trap 'docker rm -f "$PG" >/dev/null 2>&1 || true' EXIT

docker run -d --name "$PG" \
  -e POSTGRES_USER=jetkvm -e POSTGRES_PASSWORD=jetkvm -e POSTGRES_DB=jetkvm "$PG_IMAGE" >/dev/null
for _ in $(seq 60); do
  docker exec "$PG" pg_isready -U jetkvm -d jetkvm -h 127.0.0.1 >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$PG" pg_isready -U jetkvm -d jetkvm -h 127.0.0.1 >/dev/null || fail "postgres did not start"

# root: vitest writes its cache under node_modules, which npm ci created as root.
docker run --rm --network "container:$PG" --user root \
  -e DATABASE_URL="postgresql://jetkvm:jetkvm@localhost:5432/jetkvm?schema=public" \
  "$IMAGE" sh -c 'npx prisma migrate deploy && npx vitest run' \
  || fail "jetkvm/cloud-api test suite failed inside the image"
pass "upstream test suite passed inside the image"
