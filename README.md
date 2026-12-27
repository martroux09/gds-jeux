# GDS Jeux

**Le gestionnaire de serveurs de jeu, fabriqué par Martin Saint-Cyr.**

GDS Jeux est une application Windows gratuite qui installe et gère tes propres serveurs de jeu
dédiés sur ton ordinateur : installation et mises à jour par SteamCMD, configuration complète,
démarrage et arrêt, sauvegardes, redémarrages planifiés, surveillance anti-crash, annonces et
messages Discord.

| Jeu | État |
|---|---|
| Palworld | Utilisé tous les jours en production |
| ARK: Survival Ascended | Utilisé tous les jours en production (cluster, AsaApi, plugins) |
| Rust | Fonctionnel, utilisé en production (RCON WebSocket, Oxide/uMod) |
| Conan Exiles | Fonctionnel, utilisé en production |
| Farming Simulator 25 | **Expérimental** |
| Valheim | **Expérimental** (s'installe, démarre et sauvegarde sous Windows et Ubuntu ; pas encore essayé avec des joueurs) |
| Minecraft | À venir (pas encore dans GDS Jeux, sur demande) |

N'importe quel jeu qui offre des serveurs dédiés peut être ajouté sur demande.

## Ton installation t'appartient

Chaque installation est **complètement indépendante**. Tes réglages, tes profils de serveurs, tes
mots de passe et tes sauvegardes restent sur ton ordinateur. GDS Jeux ne les envoie nulle part et
ne communique avec aucune autre installation.

Le seul accès Internet que GDS Jeux fait pour lui-même est de **lire** la page publique des versions
pour savoir si une nouvelle version existe. Il te demande toujours avant de l'installer.

## GDS Jeux peut rester fermé

Tes serveurs continuent de tourner quand tu fermes la fenêtre de GDS Jeux, et les automatismes aussi
(redémarrages, sauvegardes, annonces). Sous Windows, ce sont des tâches planifiées Windows ; sous
Linux, des services systemd. Ouvre GDS Jeux seulement pour régler ou surveiller tes serveurs.

*GDS Jeux can stay closed: your servers and automations (restarts, backups, announcements) keep
running after you close the window, as Windows scheduled tasks on Windows and systemd services on
Linux.*

## Installation rapide

1. Télécharge le fichier `GdSJeux-Windows-x.y.z.zip` dans la section **Releases** de ce dépôt.
2. Fais un clic droit sur le zip, **Propriétés**, coche **Débloquer**, puis **OK**.
3. Décompresse-le dans un dossier à toi, par exemple `C:\GdSJeux`.
4. Double-clique sur **Launch GdS Jeux.bat**.
5. Au premier démarrage, GDS Jeux crée tes réglages, te propose de télécharger SteamCMD, puis
   te demande de créer ton premier serveur. Il démarre vide : aucun serveur n'est créé à ta place.

**Linux (Ubuntu)** : télécharge `GdSJeux-Linux-x.y.z.tar.gz`, puis suis la section 15 du guide
(installation en une commande, panneau web dans ton navigateur).

Le guide complet, étape par étape, est dans [docs/GUIDE.md](docs/GUIDE.md).
English guide: [docs/GUIDE.en.md](docs/GUIDE.en.md).

## Prérequis

- Windows 10 ou 11 (ou Windows Server) avec PowerShell 5.1, déjà inclus dans Windows.
- [SteamCMD](https://developer.valvesoftware.com/wiki/SteamCMD) : GDS Jeux peut le télécharger pour toi.
- [7-Zip](https://www.7-zip.org/) pour compresser les sauvegardes (recommandé).
- Les droits administrateur pour créer les services Windows des serveurs (NSSM, fourni dans `tools\`).

## Mises à jour

Au démarrage, GDS Jeux regarde s'il existe une version plus récente. Si oui, il te le demande.
Quand tu acceptes :

- le fichier est téléchargé et son empreinte SHA-256 est vérifiée ;
- les anciens fichiers du programme sont gardés dans `update-backups\` ;
- tes réglages (`config.json`, `servers.json`, `servers\`), tes sauvegardes et tes journaux ne sont
  jamais touchés.

Pour ne plus vérifier au démarrage, crée un fichier `update-settings.json` à côté de `GdSJeux.ps1` :

```json
{ "CheckOnStartup": false }
```

## Sécurité

- `config.json` et `servers\*\config.json` contiennent tes mots de passe admin, tes ports RCON et ton
  webhook Discord. Ne les partage jamais.
- N'ouvre **jamais** les ports RCON ou API sur Internet : seulement les ports de jeu et de requête.

## Architecture (pour les curieux)

```
GdSJeux.ps1                 application WPF (interface)
Modules/GdSJeuxCore.psm1    cœur : adaptateurs de jeu, config, sauvegardes, RCON/API, mises à jour
config.json                 réglages de CET ordinateur (créé au premier démarrage)
servers.json                liste de tes profils de serveurs
servers/<nom>/config.json   réglages d'un profil
Invoke-*.ps1                tâches planifiées (sauvegarde auto, redémarrage, anti-crash...)
tools/nssm.exe              création des services Windows
Tests/                      tests Pester (.\Run-Tests.ps1)
```

Chaque jeu est un **adaptateur** dans `$script:GameAdapters`. Pour ajouter un réglage ou un jeu,
on passe par l'adaptateur, jamais par du code en dur dans l'interface. Voir [AGENTS.md](AGENTS.md).

## Licence

GDS Jeux, fabriqué par Martin Saint-Cyr. Copyright (C) 2026 Martin Saint-Cyr.

Ce logiciel est libre : tu peux le redistribuer et le modifier selon les termes de la
**Licence publique générale GNU, version 3** (GPL-3.0), voir le fichier [LICENSE](LICENSE).
Toute version modifiée qui est distribuée doit rester sous la même licence, avec son code source,
et garder la mention de l'auteur d'origine.

GDS Jeux n'est affilié ni à Pocketpair (Palworld), ni à Studio Wildcard (ARK), ni à Facepunch
(Rust), ni à Funcom (Conan Exiles), ni à GIANTS Software (Farming Simulator), ni à Valve (Steam).
Les noms de jeux appartiennent à leurs propriétaires.
