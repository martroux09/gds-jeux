/* GDS Jeux - version web. Meme parcours que l'application Windows :
   creer un profil a gauche -> son onglet s'ouvre en haut -> tableau de bord + onglets du serveur. */
'use strict';

const S = {
  meta: null,
  profiles: [],
  host: null,
  active: null,
  sub: 'dash',
  detail: null,
  watching: {},          // jobId -> {lines, since, status}
  logWhich: 'game',
  consoleHistory: [],
  dirTouched: false,
  creating: false,
};

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function store(key, val) {
  try {
    if (val === undefined) return JSON.parse(localStorage.getItem('gds.' + key));
    localStorage.setItem('gds.' + key, JSON.stringify(val));
  } catch (_) { return null; }
}

/* ------------------------------------------------------------------ utilitaires */
async function api(method, url, body, isForm) {
  const opt = { method, headers: { 'X-GDS': '1' } };
  if (body !== undefined) {
    if (isForm) opt.body = body;
    else { opt.headers['Content-Type'] = 'application/json'; opt.body = JSON.stringify(body); }
  }
  const r = await fetch(url, opt);
  if (r.status === 401) { location.href = '/login'; throw new Error('Session expiree.'); }
  const data = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(data.detail || `Erreur ${r.status}`);
  return data;
}

function toast(msg, level = 'info', ms = 4500) {
  const el = document.createElement('div');
  el.className = 'toast ' + level;
  el.textContent = msg;
  $('#toasts').appendChild(el);
  setTimeout(() => el.remove(), ms);
}

function modal(title, html, buttons = [{ label: 'Fermer', value: null }], wide = false) {
  return new Promise((resolve) => {
    const back = $('#modalBack');
    const box = $('#modal');
    box.className = 'modal' + (wide ? ' wide' : '');
    box.innerHTML = `<h3>${esc(title)}</h3><div class="mbody">${html}</div><div class="row end">${buttons.map((b, i) => `<button class="btn ${b.cls || ''}" data-i="${i}">${esc(b.label)}</button>`).join('')}</div>`;
    back.hidden = false;
    const done = (v) => { back.hidden = true; box.innerHTML = ''; document.removeEventListener('keydown', onKey); resolve(v); };
    const onKey = (e) => { if (e.key === 'Escape') done(null); };
    document.addEventListener('keydown', onKey);
    $$('button[data-i]', box).forEach((b) => b.addEventListener('click', () => {
      const btn = buttons[+b.dataset.i];
      done(typeof btn.value === 'function' ? btn.value(box) : btn.value);
    }));
    back.onclick = (e) => { if (e.target === back) done(null); };
    const first = $('input,textarea,select', box);
    if (first) first.focus();
  });
}

const confirmBox = (title, text, label = 'Confirmer', cls = 'primary') =>
  modal(title, `<p>${text}</p>`, [{ label: 'Annuler', value: false, cls: 'ghost' }, { label, value: true, cls }]);

const promptBox = (title, label, value = '', placeholder = '') =>
  modal(title, `<label>${esc(label)}<input id="mInput" value="${esc(value)}" placeholder="${esc(placeholder)}"></label>`,
    [{ label: 'Annuler', value: null, cls: 'ghost' }, { label: 'OK', cls: 'primary', value: (box) => $('#mInput', box).value }]);

function fmtBytes(n) {
  if (n == null) return '-';
  const u = I18N.on ? ['B', 'KB', 'MB', 'GB', 'TB'] : ['o', 'Ko', 'Mo', 'Go', 'To'];
  let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return `${n.toFixed(i >= 2 ? 1 : 0)} ${u[i]}`;
}
const LOCALE = () => (I18N.on ? 'en-CA' : 'fr-CA');
const fmtDate = (t) => (t ? new Date(t * 1000).toLocaleString(LOCALE(), { dateStyle: 'short', timeStyle: 'short' }) : '-');
function fmtDuration(sec) {
  if (sec == null || sec < 0) return '-';
  sec = Math.floor(sec);
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
  if (d) return `${d} ${I18N.on ? 'd' : 'j'} ${h} h`;
  if (h) return `${h} h ${m} min`;
  return `${m} min`;
}
const gameOf = (id) => (S.meta?.games || []).find((g) => g.id === id) || { name: id, fields: [], features: {} };
const profileBrief = (name) => S.profiles.find((p) => p.name === name);
const shownName = (p) => (p ? p.name : '');
const osTag = () => '';

async function setClosed(p, closed) {
  await api('PUT', `/api/profiles/${p.name}/settings`, { closed });
}

function stateInfo(b) {
  if (!b) return { cls: 'off', label: 'Inconnu' };
  const job = b.job;
  if (job && ['install', 'update', 'validate'].includes(job.kind)) return { cls: 'starting', label: job.label + '...' };
  switch (b.state) {
    case 'active': return b.ready ? { cls: 'on', label: 'En ligne' } : { cls: 'starting', label: 'Demarrage...' };
    case 'activating': return { cls: 'starting', label: 'Demarrage...' };
    case 'deactivating': return { cls: 'starting', label: 'Arret en cours...' };
    case 'failed': return { cls: 'failed', label: 'Plante' };
    case 'inactive': return { cls: 'off', label: 'Arrete' };
    default: return { cls: 'off', label: 'Inconnu' };
  }
}

/* ------------------------------------------------------------------ demarrage */
async function boot() {
  await I18N_READY;
  try {
    S.meta = await api('GET', '/api/meta');
  } catch (e) { toast(e.message, 'error'); return; }
  S.host = S.meta.host;
  S.backgrounds = S.meta.backgrounds || [];
  applyAppearance(S.meta.appearance);
  $('#btnCreate').addEventListener('click', openCreate);
  $('#btnLogout').addEventListener('click', async () => { await api('POST', '/api/logout').catch(() => {}); location.href = '/login'; });
  $('#btnGlobalSettings').addEventListener('click', openGlobalSettings);
  $('#btnReopen').addEventListener('click', openReopenDialog);

  S.active = store('active');
  S.sub = store('sub') || 'dash';
  await refreshOverview();
  if (S.active && !profileBrief(S.active)) S.active = null;
  if (!S.active) {
    const first = S.profiles.find((p) => !p.closed);
    S.active = first ? first.name : null;
  }
  if (S.active) await openProfile(S.active, S.sub);
  else renderContent();
  setInterval(refreshOverview, 3000);
  setInterval(refreshLiveParts, 4000);
}

/* ------------------------------------------------------------------ apparence (Reglages > Apparence) */
// Memes regles que la version Windows : le theme d'origine (sombre + vert) ne change rien ; un
// autre accent teinte fonds, bordures et textes ; le theme clair inverse la luminosite.
const APPEARANCE_DEFAULT = { theme: 'sombre', accent: '#7ed957', background: 'auto', background_fit: 'coin', background_opacity: 12 };
const ACCENT_PRESETS = [
  ['#7ed957', "Vert (d'origine)"], ['#4fa3f7', 'Bleu'], ['#3fc8c0', 'Turquoise'], ['#a98bf5', 'Violet'], ['#f27ab8', 'Rose'],
  ['#ef6b5b', 'Rouge'], ['#f5a142', 'Orange'], ['#e8cf4a', 'Jaune'], ['#b4bcc4', 'Gris'],
];
const BG_NAMES = { 'bg_ark.png': 'ARK: Survival Ascended', 'bg_conan.png': 'Conan Exiles', 'bg_palworld.png': 'Palworld',
  'bg_rust.png': 'Rust', 'bg_farmingsimulator25.png': 'Farming Simulator 25', 'bg_valheim.png': 'Valheim' };
const BASE_VARS = { '--bg': '#10140f', '--bg2': '#12180f', '--panel': '#1c2420', '--panel2': '#1c2620', '--panel3': '#243128',
  '--border': '#33413a', '--border2': '#3d4a3f', '--text': '#eef2ee', '--muted': '#9db3a4', '--dim': '#5a6b5c' };
function hexToHsl(hex) {
  const r = parseInt(hex.slice(1, 3), 16) / 255, g = parseInt(hex.slice(3, 5), 16) / 255, b = parseInt(hex.slice(5, 7), 16) / 255;
  const max = Math.max(r, g, b), min = Math.min(r, g, b), l = (max + min) / 2;
  if (max === min) return [0, 0, l];
  const d = max - min, s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
  let h = max === r ? (g - b) / d + (g < b ? 6 : 0) : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
  return [h * 60, s, l];
}
function hslToHex(h, s, l) {
  s = Math.max(0, Math.min(1, s)); l = Math.max(0, Math.min(1, l)); h = ((h % 360) + 360) % 360;
  const c = (1 - Math.abs(2 * l - 1)) * s, x = c * (1 - Math.abs(((h / 60) % 2) - 1)), m = l - c / 2;
  const [r, g, b] = h < 60 ? [c, x, 0] : h < 120 ? [x, c, 0] : h < 180 ? [0, c, x] : h < 240 ? [0, x, c] : h < 300 ? [x, 0, c] : [c, 0, x];
  return '#' + [r, g, b].map((v) => Math.round((v + m) * 255).toString(16).padStart(2, '0')).join('');
}
function rgbOf(hex) { return [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16)).join(','); }
function appearanceVars(a) {
  const light = a.theme === 'clair';
  const accent = /^#[0-9a-f]{6}$/.test(a.accent) ? a.accent : APPEARANCE_DEFAULT.accent;
  const original = accent === APPEARANCE_DEFAULT.accent;
  const [ah, as, al0] = hexToHsl(accent);
  const al = Math.max(0.5, Math.min(0.78, al0));
  const satScale = Math.min(1, as / hexToHsl(APPEARANCE_DEFAULT.accent)[1]);
  const v = {};
  for (const [k, hex] of Object.entries(BASE_VARS)) {
    let [h, s, l] = hexToHsl(hex);
    if (!original) { h = ah; s *= satScale; }
    if (light) { l = 0.98 - l * 0.95; s = Math.min(s, 0.3); }
    v[k] = hslToHex(h, s, l);
  }
  const main = original ? accent : hslToHex(ah, as, al);
  v['--accent'] = light ? hslToHex(ah, as, 0.36) : main;
  v['--accent-dark'] = light ? hslToHex(ah, Math.min(0.55, as), 0.82) : hslToHex(ah, Math.min(0.45, as * 0.7), 0.31);
  v['--accent-border'] = hslToHex(ah, Math.min(0.5, as), light ? 0.6 : 0.4);
  v['--accent-hover'] = light ? hslToHex(ah, Math.min(0.55, as), 0.76) : hslToHex(ah, Math.min(0.45, as * 0.7), 0.36);
  v['--accent-soft'] = `rgba(${rgbOf(main)},.18)`;
  v['--accent-glow'] = `rgba(${rgbOf(main)},.6)`;
  v['--accent-faint'] = `rgba(${rgbOf(main)},${light ? '.14' : '.07'})`;
  v['--accent-pale'] = light ? hslToHex(ah, as, 0.28) : hslToHex(ah, Math.min(0.7, as), 0.82);
  v['--chip-bg'] = `rgba(${rgbOf(v['--panel'])},.85)`;
  v['--line'] = `rgba(${rgbOf(v['--border'])},.55)`;
  v['--row-hover'] = `rgba(${rgbOf(v['--panel3'])},.45)`;
  v['--fade'] = rgbOf(v['--bg']);
  return v;
}
function applyAppearance(a) {
  S.appearance = Object.assign({}, APPEARANCE_DEFAULT, a || {});
  const root = document.documentElement;
  const vars = appearanceVars(S.appearance);
  const original = S.appearance.theme === 'sombre' && S.appearance.accent === APPEARANCE_DEFAULT.accent;
  for (const [k, val] of Object.entries(vars)) { if (original) root.style.removeProperty(k); else root.style.setProperty(k, val); }
  root.classList.toggle('theme-clair', S.appearance.theme === 'clair');
  root.style.setProperty('--wm-op', String((S.appearance.background_opacity ?? 12) / 100));
  applyWatermark();
}
function watermarkFile(game) {
  const a = S.appearance || APPEARANCE_DEFAULT;
  if (a.background === 'aucune') return null;
  const f = a.background === 'auto' ? `bg_${game === 'fs25' ? 'farmingsimulator25' : game}.png` : a.background;
  return (S.backgrounds || []).includes(f) ? f : null;
}
function applyWatermark() {
  const body = $('#tabBody');
  if (!body || !S.detail) return;
  const f = watermarkFile(S.detail.profile.game);
  body.style.setProperty('--wm', f ? `url(/static/assets/${f})` : 'none');
  for (const fit of ['coin-grand', 'remplir', 'ajuster', 'centre']) body.classList.toggle('wm-' + fit, (S.appearance || {}).background_fit === fit);
}

/* page « Creer un profil » */
function openCreate() {
  S.creating = true;
  S.active = null;
  S.detail = null;
  renderTabs();
  renderContent();
}

function renderCreate(c) {
  c.innerHTML = `
    <div class="card create-page">
      <h2>Creer un profil</h2>
      ${S.profiles.length ? '' : '<p class="muted">Bienvenue ! Creez votre premier serveur : son onglet apparaitra ensuite en haut.</p>'}
      <form id="createForm">
        <label>Jeu<select id="cGame">${S.meta.games.map((g) => `<option value="${g.id}">${esc(g.name)}${g.experimental ? ' (experimental)' : ''}</option>`).join('')}</select></label>
        <p class="hint" id="cHint"></p>
        <label>Nom du profil<input id="cName" placeholder="ex. MonRust" maxlength="32" required></label>
        <label>Dossier du serveur<input id="cDir"></label>
        <div class="row end">${S.profiles.length ? '<button class="btn ghost" type="button" id="cCancel">Annuler</button>' : ''}<button class="btn primary" type="submit">Creer le profil</button></div>
      </form>
    </div>`;
  S.dirTouched = false;
  $('#cDir').value = suggestDir();
  $('#cGame').addEventListener('change', updateCreateHint);
  $('#cName').addEventListener('input', () => { if (!S.dirTouched) $('#cDir').value = suggestDir(); });
  $('#cDir').addEventListener('input', () => { S.dirTouched = $('#cDir').value.trim() !== ''; });
  $('#createForm').addEventListener('submit', onCreate);
  $('#cCancel')?.addEventListener('click', () => {
    const back = S.profiles.find((p) => p.name === store('active') && !p.closed) || S.profiles.find((p) => !p.closed);
    S.creating = false;
    if (back) openProfile(back.name); else renderContent();
  });
  updateCreateHint();
  $('#cName').focus();
}

function suggestDir() {
  const n = $('#cName').value.trim() || 'NomDuServeur';
  return `${S.meta.servers_root}/${n}`;
}

function updateCreateHint() {
  $('#cHint').textContent = gameOf($('#cGame').value).create_hint || '';
}

async function onCreate(e) {
  e.preventDefault();
  const body = { game: $('#cGame').value, name: $('#cName').value.trim(), server_dir: $('#cDir').value.trim() };
  try {
    const r = await api('POST', '/api/profiles', body);
    toast(`Profil ${r.name} cree.`, 'ok');
    await refreshOverview();
    await openProfile(r.name, 'dash');
  } catch (err) { toast(err.message, 'error', 7000); }
}

/* ------------------------------------------------------------------ apercu (toutes les 3 s) */
async function refreshOverview() {
  try {
    const d = await api('GET', '/api/overview');
    S.profiles = d.profiles;
    S.host = d.host;
  } catch (e) { return; }
  renderHost();
  renderTabs();
  if (S.active && S.detail) {
    const b = profileBrief(S.active);
    if (b) {
      S.detail.status = b;
      updateStatusParts();
      if (b.job && !S.watching[b.job.id]) watchJob(b.job.id);
    }
  }
}

function renderHost() {
  const h = S.host || {};
  const chips = [];
  if (h.load != null) chips.push(`<span class="chip">Charge <b>${h.load.toFixed(2)}</b> / ${h.cpus} coeurs</span>`);
  if (h.mem_total) chips.push(`<span class="chip">RAM <b>${fmtBytes(h.mem_total - h.mem_available)}</b> / ${fmtBytes(h.mem_total)}</span>`);
  if (h.disk_total) chips.push(`<span class="chip">Disque libre <b>${fmtBytes(h.disk_free)}</b></span>`);
  $('#hostStats').innerHTML = chips.join('');
}

function renderTabs() {
  const nav = $('#serverTabs');
  const open = S.profiles.filter((p) => !p.closed);
  const groups = {};
  // un onglet independant par serveur, cote a cote ; le jeu sert seulement a l'ordre
  // et aux actions groupees
  open.forEach((p) => { (groups[p.game] = groups[p.game] || []).push(p); });
  let bulkRow = '';
  nav.innerHTML = Object.entries(groups).map(([game, items]) => {
    const g = gameOf(game);
    if (items.length >= 2 && items.some((p) => p.name === S.active)) bulkRow = `<div class="bulk"><span class="muted">Tous les serveurs ${esc(g.name)} :</span>
        <button class="btn small ghost" data-bulk="start" data-game="${game}" title="Demarrer tous les serveurs ${esc(g.name)}">Tout demarrer</button>
        <button class="btn small ghost" data-bulk="stop" data-game="${game}">Tout arreter</button>
        <button class="btn small ghost" data-bulk="restart" data-game="${game}">Tout redemarrer</button>
        <button class="btn small ghost" data-bulk="update" data-game="${game}">Tout mettre a jour</button></div>`;
    return items.map((p) => {
      const si = stateInfo(p);
      const n = p.ready && p.players != null ? `<span class="n" title="Joueurs en ligne">${p.players}</span>` : '';
      return `<div class="stab ${p.name === S.active ? 'active' : ''}" data-tab="${esc(p.name)}" title="${esc(g.name ? g.name + ' - ' : '')}${esc(si.label)}"><span class="dot ${si.cls}"></span>${osTag(p)}${esc(shownName(p))}${n}<span class="x" data-close="${esc(p.name)}" title="Fermer l'onglet (le serveur n'est pas arrete)">&times;</span></div>`;
    }).join('');
  }).join('') + bulkRow;
  $$('[data-tab]', nav).forEach((el) => el.addEventListener('click', (e) => {
    if (e.target.dataset.close) return;
    openProfile(el.dataset.tab);
  }));
  $$('[data-close]', nav).forEach((el) => el.addEventListener('click', async (e) => {
    e.stopPropagation();
    const name = el.dataset.close;
    await setClosed(profileBrief(name), true).catch((err) => toast(err.message, 'error'));
    if (S.active === name) {
      const next = S.profiles.find((p) => !p.closed && p.name !== name);
      S.active = null; S.detail = null;
      await refreshOverview();
      if (next) openProfile(next.name); else renderContent();
    } else refreshOverview();
  }));
  $$('[data-bulk]', nav).forEach((el) => el.addEventListener('click', () => bulkAction(el.dataset.game, el.dataset.bulk)));
}

async function bulkAction(game, action) {
  const words = { start: 'demarrer', stop: 'arreter', restart: 'redemarrer', update: 'mettre a jour' };
  const ok = await confirmBox('Action groupee', `Voulez-vous vraiment <b>${words[action]}</b> tous les serveurs ${esc(gameOf(game).name)} ?`, 'Oui', action === 'stop' ? 'danger' : 'primary');
  if (!ok) return;
  try {
    const r = await api('POST', '/api/bulk', { game, action });
    r.started.forEach((s) => (s.error ? toast(`${s.profile} : ${s.error}`, 'warn') : s.job && watchJob(s.job)));
    const queued = r.started.filter((s) => s.queued).length;
    if (queued) toast(`${queued} serveur(s) suivront des que les premiers repondent.`, 'info', 8000);
    toast('Action lancee sur ' + r.started.length + ' serveur(s).', 'ok');
  } catch (e) { toast(e.message, 'error'); }
}

async function openReopenDialog() {
  await refreshOverview();
  const closed = S.profiles.filter((p) => p.closed);
  if (!closed.length) { toast('Tous vos serveurs sont deja affiches.', 'ok'); return; }
  const html = closed.map((p) => `<label class="check"><input type="checkbox" value="${esc(p.name)}" checked> ${osTag(p)}&nbsp;${esc(shownName(p))} <span class="muted">&nbsp;(${esc(gameOf(p.game).name)})</span></label>`).join('');
  const names = await modal('Recharger mes serveurs', html,
    [{ label: 'Annuler', value: null, cls: 'ghost' }, { label: 'Rouvrir', cls: 'primary', value: (box) => $$('input:checked', box).map((i) => i.value) }]);
  if (!names || !names.length) return;
  for (const p of closed.filter((x) => names.includes(x.name))) await setClosed(p, false).catch(() => {});
  await refreshOverview();
  openProfile(names[0]);
}

/* ------------------------------------------------------------------ profil ouvert */
async function openProfile(name, sub) {
  const b = profileBrief(name);
  if (b && b.closed) {
    await setClosed(b, false).catch(() => {});
  }
  S.creating = false;
  S.active = name;
  if (sub) S.sub = sub;
  store('active', name);
  try {
    S.detail = await api('GET', `/api/profiles/${name}`);
  } catch (e) { toast(e.message, 'error'); S.detail = null; }
  await refreshOverview();
  const g = gameOf(S.detail?.profile.game);
  if (!subtabsFor(g).some((t) => t.id === S.sub)) S.sub = 'dash';
  renderContent();
}

async function reloadDetail() {
  if (!S.active) return;
  try { S.detail = await api('GET', `/api/profiles/${S.active}`); } catch (_) { /* garde l'ancien */ }
}

function subtabsFor(g) {
  const t = [{ id: 'dash', label: 'Tableau de bord' }, { id: 'backups', label: 'Sauvegardes' }, { id: 'config', label: 'Configuration' }];
  if (g.features.mods) t.push({ id: 'mods', label: { rust: 'Mods (Oxide)', ark: 'Mods et API' }[g.id] || 'Mods' });
  if (g.features.ark) t.push({ id: 'ark', label: 'Assistant ARK' });
  if (g.features.players) t.push({ id: 'players', label: 'Joueurs' });
  if (g.features.chat) t.push({ id: 'chat', label: 'Chat' });
  if (g.features.bans) t.push({ id: 'bans', label: 'Bannis' });
  if (g.features.console) t.push({ id: 'console', label: 'Console' });
  t.push({ id: 'settings', label: 'Parametres' });
  return t;
}

function renderContent() {
  const c = $('#content');
  const banner = $('#banner');
  if (!S.active || !S.detail) {
    banner.style.backgroundImage = '';
    $('#bannerSub').textContent = 'Gestionnaire de serveurs';
    if (S.creating || !S.profiles.length) { renderCreate(c); return; }
    c.innerHTML = '<div class="card welcome"><h2>Aucun serveur ouvert</h2><p>Choisissez un serveur en haut, ou cliquez sur « Recharger mes serveurs ».</p></div>';
    return;
  }
  const p = S.detail.profile;
  const g = gameOf(p.game);
  // barre du haut : la banniere GDS Jeux (a droite) remplace l'image du jeu, comme sur Windows
  banner.style.backgroundImage = '';
  $('#bannerSub').textContent = g.name;
  const tabs = subtabsFor(g);
  c.innerHTML = `
    <div class="server-head">
      <span class="dot" id="headDot"></span>
      <div><h2>${esc(p.name)}</h2><div class="sub">${esc(g.name)} &middot; <span class="mono">${esc(p.server_dir)}</span></div></div>
      ${g.experimental ? (g.windows ? '<span class="badge exp">EXPERIMENTAL (' + (g.proton ? 'Proton' : 'Wine') + ')</span>' : '<span class="badge exp">EXPERIMENTAL</span>') : ''}
      <span class="spacer"></span>
      <span class="badge" id="headState">-</span>
    </div>
    <div class="subtabs">${tabs.map((t) => `<div class="subtab ${t.id === S.sub ? 'active' : ''}" data-sub="${t.id}">${t.label}</div>`).join('')}</div>
    <div class="tab-body" id="tabBody"></div>`;
  applyWatermark();
  $$('[data-sub]', c).forEach((el) => el.addEventListener('click', () => {
    S.sub = el.dataset.sub;
    store('sub', S.sub);
    $$('.subtab', c).forEach((x) => x.classList.toggle('active', x === el));
    renderSub();
  }));
  renderSub();
  updateStatusParts();
}

function renderSub() {
  const body = $('#tabBody');
  const fn = { dash: renderDash, backups: renderBackups, config: renderConfig, mods: renderMods, ark: renderArk, chat: renderChat, players: renderPlayers, bans: renderBans, console: renderConsole, settings: renderSettings }[S.sub] || renderDash;
  body.innerHTML = '';
  fn(body);
}

function updateStatusParts() {
  if (!S.detail) return;
  const b = S.detail.status;
  const si = stateInfo(b);
  const dot = $('#headDot');
  if (dot) dot.className = 'dot ' + si.cls;
  const st = $('#headState');
  if (st) st.textContent = si.label;
  if (S.sub === 'dash') updateDashStatus();
}

/* ------------------------------------------------------------------ tableau de bord */
function renderDash(body) {
  const d = S.detail;
  const p = d.profile;
  const g = gameOf(p.game);
  const f = p.fields;
  const notices = [];
  if (!S.meta.linux) notices.push('<div class="notice">Mode developpement (pas sous Linux) : les serveurs ne peuvent pas vraiment etre lances ici.</div>');
  if (p.game === 'fs25') {
    const x = d.extra;
    const missing = [!x.wine && 'wine', !x.xvfb && 'xvfb-run'].filter(Boolean);
    notices.push(`<div class="notice">
      <b>Farming Simulator 25 sous Linux = experimental.</b> GIANTS ne fournit aucun serveur Linux : il tourne sous Wine.
      ${missing.length ? `<br><span class="warn-text">Manquant sur cette machine : ${missing.join(', ')} -> relancez <code>./install.sh --windows</code>.</span>` : ''}
      <br>1) Configuration : renseignez votre compte Steam (celui qui possede le jeu).
      <br>2) Une seule fois, dans un terminal sur le serveur : <code>${esc(x.steam_login_cmd)}</code> (mot de passe + code Steam Guard).
      <br>3) Installer, puis Demarrer. La partie se configure ensuite dans le panneau web de Farming :
      ${x.web_port ? `<a href="http://${location.hostname}:${x.web_port}/" target="_blank" rel="noopener">http://${esc(location.hostname)}:${x.web_port}/</a>` : ''}</div>`);
  }
  if (p.game === 'rust' && d.extra.oxide) {
    const o = d.extra.oxide;
    notices.push(`<div class="notice info"><span>Oxide (plugins) :</span> ${o.installed ? `<b>installe</b><span data-notr>${o.version ? ' - ' + esc(o.version) : ''}</span>` : '<span>non installe</span>'} &middot; <span>gestion dans l'onglet</span> <a href="#" data-goto="mods">Mods</a>.</div>`);
  }
  if (g.proton) {
    notices.push(`<div class="notice"><b>${esc(g.name)} n'a pas de serveur Linux officiel</b> : la version Windows tourne ici grace a Proton, installe automatiquement avec le jeu. Le premier demarrage est long (5 a 15 minutes).
      ${d.extra.api ? `<br><span>API et plugins :</span> ${d.extra.api.installed ? `<b>installes</b><span data-notr>${d.extra.api.version ? ' - ' + esc(d.extra.api.version) : ''}</span>${d.extra.api.enabled ? '' : ' <span>(desactives)</span>'}` : '<span>non installes</span>'} &middot; <span>onglet</span> <a href="#" data-goto="mods">Mods et API</a>.` : ''}</div>`);
  }
  const ports = ['Port', 'PublicPort', 'QueryPort', 'RCONPort', 'RESTAPIPort', 'WebPort'].filter((k) => f[k]).map((k) => `${k} ${f[k]}`).join(' &middot; ');
  const uc = d.update_check;
  body.innerHTML = `
    <div class="stack">
      ${notices.join('')}
      <div class="grid2">
        <div class="card">
          <div class="status-card"><div class="status-big"><span class="dot" id="dashDot"></span><span id="dashState">-</span></div><span class="spacer"></span><span class="muted" id="dashJob"></span></div>
          <div class="stat-row">
            <div class="stat"><div class="l">Joueurs</div><div class="v" id="stPlayers">-</div></div>
            <div class="stat"><div class="l">Memoire</div><div class="v" id="stMem">-</div></div>
            <div class="stat"><div class="l">En ligne depuis</div><div class="v" id="stUp">-</div></div>
            <div class="stat"><div class="l">Build</div><div class="v" title="Version installee (Steam)">${esc(d.buildid || '-')}</div></div>
          </div>
          <div class="btn-bar" id="dashButtons"></div>
          <div class="btn-bar" style="margin-top:8px">
            <button class="btn small ghost" data-act="check_update">Rechercher une mise a jour</button>
            <button class="btn small ghost" data-act="validate">Verifier les fichiers du jeu</button>
            <button class="btn small ghost" data-act="kill" title="A n'utiliser que si le serveur ne repond plus">Forcer l'arret</button>
            ${p.game === 'ark' ? '<button class="btn small ghost" data-act="clear_map" title="Efface le monde apres une sauvegarde de securite">Vider la carte ARK</button>' : ''}
          </div>
          ${uc ? `<p class="hint">Derniere verification ${fmtDate(uc.checked)} : ${uc.latest == null ? 'version publiee illisible' : uc.available ? `<span class="warn-text">mise a jour disponible (${esc(uc.current)} -> ${esc(uc.latest)})</span>` : '<span class="ok-text">a jour</span>'}</p>` : ''}
        </div>
        <div class="card">
          <h3>Informations</h3>
          <dl class="kv">
            <dt>Jeu</dt><dd>${esc(g.name)}</dd>
            <dt>Installe</dt><dd>${d.installed ? '<span class="ok-text">oui</span>' : '<span class="warn-text">non - cliquez sur Installer</span>'}</dd>
            <dt>Ports</dt><dd>${ports || '-'}</dd>
            ${d.extra.game_version ? `<dt>Version du jeu</dt><dd>${esc(d.extra.game_version)}</dd>` : ''}
            <dt>Dossier</dt><dd class="mono">${esc(p.server_dir)}</dd>
            <dt>Service systemd</dt><dd class="mono">${esc(d.unit)} (utilisateur)</dd>
            <dt>Dernier demarrage</dt><dd>${fmtDate(d.state.last_start)}</dd>
            <dt>Derniere sauvegarde auto</dt><dd>${fmtDate(d.state.last_auto_backup)}</dd>
            <dt>Redemarrage quotidien</dt><dd>${p.automation.daily_restart.enabled ? esc(p.automation.daily_restart.time) : 'desactive'}</dd>
            <dt>Demarrage automatique</dt><dd>${p.automation.autostart.enabled ? 'actif' : 'desactive'}</dd>
            <dt>Anticrash</dt><dd>${p.automation.anticrash.enabled ? 'actif' : 'desactive'}${d.state.crash_gave_up ? ' <span class="warn-text">(suspendu apres plantages repetes)</span>' : ''}</dd>
          </dl>
          <details style="margin-top:10px"><summary class="muted">Ligne de commande de lancement</summary><p class="mono">${esc(d.launch)}</p></details>
        </div>
      </div>
      <div class="card" id="jobCard">
        <div class="row"><h3 style="margin:0">Taches</h3><span class="spacer"></span><select id="jobSelect" style="width:auto"></select></div>
        <pre class="log short" id="jobLog"></pre>
      </div>
      <div class="card">
        <div class="row"><h3 style="margin:0">Journal du serveur</h3><span class="spacer"></span>
          <select id="logWhich" style="width:auto"><option value="game">Journal du jeu</option><option value="console">Sortie console</option></select>
          <label class="check" style="margin:0"><input type="checkbox" id="logFollow" checked> Suivre</label>
          <button class="btn small ghost" id="logRefresh">Actualiser</button></div>
        <pre class="log" id="serverLog"></pre>
      </div>
    </div>`;
  $$('[data-goto]', body).forEach((a) => a.addEventListener('click', (e) => { e.preventDefault(); S.sub = a.dataset.goto; renderContent(); }));
  $$('[data-act]', body).forEach((b) => b.addEventListener('click', () => doAction(b.dataset.act)));
  $('#logWhich').value = S.logWhich;
  $('#logWhich').addEventListener('change', (e) => { S.logWhich = e.target.value; loadLog(); });
  $('#logRefresh').addEventListener('click', loadLog);
  fillJobSelect();
  updateDashStatus();
  loadLog();
}

function updateDashStatus() {
  const d = S.detail;
  if (!d || !$('#dashButtons')) return;
  const b = d.status;
  const si = stateInfo(b);
  $('#dashDot').className = 'dot ' + si.cls;
  $('#dashState').textContent = si.label;
  const jobHtml = b.job ? `Tache en cours : ${esc(b.job.label)}${b.job.cancellable ? ' <button class="btn small warn" id="jobCancel">Annuler</button>' : ''}` : '';
  if ($('#dashJob').dataset.html !== jobHtml) {
    $('#dashJob').innerHTML = jobHtml;
    $('#dashJob').dataset.html = jobHtml;
    const id = b.job?.id;
    $('#jobCancel')?.addEventListener('click', () => api('POST', `/api/jobs/${id}/cancel`).then(refreshOverview).catch((e) => toast(e.message, 'error')));
  }
  $('#stPlayers').textContent = b.players != null ? `${b.players}${b.max_players ? ' / ' + b.max_players : ''}` : '-';
  $('#stMem').textContent = b.memory ? fmtBytes(b.memory) : '-';
  $('#stUp').textContent = b.since && b.state === 'active' ? fmtDuration(Date.now() / 1000 - b.since) : '-';
  const running = ['active', 'activating'].includes(b.state);
  const busy = !!b.job;
  const btns = [];
  if (!d.installed) {
    btns.push(`<button class="btn go" data-act="install" ${busy ? 'disabled' : ''}>Installer le serveur</button>`);
  } else {
    btns.push(`<button class="btn go" data-act="start" ${running || busy ? 'disabled' : ''}>Demarrer</button>`);
    btns.push(`<button class="btn danger" data-act="stop" ${!running || busy ? 'disabled' : ''}>Arreter</button>`);
    btns.push(`<button class="btn warn" data-act="restart" ${!running || busy ? 'disabled' : ''}>Redemarrer</button>`);
    btns.push(`<button class="btn" data-act="update" ${busy ? 'disabled' : ''} title="Jeu et API, avec redemarrage si le serveur tourne">Mettre a jour</button>`);
    btns.push(`<button class="btn" data-act="backup" ${busy ? 'disabled' : ''}>Sauvegarder maintenant</button>`);
  }
  const bar = $('#dashButtons');
  const html = btns.join('');
  if (bar.dataset.html !== html) {
    bar.innerHTML = html;
    bar.dataset.html = html;
    $$('[data-act]', bar).forEach((x) => x.addEventListener('click', () => doAction(x.dataset.act)));
  }
}

async function doAction(act) {
  const name = S.active;
  const b = S.detail?.status;
  const running = b && ['active', 'activating'].includes(b.state);
  let delay = 0;
  if (act === 'stop' || act === 'restart') {
    const word = act === 'stop' ? 'Arreter' : 'Redemarrer';
    const canWarn = gameOf(S.detail.profile.game).features.broadcast;
    const v = await modal(`${word} le serveur`, `<p>${word} <b>${esc(name)}</b> ? Les joueurs connectes seront deconnectes (le monde est sauvegarde avant).</p>
      ${canWarn ? `<label>Quand<select id="mDelay"><option value="0">Maintenant</option>${[1, 5, 10, 15, 30].map((m) => `<option value="${m}">Dans ${m} min, en prevenant les joueurs</option>`).join('')}</select></label>` : ''}`,
    [{ label: 'Annuler', value: null, cls: 'ghost' }, { label: word, cls: act === 'stop' ? 'danger' : 'warn', value: (box) => $('#mDelay', box)?.value || '0' }]);
    if (v === null) return;
    delay = +v;
  }
  if (act === 'clear_map' && !(await confirmBox('Vider la carte ARK', `Effacer le monde, les personnages et les tribus de <b>${esc(name)}</b> ? Une sauvegarde de securite est faite avant. Le serveur doit etre arrete.`, 'Vider la carte', 'danger'))) return;
  if (act === 'update' && running && !(await confirmBox('Mettre a jour', 'Le serveur tourne : il sera arrete proprement, mis a jour (jeu et API) puis relance. Continuer ?', 'Mettre a jour'))) return;
  if (act === 'kill' && !(await confirmBox('Forcer l\'arret', 'Tuer le processus sans sauvegarder ? A utiliser seulement si le serveur est bloque.', 'Forcer', 'danger'))) return;
  if (act === 'validate' && !(await confirmBox('Verifier les fichiers', 'SteamCMD va reverifier tous les fichiers du jeu (long). Le serveur doit etre arrete.', 'Verifier'))) return;
  const body = { action: act };
  if (delay) body.delay = delay;
  if (act === 'backup') {
    const label = await promptBox('Sauvegarde manuelle', 'Note (optionnel)', '', 'ex. avant wipe');
    if (label === null) return;
    if (label.trim()) body.label = label.trim();
  }
  try {
    const r = await api('POST', `/api/profiles/${name}/action`, body);
    if (r.job) { watchJob(r.job, true); toast('Tache lancee.', 'info', 2000); }
    else toast(r.message || 'OK', 'ok');
    setTimeout(refreshOverview, 400);
  } catch (e) { toast(e.message, 'error', 7000); }
}

/* ------------------------------------------------------------------ suivi des taches */
function watchJob(id, select = false) {
  if (S.watching[id]) return;
  S.watching[id] = { lines: [], status: 'running', label: '...', profile: null };
  if (select) S.selectedJob = id;
  const poll = async () => {
    const w = S.watching[id];
    try {
      const d = await api('GET', `/api/jobs/${id}?since=${w.lines.length}`);
      w.lines.push(...d.log);
      w.status = d.status; w.label = d.label; w.profile = d.profile; w.result = d.result;
      if (S.active === d.profile) { fillJobSelect(); showJobLog(); }
      if (d.status === 'running') { setTimeout(poll, 1200); return; }
      toast(`${shownName(profileBrief(d.profile)) || d.profile} - ${d.label} : ${d.result}`, d.status === 'ok' ? 'ok' : 'error', 8000);
      if (S.active === d.profile) {
        await reloadDetail();
        // on ne redessine pas un onglet ou l'utilisateur est peut-etre en train de saisir
        if (['dash', 'backups', 'mods'].includes(S.sub)) renderContent(); else updateStatusParts();
      }
      refreshOverview();
    } catch (_) { setTimeout(poll, 3000); }
  };
  poll();
}

function fillJobSelect() {
  const sel = $('#jobSelect');
  if (!sel || !S.detail) return;
  const mine = Object.entries(S.watching).filter(([, w]) => w.profile === S.active).map(([id, w]) => ({ id: +id, label: w.label, status: w.status }));
  (S.detail.jobs || []).forEach((j) => { if (!mine.some((m) => m.id === j.id)) mine.push({ id: j.id, label: j.label, status: j.status }); });
  mine.sort((a, b) => b.id - a.id);
  if (!mine.length) { sel.innerHTML = '<option>Aucune tache recente</option>'; $('#jobLog').textContent = T('Les installations, mises a jour, sauvegardes et redemarrages s\'affichent ici en direct.'); return; }
  if (!S.selectedJob || !mine.some((m) => m.id === S.selectedJob)) S.selectedJob = mine[0].id;
  const html = mine.map((m) => `<option value="${m.id}" ${m.id === S.selectedJob ? 'selected' : ''}>#${m.id} ${esc(m.label)} - ${m.status === 'running' ? 'en cours' : m.status === 'ok' ? 'termine' : 'erreur'}</option>`).join('');
  if (sel.dataset.html !== html) {
    sel.innerHTML = html; sel.dataset.html = html;
    sel.onchange = () => { S.selectedJob = +sel.value; if (!S.watching[S.selectedJob]) watchJob(S.selectedJob); showJobLog(); };
  }
  showJobLog();
}

function showJobLog() {
  const pre = $('#jobLog');
  if (!pre) return;
  const w = S.watching[S.selectedJob];
  if (!w) { if (S.selectedJob) watchJob(S.selectedJob); return; }
  const atBottom = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 20;
  pre.innerHTML = colorize(w.lines);
  if (atBottom || w.status === 'running') pre.scrollTop = pre.scrollHeight;
}

function colorize(lines) {
  return lines.map((l) => {
    const e = esc(l);
    if (/erreur|error|exception|echou|failed/i.test(l)) return `<span class="e">${e}</span>`;
    if (/attention|warning|warn/i.test(l)) return `<span class="w">${e}</span>`;
    if (/success|termine|en ligne|installe|creee|restauree/i.test(l)) return `<span class="o">${e}</span>`;
    return e;
  }).join('\n');
}

async function loadLog() {
  const pre = $('#serverLog');
  if (!pre || !S.active) return;
  try {
    const d = await api('GET', `/api/profiles/${S.active}/log?lines=400&which=${S.logWhich}`);
    const follow = $('#logFollow')?.checked;
    pre.innerHTML = d.lines.length ? colorize(d.lines) : `<span class="muted">${esc(T(`(journal vide : ${d.path})`))}</span>`;
    if (follow) pre.scrollTop = pre.scrollHeight;
  } catch (_) { /* ignore */ }
}

function refreshLiveParts() {
  if (document.hidden || !S.detail) return;
  if (S.sub === 'dash' && $('#logFollow')?.checked) loadLog();
  if (S.sub === 'chat') loadChat();
}

/* ------------------------------------------------------------------ sauvegardes */
async function renderBackups(body) {
  body.innerHTML = '<p class="muted">Chargement...</p>';
  let d;
  try { d = await api('GET', `/api/profiles/${S.active}/backups`); } catch (e) { body.innerHTML = `<p class="err">${esc(e.message)}</p>`; return; }
  const p = S.detail.profile;
  const ab = p.automation.auto_backup;
  body.innerHTML = `
    <div class="stack">
      <div class="row">
        <button class="btn primary" id="bkNew">Creer une sauvegarde</button>
        <button class="btn" id="bkVerify">Verifier l'integrite</button>
        <span class="muted"><span>${d.backups.length} sauvegarde(s)</span> &middot; ${fmtBytes(d.total_size)} &middot; <span class="mono">${esc(d.dir)}</span></span>
        <span class="spacer"></span>
        <span class="muted">Auto : ${ab.enabled ? `toutes les ${ab.interval_minutes} min, ${ab.keep} conservees` : 'desactivee'} (onglet Parametres)</span>
      </div>
      <div class="notice info">La restauration demande le serveur <b>arrete</b>. Une sauvegarde « avant restauration » de l'etat actuel est faite automatiquement d'abord : on peut toujours revenir en arriere.</div>
      <div class="card table-wrap">
        ${d.backups.length ? `<table><thead><tr><th>Date</th><th>Type</th><th>Note</th><th>Taille</th><th></th></tr></thead><tbody>
        ${d.backups.map((b) => `<tr><td>${fmtDate(b.created)}</td><td>${esc(b.reason)}</td><td>${esc(b.label || '')}</td><td>${fmtBytes(b.size)}</td>
          <td class="actions"><a class="btn small ghost" href="/api/profiles/${encodeURIComponent(S.active)}/backups/${encodeURIComponent(b.file)}/download">Telecharger</a>
          <button class="btn small warn" data-restore="${esc(b.file)}">Restaurer</button>
          <button class="btn small danger" data-del="${esc(b.file)}">Supprimer</button></td></tr>`).join('')}
        </tbody></table>` : '<p class="muted">Aucune sauvegarde pour l\'instant. Elles apparaissent ici une fois le serveur lance au moins une fois.</p>'}
      </div>
    </div>`;
  $('#bkVerify').addEventListener('click', () => { S.sub = 'dash'; renderContent(); doAction('verify_backups'); });
  $('#bkNew').addEventListener('click', () => doAction('backup'));
  $$('[data-restore]', body).forEach((b) => b.addEventListener('click', async () => {
    if (!(await confirmBox('Restaurer', `Remplacer le monde actuel par <b>${esc(b.dataset.restore)}</b> ?`, 'Restaurer', 'warn'))) return;
    try {
      const r = await api('POST', `/api/profiles/${S.active}/backups/restore`, { file: b.dataset.restore });
      watchJob(r.job, true);
      S.sub = 'dash'; renderContent();
    } catch (e) { toast(e.message, 'error', 7000); }
  }));
  $$('[data-del]', body).forEach((b) => b.addEventListener('click', async () => {
    if (!(await confirmBox('Supprimer', `Supprimer definitivement <b>${esc(b.dataset.del)}</b> ?`, 'Supprimer', 'danger'))) return;
    try { await api('DELETE', `/api/profiles/${S.active}/backups/${encodeURIComponent(b.dataset.del)}`); toast('Sauvegarde supprimee.', 'ok'); renderSub(); } catch (e) { toast(e.message, 'error'); }
  }));
}

/* ------------------------------------------------------------------ configuration */
function renderConfig(body) {
  const d = S.detail;
  const g = gameOf(d.profile.game);
  const groups = {};
  g.fields.forEach((f) => { (groups[f.group] = groups[f.group] || []).push(f); });
  const running = ['active', 'activating'].includes(d.status.state);
  const input = (f) => {
    const v = d.values[f.key] ?? '';
    const help = f.help ? `<span class="field-help">${esc(f.help)}</span>` : '';
    if (f.type === 'text') return `<label class="wide">${esc(f.label)}<textarea data-key="${f.key}" rows="3">${esc(v)}</textarea>${help}</label>`;
    if (f.type === 'password') return `<label>${esc(f.label)}<span class="pw-wrap"><input type="password" data-key="${f.key}" value="${esc(v)}" autocomplete="off"><button class="btn small ghost" type="button" data-show>Voir</button></span>${help}</label>`;
    if (f.type === 'enum') return `<label>${esc(f.label)}<select data-key="${f.key}">${(f.options.includes(String(v)) ? [] : [String(v)]).concat(f.options).map((o) => `<option value="${esc(o)}" ${o === String(v) ? 'selected' : ''}>${esc(o || '(par defaut)')}</option>`).join('')}</select>${help}</label>`;
    if (f.type === 'bool') return `<label class="check"><input type="checkbox" data-key="${f.key}" ${v ? 'checked' : ''}>${esc(f.label)}</label>`;
    return `<label>${esc(f.label)}<input ${f.type === 'int' ? 'type="number"' : f.type === 'float' ? 'type="number" step="any"' : ''} data-key="${f.key}" value="${esc(v)}" ${f.suggest ? `list="dl_${f.key}"` : ''}>${f.suggest ? `<datalist id="dl_${f.key}">${f.suggest.map((o) => `<option value="${esc(o)}">`).join('')}</datalist>` : ''}${help}</label>`;
  };
  body.innerHTML = `
    <div class="stack">
      <div class="row"><button class="btn primary" id="cfgSave">Enregistrer la configuration</button>
        ${running ? '<span class="warn-text">Le serveur tourne : redemarrez-le apres avoir enregistre.</span>' : ''}</div>
      ${Object.entries(groups).map(([grp, fields]) => `<div class="card cfg-group"><h4>${esc(grp)}</h4><div class="cfg-grid">${fields.map(input).join('')}</div></div>`).join('')}
      ${d.files.length ? `<div class="card">
        <h3>Fichiers de configuration (edition directe)</h3>
        <div class="row"><select id="rawSel" style="width:auto">${d.files.map((f) => `<option value="${esc(f.id)}">${esc(f.label)}${f.exists ? '' : ' (pas encore cree)'}</option>`).join('')}</select>
          <span class="muted mono" id="rawPath"></span><span class="spacer"></span><input id="rawFind" placeholder="Rechercher (Entree)" style="width:190px"><button class="btn" id="rawSave">Enregistrer ce fichier</button></div>
        <p class="hint">Une copie .bak horodatee est faite a chaque enregistrement.</p>
        <textarea class="code" id="rawText" spellcheck="false"></textarea></div>` : ''}
    </div>`;
  $$('[data-show]', body).forEach((b) => b.addEventListener('click', () => {
    const i = b.previousElementSibling; i.type = i.type === 'password' ? 'text' : 'password'; b.textContent = i.type === 'password' ? 'Voir' : 'Cacher';
  }));
  $('#cfgSave').addEventListener('click', async () => {
    const values = {};
    $$('[data-key]', body).forEach((el) => { values[el.dataset.key] = el.type === 'checkbox' ? el.checked : el.value; });
    try {
      const r = await api('PUT', `/api/profiles/${S.active}/fields`, { values });
      toast(r.message, 'ok');
      await reloadDetail();
    } catch (e) { toast(e.message, 'error', 8000); }
  });
  if (d.files.length) {
    const load = async () => {
      const id = $('#rawSel').value;
      try {
        const r = await api('GET', `/api/profiles/${S.active}/files/${encodeURIComponent(id)}`);
        $('#rawText').value = r.content;
        $('#rawPath').textContent = r.path;
      } catch (e) { toast(e.message, 'error'); }
    };
    $('#rawSel').addEventListener('change', load);
    $('#rawFind').addEventListener('keydown', (e) => {
      if (e.key !== 'Enter') return;
      e.preventDefault();
      const t = $('#rawText'), low = t.value.toLowerCase(), q = e.target.value.toLowerCase();
      if (!q) return;
      let i = low.indexOf(q, t.selectionEnd);
      if (i < 0) i = low.indexOf(q);
      if (i < 0) { toast('Texte introuvable dans ce fichier.', 'warn'); return; }
      t.focus();
      t.setSelectionRange(i, i + q.length);
      t.scrollTop = (low.slice(0, i).split('\n').length - 5) * t.scrollHeight / low.split('\n').length;
      e.target.focus();
    });
    $('#rawSave').addEventListener('click', async () => {
      if (!(await confirmBox('Enregistrer', 'Remplacer le contenu de ce fichier ?', 'Enregistrer'))) return;
      try { await api('PUT', `/api/profiles/${S.active}/files/${encodeURIComponent($('#rawSel').value)}`, { content: $('#rawText').value }); toast('Fichier enregistre.', 'ok'); } catch (e) { toast(e.message, 'error'); }
    });
    load();
  }
}

/* ------------------------------------------------------------------ mods */
async function renderMods(body) {
  body.innerHTML = '<p class="muted">Chargement...</p>';
  let d;
  try { d = await api('GET', `/api/profiles/${S.active}/mods`); } catch (e) { body.innerHTML = `<p class="err">${esc(e.message)}</p>`; return; }
  if (d.kind === 'fs25') return renderFsMods(body, d);
  if (d.kind === 'ark' || d.kind === 'conan') return renderIdMods(body, d);
  const o = d.oxide;
  body.innerHTML = `
    <div class="stack">
      <div class="card"><div class="row"><h3 style="margin:0">Oxide / uMod</h3>
        <span class="muted">${o.installed ? `Installe${o.version ? ' - ' + esc(o.version) : ''}` : 'Non installe (serveur vanilla)'}</span><span class="spacer"></span>
        <button class="btn ${o.installed ? '' : 'primary'}" id="oxBtn" ${S.detail.installed ? '' : 'disabled title="Installez d\'abord le serveur"'}>${o.installed ? 'Mettre a jour Oxide' : 'Installer Oxide'}</button></div>
        <p class="hint">Oxide est reinstalle automatiquement apres chaque mise a jour du jeu (une mise a jour Rust efface ses fichiers).</p></div>
      <div class="grid2">
        <div class="card">
          <h3>Rechercher sur umod.org</h3>
          <form class="row" id="umodForm"><input id="umodQ" placeholder="ex. backpacks, kits, gather" style="flex:1;width:auto"><button class="btn primary" ${o.installed ? '' : 'disabled'}>Rechercher</button></form>
          <div id="umodRes" class="table-wrap" style="margin-top:10px">${o.installed ? '' : '<p class="muted">Installez Oxide pour ajouter des plugins.</p>'}</div>
        </div>
        <div class="card">
          <div class="row"><h3 style="margin:0">Plugins installes</h3><span class="spacer"></span>
            <label class="btn small ghost" style="margin:0">Ajouter un .cs<input type="file" id="plUpload" accept=".cs" hidden ${o.installed ? '' : 'disabled'}></label></div>
          <div class="table-wrap" style="margin-top:10px">${d.plugins.length ? `<table><thead><tr><th>Plugin</th><th>Etat</th><th>Taille</th><th></th></tr></thead><tbody>
            ${d.plugins.map((pl) => `<tr><td>${esc(pl.name)}</td><td>${pl.enabled ? '<span class="ok-text">actif</span>' : '<span class="muted">desactive</span>'}</td><td>${pl.size_kb} Ko</td>
              <td class="actions"><button class="btn small" data-toggle="${esc(pl.name)}" data-en="${pl.enabled ? 0 : 1}">${pl.enabled ? 'Desactiver' : 'Activer'}</button>
              <button class="btn small danger" data-delpl="${esc(pl.name)}">Supprimer</button></td></tr>`).join('')}</tbody></table>` : '<p class="muted">Aucun plugin.</p>'}</div>
        </div>
      </div>
      ${d.configs.length ? `<div class="card"><h3>Configuration des plugins</h3>
        <div class="row"><select id="pcSel" style="width:auto">${d.configs.map((c) => `<option>${esc(c)}</option>`).join('')}</select><span class="spacer"></span><button class="btn" id="pcSave">Enregistrer</button></div>
        <textarea class="code" id="pcText" spellcheck="false" style="margin-top:8px"></textarea></div>` : ''}
    </div>`;
  $('#oxBtn').addEventListener('click', () => doAction('oxide'));
  $('#umodForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    const res = $('#umodRes');
    res.innerHTML = '<p class="muted">Recherche...</p>';
    try {
      const r = await api('GET', `/api/profiles/${S.active}/mods/search?q=${encodeURIComponent($('#umodQ').value)}`);
      res.innerHTML = r.results.length ? `<table><thead><tr><th>Plugin</th><th>Auteur</th><th>Telech.</th><th></th></tr></thead><tbody>${r.results.map((x) => `<tr><td><a href="${esc(x.url)}" target="_blank" rel="noopener"><b>${esc(x.name)}</b></a> <span class="muted">${esc(x.version)}</span><br><span class="muted">${esc(x.description)}</span></td><td>${esc(x.author)}</td><td>${(x.downloads || 0).toLocaleString(LOCALE())}</td><td class="actions"><button class="btn small primary" data-umod="${esc(x.slug)}">Installer</button></td></tr>`).join('')}</tbody></table>` : '<p class="muted">Aucun resultat.</p>';
      $$('[data-umod]', res).forEach((b) => b.addEventListener('click', async () => {
        b.disabled = true;
        try { const r2 = await api('POST', `/api/profiles/${S.active}/mods/umod`, { slug: b.dataset.umod }); toast(r2.message, 'ok'); renderSub(); } catch (err) { toast(err.message, 'error'); b.disabled = false; }
      }));
    } catch (err) { res.innerHTML = `<p class="err">${esc(err.message)}</p>`; }
  });
  $('#plUpload').addEventListener('change', (e) => uploadFile(e.target.files[0]));
  $$('[data-toggle]', body).forEach((b) => b.addEventListener('click', async () => {
    try { await api('POST', `/api/profiles/${S.active}/mods/plugin`, { name: b.dataset.toggle, enabled: b.dataset.en === '1' }); renderSub(); } catch (e) { toast(e.message, 'error'); }
  }));
  $$('[data-delpl]', body).forEach((b) => b.addEventListener('click', async () => {
    if (!(await confirmBox('Supprimer le plugin', `Supprimer <b>${esc(b.dataset.delpl)}</b> ? Sa configuration (oxide/config) est conservee.`, 'Supprimer', 'danger'))) return;
    try { await api('DELETE', `/api/profiles/${S.active}/mods/item/${encodeURIComponent(b.dataset.delpl)}`); renderSub(); } catch (e) { toast(e.message, 'error'); }
  }));
  if (d.configs.length) {
    const load = async () => {
      try { const r = await api('GET', `/api/profiles/${S.active}/mods/config/${encodeURIComponent($('#pcSel').value)}`); $('#pcText').value = r.content; } catch (e) { toast(e.message, 'error'); }
    };
    $('#pcSel').addEventListener('change', load);
    $('#pcSave').addEventListener('click', async () => {
      try { const r = await api('PUT', `/api/profiles/${S.active}/mods/config/${encodeURIComponent($('#pcSel').value)}`, { content: $('#pcText').value }); toast(r.message, 'ok', 8000); } catch (e) { toast(e.message, 'error', 8000); }
    });
    load();
  }
}

/* mods telecharges par numero : ARK (CurseForge) et Conan (Steam Workshop) */
function renderIdMods(body, d) {
  const ark = d.kind === 'ark';
  const link = (id) => (ark ? `https://www.curseforge.com/projects/${id}` : `https://steamcommunity.com/sharedfiles/filedetails/?id=${id}`);
  const site = ark ? 'https://www.curseforge.com/ark-survival-ascended' : 'https://steamcommunity.com/app/440900/workshop/';
  body.innerHTML = `
    <div class="stack">
      <div class="card">
        <div class="row"><h3 style="margin:0">Mods</h3><span class="spacer"></span>
          <a class="btn small ghost" href="${site}" target="_blank" rel="noopener">Parcourir ${ark ? 'CurseForge' : 'le Workshop'}</a>
          ${ark && d.others.length && d.mods.length ? '<button class="btn small" id="imSync">Copier vers d\'autres serveurs</button>' : ''}
          ${ark ? '' : '<button class="btn small" id="imDl">Telecharger / mettre a jour les mods</button>'}</div>
        <p class="hint">${ark ? 'ARK telecharge lui-meme les mods au demarrage.' : 'Ajoutez les numeros, puis telechargez-les (serveur arrete).'} L'ordre de la liste est l'ordre de chargement.</p>
        <form class="row" id="imForm"><input id="imId" placeholder="Numero du mod (ID)" required style="flex:1;width:auto"><input id="imName" placeholder="Nom (optionnel)" style="flex:1;width:auto"><button class="btn primary">Ajouter</button></form>
        <div class="table-wrap" style="margin-top:10px">${d.mods.length ? `<table><thead><tr><th>Mod</th><th>Etat</th><th></th></tr></thead><tbody>
          ${d.mods.map((m) => `<tr><td><a href="${link(m.id)}" target="_blank" rel="noopener">${esc(m.name || m.id)}</a> ${m.name ? `<span class="muted">${esc(m.id)}</span>` : ''}</td><td>${m.enabled ? '<span class="ok-text">actif</span>' : '<span class="muted">desactive</span>'}</td>
          <td class="actions">${ark ? `<button class="btn small" data-mop="${m.enabled ? 'disable' : 'enable'}" data-mid="${m.id}">${m.enabled ? 'Desactiver' : 'Activer'}</button>` : ''}<button class="btn small danger" data-mop="remove" data-mid="${m.id}">Retirer</button></td></tr>`).join('')}</tbody></table>` : '<p class="muted">Aucun mod.</p>'}</div>
      </div>
      ${ark ? `<div class="card"><div class="row"><h3 style="margin:0">API et plugins (AsaApi)</h3>
          <span class="muted">${d.api.installed ? `<span>Installee</span><span data-notr>${d.api.version ? ' - ' + esc(d.api.version) : ''}</span>${d.api.enabled ? '' : ' <span>- desactivee (onglet Configuration)</span>'}` : 'Non installee'}</span><span class="spacer"></span>
          <button class="btn small" id="imApi" ${S.detail.installed ? '' : 'disabled'}>${d.api.installed ? 'Mettre a jour l\'API' : 'Installer l\'API'}</button>
          <label class="btn small ghost" style="margin:0">Ajouter un plugin (.zip)<input type="file" id="imUp" accept=".zip" hidden></label></div>
        <p class="hint">Serveur arrete requis. Les configurations et bases de donnees existantes sont conservees.</p>
        ${d.plugins.length ? `<p>${d.plugins.map((x) => `<span class="badge">${esc(x.name)}</span>`).join(' ')}</p>` : '<p class="muted">Aucun plugin.</p>'}</div>` : ''}
      ${ark && d.configs.length ? `<div class="card"><h3>Configuration des plugins</h3>
        <div class="row"><select id="pcSel" style="width:auto">${d.configs.map((c) => `<option>${esc(c)}</option>`).join('')}</select><span class="spacer"></span>
          ${d.others.length ? '<button class="btn ghost" id="pcDeploy">Copier vers d\'autres serveurs</button>' : ''}<button class="btn" id="pcSave">Enregistrer</button></div>
        <textarea class="code" id="pcText" spellcheck="false" style="margin-top:8px"></textarea></div>` : ''}
    </div>`;
  const url = `/api/profiles/${S.active}`;
  const modOp = async (data) => {
    try { await api('POST', `${url}/mods/id`, data); await reloadDetail(); renderSub(); } catch (e) { toast(e.message, 'error', 7000); }
  };
  const pickServers = (title) => modal(title, d.others.map((n) => `<label class="check"><input type="checkbox" value="${esc(n)}" checked> ${esc(n)}</label>`).join(''),
    [{ label: 'Annuler', value: null, cls: 'ghost' }, { label: 'Copier', cls: 'primary', value: (box) => $$('input:checked', box).map((i) => i.value) }]);
  $('#imForm').addEventListener('submit', (e) => { e.preventDefault(); modOp({ op: 'add', id: $('#imId').value, label: $('#imName').value }); });
  $$('[data-mop]', body).forEach((b) => b.addEventListener('click', () => modOp({ op: b.dataset.mop, id: b.dataset.mid })));
  $('#imDl')?.addEventListener('click', () => { S.sub = 'dash'; renderContent(); doAction('workshop'); });
  $('#imApi')?.addEventListener('click', () => { S.sub = 'dash'; renderContent(); doAction('asaapi'); });
  $('#imUp')?.addEventListener('change', (e) => uploadFile(e.target.files[0]));
  $('#imSync')?.addEventListener('click', async () => {
    const targets = await pickServers('Copier les mods vers');
    if (!targets) return;
    try { const r = await api('POST', `${url}/ark/sync-mods`, { targets }); toast(r.message, 'ok', 8000); } catch (e) { toast(e.message, 'error', 7000); }
  });
  if ($('#pcSel')) {
    const load = async () => {
      try { const r = await api('GET', `${url}/mods/config/${encodeURIComponent($('#pcSel').value)}`); $('#pcText').value = r.content; } catch (e) { toast(e.message, 'error'); }
    };
    $('#pcSel').addEventListener('change', load);
    $('#pcSave').addEventListener('click', async () => {
      try { const r = await api('PUT', `${url}/mods/config/${encodeURIComponent($('#pcSel').value)}`, { content: $('#pcText').value }); toast(r.message, 'ok', 8000); } catch (e) { toast(e.message, 'error', 8000); }
    });
    $('#pcDeploy')?.addEventListener('click', async () => {
      const plugin = $('#pcSel').value;
      const targets = await pickServers(`Copier la configuration enregistree de ${plugin} vers`);
      if (!targets) return;
      try { const r = await api('POST', `${url}/ark/deploy-config`, { plugin, targets }); toast(r.message, 'ok', 8000); } catch (e) { toast(e.message, 'error', 7000); }
    });
    load();
  }
}

/* assistant ARK : stacks, stats, reglages et engrammes sans connaitre les noms internes */
const ARK_STATS = ['Vie', 'Endurance', 'Torpeur', 'Oxygene', 'Nourriture', 'Eau', 'Temperature', 'Poids', 'Degats melee', 'Vitesse', 'Resistance', 'Craft'];
const ARK_GROUPS = {
  PerLevelStatsMultiplier_Player: 'Joueur - gain par niveau', PlayerBaseStatMultipliers: 'Joueur - stat de base',
  PerLevelStatsMultiplier_DinoWild: 'Dino sauvage - gain par niveau', PerLevelStatsMultiplier_DinoTamed: 'Dino apprivoise - gain par niveau',
  PerLevelStatsMultiplier_DinoTamed_Add: 'Dino apprivoise - bonus additionnel', PerLevelStatsMultiplier_DinoTamed_Affinity: 'Dino apprivoise - bonus affinite',
};
async function renderArk(body) {
  body.innerHTML = '<p class="muted">Chargement...</p>';
  const name = S.active;
  const url = `/api/profiles/${name}`;
  let cat, game, gus;
  const readFiles = async () => {
    [game, gus] = (await Promise.all(['Game.ini', 'GameUserSettings.ini'].map((f) => api('GET', `${url}/files/${f}`)))).map((r) => r.content);
  };
  try {
    cat = S.arkCatalog || (S.arkCatalog = await (await fetch('/static/ark/catalog.json')).json());
    await readFiles();
  } catch (e) { body.innerHTML = `<p class="err">${esc(e.message)}</p>`; return; }
  if (S.sub !== 'ark' || S.active !== name) return;
  body.innerHTML = `
    <div class="stack">
      <div class="notice info">Tout s'enregistre directement dans les fichiers du serveur (une copie .bak est faite). Redemarrez le serveur pour appliquer.</div>
      <div class="grid2">
        <div class="card"><h3>Quantite par pile (stacks)</h3>
          <input id="skQ" placeholder="Chercher : bois, metal, sel, narcotic..."><div class="pick" id="skList" style="margin:8px 0"></div>
          <div class="row"><input id="skVal" type="number" min="1" value="10000" style="width:120px"><button class="btn primary" id="skSave">Enregistrer</button><span class="muted" id="skSel"></span></div></div>
        <div class="card"><h3>Tous les reglages ARK</h3>
          <input id="stQ" placeholder="Chercher : taming, XP, harvest, baby, structure..."><div class="pick" id="stList" style="margin:8px 0"></div>
          <div class="row"><input id="stVal" placeholder="Valeur" style="width:160px"><button class="btn primary" id="stSave">Enregistrer</button></div><p class="hint" id="stHelp"></p></div>
      </div>
      <div class="card"><h3>Multiplicateurs de stats</h3>
        <div class="row"><select id="muGrp" style="width:auto">${Object.entries(ARK_GROUPS).map(([k, v]) => `<option value="${k}">${v}</option>`).join('')}</select>
          <select id="muIdx" style="width:auto">${ARK_STATS.map((s, i) => `<option value="${i}">${s}</option>`).join('')}</select>
          <input id="muVal" type="number" step="any" min="0" value="1" style="width:110px"><button class="btn primary" id="muSave">Enregistrer</button></div></div>
      <div class="card"><div class="row"><h3 style="margin:0">Engrammes</h3><span class="muted">Cliquez pour masquer ou reactiver. Encadre rouge = masque.</span><span class="spacer"></span>
        <label class="check" style="margin:0"><input type="checkbox" id="enOff"> Masques seulement</label><input id="enQ" placeholder="Chercher : porte, tourelle, selle, tek..." style="width:260px"></div>
        <div class="engrams" id="enList" style="margin-top:10px"></div></div>
    </div>`;
  const rx = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const hit = (q, ...t) => q.toLowerCase().split(/\s+/).every((w) => t.join(' ').toLowerCase().includes(w));
  const send = async (data) => {
    try { const r = await api('POST', `${url}/ark/setting`, data); toast(r.message, 'ok'); await readFiles(); return true; } catch (e) { toast(e.message, 'error', 8000); return false; }
  };
  let sk = null, st = null;
  const stackNow = (c) => game.match(new RegExp(`ItemClassString="${c}".*?MaxItemQuantity=(\\d+)`))?.[1];
  const settingNow = (x) => (x.f === 'Game' ? game : gus).match(new RegExp(`^\\s*${rx(x.k)}\\s*=(.*)$`, 'mi'))?.[1].trim();
  // le nom exact d'abord : « bois » doit donner Bois avant Bois fongique
  // noms des objets ARK : francais si connu, sinon anglais ; en anglais, toujours le nom anglais du jeu
  const arkName = (x) => (I18N.on ? x.n : (x.fr || x.n));
  const near = (x) => { const q = $('#skQ').value.trim().toLowerCase(); const n = arkName(x).toLowerCase(); return !q ? 0 : n === q ? 0 : n.startsWith(q) ? 1 : 2; };
  const paintStacks = () => {
    const items = cat.stacks.filter((x) => hit($('#skQ').value, x.fr, x.n, x.c)).sort((x, y) => near(x) - near(y)).slice(0, 60);
    $('#skList').innerHTML = items.map((x) => `<button class="pick-item ${sk === x.c ? 'sel' : ''}" data-c="${x.c}">${esc(arkName(x))}<span class="muted">${stackNow(x.c) ? 'pile : ' + stackNow(x.c) : x.d ? 'defaut ' + esc(x.d) : ''}</span></button>`).join('') || '<p class="muted" style="padding:8px">Aucun resultat.</p>';
    $$('[data-c]', $('#skList')).forEach((b) => b.addEventListener('click', () => { sk = b.dataset.c; $('#skSel').textContent = sk; if (stackNow(sk)) $('#skVal').value = stackNow(sk); paintStacks(); }));
  };
  const paintSettings = () => {
    const items = cat.settings.map((x, i) => [x, i]).filter(([x]) => hit($('#stQ').value, x.k, x.h)).slice(0, 60);
    $('#stList').innerHTML = items.map(([x, i]) => `<button class="pick-item ${st === x ? 'sel' : ''}" data-i="${i}">${esc(x.k)}<span class="muted">${settingNow(x) != null ? 'actuel : ' + esc(settingNow(x)) : 'defaut ' + esc(x.d)}</span></button>`).join('') || '<p class="muted" style="padding:8px">Aucun resultat.</p>';
    $$('[data-i]', $('#stList')).forEach((b) => b.addEventListener('click', () => { st = cat.settings[+b.dataset.i]; $('#stVal').value = settingNow(st) ?? st.d; $('#stHelp').textContent = `${st.h} (${st.f}.ini)`; paintSettings(); }));
  };
  const paintEngrams = () => {
    const off = new Set([...game.matchAll(/OverrideNamedEngramEntries=\(EngramClassName="(\w+)",EngramHidden=True/gi)].map((m) => m[1]));
    const items = cat.engrams.filter((x) => (!$('#enOff').checked || off.has(x.c)) && hit($('#enQ').value, x.fr, x.n, x.c)).slice(0, 150);
    $('#enList').innerHTML = items.map((x) => `<button class="engram ${off.has(x.c) ? 'off' : ''}" data-c="${x.c}" title="${esc(I18N.on ? x.c : x.n)}"><img loading="lazy" alt="" src="/static/${x.i ? 'ark/icons/' + x.i : 'assets/icon.svg'}">${esc(arkName(x))}</button>`).join('') || '<p class="muted">Aucun resultat.</p>';
    $$('[data-c]', $('#enList')).forEach((b) => b.addEventListener('click', async () => {
      if (await send({ op: off.has(b.dataset.c) ? 'engram_show' : 'engram_hide', class: b.dataset.c })) paintEngrams();
    }));
  };
  const muNow = () => { const m = game.match(new RegExp(`^\\s*${$('#muGrp').value}\\[${$('#muIdx').value}\\]\\s*=(.*)$`, 'mi')); $('#muVal').value = m ? m[1].trim() : 1; };
  $('#skQ').addEventListener('input', paintStacks);
  $('#stQ').addEventListener('input', paintSettings);
  $('#enQ').addEventListener('input', paintEngrams);
  $('#enOff').addEventListener('change', paintEngrams);
  $('#muGrp').addEventListener('change', muNow);
  $('#muIdx').addEventListener('change', muNow);
  $('#skSave').addEventListener('click', async () => { if (!sk) return toast('Choisissez un objet.', 'warn'); if (await send({ op: 'stack', class: sk, value: $('#skVal').value })) paintStacks(); });
  $('#stSave').addEventListener('click', async () => { if (!st) return toast('Choisissez un reglage.', 'warn'); if (await send({ op: 'setting', class: st.k, section: st.s, file: st.f, value: $('#stVal').value })) paintSettings(); });
  $('#muSave').addEventListener('click', () => send({ op: 'stat', class: $('#muGrp').value, index: +$('#muIdx').value, value: $('#muVal').value }));
  paintStacks(); paintSettings(); paintEngrams(); muNow();
}

/* ------------------------------------------------------------------ chat */
async function loadChat() {
  const box = $('#chatBox');
  if (!box) return;
  try {
    const r = await api('GET', `/api/profiles/${S.active}/chat`);
    const html = r.messages.map((m) => `<div class="chat-line"><span class="muted">${esc(typeof m.time === 'number' ? fmtDate(m.time) : m.time)}</span> <b>${esc(m.player)}</b> : ${esc(m.message)}</div>`).join('') || '<span class="muted">Aucun message pour l\'instant.</span>';
    if (box.dataset.html !== html) { box.innerHTML = html; box.dataset.html = html; box.scrollTop = box.scrollHeight; }
  } catch (e) { box.textContent = e.message; box.dataset.html = ''; }
}

function renderChat(body) {
  body.innerHTML = `
    <div class="stack"><div class="log" id="chatBox" style="white-space:normal"></div>
      <form class="row" id="chatForm"><input id="chatMsg" placeholder="Message aux joueurs" maxlength="300" autocomplete="off" style="flex:1;width:auto"><button class="btn primary">Envoyer</button></form></div>`;
  $('#chatForm').addEventListener('submit', async (e) => {
    e.preventDefault();
    try { await api('POST', `/api/profiles/${S.active}/say`, { message: $('#chatMsg').value }); $('#chatMsg').value = ''; setTimeout(loadChat, 800); } catch (err) { toast(err.message, 'error'); }
  });
  loadChat();
}

function renderFsMods(body, d) {
  body.innerHTML = `
    <div class="stack">
      <div class="notice info">Les mods Farming (.zip) sont places dans <code>${esc(d.dir)}</code>. Activez-les ensuite pour la partie depuis le panneau web de Farming Simulator.</div>
      <div class="card"><div class="row"><h3 style="margin:0">Mods installes</h3><span class="spacer"></span>
        <label class="btn small primary" style="margin:0">Ajouter un mod (.zip)<input type="file" id="fsUpload" accept=".zip" hidden></label></div>
        <div class="table-wrap" style="margin-top:10px">${d.mods.length ? `<table><thead><tr><th>Fichier</th><th>Taille</th><th>Modifie</th><th></th></tr></thead><tbody>
        ${d.mods.map((m) => `<tr><td>${esc(m.name)}</td><td>${fmtBytes(m.size_kb * 1024)}</td><td>${fmtDate(m.modified)}</td><td class="actions"><button class="btn small danger" data-delmod="${esc(m.name)}">Supprimer</button></td></tr>`).join('')}
        </tbody></table>` : '<p class="muted">Aucun mod.</p>'}</div></div>
    </div>`;
  $('#fsUpload').addEventListener('change', (e) => uploadFile(e.target.files[0]));
  $$('[data-delmod]', body).forEach((b) => b.addEventListener('click', async () => {
    if (!(await confirmBox('Supprimer le mod', `Supprimer <b>${esc(b.dataset.delmod)}</b> ?`, 'Supprimer', 'danger'))) return;
    try { await api('DELETE', `/api/profiles/${S.active}/mods/item/${encodeURIComponent(b.dataset.delmod)}`); renderSub(); } catch (e) { toast(e.message, 'error'); }
  }));
}

async function uploadFile(file) {
  if (!file) return;
  const fd = new FormData();
  fd.append('file', file);
  toast('Envoi de ' + file.name + '...', 'info', 2000);
  try { const r = await api('POST', `/api/profiles/${S.active}/mods/upload`, fd, true); toast(r.message, 'ok'); renderSub(); } catch (e) { toast(e.message, 'error', 7000); }
}

/* ------------------------------------------------------------------ joueurs / bannis / console */
async function renderPlayers(body) {
  const g = gameOf(S.detail.profile.game);
  body.innerHTML = `
    <div class="stack">
      <div class="row"><button class="btn" id="plRefresh">Actualiser</button><span class="spacer"></span>
        ${g.features.broadcast ? `<form class="row" id="sayForm" style="flex:1;max-width:560px"><input id="sayMsg" placeholder="Message a tous les joueurs" maxlength="300" style="flex:1;width:auto"><button class="btn primary">Envoyer</button></form>` : ''}</div>
      <div class="card table-wrap" id="plList"><p class="muted">Chargement...</p></div>
    </div>`;
  const load = async () => {
    const box = $('#plList');
    try {
      const r = await api('GET', `/api/profiles/${S.active}/players`);
      box.innerHTML = r.players.length ? `<table><thead><tr><th>Joueur</th>${r.players.some((x) => x.level != null) ? '<th>Niveau</th><th>Position</th>' : ''}<th>ID</th><th>Ping</th><th>Connecte depuis</th><th></th></tr></thead><tbody>
        ${r.players.map((x) => `<tr><td><b>${esc(x.name)}</b></td>${x.level != null ? `<td>${esc(x.level)}</td><td>${esc(x.location)}</td>` : ''}<td class="mono">${esc(x.id)}</td><td>${x.ping ?? '-'}</td><td>${fmtDuration(x.connected_seconds)}</td>
        <td class="actions">${g.features.bans ? `<button class="btn small warn" data-kick="${esc(x.id)}" data-n="${esc(x.name)}">Exclure</button><button class="btn small danger" data-ban="${esc(x.id)}" data-n="${esc(x.name)}">Bannir</button>` : ''}</td></tr>`).join('')}
        </tbody></table>` : '<p class="muted">Aucun joueur connecte.</p>';
      $$('[data-kick]', box).forEach((b) => b.addEventListener('click', () => playerOp('kick', b.dataset.kick, b.dataset.n)));
      $$('[data-ban]', box).forEach((b) => b.addEventListener('click', () => playerOp('ban', b.dataset.ban, b.dataset.n)));
    } catch (e) { box.innerHTML = `<p class="muted">${esc(e.message)}</p>`; }
  };
  $('#plRefresh').addEventListener('click', load);
  const sf = $('#sayForm');
  if (sf) sf.addEventListener('submit', async (e) => {
    e.preventDefault();
    try { await api('POST', `/api/profiles/${S.active}/say`, { message: $('#sayMsg').value }); $('#sayMsg').value = ''; toast('Message envoye.', 'ok'); } catch (err) { toast(err.message, 'error'); }
  });
  load();
}

async function playerOp(op, id, name) {
  const word = op === 'kick' ? 'Exclure' : 'Bannir';
  const reason = await promptBox(`${word} ${name}`, 'Raison (affichee au joueur)', '');
  if (reason === null) return;
  try { await api('POST', `/api/profiles/${S.active}/players/${op}`, { id, reason }); toast(`${name} : ${op === 'kick' ? 'exclu' : 'banni'}.`, 'ok'); renderSub(); } catch (e) { toast(e.message, 'error'); }
}

async function renderBans(body) {
  body.innerHTML = `
    <div class="stack">
      <form class="row card" id="banForm"><input id="banId" placeholder="Identifiant du joueur (colonne ID)" style="flex:1;width:auto"><input id="banReason" placeholder="Raison" style="flex:1;width:auto"><button class="btn danger">Bannir cet ID</button></form>
      <div class="card table-wrap" id="banList"><p class="muted">Chargement...</p></div>
    </div>`;
  try {
    const r = await api('GET', `/api/profiles/${S.active}/bans`);
    const box = $('#banList');
    box.innerHTML = r.bans.length ? `<table><thead><tr><th>ID</th><th>Nom</th><th>Raison</th><th></th></tr></thead><tbody>
      ${r.bans.map((b) => `<tr><td class="mono">${esc(b.id)}</td><td>${esc(b.name)}</td><td>${esc(b.reason)}</td><td class="actions"><button class="btn small" data-unban="${esc(b.id)}">Debannir</button></td></tr>`).join('')}
      </tbody></table>` : '<p class="muted">Aucun joueur banni.</p>';
    $$('[data-unban]', box).forEach((b) => b.addEventListener('click', async () => {
      try { await api('POST', `/api/profiles/${S.active}/players/unban`, { id: b.dataset.unban }); toast('Joueur debanni.', 'ok'); setTimeout(renderSub, 800); } catch (e) { toast(e.message, 'error'); }
    }));
  } catch (e) { if ($('#banList')) $('#banList').innerHTML = `<p class="muted">${esc(e.message)}</p>`; }
  $('#banForm')?.addEventListener('submit', async (e) => {
    e.preventDefault();
    try { await api('POST', `/api/profiles/${S.active}/players/ban`, { id: $('#banId').value.trim(), reason: $('#banReason').value }); toast('Joueur banni.', 'ok'); setTimeout(renderSub, 800); } catch (err) { toast(err.message, 'error'); }
  });
}

function renderConsole(body) {
  const g = gameOf(S.detail.profile.game);
  const quick = g.quick_commands;
  body.innerHTML = `
    <div class="stack">
      <div class="notice info">${esc(g.console_help)}</div>
      <div class="row">${quick.map((q) => `<button class="btn small ghost" data-q="${q}">${q}</button>`).join('')}</div>
      <pre class="log" id="conOut"></pre>
      <form class="row" id="conForm"><input id="conCmd" class="mono" placeholder="Commande..." autocomplete="off" style="flex:1;width:auto"><button class="btn primary">Envoyer</button></form>
    </div>`;
  const out = $('#conOut');
  const paint = () => { out.innerHTML = S.consoleHistory.map((h) => `<span class="o">&gt; ${esc(h.cmd)}</span>\n${esc(h.out)}`).join('\n\n'); out.scrollTop = out.scrollHeight; };
  const send = async (cmd) => {
    if (!cmd) return;
    const entry = { cmd, out: '...' };
    S.consoleHistory.push(entry);
    if (S.consoleHistory.length > 100) S.consoleHistory.shift();
    paint();
    try { const r = await api('POST', `/api/profiles/${S.active}/command`, { command: cmd }); entry.out = r.output || T('(aucune sortie)'); } catch (e) { entry.out = T('ERREUR : ') + e.message; }
    paint();
  };
  $('#conForm').addEventListener('submit', (e) => { e.preventDefault(); const c = $('#conCmd').value.trim(); $('#conCmd').value = ''; send(c); });
  $$('[data-q]', body).forEach((b) => b.addEventListener('click', () => send(b.dataset.q)));
  paint();
  $('#conCmd').focus();
}

/* ------------------------------------------------------------------ parametres du serveur */
function renderSettings(body) {
  const p = S.detail.profile;
  const a = p.automation;
  body.innerHTML = `
    <div class="stack">
      <div class="grid2">
        <div class="card">
          <h3>Demarrage automatique</h3>
          <label class="check"><input type="checkbox" id="asEn" ${a.autostart.enabled ? 'checked' : ''}> Demarrer ce serveur quand la machine redemarre</label>
          <label class="check"><input type="checkbox" id="asOnly" ${a.autostart.only_if_running ? 'checked' : ''}> Seulement s'il tournait avant (pas si vous l'aviez arrete vous-meme)</label>
          <p class="hint">Se fait environ 30 secondes apres le lancement de GDS Jeux, donc aussi apres une mise a jour du panneau.</p>
        </div>
        <div class="card">
          <h3>Redemarrage quotidien</h3>
          <label class="check"><input type="checkbox" id="drEn" ${a.daily_restart.enabled ? 'checked' : ''}> Redemarrer chaque jour</label>
          <label>Heure (HH:MM)<input type="time" id="drTime" value="${esc(a.daily_restart.time)}"></label>
          <label>Annonces en jeu et sur Discord avant (minutes, separees par des virgules)<input id="drWarn" value="${esc(a.daily_restart.warn_minutes.join(', '))}"></label>
          <label class="check"><input type="checkbox" id="drUpd" ${a.daily_restart.update_before ? 'checked' : ''}> Installer les mises a jour (jeu + Oxide) pendant le redemarrage</label>
        </div>
        <div class="card">
          <h3>Sauvegarde automatique</h3>
          <label class="check"><input type="checkbox" id="abEn" ${a.auto_backup.enabled ? 'checked' : ''}> Activer (seulement quand le serveur tourne)</label>
          <label>Toutes les (minutes)<input type="number" min="5" id="abInt" value="${a.auto_backup.interval_minutes}"></label>
          <label>Nombre de sauvegardes automatiques conservees<input type="number" min="1" id="abKeep" value="${a.auto_backup.keep}"></label>
          <p class="hint">Les sauvegardes manuelles ne sont jamais supprimees automatiquement.</p>
        </div>
        <div class="card">
          <h3>Anticrash</h3>
          <label class="check"><input type="checkbox" id="acEn" ${a.anticrash.enabled ? 'checked' : ''}> Relancer le serveur s'il plante</label>
          <label>Delai maximal de demarrage (minutes)<input type="number" min="1" id="acGrace" value="${a.anticrash.startup_grace_minutes}"></label>
          <label>Relances maximum par heure (ensuite : alerte et pause)<input type="number" min="1" id="acMax" value="${a.anticrash.max_restarts_per_hour}"></label>
          <label class="check"><input type="checkbox" id="acResp" ${a.anticrash.check_responsive ? 'checked' : ''}> Redemarrer aussi s'il tourne mais ne repond plus</label>
          <label>Verifications ratees avant de redemarrer (une par minute)<input type="number" min="2" id="acFail" value="${a.anticrash.failures}"></label>
          <label>Delai d'arret propre (secondes)<input type="number" min="10" max="600" id="grace" value="${p.graceful_seconds}"></label>
        </div>
        ${gameOf(p.game).features.broadcast ? `<div class="card">
          <h3>Annonces automatiques en jeu</h3>
          <label class="check"><input type="checkbox" id="aaEn" ${a.auto_announce.enabled ? 'checked' : ''}> Activer</label>
          <label>Toutes les (minutes)<input type="number" min="1" id="aaInt" value="${a.auto_announce.interval_minutes}"></label>
          <label>Messages (un par ligne, envoyes chacun leur tour)<textarea id="aaMsg" rows="4">${esc(a.auto_announce.messages.join('\n'))}</textarea></label>
        </div>` : ''}
        <div class="card">
          <h3>Resume quotidien des sauvegardes</h3>
          <label class="check"><input type="checkbox" id="bsEn" ${a.backup_summary.enabled ? 'checked' : ''}> Envoyer un resume (jeu + Discord)</label>
          <label>Heure (HH:MM)<input type="time" id="bsTime" value="${esc(a.backup_summary.time)}"></label>
        </div>
        ${p.game === 'palworld' ? `<div class="card">
          <h3>IP publique automatique</h3>
          <label class="check"><input type="checkbox" id="ipEn" ${a.public_ip.enabled ? 'checked' : ''}> Tenir l'adresse IP publique a jour</label>
          <label>Verifier toutes les (minutes)<input type="number" min="5" id="ipInt" value="${a.public_ip.interval_minutes}"></label>
          <button class="btn small" id="ipNow">Verifier maintenant</button>
        </div>` : ''}
        <div class="card" style="grid-column:1/-1">
          <h3>Notifications Discord</h3>
          <label>Webhook de ce serveur (vide = webhook general des Reglages)<input id="hook" value="${esc(p.discord.webhook || '')}" placeholder="https://discord.com/api/webhooks/..."></label>
          <button class="btn small" id="hookTest">Envoyer un test</button>
          <h4 style="margin-top:16px">Texte et image de chaque message</h4>
          <p class="hint">Cliquez sur le carre pour choisir une image. Texte vide = texte d'origine. Dans les deux messages « annonce », <code>{minutes}</code> est remplace par le temps restant.</p>
          ${S.detail.discord_events.map((e) => `<div class="dc-row" data-dc="${e.id}">
            <label class="dc-img" title="Choisir une image"><img alt="" ${e.image ? `src="/api/profiles/${encodeURIComponent(p.name)}/discord/${e.id}/image?t=${Date.now()}"` : 'hidden'}><span ${e.image ? 'hidden' : ''}>+ Image</span><input type="file" accept="image/png,image/jpeg,image/gif,image/webp" hidden></label>
            <label class="dc-text">${esc(e.title)}<textarea rows="2" maxlength="2000" placeholder="${esc(e.default)}">${esc(p.discord.messages?.[e.id] || '')}</textarea></label>
            <div class="dc-btn"><button class="btn small" data-dctest>Tester</button><button class="btn small ghost" data-dcdel ${e.image ? '' : 'hidden'}>Retirer l'image</button></div>
          </div>`).join('')}
        </div>
      </div>
      <div class="row"><button class="btn primary" id="setSave">Enregistrer les parametres</button></div>
      <div class="card" style="border-color:#8a3632">
        <h3 class="err">Zone dangereuse</h3>
        <p class="muted">Supprimer le profil arrete d'abord le serveur. Les fichiers du jeu et les sauvegardes sont conserves sauf si vous cochez la case.</p>
        <label class="check"><input type="checkbox" id="delFiles"> Supprimer aussi le dossier du serveur (<span class="mono">${esc(p.server_dir)}</span>)</label>
        <button class="btn danger" id="delProfile">Supprimer ce profil</button>
      </div>
    </div>`;
  $('#setSave').addEventListener('click', async () => {
    const warn = $('#drWarn').value.split(/[,; ]+/).map((x) => parseInt(x, 10)).filter((x) => x > 0);
    const payload = {
      automation: {
        daily_restart: { enabled: $('#drEn').checked, time: $('#drTime').value || '03:55', warn_minutes: warn, update_before: $('#drUpd').checked },
        auto_backup: { enabled: $('#abEn').checked, interval_minutes: +$('#abInt').value, keep: +$('#abKeep').value },
        autostart: { enabled: $('#asEn').checked, only_if_running: $('#asOnly').checked },
        anticrash: { enabled: $('#acEn').checked, startup_grace_minutes: +$('#acGrace').value, max_restarts_per_hour: +$('#acMax').value, check_responsive: $('#acResp').checked, failures: +$('#acFail').value },
        backup_summary: { enabled: $('#bsEn').checked, time: $('#bsTime').value || '09:00' },
      },
      discord: { webhook: $('#hook').value.trim(), messages: Object.fromEntries($$('[data-dc]', body).map((r) => [r.dataset.dc, $('textarea', r).value])) },
      graceful_seconds: +$('#grace').value,
    };
    if ($('#aaEn')) payload.automation.auto_announce = { enabled: $('#aaEn').checked, interval_minutes: +$('#aaInt').value, messages: $('#aaMsg').value.split('\n') };
    if ($('#ipEn')) payload.automation.public_ip = { enabled: $('#ipEn').checked, interval_minutes: +$('#ipInt').value };
    try { await api('PUT', `/api/profiles/${S.active}/settings`, payload); toast('Parametres enregistres.', 'ok'); await reloadDetail(); } catch (e) { toast(e.message, 'error', 7000); }
  });
  $$('[data-dc]', body).forEach((row) => {
    const base = `/api/profiles/${encodeURIComponent(p.name)}/discord/${row.dataset.dc}`;
    const img = $('img', row), file = $('input[type=file]', row), del = $('[data-dcdel]', row);
    const show = (on) => {
      if (on) img.src = `${base}/image?t=${Date.now()}`; else img.removeAttribute('src');
      img.hidden = !on; $('span', row).hidden = on; del.hidden = !on;
      S.detail.discord_events.find((e) => e.id === row.dataset.dc).image = on;
    };
    file.addEventListener('change', async () => {
      if (!file.files[0]) return;
      const fd = new FormData();
      fd.append('file', file.files[0]);
      try { await api('POST', `${base}/image`, fd, true); show(true); toast('Image enregistree.', 'ok'); } catch (e) { toast(e.message, 'error', 7000); }
      file.value = '';
    });
    del.addEventListener('click', async () => {
      try { await api('DELETE', `${base}/image`); show(false); } catch (e) { toast(e.message, 'error'); }
    });
    $('[data-dctest]', row).addEventListener('click', async () => {
      try { await api('POST', `${base}/test`, { webhook: $('#hook').value.trim(), text: $('textarea', row).value }); toast('Message de test envoye sur Discord.', 'ok'); } catch (e) { toast(e.message, 'error', 7000); }
    });
  });
  $('#ipNow')?.addEventListener('click', () => doAction('public_ip'));
  $('#hookTest').addEventListener('click', async () => {
    try { await api('POST', '/api/discord/test', { webhook: $('#hook').value.trim() }); toast('Message de test envoye.', 'ok'); } catch (e) { toast(e.message, 'error', 7000); }
  });
  $('#delProfile').addEventListener('click', async () => {
    const delFiles = $('#delFiles').checked;
    const typed = await promptBox('Supprimer le profil', `Tapez « ${p.name} » pour confirmer${delFiles ? ' (le dossier du serveur sera EFFACE)' : ''}`);
    if (typed === null) return;
    try {
      const r = await api('DELETE', `/api/profiles/${encodeURIComponent(p.name)}?confirm=${encodeURIComponent(typed)}&delete_files=${delFiles}`);
      watchJob(r.job);
      toast('Suppression en cours...', 'warn');
      S.active = null; S.detail = null; store('active', null);
      setTimeout(async () => { await refreshOverview(); renderContent(); }, 1500);
    } catch (e) { toast(e.message, 'error'); }
  });
}

/* ------------------------------------------------------------------ reglages generaux */
async function openGlobalSettings() {
  let s;
  try { s = await api('GET', '/api/settings'); } catch (e) { toast(e.message, 'error'); return; }
  const html = `
    <label>Webhook Discord general (utilise par les serveurs sans webhook propre)<input id="gHook" value="${esc(s.discord_webhook)}" placeholder="https://discord.com/api/webhooks/..."></label>
    <div class="row"><button class="btn small" id="gHookTest" type="button">Envoyer un test</button></div>
    <hr style="border-color:var(--border);margin:16px 0">
    <h4>Changer le mot de passe du panneau</h4>
    <label>Mot de passe actuel<input type="password" id="gCur" autocomplete="current-password"></label>
    <label>Nouveau mot de passe (8 caracteres min.)<input type="password" id="gNew" autocomplete="new-password"></label>
    <button class="btn small" id="gPw" type="button">Changer le mot de passe</button>
    <hr style="border-color:var(--border);margin:16px 0">
    <h4>Langue / Language</h4>
    <label data-notr>Langue / Language<select id="gLang"><option value="fr"${s.language === 'en' ? '' : ' selected'}>Français</option><option value="en"${s.language === 'en' ? ' selected' : ''}>English</option></select></label>
    <p class="hint">Un seul choix pour tout : la page, les messages aux joueurs et sur Discord. / One choice for everything: the page, player messages and Discord.</p>
    <hr style="border-color:var(--border);margin:16px 0">
    <h4>Apparence</h4>
    <div class="cfg-grid">
      <label>Theme<select id="gTheme"><option value="sombre">Sombre</option><option value="clair">Clair</option></select></label>
      <label>Couleur<div class="row" style="flex-wrap:nowrap;margin-top:4px"><select id="gAccent">${ACCENT_PRESETS.map(([hex, name]) => `<option value="${hex}">${esc(name)}</option>`).join('')}<option value="autre">Autre couleur...</option></select><input type="color" id="gAccentPick" style="width:46px;padding:2px;flex:none"></div></label>
      <label>Image de fond<select id="gBg"><option value="auto">Selon le jeu du serveur</option>${(s.backgrounds || []).map((f) => `<option value="${esc(f)}">${esc(BG_NAMES[f] || f.slice(3, -4))}</option>`).join('')}<option value="aucune">Aucune image</option></select></label>
      <label>Ajustement<select id="gFit"><option value="coin">Petite, dans le coin</option><option value="coin-grand">Grande, dans le coin</option><option value="remplir">Remplir tout l'onglet</option><option value="ajuster">Ajuster a l'onglet</option><option value="centre">Centree</option></select></label>
      <label class="wide">Visibilite de l'image : <span id="gOpTxt"></span><input type="range" id="gOp" min="0" max="60" step="1"></label>
    </div>
    <div class="row"><button class="btn small" id="gLookReset" type="button">Remettre l'apparence d'origine</button></div>
    <p class="hint">Les changements se voient tout de suite ; « Enregistrer » les garde.</p>
    <hr style="border-color:var(--border);margin:16px 0">
    <h4>GDS Jeux</h4>
    <p class="muted">Version ${esc(s.version)} &middot; donnees : <span class="mono">${esc(s.data_dir)}</span><br>Serveurs : <span class="mono">${esc(s.servers_root)}</span></p>
    <button class="btn small" id="gUpd" type="button">Mettre a jour GDS Jeux</button>
    <p class="hint">Telecharge la derniere version et redemarre le panneau. Les serveurs de jeu continuent de tourner.</p>`;
  const saved = Object.assign({}, APPEARANCE_DEFAULT, s.appearance || S.appearance || {});
  const readLook = (box) => {
    const sel = $('#gAccent', box).value;
    return { theme: $('#gTheme', box).value, accent: sel === 'autre' ? $('#gAccentPick', box).value.toLowerCase() : sel,
      background: $('#gBg', box).value, background_fit: $('#gFit', box).value, background_opacity: +$('#gOp', box).value };
  };
  const p = modal('Reglages generaux', html, [{ label: 'Fermer', value: null, cls: 'ghost' }, { label: 'Enregistrer', cls: 'primary', value: (box) => ({ hook: $('#gHook', box).value.trim(), lang: $('#gLang', box).value, look: readLook(box) }) }]);
  const fillLook = (a) => {
    $('#gTheme').value = a.theme;
    const preset = ACCENT_PRESETS.some(([hex]) => hex === a.accent);
    $('#gAccent').value = preset ? a.accent : 'autre';
    $('#gAccentPick').value = a.accent;
    $('#gBg').value = a.background;
    $('#gFit').value = a.background_fit;
    $('#gOp').value = a.background_opacity;
    $('#gOpTxt').textContent = a.background_opacity + ' %';
  };
  fillLook(saved);
  const preview = () => { const a = readLook(document); $('#gOpTxt').textContent = a.background_opacity + ' %'; applyAppearance(a); };
  ['#gTheme', '#gBg', '#gFit'].forEach((id) => $(id).addEventListener('change', preview));
  $('#gOp').addEventListener('input', preview);
  $('#gAccent').addEventListener('change', () => { if ($('#gAccent').value !== 'autre') $('#gAccentPick').value = $('#gAccent').value; preview(); });
  $('#gAccentPick').addEventListener('input', () => { $('#gAccent').value = 'autre'; preview(); });
  $('#gLookReset').addEventListener('click', () => { fillLook(APPEARANCE_DEFAULT); preview(); });
  $('#gHookTest').addEventListener('click', async () => {
    try { await api('POST', '/api/discord/test', { webhook: $('#gHook').value.trim() }); toast('Test envoye.', 'ok'); } catch (e) { toast(e.message, 'error', 7000); }
  });
  $('#gPw').addEventListener('click', async () => {
    try { const r = await api('POST', '/api/password', { current: $('#gCur').value, new: $('#gNew').value }); toast(r.message, 'ok'); setTimeout(() => { location.href = '/login'; }, 1500); } catch (e) { toast(e.message, 'error'); }
  });
  $('#gUpd').addEventListener('click', async () => {
    try { const r = await api('POST', '/api/system/update'); toast(r.message, 'ok', 10000); if (r.updated) setTimeout(() => location.reload(), 30000); } catch (e) { toast(e.message, 'error', 60000); }
  });
  const res = await p;
  if (!res) applyAppearance(saved);
  if (res) {
    try {
      await api('PUT', '/api/settings', { discord_webhook: res.hook, language: res.lang, appearance: res.look });
      applyAppearance(res.look);
      toast('Reglages enregistres.', 'ok');
      // la langue change toute la page : rechargement pour l'appliquer partout
      if (res.lang !== (s.language || 'fr')) setTimeout(() => location.reload(), 600);
    } catch (e) { applyAppearance(saved); toast(e.message, 'error'); }
  }
}

boot();
