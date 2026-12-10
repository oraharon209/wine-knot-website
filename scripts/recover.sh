#!/usr/bin/env bash
# Check, heal, or rebuild the live shop on the production server.
# Run by .github/workflows/recover.yml through SSM, or by hand:
#   sudo bash /opt/wine-knot/scripts/recover.sh check|heal|rebuild
#
#   check    report whether both storefronts can load the wine list
#   heal     start stopped containers, re-warm the MySQL login, restart the backend
#   rebuild  redeploy origin/main and rebuild the backend image on the server
#
# Exit codes: 0 shop is serving wines (it may have just been brought back),
# 1 still down.
set -uo pipefail

MODE="${1:-check}"
APP_DIR="${APP_DIR:-/opt/wine-knot}"
ZONE="${CLOUDFLARE_ZONE:-wineknot.co.il}"
GIT_USER="${SUDO_USER:-ubuntu}"
COMPOSE=(docker compose -f docker-compose.yml -f docker-compose.production.yml)

cd "$APP_DIR" || exit 1

# Both storefronts read the catalog through the same backend, so a wine row on
# each host proves nginx, the API and MySQL are all answering.
check() {
  local status=0 host
  for host in "$ZONE" "new.$ZONE"; do
    if curl -sk --max-time 10 -H "Host: ${host}" "https://127.0.0.1/api/wines?limit=1" | grep -q '"id"'; then
      echo "OK   https://${host} serves wines"
    else
      echo "FAIL https://${host} returns no wines"
      status=1
    fi
  done
  return "$status"
}

# Tries of 5 seconds. Boot gives the stack a minute to come up by itself
# before restarting anything; a GitHub run sets HEAL_WAIT=0 and acts now.
wait_for() {
  local tries="$1" _
  [ "$tries" -gt 0 ] || return 1
  for _ in $(seq 1 "$tries"); do
    check >/dev/null && return 0
    sleep 5
  done
  return 1
}

report() {
  echo "--- containers"
  "${COMPOSE[@]}" ps -a
  echo "--- backend log (last 30 lines)"
  "${COMPOSE[@]}" logs --no-color --tail 30 backend
}

wait_mysql_healthy() {
  local cid
  cid="$("${COMPOSE[@]}" ps -q mysql)"
  [ -n "$cid" ] || return 1
  for _ in $(seq 1 30); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null)" = healthy ] && return 0
    sleep 3
  done
  return 1
}

# A TCP login as the app user refills MySQL's login cache, which is what
# older backend images need after MySQL restarts. The app account is
# wineknot@% — a socket login comes from localhost and does not match it.
# The password stays inside the mysql container and is never printed.
warm_mysql_login() {
  "${COMPOSE[@]}" exec -T mysql sh -c \
    'MYSQL_PWD="$MYSQL_PASSWORD" mysql -h 127.0.0.1 --protocol=TCP --ssl-mode=REQUIRED -u "$MYSQL_USER" -N -e "SELECT CURRENT_USER()"'
}

WAS_DOWN=0

finish() {
  echo "--- after ${MODE}"
  if wait_for 36; then
    check
    if [ "$WAS_DOWN" = 1 ]; then
      echo "RECOVERED: the shop was down and is serving wines again"
    fi
    exit 0
  fi
  check
  report
  echo "STILL DOWN after ${MODE}. Next step: run the workflow with action=rebuild, or inspect the backend log above."
  exit 1
}

echo "=== Wine Knot ${MODE} on $(hostname) at $(date -Is)"
case "$MODE" in
  check)
    if check; then exit 0; fi
    report
    exit 1
    ;;
  heal)
    # HEAL_WAIT=0 acts immediately (the GitHub button). The boot service waits.
    if [ "${HEAL_WAIT:-12}" -eq 0 ]; then
      if check; then
        echo "Healthy, nothing to heal"
        exit 0
      fi
    elif wait_for "${HEAL_WAIT:-12}"; then
      check
      echo "Healthy, nothing to heal"
      exit 0
    fi
    WAS_DOWN=1
    report
    # start, not up: up would recreate the backend from whatever image .env
    # names, which can differ from the one the last deploy pinned.
    echo "--- starting stopped containers"
    "${COMPOSE[@]}" start
    wait_mysql_healthy || echo "WARN: mysql is not healthy yet"
    echo "--- warming MySQL login cache"
    warm_mysql_login || echo "WARN: app-user login failed (see above)"
    echo "--- restarting backend"
    "${COMPOSE[@]}" restart backend
    finish
    ;;
  rebuild)
    if ! check; then
      WAS_DOWN=1
      report
    fi
    echo "--- resetting to origin/main"
    sudo -u "$GIT_USER" git -C "$APP_DIR" fetch origin || exit 1
    sudo -u "$GIT_USER" git -C "$APP_DIR" reset --hard origin/main || exit 1
    echo "--- deploying (backend image is built on the server)"
    env -u DOCKER_IMAGE_BACKEND bash scripts/deploy.sh || echo "WARN: deploy.sh exited non-zero"
    finish
    ;;
  *)
    echo "Unknown mode: $MODE (use check, heal or rebuild)" >&2
    exit 1
    ;;
esac
