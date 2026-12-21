#!/usr/bin/env bash
# Paper LMS — Safe Deployment Script
# Usage: ./scripts/deploy.sh [version] [--dry-run] [--skip-backup] [--yes]
#
# Performs a full deployment with:
#   - Pre-flight checks (Docker, disk space, service status)
#   - Pre-deployment database backup (verified)
#   - Image build with version tagging
#   - Database migrations
#   - Rolling restart with health checks
#   - Auto-rollback on failure
#
# Environment:
#   COMPOSE_FILE — Path to docker-compose.prod.yml (auto-detected)
#   POSTGRES_PASSWORD — Required (loaded from .env)

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="${COMPOSE_FILE:-$PROJECT_DIR/deployments/docker/docker-compose.prod.yml}"
# Optional override (host-specific topology — e.g. host-nginx-terminates-TLS,
# port remap, extra env passthrough). Loaded when present; ignored otherwise.
# Critical: without this, deploy.sh recreates containers without the override's
# env vars + port remap and the next deploy 502s + restart-loops.
OVERRIDE_FILE="${OVERRIDE_FILE:-$PROJECT_DIR/deployments/docker/docker-compose.override.yml}"
# Project-root .env. docker compose's default search is the compose-file's
# directory, which misses the canonical location at the repo root.
ENV_FILE="${ENV_FILE:-$PROJECT_DIR/.env}"
DEPLOY_DIR="$PROJECT_DIR/.deploy"
LOG_DIR="$PROJECT_DIR/logs/deploys"
# Health checks run INSIDE the backend container via `dc exec`. We don't
# curl the host's 127.0.0.1:3000 because (a) the backend port isn't published
# to the host on the standard topology — host nginx terminates TLS and proxies
# through the frontend container — and (b) on multi-tenant hosts something
# else may already own port 3000, which would give a false positive against
# the wrong service. Going through `dc exec` always lands on paper-lms.
HEALTH_PATH="/health"
READY_PATH="/ready"
HEALTH_TIMEOUT=30
MIN_DISK_MB=2048

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
VERSION="${1:-}"
DRY_RUN=false
SKIP_BACKUP=false
AUTO_YES=false

shift 2>/dev/null || true
for arg in "$@"; do
  case "$arg" in
    --dry-run)    DRY_RUN=true ;;
    --skip-backup) SKIP_BACKUP=true ;;
    --yes|-y)     AUTO_YES=true ;;
    *)            echo "Unknown option: $arg"; exit 1 ;;
  esac
done

if [ -z "$VERSION" ]; then
  VERSION="$(date +%Y.%m.%d)-$(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || echo 'manual')"
fi

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
DEPLOY_LOG="$LOG_DIR/deploy_${VERSION}_${TIMESTAMP}.log"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# dc wraps `docker compose` with the canonical -f / --env-file flags so every
# invocation in this script picks up the override file (when present) and the
# project-root .env. Replaces the previous bare `docker compose -f $COMPOSE_FILE`
# pattern which silently dropped both, causing env-less restarts + host-port
# binding conflicts on hosts using docker-compose.override.yml.
dc() {
  local compose_args=(-f "$COMPOSE_FILE")
  [ -f "$OVERRIDE_FILE" ] && compose_args+=(-f "$OVERRIDE_FILE")
  [ -f "$ENV_FILE" ] && compose_args+=(--env-file "$ENV_FILE")
  docker compose "${compose_args[@]}" "$@"
}

# probe_backend curls the backend container directly via `dc exec`. Returns
# the response body on stdout, exit 0 on success / non-zero on failure. The
# alpine image ships wget, not curl. Errors and "set -e/pipefail" are
# swallowed so callers can branch on the actual response.
probe_backend() {
  local path="$1"
  set +e +o pipefail
  local out
  out=$(dc exec -T backend wget -qO- "http://127.0.0.1:3000${path}" 2>/dev/null)
  local rc=$?
  set -eo pipefail
  printf '%s' "$out"
  return $rc
}

# The backend image runs as uid/gid 10001 and the frontend (nginx) as
# uid/gid 101 (deployments/docker/Dockerfile.*). Containers before
# 2026-12 ran as root, so storage they wrote is root-owned.

# backend_ids prints "uid:gid" the new backend really runs as: the image's
# USER, or a `user:` the host override sets, which wins over it.
backend_ids() {
  IMAGE_TAG=latest dc run --rm --no-deps -T --entrypoint /bin/sh backend -c 'echo "$(id -u):$(id -g)"' | tr -d '\r'
}

# own_file_storage hands the backend's file storage to the uid:gid the new
# backend runs as. `own_file_storage run` uses a one-off root container with
# the service's own volumes (override included); `own_file_storage exec`
# runs as root inside the live backend, once no root-era writer is left.
# Only entries not already owned are touched, so a re-run is quick, and
# storage that is already the backend's (say, an override's user) is left
# as it is.
own_file_storage() {
  local ids script
  ids=$(backend_ids) || return 1
  case "$ids" in
    *[!0-9:]*|"") return 1 ;;
    0:*) return 0 ;;  # an override runs the backend as root: nothing to do
  esac
  script='d="${FILE_STORAGE_PATH:-/data/files}"; [ -d "$d" ] || exit 0;
    find "$d" \( ! -user '"${ids%%:*}"' -o ! -group '"${ids##*:}"' \) -exec chown -h '"$ids"' {} +'
  if [ "$1" = exec ]; then
    dc exec -T --user 0 backend /bin/sh -c "$script"
  else
    IMAGE_TAG=latest dc run --rm --no-deps -T --user 0 --entrypoint /bin/sh backend -c "$script"
  fi
}

# nginx_preflight runs `nginx -t` in the new frontend image with this host's
# mounts. Sets NGINX_TEST (output) and NGINX_RC (0 = usable).
nginx_preflight() {
  set +e
  NGINX_TEST=$(IMAGE_TAG=latest dc run --rm --no-deps -T --entrypoint nginx frontend -t 2>&1)
  NGINX_RC=$?
  set -e
  if [ $NGINX_RC -ne 0 ] && printf '%s' "$NGINX_TEST" | grep -q 'host not found in upstream'; then
    warn "nginx -t stopped at 'host not found in upstream' (no backend running), so certs and ports were not checked; the frontend start check will catch a problem."
    NGINX_RC=0
  fi
  return $NGINX_RC
}

# grant_certs_to_nginx makes the TLS files the running frontend mounts at
# /etc/nginx/certs readable by gid 101 (chgrp 101, chmod g+r), the group the
# frontend now runs as. Root-only key files were fine while nginx's master ran
# as root. Uses the mount the running container really has, override
# included, and only adds group read; nothing becomes world-readable.
grant_certs_to_nginx() {
  local cid mount kind name src target
  cid=$(dc ps -q frontend 2>/dev/null | head -1)
  [ -n "$cid" ] || return 1
  mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/nginx/certs"}}{{.Type}}|{{.Name}}|{{.Source}}{{end}}{{end}}' "$cid")
  IFS='|' read -r kind name src <<<"$mount"
  case "$kind" in
    bind)   target="$src" ;;
    volume) target="$name" ;;
    *)      return 1 ;;
  esac
  [ -n "$target" ] || return 1
  warn "nginx runs as uid/gid 101 now; giving gid 101 read access to the TLS files in $target"
  local g101
  g101=$(getent group 101 2>/dev/null | cut -d: -f1 || true)
  warn "  (gid 101 on this host is: ${g101:-no named group})"
  docker run --rm --user 0 --entrypoint /bin/sh -v "$target:/c" "paper-lms-frontend:latest" -c \
    'chgrp -R 101 /c && find /c -type f -exec chmod g+r {} + && find /c -type d -exec chmod g+rx {} +' \
    | tee -a "$DEPLOY_LOG"
}

log()   { echo -e "${BLUE}[DEPLOY]${NC} $*" | tee -a "$DEPLOY_LOG" 2>/dev/null || echo -e "${BLUE}[DEPLOY]${NC} $*"; }
ok()    { echo -e "${GREEN}[  OK  ]${NC} $*" | tee -a "$DEPLOY_LOG" 2>/dev/null || echo -e "${GREEN}[  OK  ]${NC} $*"; }
warn()  { echo -e "${YELLOW}[ WARN ]${NC} $*" | tee -a "$DEPLOY_LOG" 2>/dev/null || echo -e "${YELLOW}[ WARN ]${NC} $*"; }
fail()  { echo -e "${RED}[FAILED]${NC} $*" | tee -a "$DEPLOY_LOG" 2>/dev/null || echo -e "${RED}[FAILED]${NC} $*"; exit 1; }

confirm() {
  if [ "$AUTO_YES" = true ]; then return 0; fi
  read -r -p "$1 [y/N] " answer
  [[ "$answer" =~ ^[yY]$ ]] || { log "Aborted by user."; exit 0; }
}

dry_run_exec() {
  if [ "$DRY_RUN" = true ]; then
    log "[DRY RUN] $*"
    return 0
  fi
  "$@"
}

# ---------------------------------------------------------------------------
# Auto-rollback
# ---------------------------------------------------------------------------
rollback() {
  warn "================================================="
  warn "  DEPLOYMENT FAILED — STARTING AUTO-ROLLBACK"
  warn "================================================="

  local reason="${1:-unknown failure}"
  log "Rollback reason: $reason"

  # Retag previous images back to latest. The compose services run
  # paper-lms-<svc>:${IMAGE_TAG:-latest}, so :latest is what they start.
  local have_previous=true
  for svc in backend frontend; do
    if docker image inspect "paper-lms-${svc}:previous" >/dev/null 2>&1; then
      log "Retagging paper-lms-${svc}:previous → latest"
      docker tag "paper-lms-${svc}:previous" "paper-lms-${svc}:latest"
    else
      warn "No paper-lms-${svc}:previous image — ${svc} stays on the new build"
      have_previous=false
    fi
  done

  # Restart services with previous images (force-recreate: the tag name
  # is unchanged, only the image behind it).
  log "Restarting backend with previous image..."
  IMAGE_TAG=latest dc up -d --no-deps --force-recreate backend

  log "Waiting for backend health..."
  local i=0
  while [ $i -lt $HEALTH_TIMEOUT ]; do
    if probe_backend "$HEALTH_PATH" >/dev/null 2>&1; then
      ok "Backend recovered after rollback"
      break
    fi
    sleep 1
    i=$((i + 1))
  done

  IMAGE_TAG=latest dc up -d --no-deps --force-recreate frontend

  if [ "$have_previous" = false ]; then
    warn "Previous images were missing; the code may not have been rolled back."
  fi
  warn "================================================="
  warn "  ROLLBACK COMPLETE (code only)"
  warn ""
  warn "  Database migrations were NOT rolled back."
  warn "  If the migration changed the schema in a way"
  warn "  incompatible with the previous code, run:"
  warn ""
  warn "    ./scripts/deploy-rollback.sh --restore-db"
  warn ""
  warn "  This will restore the pre-deploy DB backup."
  warn "================================================="

  exit 1
}

# ---------------------------------------------------------------------------
# Step 0: Setup
# ---------------------------------------------------------------------------
mkdir -p "$DEPLOY_DIR" "$LOG_DIR"

echo ""
log "================================================="
log "  Paper LMS Deployment"
log "  Version:  $VERSION"
log "  Time:     $(date)"
if [ "$DRY_RUN" = true ]; then
  log "  Mode:     DRY RUN (no changes will be made)"
fi
log "================================================="
echo ""

# ---------------------------------------------------------------------------
# Step 1: Pre-flight checks
# ---------------------------------------------------------------------------
log "Step 1: Pre-flight checks"

# Docker running?
docker info >/dev/null 2>&1 || fail "Docker is not running"
ok "Docker is running"

# Compose file exists?
[ -f "$COMPOSE_FILE" ] || fail "Compose file not found: $COMPOSE_FILE"
ok "Compose file found: $COMPOSE_FILE"

# .env exists?
if [ -f "$PROJECT_DIR/.env" ]; then
  ok ".env file found"
else
  warn ".env file not found — ensure environment variables are set"
fi

# Disk space check
AVAILABLE_MB=$(df -m "$PROJECT_DIR" | awk 'NR==2 {print $4}')
if [ "$AVAILABLE_MB" -lt "$MIN_DISK_MB" ]; then
  fail "Insufficient disk space: ${AVAILABLE_MB}MB available, ${MIN_DISK_MB}MB required"
fi
ok "Disk space: ${AVAILABLE_MB}MB available (minimum: ${MIN_DISK_MB}MB)"

# Record current service status
log "Current service status:"
dc ps 2>/dev/null | tee -a "$DEPLOY_LOG" || warn "No services currently running"

echo ""

# ---------------------------------------------------------------------------
# Step 2: Pre-deployment database backup
# ---------------------------------------------------------------------------
if [ "$SKIP_BACKUP" = true ]; then
  warn "Step 2: Skipping backup (--skip-backup flag)"
else
  log "Step 2: Pre-deployment database backup"

  # Check postgres is healthy
  if ! dc ps postgres 2>/dev/null | grep -q "healthy"; then
    # Try to check if it's at least running
    if ! dc ps postgres 2>/dev/null | grep -q "Up"; then
      fail "PostgreSQL is not running. Start it first: cd $PROJECT_DIR && ./scripts/deploy.sh $VERSION --skip-backup"
    fi
    warn "PostgreSQL health status unclear, attempting backup anyway..."
  else
    ok "PostgreSQL is healthy"
  fi

  BACKUP_FILENAME="pre_deploy_${VERSION}_${TIMESTAMP}.sql.gz"

  if [ "$DRY_RUN" = true ]; then
    log "[DRY RUN] Would create backup: $BACKUP_FILENAME"
  else
    log "Creating backup: $BACKUP_FILENAME"

    # Run backup via the backup container's postgres tools. The backup
    # service's entrypoint is ["/bin/sh", "-c"] (for its daily loop), so a
    # plain `run backup sh -c "..."` becomes `/bin/sh -c sh -c "..."` — a
    # bare shell that exits 0 without running anything. Override the
    # entrypoint so the command string is what runs.
    backup_sh() { dc run --rm -T --entrypoint /bin/sh backup -c "$1"; }

    backup_sh "set -o pipefail; pg_dump \"\$DATABASE_URL\" --no-owner --no-privileges | gzip > /backups/$BACKUP_FILENAME" \
      || fail "pg_dump failed; not deploying without a backup."

    # Verify backup exists and has content
    BACKUP_SIZE=$(backup_sh "stat -c%s /backups/$BACKUP_FILENAME 2>/dev/null || echo 0" | tr -cd '0-9')
    BACKUP_SIZE=${BACKUP_SIZE:-0}

    if [ "$BACKUP_SIZE" -lt 1024 ]; then
      fail "Backup file is too small (${BACKUP_SIZE} bytes). Backup may have failed."
    fi
    ok "Backup created: $BACKUP_FILENAME ($(( BACKUP_SIZE / 1024 )) KB)"

    # Verify gzip integrity and that it is a pg_dump
    backup_sh "gzip -t /backups/$BACKUP_FILENAME && gunzip -c /backups/$BACKUP_FILENAME | head -c 4096 | grep -q 'PostgreSQL database dump'" \
      || fail "Backup $BACKUP_FILENAME is not a valid gzip'd pg_dump."
    ok "Backup integrity verified (gzip + pg_dump header)"
  fi
fi

echo ""

# ---------------------------------------------------------------------------
# Step 3: Save rollback metadata
# ---------------------------------------------------------------------------
log "Step 3: Saving rollback metadata"

# Get current migration version if possible
CURRENT_MIGRATE_VERSION="unknown"
if dc ps backend 2>/dev/null | grep -q "Up"; then
  CURRENT_MIGRATE_VERSION=$(dc exec -T backend ./migrate version 2>/dev/null | head -1 || echo "unknown")
fi

PREVIOUS_VERSION="unknown"
if [ -f "$DEPLOY_DIR/current_version" ]; then
  PREVIOUS_VERSION=$(cat "$DEPLOY_DIR/current_version")
fi

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would save rollback metadata"
else
  # key=value lines, one per line, read by deploy-rollback.sh. Values can
  # contain spaces (e.g. "Version: 64 (dirty: false)"), so they are never
  # sourced as shell.
  {
    printf 'previous_version=%s\n' "$PREVIOUS_VERSION"
    printf 'migration_version=%s\n' "$CURRENT_MIGRATE_VERSION"
    printf 'backup_filename=%s\n' "${BACKUP_FILENAME:-none}"
    printf 'deploy_timestamp=%s\n' "$TIMESTAMP"
    printf 'rolled_back=false\n'
  } > "$DEPLOY_DIR/previous_deploy"

  echo "$VERSION" > "$DEPLOY_DIR/current_version"
  ok "Rollback metadata saved to $DEPLOY_DIR/previous_deploy"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 4: Tag previous images
# ---------------------------------------------------------------------------
log "Step 4: Tagging previous images for rollback"

# Tag whatever image each running container uses (by image id), so this
# works whatever the image was named when it was built.
for svc in backend frontend; do
  CID=$(dc ps -q "$svc" 2>/dev/null | head -1)
  if [ -n "$CID" ]; then
    RUNNING_IMAGE=$(docker inspect --format '{{.Image}}' "$CID")
    dry_run_exec docker tag "$RUNNING_IMAGE" "paper-lms-${svc}:previous"
    ok "Tagged running ${svc} image → paper-lms-${svc}:previous"
  else
    warn "No running ${svc} container (first deploy?) — nothing to roll back to"
  fi
done

echo ""

# ---------------------------------------------------------------------------
# Step 5: Build new images
# ---------------------------------------------------------------------------
log "Step 5: Building new images"

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would build backend and frontend images with VERSION=$VERSION"
else
  confirm "Ready to build. This will take a few minutes. Continue?"

  VERSION="$VERSION" IMAGE_TAG="$VERSION" dc build --no-cache backend frontend \
    || fail "Image build failed. Previous containers are still running."

  # Tag with version and latest
  for svc in backend frontend; do
    docker tag "paper-lms-${svc}:${VERSION}" "paper-lms-${svc}:latest" \
      || fail "Built image paper-lms-${svc}:${VERSION} not found. Previous containers are still running."
    ok "Built and tagged paper-lms-${svc}:${VERSION} (→ :latest)"
  done
fi

echo ""

# ---------------------------------------------------------------------------
# Step 5b: Check the new images can run as their non-root users
# ---------------------------------------------------------------------------
# Done before migrations, so a failure here leaves the old release running
# untouched.
log "Step 5b: Non-root pre-flight"

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would hand file storage to the backend's user and run nginx -t as uid 101"
else
  own_file_storage run \
    || fail "Could not hand file storage to the backend's user. Previous containers are still running."
  ok "File storage owned by the backend's user ($(backend_ids))"

  # nginx -t reads the config and the TLS cert/key from this host's mounts,
  # as the image's own user. "host not found in upstream" only means no
  # backend container is up yet (first deploy), not a broken config.
  if ! nginx_preflight; then
    if printf '%s' "$NGINX_TEST" | grep -qE 'cannot load certificate.*/etc/nginx/certs/.*Permission denied' && grant_certs_to_nginx; then
      nginx_preflight || true
    fi
  fi
  if [ $NGINX_RC -ne 0 ]; then
    printf '%s\n' "$NGINX_TEST" | tee -a "$DEPLOY_LOG"
    fail "New frontend image failed 'nginx -t' as uid 101. Previous containers are still running."
  fi
  ok "nginx -t passes as uid 101"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 6: Run database migrations
# ---------------------------------------------------------------------------
log "Step 6: Running database migrations"

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would run: docker compose run --rm backend ./migrate up"
else
  log "Running migrations (old backend is still serving traffic)..."

  if ! VERSION="$VERSION" IMAGE_TAG=latest dc run --rm backend ./migrate up; then
    warn "================================================="
    warn "  MIGRATION FAILED"
    warn ""
    warn "  The old backend is still running."
    warn "  The database may be in a dirty state."
    warn ""
    # Build the manual-recovery command line with whatever -f / --env-file
    # flags this run was using, so a copy-paste actually works.
    DC_HINT="docker compose -f $COMPOSE_FILE"
    [ -f "$OVERRIDE_FILE" ] && DC_HINT="$DC_HINT -f $OVERRIDE_FILE"
    [ -f "$ENV_FILE" ] && DC_HINT="$DC_HINT --env-file $ENV_FILE"
    warn "  To check migration status:"
    warn "    $DC_HINT run --rm backend ./migrate version"
    warn ""
    warn "  If dirty, force to the last clean version:"
    warn "    $DC_HINT run --rm backend ./migrate force <VERSION>"
    warn ""
    warn "  Then fix the migration SQL and re-run this script."
    warn "================================================="
    fail "Migration failed. Deployment halted."
  fi

  ok "Migrations applied successfully"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 7: Rolling restart
# ---------------------------------------------------------------------------
log "Step 7: Rolling restart"

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would restart backend, wait for health, then restart frontend"
else
  # Restart backend (postgres stays up)
  log "Restarting backend..."
  VERSION="$VERSION" IMAGE_TAG=latest dc up -d --no-deps backend

  # Wait for backend health
  log "Waiting for backend health check (timeout: ${HEALTH_TIMEOUT}s)..."
  HEALTHY=false
  for i in $(seq 1 $HEALTH_TIMEOUT); do
    if probe_backend "$HEALTH_PATH" >/dev/null 2>&1; then
      HEALTHY=true
      ok "Backend healthy after ${i}s"
      break
    fi
    sleep 1
  done

  if [ "$HEALTHY" = false ]; then
    rollback "Backend failed health check after ${HEALTH_TIMEOUT}s"
  fi

  # The old (root) backend kept serving until just now: hand over anything
  # it wrote since Step 5b. No root-era writer is left at this point.
  own_file_storage exec || rollback "Could not hand file storage to the backend's user"

  # Restart frontend
  log "Restarting frontend..."
  VERSION="$VERSION" IMAGE_TAG=latest dc up -d --no-deps frontend

  # Give nginx time to start, then make sure the new container is running
  # and has not restarted (a crash loop can show "Up" between restarts).
  sleep 5
  FRONTEND_CID=$(dc ps -q frontend 2>/dev/null | head -1)
  FRONTEND_STATE=$( [ -n "$FRONTEND_CID" ] && docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$FRONTEND_CID" 2>/dev/null || true)
  if [ "$FRONTEND_STATE" != "true 0" ]; then
    dc logs --tail 20 frontend 2>&1 | tee -a "$DEPLOY_LOG" || true
    rollback "Frontend failed to start (state: ${FRONTEND_STATE:-none})"
  fi
  ok "Frontend started"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 8: Post-deployment verification
# ---------------------------------------------------------------------------
log "Step 8: Post-deployment verification"

if [ "$DRY_RUN" = true ]; then
  log "[DRY RUN] Would verify /health and /ready endpoints"
else
  # Check /health. Test for the substring in an `if` so a non-match doesn't
  # trip set -e/pipefail before we can branch into rollback.
  HEALTH_RESPONSE=$(probe_backend "$HEALTH_PATH" || true)
  if printf '%s' "$HEALTH_RESPONSE" | grep -q '"status":"healthy"'; then
    ok "/health → healthy"
  else
    warn "/health returned: ${HEALTH_RESPONSE:-<empty>}"
    rollback "Health check returned unhealthy status"
  fi

  # Check /ready. Same pattern; /ready returns `"ready":true` when every
  # load-bearing dependency (DB, encryption keys) is up.
  READY_RESPONSE=$(probe_backend "$READY_PATH" || true)
  if printf '%s' "$READY_RESPONSE" | grep -q '"ready":true'; then
    ok "/ready → ready"
  else
    warn "/ready returned: ${READY_RESPONSE:-<empty>}"
    rollback "Readiness check failed"
  fi

  # The backend no longer runs as root: make sure it can still write
  # uploads. /health and /ready don't touch file storage.
  if dc exec -T backend sh -c 'd="${FILE_STORAGE_PATH:-/data/files}"; [ ! -d "$d" ] || { f="$d/.deploy-write-check"; : > "$f" && rm -f "$f"; }'; then
    ok "File storage is writable by the backend"
  else
    rollback "Backend cannot write to its file storage"
  fi

  # List all service states
  log "Service status after deployment:"
  dc ps | tee -a "$DEPLOY_LOG"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 9: Success
# ---------------------------------------------------------------------------
log "================================================="
log "  DEPLOYMENT SUCCESSFUL"
log ""
log "  Version:    $VERSION"
log "  Time:       $(date)"
log "  Log:        $DEPLOY_LOG"
if [ "$SKIP_BACKUP" != true ] && [ "$DRY_RUN" != true ]; then
  log "  Backup:     $BACKUP_FILENAME"
fi
log ""
log "  To rollback (code only):"
log "    ./scripts/deploy-rollback.sh"
log ""
log "  To rollback (code + database):"
log "    ./scripts/deploy-rollback.sh --restore-db"
log "================================================="
