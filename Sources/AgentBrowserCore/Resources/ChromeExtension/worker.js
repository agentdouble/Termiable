// This private extension only manages the dedicated agent profile. No content
// scripts, external messages, host permissions or network endpoint are exposed.
let serial = Promise.resolve();
const colors = ['blue', 'green', 'purple', 'orange', 'cyan', 'pink', 'yellow', 'red'];
async function state() { return (await chrome.storage.session.get('termish')).termish || {owners: {}, groups: {}, window: null}; }
async function save(value) { await chrome.storage.session.set({termish: value}); }
function ordered(work) { const next = serial.then(work); serial = next.catch(() => {}); return next; }

globalThis.termish = {
  open(session, label, url) { return ordered(async () => {
    const s = await state();
    if (Object.values(s.owners).filter(owner => owner === session).length >= 32) throw Error('Close some agent tabs before opening more.');
    let window;
    if (s.window !== null) { try { window = await chrome.windows.get(s.window); } catch {} }
    let tab;
    if (window) tab = await chrome.tabs.create({windowId: window.id, active: false, url});
    else {
      window = await chrome.windows.create({focused: false, url, type: 'normal'});
      s.window = window.id;
      tab = (await chrome.tabs.query({windowId: window.id}))[0];
    }
    s.owners[tab.id] = session;
    let group = s.groups[session];
    if (group !== undefined) { try { await chrome.tabGroups.get(group); } catch { group = undefined; } }
    group = await chrome.tabs.group({tabIds: [tab.id], ...(group === undefined ? {} : {groupId: group})});
    s.groups[session] = group;
    await chrome.tabGroups.update(group, {title: label.slice(0, 80), color: colors[Object.keys(s.groups).indexOf(session) % colors.length]});
    await save(s);
    return tab.id;
  }); },
  async list(session) {
    await serial;
    const s = await state();
    const targets = await chrome.debugger.getTargets();
    const tabs = await chrome.tabs.query({});
    return tabs.filter(t => s.owners[t.id] === session).map(t => ({
      id: targets.find(x => x.tabId === t.id && x.type === 'page')?.id,
      tabId: t.id, title: t.title || '', url: t.url || t.pendingUrl || '', windowId: t.windowId
    })).filter(t => t.id);
  },
  async show(session) {
    const tabs = await this.list(session);
    if (!tabs.length) return false;
    await chrome.tabs.update(tabs[0].tabId, {active: true});
    await chrome.windows.update(tabs[0].windowId, {focused: true});
    return true;
  },
  async activate(session, target) {
    const tabs = await this.list(session);
    const tab = tabs.find(t => t.id === target);
    if (!tab) throw Error('This tab does not belong to this agent.');
    // Selecting a tab is distinct from focusing its browser window.
    await chrome.tabs.update(tab.tabId, {active: true});
    return true;
  }
};

chrome.tabs.onCreated.addListener(tab => {
  if (tab.openerTabId === undefined) return;
  ordered(async () => {
    const s = await state(), owner = s.owners[tab.openerTabId];
    if (!owner) return;
    s.owners[tab.id] = owner;
    await save(s);
    if (tab.windowId !== s.window) await chrome.tabs.move(tab.id, {windowId: s.window, index: -1});
    if (s.groups[owner] !== undefined) await chrome.tabs.group({tabIds: [tab.id], groupId: s.groups[owner]});
  }).catch(() => {});
});
chrome.tabs.onRemoved.addListener(id => { ordered(async () => { const s = await state(); delete s.owners[id]; await save(s); }).catch(() => {}); });
