// Verifie que la traduction de la page ne tourne jamais en boucle : traduire un texte deja
// traduit donne le meme texte. Lance par test_i18n.py (si node est present).
'use strict';
const fs = require('fs');
const path = require('path');
const root = path.join(__dirname, '..');
const src = fs.readFileSync(path.join(root, 'static', 'i18n.js'), 'utf8').replace('const I18N_READY = i18nInit();', '');
const run = new Function(src + '; return { T, I18N, i18nBuild };');
const { T, I18N, i18nBuild } = run();
const tab = JSON.parse(fs.readFileSync(path.join(root, 'gdsweb', 'lang', 'en.json'), 'utf8'));
i18nBuild(tab); I18N.on = true;
let bad = 0;
for (const x of new Set([...Object.keys(tab), ...Object.values(tab)])) {
  const a = T(x);
  if (T(a) !== a) { bad++; console.log('Retraduit :', JSON.stringify(x), '->', JSON.stringify(a), '->', JSON.stringify(T(a))); }
}
if (T('Installe - 2.0') !== 'Installed - 2.0') { bad++; console.log('Installe - 2.0 ->', T('Installe - 2.0')); }
process.exit(bad ? 1 : 0);
