// Installed only in the native layout view, on the local board origin.
(() => {
  if (location.origin !== 'http://127.0.0.1:4317') return;
  const stage = document.getElementById('displays');
  if (!stage) return;
  const picker = document.getElementById('sampleDesks');
  // The dashboard allows same-origin stylesheets only. Use CSSOM for the
  // bundled native component, which also works on older dashboard builds.
  const sheet = new CSSStyleSheet();
  sheet.replaceSync(`
    [data-local] .space-switch>:is(.key-snap,.space-key-id){display:none}
    .live-map{display:block;z-index:1;position:absolute;inset:0;overflow:hidden;border-radius:inherit;background:#e0e1cf;color:#273730;pointer-events:none}
    .live-map i{font:500 10px/1.2 system-ui;color:#25382e;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;position:absolute;box-sizing:border-box;border:1px solid #344d3c99;border-top:3px solid #415e49;
      border-radius:3px;background:var(--tint);box-shadow:0 1px 3px #272d3938}
    .live-map img{display:block;width:100%;height:100%;object-fit:contain}.live-map b{position:absolute;bottom:3px;left:3px;max-width:calc(100% - 6px);overflow:hidden;white-space:nowrap;
      text-overflow:ellipsis;border-radius:3px;background:#ffffffe6;color:#26382b;padding:2px 4px;font:600 10px system-ui}

    #live-space-dialog{max-height:85vh;overflow:auto}
    #live-space-dialog .live-map{position:relative;display:block;width:100%;margin:12px 0}
    #live-space-dialog ol{margin:8px 0;padding-left:24px}
    #live-space-dialog li{padding:2px 0;overflow-wrap:anywhere}
  `);
  document.adoptedStyleSheets = [...document.adoptedStyleSheets,sheet];
  let timer, busy = false, again = false;
  const lastImage = new Map();
  let lastFull = 0;
  const enabled = () => stage.hasAttribute('data-local') && !document.body.classList.contains('mode-three');
  function schedule(ms = 0) {
    clearTimeout(timer);
    if (enabled() && !document.hidden) timer = setTimeout(refresh,ms);
  }
  const dialog = document.createElement('dialog');
  dialog.id = 'live-space-dialog';
  const head = document.createElement('div');
  head.className = 'dialog-head';
  const heading = document.createElement('h2');
  const close = document.createElement('button');
  close.textContent = '关闭';
  close.onclick = () => dialog.close();
  head.append(heading,close);
  const panel = document.createElement('div');
  dialog.append(head,panel);
  document.body.append(dialog);
  let inspected, previous;
  dialog.addEventListener('close',() => { inspected = previous = undefined; panel.replaceChildren(); });
  stage.addEventListener('click',event => {
    const preview = event.target.closest('.explicit-preview');
    if (!enabled() || !preview) return;
    event.stopImmediatePropagation();
    const row = preview.closest('li');
    const button = row.querySelector('[data-sample]');
    inspected = JSON.parse(button.dataset.sample)[2];
    heading.textContent = row.dataset.space+' · 桌面窗口画面';
    panel.textContent = '正在读取窗口…';
    previous = undefined;
    dialog.showModal();
    schedule();
  },true);
  function paint(button, space) {
    const row = button.closest('li');
    let map = button.querySelector('.live-map');
    const uuid = JSON.parse(button.dataset.sample)[2];
    if (!space) {
      if (!map) { map = document.createElement('span'); map.className = 'live-map'; button.append(map); }
      map.textContent = '窗口数据暂不可用';
      delete map.dataset.windows;
      button.title = map.textContent;
      button.setAttribute('aria-description',map.textContent);
      if (inspected === uuid) { panel.textContent = map.textContent; previous = undefined; }
      return;
    }
    const key = JSON.stringify([space.status,space.windows]);
    const viewing = dialog.open && inspected === uuid;
    if (space.image) lastImage.set(uuid,space.image);
    if (!space.image && map?.dataset.windows === key && (!viewing || previous === key)) return;
    if (!map) { map = document.createElement('span'); map.className = 'live-map'; button.append(map); }
    map.dataset.windows = key;
    // A read without pixels keeps the last captured picture instead of blanking the tile.
    const image = space.image || lastImage.get(uuid);
    const pixels = document.createElement('img');
    if (image) { pixels.src = image; pixels.alt = '桌面窗口画面'; }
    const caption = document.createElement('b');
    caption.textContent = space.status || '正在读取窗口画面';
    map.title = '桌面窗口画面 · '+caption.textContent;
    button.setAttribute('aria-description',map.title);
    button.title = map.title;
    map.replaceChildren(...(image ? [pixels,caption] : [caption]));
    if (viewing) {
      previous = key;
      const diagram = map.cloneNode(true);
      diagram.style.aspectRatio = String(button.clientWidth/Math.max(1,button.clientHeight));
      const list = document.createElement('ol');
      for (const w of [...space.windows].reverse()) {
        const item = document.createElement('li');
        item.textContent = w.title ? w.app+' · '+w.title : w.app;
        list.append(item);
      }
      panel.replaceChildren(diagram,list);
    }
  }
  async function refresh() {
    if (!enabled() || document.hidden) return;
    if (busy) { again = true; return; }
    busy = true;
    try {
      // The native side sends only pictures that changed since the last answer. Ask for all of them when a tile has
      // none yet, and every 30 s as a safety net against an answer that never arrived.
      const missing = [...stage.querySelectorAll('[data-sample]')].some(b => !lastImage.has(JSON.parse(b.dataset.sample)[2]));
      const full = missing || Date.now() - lastFull > 30000;
      if (full) lastFull = Date.now();
      // Never let one unanswered native read stop the loop for good.
      const result = await Promise.race([
        window.webkit.messageHandlers.spaceInventory.postMessage({detail:inspected || null,full}),
        new Promise(resolve => setTimeout(() => resolve(false),25000)),
      ]);
      if (result === false && full) lastFull = 0;
      if (enabled() && result !== false) {
        for (const button of stage.querySelectorAll('[data-sample]')) {
          const uuid = JSON.parse(button.dataset.sample)[2];
          paint(button,result?.[uuid]);
        }
        for (const group of stage.querySelectorAll('.display')) {
          const action = group.querySelector('.new-desktop');
          const buttons = [...group.querySelectorAll('[data-ordinary="true"] [data-sample]')];
          const spaces = buttons.map(b=>result?.[JSON.parse(b.dataset.sample)[2]]);
          if (!action || !spaces.length || !spaces.every(Boolean)) continue;
          const available = spaces.some(s=>s.windows.length === 0);
          action.textContent = available ? '打开空桌面' : '本屏暂无空桌面';
          action.title = available ? '打开本屏空桌面，已经为空时停在原处' : '本屏的普通桌面均有窗口，点击可重新检查';
        }
        if (picker) picker.title = result ? '立即更新桌面窗口画面' : '系统窗口布局暂不可用';
      }
    } finally { busy = false; schedule(again ? 0 : 900); again = false; }
  }
  // A manual refresh uses the same read-only native path.
  picker?.addEventListener('click',event => {
    if (!enabled()) return;
    event.stopImmediatePropagation(); schedule();
  },true);
  // The dashboard rebuilds the desktop tiles whenever their data changes (a task name edit, a desktop switch). Put the
  // last captured pictures back at once instead of leaving blank tiles until the next native read lands.
  function restore() {
    if (!enabled()) return;
    for (const button of stage.querySelectorAll('[data-sample]')) {
      if (button.querySelector('.live-map')) continue;
      const image = lastImage.get(JSON.parse(button.dataset.sample)[2]);
      if (!image) continue;
      const map = document.createElement('span');
      map.className = 'live-map';
      const pixels = document.createElement('img');
      pixels.src = image; pixels.alt = '桌面窗口画面';
      map.append(pixels);
      button.append(map);
    }
  }
  let oldText = picker?.textContent;
  function updateMode() {
    restore();
    if (picker) picker.textContent = enabled() ? '刷新窗口画面' : oldText;
    schedule();
  }
  new MutationObserver(updateMode).observe(stage,{attributes:true,attributeFilter:['data-local'],childList:true});
  document.addEventListener('visibilitychange',() => schedule());
  window.addEventListener('native-space-change',() => schedule());
  updateMode();
})();
