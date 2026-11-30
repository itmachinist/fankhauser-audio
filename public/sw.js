/**
 * Fankhauser Audio - service worker (app shell only).
 * Audio files are stored in IndexedDB by offline.js, not here.
 */
var SHELL_CACHE = 'fankhauser-shell-v32';
var SHELL_URLS = [
  '/',
  '/index.html',
  '/offline.js',
  '/manifest.json'
];

self.addEventListener('install', function (event) {
  event.waitUntil(
    caches.open(SHELL_CACHE).then(function (cache) {
      return cache.addAll(SHELL_URLS);
    }).then(function () { return self.skipWaiting(); })
  );
});

self.addEventListener('activate', function (event) {
  event.waitUntil(
    caches.keys().then(function (keys) {
      return Promise.all(keys.map(function (key) {
        if (key !== SHELL_CACHE) return caches.delete(key);
      }));
    }).then(function () { return self.clients.claim(); })
  );
});

self.addEventListener('fetch', function (event) {
  if (event.request.method !== 'GET') return;

  var url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;

  // version.json: always network-first so deploy updates are visible immediately
  if (url.pathname === '/version.json') {
    event.respondWith(
      fetch(event.request, { cache: 'no-store' }).catch(function () {
        return caches.match(event.request);
      })
    );
    return;
  }

  // App shell: network-first so player/UI updates reach phones without hard refresh
  if (url.pathname === '/' || url.pathname === '/index.html' || url.pathname === '/offline.js' || url.pathname === '/manifest.json') {
    event.respondWith(
      fetch(event.request).then(function (res) {
        var copy = res.clone();
        caches.open(SHELL_CACHE).then(function (cache) { cache.put(event.request, copy); });
        return res;
      }).catch(function () {
        return caches.match(event.request);
      })
    );
    return;
  }

  // Cover images for downloaded books: cache-first when previously fetched
  if (url.pathname.indexOf('/uploads/covers/') === 0) {
    event.respondWith(
      caches.match(event.request).then(function (cached) {
        return cached || fetch(event.request);
      })
    );
  }
});
