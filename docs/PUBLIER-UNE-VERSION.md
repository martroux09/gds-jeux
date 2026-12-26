# Publier une nouvelle version (pour le mainteneur)

Les installations de tout le monde regardent la page **Releases** du dépôt indiqué dans
`update.json`. Publier une version, c'est donc ce qui déclenche la mise à jour chez les autres.

1. Fais tes changements et vérifie : `.\Run-Tests.ps1` doit être tout vert.
2. Augmente le numéro dans `VERSION` (ex. `1.0.0` -> `1.0.1`) et ajoute une ligne dans
   `CHANGELOG.md`.
3. Envoie tes changements sur GitHub (commit puis push sur `main`).
4. Crée l'étiquette de version et envoie-la :

   ```
   git tag v1.0.1
   git push origin v1.0.1
   ```

5. Le workflow **Publier une version** (`.github/workflows/release.yml`) vérifie que l'étiquette
   correspond à `VERSION`, lance les tests, fabrique `GdSJeux-Windows-1.0.1.zip` et son fichier
   `.sha256`, puis crée la version sur la page Releases.

Sans les deux fichiers (le zip ET son `.sha256`), les installations ne proposent pas la mise à jour.

Pour fabriquer le zip à la main sans publier : `.\tools\New-GdSReleasePackage.ps1` (résultat dans
`dist\`).

## Si le nom du dépôt change

Change `Repository` dans `update.json`, puis publie une version. Les installations qui ont déjà
cette version suivront le nouveau dépôt.

## Après une modification du guide

Le bouton **Guide** ouvre `docs/GUIDE.html` (français), qui a un lien vers `docs/GUIDE.en.html`
(anglais). Quand tu modifies `docs/GUIDE.md` ou `docs/GUIDE.en.md`, refais les deux pages :

```
pandoc docs/GUIDE.md -s --metadata pagetitle="Guide de GDS Jeux" --metadata lang=fr --css=tools/guide.css --embed-resources --lua-filter=tools/guide-liens.lua -o docs/GUIDE.html
pandoc docs/GUIDE.en.md -s --metadata pagetitle="GDS Jeux Guide" --metadata lang=en --css=tools/guide.css --embed-resources --lua-filter=tools/guide-liens.lua -o docs/GUIDE.en.html
```
