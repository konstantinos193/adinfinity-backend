#!/bin/bash
# Blue-green cutover for adinfinity-backend.
#
# This script does NOT build anything. The image is built and pushed to ghcr by
# .github/workflows/deploy.yml on a GitHub runner, where the layer cache lives
# between runs; the VPS only pulls it, syncs the DB schema, and swaps Traefik over.
#
#   Usage: deploy.sh <image-ref>
#   e.g.   deploy.sh ghcr.io/konstantinos193/adinfinity-backend:42
set -euo pipefail

NEW_IMAGE="${1:-}"
if [ -z "$NEW_IMAGE" ]; then
    echo "Usage: $0 <image-ref>" >&2
    exit 1
fi
# Docker refuses uppercase in a repository name, and GitHub org/repo names are
# not normalised for us.
NEW_IMAGE=$(printf '%s' "$NEW_IMAGE" | tr '[:upper:]' '[:lower:]')
IMAGE_REPO="${NEW_IMAGE%:*}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Traefik (host network) watches this directory and reloads on write. nginx was
# retired for Traefik on 30/11/2026; every deploy from then until 19/12/2026
# failed here writing /etc/nginx/conf.d/adinfinity-upstream.conf.
ROUTE_FILE=${ROUTE_FILE:-/root/asterias-backend/traefik/dynamic/adinfinity-api.yml}
STATE_FILE="$REPO_DIR/.active-color"
LOCAL_IMAGE=adinfinity-backend
NETWORK=adinfinity-net
DB_CONTAINER=${DB_CONTAINER:-adinfinity-pg}
KEEP_IMAGES=${KEEP_IMAGES:-3}
LOCK_FILE=/var/lock/adinfinity-deploy.lock
LOCK_WAIT=600

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

cd "$REPO_DIR"

# ---------------------------------------------------------------------------
# Host deploy lock
# ---------------------------------------------------------------------------
# GitHub's concurrency group already queues runs of this workflow, but a manual
# deploy from a shell would not be covered. Two overlapping cutovers fight over
# the route file and can leave Traefik pointing at a container the other run
# has already stopped.
exec 9>"$LOCK_FILE" || { log "ERROR: cannot open $LOCK_FILE"; exit 1; }
if ! flock -w "$LOCK_WAIT" 9; then
    log "ERROR: timed out after ${LOCK_WAIT}s waiting for another deploy to finish"
    exit 1
fi

# ---------------------------------------------------------------------------
# Pick the idle colour
# ---------------------------------------------------------------------------
CURRENT=$(cat "$STATE_FILE" 2>/dev/null || echo "blue")
if [ "$CURRENT" = "blue" ]; then
    NEXT="green"; NEXT_PORT=3011
else
    NEXT="blue";  NEXT_PORT=3010
fi

log "=== Deploy: $CURRENT → $NEXT (port $NEXT_PORT) ==="
log "Image: $NEW_IMAGE"

# ---------------------------------------------------------------------------
# Network: the API reaches Postgres by container name, so the standalone DB
# container has to sit on the same user-defined network (the default bridge
# has no DNS). Both steps are idempotent; the attach survives our own
# restarts but not a recreate of the DB container, hence checking every run.
# ---------------------------------------------------------------------------
docker network inspect "$NETWORK" >/dev/null 2>&1 || {
    log "Creating network $NETWORK..."
    docker network create "$NETWORK" >/dev/null
}
if ! docker inspect "$DB_CONTAINER" --format '{{json .NetworkSettings.Networks}}' 2>/dev/null | grep -q "\"$NETWORK\""; then
    log "Attaching $DB_CONTAINER to $NETWORK..."
    docker network connect "$NETWORK" "$DB_CONTAINER"
fi

# ---------------------------------------------------------------------------
# Pull the prebuilt image
# ---------------------------------------------------------------------------
if [ -n "${GHCR_TOKEN:-}" ]; then
    log "Logging in to ghcr.io as ${GHCR_USER:-unknown}..."
    printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u "${GHCR_USER:?GHCR_USER not set}" --password-stdin
fi

log "Pulling $NEW_IMAGE..."
PULLED=false
for attempt in 1 2 3; do
    if docker pull "$NEW_IMAGE"; then
        PULLED=true
        break
    fi
    log "  pull failed (attempt $attempt/3), retrying in $((attempt * 10))s..."
    sleep $((attempt * 10))
done
if [ "$PULLED" = false ]; then
    log "ERROR: could not pull $NEW_IMAGE — staying on $CURRENT"
    exit 1
fi

# docker-compose.yml pins each profile to adinfinity-backend:<colour>, so the
# pulled digest is retagged rather than the compose file being rewritten.
docker tag "$NEW_IMAGE" "$LOCAL_IMAGE:$NEXT"

# ---------------------------------------------------------------------------
# Sync the DB schema from the new image, before it takes traffic
# ---------------------------------------------------------------------------
# `db push` without --accept-data-loss aborts rather than drop columns, so a
# destructive schema change fails here and the old colour keeps serving.
# Additive changes are safe for the still-running old code. Run through
# compose (not `docker run --env-file`) so .env is parsed the same way the
# service container sees it — plain `docker run` keeps the quotes around
# DATABASE_URL.
log "Syncing DB schema (prisma db push)..."
if ! docker compose --profile "$NEXT" run --rm --no-deps --name adinfinity-schema-sync \
        "backend-$NEXT" npx prisma db push; then
    log "ERROR: schema sync failed — staying on $CURRENT"
    exit 1
fi

# ---------------------------------------------------------------------------
# Start the idle colour
# ---------------------------------------------------------------------------
log "Starting $NEXT container..."
docker compose --profile "$NEXT" up -d --force-recreate

log "Health-checking port $NEXT_PORT..."
HEALTHY=false
for i in $(seq 1 40); do
    if curl -sf "http://127.0.0.1:$NEXT_PORT/health" > /dev/null 2>&1; then
        HEALTHY=true
        log "Healthy on attempt $i"
        break
    fi
    log "  attempt $i/40 — waiting 3s..."
    sleep 3
done

if [ "$HEALTHY" = false ]; then
    log "ERROR: health check failed — staying on $CURRENT"
    docker compose --profile "$NEXT" logs --tail=100 || true
    docker compose --profile "$NEXT" down 2>/dev/null || true
    exit 1
fi

# ---------------------------------------------------------------------------
# Cut Traefik over
# ---------------------------------------------------------------------------
# The router has its own names and priority 1000, so it wins over any older
# static `adinfinity` router for the same host. Written to a temp file and
# renamed, so Traefik never reads half a file.
log "Switching Traefik route to port $NEXT_PORT..."
PREV_ROUTE=$(cat "$ROUTE_FILE" 2>/dev/null || true)
TMP_ROUTE="$(dirname "$ROUTE_FILE")/.adinfinity-api.yml.tmp"
cat > "$TMP_ROUTE" <<EOF
# GENERATED by /opt/adinfinity-backend/scripts/deploy.sh on every cutover.
# Live colour: adinfinity-$NEXT (http://127.0.0.1:$NEXT_PORT). Hand edits are lost.
http:
  routers:
    adinfinity-api:
      rule: "Host(\`api.adinfinity.gr\`)"
      entryPoints: [websecure]
      priority: 1000
      service: adinfinity-api
      middlewares:
        - body-small@file
        - adinfinity-api-colour
      tls: {}
  middlewares:
    adinfinity-api-colour:
      headers:
        customResponseHeaders:
          X-Adinfinity-Api-Colour: "$NEXT"
  services:
    adinfinity-api:
      loadBalancer:
        servers:
          - url: "http://127.0.0.1:$NEXT_PORT"
        passHostHeader: true
EOF
mv "$TMP_ROUTE" "$ROUTE_FILE"

# Prove the public name now reaches the new colour before the old one stops.
SWITCHED=0
for _ in $(seq 1 10); do
    sleep 2
    COLOUR=$(curl -sk -o /dev/null -D - --max-time 5 \
        --resolve "api.adinfinity.gr:443:127.0.0.1" "https://api.adinfinity.gr/health" \
        | tr -d '\r' | awk -F': ' 'tolower($1)=="x-adinfinity-api-colour"{print $2}')
    if [ "$COLOUR" = "$NEXT" ]; then SWITCHED=1; break; fi
done
if [ "$SWITCHED" != 1 ]; then
    log "ERROR: Traefik did not route api.adinfinity.gr to $NEXT — restoring the previous route"
    if [ -n "$PREV_ROUTE" ]; then
        printf '%s\n' "$PREV_ROUTE" > "$ROUTE_FILE"
    else
        rm -f "$ROUTE_FILE"
    fi
    docker compose --profile "$NEXT" down 2>/dev/null || true
    exit 1
fi

echo "$NEXT" > "$STATE_FILE"
log "Traefik switched — traffic on $NEXT"

# ---------------------------------------------------------------------------
# Retire the old colour
# ---------------------------------------------------------------------------
log "Stopping old $CURRENT container..."
docker compose --profile "$CURRENT" down 2>/dev/null || true
docker stop "adinfinity-$CURRENT" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Reclaim disk
# ---------------------------------------------------------------------------
# Keep the newest few pulled tags so a rollback is a retag away, drop the rest.
log "Pruning old images (keeping newest $KEEP_IMAGES of $IMAGE_REPO)..."
docker images "$IMAGE_REPO" --format '{{.Tag}}' \
    | grep -E '^[0-9]+$' \
    | sort -nr \
    | tail -n +"$((KEEP_IMAGES + 1))" \
    | while read -r tag; do
        docker rmi "$IMAGE_REPO:$tag" >/dev/null 2>&1 \
            && log "  removed $IMAGE_REPO:$tag" \
            || log "  kept $IMAGE_REPO:$tag (still in use)"
    done
docker image prune -f >/dev/null 2>&1 || true

log "=== Done — serving from $NEXT on port $NEXT_PORT ==="
