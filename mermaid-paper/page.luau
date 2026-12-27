return [==[<!doctype html>
<html lang="pt-BR" data-scheme="@@SCHEME@@" data-panel="@@PANEL@@">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' https://cdn.jsdelivr.net; style-src 'unsafe-inline'; img-src data:; font-src data:">
<style>
:root {
  color-scheme: light;
  --paper: #fafaf7;
  --ink: #20304a;
  --muted: #55647a;
  --rule: #dce1e5;
  --accent: #2558a1;
  font: 13px system-ui, -apple-system, sans-serif;
  color: var(--ink);
  background: var(--paper);
}
* { box-sizing: border-box }
::selection { background: #cce0f9; color: #20304a }
body { display: flex; flex-direction: column; height: 100vh; margin: 0; overflow: hidden }
header, nav, #zoom { display: flex; align-items: center; gap: 2px }
header { flex-wrap: wrap; gap: 6px; padding: 8px 10px; border-bottom: 1px solid var(--rule); background: white }
button {
  display: inline-flex; align-items: center; justify-content: center; gap: 6px;
  min-width: 30px; height: 30px; padding: 0 7px; background: none;
  border: none; border-radius: 7px; font: inherit; font-weight: 550; color: var(--muted); cursor: pointer;
}
button:hover { color: var(--ink); background: #f0f2f4 }
button[aria-pressed=true] { color: #194e8f; background: #e6effb }
button:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px }
button svg { width: 16px; height: 16px; stroke: currentColor; fill: none; stroke-linecap: round; stroke-linejoin: round; stroke-width: 1.7 }
#revision, #percent { font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums }
#percent { text-align: center; width: 40px }
#background { margin-left: auto }
#fit { margin-left: 3px }
#sheet { position: relative; flex: 1; overflow: hidden; touch-action: none; user-select: none; cursor: grab }
#sheet:active { cursor: grabbing }
#sheet:focus-visible { outline: 2px solid var(--accent); outline-offset: -3px }
#drawing { position: absolute; left: 50%; top: 50%; pointer-events: none }
#drawing > svg { display: block; max-width: none !important }
#message { position: absolute; inset: 0; display: grid; place-content: center; padding: 24px; text-align: center; white-space: pre-line; line-height: 1.6; color: var(--muted) }
pre { margin: 0; padding: 20px; overflow: auto; white-space: pre-wrap; overflow-wrap: anywhere; flex: 1; font: 13px/1.65 ui-monospace, Menlo, monospace; tab-size: 2; scrollbar-color: #9da9b8 transparent }
[hidden] { display: none !important }
:root[data-panel=true] {
  --paper: transparent;
  --ink: @@INK@@;
  --muted: color-mix(in srgb, var(--ink) 78%, transparent);
  --rule: color-mix(in srgb, var(--ink) 12%, transparent);
}
[data-panel=true] header, [data-panel=true] #drawing > svg { background: transparent !important }
[data-panel=true] button:hover { background: color-mix(in srgb, var(--ink) 8%, transparent) }
[data-panel=true] button[aria-pressed=true] { color: var(--ink); background: var(--rule) }
:root[data-panel=true][data-scheme=dark] { color-scheme: dark; --accent: #a3c6fb }
[data-panel=true][data-scheme=dark] #drawing > svg { filter: invert(89%) hue-rotate(180deg) saturate(135%) }
@media (max-width: 430px) { #revision { display: none } }
@media (max-width: 400px) { nav svg { display: none } header { padding-inline: 4px } button { padding-inline: 5px } }
</style>
<header>
  <nav aria-label="Visualização">
    <button id="diagram" aria-pressed="true"><svg viewBox="0 0 20 20"><rect x="6.5" y="2" width="7" height="5" rx="1"/><path d="M10 7v3M4.5 13v-3h11v3"/><rect x="1.5" y="13" width="6" height="5" rx="1"/><rect x="12.5" y="13" width="6" height="5" rx="1"/></svg>Diagrama</button>
    <button id="code" aria-pressed="false"><svg viewBox="0 0 20 20"><path d="m6 5-5 5 5 5m8-10 5 5-5 5M12 2 8 18"/></svg>Código</button>
  </nav>
  <span id="revision"></span>
  <button id="background"><svg viewBox="0 0 20 20" aria-hidden="true"><circle cx="10" cy="10" r="7.5"/><path d="M10 2.5a7.5 7.5 0 0 1 0 15Z" fill="currentColor" stroke="none"/></svg></button>
  <div id="zoom" hidden>
    <button id="out" title="Diminuir" aria-label="Diminuir"><svg viewBox="0 0 20 20"><path d="M3 10h14"/></svg></button>
    <span id="percent"></span>
    <button id="in" title="Ampliar" aria-label="Ampliar"><svg viewBox="0 0 20 20"><path d="M3 10h14M10 3v14"/></svg></button>
    <button id="fit" title="Ajustar ao painel" aria-label="Ajustar ao painel"><svg viewBox="0 0 20 20"><path d="M3 7V3h4m6 0h4v4m0 6v4h-4m-6 0H3v-4"/></svg></button>
  </div>
  <button id="copy" hidden><svg viewBox="0 0 20 20"><rect x="7" y="7" width="11" height="11" rx="2"/><path d="M13 4a2 2 0 0 0-2-2H4a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2"/></svg>Copiar</button>
</header>
<main id="sheet" tabindex="0" aria-label="Diagrama. Use as setas para mover, mais e menos para ampliar ou reduzir e zero para ajustar.">
  <div id="drawing"></div>
  <div id="message" role="status">Carregando diagrama…</div>
</main>
<pre id="source" hidden tabindex="0"></pre>
<script>
const source = @@SOURCE@@;
const revision = @@REV@@;
const byId = id => document.getElementById(id);
const sheet = byId('sheet'), drawing = byId('drawing'), message = byId('message');
const post = data => window.zgx?.postMessage({ ...data, revision });
byId('revision').textContent = 'v' + revision;
byId('source').textContent = source;

const background = byId('background');
function setBackground(panel) {
  document.documentElement.dataset.panel = panel;
  background.setAttribute('aria-pressed', panel);
  background.title = panel ? 'Usar fundo branco' : 'Usar fundo do Zeron';
  background.setAttribute('aria-label', background.title);
}
setBackground(document.documentElement.dataset.panel === 'true');
background.onclick = () => {
  const panel = document.documentElement.dataset.panel !== 'true';
  setBackground(panel);
  post({ kind: 'background', panel });
};

function showCode(visible) {
  byId('diagram').setAttribute('aria-pressed', !visible);
  byId('code').setAttribute('aria-pressed', visible);
  byId('source').hidden = byId('copy').hidden = !visible;
  sheet.hidden = visible;
  byId('zoom').hidden = visible || !drawing.firstElementChild;
}
byId('diagram').onclick = () => showCode(false);
byId('code').onclick = () => showCode(true);
byId('copy').onclick = () => post({ kind: 'copy' });

function viewport(svg) {
  const { width, height } = svg.viewBox.baseVal;
  let x = 0, y = 0, scale = 1, fitting = true;
  function apply() {
    svg.setAttribute('width', width * scale);
    svg.setAttribute('height', height * scale);
    drawing.style.transform = 'translate(-50%, -50%) translate(' + x + 'px,' + y + 'px)';
    byId('percent').textContent = Math.round(scale * 100) + '%';
  }
  function fit() {
    if (!sheet.clientWidth || !sheet.clientHeight) return;
    fitting = true;
    x = y = 0;
    scale = Math.min(1.4, Math.max(1, sheet.clientWidth - 32) / width, Math.max(1, sheet.clientHeight - 32) / height);
    apply();
  }
  function zoom(factor, cx = 0, cy = 0) {
    fitting = false;
    const next = Math.min(6, Math.max(0.01, scale * factor));
    x = cx + (x - cx) * next / scale;
    y = cy + (y - cy) * next / scale;
    scale = next;
    apply();
  }
  function move(dx, dy) {
    fitting = false;
    x += dx;
    y += dy;
    apply();
  }
  byId('in').onclick = () => zoom(1.25);
  byId('out').onclick = () => zoom(0.8);
  byId('fit').onclick = sheet.ondblclick = fit;
  sheet.onpointerdown = e => { if (e.button === 0) sheet.setPointerCapture(e.pointerId); };
  sheet.onpointermove = e => {
    if (sheet.hasPointerCapture(e.pointerId)) move(e.movementX, e.movementY);
  };
  sheet.addEventListener('wheel', e => {
    e.preventDefault();
    const box = sheet.getBoundingClientRect();
    zoom(Math.exp(-e.deltaY * 0.002), e.clientX - box.width / 2, e.clientY - box.top - box.height / 2);
  }, { passive: false });
  const keys = {
    '+': () => zoom(1.25), '-': () => zoom(0.8), '0': fit,
    ArrowLeft: () => move(40, 0), ArrowRight: () => move(-40, 0),
    ArrowUp: () => move(0, 40), ArrowDown: () => move(0, -40)
  };
  sheet.onkeydown = e => {
    if (e.metaKey || e.ctrlKey || e.altKey || !Object.hasOwn(keys, e.key)) return;
    e.preventDefault();
    keys[e.key]();
  };
  new ResizeObserver(() => { if (fitting) fit(); }).observe(sheet);
  fit();
  byId('zoom').hidden = sheet.hidden;
  post({ kind: 'ok', w: Math.round(width), h: Math.round(height) });
}

function softenFlowchart(svg) {
  for (const shape of svg.querySelectorAll('.node > .label-container, .node > polygon, .node > rect')) {
    const fill = getComputedStyle(shape).fill;
    if (!CSS.supports('color', fill) || fill === 'rgba(0, 0, 0, 0)') continue;
    for (const part of [shape, ...shape.querySelectorAll('path')]) {
      part.style.setProperty('fill', 'hsl(from ' + fill + ' h min(s, 76) max(l, 93))', 'important');
      part.style.setProperty('stroke', 'hsl(from ' + fill + ' h min(s, 48) 52%)', 'important');
      part.style.setProperty('stroke-width', '1.6px', 'important');
    }
    if (shape.tagName === 'rect' && !Number(shape.getAttribute('rx'))) shape.setAttribute('rx', '10');
  }
  for (const title of svg.querySelectorAll('.cluster > .cluster-label')) {
    const root = title.closest('.root');
    if (!root) continue;
    const box = title.getBBox();
    const backdrop = document.createElementNS(svg.namespaceURI, 'rect');
    backdrop.setAttribute('x', box.x - 5);
    backdrop.setAttribute('y', box.y - 1);
    backdrop.setAttribute('width', box.width + 10);
    backdrop.setAttribute('height', box.height + 2);
    backdrop.style.fill = getComputedStyle(title.parentNode.querySelector('rect')).fill;
    title.prepend(backdrop);
    root.append(title);
  }
  for (const label of svg.querySelectorAll('.node .label, .node .label *')) {
    label.style.setProperty('color', '#20304a', 'important');
    label.style.setProperty('fill', '#20304a', 'important');
  }
}

async function draw() {
  const font = 'system-ui, -apple-system, sans-serif';
  mermaid.initialize({
    startOnLoad: false, securityLevel: 'strict', suppressErrorRendering: true, theme: 'base', fontFamily: font,
    flowchart: { curve: 'basis', nodeSpacing: 36, rankSpacing: 42, padding: 13, subGraphTitleMargin: { top: 10, bottom: 12 } },
    themeVariables: {
      fontFamily: font, fontSize: '16px', background: '#fafaf7', textColor: '#20304a',
      primaryColor: '#e3edfb', primaryBorderColor: '#7490ba', primaryTextColor: '#20304a',
      secondaryColor: '#def3ea', tertiaryColor: '#fff0cb', lineColor: '#526985',
      clusterBkg: '#eef1f3', clusterBorder: '#ccd5df', edgeLabelBackground: '#fafaf7',
      actorBkg: '#e3edfb', actorBorder: '#7490ba', actorTextColor: '#20304a', signalColor: '#526985'
    },
    themeCSS: `
      .label, .nodeLabel, .edgeLabel, .cluster-label { font-family: ${font} !important; }
      .nodeLabel { font-weight: 500; }
      .cluster-label, .cluster-label span { font-weight: 680; }
      .cluster rect { rx: 16px; }
      .flowchart-link { stroke: #526985; stroke-width: 1.8px; }
      .edgeLabel, .edgeLabel p { color: #344860; background: #fafaf7; }
    `
  });
  const result = await mermaid.render('paper', source);
  drawing.innerHTML = result.svg;
  const svg = drawing.querySelector('svg');
  if (!svg?.viewBox.baseVal.width || !svg.viewBox.baseVal.height) throw new Error('Diagrama sem dimensões.');
  if (svg.getAttribute('aria-roledescription')?.startsWith('flowchart')) softenFlowchart(svg);
  message.hidden = true;
  viewport(svg);
}

function fail(reason, detail = reason) {
  drawing.replaceChildren();
  message.textContent = 'Não foi possível desenhar.\n' + reason;
  post({ kind: 'error', error: detail });
}
const script = document.createElement('script');
script.src = 'https://cdn.jsdelivr.net/npm/mermaid@11.12.2/dist/mermaid.min.js';
script.crossOrigin = 'anonymous';
script.integrity = 'sha384-1ggI9FC3CkghppRD/XCR4aD+jp4DxwXlJIW0wxhyTLNKuiZEW3c4BwcjKXl0iVAJ';
const timer = setTimeout(() => fail('Confira a conexão e reabra o painel.'), 15000);
script.onerror = () => {
  clearTimeout(timer);
  fail('Confira a conexão e reabra o painel.');
};
script.onload = () => {
  clearTimeout(timer);
  draw().catch(error => {
    fail('Confira a sintaxe em Código.', String(error.message || error).slice(0, 1500));
  });
};
document.head.append(script);
</script>
</html>]==]
