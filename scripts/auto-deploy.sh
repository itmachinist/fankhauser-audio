#!/usr/bin/env bash
# auto-deploy.sh - run from appuser cron every few minutes.
# Fetches origin/main and runs deploy.sh only when the server is behind.
set -euo pipefail

APP_DIR=/app
LOG_PREFIX="[auto-deploy $(date -u +"%Y-%m-%dT%H:%M:%SZ")]"

log() { echo "$LOG_PREFIX $*"; }

cd "$APP_DIR"

if ! git fetch origin main 2>&1; then
  log "ERROR: git fetch failed (SSH key, network, or git remote?)"
  exit 1
fi

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse origin/main)

if [ "$LOCAL" = "$REMOTE" ]; then
  exit 0
fi

log "deploy needed: $LOCAL -> $REMOTE"
exec bash "$APP_DIR/deploy.sh"
