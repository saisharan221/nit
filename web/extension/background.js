import { DEFAULT_PORT, enabledSites, isLocalhost, savedPort, siteOf } from './sites.js';

const SCRIPT = {
  id: 'renn-sites', js: ['enable.js', 'renn-bridge.js'], runAt: 'document_start', world: 'MAIN',
};

// One at a time, or two quick changes could both try to register the script.
let syncing = Promise.resolve();
const sync = () => syncing = syncing.then(registerSites).catch(console.warn);

async function registerSites() {
  const matches = await enabledSites();
  const [registered] = await chrome.scripting.getRegisteredContentScripts({ ids: [SCRIPT.id] });
  if (matches.length === 0) {
    if (registered) await chrome.scripting.unregisterContentScripts({ ids: [SCRIPT.id] });
  } else if (registered) {
    await chrome.scripting.updateContentScripts([{ ...SCRIPT, matches }]);
  } else {
    await chrome.scripting.registerContentScripts([{ ...SCRIPT, matches }]);
  }
}

async function refresh(tab, portChanged = false) {
  // Chrome leaves out the address of any page this extension may not touch.
  const isEnabled = (await enabledSites()).includes(siteOf(tab.url));
  await chrome.action.setBadgeText({ tabId: tab.id, text: isEnabled ? 'ON' : '' });
  if (!isEnabled && !isLocalhost(tab.url)) return;
  const port = await savedPort();
  if (port === DEFAULT_PORT && !portChanged) return;
  await chrome.scripting.executeScript({
    target: { tabId: tab.id }, world: 'MAIN', injectImmediately: true, args: [port],
    func: (port) => { window.__rennBridgePort = port; },
  });
}

async function refreshAll(portChanged) {
  for (const tab of await chrome.tabs.query({})) refresh(tab, portChanged).catch(ignore);
}

// The tab closed or moved on meanwhile, or shows a page Chrome keeps extensions out of.
const ignore = () => {};

chrome.action.setBadgeBackgroundColor({ color: '#DC2D1D' });
chrome.action.setBadgeTextColor({ color: '#FFFFFF' });

// Chrome forgets registered scripts when the extension updates.
chrome.runtime.onInstalled.addListener(sync);
chrome.runtime.onStartup.addListener(sync);

// Here rather than in the popup, which Chrome may close while it asks for permission.
chrome.permissions.onAdded.addListener(async () => {
  await sync();
  const sites = await enabledSites();
  if (sites.length === 0) return;
  for (const tab of await chrome.tabs.query({ url: sites })) {
    chrome.scripting.executeScript({
      target: { tabId: tab.id }, world: 'MAIN', injectImmediately: true, files: SCRIPT.js,
    }).then(() => refresh(tab)).catch(ignore);
  }
});
chrome.permissions.onRemoved.addListener(async () => {
  await sync();
  await refreshAll(false);
});

chrome.storage.onChanged.addListener((changes) => { if (changes.port) refreshAll(true); });
chrome.tabs.onUpdated.addListener((_, change, tab) => { if (change.status) refresh(tab).catch(ignore); });
