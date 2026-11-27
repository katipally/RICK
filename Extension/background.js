const HOST = 'com.katipally.rick.browser';
const GROUP = 'Rick';
const LOAD_LIMIT = 15000;
const RESULT_LIMIT = 4 << 20;
let port = null;
let fresh = null;

const sleep = ms => new Promise(r => setTimeout(r, ms));
const label = id => 't' + id;
const idOf = text => { const m = /^t(\d+)$/.exec(String(text).trim()); if (!m) throw new Error('Use a tab id such as t2 from tabs.'); return +m[1]; };
const clean = (s, n = 120) => { s = (s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n) + '...' : s; };
const safeURL = u => { try { const x = new URL(u); return x.protocol.startsWith('http') ? x.origin + x.pathname + (x.search ? '?...' : '') : clean(u, 100); } catch (e) { return clean(u, 100); } };

async function browserKey() {
  const brands = (navigator.userAgentData?.brands || []).map(b => b.brand);
  if (await navigator.brave?.isBrave?.()) return 'brave';
  if (brands.includes('Microsoft Edge')) return 'edge';
  return brands.includes('Google Chrome') ? 'chrome' : 'chromium';
}

async function connect() {
  if (port) return;
  const p = chrome.runtime.connectNative(HOST);
  port = p;
  p.onMessage.addListener(handle);
  p.onDisconnect.addListener(() => { void chrome.runtime.lastError; if (port === p) port = null; });
  p.postMessage({ type: 'hello', browser: await browserKey(), version: 1 });
}

async function handle(message) {
  let reply;
  try {
    const result = await ops[message.op]?.(message);
    if (result === undefined) throw new Error('Unknown request ' + message.op);
    reply = { id: message.id, ok: true, result };
    if (JSON.stringify(reply).length > RESULT_LIMIT) reply = { id: message.id, ok: false, error: 'The page is too large to send.' };
  } catch (e) {
    reply = { id: message.id, ok: false, error: e.message || String(e) };
  }
  port?.postMessage(reply);
}

async function groupId() { const [g] = await chrome.tabGroups.query({ title: GROUP }); return g?.id; }

async function adopt(tabId) {
  const existing = await groupId();
  const id = await chrome.tabs.group(existing ? { tabIds: tabId, groupId: existing } : { tabIds: tabId });
  if (!existing) await chrome.tabGroups.update(id, { title: GROUP, color: 'purple' });
}

async function groupTabs() {
  const g = await groupId();
  return g ? chrome.tabs.query({ groupId: g }) : [];
}

async function current() {
  const { tab } = await chrome.storage.session.get('tab');
  const tabs = await groupTabs();
  return tabs.find(t => t.id === tab) || null;
}

const setCurrent = id => chrome.storage.session.set({ tab: id });

async function inGroup(text) {
  const id = idOf(text), tab = (await groupTabs()).find(t => t.id === id);
  if (!tab) throw new Error('That tab is not in the Rick group. Use tabs to see the ones Rick may use.');
  return tab;
}

async function target() {
  const tab = await current();
  if (!tab) throw new Error('No tab is open. Use open with a web address.');
  return tab;
}

async function pageState(id, notes = []) {
  const tab = await chrome.tabs.get(id);
  if (tab.status === 'loading') notes = [...notes, 'The page is still loading.'];
  return { tab: label(id), title: clean(tab.title), url: safeURL(tab.url || tab.pendingUrl || ''), notes };
}

function loaded(id) {
  return new Promise(resolve => {
    const done = () => { chrome.tabs.onUpdated.removeListener(on); clearTimeout(timer); resolve(); };
    const on = (tabId, info) => { if (tabId === id && info.status === 'complete') done(); };
    const timer = setTimeout(done, LOAD_LIMIT);
    chrome.tabs.onUpdated.addListener(on);
  });
}

async function settle(id) {
  await sleep(300);
  const end = Date.now() + LOAD_LIMIT;
  while (Date.now() < end && (await chrome.tabs.get(id)).status === 'loading') await sleep(100);
}

async function access(tab) {
  const url = new URL(tab.url || tab.pendingUrl || 'about:blank');
  if (!url.protocol.startsWith('http')) throw new Error('This tab is not a web page Rick can read.');
  const pattern = url.protocol + '//' + url.hostname + '/*';
  if (await chrome.permissions.contains({ origins: [pattern] })) return;
  await chrome.storage.session.set({ asked: pattern });
  await chrome.action.setBadgeText({ text: '!' });
  throw new Error(`Rick needs your OK to work on ${url.hostname}. Click the Rick icon in the browser toolbar to allow it, then try again.`);
}

async function inPage(tab, method, ...args) {
  await access(tab);
  await chrome.scripting.executeScript({ target: { tabId: tab.id }, files: ['content.js'] });
  const [out] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: (m, a) => globalThis.__rick.call(m, a), args: [method, args] });
  return out.result;
}

const ref = m => +m.ref;
const stale = () => new Error('That ref is out of date. Read the page again for fresh refs.');

async function acted(tab, notes = []) {
  await settle(tab.id);
  if (fresh && Date.now() - fresh.at < 3000 && (await groupTabs()).some(t => t.id === fresh.id)) {
    const opened = fresh.id;
    fresh = null;
    await setCurrent(opened);
    return pageState(opened, [...notes, `A new tab opened; now on ${label(opened)}.`]);
  }
  return pageState(tab.id, notes);
}

const currentId = async () => (await chrome.storage.session.get('tab')).tab;

const ops = {
  async open({ url, newTab }) {
    if (!/^https?:\/\//i.test(url)) throw new Error('Only http and https addresses are allowed.');
    const cur = await current();
    let tab;
    if (newTab || !cur) {
      tab = await chrome.tabs.create({ url, active: false });
      await adopt(tab.id);
    } else {
      const wait = loaded(cur.id);
      tab = await chrome.tabs.update(cur.id, { url });
      await wait;
    }
    await setCurrent(tab.id);
    if (newTab || !cur) await loaded(tab.id);
    return pageState(tab.id);
  },
  async blank() {
    const tab = await target();
    await chrome.tabs.update(tab.id, { url: 'about:blank' });
    return { result: 'Cleared.' };
  },
  async snapshot() {
    const tab = await target();
    const page = await inPage(tab, 'inspect');
    return { ...(await pageState(tab.id)), lines: page.lines, cut: page.cut, handoff: page.handoff };
  },
  async element(m) { const info = await inPage(await target(), 'info', ref(m)); if (!info) throw stale(); return info; },
  async click(m) {
    const tab = await target();
    if (!(await inPage(tab, 'press', ref(m)))) throw stale();
    return acted(tab);
  },
  async type(m) {
    const tab = await target();
    if (!(await inPage(tab, 'type', ref(m), m.text, !!m.submit))) throw stale();
    return acted(tab);
  },
  async select(m) {
    const tab = await target();
    const picked = await inPage(tab, 'choose', ref(m), m.option);
    if (picked === null) throw stale();
    if (picked === '') throw new Error('No option matches that. Read the page for the options.');
    return acted(tab, ['Chose "' + picked + '".']);
  },
  async scroll(m) { const tab = await target(); return { result: 'Scrolled ' + m.direction + ' to ' + await inPage(tab, 'scroll', m.direction) + '.' }; },
  async wait(m) {
    const tab = await target();
    const end = Date.now() + Math.min(Math.max(m.seconds || 0, 0), 15) * 1000;
    let found = false;
    if (m.text) { do { found = await inPage(tab, 'hasText', m.text); if (found) break; await sleep(250); } while (Date.now() < end); } else await sleep(Math.max(end - Date.now(), 0));
    return { found, ...(await pageState(tab.id)) };
  },
  async tabs() {
    const cur = await currentId();
    return (await groupTabs()).map(t => ({ id: label(t.id), title: clean(t.title), url: safeURL(t.url || ''), current: t.id === cur }));
  },
  async switchTab({ tab }) { const t = await inGroup(tab); await setCurrent(t.id); return pageState(t.id); },
  async closeTab({ tab }) { const t = await inGroup(tab); await chrome.tabs.remove(t.id); return {}; },
  async close() { const tabs = await groupTabs(); if (tabs.length) await chrome.tabs.remove(tabs.map(t => t.id)); await chrome.storage.session.remove('tab'); return {}; }
};

chrome.tabs.onCreated.addListener(async tab => {
  const parent = tab.openerTabId, g = await groupId();
  if (!parent || !g || (await chrome.tabs.get(parent).catch(() => null))?.groupId !== g) return;
  await adopt(tab.id);
  fresh = { id: tab.id, at: Date.now() };
});

chrome.action.onClicked.addListener(async () => {
  const { asked } = await chrome.storage.session.get('asked');
  if (asked && await chrome.permissions.request({ origins: [asked] })) { await chrome.storage.session.remove('asked'); await chrome.action.setBadgeText({ text: '' }); }
});

chrome.alarms.create('link', { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();
