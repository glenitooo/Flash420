/* Flash420 — service worker : fonctionne hors-ligne (page + KaTeX) */
const PREFIX = "flash420-", VERSION = PREFIX + "v32";
const KATEX = "https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/";
const FONTS = ["AMS-Regular","Main-Regular","Main-Bold","Main-Italic","Main-BoldItalic","Math-Italic","Math-BoldItalic",
  "Size1-Regular","Size2-Regular","Size3-Regular","Size4-Regular","Caligraphic-Regular","Caligraphic-Bold",
  "Fraktur-Regular","SansSerif-Regular","Script-Regular","Typewriter-Regular"].map(n => `${KATEX}fonts/KaTeX_${n}.woff2`);
const CORE = ["./", "./index.html", "./courbes.html", "./manifest.webmanifest", "./icon-192.png", "./icon-512.png", "./icon-180.png"];
const REMOTE = [KATEX + "katex.min.css", KATEX + "katex.min.js", KATEX + "contrib/auto-render.min.js", ...FONTS];

self.addEventListener("install", (event) => {
  event.waitUntil((async () => {
    const cache = await caches.open(VERSION);
    await Promise.all(CORE.map(u => cache.add(new Request(u, { cache: "reload" })).catch(() => {}))); // un fichier manquant ne bloque plus les autres
    await Promise.all(REMOTE.map(u => fetch(u, { mode: "cors" }).then(r => r.ok && cache.put(u, r)).catch(() => {})));
    self.skipWaiting();
  })());
});

self.addEventListener("activate", (event) => {
  event.waitUntil((async () => {
    const keys = await caches.keys();
    // seulement les anciennes versions de Flash420 : le cache de Stats420 n'est plus effacé
    await Promise.all(keys.filter(k => k.startsWith(PREFIX) && k !== VERSION).map(k => caches.delete(k)));
    await self.clients.claim();
  })());
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  const sameOrigin = url.origin === self.location.origin;
  const isKatex = url.href.startsWith(KATEX);
  if (!sameOrigin && !isKatex) return; // GoatCounter etc. : réseau uniquement

  if (sameOrigin && (req.mode === "navigate" || url.pathname.endsWith(".html"))) {
    // Page : réseau d'abord (toujours la dernière version), cache en secours hors-ligne
    event.respondWith((async () => {
      try {
        const fresh = await fetch(req);
        const cache = await caches.open(VERSION);
        if (fresh.ok) cache.put(req, fresh.clone());
        return fresh;
      } catch (e) {
        return (await caches.match(req)) || (await caches.match("./index.html")) || Response.error();
      }
    })());
    return;
  }
  // Le reste : cache d'abord, puis réseau (et mise en cache)
  event.respondWith((async () => {
    const hit = await caches.match(req);
    if (hit) return hit;
    try {
      const res = await fetch(req);
      if (res && res.ok) (await caches.open(VERSION)).put(req, res.clone());
      return res;
    } catch (e) { return Response.error(); }
  })());
});
