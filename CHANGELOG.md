# Journal des versions

## Prochaine version (pas encore publiée)

- Nouveau jeu, **expérimental** : **Valheim** (Windows et Linux). Serveur gratuit installé par SteamCMD, nom du
  monde, mot de passe, liste publique, multiplateforme, preset de difficulté ; arrêt propre par
  Ctrl+C (le monde est sauvegardé) ; sauvegardes et restauration du monde (format Valheim 1.0).
- Version Linux : SteamCMD refait un essai quand la toute première installation répond « Missing
  configuration » (la fenêtre Windows refaisait déjà jusqu'à 3 essais).

## 1.0.1

- Tout GDS Jeux suit le choix « Langue / Language » : fenêtre, questions, erreurs, messages aux
  joueurs et sur Discord, listes ARK, panneau Linux et guides (anglais au complet).
- Bouton « Exporter les reglages » (Paramètres) : copie tes réglages dans un .zip, sans rien
  modifier.
- Changement d'onglet serveur plus rapide (config.json et liste des processus lus une fois par
  rechargement).
- Nom de communauté facultatif (`CommunityName` dans le config.json à la racine) : ajouté au pied
  des messages Discord du cluster ARK et au nom du service Windows Palworld. Vide par défaut.
- Un dossier GDS Jeux relié à Git se met à jour par son bouton, sans perte : il suit sa branche,
  avance seulement si rien ne peut être perdu, et refuse sans rien toucher sinon.
- Le nom affiché est « GDS Jeux » partout (titre de la fenêtre, messages, raisons d'exclusion).

## 1.0.0 — première version publique

- Première version de GDS Jeux distribuée publiquement, sous licence GPL-3.0.
- Premier démarrage : création des réglages de l'ordinateur, détection de 7-Zip et SteamCMD,
  téléchargement de SteamCMD proposé.
- Mises à jour depuis la page publique des versions, avec ton accord, vérification SHA-256,
  copie des anciens fichiers dans `update-backups\`, et tes réglages jamais remplacés.
- Icône GDS Jeux (fenêtre, barre des tâches, zone de notification, raccourci) : l'icône GDS Jeux
  de Martin remplace l'ancienne image « Palworld Server Manager ».
- Plus d'avertissement « verbes non approuvés » au démarrage.
- Pendant une installation ou une mise à jour SteamCMD : barre qui bouge, pourcentage et étape
  quand SteamCMD les écrit, et durée écoulée.
- Premier démarrage : GDS Jeux propose de créer un raccourci sur le bureau.
- Une installation neuve démarre vide : aucun profil Palworld « Principal » créé automatiquement,
  la fenêtre « Nouveau serveur » s'ouvre au premier lancement.
- Serveur Palworld neuf : plus d'erreur « PalWorldSettings.ini introuvable » à la création ; le
  fichier est créé depuis DefaultPalWorldSettings.ini une fois le serveur installé.
- SteamCMD est lancé une première fois à vide après son téléchargement, pour que la première
  installation d'un serveur télécharge bien les fichiers du jeu.
- Bouton « Mettre à jour GDS Jeux » (onglet Paramètres) et version visible dans le titre ; message
  clair si le dépôt des versions est privé ou si Internet ne répond pas.
- Si SteamCMD ne télécharge rien au premier passage, GDS Jeux relance tout seul l'installation
  (jusqu'à 3 essais) ; le journal de chaque essai raté est gardé (update-essai1.log...).
- Fin d'installation vérifiée : si aucun fichier du jeu n'est arrivé, GDS Jeux le dit et propose
  de réessayer ; « Démarrer » sur un serveur pas encore installé explique quoi faire.
- Icône de fenêtre chargée depuis le dossier de l'application (plus de chemin fixe).
- Bouton de déploiement de la boutique ARK affiché seulement si un profil `ArkShopTest` existe.
- Changement de profil vers un serveur Palworld : plus d'erreur « ligne OptionSettings
  introuvable ». Le PalWorldSettings.ini vide que Palworld crée à son premier lancement est
  remplacé par le modèle (copie de l'ancien gardée en .bak).
- Image Discord « en ligne, API indisponible » et petites icônes ARK et Palworld remplacées par des
  images neutres : elles affichaient le nom et l'adresse d'un serveur précis.
- Raccourci du bureau : l'icône porte un nouveau nom de fichier pour que Windows n'affiche plus
  l'ancienne image gardée en mémoire. Un raccourci déjà créé est corrigé au prochain démarrage.
- Écran de démarrage : le logo GDS Jeux s'affiche dès le lancement, pendant que tout se charge. Il
  se cache quand GDS Jeux pose une question.
- Logo « GDS Jeux, gestionnaire de serveurs » de Martin : icône de la fenêtre, de la barre des
  tâches, de la zone de notification, du raccourci, et écran de démarrage. Un raccourci déjà créé
  prend le nouveau logo au prochain démarrage.
- Guide en français pour débutants (`docs/GUIDE.md`) : installation, premier serveur, connexion en
  jeu, ouverture des ports, mises à jour, dépannage et lien Discord pour l'aide.
- Boutons **Guide** et **Nous joindre** en haut de la fenêtre, à côté du nom GDS Jeux : le guide
  s'ouvre dans le navigateur (`docs/GUIDE.html`), et « Nous joindre » ouvre le serveur Discord.
- Guide en anglais (`docs/GUIDE.en.md` et `docs/GUIDE.en.html`), avec un lien entre les deux
  versions en haut de chacune. Le bouton **Guide** ouvre le français, avec le lien vers l'anglais.
- Cluster ARK (éteint par défaut) : onglet **Parametres**, groupe **Cluster ARK**, boutons
  **Creer un cluster**, **Rejoindre un cluster**, **Partager le dossier** et **Quitter le cluster**.
  Le premier GDS Jeux garde le dossier du cluster et son « pont » (`gdsjeux-cluster.json`) ; les
  autres le rejoignent par le chemin réseau et reprennent l'identifiant tout seuls. Avant chaque
  démarrage, un serveur relié vérifie que le dossier répond, sinon il ne démarre pas. Un serveur
  qui rejoue sa propre ligne de commande n'est jamais modifié.
- Démarrage automatique : « Demarrer ce serveur quand GDS Jeux s'ouvre » et « Ouvrir GDS Jeux a
  l'ouverture de la session Windows » (pour un compte Windows sans mot de passe), ou service sous
  le compte Windows (« Service sous mon compte Windows... », mot de passe jamais gardé).
- Service Windows pour un serveur autre que Palworld (ARK...) : arguments écrits tels quels pour
  NSSM, journaux dans le dossier du serveur, nom affiché propre au serveur.
- Correctif : cocher « Demarrer ce serveur quand GDS Jeux s'ouvre » enregistre seulement le réglage
  pour la prochaine ouverture de GDS Jeux ; plus aucun serveur ne démarre sur-le-champ.
- Cluster ARK : bouton « Copier le chemin pour rejoindre » (chemin réseau \\PC\partage et
  \\IP\partage, un bouton Copier pour chacun) ; après « Partager le dossier », la même fenêtre
  s'ouvre. « Rejoindre un cluster » est pré-rempli avec un chemin réseau déjà copié, sinon avec le
  dossier de cluster déjà utilisé sur ce PC.
- Cluster ARK entre deux PC sans mot de passe à taper : « Partager le dossier » crée un compte
  Windows réservé au cluster (`gdsjeux-cluster`, mot de passe aléatoire jamais affiché et gardé
  chiffré dans cluster-share.json, aucune ouverture de session possible, droits seulement sur le
  dossier, pare-feu limité aux adresses choisies). Le chemin copié porte la clé ; « Rejoindre »
  l'enregistre dans le Gestionnaire d'identification Windows. « Arreter le partage » retire tout.
- Chaque jeu porte son nom : tâches planifiées GdSJeux-<Jeu>-<Famille>-<Profil> (plus de
  « PalworldManager » pour ARK, Farming Simulator ou Rust). Une ancienne tâche PalworldManager-*
  déjà en place est reprise sous son nom, jamais renommée ; désactiver retire les deux noms.
- « Créer le service » nomme le serveur et son jeu.
