(() => {
  if (globalThis.__termishPopups) return;
  globalThis.__termishPopups = true;
  const open = value => {
    try { globalThis.__termishOpen(JSON.stringify({url: new URL(value || 'about:blank', document.baseURI).href})); } catch {}
  };
  // Automated popups are real tabs owned by the broker, without OS activation.
  // As with a popup blocker, no synchronous WindowProxy is returned. Sign-in
  // flows needing one should be completed by the user after Show Agent Browser.
  const originalOpen = window.open;
  globalThis.__termishManualBrowsing = false;
  window.open = function(url, target, features) {
    if (globalThis.__termishManualBrowsing) return originalOpen.call(this, url, target, features);
    const normTarget = String(target || '').toLowerCase();
    if (normTarget === '_self') {
      try { location.assign(new URL(url || 'about:blank', document.baseURI).href); } catch {}
      return window;
    }
    open(url); return null;
  };
  document.addEventListener('click', event => {
    if (globalThis.__termishManualBrowsing || event.defaultPrevented) return;
    const anchor = event.composedPath().find(el => el instanceof HTMLAnchorElement);
    const normTarget = anchor?.target?.toLowerCase() || '';
    if (!anchor || anchor.download || !anchor.href || !normTarget || ['_self', '_top', '_parent'].includes(normTarget)) return;
    event.preventDefault(); open(anchor.href);
  }, false);
})();
