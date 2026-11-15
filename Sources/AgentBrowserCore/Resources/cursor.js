(() => {
  if (globalThis.__mimpliAgentPointer?.document === document) return;
  const host = document.createElement('mimpli-agent-pointer');
  host.setAttribute('aria-hidden', 'true');
  for (const [property, value] of Object.entries({all: 'initial', position: 'fixed', left: '0', top: '0', width: '0', height: '0', overflow: 'visible', 'pointer-events': 'none', 'z-index': '2147483647', opacity: '0'})) host.style.setProperty(property, value, 'important');
  const shadow = host.attachShadow({mode: 'closed'});
  const style = document.createElement('style');
  style.textContent = `
    * { pointer-events: none !important; }
    .position { position:absolute; top:0; left:0; transition:transform 100ms ease-out; }
    svg { position:absolute; top:0; left:0; width:26px; height:34px; overflow:visible; filter:drop-shadow(0 1px 2px #0008); }
    .ring { position:absolute; top:-14px; left:-14px; width:28px; height:28px; box-sizing:border-box; border:2px solid #8b5cf6; border-radius:50%; background:#8b5cf629; }
    @media (prefers-reduced-motion:reduce) { .position { transition:none; } }
  `;
  const position = document.createElement('div'); position.className = 'position';
  const ring = document.createElement('div'); ring.className = 'ring';
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg'); svg.setAttribute('viewBox', '0 0 26 34');
  const arrow = document.createElementNS(svg.namespaceURI, 'path');
  for (const [name, value] of Object.entries({d: 'M1 1L1 24L7 18L13 30L18 27L12 16L23 16Z', fill: '#7c3aed', stroke: 'white', 'stroke-width': '1.6', 'stroke-linejoin': 'round'})) arrow.setAttribute(name, value);
  svg.append(arrow); position.append(ring, svg); shadow.append(style, position);
  let expiry, pulse, visible = false, target, agentEvents = new Set();
  function hide() {
    clearTimeout(expiry); pulse?.cancel(); visible = false; agentEvents.clear();
    host.style.setProperty('opacity', '0', 'important');
  }
  // Human input immediately clears the marker. No polling or animation loop.
  for (const event of ['pointermove', 'pointerdown', 'keydown', 'wheel']) document.addEventListener(event, input => {
    if (!input.isTrusted) return;
    // CDP's own input is trusted too. Ignore only its expected move/press at
    // this click point; any human movement elsewhere clears the marker.
    if (agentEvents.has(event) && Math.abs(input.clientX - target.x) < 1 && Math.abs(input.clientY - target.y) < 1) { agentEvents.delete(event); return; }
    hide();
  }, {capture: true, passive: true});
  document.addEventListener('scroll', hide, {capture: true, passive: true});
  globalThis.__mimpliAgentPointer = {
    document,
    show(x, y) {
      if (!Number.isFinite(x) || !Number.isFinite(y)) return false;
      if (!host.isConnected) document.documentElement.append(host);
      clearTimeout(expiry); pulse?.cancel();
      // Do not animate the first appearance from the viewport's top-left corner.
      position.style.transitionDuration = visible ? '' : '0ms';
      position.style.transform = `translate3d(${x}px,${y}px,0)`;
      host.style.setProperty('opacity', '1', 'important'); visible = true;
      target = {x, y}; agentEvents = new Set(['pointermove', 'pointerdown']);
      if (!matchMedia('(prefers-reduced-motion: reduce)').matches) {
        pulse = ring.animate([{transform: 'scale(.45)', opacity: 1}, {transform: 'scale(1.5)', opacity: 0}], {duration: 650, delay: 110, fill: 'forwards'});
      }
      expiry = setTimeout(hide, 1800);
      return !document.hidden;
    },
    hide
  };
})();
