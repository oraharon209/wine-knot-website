#!/usr/bin/env bash
# Boot the stack, restart it the way a server reboot does, and check the API
# still serves wines both times. MySQL forgets cached logins on every restart,
# which is what took the shop down after the 2026-12-10 kernel-update reboot.
#
# Usage: bash scripts/smoke_restart_test.sh   (KEEP=1 leaves the stack running)
set -euo pipefail

cd "$(dirname "$0")/.."

export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-wineknot-smoke}"
export HTTP_PORT="${HTTP_PORT:-18080}"
export DOCKER_IMAGE_BACKEND="${COMPOSE_PROJECT_NAME}-backend:latest"
COMPOSE=(docker compose -f docker-compose.yml)
API="http://127.0.0.1:${HTTP_PORT}/api/wines?limit=1"

cleanup() {
  [ "${KEEP:-0}" = 1 ] || "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_for_wines() {
  local label="$1"
  for _ in $(seq 1 60); do
    if curl -fsS --max-time 5 "$API" 2>/dev/null | grep -q '"id"' \
      && curl -fsS --max-time 5 "http://127.0.0.1:${HTTP_PORT}/api/health" 2>/dev/null | grep -q '"ok"'; then
      echo "PASS ($label): API serves wines"
      return 0
    fi
    sleep 3
  done
  echo "FAIL ($label): API never served wines" >&2
  "${COMPOSE[@]}" ps >&2 || true
  "${COMPOSE[@]}" logs --tail 40 backend >&2 || true
  return 1
}

"${COMPOSE[@]}" up -d --build
wait_for_wines "first boot"

"${COMPOSE[@]}" restart
wait_for_wines "after restart"
