#!/usr/bin/env bash
# install-auto-deploy-cron.sh — one-time setup for appuser auto-deploy every 5 minutes.
# Run on the server as fankadmin (with sudo):  sudo bash /app/scripts/install-auto-deploy-cron.sh
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo:  sudo bash /app/scripts/install-auto-deploy-cron.sh"
  exit 1
fi

APP_DIR=/app
CRON_FILE=/etc/cron.d/fankhauser-auto-deploy
LOG_FILE=/home/appuser/deploy.log
LOCK_FILE=/home/appuser/fankhauser-deploy.lock

echo "==> Ensuring deploy scripts are executable..."
chmod +x "$APP_DIR/deploy.sh" "$APP_DIR/scripts/auto-deploy.sh" "$APP_DIR/scripts/check-deploy-status.sh"

echo "==> Removing deploy lines from fankadmin crontab (old sudo-password setup)..."
if crontab -u fankadmin -l 2>/dev/null | grep -qE 'deploy|auto-deploy|fankhauser'; then
  crontab -u fankadmin -l 2>/dev/null | grep -vE 'deploy\.sh|auto-deploy|fankhauser-auto-deploy' | crontab -u fankadmin - || true
  echo "    Cleaned fankadmin crontab"
else
  echo "    fankadmin crontab OK (no deploy entries)"
fi

echo "==> Removing stale /tmp lock (wrong owner blocks appuser cron)..."
rm -f /tmp/fankhauser-deploy.lock

echo "==> Installing $CRON_FILE (runs as appuser, no sudo password)..."
cat > "$CRON_FILE" <<EOF
# Fankhauser Audio — auto-deploy from GitHub every 5 minutes
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

*/5 * * * * appuser flock -n $LOCK_FILE /app/scripts/auto-deploy.sh >> $LOG_FILE 2>&1
EOF
chmod 644 "$CRON_FILE"

echo "==> Ensuring deploy log and lock dir exist..."
touch "$LOG_FILE"
chown appuser:appuser "$LOG_FILE"
touch "$LOCK_FILE"
chown appuser:appuser "$LOCK_FILE"

echo "==> Testing git fetch as appuser..."
if sudo -u appuser git -C "$APP_DIR" fetch origin main; then
  echo "    git fetch OK"
else
  echo "    WARNING: git fetch failed — check appuser SSH deploy key on GitHub"
fi

echo "==> Cron installed. Status:"
bash "$APP_DIR/scripts/check-deploy-status.sh"

echo
echo "==> Done. Deploy log: $LOG_FILE"
echo "    Manual deploy anytime: bash /app/deploy.sh"
