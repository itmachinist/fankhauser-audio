/**
 * Auth Routes - /auth
 * Handles registration, login, logout, and session check.
 * Usage: app.use('/auth', require('./routes/auth')(pool))
 */

const express = require('express');
const bcrypt = require('bcrypt');

module.exports = (pool) => {
    const router = express.Router();

    // POST /auth/register
    router.post('/register', async (req, res) => {
        const { username, email, password } = req.body;

        if (!username || !email || !password) {
            return res.status(400).json({ success: false, error: 'Missing required fields' });
        }

        try {
            const hashedPassword = await bcrypt.hash(password, 12);
            const result = await pool.query(
                'INSERT INTO users (username, email, password_hash) VALUES ($1, $2, $3) RETURNING id',
                [username, email, hashedPassword]
            );
            return res.status(201).json({ success: true, userId: result.rows[0].id });
        } catch (err) {
            if (err.code === '23505') {
                return res.status(400).json({ success: false, error: 'Username or email already exists' });
            }
            console.error('Register error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /auth/login
    router.post('/login', async (req, res) => {
        const { email, password } = req.body;

        if (!email || !password) {
            return res.status(401).json({ success: false, error: 'Invalid credentials' });
        }

        try {
            const result = await pool.query(
                'SELECT id, username, password_hash, is_admin FROM users WHERE email = $1',
                [email]
            );

            if (result.rows.length === 0) {
                return res.status(401).json({ success: false, error: 'Invalid credentials' });
            }

            const user = result.rows[0];
            const match = await bcrypt.compare(password, user.password_hash);

            if (!match) {
                return res.status(401).json({ success: false, error: 'Invalid credentials' });
            }

            req.session.userId = user.id;
            req.session.isAdmin = user.is_admin;

            return res.status(200).json({
                success: true,
                username: user.username,
                isAdmin: user.is_admin
            });
        } catch (err) {
            console.error('Login error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    // POST /auth/logout
    router.post('/logout', (req, res) => {
        req.session.destroy((err) => {
            if (err) {
                console.error('Logout error:', err);
                return res.status(500).json({ success: false, error: 'Logout failed' });
            }
            return res.status(200).json({ success: true });
        });
    });

    // GET /auth/me
    router.get('/me', async (req, res) => {
        if (!req.session.userId) {
            return res.status(401).json({ success: false, error: 'Unauthorized' });
        }

        try {
            const result = await pool.query(
                'SELECT id, username, is_admin FROM users WHERE id = $1',
                [req.session.userId]
            );

            if (result.rows.length === 0) {
                return res.status(401).json({ success: false, error: 'Unauthorized' });
            }

            const user = result.rows[0];
            return res.status(200).json({
                success: true,
                userId: user.id,
                username: user.username,
                isAdmin: user.is_admin
            });
        } catch (err) {
            console.error('Me error:', err);
            return res.status(500).json({ success: false, error: 'Internal server error' });
        }
    });

    return router;
};
