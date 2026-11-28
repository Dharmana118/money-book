// Money Book: offline support and split notifications.
const CACHE = 'money-book-v4';
const CORE = ['./app.html', './index.html', './privacy.html', './manifest.webmanifest', './supabase.js', './icon-192.png', './icon-512.png', './maskable-512.png'];

self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(CORE)).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim())); });

self.addEventListener('fetch', e => {
  const req = e.request; if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin === location.origin) {
    if (url.pathname.includes('/api/')) return; // never cache the notification server
    e.respondWith(fetch(req).then(r => { if (r.ok) { const copy = r.clone(); caches.open(CACHE).then(c => c.put(req, copy)); } return r; })
      .catch(() => caches.match(req, { ignoreSearch: true }).then(r => r || caches.match('./app.html'))));
  } else if (url.hostname.endsWith('googleapis.com') || url.hostname.endsWith('gstatic.com')) {
    e.respondWith(caches.match(req).then(r => r || fetch(req).then(res => { const copy = res.clone(); caches.open(CACHE).then(c => c.put(req, copy)); return res; })));
  }
});

// A roommate added a split or a payment
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { title: 'Money Book', body: e.data ? e.data.text() : '' }; }
  e.waitUntil((async () => {
    await self.registration.showNotification(d.title || 'Money Book', {
      body: d.body || 'There’s a new split in your group.',
      icon: 'icon-192.png',
      badge: 'icon-192.png',
      tag: d.tag || 'money-book',
      data: { view: d.view || 'splits' }
    });
    const list = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    list.forEach(c => c.postMessage({ type: 'refresh-splits' }));
  })());
});

self.addEventListener('notificationclick', e => {
  e.notification.close();
  const target = new URL('app.html#' + ((e.notification.data && e.notification.data.view) || 'splits'), self.registration.scope).href;
  e.waitUntil((async () => {
    const list = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of list) {
      if (c.url.startsWith(self.registration.scope)) { await c.focus(); c.navigate ? c.navigate(target) : null; c.postMessage({ type: 'refresh-splits' }); return; }
    }
    await self.clients.openWindow(target);
  })());
});
