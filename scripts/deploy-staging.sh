#!/usr/bin/env bash
# Publish the redesign into /opt/wine-knot/new, which nginx serves at wineknot.co.il.
# The previous storefront stays in frontend/public and is served at new.wineknot.co.il.
# Production git HEAD stays on main; nginx/compose dual-host files are overlaid from STAGING_REF.
set -euo pipefail

APP_DIR="/opt/wine-knot"
STAGING_REF="${STAGING_REF:-origin/new}"
ZONE_NAME="${CLOUDFLARE_ZONE:-wineknot.co.il}"
COMPOSE=(docker compose -f docker-compose.yml -f docker-compose.production.yml)
GIT_USER="${SUDO_USER:-ubuntu}"

cd "$APP_DIR"

run_git() {
  sudo -u "$GIT_USER" git -C "$APP_DIR" "$@"
}

run_git fetch origin

# Allow STAGING_REF as branch name or origin/branch
if [[ "$STAGING_REF" != origin/* ]] && [[ "$STAGING_REF" != */* ]]; then
  STAGING_REF="origin/${STAGING_REF}"
fi

if ! run_git rev-parse --verify "$STAGING_REF" >/dev/null 2>&1; then
  echo "Unknown staging ref: $STAGING_REF" >&2
  exit 1
fi

echo "$STAGING_REF" > "$APP_DIR/.staging-ref"
chown "$GIT_USER:$GIT_USER" "$APP_DIR/.staging-ref"

echo "Overlaying nginx/compose from $STAGING_REF (HEAD stays $(run_git rev-parse --abbrev-ref HEAD))"
run_git checkout "$STAGING_REF" -- \
  nginx \
  docker-compose.yml \
  docker-compose.production.yml \
  scripts/generate_origin_cert.sh \
  scripts/ensure_new_subdomain_dns.sh \
  scripts/ensure_staging_admin_access.sh \
  scripts/deploy-staging.sh \
  scripts/deploy.sh

# Sync into the existing bind-mount directory. Never rm/replace new/
# while nginx has it mounted — that leaves the container on a deleted inode (empty 403).
mkdir -p new
STAGE_TMP="$(mktemp -d /tmp/wk-staging.XXXXXX)"
trap 'rm -rf "$STAGE_TMP"' EXIT
if run_git cat-file -e "$STAGING_REF:new/index.html" 2>/dev/null; then
  run_git archive "$STAGING_REF" new | tar -x -C "$STAGE_TMP"
  STAGE_SRC="$STAGE_TMP/new/"
elif run_git cat-file -e "$STAGING_REF:frontend/new/index.html" 2>/dev/null; then
  run_git archive "$STAGING_REF" frontend/new | tar -x -C "$STAGE_TMP"
  STAGE_SRC="$STAGE_TMP/frontend/new/"
else
  run_git archive "$STAGING_REF" frontend/public | tar -x -C "$STAGE_TMP"
  STAGE_SRC="$STAGE_TMP/frontend/public/"
fi
if [ ! -f "${STAGE_SRC}index.html" ]; then
  echo "git archive missing redesign index.html from $STAGING_REF" >&2
  exit 1
fi
rsync -a --delete --exclude 'images/wines/' "$STAGE_SRC" new/
# nginx serves /images/wines/ for both vhosts out of frontend/public, so the redesign
# reads the live uploads directly instead of keeping a copy that can go stale.
rm -rf new/images/wines
if [ ! -f new/index.html ]; then
  echo "new/index.html missing after rsync" >&2
  exit 1
fi
chown -R "$GIT_USER:$GIT_USER" new
echo "Staging files: $(find new -type f | wc -l) files (index.html ok)"

if [ -x "$APP_DIR/scripts/ensure_new_subdomain_dns.sh" ]; then
  echo "Ensuring Cloudflare DNS for new.${ZONE_NAME}"
  bash "$APP_DIR/scripts/ensure_new_subdomain_dns.sh" "$ZONE_NAME" || echo "DNS ensure failed (token/API); terraform apply can create the record"
fi

if [ -x "$APP_DIR/scripts/ensure_staging_admin_access.sh" ]; then
  echo "Ensuring Cloudflare Access covers https://new.${ZONE_NAME}/admin.html and /api/admin/*"
  bash "$APP_DIR/scripts/ensure_staging_admin_access.sh" "$ZONE_NAME" \
    || echo "Access ensure failed (token needs Access: Apps and Policies Edit, or run terraform apply for access.tf)"
fi

CERT="$APP_DIR/nginx/ssl/origin.crt"
if [ ! -f "$CERT" ] || ! openssl x509 -in "$CERT" -noout -text 2>/dev/null | grep -q "new.${ZONE_NAME}"; then
  echo "Regenerating origin certificate with SAN new.${ZONE_NAME}"
  bash "$APP_DIR/scripts/generate_origin_cert.sh" "$ZONE_NAME"
fi

if [ -f /usr/local/bin/wine-knot-refresh-secrets ]; then
  /usr/local/bin/wine-knot-refresh-secrets || true
fi

# Keep existing CORS and append staging origin if missing
if [ -f .env ] && ! grep -q "https://new.${ZONE_NAME}" .env; then
  sed -i "s|^CORS_ORIGINS=\\(.*\\)|CORS_ORIGINS=\\1,https://new.${ZONE_NAME}|" .env || true
fi

# Force-recreate nginx so bind mounts re-attach to the current directory inode.
"${COMPOSE[@]}" up -d --build --force-recreate nginx backend
docker image prune -f

echo "Verifying origin vhosts (loopback, bypasses Cloudflare)"
sleep 2
APEX_HTML="$(mktemp)"
NEW_HTML="$(mktemp)"
APEX_CODE="$(curl -sk -o "$APEX_HTML" -w '%{http_code}' -H "Host: ${ZONE_NAME}" https://127.0.0.1/ || true)"
NEW_CODE="$(curl -sk -o "$NEW_HTML" -w '%{http_code}' -H "Host: new.${ZONE_NAME}" https://127.0.0.1/ || true)"
APEX_TITLE="$(tr '\n' ' ' < "$APEX_HTML" | sed -n 's/.*<title>\([^<]*\)<.*/\1/p' | head -c 120 || true)"
NEW_TITLE="$(tr '\n' ' ' < "$NEW_HTML" | sed -n 's/.*<title>\([^<]*\)<.*/\1/p' | head -c 120 || true)"
echo "Origin HTTPS apex Host=${ZONE_NAME} → HTTP ${APEX_CODE} title=${APEX_TITLE}"
echo "Origin HTTPS new  Host=new.${ZONE_NAME} → HTTP ${NEW_CODE} title=${NEW_TITLE}"
dump_nginx_state() {
  "${COMPOSE[@]}" ps || true
  docker logs --tail 80 "$("${COMPOSE[@]}" ps -q nginx)" || true
}

# The apex is the live shop: a staging publish must never leave it broken.
if [ "$APEX_CODE" != "200" ]; then
  echo "Production origin check failed for ${ZONE_NAME}" >&2
  dump_nginx_state
  exit 1
fi
if [ "$NEW_CODE" != "200" ]; then
  echo "Staging origin check failed for new.${ZONE_NAME}" >&2
  dump_nginx_state
  exit 1
fi

# Both vhosts read wine photos from frontend/public/images/wines, so a sample
# upload must stay reachable on each host after the nginx overlay.
PHOTO_DIR="$APP_DIR/frontend/public/images/wines"
PHOTO_COUNT="$(find "$PHOTO_DIR" -type f 2>/dev/null | wc -l)"
echo "Wine photos on disk: ${PHOTO_COUNT} in frontend/public/images/wines"
SAMPLE_PHOTO="$(find "$PHOTO_DIR" -type f -printf '%f\n' 2>/dev/null | sort | head -1 || true)"
# Photo names are Hebrew with spaces, so the request path has to be percent-encoded byte by byte.
urlencode() {
  local LC_ALL=C s="$1" out="" i c
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9._~-]) out+="$c" ;;
      *) out+="$(printf '%%%02X' "'$c")" ;;
    esac
  done
  printf '%s' "$out"
}
if [ -n "$SAMPLE_PHOTO" ]; then
  SAMPLE_PATH="$(urlencode "$SAMPLE_PHOTO")"
  for HOST in "${ZONE_NAME}" "new.${ZONE_NAME}"; do
    CODE="$(curl -sk -o /dev/null -w '%{http_code}' -H "Host: ${HOST}" "https://127.0.0.1/images/wines/${SAMPLE_PATH}" || true)"
    echo "Photo ${SAMPLE_PHOTO} on ${HOST} → HTTP ${CODE}"
    if [ "$CODE" != "200" ]; then
      echo "Wine photo not served on ${HOST}" >&2
      dump_nginx_state
      exit 1
    fi
  done
fi
# Apex is the redesign; new. is the previous storefront. Fail if they are swapped back.
if ! grep -q '/css/site.css' "$APEX_HTML" || ! echo "$APEX_TITLE" | grep -q 'הרשימה של דורון'; then
  echo "Apex is not serving the redesign (title=${APEX_TITLE})" >&2
  rm -f "$APEX_HTML" "$NEW_HTML"
  dump_nginx_state
  exit 1
fi
if grep -q '/css/site.css' "$NEW_HTML" || ! echo "$NEW_TITLE" | grep -q 'חנות יין אונליין'; then
  echo "new.${ZONE_NAME} is not serving the previous storefront (title=${NEW_TITLE})" >&2
  rm -f "$APEX_HTML" "$NEW_HTML"
  dump_nginx_state
  exit 1
fi
for HOST in "${ZONE_NAME}" "new.${ZONE_NAME}"; do
  ADMIN_MARK="$(curl -sk -H "Host: ${HOST}" https://127.0.0.1/admin.html || true)"
  if ! printf '%s' "$ADMIN_MARK" | grep -q "const API = '/api/admin'"; then
    echo "Admin page missing on ${HOST}" >&2
    rm -f "$APEX_HTML" "$NEW_HTML"
    dump_nginx_state
    exit 1
  fi
  echo "Admin page ok on ${HOST}"
done
rm -f "$APEX_HTML" "$NEW_HTML"

echo "Redesign from $STAGING_REF → https://${ZONE_NAME}"
echo "Previous storefront → https://new.${ZONE_NAME}"
echo "Git HEAD stays $(run_git rev-parse --short HEAD) ($(run_git rev-parse --abbrev-ref HEAD))"
