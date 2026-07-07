#!/usr/bin/env bash
# auto-deploy.sh - run from appuser cron every few minutes.
# Fetches origin/main and runs deploy.sh only when the server is behind.
set -euo pipefail

APP_DIR=/app

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"
}

cd "$APP_DIR"

log "cron check started"

if ! FETCH_OUT=$(git fetch origin main 2>&1); then
  log "ERROR: git fetch failed: $FETCH_OUT"
  exit 1
fi
if [ -n "$FETCH_OUT" ]; then
  log "$FETCH_OUT"
fi

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse origin/main)

if [ "$LOCAL" = "$REMOTE" ]; then
  log "up to date ($LOCAL)"
  exit 0
fi

log "deploy needed: $LOCAL -> $REMOTE"
exec bash "$APP_DIR/deploy.sh"
