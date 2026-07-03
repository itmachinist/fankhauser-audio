/**
 * probe-encoding.js — audit library audio efficiency for cell-data usage.
 *
 * Run:  cd /app && node probe-encoding.js
 *       cd /app && node probe-encoding.js --optimize   # re-encode inefficient tracks in place
 */

require('dotenv').config();
const fs = require('fs');
const path = require('path');
const { Pool } = require('pg');
const {
    getTargetProfile,
    probeEncoding,
    shouldTranscode,
    optimizeAudioFile,
    formatEncodingLabel,
    estimateCellPerHour,
    formatBytes
} = require('./lib/audio-encode');

const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: false });
const optimize = process.argv.includes('--optimize');

async function main() {
    const profile = getTargetProfile();
    console.log('Target profile:', profile.bitrate, 'mono=' + (profile.channels === 1), profile.sampleRate + 'Hz');
    console.log('Transcode on upload:', profile.enabled ? 'enabled' : 'disabled');
    console.log('');

    const { rows } = await pool.query(`
        SELECT t.id, t.title, t.file_path, b.title AS book_title
        FROM tracks t
        JOIN books b ON b.id = t.book_id
        WHERE t.file_path IS NOT NULL
        ORDER BY b.title, t.track_number
    `);

    let totalBytes = 0;
    let inefficient = 0;
    let optimized = 0;
    let savedBytes = 0;

    for (const row of rows) {
        const abs = path.join('/app', row.file_path);
        if (!fs.existsSync(abs)) {
            console.log(`[MISSING] #${row.id} ${row.book_title} / ${row.title}`);
            continue;
        }

        let probe;
        try {
            probe = probeEncoding(abs);
        } catch (e) {
            console.log(`[ERROR] #${row.id} ${row.title}: ${e.message}`);
            continue;
        }

        totalBytes += probe.sizeBytes || 0;
        const decision = shouldTranscode(probe, profile);
        const perHour = estimateCellPerHour(probe);
        const flag = decision.needed ? 'INEFFICIENT' : 'ok';
        const line = `[${flag}] #${row.id} ${row.book_title} / ${row.title}`;
        const detail = `  ${formatEncodingLabel(probe)} | file ${formatBytes(probe.sizeBytes)}` +
            (perHour ? ` | ~${perHour.label}/hr streamed` : '');

        if (decision.needed) {
            inefficient++;
            console.log(line);
            console.log(detail);
            console.log(`  reason: ${decision.reason}`);

            if (optimize) {
                try {
                    const result = await optimizeAudioFile(abs);
                    optimized++;
                    savedBytes += result.savedBytes || 0;
                    const newPath = result.path.replace(/^\/app\//, '');
                    if (newPath !== row.file_path) {
                        await pool.query('UPDATE tracks SET file_path = $1 WHERE id = $2', [newPath, row.id]);
                    }
                    await pool.query(`
                        UPDATE tracks SET
                            file_size_bytes = $1,
                            audio_codec = $2,
                            audio_bitrate = $3,
                            audio_channels = $4
                        WHERE id = $5
                    `, [
                        result.probe.sizeBytes,
                        result.probe.codec,
                        result.probe.bitrateKbps,
                        result.probe.channels,
                        row.id
                    ]);
                    console.log(`  -> ${result.action}, now ${formatEncodingLabel(result.probe)} (${formatBytes(result.probe.sizeBytes)})`);
                } catch (e) {
                    console.log(`  -> optimize failed: ${e.message}`);
                }
            }
        } else if (process.argv.includes('--verbose')) {
            console.log(line);
            console.log(detail);
        }

        if (!decision.needed || !optimize) {
            await pool.query(`
                UPDATE tracks SET
                    file_size_bytes = COALESCE(file_size_bytes, $1),
                    audio_codec = COALESCE(audio_codec, $2),
                    audio_bitrate = COALESCE(audio_bitrate, $3),
                    audio_channels = COALESCE(audio_channels, $4)
                WHERE id = $5
            `, [probe.sizeBytes, probe.codec, probe.bitrateKbps, probe.channels, row.id]);
        }
    }

    console.log('');
    console.log(`Tracks: ${rows.length} | Library size: ${formatBytes(totalBytes)}`);
    console.log(`Inefficient: ${inefficient}` + (optimize ? ` | Optimized: ${optimized} | Saved: ${formatBytes(savedBytes)}` : ''));
    if (inefficient && !optimize) {
        console.log('Run with --optimize to re-encode inefficient tracks (takes time, replaces files in place).');
    }

    await pool.end();
}

main().catch(async (e) => {
    console.error(e);
    try { await pool.end(); } catch (_) {}
    process.exit(1);
});
