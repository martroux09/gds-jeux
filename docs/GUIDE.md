# Guide de GDS Jeux

*[English version](GUIDE.en.md)*

GDS Jeux t'aide à installer et à gérer tes propres serveurs de jeu sur un ordinateur Windows
(ou Ubuntu : voir la section 15).
Ce guide te mène de zéro jusqu'à ton premier serveur où tes amis peuvent se connecter.

Chaque installation de GDS Jeux est indépendante : elle ne communique avec aucune autre, et tes
réglages restent sur ton ordinateur.

## 1. Ce qu'il te faut

- Un ordinateur sous **Windows 10 ou 11**, allumé pendant que tes amis jouent.
- De la place sur le disque : un serveur de jeu prend souvent de 5 à 30 Go.
- Une connexion Internet.
- **7-Zip** (gratuit), pour les sauvegardes : [7-zip.org](https://www.7-zip.org/).

Tu n'as pas besoin d'installer SteamCMD toi-même : GDS Jeux te propose de le télécharger.

Jeux pris en charge : **Palworld**, **ARK: Survival Ascended**, **Rust**. **Conan Exiles**,
**Farming Simulator 25** et **Valheim** sont encore à l'essai.

## 2. Installer GDS Jeux

1. Télécharge le fichier `GdSJeux-Windows-x.y.z.zip` (la dernière version).
2. Clic droit sur le zip, **Propriétés**. En bas de l'onglet **Général**, coche **Débloquer**,
   puis **OK**. Sans ça, Windows peut bloquer le programme.
3. Clic droit sur le zip, **Extraire tout**, et choisis un dossier simple, par exemple
   `C:\GdSJeux`.

Évite les dossiers synchronisés comme OneDrive ou Dropbox : les serveurs écrivent beaucoup de
fichiers.

## 3. Premier démarrage

1. Dans `C:\GdSJeux`, double-clique sur **Launch GdS Jeux.bat**.
2. Le logo GDS Jeux s'affiche pendant le chargement.
3. Une fenêtre de bienvenue s'ouvre. GDS Jeux prépare les réglages de ton ordinateur.
4. Il te propose de télécharger **SteamCMD**, l'outil gratuit de Valve qui télécharge les
   serveurs de jeu. Réponds **Oui**. Il s'installe dans `C:\GdSJeux\steamcmd`.
5. Il te propose de créer un **raccourci sur le bureau**. Réponds **Oui** si tu le veux.
6. Si 7-Zip n'est pas trouvé, installe-le, puis indique son chemin dans l'onglet **Parametres**.

En haut de la fenêtre, à côté du nom GDS Jeux, le bouton **Guide** ouvre ce guide et le bouton
**Nous joindre** ouvre le serveur Discord pour poser une question.

Ensuite, lance GDS Jeux avec le raccourci du bureau ou avec
**Launch GdS Jeux (silencieux).vbs**, qui ne montre pas de fenêtre noire.

Conseil : pour les sauvegardes automatiques et le démarrage avec Windows, lance GDS Jeux en
administrateur (clic droit sur **Launch GdS Jeux.bat**, **Exécuter en tant qu'administrateur**).

**Langue / Language** : GDS Jeux est en français au départ. Pour tout passer en anglais, va dans
l'onglet **Parametres**, groupe **GDS Jeux**, choisis **English** dans **Langue / Language**, puis
ferme et relance GDS Jeux. Ce seul choix change tout : la fenêtre, les questions et les messages
d'erreur, et les messages envoyés aux joueurs en jeu et sur Discord (annonces de redémarrage,
sauvegardes, alertes). Les fichiers de configuration des jeux et les journaux ne changent pas.

## 4. Créer ton premier serveur

GDS Jeux démarre vide. Au premier lancement, la fenêtre **Nouveau serveur** s'ouvre toute seule.

1. Choisis le jeu.
2. Donne un nom à ton serveur, sans espace, par exemple `MonPalworld`.
3. Choisis un **dossier vide** pour ce serveur, par exemple `C:\Serveurs\MonPalworld`.
4. Valide. GDS Jeux télécharge le serveur avec SteamCMD.

Pendant le téléchargement, une barre bouge, avec le pourcentage et le temps écoulé. La première
installation peut prendre de 5 à 30 minutes selon le jeu et ta connexion. Si SteamCMD ne
télécharge rien du premier coup, GDS Jeux recommence tout seul (jusqu'à 3 essais).

Pour ajouter un autre serveur plus tard, clique sur le **+** dans la barre des onglets en haut.

### 4.1 Passer d'un autre gestionnaire à GDS Jeux

Tu as déjà un serveur installé avec un autre gestionnaire (par exemple ASA Server Manager) ?
GDS Jeux peut le reprendre dans son dossier actuel, sans tout réinstaller. Ton monde et tes
réglages restent dans le dossier du serveur.

1. **Arrête le serveur** dans l'ancien gestionnaire.
2. **Coupe les automatismes de l'ancien gestionnaire** : redémarrages planifiés, sauvegardes,
   mises à jour automatiques, et le service Windows ou la tâche planifiée qui démarre le serveur.
   Sinon, les deux gestionnaires se disputent le même serveur. Le plus simple : ferme l'ancien
   gestionnaire et ne le relance plus.
3. **Fais une copie de sécurité** du dossier du serveur ailleurs sur ton disque, ou au moins du
   dossier du monde (`ShooterGame\Saved` pour ARK, `Pal\Saved` pour Palworld).
4. Dans GDS Jeux, clique sur le **+**, choisis le même jeu et, à
   **Dossier d'installation du serveur**, choisis le **dossier actuel** du serveur (pas un
   dossier vide). GDS Jeux passe SteamCMD sur ce dossier : il met le serveur à jour sans effacer
   ton monde.
5. **Avant le premier démarrage**, ouvre l'onglet **Configuration** et règle : la carte (ARK), le
   nom du serveur, le nombre de joueurs, les ports, les mots de passe et la liste des mods. À
   chaque démarrage, GDS Jeux donne ses propres valeurs au serveur pour le nom, le nombre de
   joueurs, les ports et (pour ARK) les mods actifs : sans réglage, ce sont celles de GDS Jeux, pas
   celles de l'ancien gestionnaire. Garde les mêmes ports qu'avant pour ne rien changer dans ton
   routeur. Tes autres réglages (fichiers `.ini`) restent tels quels.
6. Démarre le serveur avec **Demarrer**, connecte-toi et vérifie que ton monde est là.
7. Remets tes automatismes dans GDS Jeux : sauvegardes, redémarrage quotidien, anti-crash
   (section 10) et démarrage automatique (section 11).

Ces étapes suivent ce que fait GDS Jeux ; elles n'ont pas été essayées avec chaque gestionnaire.
Garde ta copie de sécurité tant que tout n'est pas vérifié.

## 5. Démarrer et arrêter ton serveur

Dans l'onglet **Tableau de bord** :

- **Demarrer** lance le serveur. Attends une à deux minutes avant de te connecter.
- **Arreter** le ferme proprement, en sauvegardant le monde.
- **Redemarrer** fait les deux.
- **Mettre a jour** télécharge la dernière version du jeu serveur. Fais-le quand le jeu reçoit une
  mise à jour, sinon tes amis ne pourront plus se connecter.

## 6. Régler ton serveur

Dans l'onglet **Configuration**, tu changes le nom du serveur, le mot de passe pour entrer, le
mot de passe admin, le nombre de joueurs et les ports. Enregistre, puis redémarre le serveur
pour que les changements comptent.

Note le **port de jeu** affiché ici : tu en as besoin pour te connecter et pour ouvrir l'accès à
tes amis.

## 7. Te connecter en jeu

Dans le jeu, cherche le menu pour rejoindre un serveur par adresse (souvent « Rejoindre un
serveur » ou « Connexion directe »), puis entre l'adresse et le port, séparés par `:`.

- **Sur le même ordinateur** que le serveur : `127.0.0.1:port`, par exemple `127.0.0.1:8211`.
- **Sur un autre ordinateur de ta maison** : l'adresse locale de l'ordinateur serveur, par exemple
  `192.168.1.50:8211`. Pour la trouver, ouvre l'invite de commandes, tape `ipconfig` et lis la
  ligne **Adresse IPv4**.
- **Pour tes amis par Internet** : ton adresse publique (le site
  [ifconfig.me](https://ifconfig.me) te la montre) avec le port, après avoir fait l'étape 8.

## 8. Ouvrir l'accès à tes amis

Il faut deux choses : autoriser le port dans le pare-feu de Windows, et le rediriger dans ton
routeur.

**Pare-feu Windows**

1. Ouvre le menu Démarrer et tape **Pare-feu Windows Defender avec fonctions avancées**.
2. Clique sur **Règles de trafic entrant**, puis **Nouvelle règle**.
3. Choisis **Port**, puis **UDP**, et entre ton port de jeu (et ton port de requête s'il y en a
   un dans l'onglet **Configuration**).
4. Choisis **Autoriser la connexion**, coche les trois cases, et donne un nom, par exemple
   `GDS Jeux MonPalworld`.

Si tu préfères une commande, ouvre PowerShell **en administrateur** et adapte le port :

```powershell
New-NetFirewallRule -DisplayName "GDS Jeux MonPalworld" -Direction Inbound -Protocol UDP -LocalPort 8211 -Action Allow
```

**Routeur**

Dans la page de ton routeur (souvent `192.168.1.1` ou l'application de ton fournisseur Internet),
cherche **Redirection de ports** et redirige le même port, en UDP, vers l'adresse locale de ton
ordinateur serveur (celle de `ipconfig`).

N'ouvre **jamais** les ports RCON ou API sur Internet : ils servent seulement à GDS Jeux pour
parler à ton serveur.

### 8.1 Valheim (expérimental)

Valheim est encore à l'essai : il s'installe, démarre, s'arrête et sauvegarde, mais il n'a pas
encore été essayé avec des joueurs. Le serveur Valheim est gratuit : GDS Jeux le télécharge par SteamCMD, sans compte Steam.

- **Mot de passe** : Valheim en exige un d'au moins 5 caractères, qui ne fait pas partie du nom
  du serveur. GDS Jeux en crée un à la création ; tu le changes dans **Configuration**.
- **Monde** : le champ **Nom du monde** choisit le monde chargé. Un nom qui n'existe pas encore
  crée un nouveau monde au prochain démarrage. Les mondes sont gardés dans le dossier `saves` du
  serveur.
- **Ports** : Valheim utilise le port de jeu (2456 par défaut) **et le suivant** (2457). Ouvre les
  deux, en UDP, dans le pare-feu et le routeur (étape 8).
- **Se connecter** : dans Valheim, **Rejoindre une partie**, puis **Ajouter un serveur** avec
  l'adresse et le port de jeu, par exemple `192.168.1.50:2456`.
- **Multiplateforme** : la case **Multiplateforme (Xbox / Game Pass)** laisse entrer les joueurs
  Xbox et Game Pass, sans redirection de ports. GDS Jeux ne peut alors plus lire le nombre de
  joueurs.
- **Arrêt** : **Arreter** envoie à Valheim le même Ctrl+C que dans sa fenêtre : il sauvegarde le
  monde, puis s'arrête.
- Valheim n'a pas de console à distance : la liste des joueurs, l'exclusion et les messages en jeu
  ne sont pas offerts. Le nombre de joueurs reste « inconnu » pour un serveur privé (il ne répond
  pas à la requête Steam). Pour bannir quelqu'un, ajoute son identifiant (ID Steam) à
  `saves\bannedlist.txt` ; les administrateurs vont dans `saves\adminlist.txt`.

## 9. Changer de serveur

Chaque serveur a son propre onglet dans la barre du haut. Clique sur un onglet pour passer à ce
serveur : chacun garde son propre dossier et ses propres réglages. Le **x** sur un onglet le
cache sans rien effacer.

## 10. Sauvegardes et automatismes

- Onglet **Sauvegardes** : bouton **Sauvegarder maintenant**, et retour à une sauvegarde.
- Onglet **Parametres** : sauvegardes automatiques et leur durée de conservation, redémarrage
  quotidien avec mise à jour, anti-crash qui relance un serveur bloqué, et messages Discord avec
  l'adresse de ton propre webhook.

Ces automatismes tournent en tâches planifiées Windows : ils continuent même quand la fenêtre de
GDS Jeux est fermée.

## 11. Démarrage automatique

Dans l'onglet **Parametres**, groupe **Demarrage automatique** :

- **Service Windows** (bouton **Creer le service** du **Tableau de bord**) : le serveur démarre avec
  l'ordinateur, même sans ouvrir GDS Jeux. Il faut lancer GDS Jeux en administrateur.
- **Sans service** : coche **Demarrer ce serveur quand GDS Jeux s'ouvre** et
  **Ouvrir GDS Jeux a l'ouverture de la session Windows**. Si Windows ouvre ta session tout seul,
  tout repart après un redémarrage de l'ordinateur. GDS Jeux réessaie pendant environ
  5 minutes si le réseau ou le PC du cluster ne répond pas encore.

## 12. Cluster ARK (relier des serveurs ARK)

Un cluster relie plusieurs serveurs ARK : les joueurs transfèrent leur personnage, leurs objets et
leurs dinos d'une carte à l'autre par l'obélisque. Les serveurs peuvent être sur le même PC, sur
deux PC de la même maison, ou sur deux PC dans des maisons différentes reliées par un VPN.

C'est éteint par défaut : rien ne change pour un serveur tant que tu ne le relies pas. Un serveur
ajouté à GDS Jeux depuis une installation existante (qui rejoue sa propre ligne de commande)
n'est jamais modifié.

### 12.1 Avant de commencer

- Choisis le **PC du cluster** : celui qui garde le dossier commun. Il doit rester allumé, sinon
  les serveurs des autres PC refusent de démarrer.
- Sur le PC du cluster, lance GDS Jeux **en administrateur** (clic droit sur le raccourci,
  **Exécuter en tant qu'administrateur**) : c'est nécessaire pour **Partager le dossier**.
- Installe GDS Jeux et tes serveurs ARK sur chaque PC, comme aux sections 2 à 5.
- Tous les boutons du cluster sont dans l'onglet **Parametres** du serveur ARK, groupe
  **Cluster ARK**.

### 12.2 Cas 1 : tous les serveurs sur le même PC

1. Choisis un premier serveur ARK et clique sur **Creer un cluster...**. Choisis un dossier, par
   exemple `C:\GdSJeux\cluster-ark`. GDS Jeux crée le dossier, un identifiant et un petit fichier
   `gdsjeux-cluster.json` : c'est le pont. Ce serveur est relié tout de suite.
2. Choisis le deuxième serveur ARK, clique sur **Rejoindre un cluster...** et donne le même
   dossier.
3. Redémarre les deux serveurs.

Pas besoin de partage ni d'administrateur dans ce cas.

### 12.3 Cas 2 : deux PC dans le même réseau (même maison)

**Sur le PC du cluster**

1. Fais **Creer un cluster...** comme au cas 1.
2. Clique sur **Partager le dossier...**. GDS Jeux demande depuis quelles adresses l'autre PC peut
   joindre le partage. Garde la valeur proposée (les réseaux privés seulement, jamais Internet),
   ou écris l'adresse de l'autre PC (par exemple `192.168.1.25`).
3. GDS Jeux crée un compte Windows réservé au cluster, `gdsjeux-cluster`, avec un long mot de
   passe au hasard que personne ne voit ni ne tape. Ce compte ne peut ouvrir aucune session (ni à
   l'écran, ni en bureau à distance) et touche seulement au dossier du cluster. GDS Jeux ouvre
   aussi le pare-feu Windows pour le partage, seulement depuis les adresses choisies.
4. Une fenêtre s'ouvre avec les chemins réseau. Clique sur **Copier** à côté du chemin avec
   l'**adresse IP** du PC (par exemple `\\192.168.1.20\cluster-ark`). Le bouton
   **Copier le chemin pour rejoindre** rouvre cette fenêtre quand tu veux.
5. Apporte ce chemin sur l'autre PC, par exemple en le collant dans un bureau à distance ou dans un
   message privé à toi-même. Le chemin copié contient la clé du compte réservé : ne le colle
   jamais dans un salon public.

**Sur l'autre PC**

1. Choisis le serveur ARK et clique sur **Rejoindre un cluster...**. Le chemin est déjà proposé
   s'il est dans le presse-papiers ; sinon, colle-le. GDS Jeux garde la clé dans le Gestionnaire
   d'identification de Windows, lit le pont et règle tout seul l'identifiant et le dossier.
2. Démarre le serveur avec GDS Jeux (voir 12.5).
3. Fais un essai : transfère un personnage ou un objet d'un PC à l'autre par l'obélisque.

### 12.4 Cas 3 : deux PC dans des réseaux différents (VPN)

Il te faut d'abord un VPN qui relie les deux PC (par exemple WireGuard ou Tailscale). GDS Jeux ne
crée pas le VPN. Vérifie que l'autre PC voit bien le PC du cluster à travers le VPN (une commande
`ping` vers son adresse VPN doit répondre).

Ensuite, les étapes sont celles du cas 2, avec trois différences :

- À **Partager le dossier...**, écris l'adresse VPN de l'autre PC (par exemple `10.8.0.3`) ou le
  réseau du VPN (par exemple `10.8.0.0/24`). Si ton VPN donne des adresses qui commencent par
  `100.` (Tailscale, par exemple), écris l'adresse de l'autre PC : elle ne fait pas partie des
  réseaux privés proposés par défaut.
- Copie le chemin avec l'**adresse VPN** du PC du cluster (par exemple `\\10.8.0.1\cluster-ark`),
  jamais celui avec le nom du PC : le nom passe rarement d'un réseau à l'autre.
- Le VPN doit laisser passer le trafic entre les deux PC (route entre les deux réseaux). Le
  partage de fichiers (port 445) reste dans le VPN : ne l'ouvre **jamais** sur Internet dans ton
  routeur.

### 12.5 Démarrer les serveurs reliés

- Démarre le serveur avec le bouton **Demarrer** de GDS Jeux, ou coche
  **Demarrer ce serveur quand GDS Jeux s'ouvre** et
  **Ouvrir GDS Jeux a l'ouverture de la session Windows** pour qu'il reparte après un redémarrage.
- Sur l'autre PC, la clé sert aux serveurs lancés par GDS Jeux sous ta session Windows. Un service
  Windows qui tourne sous « Système » ne la voit pas : n'utilise pas **Creer le service** pour ce
  serveur. Si ton compte Windows a un mot de passe, **Service sous mon compte Windows...** est
  possible : Windows te demande ton mot de passe une fois, GDS Jeux le donne au service et ne le
  garde pas.
- Avant chaque démarrage, GDS Jeux vérifie que le dossier du cluster répond. S'il ne répond pas, le
  serveur ne démarre pas et un message explique pourquoi : sinon, ARK démarrerait avec un dossier
  local et les transferts sembleraient disparaître.

### 12.6 Défaire un cluster

- **Quitter le cluster** (sur n'importe quel serveur) : délie ce serveur. Sur l'autre PC, la clé
  est retirée quand plus aucun serveur ne s'en sert.
- **Arreter le partage** (sur le PC du cluster, en administrateur) : enlève le partage, le compte
  réservé et sa règle de pare-feu. GDS Jeux retire seulement ce qu'il a créé lui-même. Le dossier
  du cluster et ses fichiers restent.

### 12.7 Si ça ne marche pas

**« Il faut lancer GDS Jeux en tant qu'administrateur… »**
Ferme GDS Jeux et relance-le avec **Exécuter en tant qu'administrateur**.

**« Adresses invalides… »**
Écris une adresse IP (`192.168.1.25`) ou un réseau (`192.168.1.0/24`), séparés par des virgules.

**« Un partage nomme cluster-ark existe deja pour un autre dossier… »**
Un ancien partage porte déjà ce nom. Retire-le dans **Gestion de l'ordinateur**,
**Dossiers partagés**, **Partages**, puis refais **Partager le dossier...**.

**« Partage du cluster, étape « … » : … »**
Le message nomme l'étape qui a bloqué. Clique sur **Arreter le partage**, puis refais
**Partager le dossier...**. Si l'erreur revient, garde le message complet pour demander de l'aide.

**« Dossier de cluster introuvable ou injoignable » (à Rejoindre)**
Vérifie, dans l'ordre : le PC du cluster est allumé ; le VPN est connecté (cas 3) ; le chemin
utilise l'adresse IP et non le nom du PC ; l'adresse de l'autre PC fait partie de celles données à
**Partager le dossier...** (sinon, refais-le avec la bonne adresse).

**« Ce dossier n'est pas un cluster GDS Jeux… »**
Le dossier choisi ne contient pas le pont. Crée d'abord le cluster sur le PC du cluster, puis
utilise le chemin copié.

**« Le serveur n'a pas ete demarre, pour ne pas perdre les transferts du cluster… »**
Le PC du cluster est éteint ou le partage ne répond pas. Rallume-le ou reconnecte le VPN, puis
redémarre le serveur.

**« Ce serveur rejoue sa propre ligne de commande capturee… »**
Ce serveur a été ajouté depuis une installation existante : GDS Jeux ne change pas sa ligne de
commande. Ajoute toi-même `-clusterid` et `-ClusterDirOverride` dans cette ligne.

**Les transferts n'apparaissent pas de l'autre côté**
Les deux serveurs doivent être reliés au même cluster et redémarrés après. Démarre-les avec GdS
Jeux, pas en service « Système », sur l'autre PC.

### 12.8 Essais conseillés

1. Deux serveurs ARK de test sur le PC du cluster, reliés. Transfère un personnage et un dino par
   l'obélisque, dans les deux sens.
2. Un serveur de test sur l'autre PC, relié par le chemin réseau. Transfère d'un PC à l'autre.
3. Débranche le réseau de l'autre PC et démarre son serveur : il doit refuser avec un message
   clair.
4. Redémarre l'autre PC : son serveur doit repartir tout seul et voir le dossier du cluster.

## 13. Mettre à jour GDS Jeux

Au démarrage, GDS Jeux te prévient quand une nouvelle version existe et te demande avant de
l'installer. Tu peux aussi vérifier quand tu veux : onglet **Parametres**, bouton
**Mettre a jour GDS Jeux**. La version installée est affichée à côté du bouton et dans le titre de
la fenêtre.

Tes réglages, tes serveurs et tes sauvegardes ne sont jamais remplacés. Les anciens fichiers du
programme sont gardés dans `update-backups\`. La mise à jour ne coupe pas tes serveurs de jeu.

## 14. Dépannage

**Le serveur ne s'installe pas ou « exécutable introuvable »**
GDS Jeux réessaie déjà tout seul. Si ça ne marche toujours pas, clique sur **Mettre a jour** dans
le **Tableau de bord**. Vérifie aussi l'espace libre sur ton disque.

**Windows bloque le programme au lancement**
Tu as oublié de débloquer le zip. Refais l'étape 2 avec un nouveau téléchargement.

**Mes amis ne voient pas le serveur**
Vérifie que le serveur est démarré, que le pare-feu et le routeur laissent passer le bon port
(étape 8), et que ton ami entre bien ton adresse publique avec le port. Certains fournisseurs
Internet bloquent les connexions entrantes : dans ce cas, appelle-les.

**Mes amis ne peuvent plus se connecter après une mise à jour du jeu**
Arrête le serveur, clique sur **Mettre a jour**, puis redémarre-le.

**Les sauvegardes automatiques ne se créent pas**
Lance GDS Jeux en administrateur, puis réactive les sauvegardes automatiques dans
**Parametres**.

**Où trouver les journaux**
- `gdsjeux-crash.log` dans le dossier de GDS Jeux : erreurs au démarrage.
- `gdsjeux-update.log` : historique des mises à jour de GDS Jeux.
- Le dossier de chaque serveur contient ses propres journaux.

**Besoin d'aide ? Rejoins le serveur Discord**
Clique sur **Nous joindre** en haut de la fenêtre, ou ouvre ce lien :
[Rejoindre le serveur Discord de GDS Jeux](https://discord.gg/XmEFgNcSGw)

## 15. Version Linux (Ubuntu)

GDS Jeux existe aussi pour Ubuntu (24.04 conseillé). Sur Linux, c'est une page web : GDS Jeux tourne
sur la machine Ubuntu, et tu l'ouvres dans ton navigateur depuis n'importe quel ordinateur de ta
maison.

| Jeu | Sous Linux |
|---|---|
| Palworld | Serveur Linux natif |
| Rust | Serveur Linux natif |
| Valheim | Serveur Linux natif (**expérimental**) |
| ARK Ascended, Conan Exiles, Farming Simulator 25 | **Expérimental, non testé** (sous Proton ou Wine) |

**Installer**

1. Télécharge `GdSJeux-Linux-x.y.z.tar.gz` dans la section **Releases** du dépôt.
2. Dans un terminal, avec ton compte normal (pas root) :

   ```bash
   tar -xzf GdSJeux-Linux-*.tar.gz -C ~
   cd ~/gds-jeux-linux
   ./install.sh
   ```

3. Le script installe ce qu'il faut (il demande ton mot de passe Ubuntu pour `sudo`), puis te
   demande de choisir le **mot de passe du panneau**.
4. À la fin, il affiche l'adresse à ouvrir, par exemple `http://192.168.1.30:8001`. Ouvre-la dans ton
   navigateur et connecte-toi avec le mot de passe du panneau.

GDS Jeux démarre tout seul avec la machine. Chaque serveur de jeu tourne à part : redémarrer ou
mettre à jour le panneau ne coupe jamais une partie en cours.

**Langue / Language**

Dans la page, **Reglages**, choisis **English** dans **Langue / Language**, puis
**Enregistrer** : la page se recharge en anglais. Comme sous Windows, ce choix vaut aussi pour les
messages envoyés aux joueurs et sur Discord.

**Ton premier serveur**

1. Clique sur **Creer un profil**, choisis **Palworld** ou **Rust** et donne-lui un nom.
2. Dans son **Tableau de bord**, clique sur **Installer** (quelques minutes, environ 3 Go pour
   Palworld), puis sur **Demarrer**.
3. La pastille passe au vert quand le serveur est prêt.

**Accès pour tes amis**

- Redirige dans ton routeur seulement les ports **UDP** du jeu vers la machine Ubuntu : Palworld
  8211, Rust 28015 et 28016 (valeurs par défaut), comme à la section 8.
- Le panneau répond seulement à ton réseau local et aux VPN (Tailscale compris). Une connexion
  venant d'Internet est refusée, même avec le bon mot de passe. N'ouvre **jamais** le port 8001 dans
  ton routeur.

**Mettre à jour**

Dans la page, **Reglages**, bouton **Mettre a jour GDS Jeux**, ou dans le terminal :
`./gds.sh maj`. Tes profils, ton mot de passe et tes sauvegardes (dossier `data/`) ne sont jamais
touchés, et l'ancienne version est gardée dans `data/update-backups/`.

**Commandes utiles** (dans `~/gds-jeux-linux`)

- `./gds.sh statut` : état du panneau et des serveurs en cours.
- `./gds.sh journal` : journal du panneau en direct.
- `./gds.sh motdepasse` : changer le mot de passe du panneau.
- `./gds.sh redemarrer` : redémarrer le panneau (les serveurs de jeu continuent de tourner).

**Si ça ne marche pas**

- **La page ne s'ouvre pas** : vérifie que tu utilises l'adresse affichée à la fin de
  l'installation, et que `./gds.sh statut` dit « active ».
- **« Acces refuse : GDS Jeux accepte seulement les connexions du reseau local ou d'un VPN »** : tu
  te connectes depuis Internet. Connecte-toi depuis ta maison ou à travers ton VPN.
- **Le port 8001 est déjà utilisé** : relance l'installation avec `./install.sh --port 8002`.

## Désinstaller

1. Arrête tes serveurs et désactive leurs automatismes dans **Parametres**.
2. Ferme GDS Jeux et supprime son dossier. Tes dossiers de serveurs restent là où tu les as mis.
