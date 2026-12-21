enum WebPage {
    static let html = #"""
<!doctype html>
<html lang="pt-br">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>NDI Rec</title>
<style>
  :root { color-scheme: dark; --bg:#0e0f12; --card:#181a20; --line:#2a2d36; --txt:#e8e9ec; --mut:#8b8f9a; --rec:#ff3b30; --ok:#30d158; --warn:#ffcc00; }
  * { box-sizing: border-box; }
  body { margin:0; font: 15px -apple-system, system-ui, sans-serif; background:var(--bg); color:var(--txt); padding: env(safe-area-inset-top) 12px 24px; }
  header { position: sticky; top:0; background:var(--bg); padding:12px 0 10px; z-index:2; }
  h1 { font-size:18px; margin:0 0 10px; display:flex; align-items:center; gap:8px; }
  .dot { width:10px; height:10px; border-radius:50%; background:var(--mut); }
  .dot.on { background:var(--rec); animation: blink 1s infinite; }
  @keyframes blink { 50% { opacity:.35 } }
  .row { display:flex; gap:8px; }
  button { font:inherit; font-weight:600; border:0; border-radius:10px; padding:12px 14px; color:#fff; background:#2c2f38; cursor:pointer; }
  button.rec { background:var(--rec); flex:1; }
  button.stop { background:#3a3d46; flex:1; }
  button.small { padding:8px 12px; font-size:13px; }
  .meta { color:var(--mut); font-size:12px; margin-top:8px; line-height:1.5; }
  .alerts div { padding:8px 10px; border-radius:8px; margin-top:6px; font-size:13px; background:#3a3000; color:var(--warn); }
  .alerts div.crit { background:#3a0d0b; color:#ff8a80; }
  .grid { display:grid; grid-template-columns: repeat(auto-fill, minmax(160px, 1fr)); gap:10px; margin-top:10px; }
  .card { background:var(--card); border:2px solid var(--line); border-radius:12px; overflow:hidden; }
  .card.recording { border-color: var(--rec); }
  .thumb { aspect-ratio:16/9; background:#000; display:block; width:100%; object-fit:contain; }
  .info { padding:8px; }
  .name { font-weight:700; display:flex; justify-content:space-between; gap:6px; }
  .sub { color:var(--mut); font-size:12px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
  .badge { font-size:11px; padding:2px 6px; border-radius:6px; background:#2c2f38; color:var(--mut); }
  .badge.rec { background:var(--rec); color:#fff; }
  .meters { display:flex; gap:2px; height:6px; margin:6px 0; }
  .meters span { flex:1; background:#2a2d36; border-radius:2px; position:relative; overflow:hidden; }
  .meters i { position:absolute; left:0; top:0; bottom:0; background:var(--ok); }
  .err { color:#ff8a80; font-size:12px; margin-top:4px; }
  .pin { display:none; margin-top:20px; }
  input { font:inherit; padding:10px; border-radius:8px; border:1px solid var(--line); background:#111; color:#fff; }
  label.tg { font-size:13px; color:var(--mut); display:flex; gap:6px; align-items:center; }
</style>
</head>
<body>
<header>
  <h1><span id="dot" class="dot"></span> NDI Rec <span id="clock" class="sub"></span></h1>
  <div class="row">
    <button class="rec" onclick="act('/api/start')">● Gravar todos</button>
    <button class="stop" onclick="confirmStop()">■ Parar todos</button>
  </div>
  <div class="meta" id="meta"></div>
  <div class="alerts" id="alerts"></div>
  <label class="tg"><input type="checkbox" id="thumbs" checked> Mostrar imagens</label>
</header>
<div class="pin" id="pinBox">
  <p>Digite o PIN configurado no Mac:</p>
  <div class="row"><input id="pin" type="password" inputmode="numeric"><button onclick="savePin()">Entrar</button></div>
</div>
<div class="grid" id="grid"></div>
<script>
let PIN = localStorage.getItem('ndirec_pin') || '';
let tick = 0;
function q(){ return PIN ? ('?pin=' + encodeURIComponent(PIN)) : ''; }
function savePin(){ PIN = document.getElementById('pin').value; localStorage.setItem('ndirec_pin', PIN); document.getElementById('pinBox').style.display='none'; load(); }
function fmt(s){ s=Math.floor(s); const h=Math.floor(s/3600), m=Math.floor(s%3600/60), x=s%60; return (h? h+':' : '') + String(m).padStart(2,'0') + ':' + String(x).padStart(2,'0'); }
function esc(t){ return String(t).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
async function act(p){ await fetch(p + q(), {method:'POST'}); load(); }
function confirmStop(){ if (confirm('Parar TODAS as gravações?')) act('/api/stop'); }
function lvl(db){ return Math.max(0, Math.min(100, (db + 60) / 60 * 100)); }
async function load(){
  let r;
  try { r = await fetch('/api/state' + q()); } catch(e) { document.getElementById('meta').textContent = 'Sem conexão com o Mac'; return; }
  if (r.status === 401) { document.getElementById('pinBox').style.display='block'; return; }
  const s = await r.json();
  document.getElementById('dot').className = 'dot' + (s.recording ? ' on' : '');
  document.getElementById('clock').textContent = new Date().toLocaleTimeString();
  const vols = s.volumes.map(v => `${esc(v.name)}: ${v.free} livres · ${v.mbps} Mbps · cabe ${v.remaining}`).join('<br>');
  document.getElementById('meta').innerHTML = (s.forecast ? 'Previsão (slots armados)<br>' : 'Gravando<br>') + vols + `<br>CPU do Mac ${s.cpu}% (app ${s.appCpu}%) · Rede ≈ ${s.network} Mbps`;
  document.getElementById('alerts').innerHTML = s.alerts.map(a => `<div class="${a.critical?'crit':''}">${esc(a.text)}</div>`).join('');
  const showThumbs = document.getElementById('thumbs').checked;
  tick++;
  const g = document.getElementById('grid');
  const seen = new Set();
  for (const x of s.slots.filter(x => x.visible)) {
    seen.add(x.id);
    let card = document.getElementById('c-' + x.id);
    if (!card) {
      card = document.createElement('div');
      card.id = 'c-' + x.id;
      card.className = 'card';
      card.innerHTML = `<img class="thumb"><div class="info"><div class="name"><span class="nm"></span><span class="bd badge"></span></div>
        <div class="sub"></div><div class="meters"></div><div class="btns"></div><div class="err"></div></div>`;
      g.appendChild(card);
    }
    card.className = 'card' + (x.recording ? ' recording' : '');
    const img = card.querySelector('img');
    img.style.display = showThumbs ? 'block' : 'none';
    // miniatura a cada 2 s, sem recriar o elemento (sem piscar)
    if (showThumbs && tick % 2 === 1) {
      const pre = new Image();
      pre.onload = () => { img.src = pre.src; img.style.visibility = 'visible'; };
      pre.onerror = () => { img.style.visibility = 'hidden'; };
      pre.src = `/api/slot/${x.id}/thumb.jpg${q()}${q() ? '&' : '?'}t=${Date.now()}`;
    }
    card.querySelector('.nm').textContent = x.name + (x.listening ? ' 🎧' : '');
    const bd = card.querySelector('.bd');
    bd.className = 'bd badge' + (x.recording ? ' rec' : '');
    bd.textContent = x.recording ? 'REC ' + fmt(x.elapsed) : x.format;
    card.querySelector('.sub').textContent = (x.source || 'sem fonte') + ' · ' + (x.receiving ? x.video : 'sem sinal');
    card.querySelector('.meters').innerHTML = x.levels.slice(0, 8).map(d => `<span><i style="width:${lvl(d)}%;background:${d > -3 ? '#ff3b30' : d > -12 ? '#ffcc00' : '#30d158'}"></i></span>`).join('');
    const btnHTML = x.recording
      ? `<button class="small" onclick="if (confirm('Parar a gravação de ' + ${JSON.stringify(x.name).replace(/"/g, '&quot;')} + '?')) act('/api/slot/${x.id}/stop')">■ Parar</button>`
      : (x.canRecord ? `<button class="small" style="background:#ff3b30" onclick="act('/api/slot/${x.id}/start')">● Gravar</button>` : '<span class="badge">só exibe</span>');
    const btns = card.querySelector('.btns');
    if (btns.dataset.h !== btnHTML) { btns.innerHTML = btnHTML; btns.dataset.h = btnHTML; }
    const errs = [];
    if (x.error) errs.push(esc(x.error));
    if (x.dropped) errs.push(x.dropped + ' quadros descartados');
    card.querySelector('.err').innerHTML = errs.join('<br>');
  }
  for (const el of Array.from(g.children)) { if (!seen.has(el.id.slice(2))) el.remove(); }
}
load();
setInterval(load, 1000);
</script>
</body>
</html>
"""#
}
