/**
 * library-tool.js - server-side helper for the Fankhauser Library manager GUI.
 *
 * Emits JSON on stdout (diagnostics -> stderr) for a PowerShell client to parse.
 * Loads .env from its own directory, so cwd / invoking user don't matter.
 *
 * Chapter + duration extraction uses ffprobe (reliable for m4b chapter tracks),
 * falling back to music-metadata for duration only if ffprobe is unavailable.
 *
 * Subcommands:
 *   ping
 *   scan        <incomingDir>
 *   register    <incomingDir> [base64-json|-]   payload: [{file, bookId, trackNumber, title}]
 *   create-book [base64-json|-]                 payload: {title, author}
 *   discard     <incomingDir> [base64-json|-]   payload: {files:["a.m4b"]} or ["a.m4b"]
 *
 * Payloads may be a base64 argv token (legacy) or JSON on stdin (pass "-" or omit).
 */

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { execFileSync } = require('child_process');
require('dotenv').config({ path: path.join(__dirname, '.env') });
const { Pool } = require('pg');
const { saveCoverFromAudio } = require('./lib/extract-cover');
const { optimizeAudioFile } = require('./lib/audio-encode');

const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });

const UPLOAD_ROOT = process.env.UPLOAD_PATH || path.join(__dirname, 'uploads');
const UPLOADS_BOOKS = path.join(UPLOAD_ROOT, 'books');
const COVERS_DIR = path.join(UPLOAD_ROOT, 'covers');
const AUDIO_EXT = ['.m4b', '.m4a', '.mp3', '.aac', '.ogg', '.oga', '.flac', '.wav'];

function out(obj) { process.stdout.write(JSON.stringify(obj)); }
function fail(msg) { process.stderr.write(String(msg) + '\n'); out({ ok: false, error: String(msg) }); process.exit(1); }

// Read duration (seconds) + chapters via ffprobe. Throws if ffprobe is missing/fails.
function ffprobeMeta(absPath) {
    const args = ['-v', 'error', '-show_chapters', '-show_format', '-of', 'json', absPath];
    const raw = execFileSync('ffprobe', args, { encoding: 'utf8', maxBuffer: 50 * 1024 * 1024 });
    const j = JSON.parse(raw);

    let durationSeconds = null;
    if (j.format && j.format.duration) {
        const d = parseFloat(j.format.duration);
        if (!isNaN(d)) durationSeconds = Math.round(d);
    }

    let chapters = null;
    if (Array.isArray(j.chapters) && j.chapters.length) {
        chapters = j.chapters
            .map((c, i) => ({
                title: (c.tags && c.tags.title && String(c.tags.title).trim()) || ('Chapter ' + (i + 1)),
                start: Math.max(0, Math.round(parseFloat(c.start_time || '0')))
            }))
            .filter(x => !isNaN(x.start))
            .sort((a, b) => a.start - b.start);
        if (!chapters.length) chapters = null;
    }
    return { durationSeconds, chapters };
}

// Extract metadata: ffprobe first; if unavailable, fall back to music-metadata for duration only.
async function extractMeta(absPath, label) {
    try {
        return ffprobeMeta(absPath);
    } catch (e) {
        process.stderr.write('ffprobe failed for ' + label + ': ' + e.message + '\n');
        let durationSeconds = null;
        try {
            const mm = await import('music-metadata');
            const md = await mm.parseFile(absPath);
            if (md && md.format && md.format.duration) durationSeconds = Math.round(md.format.duration);
        } catch (e2) { /* ignore */ }
        return { durationSeconds, chapters: null };
    }
}

function matchOwner(filePath) {
    try {
        const st = fs.statSync(UPLOADS_BOOKS);
        fs.chownSync(filePath, st.uid, st.gid);
    } catch (e) { /* non-fatal (e.g. not root) */ }
}

function listIncoming(incomingDir) {
    let names = [];
    try { names = fs.readdirSync(incomingDir); } catch (e) { return []; }
    const result = [];
    for (const name of names) {
        const full = path.join(incomingDir, name);
        let st;
        try { st = fs.statSync(full); } catch (e) { continue; }
        if (!st.isFile()) continue;
        if (!AUDIO_EXT.includes(path.extname(name).toLowerCase())) continue;
        result.push({ name: name, sizeBytes: st.size, sizeMB: Math.round(st.size / (1024 * 1024)) });
    }
    return result.sort((a, b) => a.name.localeCompare(b.name));
}

async function readStdin() {
    const bufs = [];
    for await (const chunk of process.stdin) bufs.push(chunk);
    return Buffer.concat(bufs).toString('utf8').trim();
}

async function readPayload(arg) {
    if (!arg || arg === '-') {
        const raw = await readStdin();
        if (!raw) throw new Error('missing payload');
        return JSON.parse(raw);
    }
    return JSON.parse(Buffer.from(arg, 'base64').toString('utf8'));
}

async function cmdScan(incomingDir) {
    const books = (await pool.query('SELECT id, title, author FROM books ORDER BY title')).rows;
    const registered = (await pool.query(`
        SELECT t.id AS track_id, t.title, t.track_number, t.file_path, t.duration_seconds,
               b.id AS book_id, b.title AS book_title,
               CASE WHEN t.chapters IS NULL THEN 0 ELSE jsonb_array_length(t.chapters) END AS chapter_count
        FROM tracks t JOIN books b ON b.id = t.book_id
        ORDER BY b.title, t.track_number
    `)).rows;

    const referenced = new Set(registered.map(r => path.basename(r.file_path || '')));
    let orphans = [];
    try {
        orphans = fs.readdirSync(UPLOADS_BOOKS)
            .filter(f => AUDIO_EXT.includes(path.extname(f).toLowerCase()) && !referenced.has(f));
    } catch (e) { /* dir may not exist yet */ }

    out({ ok: true, books, incoming: listIncoming(incomingDir), registered, orphans });
}

async function cmdRegister(incomingDir, b64) {
    const items = [].concat(await readPayload(b64));
    const results = [];
    fs.mkdirSync(UPLOADS_BOOKS, { recursive: true });

    for (const item of items) {
        const safeName = path.basename(String(item.file || ''));
        const src = path.join(incomingDir, safeName);
        try {
            if (!safeName) throw new Error('no file');
            if (!fs.existsSync(src)) throw new Error('source not found: ' + safeName);
            const bookId = parseInt(item.bookId, 10);
            const trackNumber = parseInt(item.trackNumber, 10) || 1;
            const title = (item.title && String(item.title).trim()) || path.parse(safeName).name;
            if (isNaN(bookId)) throw new Error('invalid bookId');

            const bookCheck = await pool.query('SELECT id FROM books WHERE id = $1', [bookId]);
            if (bookCheck.rows.length === 0) throw new Error('book ' + bookId + ' not found');

            const ext = path.extname(safeName) || '.m4b';
            const destName = crypto.randomUUID() + ext;
            const dest = path.join(UPLOADS_BOOKS, destName);

            process.stderr.write(`register: copying ${safeName}\n`);
            fs.copyFileSync(src, dest);
            matchOwner(dest);

            // Probe chapters/duration before transcode — ffmpeg re-encode can drop chapter atoms.
            process.stderr.write(`register: probing ${safeName}...\n`);
            const meta = await extractMeta(dest, safeName);

            process.stderr.write(`register: optimizing ${safeName}...\n`);
            const opt = await optimizeAudioFile(dest);
            const finalAbs = opt.path;
            const finalName = path.basename(finalAbs);
            const enc = opt.probe;

            // If transcode ran, duration may change; keep pre-transcode chapters.
            if (opt.changed && enc.durationSeconds != null) {
                meta.durationSeconds = enc.durationSeconds;
            }

            const ins = await pool.query(
                `INSERT INTO tracks (book_id, title, track_number, file_path, duration_seconds, chapters,
                    file_size_bytes, audio_codec, audio_bitrate, audio_channels)
                 VALUES ($1,$2,$3,$4,$5,$6::jsonb,$7,$8,$9,$10) RETURNING id`,
                [
                    bookId, title, trackNumber, 'uploads/books/' + finalName,
                    meta.durationSeconds,
                    meta.chapters ? JSON.stringify(meta.chapters) : null,
                    enc.sizeBytes, enc.codec, enc.bitrateKbps, enc.channels
                ]
            );

            try { fs.unlinkSync(src); } catch (e) { /* ignore */ }

            results.push({
                file: safeName, ok: true, trackId: ins.rows[0].id,
                chapterCount: meta.chapters ? meta.chapters.length : 0,
                durationSeconds: meta.durationSeconds,
                encoding: enc,
                optimizeAction: opt.action,
                savedBytes: opt.savedBytes
            });

            // Use embedded m4b art as book cover when none is set yet
            try {
                const bookRow = await pool.query('SELECT cover_image_path FROM books WHERE id = $1', [bookId]);
                if (bookRow.rows[0] && !bookRow.rows[0].cover_image_path) {
                    const coverPath = await saveCoverFromAudio(finalAbs, COVERS_DIR);
                    if (coverPath) {
                        await pool.query('UPDATE books SET cover_image_path = $1 WHERE id = $2', [coverPath, bookId]);
                        results[results.length - 1].coverExtracted = coverPath;
                    }
                }
            } catch (e) {
                process.stderr.write('cover extract failed for ' + safeName + ': ' + e.message + '\n');
            }
        } catch (e) {
            results.push({ file: safeName, ok: false, error: e.message });
        }
    }

    out({ ok: true, results });
}

async function cmdCreateBook(b64) {
    const p = await readPayload(b64);
    const title = (p.title && String(p.title).trim());
    const author = (p.author && String(p.author).trim()) || 'Unknown';
    if (!title) throw new Error('title required');
    const r = await pool.query('INSERT INTO books (title, author) VALUES ($1,$2) RETURNING id', [title, author]);
    out({ ok: true, bookId: r.rows[0].id });
}

async function cmdDiscard(incomingDir, b64) {
    const p = await readPayload(b64);
    const files = Array.isArray(p) ? p : [].concat(p.files || []);
    const results = [];
    for (const f of files) {
        const safeName = path.basename(String(typeof f === 'string' ? f : (f && f.file) || ''));
        try {
            if (!safeName) throw new Error('no file');
            const src = path.join(incomingDir, safeName);
            if (!fs.existsSync(src)) throw new Error('source not found: ' + safeName);
            fs.unlinkSync(src);
            results.push({ file: safeName, ok: true });
        } catch (e) {
            results.push({ file: safeName, ok: false, error: e.message });
        }
    }
    out({ ok: true, results });
}

function cmdPing() {
    out({
        ok: true,
        node: process.version,
        pid: process.pid,
        uploadRoot: UPLOAD_ROOT
    });
}

(async () => {
    const [cmd, a1, a2] = process.argv.slice(2);
    try {
        if (cmd === 'ping') cmdPing();
        else if (cmd === 'scan') await cmdScan(a1 || '');
        else if (cmd === 'register') await cmdRegister(a1 || '', a2);
        else if (cmd === 'create-book') await cmdCreateBook(a1);
        else if (cmd === 'discard') await cmdDiscard(a1 || '', a2);
        else throw new Error('unknown command: ' + cmd);
        await pool.end();
    } catch (e) {
        try { await pool.end(); } catch (_) {}
        fail(e.message);
    }
})();
