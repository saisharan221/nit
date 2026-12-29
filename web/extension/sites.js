export const DEFAULT_PORT = 47892;

/** The permission that covers a page's whole host, or null if it isn't a web page. */
export function siteOf(url) {
  const { protocol, hostname } = URL.canParse(url) ? new URL(url) : {};
  return protocol === 'http:' || protocol === 'https:' ? `${protocol}//${hostname}/*` : null;
}

/** Where the manifest already loads the bridge. */
export const isLocalhost = (url) => /^http:\/\/(localhost|127\.0\.0\.1|.+\.localhost)\/\*$/.test(siteOf(url) ?? '');

/** The single sites you allowed. Chrome's own list is the only record, so what is enabled and allowed can't differ. */
export async function enabledSites() {
  const always = chrome.runtime.getManifest().host_permissions;
  const { origins = [] } = await chrome.permissions.getAll();
  return origins.filter((origin) => !always.includes(origin) && /^https?:\/\/[^/*]+\/\*$/.test(origin));
}

export async function savedPort() {
  return (await chrome.storage.local.get({ port: DEFAULT_PORT })).port;
}
