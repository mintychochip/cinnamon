// Shows on the page itself that cinnamon has the tab. Like page.js it runs
// in an isolated world. It hangs off <html> in a closed shadow root and
// takes no pointer events, so reads, name lookups and clicks never meet it.
// `state` is busy, idle, hide (for a screenshot) or off.
function cinnamonMark(state, label, x, y) {
  const LAPSE = 5000, SLOW = 5000;
  let mark = globalThis.cinnamonMarked;
  const remove = () => {
    clearInterval(mark?.timer);
    document.querySelectorAll('cinnamon-control').forEach(el => el.remove());
    globalThis.cinnamonMarked = undefined;
  };
  if (state === 'off') return remove();
  if (!mark?.host.isConnected) {
    // Frameworks taking over server-rendered HTML can trip on an extra
    // element, so a page gets to finish loading first, within reason.
    if (state === 'hide' || !document.documentElement || (document.readyState !== 'complete' && performance.now() < SLOW)) return;
    remove();
    const host = document.createElement('cinnamon-control');
    host.setAttribute('aria-hidden', 'true');
    const root = host.attachShadow({ mode: 'closed' });
    // A constructed sheet works under pages whose policy forbids <style>.
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(`
      :host { all: initial !important; position: fixed !important; inset: 0 !important; display: block !important;
        width: 100vw !important; height: 100vh !important; overflow: hidden !important; pointer-events: none !important; z-index: 2147483647 !important; }
      :host([hidden]) { display: none !important; }
      .edge, .glow { position: absolute; inset: 0; }
      .edge { box-shadow: inset 0 0 0 4px #b5541c; }
      .glow { box-shadow: inset 0 0 36px 4px #e07a35; opacity: 0; transition: opacity .3s; }
      .pill { position: absolute; top: 0; left: 50%; transform: translateX(-50%); box-sizing: border-box; max-width: 90%;
        padding: 7px 16px 8px; border-radius: 0 0 10px 10px; background: #b5541c; color: #fff;
        font: 600 13px/18px system-ui, sans-serif; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
      .busy .glow { opacity: .9; animation: breathe 1.6s ease-in-out infinite; }
      .ring { position: absolute; width: 36px; height: 36px; margin: -21px 0 0 -21px; border: 3px solid #b5541c;
        border-radius: 50%; box-shadow: 0 0 0 2px #fff; animation: press .9s ease-out forwards; }
      @keyframes breathe { 50% { opacity: .45; } }
      @keyframes press { from { transform: scale(.35); } 60% { opacity: 1; } to { transform: scale(1.3); opacity: 0; } }
      @media (prefers-reduced-motion: reduce) { .busy .glow { animation: none; } @keyframes press { to { opacity: 0; } } }`);
    root.adoptedStyleSheets = [sheet];
    const part = name => { const el = document.createElement('div'); el.className = name; return el; };
    const body = part('body'), pill = part('pill');
    body.append(part('glow'), part('edge'), pill);
    root.append(body);
    document.documentElement.append(host);
    mark = globalThis.cinnamonMarked = { host, body, pill };
    // Cancel in the debugging bar cuts the extension off before it can
    // tidy up. A mark nobody renews takes itself down.
    mark.timer = setInterval(() => { if (Date.now() - mark.seen > LAPSE) remove(); }, 1000);
  }
  mark.seen = Date.now();
  mark.host.hidden = state === 'hide';
  if (state === 'hide') return;
  // The top layer keeps it over everything. A dialog opened since would
  // cover it, so go back on top when there's a new one.
  const modal = [...document.querySelectorAll('dialog:modal')].at(-1);
  if (mark.host.popover !== 'manual') mark.host.popover = 'manual';
  if (mark.modal !== modal && mark.host.matches(':popover-open')) mark.host.hidePopover();
  mark.modal = modal;
  if (!mark.host.matches(':popover-open')) mark.host.showPopover();
  mark.body.className = `body ${state}`;
  const text = state === 'busy' ? `Cinnamon is controlling this tab: ${label}` : 'Cinnamon has control of this tab: waiting';
  if (mark.pill.textContent !== text) mark.pill.textContent = text;
  if (x === undefined || x === null) return;
  const ring = document.createElement('div');
  ring.className = 'ring';
  ring.style.left = `${x}px`;
  ring.style.top = `${y}px`;
  mark.body.append(ring);
  setTimeout(() => ring.remove(), 900);
}
