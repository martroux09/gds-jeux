# AGENTS.md — GDS Jeux

Application **WPF en PowerShell** qui gère les serveurs de jeu du host : **Palworld**, **ARK
Ascended**, **Farming Simulator 25**, **Conan Exiles**, **Rust** et **Valheim** (installation SteamCMD,
configuration, démarrage/arrêt, backups, redémarrages planifiés, surveillance anti-crash,
annonces, webhooks Discord, RCON/REST/WebSocket selon le jeu).

## Composants
```
GdSJeux.ps1                 point d'entrée GUI WPF (~120 Ko)
Modules/GdSJeuxCore.psm1    cœur logique : adaptateurs de jeu ($script:GameAdapters), config, backups
config.json                 réglages MACHINE (chemins SteamCMD, 7-Zip, Discord, intervalles…)
servers.json                liste des profils de serveurs + ActiveServer
servers/<nom>/config.json   config par profil de serveur (carte, ports, RCON, cluster, mods…)
servers_archive/            profils retirés
Invoke-*.ps1                tâches planifiées (AutoBackup, ScheduledRestart, AntiCrash, CheatWatch,
                            DamageWatch, AutoAnnounce, PublicIPCheck, BackupDailySummary)
tools/nssm.exe              création/gestion des services Windows
dev-sandbox/                bac à sable de test (profils jetables, backups de test)
Launch GdS Jeux.bat         lanceur
CHANGELOG.md                journal des versions publiées
VERSION / update.json       version installée / dépôt public lu pour les mises à jour
docs/                       guide d'installation et procédure de publication
```

## Architecture par adaptateur (à respecter absolument)
Chaque jeu est un **adaptateur** dans `$script:GameAdapters` exposant `ConfigFields` (liste
déclarative des réglages), `ReadConfigFields`, `WriteConfigFields`. L'onglet Configuration de la GUI
est **reconstruit dynamiquement par jeu** (`Build-GdSDynamicFields` / `Read-GdSDynamicFieldValues`).
→ Pour ajouter un réglage ou un jeu : passer par l'adaptateur, **ne pas** coder en dur dans la GUI.

## Règles de jeu (vérifiées contre la doc officielle — ne pas régresser)
- **ARK RCON** : `RCONEnabled` / `RCONPort` ne fonctionnent **que** via `GameUserSettings.ini`,
  **jamais** en argument de ligne de commande (`-RCONPort=` n'existe pas côté ASA). Le pré-seed
  (`GetStartCommand`) et le miroir à l'édition (`WriteConfigFields`) écrivent `ServerAdminPassword`,
  `RCONEnabled` et `RCONPort` dans le `.ini` d'un profil neuf. Ne jamais écraser un `.ini` existant.
- **ARK config complète** : édition intégrale de `GameUserSettings.ini` ET `Game.ini` avec
  sauvegarde horodatée `.bak_AAAAMMJJ_HHmmss` **avant toute écriture**. Garder ce backup.
- **ARK profils/backups** : les `.arkprofile`, `.arktribe` et `.arktributetribe` actifs vivent à la
  racine de `SavedArks\<MapName>`. `PlayerFiles` est seulement le rangement interne des backups GdS :
  à la restauration, toujours aplatir ces fichiers vers la racine et refuser deux fichiers de même
  nom. Quand le serveur tourne, forcer `SaveWorld` avant une copie externe et avant `DoExit` pour
  persister un profil fraîchement téléchargé depuis le cluster.
- **Catalogues assistant ARK** : GdS charge les instantanés hors ligne `assets/ark-stackable-items.csv`,
  `assets/ark-engram-entries.csv` et `assets/ark-config-settings.csv`, ainsi que les miniatures locales
  sous `assets/ark-engram-icons/`. Régénérer items/engrammes uniquement avec
  `tools/Update-ArkAssistantCatalogs.ps1` et les réglages avec
  `tools/Update-ArkConfigSettingsCatalog.ps1`; ne jamais ajouter une dépendance réseau au démarrage.
  La recherche de catalogue doit montrer les réglages possibles même absents des `.ini`; la recherche
  sous les éditeurs sert seulement à retrouver du texte déjà présent.
  Garder les ComboBox éditables pour les classes de mods absentes des catalogues officiels.
- **Palworld** : App ID, args de lancement, endpoints REST (kick/ban/shutdown/announce), noms de
  champs JSON validés contre `docs.palworldgame.com`. `Get/Set-PalWorldSettingsValues`.
- **ARK** : BattlEye est la protection triche utilisée; pas de `CheatWatch` ARK tant qu'aucun
  outil tiers ne produit un journal local exploitable. Les ports réels doivent rester cohérents
  entre GDS Jeux et le pare-feu Windows.
- **Rust** : un vrai serveur a validé le vrai démarrage, `server.cfg`, `-logfile`, RCON WebSocket
  `serverinfo`, `quit` et l'état `Ready`. Ne pas confondre ce `Ready` local avec une visibilité
  publique Steam : `server.queryport`/A2S et NAT doivent être validés séparément avant prod-ready.
- **Conan/FS25** : adaptateurs avancés mais chemins réels encore à prouver sur serveur sandbox
  avant usage prod (marqués expérimentaux dans le README).
- **Valheim** : pas de RCON ni d'API. Arret propre = Ctrl+C dans la console du serveur
  (`Send-GdSConsoleCtrlC` ; sous NSSM, `AppStopMethodConsole` allonge a 60 s). `-savedir` toujours
  passe (`<ServerDir>\saves`), mot de passe >= 5 caracteres et hors du nom du serveur, le jeu prend
  `Port` ET `Port+1`. Essai reel : workflow « Essai Valheim » (Windows + Ubuntu jetables).
- Assistant « Nouveau serveur » = **minimal** (Jeu + Nom + Dossier). Les réglages de jeu vivent
  uniquement dans l'onglet Configuration du profil. La création déclenche l'install SteamCMD
  (`Start-GdSServerUpdate`) ; `SteamCmdPath` (réglage machine) est hérité d'un autre profil du même
  jeu si dispo.

## Méthode de test (impérative)
- Tester **au niveau module** : importer `GdSJeuxCore.psm1`, appeler fonctions/adaptateurs.
  Pas d'accès écran dans l'env de dev → la GUI WPF ne se teste pas ici, la mise en page se confirme
  au lancement réel par l'utilisateur.
- Lancer `Run-Tests.ps1` avant chaque push : PSScriptAnalyzer + toute la suite Pester. Pester est
  épinglé en **3.4.0** par le script lui-même pour rester identique en local et dans GitHub Actions.
- **Toujours** dans `dev-sandbox/` : profils créés/supprimés jetables. Ne jamais toucher un vrai
  serveur ni laisser `servers.json` dans un état différent de celui trouvé au départ.
- Tout profil dont `ServerDir` est sous `dev-sandbox/` doit porter `Sandbox=true` : aucune annonce
  publique (`PublicLobby`), aucun service Windows, aucun automatisme et aucune action groupée par
  défaut. Les tests réels ciblent explicitement le profil sandbox par son nom.
- Sauvegardes horodatées avant toute écriture de config (même principe Palworld/ARK).

## Sécurité
- `config.json` / `servers/*/config.json` contiennent mots de passe admin, ports RCON, éventuel
  webhook Discord. Sensibles : ne pas exposer, ne pas committer en clair.
- RCON jamais ouvert sur Internet ; restreindre par firewall à l'admin.
- `Invoke-*` tournent en tâches planifiées / services (nssm) : vérifier le compte d'exécution et les
  droits (pas plus que nécessaire).

## Rangement / dette
- Sous git avec CI Windows (`.github/workflows/ci.yml`) et publication par étiquette de version
  (`release.yml`, voir `docs/PUBLIER-UNE-VERSION.md`). Les données machine et secrets restent
  exclus (`config.json`, `servers/`, `dev-sandbox/`, backups, logs) et ne doivent JAMAIS entrer dans
  le zip publié ni être remplacés par une mise à jour (`Test-GdSUpdateProtectedPath`).
- Fiabilité : `Get-GdSActiveServerEntry` se rabat sur le serveur par défaut si `ActiveServer` pointe
  un nom introuvable (évite le crash au lancement). Garder ce garde-fou.
