/**
 * Extract embedded cover art from audio files (m4b, m4a, mp3, etc.) via music-metadata.
 */

const fs = require('fs');
const path = require('path');
const { v4: uuidv4 } = require('uuid');

const MIME_EXT = {
    'image/jpeg': '.jpg',
    'image/jpg': '.jpg',
    'image/png': '.png',
    'image/webp': '.webp',
    'image/gif': '.gif'
};

/** @returns {Promise<{ data: Buffer, ext: string, format: string, type?: string, bytes: number } | null>} */
async function readEmbeddedCover(absPath) {
    const mm = await import('music-metadata');
    const md = await mm.parseFile(absPath);
    const cover = mm.selectCover(md.common.picture);
    if (!cover || !cover.data || !cover.data.length) return null;

    const format = (cover.format || '').toLowerCase();
    const ext = MIME_EXT[format] || '.jpg';
    return {
        data: cover.data,
        ext,
        format: cover.format || 'unknown',
        type: cover.type,
        bytes: cover.data.length
    };
}

/**
 * Write embedded cover to uploads/covers and return the DB path (e.g. uploads/covers/uuid.jpg).
 * @param {string} absPath - path to the audio file
 * @param {string} coversDir - absolute directory for cover images
 * @returns {Promise<string | null>}
 */
async function saveCoverFromAudio(absPath, coversDir) {
    const cover = await readEmbeddedCover(absPath);
    if (!cover) return null;

    fs.mkdirSync(coversDir, { recursive: true });
    const filename = uuidv4() + cover.ext;
    fs.writeFileSync(path.join(coversDir, filename), cover.data);
    return 'uploads/covers/' + filename;
}

module.exports = { readEmbeddedCover, saveCoverFromAudio, MIME_EXT };
