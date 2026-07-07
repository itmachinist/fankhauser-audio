#!/usr/bin/env bash
# Run deploy.sh on the server over SSH (no interactive shell on the server needed).
#
# Usage:
#   DEPLOY_HOST=your.server DEPLOY_USER=fankadmin ./scripts/deploy-remote.sh
#   # or export DEPLOY_HOST / DEPLOY_USER once in your shell profile
#
# Requires key-based SSH auth (same key you use for `ssh fankadmin@host`).
set -euo pipefail

: "${DEPLOY_HOST:?Set DEPLOY_HOST (server hostname or IP)}"
: "${DEPLOY_USER:=fankadmin}"
DEPLOY_PORT="${DEPLOY_PORT:-22}"

echo "==> Deploying to ${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_PORT}..."
ssh -p "$DEPLOY_PORT" "${DEPLOY_USER}@${DEPLOY_HOST}" "bash /app/deploy.sh"
