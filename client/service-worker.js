const CACHE_NAME = "nrc-terminal-20261227codec1";

const APP_SHELL = [
  "./",
  "./index.html",
  "./favicon.png",
  "./favicon.png?v=20261013fold1",
  "./favicon.ico?v=20261013fold1",
  "./icons/icon-192.png",
  "./icons/icon-512.png",
  "./icons/apple-touch-icon.png",
  "./icons/apple-touch-icon.png?v=20261013fold1",
  "./manifest.webmanifest",
  "./css/main.css?v=20261216monnotes1",
  "./css/foundation.css?v=20261124ticketstatus2",
  "./css/workspace.css?v=20261209projecticon1",
  "./css/entities.css?v=20261209projectstatus1",
  "./css/ledger.css?v=20261118reminderactions1",
  "./css/mobile-tasks.css?v=20261126slicegroups1",
  "./css/mobile.css?v=20261210projectdialog1",
  "./css/custom-select.css?v=20261019compact1",
  "./css/voice.css?v=20261105voice12",
  "./css/reviews.css?v=20261126guestlinks2",
  "./dialog.js?v=20261125datetime1",
  "./portal.js?v=20261116pickers1",
  "./custom-picker.js?v=20261125pickerhover1",
  "./custom-select.js?v=20261125pickerhover1",
  "./attachments.js?v=20261223recovery1",
  "./protocol-js/opcodes.js?v=20261223operation1",
  "./protocol-js/protocol.js?v=20261211codec1",
  "./protocol-js/retained-messages.js?v=20261211codec1",
  "./protocol-js/chat-requests.js?v=20261211codec1",
  "./protocol-js/task-requests.js?v=20261223create1",
  "./protocol-js/asset-requests.js?v=20261211codec3",
  "./protocol-js/graph-requests.js?v=20261211codec1",
  "./protocol-js/transaction-requests.js?v=20261224guard1",
  "./protocol-js/workspace-requests.js?v=20261211codec2",
  "./protocol-js/frames.js?v=20261224guard2",
  "./db-retry.js?v=20261225scope1",
  "./assets.js?v=20261227codec1",
  "./transactions.js?v=20261224guard1",
  "./edges.js?v=20261224guard1",
  "./files.js?v=20261225scope1",
  "./links-ui.js?v=20261216monnotes1",
  "./inspector.js?v=20261212escape1",
  "./view-manager.js?v=20261208projects1",
  "./list-navigation.js?v=20260805b",
  "./virtual-list.js?v=20260908a",
  "./loading-indicator.js?v=20261013loading1",
  "./page-loader.js?v=20261013loading1",
  "./task-state.js?v=20261124personlabels1",
  "./query-controller.js?v=20260914workspace1",
  "./workspace-search.js?v=20261018inspectors5",
  "./task-search.js?v=20260917taskscroll1",
  "./detail-ui.js?v=20261224guard2",
  "./column-resize.js?v=20261028fit2",
  "./record-activity.js?v=20261210cache2",
  "./tasks.js?v=20261224guard4",
  "./attention.js?v=20261210cache2",
  "./calendar.js?v=20261211codec1",
  "./appointments.js?v=20261224guard3",
  "./appointment-notify.js?v=20261211codec1",
  "./reminder-notify.js?v=20260923attention7",
  "./task-query.js?v=20261211codec1",
  "./slices.js?v=20261224guard3",
  "./overview.js?v=20261211codec1",
  "./chronicle.js?v=20261211codec1",
  "./history.js?v=20261211codec1",
  "./note-html.js?v=20261007fragments1",
  "./notes.js?v=20261224guard2",
  "./task-references.js?v=20260914workspace1",
  "./personal-memory.js?v=20261108memory9",
  "./ai.js?v=20261108memory9",
  "./voice.js?v=20261130approval1",
  "./chat.js?v=20261020composer1",
  "./app.js?v=20261225scope1",
  "./monitoring.js?v=20261216monnotes1",
  "./calls.js?v=20261124personlabels1",
  "./newsletter.js?v=20261022cancel1",
  "./customers.js?v=20261124personlabels1",
  "./tickets.js?v=20261209projectinline1",
  "./reviews.js?v=20261211codec1",
  "./customer-projects.js?v=20261211codec1",
  "./mobile-shell.js?v=20261019registers1",
  "./latency-worker.js",
];

const EXTERNAL_SHELL = [
  "https://fonts.googleapis.com/css2?family=Inter:opsz,wght@14..32,100..900&family=IBM+Plex+Mono:wght@400;500;700&display=swap",
  "https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css",
  "https://cdn.jsdelivr.net/npm/marked@16.1.1/lib/marked.umd.js",
  "https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.js",
  "https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/contrib/auto-render.min.js",
  "https://cdn.jsdelivr.net/npm/dompurify@3/dist/purify.min.js",
  "https://cdn.jsdelivr.net/npm/@oneidentity/zstd-js@1.0.3/asm/index.umd.js",
  "https://cdn.jsdelivr.net/npm/fzstd@0.1.1/umd/index.js",
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then(async (cache) => {
      await cache.addAll(APP_SHELL);
      // These CDNs support CORS. Cache.add rejects opaque responses; requiring
      // successful fetches also keeps the previous worker if a CDN is unavailable.
      await Promise.all(
        EXTERNAL_SHELL.map((url) => cache.add(new Request(url, { mode: "cors" }))),
      );
    }),
  );
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((names) =>
        Promise.all(
          names
            .filter(
              (name) =>
                name.startsWith("nrc-terminal-") && name !== CACHE_NAME,
            )
            .map((name) => caches.delete(name)),
        ),
      )
      .then(() => self.clients.claim()),
  );
});

self.addEventListener("fetch", (event) => {
  if (event.request.method !== "GET") return;

  const url = new URL(event.request.url);

  if (event.request.mode === "navigate") {
    event.respondWith(
      fetch(event.request).catch(() =>
        caches.open(CACHE_NAME).then((cache) => cache.match("./index.html")),
      ),
    );
    return;
  }

  const isAppShellRequest =
    url.origin === self.location.origin &&
    APP_SHELL.some(
      (path) => new URL(path, self.registration.scope).href === url.href,
    );
  const isExternalShellRequest =
    EXTERNAL_SHELL.includes(url.href) || url.hostname === "fonts.gstatic.com";

  if (!isAppShellRequest && !isExternalShellRequest) return;

  event.respondWith(
    caches.open(CACHE_NAME).then(async (cache) => {
      const cached = await cache.match(event.request);
      if (cached) return cached;

      return fetch(event.request).then((response) => {
        if (response.ok || response.type === "opaque") {
          // Keep this handle: reopening by name after activation cleanup can
          // recreate an obsolete cache while a previous worker finishes a fetch.
          event.waitUntil(cache.put(event.request, response.clone()));
        }
        return response;
      });
    }),
  );
});
