# GDS Jeux pour Linux (Ubuntu)

Version Linux de **GDS Jeux**, avec une interface web : tu l'ouvres dans ton navigateur, depuis
n'importe quel ordinateur de ta maison.

- **Créer un profil** et **Recharger mes serveurs** dans la barre du titre ;
- un **onglet par serveur**, avec une pastille rouge / jaune / verte ;
- dans chaque serveur : **Tableau de bord** (Installer, Démarrer, Arrêter, Redémarrer, Mettre à jour,
  Sauvegarder, suivi en direct), **Sauvegardes**, **Configuration**, **Mods**, **Joueurs**, **Bannis**,
  **Console** et **Paramètres** (démarrage automatique, redémarrage quotidien, sauvegarde auto,
  anticrash, Discord).

| Jeu | Sous Linux |
|---|---|
| Palworld | Serveur Linux natif, piloté par l'API REST officielle |
| Rust | Serveur Linux natif, RCON WebSocket, Oxide/uMod |
| Valheim | **Expérimental** : serveur Linux natif, arrêt propre par Ctrl+C (pas de console à distance dans ce jeu) |
| ARK Ascended | **Expérimental, non testé** : serveur Windows sous Proton |
| Conan Exiles | **Expérimental, non testé** : serveur Windows sous Proton |
| Farming Simulator 25 | **Expérimental, non testé** : sous Wine, demande un compte Steam qui possède le jeu |

## Installation

1. Télécharge `GdSJeux-Linux-x.y.z.tar.gz` dans la section **Releases** du dépôt.
2. Décompresse et installe, avec ton compte normal (pas root) :

```bash
tar -xzf GdSJeux-Linux-*.tar.gz -C ~
cd ~/gds-jeux-linux
./install.sh
```

Le script installe les paquets (sudo), crée l'environnement Python, demande le **mot de passe du
panneau**, installe le service `gds-web` (il démarre tout seul avec la machine) et affiche l'adresse
à ouvrir, par exemple `http://192.168.1.30:8001`.

Pour les jeux expérimentaux sans serveur Linux : `./install.sh --windows` (ajoute Wine).

## Commandes utiles

```bash
./gds.sh statut       # état du panneau + serveurs de jeu en cours
./gds.sh journal      # journal du panneau en direct
./gds.sh verifier     # y a-t-il une nouvelle version ?
./gds.sh maj          # installer la nouvelle version (aussi possible depuis Réglages dans la page)
./gds.sh motdepasse   # changer le mot de passe
./gds.sh redemarrer   # redémarrer le panneau (les serveurs de jeu continuent de tourner)
```

## Comment ça marche

- Chaque serveur de jeu tourne dans sa propre unité systemd utilisateur `gds-<nom>` : redémarrer ou
  mettre à jour le panneau ne coupe jamais un serveur.
- Tes données (profils, mot de passe, SteamCMD, sauvegardes) sont dans `data/`. Une mise à jour ne
  les touche jamais ; l'ancien code est gardé dans `data/update-backups/`.
- Les mises à jour viennent de la page **Releases** publique : archive et empreinte SHA-256
  vérifiées, aucun compte ni clé demandé.
- Serveurs installés par défaut dans `~/serveurs/<nom>`, sauvegardes dans `data/sauvegardes/<nom>`.

## Réseau et sécurité

- Le panneau demande un mot de passe et répond **seulement** au réseau local et aux VPN
  (10.x, 172.16-31.x, 192.168.x, 100.64-127.x pour Tailscale). Une connexion venant d'Internet est
  refusée, même avec le bon mot de passe.
- N'ouvre **jamais** le port du panneau (8001) ni le port RCON dans ton routeur.
- Pour tes amis, redirige seulement les ports **UDP** du jeu vers la machine : Palworld 8211,
  Rust 28015 et 28016 (valeurs par défaut).
- Pour autoriser un autre réseau : ajoute `"allowed_networks": "10.20.0.0/16"` dans
  `data/settings.json`.

## Développement

```bash
python3 -m venv .venv && .venv/bin/python -m pip install -r requirements.txt pytest httpx
.venv/bin/python -m pytest -q
```

Licence GPL-3.0, voir le fichier LICENSE. GDS Jeux, fabriqué par Martin Saint-Cyr.
