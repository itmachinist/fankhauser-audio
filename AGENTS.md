# Agent instructions (Fankhauser Audio)

## If you are connected to the production server (`/app` via Remote SSH)

You have shell access. **Always run diagnostics before saying deploy is OK:**

```bash
bash /app/scripts/check-deploy-status.sh
```

If that script is missing, the server is behind GitHub — run `bash /app/deploy.sh` first, then re-run diagnostics.

### Deploy is OK only when ALL are true

- `public/version.json` version matches `package.json` on `origin/main`
- `git rev-parse HEAD` equals `git rev-parse origin/main` after `git fetch origin main`
- Auto-deploy cron exists at `/etc/cron.d/fankhauser-auto-deploy` and runs as **appuser**

**Never** report "all good" from `version.json` alone. v1.0.0 while GitHub has v1.0.2 means **behind**.

### Fix auto-deploy

```bash
sudo bash /app/scripts/install-auto-deploy-cron.sh
```

### Manual deploy

```bash
bash /app/deploy.sh
```

### Server down (502 / "Cannot connect")

The site shell may load from cache while the Node app is dead. Restart:

```bash
bash /app/scripts/restart-app.sh
```

If restart fails, check logs: `sudo -u appuser pm2 logs fankhauser-audio --lines 50`

## If you are in a cloud/local clone (not SSH to the server)

You **cannot** reach the production server. Do not claim you checked it. Tell the user to use **Remote SSH → open `/app` → new Agent chat there**.

## Pull requests

When you finish a change that has an open PR (or you open one):

1. Resolve conflicts with `main`, push, and mark draft PRs ready.
2. **Merge the PR** (`gh pr merge --merge --delete-branch`) — do not leave completed work sitting in open requests.
3. Confirm with `gh pr list --state open`.

The user expects merged code on `main`, not a backlog of open PRs.
