# Fankhauser Audio

Self-hosted audiobook streaming app. Node.js / Express + PostgreSQL, behind a
Cloudflare Tunnel, running on an AlmaLinux 9 VM. Supports m4b chapter extraction,
per-chapter navigation, resumable playback, and admin-managed libraries.

---

## Architecture

```
Browser
  -> Cloudflare edge      (TLS, "Always Use HTTPS", 100 MB upload cap)
  -> cloudflared tunnel   (forces "proxied"; reaches the origin privately)
  -> Express @ localhost:3000   (pm2-managed, auto-starts via systemd)
       ├─ PostgreSQL 16          (users, books, tracks, chapters, progress)
       └─ /app/uploads           (cover images + .m4b files on disk)
```

- Audio is streamed via `GET /api/stream/:trackId` with HTTP range support (seeking).
- Cover images are served statically from `/uploads/covers` only (audio is NOT
  statically exposed — it must go through the authenticated stream route).
- All logged-in users can see and play every book. Creating books, uploading
  covers/tracks, and deleting are admin-only.

---

## Tech stack

- Node.js 20, Express 4, express-session
- PostgreSQL 16 (`pg`)
- bcrypt (password hashing), multer (uploads), music-metadata + **ffprobe** (metadata/chapters)
- pm2 (process manager), cloudflared (ingress)
- Frontend: a single static `public/index.html` SPA (no build step)

---

## Repository layout

```
.
├── server.js                 # Express entry: session, static, route mounts, trust proxy, :3000
├── ecosystem.config.js       # pm2 config (NODE_ENV=production, PORT=3000)
├── deploy.sh                 # pull latest + npm install + pm2 restart (run on server)
├── scripts/
│   └── deploy-remote.sh      # trigger deploy.sh over SSH from Cursor / your PC
├── .github/workflows/
│   └── deploy.yml            # auto-deploy on push to main (needs GitHub secrets)
├── package.json / package-lock.json
├── .env.example              # template for the real .env (which is gitignored)
├── .gitignore                # excludes node_modules, uploads, .env, *.log, *.bak
├── db/
│   ├── init.js               # runs schema.sql against the DB (node db/init.js)
│   └── schema.sql            # canonical schema (keep in sync with prod; see Schema notes)
├── routes/
│   ├── auth.js               # POST /auth/register, /auth/login, /auth/logout; GET /auth/me
│   ├── books.js              # GET /books, /books/:id (all users); POST/PATCH/DELETE (admin); ffprobe chapter+duration extraction on upload
│   ├── api.js                # GET /api/stream/:trackId (range), GET/POST /api/progress/:trackId
│   └── admin.js              # admin user management (+ legacy per-user library grants, now unused)
├── public/
│   └── index.html            # entire SPA; feature regions marked with <!-- fankhauser-* --> comments
├── library-tool.js           # server helper for the library GUI (ping / scan / register / create-book / discard)
├── backfill-chapters.js      # re-extract chapters + duration for existing tracks (ffprobe)
├── probe-chapters.js         # diagnostic: compare music-metadata vs ffprobe chapter detection
└── tools/
    ├── FankhauserLibrary.cmd # Windows launcher (double-click this)
    └── FankhauserLibrary.ps1 # Windows GUI: scp upload + register (PowerShell 5.1 + OpenSSH)
```

### Frontend feature blocks (inside `public/index.html`)
Each is a self-contained block tagged with an HTML comment marker:

- `fankhauser-ux-fixes` — mobile overflow guard, single top bar, logout tears down the player, password-manager autocomplete hints
- `fankhauser-cover-fix` — `object-fit: contain` (full cover, letterboxed) + populates the now-playing thumbnail
- `fankhauser-chapters-ui` — collapsible chapter list per track in the book view + "current chapter" line in the player
- `fankhauser-chapters-nav` — player prev/next buttons step chapters when the track has them
- speed-persist — remembers playback speed per device (localStorage) and re-asserts it across tracks/play

These are now plain inline markup. Edit them directly in the file; do not re-run any
sed/append scripts.

---

## Environment variables (`.env`)

Copy `.env.example` to `.env` and set:

| Variable        | Purpose                                                        |
|-----------------|---------------------------------------------------------------|
| `DATABASE_URL`  | `postgresql://USER:PASSWORD@localhost:5432/fankhauser_audio`   |
| `SESSION_SECRET`| Long random string (e.g. `openssl rand -hex 32`)              |
| `NODE_ENV`      | `production` on the server                                     |
| `PORT`          | `3000`                                                         |
| `UPLOAD_PATH`   | `/app/uploads`                                                 |

`.env` is gitignored and lives only on the server. Never commit it.

> Note: `NODE_ENV=production` is also set in `ecosystem.config.js`, and pm2's value
> wins over `.env` (dotenv does not override an already-set variable). The session
> cookie is `Secure`, so the site MUST be served over HTTPS (see cloudflared).

---

## From-scratch server setup (AlmaLinux 9)

Assumes a fresh VM. App lives in `/app`, owned by a service user `appuser`.

### 1. System packages
```bash
# Node 20, git, PostgreSQL 16 client/server per your distro method
# ffmpeg (provides ffprobe) via RPM Fusion + CRB:
sudo dnf install -y epel-release
sudo /usr/bin/crb enable
sudo dnf install -y --nogpgcheck https://mirrors.rpmfusion.org/free/el/rpmfusion-free-release-9.noarch.rpm
sudo dnf install -y ffmpeg
ffprobe -version | head -1
```

### 2. PostgreSQL
```bash
# create role + database, e.g.:
sudo -u postgres psql -c "CREATE USER fankhauser WITH PASSWORD 'CHANGEME';"
sudo -u postgres psql -c "CREATE DATABASE fankhauser_audio OWNER fankhauser;"
```

### 3. App
```bash
sudo git clone git@github.com:itmachinist/fankhauser-audio.git /app
sudo chown -R appuser:appuser /app
cd /app
sudo -u appuser cp .env.example .env      # then edit .env with real values
sudo -u appuser npm install
# load schema (psql is most reliable for a pg_dump-style schema.sql):
sudo -u appuser bash -c 'DBURL=$(grep -E "^DATABASE_URL=" .env | cut -d= -f2-) && /usr/pgsql-16/bin/psql "$DBURL" -f db/schema.sql'
```

### 4. pm2 + auto-start on boot
```bash
sudo -u appuser pm2 start ecosystem.config.js
sudo -u appuser pm2 save
sudo -u appuser pm2 startup
# run the exact 'sudo env PATH=... pm2 startup systemd -u appuser --hp /home/appuser' line it prints
sudo -u appuser pm2 save
systemctl is-enabled pm2-appuser     # should say: enabled
```

### 5. cloudflared tunnel
- Tunnel config `/etc/cloudflared/config.yml` routes the hostname to `http://localhost:3000`.
- In the Cloudflare dashboard: **SSL/TLS → Edge Certificates → Always Use HTTPS = On**
  (required — the session cookie is Secure; without HTTPS, login silently fails on
  some clients). Optionally enable HSTS.

### 6. sudoers rule for the library GUI helper
Lets the deploy/admin user run `library-tool.js` as root non-interactively:
```bash
echo "fankadmin ALL=(root) NOPASSWD: /usr/bin/node /app/library-tool.js *" | sudo tee /etc/sudoers.d/fankhauser-library
sudo chmod 440 /etc/sudoers.d/fankhauser-library
sudo visudo -c
```
(Use the exact path from `command -v node`.)

### 7. Deploy key (so the server can `git pull` without prompts)
```bash
sudo -u appuser mkdir -p /home/appuser/.ssh && sudo -u appuser chmod 700 /home/appuser/.ssh
sudo -u appuser ssh-keygen -t ed25519 -f /home/appuser/.ssh/id_ed25519 -N "" -C "fankhaudible-deploy"
sudo -u appuser ssh-keyscan github.com >> /home/appuser/.ssh/known_hosts
sudo -u appuser cat /home/appuser/.ssh/id_ed25519.pub   # add to GitHub repo Deploy keys (read-only)
sudo -u appuser git -C /app remote set-url origin git@github.com:itmachinist/fankhauser-audio.git
```

---

## Development & deploy loop

1. Edit in Cursor (or any editor): change, commit, `git push`.
2. Deploy — pick one of the options below (GitHub Actions is recommended).

### Option A — automatic deploy on push (recommended)

A GitHub Actions workflow (`.github/workflows/deploy.yml`) SSHs to the server and
runs `/app/deploy.sh` whenever `main` is pushed, or when you trigger **Actions →
Deploy to server → Run workflow** manually.

**One-time setup (GitHub repo secrets):**

| Secret | Value |
|--------|-------|
| `DEPLOY_HOST` | Server hostname or IP (same host you `ssh` to) |
| `DEPLOY_USER` | `fankadmin` (or your deploy SSH user) |
| `DEPLOY_SSH_KEY` | Private key that can SSH as that user (PEM, including `-----BEGIN…` lines) |

**Create the deploy key (on your PC or the server):**

```bash
ssh-keygen -t ed25519 -f ~/.ssh/fankhauser-deploy -N "" -C "github-actions-deploy"
```

Add the **public** key to the server:

```bash
# on the server, as fankadmin:
mkdir -p ~/.ssh && chmod 700 ~/.ssh
echo "PASTE_PUBLIC_KEY_HERE" >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

Copy the **private** key contents into the `DEPLOY_SSH_KEY` GitHub secret
(**Settings → Secrets and variables → Actions → New repository secret**).

After secrets are set, every `git push` to `main` from Cursor deploys automatically.
You never need an interactive SSH session on the server for routine deploys.

### Option B — one command from Cursor / your PC

If you have SSH key auth configured locally (or in the Cursor cloud environment):

```bash
export DEPLOY_HOST=your.server.hostname
export DEPLOY_USER=fankadmin
./scripts/deploy-remote.sh
```

This runs `bash /app/deploy.sh` on the server over SSH — same result as logging in
and running deploy by hand, but from your editor environment.

### Option C — manual SSH (legacy)

```bash
ssh fankadmin@<server> "bash /app/deploy.sh"
```

`deploy.sh` fetches and hard-resets to `origin/main`, runs `npm install`, and `pm2 restart`.

### Option D — server cron (every 5 minutes)

Cron must run as **appuser** (not `fankadmin`). The old `fankadmin` cron failed silently
because `deploy.sh` called `sudo -u appuser`, which prompts for a password in non-interactive cron.

**One-time setup on the server** (after at least one manual `bash /app/deploy.sh` so these scripts exist):

```bash
sudo bash /app/scripts/install-auto-deploy-cron.sh
```

**Diagnose problems:**

```bash
bash /app/scripts/check-deploy-status.sh
tail -50 /home/appuser/deploy.log
```

You should see `v1.0.x · <commit>` in the app sidebar after a successful deploy. If
`version.json` still shows `"dev"` or an old commit, auto-deploy is not running.

### Deploy rules

- The server's `/app` is a git checkout. **Do not hand-edit files on the server** —
  the next pull will conflict. Make all changes via the repo.
- `deploy.sh` uses `git reset --hard origin/main` so the server always matches GitHub;
  any local edits on the server are discarded on deploy.

---

## Uploading audiobooks

Cloudflare caps uploads at ~100 MB, so large m4b files cannot be added through the
website. Two paths:

- **Small files / covers:** upload via the web admin UI (covers are tiny; fine through Cloudflare).
- **Large audiobooks:** use the PowerShell GUI (`tools/FankhauserLibrary.ps1`) on the
  Windows PC. It `scp`s files straight to the server (bypassing Cloudflare) and
  registers them via `library-tool.js` (ffprobe chapters + duration, then optional
  ffmpeg transcode). Requires the sudoers rule above, SSH key auth, and OpenSSH.

  Run **`tools/FankhauserLibrary.cmd`** (double-click). That launches PowerShell
  in STA mode, bypasses execution policy, and appends errors to
  `%APPDATA%\FankhauserAudio\library.log`. If the window still fails to open,
  that log file will contain the reason. Alternative:

  `powershell -STA -ExecutionPolicy Bypass -File .\FankhauserLibrary.ps1`

  The GUI stays responsive during long transcodes (15–45 min for a stereo m4b),
  streams ffmpeg progress into the log, guesses book titles from filenames, and
  saves connection settings to `%APPDATA%\FankhauserAudio\library.json`. Drag-and-drop
  audio files onto the window to upload.

  This stays PowerShell on purpose: Windows already has it, and the heavy work
  (DB, ffprobe, ffmpeg) is already Node on the server. Rewriting the client in
  C# / Electron / Python would add another runtime for a one-person admin tool.

  Copy `tools/FankhauserLibrary.cmd` and `tools/FankhauserLibrary.ps1` onto the
  Windows PC after each upgrade; they are not served by the website.

---

## Maintenance scripts

Run from `/app` (most need DB + ffprobe; run as a user with access):

- `node backfill-chapters.js` — re-extract chapters/duration for every existing track.
- `node probe-chapters.js` — show, per track, how many chapters music-metadata vs ffprobe sees.
- `sudo node library-tool.js ping` — sanity-check node + helper.
- `sudo node library-tool.js scan <incomingDir>` — JSON inventory (books, incoming files, registered tracks, orphans).
- `sudo node library-tool.js register <incomingDir> -` — register incoming files (JSON array on stdin).
- `sudo node library-tool.js discard <incomingDir> -` — delete incoming files (JSON `{files:[...]}` on stdin).

---

## Schema notes

`db/schema.sql` should match production exactly. To refresh it from the live DB
(captures the `chapters JSONB` column on `tracks` and everything else):
```bash
sudo -u appuser bash -c 'cd /app && DBURL=$(grep -E "^DATABASE_URL=" .env | cut -d= -f2-) && /usr/pgsql-16/bin/pg_dump --schema-only --no-owner --no-privileges "$DBURL" > db/schema.sql'
```
Commit the result. For a fresh DB, load it with `psql "$DBURL" -f db/schema.sql`.

Tables: `users`, `books`, `tracks` (incl. `chapters JSONB`, `duration_seconds`),
`user_library` (legacy; access is now open to all logged-in users),
`playback_progress`, plus the session store.

---

## Operational notes / gotchas

- **HTTPS is mandatory** — the session cookie is `Secure`; serving over plain HTTP
  makes login appear to fail.
- **pm2 must be `save`d + `startup`-enabled** or the app won't return after a reboot.
- **ffmpeg/ffprobe** is required for chapter extraction; without it, chapters fall
  back to none (duration still works via music-metadata).
- **Backups worth taking:** the PostgreSQL database and `/app/uploads` (neither is in git).
- `.bakN` copies of `index.html` may exist on the server from earlier manual edits;
  they're gitignored and safe to delete.
