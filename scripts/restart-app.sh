#!/usr/bin/env bash
# restart-app.sh — restart Node app and show status (run on server).
set -euo pipefail

APP_DIR=/app

run_app() {
  if [ "$(id -un)" = "appuser" ]; then "$@"; else sudo -u appuser "$@"; fi
}

echo "==> PM2 status before:"
run_app pm2 list || true

echo "==> Restarting fankhauser-audio..."
run_app pm2 restart fankhauser-audio --update-env || run_app pm2 start "$APP_DIR/ecosystem.config.js"

sleep 2

echo "==> PM2 status after:"
run_app pm2 list

echo "==> Last 20 log lines:"
run_app pm2 logs fankhauser-audio --lines 20 --nostream || true

echo "==> Local health check:"
curl -sf -o /dev/null -w "HTTP %{http_code}\n" http://127.0.0.1:3000/ || echo "FAILED — app not responding on port 3000"

echo "==> version.json:"
curl -sf http://127.0.0.1:3000/version.json 2>/dev/null || echo "FAILED"
