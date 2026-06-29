/**
 * backfill-covers.js - for books with no cover_image_path, extract embedded art
 * from the first track file and save it to uploads/covers.
 *
 * Run: cd /app && node backfill-covers.js
 */

const path = require('path');
require('dotenv').config({ path: path.join(__dirname, '.env') });
const { Pool } = require('pg');
const { saveCoverFromAudio } = require('./lib/extract-cover');

const UPLOAD_ROOT = process.env.UPLOAD_PATH || path.join(__dirname, 'uploads');
const COVERS_DIR = path.join(UPLOAD_ROOT, 'covers');

(async () => {
  const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });

  const { rows } = await pool.query(`
    SELECT b.id, b.title,
           (SELECT t.file_path FROM tracks t
            WHERE t.book_id = b.id AND t.file_path IS NOT NULL
            ORDER BY t.track_number LIMIT 1) AS first_track_path
    FROM books b
    WHERE b.cover_image_path IS NULL
    ORDER BY b.id
  `);

  let updated = 0;
  for (const book of rows) {
    if (!book.first_track_path) {
      console.log('#' + book.id + ' "' + book.title + '" — no tracks, skip');
      continue;
    }

    const abs = path.join(__dirname, book.first_track_path);
    try {
      const coverPath = await saveCoverFromAudio(abs, COVERS_DIR);
      if (!coverPath) {
        console.log('#' + book.id + ' "' + book.title + '" — no embedded art in ' + book.first_track_path);
        continue;
      }
      await pool.query('UPDATE books SET cover_image_path = $1 WHERE id = $2', [coverPath, book.id]);
      console.log('#' + book.id + ' "' + book.title + '" — saved ' + coverPath);
      updated++;
    } catch (e) {
      console.log('#' + book.id + ' "' + book.title + '" — ERROR: ' + e.message);
    }
  }

  console.log('\nDone. Updated ' + updated + ' book(s).');
  await pool.end();
})().catch(e => { console.error(e); process.exit(1); });
