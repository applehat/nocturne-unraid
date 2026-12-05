#!/usr/bin/env bash
# Boots the image with an empty /config, waits for it to become healthy, and
# checks the stack end to end through the router port.
#   tests/smoke.sh <image>
set -euo pipefail
IMAGE="${1:?usage: smoke.sh <image>}"
NAME="nocturne-smoke-$$"
PORT="${SMOKE_PORT:-18080}"
HOSTHDR="nocturne.example.test"
CFG="$(mktemp -d)"
cleanup() { rm -f "$CFG.log"; docker logs "$NAME" > smoke-container.log 2>&1 || true; docker rm -f "$NAME" >/dev/null 2>&1 || true; sudo rm -rf "$CFG" 2>/dev/null || rm -rf "$CFG" || true; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; docker logs --tail 200 "$NAME" 2>&1 | grep -v '^\s*$' | tail -120; exit 1; }

wait_healthy() {
  for i in $(seq 1 120); do
    s="$(docker inspect -f '{{.State.Health.Status}}' "$NAME" 2>/dev/null || echo gone)"
    [ "$s" = healthy ] && { echo "healthy after ~$((i*5))s"; return 0; }
    [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = true ] || fail "container exited"
    sleep 5
  done
  fail "not healthy after 10 minutes"
}

req() { # path expected_code [body_substring]
  local code body
  body="$(curl -s -o - -w '\n%{http_code}' -H "Host: $HOSTHDR" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$PORT$1")"
  code="${body##*$'\n'}"; body="${body%$'\n'*}"
  [ "$code" = "$2" ] || fail "$1 returned $code, expected $2: ${body:0:200}"
  if [ -n "${3:-}" ]; then grep -q -- "$3" <<<"$body" || fail "$1 body lacks '$3': ${body:0:200}"; fi
  echo "ok  $1 -> $code"
}

checks() {
  # API health (inside the container, the API is loopback-only)
  docker exec "$NAME" curl -fsS http://127.0.0.1:5001/health | grep -q '"status": "Healthy"' || fail "API /health not Healthy"
  echo "ok  api /health Healthy"
  req /             303                                # web: fresh install redirects to /setup
  req /setup        200                                # web: setup wizard renders
  req /api/v1/status.json 503 setupRequired            # router -> web -> api (legacy Nightscout API)
  req /.well-known/openid-configuration 503 setupRequired   # router -> api directly
  req /api/v4/platform/status 401                      # api route through web, auth enforced
  # RLS: no Nocturne role may bypass row level security
  out="$(docker exec "$NAME" s6-setuidgid postgres psql -h /run/postgresql -U postgres -d nocturne -tAc \
     "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'nocturne_%' AND NOT rolsuper AND NOT rolbypassrls")"
  [ "$out" = 3 ] || fail "expected 3 non-bypass nocturne roles, got '$out'"
  echo "ok  3 nocturne roles, NOSUPERUSER NOBYPASSRLS"
  docker exec "$NAME" test -s /config/secrets.env || fail "secrets.env missing"
  docker exec "$NAME" test -s /config/pgdata/PG_VERSION || fail "pgdata missing"
  echo "ok  /config holds secrets.env and pgdata"
}

docker run -d --name "$NAME" -p "$PORT:8080" -e BASE_DOMAIN="$HOSTHDR" -v "$CFG:/config" "$IMAGE" >/dev/null
wait_healthy
checks

echo "--- restart (graceful stop, then start on the same /config)"
docker stop -t 60 "$NAME" >/dev/null
docker logs "$NAME" > "$CFG.log" 2>&1; grep -q "database system is shut down" "$CFG.log" || fail "PostgreSQL did not shut down cleanly"
echo "ok  PostgreSQL shut down cleanly"
docker start "$NAME" >/dev/null
wait_healthy
docker logs "$NAME" > "$CFG.log" 2>&1
[ "$(grep -c 'first run: generating secrets' "$CFG.log")" = 1 ] || fail "secrets not generated exactly once across restart"
echo "ok  secrets generated once, reused after restart"
checks
echo "SMOKE TEST PASSED"
