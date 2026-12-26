/* GDS Jeux - langue de la page (Reglages > Langue / Language). Francais par defaut.
   La table vient de /api/lang (meme fichier que le serveur, gdsweb/lang/en.json). Les textes
   affiches sont traduits a mesure qu'ils apparaissent : meme regle que le serveur (texte exact,
   texte a trous {0}, ligne par ligne). Jamais traduits : champs de saisie, journaux du jeu,
   console, fichiers, et tout ce qui est marque data-notr. */
'use strict';

const I18N = { on: false, lang: 'fr', table: Object.create(null), tpl: [], out: new Set() };
// ce que la page a deja traduit elle-meme : jamais retraduit (evite toute boucle avec l'observateur)
const I18N_DONE = new WeakMap();
const I18N_SKIP = new Set(['TEXTAREA', 'INPUT', 'SCRIPT', 'STYLE', 'CODE', 'PRE', 'SELECT_NOTR']);

function i18nNorm(s) { return String(s).replace(/[ \t\n\r]+/g, ' ').trim(); }

function i18nBuild(tab) {
  const full = Object.create(null);
  const tpl = [];
  for (const [fr, en] of Object.entries(tab)) {
    if (!(fr in full)) full[fr] = en;
    const core = i18nNorm(fr);
    if (core && !(core in full)) full[core] = String(en).trim();
    if (/\{\d\}/.test(fr)) {
      const parts = core.split(/(\{\d\})/);
      let pat = '', lit = 0; const order = [];
      for (const part of parts) {
        const m = /^\{(\d)\}$/.exec(part);
        if (m) { pat += '([\\s\\S]*?)'; order.push(+m[1]); } else { pat += part.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); lit += part.length; }
      }
      if (lit >= 3) tpl.push({ rx: new RegExp('^' + pat + '$'), en: String(en).trim(), order, lit });
    }
  }
  tpl.sort((a, b) => b.lit - a.lit);
  const out = new Set();
  for (const en of Object.values(tab)) { out.add(String(en)); out.add(i18nNorm(en)); }
  I18N.table = full; I18N.tpl = tpl; I18N.out = out;
}

function T(text, depth = 0) {
  if (!I18N.on || text == null) return text;
  const s = String(text);
  if (!s.trim()) return s;
  const tab = I18N.table;
  if (s in tab) return tab[s];
  const core = i18nNorm(s);
  if (core in tab) {
    const lead = s.match(/^\s*/)[0], trail = s.match(/\s*$/)[0];
    return lead + tab[core] + trail;
  }
  if (I18N.out.has(s) || I18N.out.has(core)) return s;
  if (depth > 2) return s;
  for (const t of I18N.tpl) {
    const m = t.rx.exec(core);
    if (!m) continue;
    let out = t.en;
    t.order.forEach((n, i) => { out = out.split('{' + n + '}').join(T(m[i + 1], depth + 1)); });
    const lead = s.match(/^\s*/)[0], trail = s.match(/\s*$/)[0];
    return lead + out + trail;
  }
  if (s.includes('\n')) return s.split('\n').map((l) => (l.trim() ? T(l, depth + 1) : l)).join('\n');
  if (core.length > 1 && core[0] !== core[0].toUpperCase()) {
    const cap = core[0].toUpperCase() + core.slice(1);
    if (cap in tab && tab[cap]) { const v = tab[cap]; return s.replace(core, v[0].toLowerCase() + v.slice(1)); }
  }
  return s;
}

function i18nSkip(el) {
  for (let e = el; e && e.nodeType === 1; e = e.parentElement) {
    if (I18N_SKIP.has(e.tagName) || e.hasAttribute('data-notr') || e.isContentEditable) return true;
  }
  return false;
}

function i18nNode(node) {
  if (node.nodeType === 3) {
    const p = node.parentElement;
    if (!p || i18nSkip(p)) return;
    const v = node.nodeValue;
    if (I18N_DONE.get(node) === v) return;
    const t = T(v);
    if (t !== v) { node.nodeValue = t; I18N_DONE.set(node, t); }
    return;
  }
  if (node.nodeType !== 1 || i18nSkip(node)) {
    if (node.nodeType === 1 && node.tagName === 'INPUT' && !node.closest('[data-notr]')) i18nAttrs(node);
    if (node.nodeType === 1 && node.tagName === 'TEXTAREA' && !node.closest('[data-notr]')) i18nAttrs(node);
    return;
  }
  i18nAttrs(node);
  const walker = document.createTreeWalker(node, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
  let n = walker.nextNode();
  while (n) {
    if (n.nodeType === 3) i18nNode(n);
    else if (i18nSkip(n)) { if (n.tagName === 'INPUT' || n.tagName === 'TEXTAREA') i18nAttrs(n); }
    else i18nAttrs(n);
    n = walker.nextNode();
  }
}

function i18nAttrs(el) {
  if (!el.getAttribute) return;
  let done = I18N_DONE.get(el);
  for (const a of ['title', 'placeholder', 'aria-label', 'alt']) {
    const v = el.getAttribute(a);
    if (!v || (done && done[a] === v)) continue;
    const t = T(v);
    if (t !== v) { if (!done) { done = {}; I18N_DONE.set(el, done); } done[a] = t; el.setAttribute(a, t); }
  }
  if (el.tagName === 'INPUT' && (el.type === 'button' || el.type === 'submit') && el.value) {
    const t = T(el.value); if (t !== el.value) el.value = t;
  }
}

async function i18nInit() {
  try {
    const r = await fetch('/api/lang');
    const d = await r.json();
    I18N.lang = d.language || 'fr';
    if (I18N.lang === 'fr' || !d.table) return;
    i18nBuild(d.table);
    I18N.on = true;
  } catch (_) { return; }
  document.documentElement.lang = I18N.lang;
  document.title = T(document.title);
  i18nNode(document.body);
  new MutationObserver((muts) => {
    for (const m of muts) {
      if (m.type === 'characterData') i18nNode(m.target);
      else if (m.type === 'attributes') { if (!i18nSkip(m.target) || m.target.tagName === 'INPUT') i18nAttrs(m.target); }
      else m.addedNodes.forEach(i18nNode);
    }
  }).observe(document.body, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['title', 'placeholder', 'aria-label'] });
}

const I18N_READY = i18nInit();
