/**
 * Books Routes - /books
 * Handles book listing, retrieval, creation, track upload, cover update, and deletion.
 */

const path = require('path');
const express = require('express');
const { saveCoverFromAudio } = require('../lib/extract-cover');
const { optimizeAudioFile } = require('../lib/audio-encode');

module.exports = (pool, upload) => {
    const router = express.Router();
    const uploadRoot = process.env.UPLOAD_PATH || path.join(__dirname, '..', 'uploads');
    const coversDir = path.join(uploadRoot, 'covers');

    async function maybeSetCoverFromTrack(bookId, audioAbsPath) {
        const bookRow = await pool.query('SELECT cover_image_path FROM books WHERE id = $1', [bookId]);
        if (!bookRow.rows[0] || bookRow.rows[0].cover_image_path) return null;
        const coverPath = await saveCoverFromAudio(audioAbsPath, coversDir);
        if (!coverPath) return null;
        await pool.query('UPDATE books SET cover_image_path = $1 WHERE id = $2', [coverPath, bookId]);
        return coverPath;
    }

    // GET /books - list all books with tracks
    router.get('/', async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });

        try {
            let result;
            if (true) { // everyone sees all books
                result = await pool.query(`
                    SELECT b.id, b.title, b.author, b.description, b.cover_image_path,
                        COALESCE(json_agg(json_build_object('id', t.id, 'title', t.title, 'track_number', t.track_number, 'duration_seconds', t.duration_seconds, 'file_path', t.file_path) ORDER BY t.track_number) FILTER (WHERE t.id IS NOT NULL), '[]') AS tracks
                    FROM books b LEFT JOIN tracks t ON t.book_id = b.id
                    GROUP BY b.id ORDER BY b.created_at DESC
                `);
            } else {
                result = await pool.query(`
                    SELECT b.id, b.title, b.author, b.description, b.cover_image_path,
                        COALESCE(json_agg(json_build_object('id', t.id, 'title', t.title, 'track_number', t.track_number, 'duration_seconds', t.duration_seconds, 'file_path', t.file_path) ORDER BY t.track_number) FILTER (WHERE t.id IS NOT NULL), '[]') AS tracks
                    FROM books b INNER JOIN user_library ul ON ul.book_id = b.id LEFT JOIN tracks t ON t.book_id = b.id
                    WHERE ul.user_id = $1
                    GROUP BY b.id ORDER BY b.created_at DESC
                `, [req.session.userId]);
            }
            return res.json({ success: true, books: result.rows });
        } catch (err) {
            console.error('GET /books error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /books/:id - get single book with tracks
    router.get('/:id', async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });

        const bookId = parseInt(req.params.id, 10);
        if (isNaN(bookId)) return res.status(400).json({ success: false, error: 'Invalid book ID' });

        try {
            const bookResult = await pool.query(
                'SELECT id, title, author, description, cover_image_path FROM books WHERE id = $1', [bookId]
            );
            if (bookResult.rows.length === 0) return res.status(404).json({ success: false, error: 'Book not found' });


            const tracksResult = await pool.query(
                `SELECT id, title, track_number, duration_seconds, file_path, chapters,
                    file_size_bytes, audio_codec, audio_bitrate, audio_channels
                 FROM tracks WHERE book_id = $1 ORDER BY track_number ASC`, [bookId]
            );

            const book = bookResult.rows[0];
            return res.json({ success: true, book: { ...book, tracks: tracksResult.rows } });
        } catch (err) {
            console.error('GET /books/:id error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /books - create book (admin only)
    router.post('/', upload.single('cover'), async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });
        if (!req.session.isAdmin) return res.status(403).json({ success: false, error: 'Forbidden' });

        const { title, author, description } = req.body;
        if (!title || !author) return res.status(400).json({ success: false, error: 'Title and author are required' });

        try {
            const coverImagePath = req.file ? `uploads/covers/${req.file.filename}` : null;
            const result = await pool.query(
                'INSERT INTO books (title, author, description, cover_image_path) VALUES ($1, $2, $3, $4) RETURNING id',
                [title.trim(), author.trim(), description || null, coverImagePath]
            );
            return res.status(201).json({ success: true, bookId: result.rows[0].id });
        } catch (err) {
            console.error('POST /books error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // PATCH /books/:id/cover - update book cover image (admin only)
    router.patch('/:id/cover', upload.single('cover'), async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });
        if (!req.session.isAdmin) return res.status(403).json({ success: false, error: 'Forbidden' });

        const bookId = parseInt(req.params.id, 10);
        if (isNaN(bookId)) return res.status(400).json({ success: false, error: 'Invalid book ID' });
        if (!req.file) return res.status(400).json({ success: false, error: 'No image file provided' });

        try {
            const coverImagePath = `uploads/covers/${req.file.filename}`;
            const result = await pool.query(
                'UPDATE books SET cover_image_path = $1 WHERE id = $2 RETURNING id',
                [coverImagePath, bookId]
            );
            if (result.rowCount === 0) return res.status(404).json({ success: false, error: 'Book not found' });
            return res.json({ success: true, cover_image_path: coverImagePath });
        } catch (err) {
            console.error('PATCH /books/:id/cover error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /books/:id/tracks - add track (admin only)
    router.post('/:id/tracks', upload.single('audio'), async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });
        if (!req.session.isAdmin) return res.status(403).json({ success: false, error: 'Forbidden' });

        const bookId = parseInt(req.params.id, 10);
        if (isNaN(bookId)) return res.status(400).json({ success: false, error: 'Invalid book ID' });

        const { title, track_number } = req.body;
        if (!title || !track_number) return res.status(400).json({ success: false, error: 'Title and track_number are required' });

        try {
            const bookCheck = await pool.query('SELECT id FROM books WHERE id = $1', [bookId]);
            if (bookCheck.rows.length === 0) return res.status(404).json({ success: false, error: 'Book not found' });

            let filePath = req.file ? `uploads/books/${req.file.filename}` : null;
            let encodingMeta = null;
            let optimizeAction = null;
            let audioAbsPath = null;

            if (req.file) {
                const opt = await optimizeAudioFile(req.file.path);
                audioAbsPath = opt.path;
                filePath = 'uploads/books/' + path.basename(opt.path);
                encodingMeta = opt.probe;
                optimizeAction = opt.action;
            }

            const result = await pool.query(
                `INSERT INTO tracks (book_id, title, track_number, file_path, file_size_bytes, audio_codec, audio_bitrate, audio_channels)
                 VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING id`,
                [
                    bookId, title.trim(), parseInt(track_number, 10), filePath,
                    encodingMeta ? encodingMeta.sizeBytes : null,
                    encodingMeta ? encodingMeta.codec : null,
                    encodingMeta ? encodingMeta.bitrateKbps : null,
                    encodingMeta ? encodingMeta.channels : null
                ]
            );

            let coverExtracted = null;
            if (audioAbsPath) {
                try {
                    coverExtracted = await maybeSetCoverFromTrack(bookId, audioAbsPath);
                } catch (e) {
                    console.error('embedded cover extract:', e.message);
                }
            }

            return res.status(201).json({
                success: true,
                trackId: result.rows[0].id,
                ...(coverExtracted ? { coverExtracted } : {}),
                ...(optimizeAction ? { optimizeAction } : {})
            });
        } catch (err) {
            console.error('POST /books/:id/tracks error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // DELETE /books/:id - delete book (admin only)
    router.delete('/:id', async (req, res) => {
        if (!req.session.userId) return res.status(401).json({ success: false, error: 'Unauthorized' });
        if (!req.session.isAdmin) return res.status(403).json({ success: false, error: 'Forbidden' });

        const bookId = parseInt(req.params.id, 10);
        if (isNaN(bookId)) return res.status(400).json({ success: false, error: 'Invalid book ID' });

        try {
            const result = await pool.query('DELETE FROM books WHERE id = $1 RETURNING id', [bookId]);
            if (result.rowCount === 0) return res.status(404).json({ success: false, error: 'Book not found' });
            return res.json({ success: true });
        } catch (err) {
            console.error('DELETE /books/:id error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    return router;
};
