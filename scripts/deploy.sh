#!/usr/bin/env bash
# Run on the production server after git pull (see .github/workflows/deploy.yml).
set -euo pipefail

APP_DIR="/opt/wine-knot"
COMPOSE=(docker compose -f docker-compose.yml -f docker-compose.production.yml)
GIT_USER="${SUDO_USER:-ubuntu}"

cd "$APP_DIR"

# Keep the dual-host nginx from the new branch. A plain main checkout only
# has the old single-site config and would put the old shop on both hostnames.
if [ -f "$APP_DIR/.staging-ref" ]; then
  STAGING_REF="$(tr -d '[:space:]' < "$APP_DIR/.staging-ref")"
  if [ -n "$STAGING_REF" ]; then
    echo "Re-applying staging overlay from $STAGING_REF"
    sudo -u "$GIT_USER" git -C "$APP_DIR" fetch origin || true
    sudo -u "$GIT_USER" git -C "$APP_DIR" checkout "$STAGING_REF" -- \
      nginx \
      docker-compose.yml \
      docker-compose.production.yml \
      scripts/generate_origin_cert.sh || true
  fi
fi

if [ -f /usr/local/bin/wine-knot-refresh-secrets ]; then
  # Updates .env from SSM; ends with backend recreate.
  /usr/local/bin/wine-knot-refresh-secrets
fi

if [ -n "${DOCKER_IMAGE_BACKEND:-}" ]; then
  "${COMPOSE[@]}" pull backend
  "${COMPOSE[@]}" up -d --no-build
else
  "${COMPOSE[@]}" up -d --build
fi
docker image prune -f

# Survives the next reboot even if this checkout is later reset.
if [ -f scripts/install-boot-heal.sh ]; then
  bash scripts/install-boot-heal.sh || echo "WARN: boot heal install failed"
fi

# Containers can be "up" while the backend crash-loops, so only a served wine
# list on both storefronts counts as a successful deploy.
for _ in $(seq 1 24); do
  bash scripts/recover.sh check >/dev/null 2>&1 && break
  sleep 5
done
bash scripts/recover.sh check

echo "Deploy complete: $(git rev-parse --short HEAD)"
