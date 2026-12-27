/**
 * Pinpoint Web Bridge: adds console errors, failed fetches and React component names to your Pinpoint pins.
 *
 * Load it before your app, as a <script> or with `import './pinpoint-bridge.js'` from client code.
 *   - On localhost it is always on.
 *   - Anywhere else it does nothing until you open the site once with ?pinpoint=1 (?pinpoint=0 turns it off), so your
 *     visitors never see Chrome's permission prompt for reaching this device. Allow it when Chrome asks you.
 *
 * It sends only to the Pinpoint app on this computer, which listens only during a session. It never reads request
 * headers, cookies, request bodies, or anything typed into a field.
 */
(() => {
  if (typeof window === 'undefined' || window.__pinpointBridge || !isEnabled()) return;
  window.__pinpointBridge = true;

  const ENDPOINT = 'http://127.0.0.1:47892/event';
  const nativeFetch = window.fetch;
  let connected = false, sending = false, retryAt = 0, retryDelay = 2000, queue = [];

  function isEnabled() {
    if (/^(localhost|127\.0\.0\.1|\[::1\]|.+\.localhost)$/.test(location.hostname)) return true;
    try {
      const choice = new URLSearchParams(location.search).get('pinpoint');
      if (choice) localStorage.setItem('pinpoint', choice);
      return localStorage.getItem('pinpoint') === '1';
    } catch { return false; }
  }

  // Browsers log every refused connection, so while Pinpoint isn't recording this tries rarely instead of every time.
  function send(event) {
    if (Date.now() < retryAt) return;
    queue = [...queue.slice(-19), { ...event, url: location.origin + location.pathname }];
    if (connected || !sending) flush();
  }

  function flush() {
    const events = queue.splice(0, connected ? queue.length : 1);
    sending = events.length > 0;
    for (const event of events) {
      nativeFetch.call(window, ENDPOINT, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(event),
        credentials: 'omit', referrerPolicy: 'no-referrer',
      }).then(
        () => { connected = true; retryDelay = 2000; flush(); },
        () => {
          connected = sending = false;
          queue = [];
          if (Date.now() < retryAt) return;
          retryAt = Date.now() + retryDelay;
          retryDelay = Math.min(retryDelay * 2, 30000);
        },
      );
    }
  }

  // Cut between words, so half a secret never gets past Pinpoint's redaction.
  const clip = (text, max) => text.length > max ? text.slice(0, max).replace(/[^\s,;&]*$/, '') + '…' : text;

  function describe(value) {
    if (value instanceof Error) {
      const stack = value.stack || '';
      return (stack.includes(value.message) ? stack : `${value}\n${stack}`).split('\n').slice(0, 4).join('\n');
    }
    if (typeof value !== 'object' || value === null) return String(value);
    try { return JSON.stringify(value); } catch { return String(value); }
  }

  function reportError(...args) {
    if (Date.now() < retryAt) return;
    try {
      if (typeof args[0] === 'string') args[0] = args[0].replace(/%[sdifoOc]/g, (m) => args.length > 1 ? describe(args.splice(1, 1)[0]) : m);
      send({ type: 'console', message: clip(args.map(describe).join(' '), 1000) });
    } catch { /* Reporting must never break the page. */ }
  }

  const nativeError = console.error;
  console.error = function (...args) { nativeError.apply(this, args); reportError(...args); };
  window.addEventListener('error', (e) => reportError(e.error ?? `${e.message} (${e.filename}:${e.lineno})`));
  window.addEventListener('unhandledrejection', (e) => reportError('Unhandled rejection:', e.reason));

  async function reportRequest([input, init], response, error) {
    if (Date.now() < retryAt) return;
    try {
      const request = input instanceof Request ? input : null;
      let snippet = error ? describe(error).split('\n')[0] : '';
      const reader = response?.clone().body?.getReader();
      if (reader) {
        const { value } = await reader.read();
        reader.cancel().catch(() => {});
        snippet = new TextDecoder().decode(value);
      }
      send({
        type: 'request', method: String(init?.method ?? request?.method ?? 'GET'),
        requestURL: new URL(request?.url ?? input, document.baseURI).href,
        status: response?.status, snippet: clip(snippet, 300),
      });
    } catch { /* Same. */ }
  }

  window.fetch = function (...args) {
    return nativeFetch.apply(this ?? window, args).then(
      (response) => { if (response.status >= 400) reportRequest(args, response); return response; },
      (error) => { if (error?.name !== 'AbortError') reportRequest(args, null, error); throw error; },
    );
  };

  // The nearest component with a readable name; minified builds shorten most of them to a letter or two.
  function componentName(element) {
    const key = Object.keys(element).find((k) => /^__react(Fiber|InternalInstance)\$/.test(k));
    for (let fiber = element[key], depth = 0; fiber && depth < 40; fiber = fiber.return, depth++) {
      const type = fiber.type?.render ?? fiber.type?.type ?? fiber.type;
      const name = fiber.type?.displayName || type?.displayName || type?.name;
      if (typeof name === 'string' && /^[A-Z]\w{2,}/.test(name)) return name;
    }
  }

  // Tag plus id, test id or class. Never text or values.
  function selector(element) {
    const tag = element.localName;
    if (/^[A-Za-z][\w-]*$/.test(element.id)) return `${tag}#${element.id}`;
    const testID = element.getAttribute('data-testid');
    if (testID) return `${tag}[data-testid=${testID}]`;
    return [tag, ...[...element.classList].filter((c) => /^[A-Za-z][\w-]*$/.test(c)).slice(0, 2)].join('.');
  }

  window.addEventListener('pointerdown', (e) => {
    try {
      const hit = e.composedPath()[0];
      if (Date.now() < retryAt || !(hit instanceof Element)) return;
      const element = hit.closest('button, a, input, select, textarea, [role], [data-testid]') ?? hit;
      send({ type: 'element', component: componentName(element), selector: selector(element) });
    } catch { /* Same. */ }
  }, { capture: true, passive: true });
})();
