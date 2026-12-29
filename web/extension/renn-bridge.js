/**
 * Renn Web Bridge: adds console errors, failed fetches and React component names to your Renn pins.
 *
 * Load it before your app, as a <script> or with `import './renn-bridge.js'` from client code.
 *   - On localhost it is always on.
 *   - Anywhere else it does nothing until you open the site once with ?renn=1 (?renn=0 turns it off), so your
 *     visitors never see Chrome's permission prompt for reaching this device. Allow it when Chrome asks you.
 *
 * Or install Renn's browser extension (web/extension), which loads this file for you. It can set two globals:
 * `__rennBridgeForce` turns the bridge on (true) or off (false) whatever the site, and `__rennBridgePort` is the port.
 *
 * It sends only to the Renn app on this computer, which listens only during a session. It never reads request
 * headers, cookies, request or response bodies, or anything typed into a field.
 */
(() => {
  if (typeof window === 'undefined' || window.__rennBridge || !isEnabled()) return;
  window.__rennBridge = true;

  const ENDPOINT = 'http://127.0.0.1:47892/event';
  // Read for every event: the extension can only set its port once the page has started loading.
  const endpoint = () => window.__rennBridgePort ? `http://127.0.0.1:${window.__rennBridgePort}/event` : ENDPOINT;
  const nativeFetch = window.fetch;
  let connected = false, sending = false, retryAt = 0, retryDelay = 2000, queue = [];

  function isEnabled() {
    if (window.__rennBridgeForce) return true;
    if (/^(localhost|127\.0\.0\.1|\[::1\]|.+\.localhost)$/.test(location.hostname)) return true;
    try {
      const choice = new URLSearchParams(location.search).get('renn');
      if (choice) localStorage.setItem('renn', choice);
      return localStorage.getItem('renn') === '1';
    } catch { return false; }
  }

  // Browsers log every refused connection, so while Renn isn't recording this tries rarely instead of every time.
  function send(event) {
    if (window.__rennBridgeForce === false || Date.now() < retryAt) return;
    queue = [...queue.slice(-19), { ...event, url: location.origin + location.pathname }];
    if (connected || !sending) flush();
  }

  function flush() {
    const events = queue.splice(0, connected ? queue.length : 1);
    sending = events.length > 0;
    for (const event of events) {
      nativeFetch.call(window, endpoint(), {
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

  // Cut between words, so half a secret never gets past Renn's redaction.
  const clip = (text, max) => text.length > max ? text.slice(0, max).replace(/[^\s,;&]*$/, '') + '…' : text;

  // Objects are never serialized: that would run the page's own getters and toJSON.
  function describe(value) {
    if (value instanceof Error) {
      const { name, message } = value;
      return `${typeof name === 'string' ? name : 'Error'}: ${typeof message === 'string' ? message : ''}`;
    }
    const isObject = (typeof value === 'object' && value !== null) || typeof value === 'function';
    return isObject ? '[Object]' : String(value);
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

  // A plain `method` option. One behind a getter is left alone, since fetch reads it too and it may only work once.
  function methodOption(init) {
    for (let object = init; object; object = Object.getPrototypeOf(object)) {
      const property = Object.getOwnPropertyDescriptor(object, 'method');
      if (!property) continue;
      if (typeof property.value === 'string') return property.value;
      return 'value' in property && property.value === undefined ? undefined : 'UNKNOWN';
    }
  }

  // Strings only, taken before the request starts, so nothing keeps the page's objects or reads them again later.
  function describeRequest(input, init) {
    try {
      const request = input instanceof Request ? input : null;
      const url = typeof input === 'string' ? input : input instanceof URL ? input.href : request ? request.url : '';
      return url && { url: new URL(url, document.baseURI).href, method: methodOption(init) ?? request?.method ?? 'GET' };
    } catch { return null; }
  }

  // Never touches the response body: cloning or reading it could stall or change what the page gets.
  function reportRequest(request, startedAt, status, reason) {
    if (!request) return;
    const durationMs = Math.round(performance.now() - startedAt);
    send({
      type: 'request', method: request.method, requestURL: request.url, status,
      snippet: clip([reason, `${durationMs} ms`].filter(Boolean).join(', '), 300),
    });
  }

  window.fetch = function (...args) {
    const request = describeRequest(args[0], args[1]);
    const startedAt = performance.now();
    return nativeFetch.apply(this ?? window, args).then(
      (response) => {
        try {
          if (response.status >= 400) reportRequest(request, startedAt, response.status, response.statusText);
        } catch { /* Same. */ }
        return response;
      },
      (error) => {
        try {
          // Anything else is a reason the page gave for aborting.
          if (error instanceof Error && error.name !== 'AbortError') {
            reportRequest(request, startedAt, undefined, describe(error));
          }
        } catch { /* Same. */ }
        throw error;
      },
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
