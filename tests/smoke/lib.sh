# shellcheck shell=bash
# Shared helpers for the image smoke tests. Source, don't execute.
# Failures print a GitHub annotation so the reason shows on the check run.

fail() {
  echo "::error title=smoke test::$*" >&2
  exit 1
}

pass() {
  echo "ok - $*"
}

# wait_http URL [TRIES] -> succeeds once URL answers 200
wait_http() {
  local url=$1 tries=${2:-60} i
  for ((i = 0; i < tries; i++)); do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' "$url" || true)" = 200 ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# header URL NAME -> value of response header NAME (case-insensitive), CR stripped
header() {
  curl -s -D - -o /dev/null "$1" | tr -d '\r' | awk -v h="$2" \
    'BEGIN { h = tolower(h) ": " } index(tolower($0), h) == 1 { print substr($0, length(h) + 1) }'
}

status() {
  curl -s -o /dev/null -w '%{http_code}' "$@"
}
