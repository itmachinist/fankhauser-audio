#!/usr/bin/env bash
# deploy.sh - pull the latest code from GitHub and restart the app.
# Usage (as fankadmin):  bash /app/deploy.sh
# Usage (as appuser / cron): same script, no sudo password needed.
set -euo pipefail

APP_DIR=/app

run_app() {
  if [ "$(id -un)" = "appuser" ]; then
    "$@"
  else
    sudo -u appuser "$@"
  fi
}

echo "==> Syncing with origin/main (discards any local server edits)..."
run_app git -C "$APP_DIR" fetch origin main
run_app git -C "$APP_DIR" reset --hard origin/main

echo "==> Writing app version..."
COMMIT=$(run_app git -C "$APP_DIR" rev-parse --short HEAD)
COMMIT_FULL=$(run_app git -C "$APP_DIR" rev-parse HEAD)
BRANCH=$(run_app git -C "$APP_DIR" rev-parse --abbrev-ref HEAD)
PKG_VERSION=$(run_app node -p "require('$APP_DIR/package.json').version")
DEPLOYED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
VERSION_JSON=$(cat <<EOF
{
  "version": "$PKG_VERSION",
  "commit": "$COMMIT",
  "commitFull": "$COMMIT_FULL",
  "branch": "$BRANCH",
  "deployedAt": "$DEPLOYED_AT"
}
EOF
)
echo "$VERSION_JSON" | run_app tee "$APP_DIR/public/version.json" > /dev/null

echo "==> App version: $PKG_VERSION @ $COMMIT ($DEPLOYED_AT)"

echo "==> Installing dependencies (no-op if unchanged)..."
run_app npm --prefix "$APP_DIR" install --no-audit --no-fund

echo "==> Restarting app..."
run_app pm2 restart fankhauser-audio --update-env

echo "==> Recent logs:"
run_app pm2 logs fankhauser-audio --lines 12 --nostream
echo "==> Deploy complete."
