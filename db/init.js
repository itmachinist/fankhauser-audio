/**
 * Database Initialization Script
 * Runs schema.sql against PostgreSQL to create all tables.
 * Usage: node db/init.js
 */

const fs = require('fs');
const path = require('path');
const { Pool } = require('pg');
require('dotenv').config();

const pool = new Pool({
    connectionString: process.env.DATABASE_URL,
    ssl: false
});

async function runInit() {
    const sqlFilePath = path.join(__dirname, 'schema.sql');

    if (!fs.existsSync(sqlFilePath)) {
        console.error('schema.sql not found');
        process.exit(1);
    }

    const sql = fs.readFileSync(sqlFilePath, 'utf8');
    const client = await pool.connect();

    try {
        console.log('Initializing database...');
        await client.query(sql);
        console.log('Database initialized successfully.');
    } catch (err) {
        console.error('Init failed:', err.message);
        process.exit(1);
    } finally {
        client.release();
        pool.end();
    }
}

runInit();
