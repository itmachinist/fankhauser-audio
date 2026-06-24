/**
 * backfill-chapters.js - re-read every track file with ffprobe and update
 * chapters + duration in the DB. Fixes rows registered before ffprobe support.
 * Safe to re-run.
 *
 * Run:  cd /app && sudo /usr/bin/node backfill-chapters.js
 */

const path = require('path');
const { execFileSync } = require('child_process');
require('dotenv').config({ path: path.join(__dirname, '.env') });
const { Pool } = require('pg');

const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });

function ffprobeMeta(absPath) {
    const raw = execFileSync('ffprobe', ['-v', 'error', '-show_chapters', '-show_format', '-of', 'json', absPath], { encoding: 'utf8', maxBuffer: 50 * 1024 * 1024 });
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

(async () => {
    const { rows } = await pool.query('SELECT id, title, file_path FROM tracks WHERE file_path IS NOT NULL ORDER BY id');
    let ok = 0;

    for (const t of rows) {
        const abs = path.join(__dirname, t.file_path);
        try {
            const meta = ffprobeMeta(abs);
            await pool.query(
                'UPDATE tracks SET chapters = $1::jsonb, duration_seconds = COALESCE($2, duration_seconds) WHERE id = $3',
                [meta.chapters ? JSON.stringify(meta.chapters) : null, meta.durationSeconds, t.id]
            );
            console.log('track ' + t.id + ' "' + t.title + '": ' + (meta.chapters ? meta.chapters.length : 0) + ' chapters' + (meta.durationSeconds ? (', ' + meta.durationSeconds + 's') : ''));
            ok++;
        } catch (e) {
            console.warn('track ' + t.id + ' (' + t.file_path + '): ' + e.message);
        }
    }

    console.log('done - processed ' + ok + '/' + rows.length + ' tracks');
    await pool.end();
})().catch(e => { console.error(e); process.exit(1); });
