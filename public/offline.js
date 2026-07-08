/**
 * Fankhauser Audio - offline download / playback cache (IndexedDB).
 * Exposes window.FankOffline for the SPA.
 */
(function (global) {
  var DB_NAME = 'fankhauser-offline';
  var DB_VERSION = 1;
  var STORE_BOOKS = 'books';
  var STORE_TRACKS = 'tracks';
  var STORE_PROGRESS = 'progress';
  var STORE_QUEUE = 'progressQueue';

  var dbPromise = null;
  var blobUrlCache = {};

  function openDb() {
    if (dbPromise) return dbPromise;
    dbPromise = new Promise(function (resolve, reject) {
      var req = indexedDB.open(DB_NAME, DB_VERSION);
      req.onupgradeneeded = function (e) {
        var db = e.target.result;
        if (!db.objectStoreNames.contains(STORE_BOOKS)) {
          db.createObjectStore(STORE_BOOKS, { keyPath: 'id' });
        }
        if (!db.objectStoreNames.contains(STORE_TRACKS)) {
          db.createObjectStore(STORE_TRACKS, { keyPath: 'id' });
        }
        if (!db.objectStoreNames.contains(STORE_PROGRESS)) {
          db.createObjectStore(STORE_PROGRESS, { keyPath: 'trackId' });
        }
        if (!db.objectStoreNames.contains(STORE_QUEUE)) {
          db.createObjectStore(STORE_QUEUE, { keyPath: 'trackId' });
        }
      };
      req.onsuccess = function () { resolve(req.result); };
      req.onerror = function () { reject(req.error); };
    });
    return dbPromise;
  }

  function tx(store, mode) {
    return openDb().then(function (db) {
      return db.transaction(store, mode).objectStore(store);
    });
  }

  function reqToPromise(req) {
    return new Promise(function (resolve, reject) {
      req.onsuccess = function () { resolve(req.result); };
      req.onerror = function () { reject(req.error); };
    });
  }

  function getBook(bookId) {
    return tx(STORE_BOOKS, 'readonly').then(function (store) {
      return reqToPromise(store.get(Number(bookId)));
    });
  }

  function getAllBooks() {
    return tx(STORE_BOOKS, 'readonly').then(function (store) {
      return reqToPromise(store.getAll());
    });
  }

  function putBook(book) {
    return tx(STORE_BOOKS, 'readwrite').then(function (store) {
      return reqToPromise(store.put(book));
    });
  }

  function deleteBook(bookId) {
    return tx(STORE_BOOKS, 'readwrite').then(function (store) {
      return reqToPromise(store.delete(Number(bookId)));
    });
  }

  function putTrackBlob(trackId, bookId, blob, mimeType) {
    return tx(STORE_TRACKS, 'readwrite').then(function (store) {
      return reqToPromise(store.put({
        id: Number(trackId),
        bookId: Number(bookId),
        blob: blob,
        mimeType: mimeType || blob.type || 'audio/mp4',
        size: blob.size
      }));
    });
  }

  function getTrackRecord(trackId) {
    return tx(STORE_TRACKS, 'readonly').then(function (store) {
      return reqToPromise(store.get(Number(trackId)));
    });
  }

  function deleteTracksForBook(bookId) {
    return tx(STORE_TRACKS, 'readwrite').then(function (store) {
      return new Promise(function (resolve, reject) {
        var req = store.openCursor();
        var pending = [];
        req.onsuccess = function (e) {
          var cursor = e.target.result;
          if (!cursor) {
            Promise.all(pending).then(resolve).catch(reject);
            return;
          }
          if (cursor.value.bookId === Number(bookId)) {
            pending.push(reqToPromise(cursor.delete()));
          }
          cursor.continue();
        };
        req.onerror = function () { reject(req.error); };
      });
    });
  }

  function deleteAllTracks() {
    return tx(STORE_TRACKS, 'readwrite').then(function (store) {
      return reqToPromise(store.clear());
    });
  }

  function saveLocalProgress(trackId, positionSeconds) {
    var row = {
      trackId: Number(trackId),
      position_seconds: Math.floor(positionSeconds),
      last_updated: Date.now()
    };
    return tx(STORE_PROGRESS, 'readwrite').then(function (store) {
      return reqToPromise(store.put(row));
    });
  }

  function getLocalProgress(trackId) {
    return tx(STORE_PROGRESS, 'readonly').then(function (store) {
      return reqToPromise(store.get(Number(trackId)));
    });
  }

  function queueProgressSync(trackId, positionSeconds) {
    return tx(STORE_QUEUE, 'readwrite').then(function (store) {
      return reqToPromise(store.put({
        trackId: Number(trackId),
        position_seconds: Math.floor(positionSeconds),
        queued_at: Date.now()
      }));
    });
  }

  function getProgressQueue() {
    return tx(STORE_QUEUE, 'readonly').then(function (store) {
      return reqToPromise(store.getAll());
    });
  }

  function removeFromProgressQueue(trackId) {
    return tx(STORE_QUEUE, 'readwrite').then(function (store) {
      return reqToPromise(store.delete(Number(trackId)));
    });
  }

  function revokeBlobUrl(trackId) {
    var key = String(trackId);
    if (blobUrlCache[key]) {
      URL.revokeObjectURL(blobUrlCache[key]);
      delete blobUrlCache[key];
    }
  }

  function formatBytes(n) {
    if (!n) return '0 B';
    var units = ['B', 'KB', 'MB', 'GB'];
    var i = 0;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
    return n.toFixed(i === 0 ? 0 : 1) + ' ' + units[i];
  }

  function fetchJson(url) {
    return fetch(url, { credentials: 'include' }).then(function (res) {
      if (!res.ok) throw new Error('HTTP ' + res.status + ' for ' + url);
      return res.json();
    });
  }

  // iOS Safari often fails with "Load failed" on a single large fetch(). Download in
  // small Range chunks instead. Keep chunks modest — Cloudflare/tunnel can 502 on
  // slow or long-lived connections (common around 80–100 MB into a download).
  var CHUNK_SIZE = 512 * 1024; // 512 KB per request
  var CHUNK_MAX_RETRIES = 6;

  function fetchBlobWhole(url) {
    return fetchWithRetry(url, { credentials: 'include' }).then(function (res) {
      if (!res.ok) throw new Error('HTTP ' + res.status + ' for ' + url);
      return res.blob();
    });
  }

  function fetchWithRetry(url, options, attempt) {
    attempt = attempt || 0;
    return fetch(url, options).then(function (res) {
      var retryable = res.status === 502 || res.status === 503 || res.status === 524 ||
        res.status === 408 || res.status === 429;
      if (retryable && attempt < CHUNK_MAX_RETRIES) {
        var wait = Math.min(1000 * Math.pow(2, attempt), 16000);
        return new Promise(function (r) { setTimeout(r, wait); }).then(function () {
          return fetchWithRetry(url, options, attempt + 1);
        });
      }
      return res;
    }).catch(function (err) {
      if (attempt < CHUNK_MAX_RETRIES) {
        var wait = Math.min(1000 * Math.pow(2, attempt), 16000);
        return new Promise(function (r) { setTimeout(r, wait); }).then(function () {
          return fetchWithRetry(url, options, attempt + 1);
        });
      }
      throw err;
    });
  }

  function fetchBlobChunked(url, mimeType, onByteProgress) {
    return fetchWithRetry(url, {
      credentials: 'include',
      headers: { Range: 'bytes=0-0' }
    }).then(function (probeRes) {
      if (probeRes.status === 206) {
        var cr = probeRes.headers.get('Content-Range') || '';
        var total = parseInt(cr.split('/')[1], 10);
        if (!total || isNaN(total)) return fetchBlobWhole(url);
        return downloadInChunks(url, total, mimeType, onByteProgress);
      }
      if (probeRes.ok) return probeRes.blob();
      throw new Error('HTTP ' + probeRes.status + ' for ' + url);
    });
  }

  function downloadInChunks(url, total, mimeType, onByteProgress) {
    var parts = [];
    var offset = 0;

    function nextChunk() {
      if (offset >= total) {
        return new Blob(parts, { type: mimeType || 'audio/mp4' });
      }
      var end = Math.min(offset + CHUNK_SIZE - 1, total - 1);
      return fetchWithRetry(url, {
        credentials: 'include',
        headers: { Range: 'bytes=' + offset + '-' + end }
      }).then(function (res) {
        if (!res.ok && res.status !== 206) {
          throw new Error('HTTP ' + res.status + ' at ' + formatBytes(offset) + ' of ' + url +
            ' (try Wi‑Fi; Cloudflare may timeout — tap Download again to retry)');
        }
        return res.arrayBuffer();
      }).then(function (buf) {
        if (!buf || !buf.byteLength) {
          throw new Error('Empty chunk at ' + formatBytes(offset));
        }
        parts.push(buf);
        offset = end + 1;
        if (typeof onByteProgress === 'function') onByteProgress(offset, total);
        return nextChunk();
      });
    }

    return nextChunk();
  }

  function fetchBlob(url, onByteProgress) {
    return fetchBlobChunked(url, 'audio/mp4', onByteProgress);
  }

  var FankOffline = {
    init: function () {
      return openDb();
    },

    hasDownloads: function () {
      return getAllBooks().then(function (books) { return books.length > 0; });
    },

    isBookDownloaded: function (bookId) {
      return getBook(bookId).then(function (b) { return !!b; });
    },

    getDownloadedBooks: function () {
      return getAllBooks();
    },

    getBook: getBook,

    getTrackBlobUrl: function (trackId) {
      var key = String(trackId);
      if (blobUrlCache[key]) return Promise.resolve(blobUrlCache[key]);
      return getTrackRecord(trackId).then(function (rec) {
        if (!rec || !rec.blob) return null;
        blobUrlCache[key] = URL.createObjectURL(rec.blob);
        return blobUrlCache[key];
      });
    },

    /** Blob URL if already in memory — safe to read synchronously on tap (iOS gesture). */
    getCachedBlobUrl: function (trackId) {
      return blobUrlCache[String(trackId)] || null;
    },

    revokeTrackBlobUrl: revokeBlobUrl,

    getStorageSummary: function () {
      return Promise.all([getAllBooks(), tx(STORE_TRACKS, 'readonly').then(function (s) {
        return reqToPromise(s.getAll());
      })]).then(function (parts) {
        var books = parts[0];
        var tracks = parts[1];
        var bytes = 0;
        tracks.forEach(function (t) { bytes += t.size || 0; });
        return { bookCount: books.length, trackCount: tracks.length, bytes: bytes, formatted: formatBytes(bytes) };
      });
    },

    downloadBook: function (bookId, onProgress) {
      var self = this;
      var bid = Number(bookId);

      function report(info) {
        if (typeof onProgress === 'function') onProgress(info);
      }

      return fetchJson('/books/' + bid).then(function (res) {
        if (!res || !res.success || !res.book) throw new Error('Could not load book');
        var book = res.book;
        var tracks = (book.tracks || []).slice().sort(function (a, b) {
          return (a.track_number || 0) - (b.track_number || 0);
        });
        if (!tracks.length) throw new Error('This book has no tracks');

        var coverBlob = null;
        var coverPath = book.cover_image_path;
        var coverPromise = coverPath
          ? fetchBlob('/' + coverPath.replace(/^\//, '')).then(function (b) { coverBlob = b; }).catch(function () {})
          : Promise.resolve();

        return coverPromise.then(function () {
          var total = tracks.length;
          var bytesTotal = 0;

          function downloadTrack(i) {
            if (i >= total) {
              var manifest = {
                id: bid,
                title: book.title,
                author: book.author,
                description: book.description || '',
                cover_image_path: coverPath || null,
                coverBlob: coverBlob,
                tracks: tracks,
                downloadedAt: new Date().toISOString(),
                bytesTotal: bytesTotal
              };
              return putBook(manifest);
            }

            var track = tracks[i];
            report({
              phase: 'track',
              current: i + 1,
              total: total,
              trackTitle: track.title,
              percent: Math.round((i / total) * 100)
            });

            var streamUrl = '/api/stream/' + track.id;
            return fetchBlob(streamUrl, function (done, totalBytes) {
              report({
                phase: 'track-bytes',
                current: i + 1,
                total: total,
                trackTitle: track.title,
                bytesDone: done,
                bytesTotal: totalBytes,
                percent: totalBytes ? Math.round((done / totalBytes) * 100) : 0
              });
            }).then(function (blob) {
              bytesTotal += blob.size;
              return putTrackBlob(track.id, bid, blob, blob.type).then(function () {
                return downloadTrack(i + 1);
              });
            }).catch(function (err) {
              throw new Error('"' + track.title + '": ' + (err.message || err));
            });
          }

          report({ phase: 'start', total: total, bookTitle: book.title });
          return downloadTrack(0).then(function () {
            report({ phase: 'done', total: total, percent: 100 });
            return manifestFromBookId(bid);
          });
        });
      });

      function manifestFromBookId(id) {
        return getBook(id);
      }
    },

    removeBook: function (bookId) {
      var bid = Number(bookId);
      return getBook(bid).then(function (book) {
        if (!book) return;
        (book.tracks || []).forEach(function (t) { revokeBlobUrl(t.id); });
        return deleteTracksForBook(bid)
          .then(function () { return deleteBook(bid); });
      });
    },

    removeAll: function () {
      return getAllBooks().then(function (books) {
        books.forEach(function (b) {
          (b.tracks || []).forEach(function (t) { revokeBlobUrl(t.id); });
        });
        return Promise.all([
          tx(STORE_BOOKS, 'readwrite').then(function (s) { return reqToPromise(s.clear()); }),
          deleteAllTracks()
        ]);
      });
    },

    saveProgress: function (trackId, positionSeconds) {
      return saveLocalProgress(trackId, positionSeconds).then(function () {
        if (!navigator.onLine) {
          return queueProgressSync(trackId, positionSeconds);
        }
        return null;
      });
    },

    getProgress: function (trackId) {
      return getLocalProgress(trackId).then(function (row) {
        return row ? row.position_seconds : 0;
      });
    },

    syncProgressQueue: function (postFn) {
      if (!navigator.onLine || typeof postFn !== 'function') return Promise.resolve();
      return getProgressQueue().then(function (rows) {
        if (!rows.length) return;
        return rows.reduce(function (chain, row) {
          return chain.then(function () {
            return postFn(row.trackId, row.position_seconds).then(function (ok) {
              if (ok) return removeFromProgressQueue(row.trackId);
            });
          });
        }, Promise.resolve());
      });
    },

    formatBytes: formatBytes
  };

  global.FankOffline = FankOffline;
})(window);
