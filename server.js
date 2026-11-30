/**
 * Fankhauser Audio - Server Entry Point
 */

require('dotenv').config();
const express = require('express');
const path = require('path');
const session = require('express-session');
const connectPgSimple = require('connect-pg-simple');
const { Pool } = require('pg');
const multer = require('multer');
const { v4: uuidv4 } = require('uuid');

const app = express();
app.set('trust proxy', 1);
const PORT = process.env.PORT || 3000;
const UPLOAD_PATH = process.env.UPLOAD_PATH || path.join(__dirname, 'uploads');

if (!process.env.DATABASE_URL) {
    throw new Error('Missing DATABASE_URL in environment variables');
}

// PostgreSQL pool
const pool = new Pool({
    connectionString: process.env.DATABASE_URL,
    ssl: false
});

// Session store
const PgSession = connectPgSimple(session);

app.use(session({
    name: 'FANKHAUSER_SESSION',
    store: new PgSession({
        pool: pool,
        tableName: 'session',
        createTableIfMissing: true
    }),
    secret: process.env.SESSION_SECRET || 'change-me-in-production',
    resave: false,
    saveUninitialized: false,
    rolling: true,
    cookie: {
        httpOnly: true,
        secure: process.env.NODE_ENV === 'production',
        maxAge: 24 * 60 * 60 * 1000 // 24 hours
    }
}));

// Body parsing
app.use(express.json());
app.use(express.urlencoded({ extended: true }));

// Static files
app.use(express.static(path.join(__dirname, 'public')));
app.use('/uploads/covers', express.static(path.join(__dirname, 'uploads', 'covers')));

// Multer config - shared across routes
const storage = multer.diskStorage({
    destination: function (req, file, cb) {
        const isAudio = file.fieldname === 'audio';
        cb(null, path.join(UPLOAD_PATH, isAudio ? 'books' : 'covers'));
    },
    filename: function (req, file, cb) {
        const ext = path.extname(file.originalname);
        cb(null, `${uuidv4()}${ext}`);
    }
});

const upload = multer({
    storage: storage,
    limits: { fileSize: 500 * 1024 * 1024 } // 500MB max
});

// Make pool available to routes
app.locals.pool = pool;

// Routes
app.use('/auth', require('./routes/auth')(pool));
app.use('/books', require('./routes/books')(pool, upload));
app.use('/admin', require('./routes/admin')(pool));
app.use('/api', require('./routes/api')(pool));

// Root
app.get('/', (req, res) => {
    res.sendFile(path.join(__dirname, 'public', 'index.html'));
});

// 404
app.use((req, res) => {
    res.status(404).json({ success: false, error: 'Not found' });
});

// Global error handler
app.use((err, req, res, next) => {
    console.error('Unhandled error:', err);
    res.status(500).json({ success: false, error: 'Internal server error' });
});

app.listen(PORT, () => {
    console.log(`Fankhauser Audio running on http://localhost:${PORT}`);
    console.log(`Upload path: ${UPLOAD_PATH}`);
});
