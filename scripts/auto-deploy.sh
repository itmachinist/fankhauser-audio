#!/usr/bin/env bash
# auto-deploy.sh - run from appuser cron every few minutes.
# Fetches origin/main and runs deploy.sh only when the server is behind.
set -euo pipefail

APP_DIR=/app
cd "$APP_DIR"

git fetch origin main 2>&1

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse origin/main)

if [ "$LOCAL" = "$REMOTE" ]; then
  exit 0
fi

echo "==> $(date -u +"%Y-%m-%dT%H:%M:%SZ") deploy needed: $LOCAL -> $REMOTE"
exec bash "$APP_DIR/deploy.sh"
