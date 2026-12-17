(() => {
  if (globalThis.__termishPage?.document === document) return;
  const prefix = globalThis.crypto?.randomUUID?.().slice(0, 8) || Math.random().toString(36).slice(2, 10);
  const state = {document, nodes: new Map(), version: 0, prefix};
  const clean = value => String(value || '').replace(/\s+/g, ' ').trim().slice(0, 240);
  const visible = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== 'hidden'; };
  const roots = root => {
    const result = Array.from(root.querySelectorAll('*'));
    for (const el of [...result]) if (el.shadowRoot) result.push(...roots(el.shadowRoot));
    return result;
  };
  const sensitive = el => ['password', 'hidden', 'file'].includes((el.type || '').toLowerCase()) ||
    /password|passcode|passwd|one.time|otp|secret|token|verification|cvv|mot de passe|code de sécurité/i.test([el.name, el.id, el.autocomplete, el.getAttribute('aria-label')].join(' '));
  const label = el => clean(el.getAttribute('aria-label') || el.labels?.[0]?.innerText || ((['INPUT','TEXTAREA','SELECT'].includes(el.tagName) || el.isContentEditable) ? '' : el.innerText) || el.getAttribute('placeholder') || el.getAttribute('title'));
  const text = () => {
    const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
    const pieces = []; let node, count = 0;
    while ((node = walker.nextNode()) && count < 18000) {
      const el = node.parentElement;
      if (!el || el.closest('script,style,noscript,input,textarea,select,[contenteditable],[hidden],[aria-hidden="true"]') || !visible(el)) continue;
      const value = clean(node.textContent);
      if (value) { pieces.push(value); count += value.length + 1; }
    }
    return pieces.join('\n').slice(0, 18000);
  };
  state.read = () => {
    state.nodes.clear(); state.version++;
    const elements = [];
    let focused = document.activeElement;
    while (focused?.shadowRoot?.activeElement) focused = focused.shadowRoot.activeElement;
    for (const el of roots(document)) {
      if (!visible(el) || sensitive(el) || !el.matches('a,button,input,select,textarea,summary,[role],[contenteditable=true],h1,h2,h3,iframe')) continue;
      if (elements.length >= 400) break;
      const ref = `r${state.prefix}_${state.version}_${elements.length + 1}`;
      state.nodes.set(ref, el);
      elements.push({ref, tag: el.tagName.toLowerCase(), role: el.getAttribute('role'), type: el.getAttribute('type'),
        name: label(el),
        ...(el.href ? {href: el.href} : {}), ...(el.disabled ? {disabled: true} : {}),
        ...(el === focused ? {focused: true} : {})});
    }
    return {title: document.title, url: location.href, readyState: document.readyState, text: text(), elements};
  };
  state.element = ref => {
    const el = state.nodes.get(ref);
    if (!el?.isConnected) throw Error('Element reference expired. Read the page again.');
    if (sensitive(el)) throw Error('Sensitive field requires native sign-in.');
    return el;
  };
  state.target = ref => {
    const el = state.element(ref);
    return {label: label(el), fingerprint: JSON.stringify({ref, tag: el.tagName, type: el.type || '', href: el.href || '', label: label(el)})};
  };
  const expectedTarget = (ref, expected) => {
    if (expected && state.target(ref).fingerprint !== expected) throw Error('Target changed after approval.');
  };
  const waitForFrame = () => {
    if (document.hidden) return new Promise(resolve => setTimeout(resolve, 16));
    return new Promise(resolve => {
      let settled = false;
      const done = () => { if (!settled) { settled = true; resolve(); } };
      const timer = setTimeout(done, 100);
      requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(timer); done(); }));
    });
  };
  const deepElementFromPoint = (x, y) => {
    let hit = document.elementFromPoint(x, y);
    while (hit?.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  };
  state.point = async (ref, expected) => {
    expectedTarget(ref, expected);
    const el = state.element(ref);
    if (el.type === 'file') throw Error('File chooser requires user interaction.');
    el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
    await waitForFrame();
    expectedTarget(ref, expected);
    const r = el.getBoundingClientRect();
    if (!r.width || !r.height) throw Error('Element is not visible. Read the page again.');
    return {x: r.x + r.width / 2, y: r.y + r.height / 2};
  };
  state.verifyPoint = (ref, expected, x, y) => {
    expectedTarget(ref, expected);
    const el = state.element(ref), hit = deepElementFromPoint(x, y);
    return hit === el || el.contains(hit);
  };
  state.fill = (ref, value, expected) => {
    expectedTarget(ref, expected);
    const el = state.element(ref);
    if (el.disabled || el.readOnly) throw Error('This field cannot be edited.');
    el.focus({preventScroll: true});
    if (el.tagName === 'SELECT') { el.value = value; }
    else if (el.isContentEditable) el.textContent = value;
    else {
      const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      if (!['INPUT', 'TEXTAREA'].includes(el.tagName)) throw Error('Choose an input, textarea, select or editable element.');
      Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
    }
    el.dispatchEvent(new Event('input', {bubbles: true}));
    el.dispatchEvent(new Event('change', {bubbles: true}));
    return {filled: ref};
  };
  globalThis.__termishPage = state;
})();
