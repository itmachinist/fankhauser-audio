/**
 * probe-covers.js - diagnostic: check whether audio files have embedded cover art.
 *
 * Run on the server (all registered tracks):
 *   cd /app && node probe-covers.js
 *
 * Or probe a single local file (no DB needed):
 *   node probe-covers.js "C:\path\to\book.m4b"
 */

const path = require('path');
const fs = require('fs');
require('dotenv').config({ path: path.join(__dirname, '.env') });
const { Pool } = require('pg');
const { readEmbeddedCover } = require('./lib/extract-cover');

async function probeFile(absPath, label) {
  let embedded;
  try {
    embedded = await readEmbeddedCover(absPath);
  } catch (e) {
    console.log('   embedded art: ERROR ' + e.message);
    return;
  }

  if (!embedded) {
    console.log('   embedded art: none');
    return;
  }

  console.log('   embedded art: yes — ' + embedded.format + ', ' + embedded.bytes + ' bytes' +
    (embedded.type ? ', type=' + embedded.type : ''));
}

async function probeDb() {
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });
  const { rows } = await pool.query(`
    SELECT b.id AS book_id, b.title AS book_title, b.cover_image_path,
           t.id AS track_id, t.title AS track_title, t.file_path
    FROM books b
    JOIN tracks t ON t.book_id = b.id
    WHERE t.file_path IS NOT NULL
    ORDER BY b.id, t.track_number
  `);

  let lastBookId = null;
  for (const row of rows) {
    if (row.book_id !== lastBookId) {
      if (lastBookId !== null) console.log('');
      lastBookId = row.book_id;
      console.log('Book #' + row.book_id + '  "' + row.book_title + '"');
      console.log('   db cover:     ' + (row.cover_image_path || '(none)'));
    }

    const abs = path.join(__dirname, row.file_path);
    console.log('   track #' + row.track_id + '  "' + row.track_title + '"');
    console.log('   file:         ' + row.file_path);
    if (!fs.existsSync(abs)) {
      console.log('   embedded art: (file missing on disk)');
    } else {
      await probeFile(abs);
    }
  }

  await pool.end();
}

(async () => {
  const arg = process.argv[2];
  if (arg) {
    const abs = path.isAbsolute(arg) ? arg : path.join(process.cwd(), arg);
    if (!fs.existsSync(abs)) {
      console.error('File not found: ' + abs);
      process.exit(1);
    }
    console.log('File: ' + abs);
    await probeFile(abs);
    return;
  }

  if (!process.env.DATABASE_URL) {
    console.error('Set DATABASE_URL in .env, or pass a file path: node probe-covers.js <file.m4b>');
    process.exit(1);
  }
  await probeDb();
})().catch(e => { console.error(e); process.exit(1); });
