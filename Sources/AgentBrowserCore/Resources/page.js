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
  state.read = () => {
    state.nodes.clear(); state.version++;
    const elements = [];
    for (const el of roots(document)) {
      if (!visible(el) || !el.matches('a,button,input,select,textarea,summary,[role],[contenteditable=true],h1,h2,h3,iframe')) continue;
      if (elements.length >= 400) break;
      const ref = `r${state.prefix}_${state.version}_${elements.length + 1}`;
      state.nodes.set(ref, el);
      elements.push({ref, tag: el.tagName.toLowerCase(), role: el.getAttribute('role'), type: el.getAttribute('type'),
        name: clean(el.getAttribute('aria-label') || el.labels?.[0]?.innerText || el.innerText || el.getAttribute('placeholder') || el.getAttribute('title')),
        ...(el.type === 'password' ? {} : {value: clean(el.value)}),
        ...(el.href ? {href: el.href} : {}), ...(el.disabled ? {disabled: true} : {})});
    }
    return {title: document.title, url: location.href, readyState: document.readyState, text: (document.body?.innerText || '').slice(0, 18000), elements};
  };
  state.element = ref => {
    const el = state.nodes.get(ref);
    if (!el?.isConnected) throw Error('Element reference expired. Read the page again.');
    return el;
  };
  state.point = async ref => {
    const el = state.element(ref);
    if (el.type === 'file') throw Error('File chooser requires user interaction.');
    el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    const r = el.getBoundingClientRect();
    if (!r.width || !r.height) throw Error('Element is not visible. Read the page again.');
    return {x: r.x + r.width / 2, y: r.y + r.height / 2};
  };
  state.fill = (ref, value) => {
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
