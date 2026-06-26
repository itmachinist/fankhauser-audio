#!/usr/bin/env bash
# deploy.sh - pull the latest code from GitHub and restart the app.
# Usage:  bash /app/deploy.sh
set -euo pipefail

APP_DIR=/app
RUN="sudo -u appuser"

echo "==> Pulling latest from origin/main..."
$RUN git -C "$APP_DIR" pull --ff-only

echo "==> Installing dependencies (no-op if unchanged)..."
$RUN npm --prefix "$APP_DIR" install --no-audit --no-fund

echo "==> Restarting app..."
$RUN pm2 restart fankhauser-audio --update-env

echo "==> Recent logs:"
$RUN pm2 logs fankhauser-audio --lines 12 --nostream
echo "==> Deploy complete."
