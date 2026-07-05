#!/usr/bin/env bash
# deploy.sh - pull the latest code from GitHub and restart the app.
# Usage:  bash /app/deploy.sh
set -euo pipefail

APP_DIR=/app
RUN="sudo -u appuser"

echo "==> Pulling latest from origin/main..."
$RUN git -C "$APP_DIR" pull --ff-only

echo "==> Writing app version..."
COMMIT=$($RUN git -C "$APP_DIR" rev-parse --short HEAD)
COMMIT_FULL=$($RUN git -C "$APP_DIR" rev-parse HEAD)
BRANCH=$($RUN git -C "$APP_DIR" rev-parse --abbrev-ref HEAD)
PKG_VERSION=$($RUN node -p "require('$APP_DIR/package.json').version")
DEPLOYED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
$RUN tee "$APP_DIR/public/version.json" > /dev/null <<EOF
{
  "version": "$PKG_VERSION",
  "commit": "$COMMIT",
  "commitFull": "$COMMIT_FULL",
  "branch": "$BRANCH",
  "deployedAt": "$DEPLOYED_AT"
}
EOF

echo "==> App version: $PKG_VERSION @ $COMMIT ($DEPLOYED_AT)"

echo "==> Installing dependencies (no-op if unchanged)..."
$RUN npm --prefix "$APP_DIR" install --no-audit --no-fund

echo "==> Restarting app..."
$RUN pm2 restart fankhauser-audio --update-env

echo "==> Recent logs:"
$RUN pm2 logs fankhauser-audio --lines 12 --nostream
echo "==> Deploy complete."
