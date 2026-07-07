/**
 * API Routes - /api
 * Audio streaming with range request support, playback progress tracking.
 */

const express = require('express');
const fs = require('fs');

module.exports = (pool) => {
    const router = express.Router();

    // Auth middleware
    const requireAuth = (req, res, next) => {
        if (!req.session || !req.session.userId) {
            return res.status(401).json({ success: false, error: 'Unauthorized' });
        }
        next();
    };

    // GET /api/stream/:trackId
    router.get('/stream/:trackId', requireAuth, async (req, res) => {
        const userId = req.session.userId;
        const isAdmin = req.session.isAdmin;
        const trackId = parseInt(req.params.trackId, 10);

        if (isNaN(trackId)) {
            return res.status(400).json({ success: false, error: 'Invalid track ID' });
        }

        try {
            const trackResult = await pool.query('SELECT * FROM tracks WHERE id = $1', [trackId]);
            if (trackResult.rows.length === 0) {
                return res.status(404).json({ success: false, error: 'Track not found' });
            }
            const track = trackResult.rows[0];


            if (!track.file_path) {
                return res.status(404).json({ success: false, error: 'No file associated with track' });
            }

            const absolutePath = '/app/' + track.file_path;

            let stat;
            try {
                stat = fs.statSync(absolutePath);
            } catch (e) {
                return res.status(404).json({ success: false, error: 'File not found on disk' });
            }

            const totalSize = stat.size;
            const rangeHeader = req.headers.range;
            const ext = absolutePath.split('.').pop().toLowerCase();
            const mimeMap = { mp3: 'audio/mpeg', m4b: 'audio/mp4', m4a: 'audio/mp4', ogg: 'audio/ogg', flac: 'audio/flac', wav: 'audio/wav', aac: 'audio/aac' };
            const contentType = mimeMap[ext] || 'audio/mpeg';

            if (rangeHeader) {
                const match = rangeHeader.match(/bytes=(\d*)-(\d*)/);
                if (!match) {
                    return res.status(416).send('Range Not Satisfiable');
                }
                const start = match[1].length ? parseInt(match[1], 10) : 0;
                const end = match[2].length ? parseInt(match[2], 10) : totalSize - 1;

                if (start > end || end >= totalSize) {
                    return res.status(416).send('Range Not Satisfiable');
                }

                res.writeHead(206, {
                    'Content-Type': contentType,
                    'Accept-Ranges': 'bytes',
                    'Content-Length': (end - start + 1).toString(),
                    'Content-Range': `bytes ${start}-${end}/${totalSize}`
                });
                fs.createReadStream(absolutePath, { start, end }).pipe(res);
            } else {
                res.writeHead(200, {
                    'Content-Type': contentType,
                    'Accept-Ranges': 'bytes',
                    'Content-Length': totalSize.toString()
                });
                fs.createReadStream(absolutePath).pipe(res);
            }

        } catch (err) {
            console.error('GET /api/stream/:trackId error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /api/progress/recent — most recently listened track across all books
    router.get('/progress/recent', requireAuth, async (req, res) => {
        const userId = req.session.userId;

        try {
            const result = await pool.query(`
                SELECT p.track_id, p.position_seconds, p.last_updated,
                       t.title AS track_title, t.book_id,
                       b.title AS book_title, b.author AS book_author, b.cover_image_path
                FROM playback_progress p
                JOIN tracks t ON p.track_id = t.id
                JOIN books b ON t.book_id = b.id
                WHERE p.user_id = $1 AND p.position_seconds > 0
                ORDER BY p.last_updated DESC
                LIMIT 1
            `, [userId]);

            const row = result.rows[0] || null;
            return res.json({
                success: true,
                book_id: row ? row.book_id : null,
                book_title: row ? row.book_title : null,
                book_author: row ? row.book_author : null,
                cover_image_path: row ? row.cover_image_path : null,
                track_id: row ? row.track_id : null,
                track_title: row ? row.track_title : null,
                position_seconds: row ? row.position_seconds : null,
                last_updated: row ? row.last_updated : null
            });
        } catch (err) {
            console.error('GET /api/progress/recent error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /api/progress/:trackId
    router.get('/progress/:trackId', requireAuth, async (req, res) => {
        const userId = req.session.userId;
        const trackId = parseInt(req.params.trackId, 10);

        if (isNaN(trackId)) {
            return res.status(400).json({ success: false, error: 'Invalid track ID' });
        }

        try {
            const result = await pool.query(
                'SELECT position_seconds FROM playback_progress WHERE user_id = $1 AND track_id = $2',
                [userId, trackId]
            );
            const position = result.rows.length > 0 ? result.rows[0].position_seconds : 0;
            return res.json({ success: true, position_seconds: position });
        } catch (err) {
            console.error('GET /api/progress/:trackId error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /api/progress/:trackId
    router.post('/progress/:trackId', requireAuth, async (req, res) => {
        const userId = req.session.userId;
        const trackId = parseInt(req.params.trackId, 10);
        const positionSeconds = parseInt(req.body.position_seconds, 10) || 0;

        if (isNaN(trackId)) {
            return res.status(400).json({ success: false, error: 'Invalid track ID' });
        }

        try {
            await pool.query(`
                INSERT INTO playback_progress (user_id, track_id, position_seconds, last_updated)
                VALUES ($1, $2, $3, NOW())
                ON CONFLICT (user_id, track_id)
                DO UPDATE SET position_seconds = EXCLUDED.position_seconds, last_updated = NOW()
            `, [userId, trackId, positionSeconds]);

            return res.json({ success: true });
        } catch (err) {
            console.error('POST /api/progress/:trackId error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /api/books/:bookId/progress
    router.get('/books/:bookId/progress', requireAuth, async (req, res) => {
        const userId = req.session.userId;
        const bookId = parseInt(req.params.bookId, 10);

        if (isNaN(bookId)) {
            return res.status(400).json({ success: false, error: 'Invalid book ID' });
        }

        try {
            const result = await pool.query(`
                SELECT p.track_id, p.position_seconds
                FROM playback_progress p
                JOIN tracks t ON p.track_id = t.id
                WHERE p.user_id = $1 AND t.book_id = $2
                ORDER BY p.last_updated DESC
                LIMIT 1
            `, [userId, bookId]);

            const row = result.rows[0] || null;
            return res.json({
                success: true,
                track_id: row ? row.track_id : null,
                position_seconds: row ? row.position_seconds : null
            });
        } catch (err) {
            console.error('GET /api/books/:bookId/progress error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    return router;
};
