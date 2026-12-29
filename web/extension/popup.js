import { DEFAULT_PORT, enabledSites, isLocalhost, savedPort, siteOf } from './sites.js';

const [local, toggle, note, port] = ['local', 'toggle', 'note', 'port'].map((id) => document.getElementById(id));
const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
const site = siteOf(tab?.url);
let isEnabled = false;

async function render() {
  isEnabled = (await enabledSites()).includes(site);
  local.hidden = !isLocalhost(tab?.url);
  toggle.hidden = !site || !local.hidden;
  toggle.className = isEnabled ? 'on' : '';
  if (site) toggle.textContent = `${isEnabled ? 'Disable' : 'Enable'} on ${new URL(tab.url).hostname}`;
  toggle.title = toggle.textContent;
  note.hidden = toggle.hidden ? !local.hidden : !isEnabled;
  note.textContent = site ? 'If Chrome asks, allow this site to reach apps on this device.' : 'Open a web page to enable';
}

toggle.addEventListener('click', async () => {
  // The service worker does the rest once Chrome has added or removed the permission.
  if (!isEnabled) {
    await chrome.permissions.request({ origins: [site] }).catch(console.warn);
  } else {
    // Pages that are already open stop at once. This needs the permission, so it comes first.
    const tabs = await chrome.tabs.query({ url: site });
    await Promise.allSettled(tabs.map(({ id }) => chrome.scripting.executeScript({
      target: { tabId: id }, world: 'MAIN', injectImmediately: true, func: () => { window.__rennBridgeForce = false; },
    })));
    await chrome.permissions.remove({ origins: [site] });
  }
  await render();
});

port.addEventListener('change', async () => {
  const value = Number(port.value || DEFAULT_PORT);
  if (Number.isInteger(value) && value >= 1 && value <= 65535) await chrome.storage.local.set({ port: value });
  port.value = await savedPort();
});

port.value = await savedPort();
await render();
