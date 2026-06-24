/**
 * probe-chapters.js - diagnostic: for every track on disk, report how many chapters
 * music-metadata sees vs how many ffprobe sees. Tells us whether a file truly lacks
 * chapters or whether music-metadata just can't read them.
 *
 * Run:  cd /app && sudo /usr/bin/node probe-chapters.js
 */

const path = require('path');
require('dotenv').config({ path: path.join(__dirname, '.env') });
const { Pool } = require('pg');
const { execFileSync } = require('child_process');

const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });

(async () => {
    const mm = await import('music-metadata');
    const { rows } = await pool.query('SELECT id, title, file_path FROM tracks WHERE file_path IS NOT NULL ORDER BY id');

    for (const t of rows) {
        const abs = path.join(__dirname, t.file_path);

        // music-metadata
        let mmResult;
        try {
            const md = await mm.parseFile(abs, { includeChapters: true });
            const ch = (md.format && md.format.chapters) ? md.format.chapters : [];
            mmResult = ch.length + ' chapters';
            if (ch.length) mmResult += '  (first: "' + (ch[0].title || '?') + '")';
        } catch (e) {
            mmResult = 'ERROR ' + e.message;
        }

        // ffprobe (if installed)
        let ffResult;
        try {
            const out = execFileSync('ffprobe', ['-v', 'error', '-show_chapters', '-of', 'json', abs], { encoding: 'utf8', maxBuffer: 50 * 1024 * 1024 });
            const j = JSON.parse(out);
            const ch = j.chapters || [];
            ffResult = ch.length + ' chapters';
            if (ch.length) ffResult += '  (first: "' + ((ch[0].tags && ch[0].tags.title) || '?') + '")';
        } catch (e) {
            const first = String(e.message).split('\n')[0];
            ffResult = /ENOENT/.test(first) ? '(ffprobe not installed)' : ('ffprobe error: ' + first);
        }

        console.log('#' + t.id + '  "' + t.title + '"');
        console.log('   file:           ' + t.file_path);
        console.log('   music-metadata: ' + mmResult);
        console.log('   ffprobe:        ' + ffResult);
        console.log('');
    }

    await pool.end();
})().catch(e => { console.error(e); process.exit(1); });
