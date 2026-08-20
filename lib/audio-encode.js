/**
 * Audiobook encoding helpers — probe sources and normalize to efficient cell-friendly m4b.
 *
 * Target profile (spoken word): AAC-LC mono @ 64 kbps, 22.05 kHz, faststart m4b.
 * Override via AUDIO_TARGET_BITRATE, AUDIO_TARGET_CHANNELS, AUDIO_TRANSCODE_ON_UPLOAD.
 */

const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { execFileSync } = require('child_process');

const LOSSLESS_CODECS = new Set(['flac', 'wav', 'pcm_s16le', 'pcm_s24le', 'pcm_s32le', 'alac']);

function parseBitrateKbps(value) {
    const s = String(value || '64k').trim().toLowerCase();
    if (s.endsWith('k')) return parseInt(s, 10) || 64;
    const n = parseInt(s, 10);
    return n > 1000 ? Math.round(n / 1000) : (n || 64);
}

function getTargetProfile() {
    return {
        bitrate: process.env.AUDIO_TARGET_BITRATE || '64k',
        bitrateKbps: parseBitrateKbps(process.env.AUDIO_TARGET_BITRATE || '64k'),
        channels: parseInt(process.env.AUDIO_TARGET_CHANNELS || '1', 10) || 1,
        sampleRate: parseInt(process.env.AUDIO_TARGET_SAMPLE_RATE || '22050', 10) || 22050,
        enabled: process.env.AUDIO_TRANSCODE_ON_UPLOAD !== 'false'
    };
}

function probeEncoding(absPath) {
    const args = [
        '-v', 'error',
        '-select_streams', 'a:0',
        '-show_entries', 'stream=codec_name,bit_rate,channels,sample_rate',
        '-show_entries', 'format=bit_rate,duration,size,format_name',
        '-of', 'json',
        absPath
    ];
    const raw = execFileSync('ffprobe', args, { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    const j = JSON.parse(raw);
    const stream = (j.streams && j.streams[0]) || {};
    const format = j.format || {};

    const streamBitrate = parseInt(stream.bit_rate, 10);
    const formatBitrate = parseInt(format.bit_rate, 10);
    const bitrate = streamBitrate || formatBitrate || null;
    const codec = (stream.codec_name || '').toLowerCase();
    const channels = parseInt(stream.channels, 10) || 1;
    const sampleRate = parseInt(stream.sample_rate, 10) || null;
    const sizeBytes = parseInt(format.size, 10) || (fs.existsSync(absPath) ? fs.statSync(absPath).size : null);
    const durationSeconds = format.duration ? Math.round(parseFloat(format.duration)) : null;

    return {
        codec,
        bitrate,
        bitrateKbps: bitrate ? Math.round(bitrate / 1000) : null,
        channels,
        sampleRate,
        sizeBytes,
        durationSeconds,
        formatName: format.format_name || ''
    };
}

function shouldTranscode(probe, profile) {
    if (!profile.enabled) return { needed: false, reason: 'disabled' };
    if (!probe.codec) return { needed: true, reason: 'unknown codec' };

    if (LOSSLESS_CODECS.has(probe.codec)) {
        return { needed: true, reason: 'lossless source' };
    }

    if (probe.channels > profile.channels) {
        return { needed: true, reason: 'stereo/multichannel' };
    }

    const maxKbps = Math.round(profile.bitrateKbps * 1.25);
    if (probe.bitrateKbps && probe.bitrateKbps > maxKbps) {
        return { needed: true, reason: `bitrate ${probe.bitrateKbps}k > target ${profile.bitrateKbps}k` };
    }

    if (probe.codec === 'mp3' && probe.bitrateKbps && probe.bitrateKbps > 48) {
        return { needed: true, reason: 'mp3 less efficient than AAC at same rate' };
    }

    if (probe.codec !== 'aac' && probe.codec !== 'mp4a') {
        return { needed: true, reason: `codec ${probe.codec}` };
    }

    return { needed: false, reason: 'already efficient' };
}

function needsFaststartRemux(filePath, probe) {
    const ext = path.extname(filePath).toLowerCase();
    if (ext !== '.m4b' && ext !== '.m4a' && ext !== '.mp4') return false;
    if (!probe.formatName.includes('mp4') && !probe.formatName.includes('m4a')) return false;
    return true;
}

function formatClock(secs) {
    const s = Math.max(0, Math.round(secs || 0));
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    const r = s % 60;
    if (h > 0) return `${h}:${String(m).padStart(2, '0')}:${String(r).padStart(2, '0')}`;
    return `${m}:${String(r).padStart(2, '0')}`;
}

function runFfmpeg(args, { onProgress, durationSeconds } = {}) {
    return new Promise((resolve, reject) => {
        const proc = spawn('ffmpeg', args, { stdio: ['ignore', 'pipe', 'pipe'] });
        let stderr = '';
        let lastProgressLog = 0;
        proc.stderr.on('data', (chunk) => {
            const text = chunk.toString();
            stderr += text;
            if (!onProgress) return;
            const m = text.match(/time=(\d{2}):(\d{2}):(\d{2})\.(\d{2})/);
            if (!m) return;
            const secs = parseInt(m[1], 10) * 3600 + parseInt(m[2], 10) * 60 + parseInt(m[3], 10);
            const now = Date.now();
            if (now - lastProgressLog < 10000) return;
            lastProgressLog = now;
            if (durationSeconds && durationSeconds > 0) {
                const pct = Math.min(99, Math.round((100 * secs) / durationSeconds));
                onProgress(`ffmpeg ${formatClock(secs)} / ${formatClock(durationSeconds)} (${pct}%)`);
            } else {
                onProgress(`ffmpeg ${m[1]}:${m[2]}:${m[3]}`);
            }
        });
        proc.on('error', reject);
        proc.on('close', (code) => {
            if (code === 0) resolve();
            else reject(new Error(stderr.trim().split('\n').slice(-3).join('\n') || `ffmpeg exit ${code}`));
        });
    });
}

const logFfmpegProgress = (msg) => process.stderr.write(msg + '\n');

async function remuxFaststart(inputPath, outputPath, durationSeconds) {
    await runFfmpeg(
        ['-nostdin', '-y', '-i', inputPath, '-vn', '-c', 'copy', '-map_metadata', '0', '-map_chapters', '0', '-movflags', '+faststart', outputPath],
        { onProgress: logFfmpegProgress, durationSeconds }
    );
}

async function transcodeToTarget(inputPath, outputPath, profile, durationSeconds) {
    process.stderr.write(`ffmpeg: transcoding to AAC ${profile.bitrate} ${profile.channels === 1 ? 'mono' : profile.channels + 'ch'} (this can take a while)...\n`);
    await runFfmpeg([
        '-nostdin', '-y', '-i', inputPath,
        '-vn',
        '-c:a', 'aac',
        '-b:a', profile.bitrate,
        '-ac', String(profile.channels),
        '-ar', String(profile.sampleRate),
        '-map_metadata', '0',
        '-map_chapters', '0',
        '-movflags', '+faststart',
        outputPath
    ], { onProgress: logFfmpegProgress, durationSeconds });
}

/**
 * Normalize a file on disk for efficient streaming. May change extension to .m4b.
 * Returns { changed, path, probe, action, savedBytes }.
 */
async function optimizeAudioFile(inputPath) {
    const profile = getTargetProfile();
    const beforeProbe = probeEncoding(inputPath);
    const beforeSize = beforeProbe.sizeBytes || fs.statSync(inputPath).size;
    const dir = path.dirname(inputPath);
    const base = path.basename(inputPath, path.extname(inputPath));
    const tempOut = path.join(dir, `${base}.optimized.m4b`);

    const decision = shouldTranscode(beforeProbe, profile);
    process.stderr.write(
        `optimize ${path.basename(inputPath)}: ${decision.needed ? 'transcode (' + decision.reason + ')' : 'no transcode (' + decision.reason + ')'}\n`
    );

    try {
        if (decision.needed) {
            await transcodeToTarget(inputPath, tempOut, profile, beforeProbe.durationSeconds);
            fs.unlinkSync(inputPath);
            const finalPath = path.join(dir, `${base}.m4b`);
            fs.renameSync(tempOut, finalPath);
            const afterProbe = probeEncoding(finalPath);
            return {
                changed: true,
                path: finalPath,
                probe: afterProbe,
                action: `transcoded (${decision.reason})`,
                savedBytes: Math.max(0, beforeSize - (afterProbe.sizeBytes || 0))
            };
        }

        if (needsFaststartRemux(inputPath, beforeProbe)) {
            await remuxFaststart(inputPath, tempOut, beforeProbe.durationSeconds);
            const tempSize = fs.statSync(tempOut).size;
            if (tempSize <= beforeSize * 1.02) {
                fs.unlinkSync(inputPath);
                const finalPath = path.join(dir, `${base}.m4b`);
                fs.renameSync(tempOut, finalPath);
                const afterProbe = probeEncoding(finalPath);
                return {
                    changed: true,
                    path: finalPath,
                    probe: afterProbe,
                    action: 'remuxed faststart',
                    savedBytes: Math.max(0, beforeSize - tempSize)
                };
            }
            fs.unlinkSync(tempOut);
        }

        return {
            changed: false,
            path: inputPath,
            probe: beforeProbe,
            action: 'kept original',
            savedBytes: 0
        };
    } catch (err) {
        if (fs.existsSync(tempOut)) {
            try { fs.unlinkSync(tempOut); } catch (_) { /* ignore */ }
        }
        throw err;
    }
}

function formatEncodingLabel(probe) {
    if (!probe) return 'unknown';
    const codec = (probe.codec || '?').toUpperCase();
    const br = probe.bitrateKbps ? `${probe.bitrateKbps}k` : '?k';
    const ch = probe.channels === 1 ? 'mono' : `${probe.channels}ch`;
    return `${codec} ${br} ${ch}`;
}

function estimateCellPerHour(probe) {
    const bps = probe.bitrate || (probe.bitrateKbps * 1000);
    if (!bps) return null;
    const bytesPerHour = (bps / 8) * 3600;
    return {
        bytes: Math.round(bytesPerHour),
        label: formatBytes(bytesPerHour)
    };
}

function formatBytes(n) {
    if (!n) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    let i = 0;
    let v = n;
    while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
    return `${v.toFixed(i === 0 ? 0 : 1)} ${units[i]}`;
}

module.exports = {
    getTargetProfile,
    probeEncoding,
    shouldTranscode,
    optimizeAudioFile,
    formatEncodingLabel,
    estimateCellPerHour,
    formatBytes
};
