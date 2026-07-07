#!/usr/bin/env bash
# check-deploy-status.sh — diagnose why auto-deploy may not be running.
# Run on the server:  bash /app/scripts/check-deploy-status.sh
# Or as appuser:      sudo -u appuser bash /app/scripts/check-deploy-status.sh
set -uo pipefail

APP_DIR=/app
LOG_FILE=/home/appuser/deploy.log

section() { echo; echo "=== $1 ==="; }

section "Host / user"
echo "hostname: $(hostname)"
echo "whoami:   $(whoami)"
echo "date:     $(date -u +"%Y-%m-%dT%H:%M:%SZ")"

section "Deployed version (public/version.json)"
if [ -f "$APP_DIR/public/version.json" ]; then
  cat "$APP_DIR/public/version.json"
else
  echo "MISSING: $APP_DIR/public/version.json"
fi

section "Git state in $APP_DIR"
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" remote -v 2>/dev/null || true
  echo "branch: $(git -C "$APP_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  echo "HEAD:   $(git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"
  if git -C "$APP_DIR" fetch origin main 2>&1; then
    echo "origin/main: $(git -C "$APP_DIR" rev-parse --short origin/main 2>/dev/null || echo '?')"
    LOCAL=$(git -C "$APP_DIR" rev-parse HEAD 2>/dev/null || echo "")
    REMOTE=$(git -C "$APP_DIR" rev-parse origin/main 2>/dev/null || echo "")
    if [ -n "$LOCAL" ] && [ -n "$REMOTE" ]; then
      if [ "$LOCAL" = "$REMOTE" ]; then
        echo "status: UP TO DATE with origin/main"
      else
        echo "status: BEHIND origin/main — auto-deploy should pull on next cron run"
        git -C "$APP_DIR" log --oneline "$LOCAL..$REMOTE" 2>/dev/null | head -5
      fi
    fi
  else
    echo "git fetch FAILED (SSH key / network?)"
  fi
  if [ -n "$(git -C "$APP_DIR" status --porcelain 2>/dev/null)" ]; then
    echo "WARNING: uncommitted local changes on server (can block pull):"
    git -C "$APP_DIR" status --short
  fi
else
  echo "MISSING: $APP_DIR/.git"
fi

section "package.json version"
if [ -f "$APP_DIR/package.json" ]; then
  node -p "require('$APP_DIR/package.json').version" 2>/dev/null || grep '"version"' "$APP_DIR/package.json"
fi

section "Cron — /etc/cron.d/fankhauser-auto-deploy"
if [ -f /etc/cron.d/fankhauser-auto-deploy ]; then
  cat /etc/cron.d/fankhauser-auto-deploy
else
  echo "NOT INSTALLED"
fi

section "Cron — appuser crontab"
if crontab -u appuser -l 2>/dev/null; then
  :
else
  echo "(empty or no access)"
fi

section "Cron — fankadmin crontab (old broken setup often here)"
if crontab -u fankadmin -l 2>/dev/null; then
  :
else
  echo "(empty or no access)"
fi

section "Deploy scripts"
for f in "$APP_DIR/deploy.sh" "$APP_DIR/scripts/auto-deploy.sh"; do
  if [ -f "$f" ]; then
    if [ -x "$f" ]; then
      echo "OK executable: $f"
    else
      echo "NOT EXECUTABLE: $f  (run: chmod +x $f)"
    fi
  else
    echo "MISSING: $f"
  fi
done

section "Deploy lock file"
LOCK_FILE=/home/appuser/fankhauser-deploy.lock
OLD_LOCK=/tmp/fankhauser-deploy.lock
if [ -f "$OLD_LOCK" ]; then
  echo "WARNING: $OLD_LOCK exists (often owned by root — breaks appuser cron)"
  ls -la "$OLD_LOCK" 2>/dev/null || true
fi
if [ -f "$LOCK_FILE" ]; then
  ls -la "$LOCK_FILE"
else
  echo "OK: $LOCK_FILE not present (flock will create on first run)"
fi

section "Deploy log (last 30 lines)"
if [ -f "$LOG_FILE" ]; then
  sudo tail -30 "$LOG_FILE" 2>/dev/null || tail -30 "$LOG_FILE" 2>/dev/null || echo "Cannot read $LOG_FILE (try: sudo tail $LOG_FILE)"
else
  echo "No log yet at $LOG_FILE (cron may never have run as appuser)"
fi

section "PM2"
if id appuser &>/dev/null; then
  sudo -u appuser pm2 list 2>/dev/null || pm2 list 2>/dev/null || echo "pm2 not available"
else
  pm2 list 2>/dev/null || echo "pm2 not available"
fi

section "Quick fix"
cat <<'EOF'
If log shows 'flock: Permission denied' on /tmp/fankhauser-deploy.lock:
  sudo rm -f /tmp/fankhauser-deploy.lock
  sudo bash /app/scripts/install-auto-deploy-cron.sh

If BEHIND and cron is missing or runs as fankadmin:
  sudo bash /app/scripts/install-auto-deploy-cron.sh

One-time manual deploy (any user):
  bash /app/deploy.sh
EOF
