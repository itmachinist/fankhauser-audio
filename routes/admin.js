/**
 * Admin Routes - /admin
 * User management, library access grants, book overview.
 */

const express = require('express');

module.exports = (pool) => {
    const router = express.Router();

    // Admin auth middleware
    const requireAdmin = (req, res, next) => {
        if (!req.session || !req.session.userId || !req.session.isAdmin) {
            return res.status(403).json({ success: false, error: 'Forbidden' });
        }
        next();
    };

    // GET /admin/users
    router.get('/users', requireAdmin, async (req, res) => {
        try {
            const result = await pool.query(
                'SELECT id, username, email, is_admin, created_at FROM users ORDER BY created_at ASC'
            );
            return res.json({ success: true, users: result.rows });
        } catch (err) {
            console.error('GET /admin/users error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /admin/users/:userId/library
    router.get('/users/:userId/library', requireAdmin, async (req, res) => {
        const userId = parseInt(req.params.userId, 10);
        if (isNaN(userId)) return res.status(400).json({ success: false, error: 'Invalid user ID' });

        try {
            const result = await pool.query(`
                SELECT b.id, b.title, b.author, b.cover_image_path, ul.granted_at
                FROM books b
                JOIN user_library ul ON b.id = ul.book_id
                WHERE ul.user_id = $1
                ORDER BY ul.granted_at DESC
            `, [userId]);
            return res.json({ success: true, books: result.rows });
        } catch (err) {
            console.error('GET /admin/users/:userId/library error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /admin/users/:userId/library
    router.post('/users/:userId/library', requireAdmin, async (req, res) => {
        const userId = parseInt(req.params.userId, 10);
        const bookId = parseInt(req.body.book_id, 10);

        if (isNaN(userId) || isNaN(bookId)) {
            return res.status(400).json({ success: false, error: 'Invalid user or book ID' });
        }

        try {
            await pool.query(
                'INSERT INTO user_library (user_id, book_id, granted_by) VALUES ($1, $2, $3)',
                [userId, bookId, req.session.userId]
            );
            return res.json({ success: true });
        } catch (err) {
            if (err.code === '23505') {
                return res.status(409).json({ success: false, error: 'Already in library' });
            }
            console.error('POST /admin/users/:userId/library error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // DELETE /admin/users/:userId/library/:bookId
    router.delete('/users/:userId/library/:bookId', requireAdmin, async (req, res) => {
        const userId = parseInt(req.params.userId, 10);
        const bookId = parseInt(req.params.bookId, 10);

        if (isNaN(userId) || isNaN(bookId)) {
            return res.status(400).json({ success: false, error: 'Invalid IDs' });
        }

        try {
            await pool.query(
                'DELETE FROM user_library WHERE user_id = $1 AND book_id = $2',
                [userId, bookId]
            );
            return res.json({ success: true });
        } catch (err) {
            console.error('DELETE /admin/users/:userId/library/:bookId error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /admin/users/:userId/admin
    router.post('/users/:userId/admin', requireAdmin, async (req, res) => {
        const userId = parseInt(req.params.userId, 10);
        const isAdmin = req.body.is_admin === true || req.body.is_admin === 'true';

        if (isNaN(userId)) return res.status(400).json({ success: false, error: 'Invalid user ID' });

        try {
            await pool.query('UPDATE users SET is_admin = $1 WHERE id = $2', [isAdmin, userId]);
            return res.json({ success: true });
        } catch (err) {
            console.error('POST /admin/users/:userId/admin error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // GET /admin/books
    router.get('/books', requireAdmin, async (req, res) => {
        try {
            const result = await pool.query(`
                SELECT b.id, b.title, b.author, b.description, b.cover_image_path, b.created_at,
                       COALESCE(COUNT(t.id), 0)::int AS track_count
                FROM books b
                LEFT JOIN tracks t ON t.book_id = b.id
                GROUP BY b.id
                ORDER BY b.created_at DESC
            `);
            return res.json({ success: true, books: result.rows });
        } catch (err) {
            console.error('GET /admin/books error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    return router;
};
