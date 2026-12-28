#Requires -Version 5.1
# Coeur de logique pour GDS Jeux - gestion de serveurs dedies multi-jeux (Palworld, ARK: Survival
# Ascended, Farming Simulator 25, Conan Exiles, Rust).
# Aucune fonction ici ne touche a l'UI : tout est reutilisable en script ou en GUI.

$script:NssmPath = Join-Path $PSScriptRoot '..\tools\nssm.exe'

# ---------------------------------------------------------------------------
# Multi-serveurs : registre de profils (servers.json) + resolution dynamique
# du "serveur actif". Get-GdSConfig/Save-GdSConfig et les fichiers d'etat/logs
# par-serveur passent tous par ces fonctions au lieu de chemins fixes - le
# serveur "Principal" (celui qui existait avant le multi-serveurs) garde ses
# fichiers exactement a leur emplacement actuel (racine du projet, ex-PalManager),
# aucun changement visible pour lui. Un nouveau profil vit sous servers\<Nom>\.
# ---------------------------------------------------------------------------

$script:ServersRegistryPath = Join-Path $PSScriptRoot '..\servers.json'
$script:ActiveServerName = $null
$script:ActiveServerNameIsPinned = $false

function Get-GdSServersRegistry {
    # Version publique : une installation neuve demarre SANS aucun serveur (la version d'origine
    # creait un profil Palworld 'Principal' pointant sur config.json). La personne cree son premier
    # serveur au premier lancement (voir Test-GdSHasUsableProfile et GdSJeux.ps1).
    if (-not (Test-Path -LiteralPath $script:ServersRegistryPath)) {
        $default = [PSCustomObject]@{
            Servers      = @()
            ActiveServer = ''
        }
        $default | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:ServersRegistryPath -Encoding UTF8
        return $default
    }
    Get-Content -LiteralPath $script:ServersRegistryPath -Raw | ConvertFrom-Json
}

function Save-GdSServersRegistry {
    param([Parameter(Mandatory)]$Registry)
    $Registry | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:ServersRegistryPath -Encoding UTF8
}

function Get-GdSActiveServerName {
    if ($script:ActiveServerName) { return $script:ActiveServerName }
    $registry = Get-GdSServersRegistry
    $script:ActiveServerName = $registry.ActiveServer
    return $script:ActiveServerName
}

function Set-GdSActiveServer {
    param([Parameter(Mandatory)][string]$Name)
    $registry = Get-GdSServersRegistry
    if (-not ($registry.Servers | Where-Object { $_.Name -eq $Name })) {
        throw "Serveur '$Name' introuvable dans servers.json."
    }
    $script:ActiveServerName = $Name
    $script:ActiveServerNameIsPinned = $false
    $registry.ActiveServer = $Name
    Save-GdSServersRegistry -Registry $registry
}

function Set-GdSActiveServerInProcess {
    <#
      Definit le serveur "actif" UNIQUEMENT pour CE processus (le cache memoire deja utilise par
      Get-GdSActiveServerName), SANS jamais ecrire dans servers.json - a utiliser par les scripts
      de taches planifiees (Invoke-*.ps1 : AutoBackup, CheatWatch, DamageWatch, AntiCrash,
      AutoAnnounce, PublicIPCheck, ScheduledRestart, BackupDailySummary), executes comme des
      processus INDEPENDANTS de la fenetre GDS Jeux, a la place de Set-GdSActiveServer.

      BUG REEL trouve et corrige en testant (2026-08-30) : les 8 scripts ci-dessus appelaient tous
      Set-GdSActiveServer, qui PERSISTE le changement dans servers.json - un processus separe
      (Windows Task Scheduler) modifiait donc le fichier partage que la fenetre GDS Jeux relit a
      CHAQUE tick de son minuteur (3s). Confirme par test reel : une tache planifiee simulee dans
      un Job PowerShell separe pour un AUTRE profil que celui actif faisait bien basculer
      `ActiveServer` dans servers.json - dans la vraie fenetre live, cela aurait fait sauter
      l'onglet actif de l'utilisateur vers ce profil dans les 3 secondes suivantes, SANS qu'il ait
      cliqué quoi que ce soit (n'importe quel profil avec CheatWatch/AutoBackup/etc. actif a
      un intervalle de quelques minutes aurait pu perturber une session live en cours).
    #>
    param([Parameter(Mandatory)][string]$Name)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $entry) {
        throw "Serveur '$Name' introuvable dans servers.json."
    }
    if (-not (Test-GdSProfileConfigExists -Entry $entry)) {
        throw "Impossible d'epingler le serveur '$Name' dans ce processus : son config.json est introuvable."
    }
    $script:ActiveServerName = $Name
    # Un nom passe explicitement par une tache/job est une CIBLE, pas une preference d'UI. Si son
    # fichier disparait ensuite, Get-GdSActiveServerEntry doit echouer ferme au lieu de rediriger
    # silencieusement l'action vers un autre serveur et de reecrire servers.json.
    $script:ActiveServerNameIsPinned = $true
}

function Set-GdSProfileClosed {
    <# Marque un profil "ferme" (Closed=true) ou le rouvre (Closed=false) dans servers.json.
       Un profil ferme reste enregistre tel quel (config/dossier/taches planifiees intacts,
       contrairement a Remove-GdSServerProfileAndArchive qui est destructif) mais disparait de la
       bande d'onglets de la GUI - see Build-ServerTabs, qui filtre sur ce champ - et ne peut donc
       plus etre demarre depuis GDS Jeux tant qu'il n'est pas rouvert (bouton "Profils fermes"). #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Closed)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $entry) { throw "Serveur '$Name' introuvable dans servers.json." }
    if ($entry.PSObject.Properties['Closed']) { $entry.Closed = $Closed } else { $entry | Add-Member -NotePropertyName Closed -NotePropertyValue $Closed }
    Save-GdSServersRegistry -Registry $registry
}

function Test-GdSProfileConfigExists {
    <# $true si le config.json d'une entree du registre existe reellement sur disque - utilise
       par Get-GdSActiveServerEntry pour detecter un profil dont le dossier a disparu (supprime
       manuellement en dehors de GDS Jeux, installation jamais terminee, etc.). #>
    param([Parameter(Mandatory)]$Entry)
    $path = if ([System.IO.Path]::IsPathRooted($Entry.ConfigPath)) { $Entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($Entry.ConfigPath)" }
    Test-Path -LiteralPath $path
}

function Test-GdSHasUsableProfile {
    <# $true si au moins un profil du registre a son config.json sur disque. Sans profil utilisable,
       la fenetre principale ne peut pas s'afficher : GdSJeux.ps1 fait creer le premier serveur. #>
    $registry = Get-GdSServersRegistry
    foreach ($entry in @($registry.Servers)) {
        if ($entry -and (Test-GdSProfileConfigExists -Entry $entry)) { return $true }
    }
    return $false
}

function Get-GdSActiveServerEntry {
    $registry = Get-GdSServersRegistry
    $name = Get-GdSActiveServerName
    $entry = $registry.Servers | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($entry -and -not (Test-GdSProfileConfigExists -Entry $entry)) { $entry = $null }
    if (-not $entry) {
        if ($script:ActiveServerNameIsPinned) {
            throw "Le serveur '$name' epingle pour ce processus n'a plus de configuration valide. Action annulee sans fallback vers un autre profil."
        }
        # ActiveServer pointe vers un nom absent du registre (entree retiree sans mettre a jour
        # ActiveServer) OU vers une entree dont le config.json a disparu du disque (dossier
        # supprime manuellement en dehors de GDS Jeux - trouve le 2026-08-29 : Get-GdSConfig
        # plantait tout le lancement de l'appli au demarrage des que ActiveServer pointait vers un
        # profil dans ce cas) - dans les deux cas, plutot que de planter tout le lancement de
        # l'appli sans recours facile, on se rabat sur un AUTRE profil avec un config.json qui
        # existe vraiment (par defaut si possible) et on corrige ActiveServer en consequence.
        $fallback = $registry.Servers | Where-Object { $_.Name -ne $name -and $_.IsDefault -and (Test-GdSProfileConfigExists -Entry $_) } | Select-Object -First 1
        if (-not $fallback) { $fallback = $registry.Servers | Where-Object { $_.Name -ne $name -and (Test-GdSProfileConfigExists -Entry $_) } | Select-Object -First 1 }
        if (-not $fallback) { throw "Aucun serveur avec une configuration valide trouve dans servers.json." }
        Set-GdSActiveServer -Name $fallback.Name
        return $fallback
    }
    $entry
}

function Get-GdSActiveServerConfigPath {
    $entry = Get-GdSActiveServerEntry
    if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { return $entry.ConfigPath }
    Join-Path $PSScriptRoot "..\$($entry.ConfigPath)"
}

function Get-GdSServerDataPath {
    <# Chemin d'un fichier d'etat/journal propre au serveur actif : racine du projet
       (emplacement actuel, inchange) pour le serveur par defaut, sous servers\<Nom>\ sinon. #>
    param([Parameter(Mandatory)][string]$FileName)
    $entry = Get-GdSActiveServerEntry
    if ($entry.IsDefault) {
        return Join-Path $PSScriptRoot "..\$FileName"
    }
    $dir = Join-Path $PSScriptRoot "..\servers\$($entry.Name)"
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Join-Path $dir $FileName
}

function Test-GdSPathInDevSandbox {
    <# Vrai uniquement pour un chemin situe DANS le dev-sandbox du projet. La comparaison ajoute
       un separateur final afin que "dev-sandbox-old" ne soit jamais accepte par simple prefixe. #>
    param([string]$Path)
    if (-not $Path) { return $false }
    try {
        $sandboxRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\dev-sandbox')).TrimEnd('\', '/')
        $candidate = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
        return $candidate.Equals($sandboxRoot, [StringComparison]::OrdinalIgnoreCase) -or
            $candidate.StartsWith(($sandboxRoot + [System.IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Test-GdSSandboxConfig {
    param([Parameter(Mandatory)]$Config)
    if ($Config.PSObject.Properties['Sandbox'] -and [bool]$Config.Sandbox) { return $true }
    Test-GdSPathInDevSandbox -Path ([string]$Config.ServerDir)
}

function New-GdSServerProfile {
    <# Cree un nouveau profil de serveur (servers\<Nom>\config.json) et l'ajoute au registre,
       avec un config.json adapte au jeu demande :
       - Palworld : a partir du gabarit du config.json a la racine du projet.
       - ArkAscended : construit directement (pas de gabarit ARK a la racine), avec des ports de
         test distincts par profil (bases sur le nombre de profils ArkAscended deja enregistres)
         pour ne jamais entrer en collision ni avec un autre profil de test, ni avec les vrais
         serveurs ARK de production sur cette machine - et un mot de passe RCON genere
         automatiquement (auto-seme dans le .ini au premier demarrage par l'adaptateur ARK).
       Ne touche pas au serveur actif courant.
       -FieldValues : hashtable Key -> valeur (string), memes cles que
       GameAdapters.<Jeu>.ConfigFields (voir Show-NewServerDialog) - surcharge les valeurs par
       defaut ci-dessus champ par champ. Un champ absent de FieldValues garde son defaut genere
       automatiquement (offset de port, mot de passe genere...), pour rester utilisable tel quel
       en appel direct/script sans devoir tout renseigner. #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ServerDir,
        [string]$Game = 'Palworld',
        [hashtable]$FieldValues = @{}
    )
    if ($Name -notmatch '^[A-Za-z0-9_-]+$') {
        throw "Le nom du serveur ne doit contenir que lettres/chiffres/tirets (sans espace)."
    }
    if (@(Get-GdSKnownGameNames) -notcontains $Game) {
        throw "Jeu '$Game' inconnu. Jeux disponibles: $((Get-GdSKnownGameNames) -join ', ')."
    }
    $registry = Get-GdSServersRegistry
    if ($registry.Servers | Where-Object { $_.Name -eq $Name }) {
        throw "Un serveur nomme '$Name' existe deja."
    }
    $isSandbox = Test-GdSPathInDevSandbox -Path $ServerDir

    # Deux profils sur le meme ServerDir se "verraient" mutuellement comme actifs/inactifs de
    # facon incoherente (Get-GdSServerProcesses matche par StartsWith sur ce chemin), et supprimer
    # l'un via Remove-GdSServerProfileAndArchive compresserait/supprimerait un dossier encore
    # utilise par l'autre - meme classe de collision que le garde-fou ServiceName plus bas.
    $normalizedServerDir = $ServerDir.TrimEnd('\', '/')
    foreach ($entry in $registry.Servers) {
        $siblingConfigPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
        if (-not (Test-Path -LiteralPath $siblingConfigPath)) { continue }
        $siblingCfg = Get-Content -LiteralPath $siblingConfigPath -Raw | ConvertFrom-Json
        if ($siblingCfg.ServerDir -and $siblingCfg.ServerDir.TrimEnd('\', '/') -eq $normalizedServerDir) {
            throw "Le dossier '$ServerDir' est deja utilise par le profil '$($entry.Name)' - deux profils ne peuvent pas partager le meme ServerDir."
        }
    }

    $profileDir = Join-Path $PSScriptRoot "..\servers\$Name"
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    $configPath = Join-Path $profileDir 'config.json'

    if ($Game -eq 'ArkAscended') {
        # Un offset base sur le COMPTE courant de profils ARK rejouait un offset deja assigne a
        # un profil encore existant des qu'un profil ARK avait ete supprime entre-temps (le
        # compte diminue, mais les profils restants gardent leurs ports d'origine) - collision de
        # ports reelle et reproductible. Cherche plutot le premier offset (multiple de 100) dont
        # le port de jeu ne collisionne avec aucun profil ARK existant.
        $existingArkPorts = @()
        foreach ($e in ($registry.Servers | Where-Object { $_.Game -eq 'ArkAscended' })) {
            $siblingPath = if ([System.IO.Path]::IsPathRooted($e.ConfigPath)) { $e.ConfigPath } else { Join-Path $PSScriptRoot "..\$($e.ConfigPath)" }
            if (Test-Path -LiteralPath $siblingPath) {
                try { $existingArkPorts += (Get-Content -LiteralPath $siblingPath -Raw | ConvertFrom-Json).Port } catch {}
            }
        }
        $portOffset = 0
        while ($existingArkPorts -contains (47777 + $portOffset)) { $portOffset += 100 }

        # Part du meme gabarit que Palworld (config.json a la racine) pour heriter TOUTE
        # l'infrastructure generique deja fonctionnelle par adaptateur (AutoBackup, Backup7Zip,
        # Discord, PublicIP, Announcements, ScheduledRestart, AntiCrash, AutoAnnounce,
        # GracefulShutdownSeconds) - sans ca, enregistrer les parametres de sauvegarde/Discord/
        # etc. depuis la GUI plantait pour un profil ARK (proprietes absentes = ecriture sur
        # $null). Seuls les champs REELLEMENT propres a Palworld sont retires (LaunchArgs = args
        # de ligne de commande PalServer.exe, CheatWatch/DamageWatch = integration PalDefender,
        # chemins .ini/Mods propres au format Palworld) puis remplaces par les champs ARK.
        $templatePath = Join-Path $PSScriptRoot '..\config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        foreach ($prop in @('SaveDataDir', 'SettingsIniPath', 'ModSettingsIniPath', 'ModsDir', 'LaunchArgs', 'CheatWatch', 'DamageWatch', 'SteamAppId')) {
            if ($template.PSObject.Properties[$prop]) { $template.PSObject.Properties.Remove($prop) }
        }
        $template.ServerDir = $ServerDir
        $template.BackupDir = ''
        $template.SteamCmdPath = ''
        $template | Add-Member -NotePropertyName MapName -NotePropertyValue 'TheIsland_WP'
        $template | Add-Member -NotePropertyName SessionName -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName Port -NotePropertyValue (47777 + $portOffset)
        $template | Add-Member -NotePropertyName QueryPort -NotePropertyValue (47015 + $portOffset)
        $template | Add-Member -NotePropertyName RCONPort -NotePropertyValue (47020 + $portOffset)
        $template | Add-Member -NotePropertyName MaxPlayers -NotePropertyValue 10
        $template | Add-Member -NotePropertyName AdminPassword -NotePropertyValue ([guid]::NewGuid().ToString('N').Substring(0, 12))
        $template | Add-Member -NotePropertyName Mods -NotePropertyValue @()
        $template | Add-Member -NotePropertyName ClusterId -NotePropertyValue ''
        $template | Add-Member -NotePropertyName ClusterDirOverride -NotePropertyValue ''
        $template | Add-Member -NotePropertyName Culture -NotePropertyValue 'fr'
        $template | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue @()
        if ($template.PSObject.Properties['ServiceName']) {
            $template.ServiceName = "GdSArk_$Name"
        } else {
            $template | Add-Member -NotePropertyName ServiceName -NotePropertyValue "GdSArk_$Name"
        }

        # Surcharge les defauts ci-dessus avec ce que l'appelant a fourni (assistant "Nouveau
        # serveur" ou appel direct) - un champ non fourni garde son defaut genere plus haut.
        foreach ($key in $FieldValues.Keys) {
            if ($key -eq 'Mods') {
                $template.Mods = @(($FieldValues['Mods'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                continue
            }
            $val = $FieldValues[$key]
            if ($key -in @('Port', 'QueryPort', 'RCONPort', 'MaxPlayers') -and $val) { $val = [int]$val }
            if ($template.PSObject.Properties[$key]) { $template.$key = $val } else { $template | Add-Member -NotePropertyName $key -NotePropertyValue $val }
        }
    } elseif ($Game -eq 'Rust') {
        # Meme demarche que ArkAscended : ports de test/production distincts par profil (offset
        # base sur le premier trou libre parmi les profils Rust existants, jamais un simple compte
        # qui rejouerait un offset libere par une suppression), RconPassword genere automatiquement.
        # Rust n'a qu'un seul port UDP de jeu + un port UDP de requete Steam (doit etre DIFFERENT du
        # port de jeu, jamais Port+1 - ce decalage est reserve en interne par certains autres jeux
        # Source mais PAS documente comme reserve par Rust; on garde quand meme une marge de 10 par
        # defaut pour rester lisible) + un port RCON TCP separe (WebSocket, pas le RCON binaire
        # classique Source utilise par ARK/Conan - voir Invoke-GdSRustRcon).
        $existingRustPorts = @()
        foreach ($e in ($registry.Servers | Where-Object { $_.Game -eq 'Rust' })) {
            $siblingPath = if ([System.IO.Path]::IsPathRooted($e.ConfigPath)) { $e.ConfigPath } else { Join-Path $PSScriptRoot "..\$($e.ConfigPath)" }
            if (Test-Path -LiteralPath $siblingPath) {
                try { $existingRustPorts += (Get-Content -LiteralPath $siblingPath -Raw | ConvertFrom-Json).Port } catch {}
            }
        }
        $portOffset = 0
        while ($existingRustPorts -contains (28015 + $portOffset)) { $portOffset += 10 }

        # Meme raisonnement que pour ArkAscended : part du gabarit Palworld pour heriter toute
        # l'infrastructure generique par adaptateur (AutoBackup, Discord, PublicIP, Announcements,
        # ScheduledRestart, AntiCrash, AutoAnnounce, GracefulShutdownSeconds), puis retire les
        # champs strictement propres a Palworld avant d'ajouter les champs Rust.
        $templatePath = Join-Path $PSScriptRoot '..\config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        foreach ($prop in @('SaveDataDir', 'SettingsIniPath', 'ModSettingsIniPath', 'ModsDir', 'LaunchArgs', 'CheatWatch', 'DamageWatch', 'SteamAppId')) {
            if ($template.PSObject.Properties[$prop]) { $template.PSObject.Properties.Remove($prop) }
        }
        $template.ServerDir = $ServerDir
        $template.BackupDir = ''
        $template.SteamCmdPath = ''
        # Identity : nom du sous-dossier server\<identity>\ ou vivent server.cfg/users.cfg et la
        # sauvegarde - propre a Rust (voir wiki officiel), jamais partage entre profils.
        $template | Add-Member -NotePropertyName Identity -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName ServerName -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName Description -NotePropertyValue ''
        $template | Add-Member -NotePropertyName Seed -NotePropertyValue (Get-Random -Minimum 1 -Maximum 2147483646)
        $template | Add-Member -NotePropertyName WorldSize -NotePropertyValue 4000
        $template | Add-Member -NotePropertyName MaxPlayers -NotePropertyValue 50
        $template | Add-Member -NotePropertyName Port -NotePropertyValue (28015 + $portOffset)
        $template | Add-Member -NotePropertyName QueryPort -NotePropertyValue (28017 + $portOffset)
        $template | Add-Member -NotePropertyName RCONPort -NotePropertyValue (28016 + $portOffset)
        $template | Add-Member -NotePropertyName RconPassword -NotePropertyValue ([guid]::NewGuid().ToString('N').Substring(0, 12))
        $template | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue @()
        if ($template.PSObject.Properties['ServiceName']) {
            $template.ServiceName = "GdSRust_$Name"
        } else {
            $template | Add-Member -NotePropertyName ServiceName -NotePropertyValue "GdSRust_$Name"
        }

        foreach ($key in $FieldValues.Keys) {
            $val = $FieldValues[$key]
            if ($key -in @('Port', 'QueryPort', 'RCONPort', 'MaxPlayers', 'Seed', 'WorldSize') -and $val) { $val = [int]$val }
            if ($template.PSObject.Properties[$key]) { $template.$key = $val } else { $template | Add-Member -NotePropertyName $key -NotePropertyValue $val }
        }
    } elseif ($Game -eq 'Valheim') {
        # Valheim : un seul port a regler (le jeu prend aussi Port+1 pour la liste Steam), donc
        # des blocs de 10 a partir de 2456 (defaut officiel) - premier trou libre parmi les profils
        # Valheim existants, jamais un simple compte (meme raison que Rust/ARK). Mot de passe
        # genere (5 caracteres minimum exiges par le jeu ; un fragment aleatoire ne peut pas faire
        # partie du nom du serveur). Pas de RCON ni d'API dans ce jeu.
        $existingValheimPorts = @()
        foreach ($e in ($registry.Servers | Where-Object { $_.Game -eq 'Valheim' })) {
            $siblingPath = if ([System.IO.Path]::IsPathRooted($e.ConfigPath)) { $e.ConfigPath } else { Join-Path $PSScriptRoot "..\$($e.ConfigPath)" }
            if (Test-Path -LiteralPath $siblingPath) {
                try { $existingValheimPorts += (Get-Content -LiteralPath $siblingPath -Raw | ConvertFrom-Json).Port } catch {}
            }
        }
        $portOffset = 0
        while ($existingValheimPorts -contains (2456 + $portOffset)) { $portOffset += 10 }

        $templatePath = Join-Path $PSScriptRoot '..\config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        foreach ($prop in @('SaveDataDir', 'SettingsIniPath', 'ModSettingsIniPath', 'ModsDir', 'LaunchArgs', 'CheatWatch', 'DamageWatch', 'SteamAppId')) {
            if ($template.PSObject.Properties[$prop]) { $template.PSObject.Properties.Remove($prop) }
        }
        $template.ServerDir = $ServerDir
        $template.BackupDir = ''
        $template.SteamCmdPath = ''
        $template | Add-Member -NotePropertyName ServerName -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName WorldName -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName ServerPassword -NotePropertyValue ([guid]::NewGuid().ToString('N').Substring(0, 10))
        $template | Add-Member -NotePropertyName Public -NotePropertyValue $true
        $template | Add-Member -NotePropertyName Crossplay -NotePropertyValue $false
        $template | Add-Member -NotePropertyName Port -NotePropertyValue (2456 + $portOffset)
        $template | Add-Member -NotePropertyName Preset -NotePropertyValue 'Normal'
        $template | Add-Member -NotePropertyName SaveInterval -NotePropertyValue 1800
        $template | Add-Member -NotePropertyName Backups -NotePropertyValue 4
        $template | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue @()
        if ($template.PSObject.Properties['ServiceName']) {
            $template.ServiceName = "GdSValheim_$Name"
        } else {
            $template | Add-Member -NotePropertyName ServiceName -NotePropertyValue "GdSValheim_$Name"
        }

        foreach ($key in $FieldValues.Keys) {
            $val = $FieldValues[$key]
            if ($key -in @('Port', 'SaveInterval', 'Backups') -and "$val" -ne '') { $val = [int]$val }
            if ($key -in @('Public', 'Crossplay')) { $val = ConvertTo-GdSValheimBool $val }
            if ($template.PSObject.Properties[$key]) { $template.$key = $val } else { $template | Add-Member -NotePropertyName $key -NotePropertyValue $val }
        }
        Assert-GdSValheimConfig -Cfg $template
        if ($isSandbox) { $template.Public = $false }
    } elseif ($Game -eq 'FarmingSimulator25') {
        # Farming Simulator 25 est volontairement configure dans une branche separee :
        # installation payante via compte Steam/GIANTS, profil utilisateur distinct du dossier du
        # jeu, XML dedicatedServerConfig.xml, pas de RCON. Ne jamais heriter des chemins/LaunchArgs
        # Palworld ni des champs ARK.
        $existingFsPorts = @()
        foreach ($e in ($registry.Servers | Where-Object { $_.Game -eq 'FarmingSimulator25' })) {
            $siblingPath = if ([System.IO.Path]::IsPathRooted($e.ConfigPath)) { $e.ConfigPath } else { Join-Path $PSScriptRoot "..\$($e.ConfigPath)" }
            if (Test-Path -LiteralPath $siblingPath) {
                try { $existingFsPorts += (Get-Content -LiteralPath $siblingPath -Raw | ConvertFrom-Json).Port } catch {}
            }
        }
        $portOffset = 0
        while ($existingFsPorts -contains (10823 + $portOffset)) { $portOffset += 10 }

        $templatePath = Join-Path $PSScriptRoot '..\config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        foreach ($prop in @('SaveDataDir', 'SettingsIniPath', 'ModSettingsIniPath', 'LaunchArgs', 'CheatWatch', 'DamageWatch', 'PublicIP', 'SteamAppId')) {
            if ($template.PSObject.Properties[$prop]) { $template.PSObject.Properties.Remove($prop) }
        }

        $profileRoot = if ($FieldValues.ContainsKey('ProfileDir') -and $FieldValues['ProfileDir']) {
            [string]$FieldValues['ProfileDir']
        } else {
            Join-Path (Split-Path -Parent $ServerDir) "$Name-profile"
        }
        $template.ServerDir = $ServerDir
        $template.BackupDir = ''
        $template.SteamCmdPath = ''
        if ($template.PSObject.Properties['ModsDir']) {
            $template.ModsDir = Join-Path $profileRoot 'mods'
        } else {
            $template | Add-Member -NotePropertyName ModsDir -NotePropertyValue (Join-Path $profileRoot 'mods')
        }
        $template | Add-Member -NotePropertyName ProfileDir -NotePropertyValue $profileRoot
        $template | Add-Member -NotePropertyName ServerName -NotePropertyValue $Name
        $template | Add-Member -NotePropertyName SteamUsername -NotePropertyValue ''
        $template | Add-Member -NotePropertyName AdminPassword -NotePropertyValue ([guid]::NewGuid().ToString('N').Substring(0, 12))
        $template | Add-Member -NotePropertyName GamePassword -NotePropertyValue ''
        $template | Add-Member -NotePropertyName MapID -NotePropertyValue 'MapUS'
        $template | Add-Member -NotePropertyName SavegameIndex -NotePropertyValue 1
        $template | Add-Member -NotePropertyName Port -NotePropertyValue (10823 + $portOffset)
        $template | Add-Member -NotePropertyName WebPort -NotePropertyValue (8080 + $portOffset)
        $template | Add-Member -NotePropertyName MaxPlayers -NotePropertyValue 8
        if ($template.PSObject.Properties['ServiceName']) {
            $template.ServiceName = "GdSFS25_$Name"
        } else {
            $template | Add-Member -NotePropertyName ServiceName -NotePropertyValue "GdSFS25_$Name"
        }

        foreach ($key in $FieldValues.Keys) {
            $val = $FieldValues[$key]
            if ($key -in @('SavegameIndex', 'Port', 'WebPort', 'MaxPlayers') -and $val) { $val = [int]$val }
            if ($template.PSObject.Properties[$key]) { $template.$key = $val } else { $template | Add-Member -NotePropertyName $key -NotePropertyValue $val }
        }

        if (-not (Test-Path -LiteralPath $template.ProfileDir)) { New-Item -ItemType Directory -Path $template.ProfileDir -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $template.ModsDir)) { New-Item -ItemType Directory -Path $template.ModsDir -Force | Out-Null }
        $xmlPath = Get-GdSFsConfigXmlPath -Cfg $template
        $xmlValues = @{
            game_name      = [string]$template.ServerName
            admin_password = [string]$template.AdminPassword
            game_password  = [string]$template.GamePassword
            mapID          = [string]$template.MapID
            savegame_index = [string]$template.SavegameIndex
            port           = [string]$template.Port
            max_players    = [string]$template.MaxPlayers
        }
        foreach ($xmlKey in $xmlValues.Keys) {
            Set-GdSFsXmlValue -Path $xmlPath -Key $xmlKey -Value $xmlValues[$xmlKey]
        }
    } else {
        $templatePath = Join-Path $PSScriptRoot '..\config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        $template.ServerDir = $ServerDir
        # SaveDataDir depend d'un GUID de monde genere par le serveur au premier lancement -
        # impossible a connaitre a l'avance, reste vide tant que le serveur n'a pas tourne une fois.
        $template.SaveDataDir = ''
        # SettingsIniPath suit en revanche un chemin fixe connu d'avance sous ServerDir.
        $template.SettingsIniPath = Join-Path $ServerDir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
        $template.ModsDir = Join-Path $ServerDir 'Mods'
        $template.ModSettingsIniPath = Join-Path $ServerDir 'Mods\PalModSettings.ini'
        # BackupDir est une preference propre a chaque serveur, a configurer manuellement.
        $template.BackupDir = ''
        if ($template.PSObject.Properties['ServiceName']) {
            $template.ServiceName = "PalworldServer_$Name"
        } else {
            $template | Add-Member -NotePropertyName ServiceName -NotePropertyValue "PalworldServer_$Name"
        }
    }

    # Un profil dont l'installation vit dans dev-sandbox reste prive et sans automatisme, meme si
    # le gabarit machine est un jour configure pour la production. Ce garde-fou est derive du
    # chemin reel et persiste aussi un marqueur explicite pour les actions groupees.
    if ($isSandbox) {
        if ($template.PSObject.Properties['Sandbox']) {
            $template.Sandbox = $true
        } else {
            $template | Add-Member -NotePropertyName Sandbox -NotePropertyValue $true
        }
        if ($template.LaunchArgs -and $template.LaunchArgs.PSObject.Properties['PublicLobby']) {
            $template.LaunchArgs.PublicLobby = $false
        }
        foreach ($sectionName in @('AutoBackup', 'Discord', 'ScheduledRestart', 'CheatWatch', 'DamageWatch', 'AntiCrash', 'AutoAnnounce')) {
            $section = $template.$sectionName
            if ($section -and $section.PSObject.Properties['Enabled']) { $section.Enabled = $false }
        }
        if ($template.PublicIP) {
            if ($template.PublicIP.PSObject.Properties['AutoUpdate']) { $template.PublicIP.AutoUpdate = $false }
            if ($template.PublicIP.PSObject.Properties['NotifyDiscord']) { $template.PublicIP.NotifyDiscord = $false }
        }
        if ($template.Announcements -and $template.Announcements.PSObject.Properties['AnnounceBackups']) {
            $template.Announcements.AnnounceBackups = $false
        }
    }
    $template | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding UTF8

    # TaskNaming = 'Game' : les taches planifiees de ce NOUVEAU profil portent le nom de son jeu
    # (GdSJeux-<Jeu>-<Famille>-<Profil>). Les profils existants n'ont pas ce champ et gardent leurs
    # noms historiques (PalworldManager-*) : rien n'est renomme ni recree (2026-12-25).
    $registry.Servers = @($registry.Servers) + [PSCustomObject]@{ Name = $Name; ConfigPath = "servers\$Name\config.json"; IsDefault = $false; Game = $Game; Sandbox = $isSandbox; TaskNaming = 'Game' }
    Save-GdSServersRegistry -Registry $registry

    [PSCustomObject]@{ Success = $true; Message = "Profil '$Name' ($Game) cree."; ConfigPath = $configPath }
}

function Remove-GdSServerProfile {
    <# Retire un profil du registre (ne supprime jamais ses fichiers/son installation Palworld). #>
    param([Parameter(Mandatory)][string]$Name)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $Name }
    if (-not $entry) { return [PSCustomObject]@{ Success = $true; Message = "Aucun profil '$Name' a retirer." } }
    if ($entry.IsDefault) { throw "Impossible de retirer le serveur principal du registre." }
    if ((Get-GdSActiveServerName) -eq $Name) { throw "Bascule d'abord vers un autre serveur avant de retirer celui-ci." }
    $registry.Servers = @($registry.Servers | Where-Object { $_.Name -ne $Name })
    Save-GdSServersRegistry -Registry $registry
    [PSCustomObject]@{ Success = $true; Message = "Profil '$Name' retire du registre (fichiers conserves)." }
}

function Remove-GdSServerProfileAndArchive {
    <#
      Suppression complete et definitive d'un profil : arrete/desinstalle son service Windows et
      ses taches planifiees, compresse (7z, verifie par test CRC - meme principe que les
      sauvegardes automatiques) tout son dossier d'installation dans servers_archive\,
      supprime le dossier original UNIQUEMENT si l'archive est bonne, puis retire le profil du
      registre. Ne supprime JAMAIS rien du disque si la compression echoue ou n'est pas
      verifiable : le profil reste alors dans la liste pour qu'on puisse reessayer.
    #>
    param([Parameter(Mandatory)][string]$Name)

    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $Name }
    if (-not $entry) { return [PSCustomObject]@{ Success = $true; Message = "Aucun profil '$Name' a retirer."; ArchivePath = $null } }
    if ($entry.IsDefault) { throw "Impossible de retirer/archiver le serveur principal." }

    $previousActive = Get-GdSActiveServerName
    $previousPinned = $script:ActiveServerNameIsPinned
    if ($previousActive -eq $Name) { throw "Bascule d'abord vers un autre serveur avant de retirer celui-ci." }

    # Write-Progress ici est lu en direct par le thread UI quand cette fonction tourne dans un Job
    # arriere-plan (voir GdSJeux.ps1, $BtnDeleteProfile.Add_Click) - alimente la barre de
    # progression du panneau sans attendre la fin du Job.
    $activity = "Suppression de '$Name'"
    Write-Progress -Activity $activity -PercentComplete 1 -Status "Arret du serveur..."

    # Bascule temporairement sur ce profil pour arreter/desinstaller proprement son service et
    # ses taches planifiees (les fonctions Stop-GdSServer/Uninstall-GdSWindowsService/
    # Unregister-*Task ci-dessous sont toutes ecrites pour le "serveur actif", pas de variante
    # "For"). BUG REEL trouve et corrige en testant (2026-08-30) : cette fonction tourne dans un
    # Job PowerShell en arriere-plan (processus separe, voir GdSJeux.ps1
    # $BtnDeleteProfile.Add_Click) qui peut durer plusieurs MINUTES pour un gros serveur
    # (compression 7z). Set-GdSActiveServer PERSISTE dans servers.json (meme bug de fond que les 8
    # scripts Invoke-*.ps1, voir Set-GdSActiveServerInProcess plus haut) - pendant toute la duree
    # de la suppression, la fenetre GDS Jeux live aurait donc affiche comme "actif" le profil EN
    # COURS DE SUPPRESSION (potentiellement deja partiellement supprime du disque) au lieu du
    # profil de repli vers lequel l'utilisateur venait d'etre bascule par le meme clic. Corrige
    # avec Set-GdSActiveServerInProcess (memoire du job uniquement, jamais ecrit sur disque).
    Set-GdSActiveServerInProcess -Name $Name
    try {
        # BUG REEL trouve et corrige (2026-09-09) : cette fonction ne s'est JAMAIS souciee du
        # PROCESSUS du jeu lui-meme - elle desinstallait le service Windows (qui ne fait rien si
        # aucun service n'existe, notamment pour tout profil Sandbox=true, voir
        # Uninstall-GdSWindowsService) et retirait les taches planifiees, puis compressait/
        # supprimait directement le dossier d'installation SANS JAMAIS envoyer d'arret (gracieux
        # ou force) au serveur. Si le serveur tournait encore au moment du clic "Supprimer" (cas
        # courant pour un profil de test qu'on vient de terminer d'utiliser), le processus
        # continuait de tourner - et donc de repondre aux requetes Steam/A2S sur son port de query
        # - meme apres la suppression complete du profil et de son dossier sur disque. C'est la
        # meme famille de bug que le correctif anti-entrees-fantomes du 2026-09-01 (arret gracieux
        # non respecte), mais ici l'arret n'etait meme pas tente. Corrige : on arrete maintenant le
        # serveur (gracieux d'abord, avec le GracefulShutdownSeconds du profil, puis force en
        # secours - meme logique que Stop-GdSServer utilisee partout ailleurs) avant de toucher au
        # service/aux taches/au dossier.
        $cfgToDelete = Get-GdSConfig
        Stop-GdSServer -Graceful -WaitSeconds (Get-GdSGracefulShutdownSeconds -Config $cfgToDelete) | Out-Null

        if (Test-GdSWindowsServiceExists) { Uninstall-GdSWindowsService | Out-Null }
        Unregister-PalCheatWatchTask
        Unregister-PalDamageWatchTask
        Unregister-GdSAntiCrashTask
        Unregister-GdSAutoAnnounceTask
        Unregister-GdSAutoBackupTask
        Unregister-GdSBackupSummaryTask
        Unregister-GdSScheduledRestartTask
        Unregister-GdSPublicIPCheckTask
    } finally {
        Set-GdSActiveServerInProcess -Name $previousActive
        $script:ActiveServerNameIsPinned = $previousPinned
    }
    Write-Progress -Activity $activity -PercentComplete 8 -Status "Serveur et services arretes."

    $configPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
    $serverDir = $null
    if (Test-Path -LiteralPath $configPath) {
        try { $serverDir = (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).ServerDir } catch {}
    }

    $archive = $null
    if ($serverDir -and (Test-Path -LiteralPath $serverDir)) {
        $mainCfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\config.json') -Raw | ConvertFrom-Json
        $z7 = $mainCfg.Backup7Zip.SevenZipPath
        if (-not $z7 -or -not (Test-Path -LiteralPath $z7)) {
            return [PSCustomObject]@{ Success = $false; Message = "7z.exe introuvable ($z7) - compression impossible, rien n'a ete supprime. Le profil reste dans la liste."; ArchivePath = $null }
        }

        $archiveDir = Join-Path $PSScriptRoot '..\servers_archive'
        if (-not (Test-Path -LiteralPath $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $archive = Join-Path $archiveDir "$Name`_$stamp.7z"

        $ec = Invoke-GdS7Zip -SevenZipPath $z7 -WorkingDirectory $serverDir -ArgumentList @('a', '-t7z', '-mx=5', '-y', $archive, '*') -ProgressActivity $activity -ProgressMin 10 -ProgressMax 85
        if ($ec -ne 0) {
            Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
            Write-Progress -Activity $activity -Completed
            return [PSCustomObject]@{ Success = $false; Message = "Echec de compression 7z (code $ec) - rien n'a ete supprime. Le profil reste dans la liste."; ArchivePath = $null }
        }
        Write-Progress -Activity $activity -PercentComplete 90 -Status "Verification de l'archive (test CRC)..."
        $testEc = Invoke-GdS7Zip -SevenZipPath $z7 -ArgumentList @('t', $archive)
        if ($testEc -ne 0) {
            Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
            Write-Progress -Activity $activity -Completed
            return [PSCustomObject]@{ Success = $false; Message = "Archive invalide apres creation (test CRC echoue) - rien n'a ete supprime. Le profil reste dans la liste."; ArchivePath = $null }
        }

        Write-Progress -Activity $activity -PercentComplete 96 -Status "Suppression du dossier original..."
        try {
            Remove-Item -LiteralPath $serverDir -Recurse -Force
        } catch {
            Write-Progress -Activity $activity -Completed
            return [PSCustomObject]@{ Success = $false; Message = "Archive creee ($archive) mais impossible de supprimer le dossier original ($serverDir): $($_.Exception.Message)"; ArchivePath = $archive }
        }
    }

    Remove-GdSServerProfile -Name $Name | Out-Null
    Write-Progress -Activity $activity -Completed
    $msg = if ($archive) { "Serveur '$Name' compresse ($archive) et retire de la liste." } else { "Serveur '$Name' retire de la liste (aucun dossier a compresser)." }
    [PSCustomObject]@{ Success = $true; Message = $msg; ArchivePath = $archive }
}

# ---------------------------------------------------------------------------
# Portee de rafraichissement UI (changement d'onglet serveur, 2026-12-16)
# Pendant Refresh-AllServerUI, Get-GdSConfig est appelee des dizaines de fois et chaque appel
# relisait servers.json pour resoudre le chemin (~3.3 ms sur 4.6 ms mesures), et la liste des
# processus (cache de 500 ms seulement) etait refaite plusieurs fois pendant un rechargement de
# 1 a 2 s (50-100 ms chacune). Dans une portee ouverte par Enter-GdSRefreshScope :
# - le TEXTE du config.json est garde par nom de serveur, mais reparse a chaque appel (0.6 ms) :
#   chaque appelant recoit toujours son propre objet, une modification en memoire ne fuit jamais
#   vers un autre appelant ;
# - un instantane des processus pris depuis l'ouverture de la portee est reutilise.
# Hors portee (taches planifiees, actions, minuteur) : comportement strictement inchange.
# Save-GdSConfig/Save-GdSConfigFor et Clear-GdSProcessSnapshotCache invalident ces caches.
# ---------------------------------------------------------------------------
$script:GdSRefreshScopeDepth = 0
$script:GdSRefreshScopeStartedAt = [datetime]::MinValue
$script:GdSRefreshScopeConfigText = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)

function Enter-GdSRefreshScope {
    <# Ouvre (ou imbrique) une portee de rafraichissement. Toujours appairer avec
       Exit-GdSRefreshScope dans un finally. #>
    if ($script:GdSRefreshScopeDepth -le 0) {
        $script:GdSRefreshScopeDepth = 0
        $script:GdSRefreshScopeStartedAt = Get-Date
        $script:GdSRefreshScopeConfigText.Clear()
    }
    $script:GdSRefreshScopeDepth++
}

function Exit-GdSRefreshScope {
    <# Ferme la portee ; a la sortie de la plus externe, oublie tout ce qui a ete garde. #>
    if ($script:GdSRefreshScopeDepth -gt 0) { $script:GdSRefreshScopeDepth-- }
    if ($script:GdSRefreshScopeDepth -eq 0) {
        $script:GdSRefreshScopeConfigText.Clear()
        $script:GdSRefreshScopeStartedAt = [datetime]::MinValue
    }
}

function Get-GdSConfig {
    $inScope = $script:GdSRefreshScopeDepth -gt 0
    if ($inScope) {
        $text = $null
        if ($script:GdSRefreshScopeConfigText.TryGetValue([string](Get-GdSActiveServerName), [ref]$text)) {
            return ($text | ConvertFrom-Json)
        }
    }
    $path = Get-GdSActiveServerConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Fichier de configuration introuvable: $path"
    }
    $text = Get-Content -LiteralPath $path -Raw
    # Nom relu APRES la resolution du chemin : Get-GdSActiveServerEntry peut se rabattre sur le
    # serveur par defaut (garde-fou), et le texte doit etre range sous le nom reellement lu.
    if ($inScope) { $script:GdSRefreshScopeConfigText[[string](Get-GdSActiveServerName)] = $text }
    $text | ConvertFrom-Json
}

function Save-GdSConfig {
    param([Parameter(Mandatory)]$Config)
    $path = Get-GdSActiveServerConfigPath
    $Config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
    $script:GdSRefreshScopeConfigText.Clear()
}

function Save-GdSConfigFor {
    <# Persistance stricte d'un profil DESIGNE PAR NOM. Contrairement a Save-GdSConfig, cette
       variante ne consulte jamais le serveur actif et ne fait aucun fallback : indispensable
       quand un objet cfg a ete resolu par une fonction "For". #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)]$Config
    )
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $ServerName } | Select-Object -First 1
    if (-not $entry) { throw "Aucun profil nomme '$ServerName'." }
    $path = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Fichier de configuration introuvable pour '$ServerName': $path"
    }
    $Config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
    $script:GdSRefreshScopeConfigText.Clear()
}

function Resolve-GdSPalworldSaveDataDir {
    <#
      SaveDataDir (dossier de sauvegarde du monde) depend d'un GUID genere par le serveur au
      premier lancement - jamais connu a l'avance pour un profil neuf, donc laisse vide par
      New-GdSServerProfile. Pour un serveur DEJA installe et deja lance au moins une fois
      (typiquement un serveur EXISTANT ajoute a GdSJeux plutot qu'installe depuis zero via
      l'assistant), ce dossier existe deja sous ServerDir\Pal\Saved\SaveGames\0\<GUID> - un seul
      sous-dossier a cet endroit pour un serveur dedie (l'emplacement "0" est fixe, jamais un
      autre chiffre en usage dedie), donc detectable sans ambiguite. Sans cette detection, tout
      code qui a besoin du monde (sauvegardes, restauration) plantait avec une erreur
      PowerShell brute (Join-Path sur une chaine vide) plutot qu'un message clair - reproduit et
      corrige suite a un signalement utilisateur (2026-08-28, profil Palworld pour un serveur
      existant sans sauvegardes visibles).
    #>
    param($Cfg)
    if ($Cfg.SaveDataDir -and (Test-Path -LiteralPath $Cfg.SaveDataDir)) { return $Cfg.SaveDataDir }
    $slot0 = Join-Path $Cfg.ServerDir 'Pal\Saved\SaveGames\0'
    if (-not (Test-Path -LiteralPath $slot0)) {
        throw "SaveDataDir non configure et introuvable automatiquement (dossier absent: $slot0). Renseigne-le manuellement dans l'onglet Parametres, ou demarre le serveur une premiere fois pour qu'il soit cree."
    }
    # Filtre sur la presence DIRECTE de Level.sav - SaveGames\0\ contient aussi "backup\" (le
    # mecanisme de sauvegarde INTERNE au jeu lui-meme, structure backup\world\<horodatage>\
    # Level.sav, deux niveaux plus bas - sans ce filtre, un vrai serveur avec ce dossier "backup"
    # ferait toujours echouer la detection en "ambigu", observe en conditions reelles 2026-08-28).
    $candidates = @(Get-ChildItem -LiteralPath $slot0 -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Level.sav') })
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }
    if ($candidates.Count -eq 0) {
        throw "SaveDataDir non configure et aucun monde trouve sous $slot0. Renseigne-le manuellement dans l'onglet Parametres, ou demarre le serveur une premiere fois."
    }
    throw "SaveDataDir non configure et plusieurs mondes trouves sous $slot0 ($($candidates.Count)) - impossible de deviner lequel automatiquement. Renseigne-le manuellement dans l'onglet Parametres."
}

function Get-GdSWorldSaveFilesForConfig {
    <# Appelle GetWorldSaveFiles avec un cfg explicite et persiste une eventuelle auto-detection
       de SaveDataDir vers le profil NOMME, jamais vers le profil actif par supposition. Le
       scriptblock d'adaptateur reste ainsi sans effet de bord disque et reutilisable en "For". #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Adapter
    )
    $beforeProperty = $Config.PSObject.Properties['SaveDataDir']
    $before = if ($beforeProperty) { [string]$Config.SaveDataDir } else { $null }
    $save = & $Adapter.GetWorldSaveFiles $Config
    $afterProperty = $Config.PSObject.Properties['SaveDataDir']
    if ($afterProperty -and [string]$Config.SaveDataDir -ne $before) {
        Save-GdSConfigFor -ServerName $ServerName -Config $Config
    }
    $save
}

# ---------------------------------------------------------------------------
# Adaptateurs de jeu (projet GerTous) - premiere etape de l'extraction generique.
#
# Chaque adaptateur est une hashtable de scriptblocks qui capture TOUT ce qui differe
# reellement d'un jeu a l'autre (protocole de communication, noms de processus, format des
# identifiants joueur). L'orchestration (registre de serveurs, taches planifiees, sauvegardes,
# Discord) reste dans le coeur du module et appelle l'adaptateur plutot que de coder Palworld
# en dur - c'est ce qui permettra d'ajouter un adaptateur ARK: Survival Ascended plus tard sans
# retoucher cette orchestration.
#
# Contrat (chaque scriptblock recoit en 1er parametre le cfg EXPLICITE du serveur vise ; il ne
# doit jamais le remplacer par Get-GdSConfig ou une autre resolution implicite de l'actif) :
#   ProcessNames      : string[]   - nom(s) d'executable qui representent "le serveur en marche"
#                                    pour ce jeu, compares au ServerDir (voir Get-GdSServerProcesses).
#   GetStartCommand   : { param($cfg) }
#                        -> @{ Exe = <chemin resolu>; Arguments = <string[] ou string brute>;
#                              WorkingDirectory = <chemin resolu> }
#                        Arguments peut etre soit une liste construite (Palworld: -port=X ...),
#                        soit une chaine deja complete a rejouer telle quelle (cas d'un jeu dont
#                        la ligne de commande est trop complexe/fragile a reconstruire, ex. ARK).
#                        WorkingDirectory est distinct de $cfg.ServerDir : l'executable d'un jeu
#                        peut vivre plusieurs sous-dossiers plus bas (ex. ARK: ServerDir\ShooterGame\
#                        Binaries\Win64\).
#   StopGraceful      : { param($cfg, $waitSeconds, $message) } -> $true si la demande d'arret
#                        propre a bien ete envoyee (le serveur peut prendre du temps a reellement
#                        s'arreter ensuite - l'appelant sonde Get-GdSServerStatus separement).
#   TestResponsive    : { param($cfg) } -> $true si le serveur repond VRAIMENT (pas seulement si
#                        le processus existe) - utilise par AntiCrash pour detecter un serveur fige.
#   GetPlayers        : { param($cfg) } -> tableau de @{ Name; UserId } (joueurs connectes).
#   GetPlayerCount    : { param($cfg) } -> int optionnel si le jeu expose un compteur fiable plus
#                        direct que la liste detaillee (ex. Rust serverinfo.Players).
#   KickPlayer        : { param($cfg, $userId, $message) } -> $true/$false.
#   BanPlayer         : { param($cfg, $userId, $message) } -> $true/$false.
#   SendIngameMessage : { param($cfg, $message) } -> best-effort, valeur de retour ignoree.
#   ReadConfigValue   : { param($cfg, $key) } -> valeur (string) lue dans le fichier de config
#                        NATIF du jeu (pas config.json de GerTous) - chaque jeu a son propre
#                        format (Palworld: ligne OptionSettings=(...) ; ARK: .ini standard
#                        [ServerSettings]). $null si la cle est absente.
#   GetWorldSaveFiles : { param($cfg) }
#                        -> @{ SourceDir = <dossier des sauvegardes>;
#                              MainFiles = <string[] noms de fichiers "principaux" du monde>;
#                              PlayerFilesDir = <dossier des fichiers par-joueur, peut etre le
#                                               meme que SourceDir>;
#                              PlayerFilesFilter = <string[] motifs, ex: '*.sav' ou '*.arkprofile'> }
#                        Decrit QUOI sauvegarder pour ce jeu - New-GdSBackup/Restore-GdSBackup
#                        copient generiquement d'apres cette description, sans jamais connaitre
#                        les noms de fichiers d'un jeu en particulier.
#   TestSaveFileValid : { param($path) } -> $true si un fichier de sauvegarde principal n'est pas
#                        tronque/corrompu (verification propre au format du jeu - Palworld a un
#                        entete verifiable, d'autres jeux non : $true si juste "existe et non
#                        vide" est tout ce qui est raisonnablement verifiable sans decodeur).
#   ConfigFields      : array declaratif @{Key; Label; Type='String'|'Int'|'Float'|'Bool'|'Enum'|
#                        'Multiline'; Group; Options=<string[] si Enum>} - les reglages necessaires au bon
#                        fonctionnement de CE jeu. Source de verite unique partagee par l'onglet
#                        Configuration (Build-ConfigFields dans GdSJeux.ps1) et l'assistant
#                        "Nouveau serveur" (Show-NewServerDialog) : les deux construisent leurs
#                        controles a partir de cette liste plutot que de coder Palworld en dur.
#   ReadConfigFields  : { param($cfg) } -> hashtable Key -> valeur actuelle (string), lue a
#                        l'emplacement propre au jeu (peut differer de ReadConfigValue ci-dessus
#                        en portee : ReadConfigValue lit UNE cle a la demande, ReadConfigFields lit
#                        TOUT ConfigFields d'un coup pour peupler l'onglet Configuration).
#   WriteConfigFields : { param($cfg, $values) } -> $values est une hashtable Key -> valeur
#                        (string), memes cles que ConfigFields. Ecrit a l'emplacement propre au jeu
#                        (fichier natif type .ini pour Palworld, config.json lui-meme pour ARK -
#                        voir Save-GdSConfig) et persiste le changement.
#   GetLogPath        : { param($cfg) } -> chemin (string) du fichier journal le plus pertinent a
#                        afficher dans l'onglet Journal pour ce jeu. Utilise par
#                        Get-GdSServerLogPath - ne PAS appeler directement depuis la GUI.
#   GetChatMessages   : OPTIONNEL - { param($cfg, $tailLines) } -> tableau de
#                        @{ Time; Player; Guild; Message } (chat en jeu, plus recent en dernier).
#                        Absent = jeu sans historique de chat exploitable (ex: ARK, qui n'a pas
#                        d'equivalent au journal JSON de PalDefender) ; verifier avec
#                        .ContainsKey('GetChatMessages') avant d'appeler, voir Get-GdSChatMessages.
# ---------------------------------------------------------------------------

$script:GameAdapters = @{

    Palworld = @{
        ProcessNames = @('PalServer-Win64-Shipping-Cmd.exe', 'PalServer.exe')
        # App ID Steam du serveur dedie Palworld (fixe, propre au jeu - jamais a saisir a la
        # main, contrairement a SteamCmdPath qui depend de l'installation locale de steamcmd.exe).
        SteamAppId = '2394010'

        GetStartCommand = {
            param($cfg)
            $exe = Join-Path $cfg.ServerDir 'PalServer.exe'
            # Version publique : reglages par defaut en place AVANT le premier lancement, sinon le
            # jeu cree un PalWorldSettings.ini vide (voir Initialize-GdSPalWorldSettingsIni).
            try { Initialize-GdSPalWorldSettingsIni -Cfg $cfg | Out-Null } catch {}
            [PSCustomObject]@{ Exe = $exe; Arguments = (Get-PalServerStartArguments -Cfg $cfg); WorkingDirectory = $cfg.ServerDir }
        }

        StopGraceful = {
            param($cfg, $waitSeconds, $message)
            try {
                Invoke-PalApi -Cfg $cfg -Method POST -Endpoint 'shutdown' -Body @{ waittime = $waitSeconds; message = $message } | Out-Null
                return $true
            } catch {
                return $false
            }
        }

        TestResponsive = {
            param($cfg)
            try { Invoke-PalApi -Cfg $cfg -Endpoint 'info' | Out-Null; return $true } catch { return $false }
        }

        GetPlayers = {
            param($cfg)
            # -TimeoutSec court : sondee a CHAQUE tick du minuteur (3s, voir Refresh-PlayersUI) -
            # un delai par defaut de 15s bloquerait l'UI bien plus longtemps que l'intervalle
            # lui-meme si le serveur ne repond pas, au lieu d'echouer vite et de reessayer au
            # tick suivant (deja gere en best-effort par Get-GdSServerPlayers, voir plus bas).
            $resp = Invoke-PalApi -Cfg $cfg -Endpoint 'players' -TimeoutSec 5
            @($resp.players | ForEach-Object { [PSCustomObject]@{ Name = $_.name; UserId = $_.userId } })
        }

        KickPlayer = {
            param($cfg, $userId, $message)
            try { Invoke-PalApi -Cfg $cfg -Method POST -Endpoint 'kick' -Body @{ userid = $userId; message = $message } | Out-Null; return $true } catch { return $false }
        }

        BanPlayer = {
            param($cfg, $userId, $message)
            try { Invoke-PalApi -Cfg $cfg -Method POST -Endpoint 'ban' -Body @{ userid = $userId; message = $message } | Out-Null; return $true } catch { return $false }
        }

        GetBanList = {
            param($cfg)
            @(Get-PalBanList -Cfg $cfg)
        }

        UnbanPlayer = {
            param($cfg, $playerId)
            try { Invoke-PalApi -Cfg $cfg -Method POST -Endpoint 'unban' -Body @{ userid = $playerId } | Out-Null; return $true } catch { return $false }
        }

        SendIngameMessage = {
            param($cfg, $message)
            try { Invoke-PalApi -Cfg $cfg -Method POST -Endpoint 'announce' -Body @{ message = $message } | Out-Null } catch {}
        }

        ReadConfigValue = {
            param($cfg, $key)
            try {
                $settings = Get-PalWorldSettings -Path $cfg.SettingsIniPath
                if ($settings.Contains($key)) { return $settings[$key].Value }
                return $null
            } catch { return $null }
        }

        GetWorldSaveFiles = {
            param($cfg)
            $saveDataDir = Resolve-GdSPalworldSaveDataDir -Cfg $cfg
            if ($cfg.SaveDataDir -ne $saveDataDir) {
                # Mutation en memoire seulement. L'orchestrateur connait le NOM du profil et
                # persiste ensuite avec Save-GdSConfigFor (voir Get-GdSWorldSaveFilesForConfig) ;
                # ce scriptblock ne doit jamais deviner une destination depuis le profil actif.
                $cfg.SaveDataDir = $saveDataDir
            }
            [PSCustomObject]@{
                SourceDir         = $saveDataDir
                MainFiles         = @('Level.sav', 'LevelMeta.sav')
                PlayerFilesDir    = Join-Path $saveDataDir 'Players'
                PlayerFilesFilter = @('*.sav')
            }
        }

        TestSaveFileValid = {
            param($path)
            (Test-PalSavFile -Path $path).Valid
        }

        ConfigFields = @(
            @{Key='ServerName'; Label='Nom du serveur'; Type='String'; Group='General'; Description='Nom affiche dans le navigateur de serveurs Palworld (liste publique/Steam).'}
            @{Key='ServerDescription'; Label='Description'; Type='String'; Group='General'; Description="Texte affiche sous le nom du serveur dans le navigateur de serveurs."}
            @{Key='AdminPassword'; Label='Mot de passe admin'; Type='String'; Group='General'; Description='Mot de passe requis pour les commandes d''administration en jeu et pour se connecter en RCON.'}
            @{Key='ServerPassword'; Label='Mot de passe serveur (vide = public)'; Type='String'; Group='General'; Description='Mot de passe demande pour rejoindre le serveur. Laisser vide = serveur public, n''importe qui peut rejoindre.'}

            @{Key='PublicPort'; Label='Port public'; Type='Int'; Group='Reseau'; Description='Port UDP principal du jeu - celui que les joueurs utilisent pour se connecter.'}
            @{Key='QueryPort'; Label='Port de requete (Steam)'; Type='Int'; Group='Reseau'; Description='Port UDP interroge par le navigateur de serveurs Steam pour afficher l''etat/le nombre de joueurs.'}
            @{Key='RCONEnabled'; Label='RCON active'; Type='Bool'; Group='Reseau'; Description='Active l''acces RCON (console d''administration a distance) sur ce serveur.'}
            @{Key='RCONPort'; Label='Port RCON'; Type='Int'; Group='Reseau'; Description='Port TCP utilise par RCON. Ne jamais l''exposer sur Internet - LAN/VPN/admin seulement.'}
            @{Key='RESTAPIEnabled'; Label='API REST activee'; Type='Bool'; Group='Reseau'; Description='Active l''API REST du serveur - c''est le canal que GDS Jeux utilise pour le statut, les joueurs, les annonces, les backups, etc.'}
            @{Key='RESTAPIPort'; Label='Port API REST'; Type='Int'; Group='Reseau'; Description='Port TCP de l''API REST.'}

            @{Key='ServerPlayerMaxNum'; Label='Joueurs max (serveur)'; Type='Int'; Group='Joueurs'; Description='Nombre maximum de joueurs pouvant etre connectes en meme temps sur le serveur.'}
            @{Key='CoopPlayerMaxNum'; Label='Joueurs max (coop)'; Type='Int'; Group='Joueurs'; Description='Nombre maximum de joueurs dans une meme session cooperative locale (ecran partage).'}
            @{Key='GuildPlayerMaxNum'; Label='Joueurs max (guilde)'; Type='Int'; Group='Joueurs'; Description='Nombre maximum de membres dans une meme guilde.'}

            @{Key='ExpRate'; Label="Taux d'experience"; Type='Float'; Group='Taux'; Description='Multiplicateur d''experience gagnee. 1 = normal, 2 = deux fois plus vite.'}
            @{Key='PalCaptureRate'; Label='Taux de capture'; Type='Float'; Group='Taux'; Description='Multiplicateur de la chance de capturer un Pal avec une Pal Sphere.'}
            @{Key='PalSpawnNumRate'; Label='Taux de spawn Pals'; Type='Float'; Group='Taux'; Description='Multiplicateur du nombre de Pals qui apparaissent dans le monde.'}
            @{Key='CollectionDropRate'; Label='Taux de drop (ressources)'; Type='Float'; Group='Taux'; Description='Multiplicateur de ressources obtenues en recoltant (bois, pierre, fibre...).'}
            @{Key='EnemyDropItemRate'; Label='Taux de drop (ennemis)'; Type='Float'; Group='Taux'; Description='Multiplicateur d''objets obtenus en vainquant des ennemis/Pals sauvages.'}
            @{Key='WorkSpeedRate'; Label='Vitesse de travail'; Type='Float'; Group='Taux'; Description='Multiplicateur de vitesse de travail des Pals assignes aux taches de la base.'}

            @{Key='Difficulty'; Label='Difficulte'; Type='Enum'; Options=@('None','Casual','Normal','Hard'); Group='Regles'; Description='Niveau de difficulte general du serveur (degats recus, ressources necessaires, etc.).'}
            @{Key='DeathPenalty'; Label='Penalite de mort'; Type='Enum'; Options=@('None','Item','ItemAndEquipment','All'); Group='Regles'; Description='Ce qu''un joueur perd a sa mort : None=rien, Item=objets, ItemAndEquipment=objets+equipement, All=tout dont les Pals.'}
            @{Key='bIsPvP'; Label='PvP active'; Type='Bool'; Group='Regles'; Description='Active le combat joueur contre joueur (PvP) sur ce serveur.'}
            @{Key='bEnablePlayerToPlayerDamage'; Label='Degats entre joueurs'; Type='Bool'; Group='Regles'; Description='Autorise les joueurs a se blesser directement entre eux (hors regles PvP structurees).'}
            @{Key='bEnableFriendlyFire'; Label='Tir ami'; Type='Bool'; Group='Regles'; Description='Autorise les degats entre membres d''une meme guilde.'}
            @{Key='bHardcore'; Label='Mode hardcore'; Type='Bool'; Group='Regles'; Description='Mode hardcore : consequences de mort plus severes (peut aller jusqu''a la perte totale du personnage selon le reste de la config).'}
            @{Key='bAllowClientMod'; Label='Autoriser les mods client'; Type='Bool'; Group='Regles'; Description='Autorise les joueurs utilisant des mods cote client a se connecter au serveur.'}
            @{Key='AutoSaveSpan'; Label='Intervalle auto-save (min)'; Type='Int'; Group='Regles'; Description='Intervalle en minutes entre deux sauvegardes automatiques du monde.'}
        )

        ReadConfigFields = {
            param($cfg)
            # Serveur neuf : PalWorldSettings.ini n'existe pas encore (avant l'installation
            # SteamCMD). Champs vides plutot qu'une erreur ; le fichier est cree des que
            # DefaultPalWorldSettings.ini est la (voir Initialize-GdSPalWorldSettingsIni).
            if (-not (Initialize-GdSPalWorldSettingsIni -Cfg $cfg)) { return @{} }
            $settings = Get-PalWorldSettings -Path $cfg.SettingsIniPath
            $values = @{}
            foreach ($key in $settings.Keys) { $values[$key] = $settings[$key].Value }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            # Set-PalWorldSettingsValues attend @{Value=...; Quoted=<bool>} par cle - Quoted suit
            # le meme type que celui deja dans le fichier .ini courant (le seul endroit qui sait
            # si une valeur donnee y est entre guillemets ou non), pas le Type declaratif de
            # ConfigFields qui ne concerne que le rendu des controles WPF.
            if (-not (Initialize-GdSPalWorldSettingsIni -Cfg $cfg)) {
                throw "Les reglages Palworld seront modifiables une fois le serveur installe : PalWorldSettings.ini n'existe pas encore. Lance l'installation (Mettre a jour, Tableau de bord), puis reessaie."
            }
            $current = Get-PalWorldSettings -Path $cfg.SettingsIniPath
            $toWrite = @{}
            foreach ($key in $values.Keys) {
                $quoted = if ($current.Contains($key)) { $current[$key].Quoted } else { $false }
                $toWrite[$key] = @{ Value = [string]$values[$key]; Quoted = $quoted }
            }
            Set-PalWorldSettingsValues -Values $toWrite -Path $cfg.SettingsIniPath
        }

        GetLogPath = {
            param($cfg)
            Get-PalServerLogPath -Cfg $cfg
        }

        GetChatMessages = {
            <# Le chat en jeu de Palworld n'est PAS dans PalServer.log (pas ecrit sur cette
               installation, voir Get-PalServerLogPath) mais dans le journal JSON de PalDefender
               (un objet JSON par ligne, prefixe par "[HH:MM:SS][info] "), evenement
               "event":"chat" avec details=[canal, message, guilde). Format confirme en lisant le
               vrai journal de MonServeurPalworld le 2026-08-29 - aucune doc officielle PalDefender pour
               ce format. Sans PalDefender installe, retourne juste un tableau vide (pas d'erreur)
               comme le reste du journal dans ce cas. #>
            param($cfg, $tailLines)
            $logPath = Get-PalServerLogPath -Cfg $cfg
            if (-not (Test-Path -LiteralPath $logPath)) { return @() }
            $lines = Get-Content -LiteralPath $logPath -Tail $tailLines -ErrorAction SilentlyContinue
            $result = New-Object System.Collections.Generic.List[object]
            foreach ($line in $lines) {
                if ($line -notmatch '"event":\s*"chat"') { continue }
                $jsonText = $line -replace '^\[\d{2}:\d{2}:\d{2}\]\[\w+\]\s*', ''
                $obj = $null
                try { $obj = $jsonText | ConvertFrom-Json -ErrorAction Stop } catch { continue }
                if ($obj.event -ne 'chat') { continue }
                $details = @($obj.details)
                $result.Add([PSCustomObject]@{
                    Time    = $obj.timestamp
                    Player  = $obj.playername
                    Guild   = if ($details.Count -ge 3) { $details[2] } else { '' }
                    Message = if ($details.Count -ge 2) { $details[1] } else { '' }
                })
            }
            # PAS "@($result)" ici - bug connu de Windows PowerShell 5.1 ("Les types des
            # arguments ne correspondent pas." / ArgumentException dans PSToObjectArrayBinder)
            # quand un System.Collections.Generic.List[object] retourne d'un scriptblock est
            # enveloppe par l'operateur @() - .ToArray() l'evite completement (confirme en test
            # le 2026-08-29).
            $result.ToArray()
        }
    }

    ArkAscended = @{
        ProcessNames = @('ArkAscendedServer.exe')
        # App ID Steam du serveur dedie ARK: Survival Ascended (outil "ARK Survival Ascended
        # Dedicated Server" sur Steam) - fixe, propre au jeu.
        SteamAppId = '2430930'

        # Ligne exacte ecrite dans ShooterGame.log une fois le serveur reellement pret a accepter
        # des connexions (voir Get-GdSServerReadyStateFor) - confirmee en conditions reelles
        # 2026-08-30. Le processus existe bien avant ce point (souvent 1-5 minutes d'ecart) : sans
        # ce marqueur, le rond de statut passerait vert des le lancement du .exe, pas quand le
        # serveur est vraiment joignable.
        ReadyLogPattern = 'Server has completed startup and is now advertising for join.'

        GetStartCommand = {
            param($cfg)
            $exe = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\AsaApiLoader.exe'
            if ($cfg.AsaApiDisabled -or -not (Test-Path -LiteralPath $exe)) {
                # Pas de chargeur de mods (ArkApi) installe, ou API desactivee sur ce profil (case
                # de l'onglet Parametres, utile quand AsaApi n'est pas encore compatible avec la
                # derniere version du jeu) - relance directement l'executable natif du jeu.
                $exe = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\ArkAscendedServer.exe'
            }
            $workDir = Split-Path -Parent $exe

            if ($cfg.RawCommandLine) {
                # Rejoue TEL QUEL une ligne de commande capturee sur un processus reellement en
                # cours (voir Win32_Process.CommandLine) - la methode la plus fiable pour un
                # serveur ARK deja installe : le premier argument (carte + SessionName) utilise
                # des guillemets echappes tres particuliers, fragiles a reconstruire soi-meme.
                return [PSCustomObject]@{ Exe = $exe; Arguments = $cfg.RawCommandLine; WorkingDirectory = $workDir }
            }

            # Reconstruction a partir de champs explicites, pour un NOUVEAU profil jamais lance
            # (pas de commande existante a rejouer). Syntaxe standard documentee d'ARK - PAS
            # verifiee en conditions reelles contrairement au mode RawCommandLine ci-dessus.
            if (-not $cfg.MapName) { throw "MapName non configure - impossible de construire la commande de demarrage." }
            $argsList = New-Object System.Collections.Generic.List[string]
            $mapArg = "`"$($cfg.MapName)`""
            if ($cfg.SessionName) { $mapArg += "?SessionName=`"$($cfg.SessionName)`"" }
            $argsList.Add($mapArg)
            if ($cfg.Port) { $argsList.Add("-port=$($cfg.Port)") }
            if ($cfg.QueryPort) { $argsList.Add("-queryport=$($cfg.QueryPort)") }
            if ($cfg.RCONPort) { $argsList.Add('-RCONEnabled'); $argsList.Add("-RCONPort=$($cfg.RCONPort)") }
            if ($cfg.MaxPlayers) { $argsList.Add("-WinLiveMaxPlayers=$($cfg.MaxPlayers)") }
            if ($cfg.Mods -and @($cfg.Mods).Count -gt 0) { $argsList.Add("-mods=$(@($cfg.Mods) -join ',')") }
            if ($cfg.ClusterId) { $argsList.Add("-clusterid=$($cfg.ClusterId)") }
            if ($cfg.ClusterDirOverride) { $argsList.Add("-ClusterDirOverride=`"$($cfg.ClusterDirOverride)`"") }
            if ($cfg.Culture) { $argsList.Add("-culture=$($cfg.Culture)") }
            $argsList.Add('-ServerPlatform=ALL')
            $argsList.Add('-NoTransferFromFiltering')
            $argsList.Add('-servergamelog')
            foreach ($extra in @($cfg.ExtraArgs)) { if ($extra) { $argsList.Add([string]$extra) } }

            # ARK n'accepte ni ServerAdminPassword ni RCONEnabled/RCONPort de facon fiable en
            # argument de ligne de commande - seul le .ini (GameUserSettings.ini,
            # [ServerSettings]) les lit reellement (verifie contre la doc officielle ARK Wiki et
            # plusieurs guides d'hebergeurs, aout 2026 : "there is no -RCONPort= flag" / le RCON
            # se configure uniquement dans le .ini). Les flags -RCONEnabled/-RCONPort ci-dessus
            # sont laisses au cas ou ils seraient lus par une version future, mais ne doivent PAS
            # etre le seul mecanisme. Pour qu'un profil neuf soit utilisable des le premier
            # demarrage (RCON repondant sans intervention manuelle), on pre-seme le .ini ici si
            # absent. Ne touche jamais une valeur deja presente dans le .ini (config manuelle de
            # l'utilisateur prioritaire).
            $iniPath = Get-GdSArkIniPath -Cfg $cfg
            Apply-GdSArkPreStartIniSettings -Cfg $cfg
            if ($cfg.AdminPassword) {
                $existingPass = Read-GdSIniKeyValue -Path $iniPath -Key 'ServerAdminPassword'
                if (-not $existingPass) {
                    Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ServerAdminPassword' -Value $cfg.AdminPassword
                }
            }
            if ($cfg.RCONPort) {
                $existingRconPort = Read-GdSIniKeyValue -Path $iniPath -Key 'RCONPort'
                if (-not $existingRconPort) {
                    Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'RCONEnabled' -Value 'True'
                    Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'RCONPort' -Value ([string]$cfg.RCONPort)
                }
            }
            # Contrairement a AdminPassword/RCONPort (config manuelle prioritaire, pre-seme
            # seulement si absent), ActiveMods est entierement pilote par GdSJeux (onglet Mods -
            # recherche/installation CurseForge) : on l'ecrase a CHAQUE demarrage pour refleter
            # exactement $cfg.Mods, meme motif que le mirroir complet de server.cfg pour Rust.
            # Confirme (recherche web, doc communautaire ARK Ascended) : -mods= en ligne de
            # commande NE SUFFIT PAS seul, ActiveMods=<ids> sous [ServerSettings] est requis en
            # plus pour que le serveur telecharge/charge reellement les mods CurseForge.
            $activeModsValue = if ($cfg.Mods -and @($cfg.Mods).Count -gt 0) { @($cfg.Mods) -join ',' } else { '' }
            if ($cfg.SessionName) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'SessionSettings' -Key 'SessionName' -Value ([string]$cfg.SessionName)
            }
            if ($cfg.MaxPlayers) {
                Set-GdSIniKeyValue -Path $iniPath -Section '/Script/Engine.GameSession' -Key 'MaxPlayers' -Value ([string]$cfg.MaxPlayers)
            }
            Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ActiveMods' -Value $activeModsValue
            Enable-GdSArkChatLogSettings -Cfg $cfg

            [PSCustomObject]@{ Exe = $exe; Arguments = $argsList.ToArray(); WorkingDirectory = $workDir }
        }

        StopGraceful = {
            param($cfg, $waitSeconds, $message)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                # DoExit sauvegarde normalement le monde, mais une sauvegarde explicite juste
                # avant reduit la fenetre ou un profil fraichement telecharge d'un cluster peut
                # rester uniquement en memoire. SaveWorld est best-effort : s'il echoue, on tente
                # quand meme DoExit, qui reste le vrai mecanisme d'arret propre d'ARK.
                try { Invoke-GdSArkSaveWorldForConfig -Cfg $cfg -SettleSeconds 2 | Out-Null } catch {}
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'DoExit' | Out-Null
                return $true
            } catch { return $false }
        }

        TestResponsive = {
            param($cfg)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                # ListPlayers (pas GetChat) : GetChat VIDE le tampon de chat cote serveur a chaque
                # appel (voir Get-GdSArkChatBufferTail) - l'utiliser comme simple sonde de
                # disponibilite avalait silencieusement tout message en attente entre deux
                # rafraichissements du panneau Chat, a chaque tick pendant qu'un retour en ligne
                # est attendu (Wait-GdSServerOnlineAndAnnounce/Step-PalOnlineWatch) ou a chaque
                # execution d'Invoke-AntiCrash.
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'ListPlayers' | Out-Null
                return $true
            } catch { return $false }
        }

        GetPlayers = {
            param($cfg)
            $port = Get-GdSArkRconPort -Cfg $cfg
            $pass = Get-GdSArkAdminPassword -Cfg $cfg
            # -TimeoutMs court : sondee a CHAQUE tick du minuteur (3s). Mesure en conditions
            # reelles (2026-08-30) : ~90-100ms pour un RCON local sain - le defaut de 4000ms
            # n'a d'utilite que pour detecter un serveur qui ne repond VRAIMENT pas, et bloquerait
            # sinon l'UI bien plus longtemps que l'intervalle du tick lui-meme.
            $raw = Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'ListPlayers' -TimeoutMs 1500
            if ($raw -match 'No Players Connected') { return @() }
            $result = New-Object System.Collections.Generic.List[object]
            $details = Get-GdSArkPlayerDetailsFromLogs -Cfg $cfg
            foreach ($line in ($raw -split "`r?`n")) {
                if ($line -match '^\s*\d+\.\s*(.+?),\s*([0-9a-fA-F]+)\s*$') {
                    $name = $Matches[1].Trim()
                    $userId = $Matches[2].Trim()
                    $detail = Get-GdSArkPlayerDetail -Details $details -Name $name -UserId $userId
                    $profileFile = Get-GdSArkPlayerProfileFile -Cfg $cfg -UserId $userId
                    $result.Add([PSCustomObject]@{
                        Name       = $name
                        UserId     = $userId
                        Character  = if ($detail -and $detail.Character) { $detail.Character } else { '' }
                        IpAddress  = if ($detail -and $detail.IpAddress) { $detail.IpAddress } else { '' }
                        LastSeen   = if ($detail -and $detail.LastSeen) { $detail.LastSeen } else { '' }
                        Platform   = if ($detail -and $detail.Platform) { $detail.Platform } else { '' }
                        ProfileId  = if ($profileFile) { $profileFile.Name } else { '' }
                    })
                }
            }
            $result.ToArray()
        }

        KickPlayer = {
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "KickPlayer $userId" | Out-Null
                return $true
            } catch { return $false }
        }

        BanPlayer = {
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "BanPlayer $userId" | Out-Null
                return $true
            } catch { return $false }
        }

        GetBanList = {
            <# RCON BanPlayer ecrit dans BanList.txt (ARK garde les deux en phase - voir
               Get-GdSArkBanListPath). Un ID par ligne (EOS ID ou SteamID64 selon la version du
               jeu), sans nom associe - contrairement a Palworld, ARK n'a pas d'API qui mappe
               un ID banni vers un nom de joueur, donc Name reste vide ici plutot que devine. #>
            param($cfg)
            $path = Get-GdSArkBanListPath -Cfg $cfg
            if (-not (Test-Path -LiteralPath $path)) { return @() }
            @(Get-Content -LiteralPath $path | ForEach-Object {
                $id = $_.Trim().Trim('"')
                if ([string]::IsNullOrWhiteSpace($id)) { return }
                [PSCustomObject]@{ Name = '(nom inconnu)'; PlayerId = $id }
            })
        }

        UnbanPlayer = {
            param($cfg, $playerId)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "UnbanPlayer $playerId" | Out-Null
                return $true
            } catch { return $false }
        }

        SendIngameMessage = {
            param($cfg, $message)
            try {
                $port = Get-GdSArkRconPort -Cfg $cfg
                $pass = Get-GdSArkAdminPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "ServerChat $message" | Out-Null
            } catch {}
        }

        GetChatMessages = {
            <# ARK ecrit les messages de jeu dans ServerGame.*.log quand -servergamelog est actif.
               Cette source persistante est prioritaire pour le panel; RCON GetChat reste un
               complement best-effort pour les profils sans journal de chat ou les messages tout
               frais pas encore flushes. #>
            param($cfg, $tailLines)
            $messages = New-Object System.Collections.Generic.List[object]
            $seen = @{}
            foreach ($msg in @(Get-GdSArkChatFromServerGameLog -Cfg $cfg -TailLines $tailLines)) {
                $key = "$($msg.Time)|$($msg.Player)|$($msg.Message)"
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $messages.Add($msg)
            }
            if ((Get-GdSServerStatus).Running) { Add-GdSArkChatFromRcon -Cfg $cfg }
            foreach ($msg in @(Get-GdSArkChatBufferTail -Cfg $cfg -TailLines $tailLines)) {
                $key = "$($msg.Time)|$($msg.Player)|$($msg.Message)"
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $messages.Add($msg)
            }
            $start = [Math]::Max(0, $messages.Count - $tailLines)
            @($messages.GetRange($start, $messages.Count - $start))
        }

        ReadConfigValue = {
            param($cfg, $key)
            Read-GdSIniKeyValue -Path (Get-GdSArkIniPath -Cfg $cfg) -Key $key
        }

        GetWorldSaveFiles = {
            param($cfg)
            if (-not $cfg.MapName) { throw "MapName non configure - impossible de localiser la sauvegarde ARK." }
            $dir = Join-Path $cfg.ServerDir "ShooterGame\Saved\SavedArks\$($cfg.MapName)"
            [PSCustomObject]@{
                SourceDir         = $dir
                MainFiles         = @("$($cfg.MapName).ark")
                PlayerFilesDir    = $dir
                PlayerFilesFilter = @('*.arkprofile', '*.arktribe', '*.arktributetribe')
                # ARK lit ces fichiers directement a la racine du dossier de carte. Le dossier
                # PlayerFiles existe seulement DANS les sauvegardes GdS pour les ranger; il ne
                # doit jamais etre reproduit comme sous-dossier dans SavedArks\<MapName>.
                PlayerFilesFlat   = $true
            }
        }

        PrepareBackup = {
            param($cfg)
            # Une copie disque plus frequente ne sert a rien si le profil transfere existe encore
            # uniquement en memoire. On force d'abord ARK a ecrire monde + profils, puis seulement
            # GdS copie les fichiers coherents vers le backup externe.
            Invoke-GdSArkSaveWorldForConfig -Cfg $cfg -SettleSeconds 2 | Out-Null
        }

        TestSaveFileValid = {
            param($path)
            # Pas d'entete binaire connu/documente pour .ark (contrairement au format .sav de
            # Palworld) - seule verification raisonnable sans decodeur du format : le fichier
            # existe et n'est pas vide.
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            (Get-Item -LiteralPath $path).Length -gt 0
        }

        # Les champs necessaires pour qu'un profil ARK demarre et fonctionne (voir
        # GetStartCommand ci-dessus qui les consomme). MapName n'apparait PAS ici : la GUI le
        # gere via son propre selecteur de carte insere dans le groupe "General" (voir
        # Insert-GdSArkMapRow dans GdSJeux.ps1), pas comme un champ texte generique - persiste
        # quand meme via ReadConfigFields/WriteConfigFields ci-dessous pour les autres usages.
        ConfigFields = @(
            @{Key='SessionName'; Label='Nom de session (visible dans le browser de serveurs)'; Type='String'; Group='General'; Description='Nom du serveur affiche dans le navigateur de serveurs ARK et sur Steam.'}
            @{Key='AdminPassword'; Label='Mot de passe admin (RCON)'; Type='String'; Group='General'; Description='Mot de passe admin utilise pour les commandes en jeu ET pour se connecter en RCON.'}
            @{Key='Culture'; Label='Langue du serveur'; Type='String'; Group='General'; Description='Code de langue du serveur (ex: fr, en) - influence certains messages systeme.'}

            @{Key='Port'; Label='Port de jeu'; Type='Int'; Group='Reseau'; Description='Port UDP principal du jeu - celui que les joueurs utilisent pour se connecter.'}
            @{Key='QueryPort'; Label='Port de requete (Steam)'; Type='Int'; Group='Reseau'; Description='Port UDP interroge par le navigateur de serveurs Steam pour afficher l''etat/le nombre de joueurs.'}
            @{Key='RCONPort'; Label='Port RCON'; Type='Int'; Group='Reseau'; Description='Port TCP RCON. Ne jamais l''exposer sur Internet - LAN/VPN/admin seulement.'}
            @{Key='MaxPlayers'; Label='Joueurs max'; Type='Int'; Group='Reseau'; Description='Nombre maximum de joueurs pouvant etre connectes en meme temps.'}

            @{Key='ClusterId'; Label='ID de cluster (vide = pas de cluster)'; Type='String'; Group='Cluster'; Description='Identifiant partage entre plusieurs serveurs ARK pour transferer personnages/objets/dinos entre eux (via Obelisque). Vide = cluster desactive.'}
            @{Key='ClusterDirOverride'; Label='Dossier de cluster partage'; Type='String'; Group='Cluster'; Description='Dossier sur le disque ou les donnees de transfert cluster sont stockees - doit etre identique et accessible sur tous les serveurs du meme cluster.'}

            @{Key='Mods'; Label='Mods actifs (IDs CurseForge separes par virgules)'; Type='String'; Group='Mods'; Description='IDs CurseForge des mods a charger, separes par des virgules (ARK Ascended n''a pas de Workshop Steam fonctionnel - ses mods sont exclusivement sur CurseForge). L''ordre peut compter pour des mods qui dependent les uns des autres.'}
            @{Key='DisabledMods'; Label='Mods desactives (IDs CurseForge separes par virgules)'; Type='String'; Group='Mods'; Description='IDs CurseForge des mods installes mais desactives (voir onglet Mods) - ne sont PAS charges au demarrage, contrairement au champ Mods actifs ci-dessus.'}

            # ExtraArgs existe deja dans le schema config.json et est deja consomme par
            # GetStartCommand (foreach $extra in $cfg.ExtraArgs) - ne manquait qu'un champ pour
            # le voir/l'editer, plutot que de devoir modifier le config.json a la main. Un
            # argument par ligne (pas de separateur a interpreter, chaque argument peut deja
            # contenir des espaces/guillemets).
            @{Key='ExtraArgs'; Label='Arguments de lancement supplementaires (un par ligne)'; Type='Multiline'; Group='Avance'; Description='Arguments de ligne de commande ajoutes au lancement du serveur, un par ligne - pour des options avancees non couvertes ailleurs dans cette grille.'}
        )

        ReadConfigFields = {
            param($cfg)
            $values = @{}
            foreach ($key in @('MapName', 'SessionName', 'AdminPassword', 'Culture', 'Port', 'QueryPort', 'RCONPort', 'MaxPlayers', 'ClusterId', 'ClusterDirOverride')) {
                $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { '' }
            }
            # Port/QueryPort/RCONPort : le .ini est ce que le serveur utilise VRAIMENT (le moteur
            # les reecrit lui-meme a chaque lancement, et RCONPort n'existe meme QUE la - jamais en
            # ligne de commande). Si un admin edite le .ini directement (page Configuration
            # complete ARK, ou a la main), GdSJeux doit refleter cette valeur ici au lieu de
            # rester bloque sur l'ancienne valeur de config.json - meme principe deja utilise par
            # Get-GdSArkRconPort pour les connexions RCON reelles, applique maintenant a
            # l'affichage aussi. Ecraser $values (pas juste completer) : c'est la valeur qui doit
            # apparaitre dans le champ.
            # $cfg peut etre un objet minimal (tests, ou tout futur appelant qui ne construit que
            # les champs qu'il teste) sans ServerDir/SettingsIniPath - Get-GdSArkIniPath n'est pas
            # defensif sur ce cas (Join-Path leve si ServerDir est absent), donc on vérifie d'abord.
            if ($cfg.PSObject.Properties['SettingsIniPath'] -or $cfg.PSObject.Properties['ServerDir']) {
                $iniPath = Get-GdSArkIniPath -Cfg $cfg
                if ($iniPath -and (Test-Path -LiteralPath $iniPath)) {
                    foreach ($portKey in @('Port', 'QueryPort', 'RCONPort')) {
                        $fromIni = Read-GdSIniKeyValue -Path $iniPath -Key $portKey
                        if ($fromIni) { $values[$portKey] = $fromIni }
                    }
                }
            }
            $values['Mods'] = if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) -join ',' } else { '' }
            $values['DisabledMods'] = if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) -join ',' } else { '' }
            $values['ExtraArgs'] = if ($cfg.PSObject.Properties['ExtraArgs']) { @($cfg.ExtraArgs) -join "`n" } else { '' }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            foreach ($key in $values.Keys) {
                if ($key -in @('Mods', 'DisabledMods', 'ExtraArgs')) { continue }
                $val = $values[$key]
                if ($key -in @('Port', 'QueryPort', 'RCONPort', 'MaxPlayers')) { $val = [int]$val }
                if ($cfg.PSObject.Properties[$key]) { $cfg.$key = $val } else { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue $val }
            }
            if ($values.Contains('Mods')) {
                $modsArray = @(($values['Mods'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['Mods']) { $cfg.Mods = $modsArray } else { $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue $modsArray }
            }
            if ($values.Contains('DisabledMods')) {
                $disabledArray = @(($values['DisabledMods'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['DisabledMods']) { $cfg.DisabledMods = $disabledArray } else { $cfg | Add-Member -NotePropertyName DisabledMods -NotePropertyValue $disabledArray }
            }
            if ($values.Contains('ExtraArgs')) {
                $extraArray = @(($values['ExtraArgs'] -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['ExtraArgs']) { $cfg.ExtraArgs = $extraArray } else { $cfg | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue $extraArray }
            }
            Save-GdSConfig -Config $cfg

            # Mirroir immediat dans le .ini pour les champs ARK que le moteur peut relire depuis
            # GameUserSettings.ini. La ligne de commande reste construite depuis config.json au
            # prochain demarrage, mais garder le .ini en phase evite qu'ARK ou les outils externes
            # retombent sur d'anciennes valeurs.
            $iniPath = Get-GdSArkIniPath -Cfg $cfg
            if ($values.Contains('SessionName') -and $values['SessionName']) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'SessionSettings' -Key 'SessionName' -Value $values['SessionName']
            }
            if ($values.Contains('MaxPlayers') -and $values['MaxPlayers']) {
                Set-GdSIniKeyValue -Path $iniPath -Section '/Script/Engine.GameSession' -Key 'MaxPlayers' -Value ([string]$values['MaxPlayers'])
            }
            if ($values.Contains('Mods')) {
                $activeModsValue = if ($cfg.Mods -and @($cfg.Mods).Count -gt 0) { @($cfg.Mods) -join ',' } else { '' }
                Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ActiveMods' -Value $activeModsValue
            }
            if ($values.Contains('AdminPassword') -and $values['AdminPassword']) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ServerAdminPassword' -Value $values['AdminPassword']
            }
            if ($values.Contains('RCONPort') -and $values['RCONPort']) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'RCONEnabled' -Value 'True'
                Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'RCONPort' -Value ([string]$values['RCONPort'])
            }
            # Port/QueryPort sont passes en ligne de commande a chaque lancement (contrairement a
            # RCONPort, voir plus haut) - le moteur les reecrit lui-meme dans le .ini au demarrage,
            # donc ce mirroir n'est pas strictement necessaire au fonctionnement. On le fait quand
            # meme pour que l'onglet Reseau reflete tout de suite la nouvelle valeur au lieu
            # d'afficher une derive jusqu'au prochain redemarrage du serveur.
            if ($values.Contains('QueryPort') -and $values['QueryPort']) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'QueryPort' -Value ([string]$values['QueryPort'])
            }
            if ($values.Contains('Port') -and $values['Port']) {
                Set-GdSIniKeyValue -Path $iniPath -Section 'SessionSettings' -Key 'Port' -Value ([string]$values['Port'])
            }
            Enable-GdSArkChatLogSettings -Cfg $cfg
        }

        GetLogPath = {
            param($cfg)
            # ShooterGame.log (connexions, chat, RCON...) est l'equivalent ARK du PalServer.log -
            # le plus utile une fois le serveur demarre. Tant qu'il n'existe pas encore (le moteur
            # de jeu n'a pas fini de demarrer, ex: ArkApi en train de reconstruire son cache
            # d'offsets apres une mise a jour), on retombe sur le plus recent journal ArkApi pour
            # au moins voir la progression du chargement des plugins.
            $shooterLog = Join-Path $cfg.ServerDir 'ShooterGame\Saved\Logs\ShooterGame.log'
            if (Test-Path -LiteralPath $shooterLog) { return $shooterLog }
            $arkApiLogDir = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\logs'
            if (Test-Path -LiteralPath $arkApiLogDir) {
                $latest = Get-ChildItem -LiteralPath $arkApiLogDir -Filter 'ArkApi_*.log' -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if ($latest) { return $latest.FullName }
            }
            $shooterLog
        }
    }

    ConanExiles = @{
        ProcessNames = @('ConanSandboxServer.exe', 'ConanSandboxServer-Win64-Shipping.exe')
        # App ID Steam du serveur dedie Conan Exiles ("Conan Exiles Dedicated Server" sur Steam) -
        # fixe, propre au jeu.
        SteamAppId = '443030'

        # NON verifiee en conditions reelles (aucun serveur Conan Exiles installe sur cette
        # machine au moment de l'ecriture, 2026-09-11) - a confirmer/corriger contre
        # ConanSandbox\Saved\Logs\ConanSandbox.log au premier lancement reel, meme demarche que
        # ReadyLogPattern d'ARK en son temps. $null = le rond de statut ne distinguera pas encore
        # "processus lance" de "vraiment pret" pour ce jeu tant que non renseigne.
        ReadyLogPattern = $null

        GetStartCommand = {
            param($cfg)
            Assert-GdSConanPortLayout -Port $cfg.Port -QueryPort $cfg.QueryPort -RCONPort $cfg.RCONPort

            $exe = Get-GdSConanExecutablePath -Cfg $cfg
            $workDir = Split-Path -Parent $exe

            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add('-log')
            if ($cfg.Port) { $argsList.Add("-Port=$($cfg.Port)") }
            if ($cfg.QueryPort) { $argsList.Add("-QueryPort=$($cfg.QueryPort)") }
            if ($cfg.MaxPlayers) { $argsList.Add("-MaxPlayers=$($cfg.MaxPlayers)") }
            foreach ($extra in @($cfg.ExtraArgs)) { if ($extra) { $argsList.Add([string]$extra) } }

            # Conan Exiles n'accepte ServerName/AdminPassword/RCON que via ses 3 fichiers .ini
            # (Engine.ini, Game.ini, ServerSettings.ini) - jamais en ligne de commande pour ces
            # reglages (voir doc communautaire, aout 2026). Pre-seme les 3 fichiers au premier
            # lancement sans jamais ecraser une valeur deja presente - meme garde-fou que
            # l'adaptateur ArkAscended.
            $engineIni = Get-GdSConanEngineIniPath -Cfg $cfg
            if ($cfg.ServerName) {
                $existingName = Read-GdSIniKeyValue -Path $engineIni -Key 'ServerName'
                if (-not $existingName) {
                    Set-GdSIniKeyValue -Path $engineIni -Section 'OnlineSubsystemSteam' -Key 'ServerName' -Value $cfg.ServerName
                }
            }

            $gameIni = Get-GdSConanGameIniPath -Cfg $cfg
            if ($cfg.MaxPlayers) {
                $existingMax = Read-GdSIniKeyValue -Path $gameIni -Key 'MaxPlayers'
                if (-not $existingMax) {
                    Set-GdSIniKeyValue -Path $gameIni -Section '/script/engine.gamesession' -Key 'MaxPlayers' -Value ([string]$cfg.MaxPlayers)
                }
            }
            if ($cfg.RconPassword -and $cfg.RCONPort) {
                $existingRconPort = Read-GdSIniKeyValue -Path $gameIni -Key 'RconPort'
                if (-not $existingRconPort) {
                    Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconEnabled' -Value '1'
                    Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconPassword' -Value $cfg.RconPassword
                    Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconPort' -Value ([string]$cfg.RCONPort)
                }
            }

            $settingsIni = Get-GdSConanServerSettingsIniPath -Cfg $cfg
            if ($cfg.AdminPassword) {
                $existingAdmin = Read-GdSIniKeyValue -Path $settingsIni -Key 'AdminPassword'
                if (-not $existingAdmin) {
                    Set-GdSIniKeyValue -Path $settingsIni -Section 'ServerSettings' -Key 'AdminPassword' -Value $cfg.AdminPassword
                }
            }

            [PSCustomObject]@{ Exe = $exe; Arguments = $argsList.ToArray(); WorkingDirectory = $workDir }
        }

        StopGraceful = {
            param($cfg, $waitSeconds, $message)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'shutdownserver' | Out-Null
                return $true
            } catch { return $false }
        }

        TestResponsive = {
            param($cfg)
            if (-not $cfg.QueryPort) { return $false }
            $udp = New-Object System.Net.Sockets.UdpClient
            $udp.Client.ReceiveTimeout = 800
            try {
                $endpoint = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse('127.0.0.1')), ([int]$cfg.QueryPort)
                $prefix = [byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x54)
                $payload = [System.Text.Encoding]::ASCII.GetBytes("Source Engine Query`0")
                $packet = New-Object byte[] ($prefix.Length + $payload.Length)
                [Array]::Copy($prefix, 0, $packet, 0, $prefix.Length)
                [Array]::Copy($payload, 0, $packet, $prefix.Length, $payload.Length)
                [void]$udp.Send($packet, $packet.Length, $endpoint)
                $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
                $response = $udp.Receive([ref]$remote)
                return ($response.Length -gt 0)
            } catch { return $false } finally { $udp.Close() }
        }

        GetPlayers = {
            <# Format de sortie de "listplayers" NON verifie en conditions reelles - a
               confirmer/ajuster au premier test contre un vrai serveur Conan Exiles. #>
            param($cfg)
            $port = Get-GdSConanRconPort -Cfg $cfg
            $pass = Get-GdSConanRconPassword -Cfg $cfg
            $raw = Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'listplayers' -TimeoutMs 1500
            $result = New-Object System.Collections.Generic.List[object]
            foreach ($line in ($raw -split "`r?`n")) {
                $line = $line.Trim()
                if (-not $line -or $line -match '^(No players|Idx|-+)') { continue }
                $result.Add([PSCustomObject]@{ Name = $line; UserId = $line })
            }
            $result.ToArray()
        }

        KickPlayer = {
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "kickplayer $userId" | Out-Null
                return $true
            } catch { return $false }
        }

        BanPlayer = {
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "banplayer $userId" | Out-Null
                return $true
            } catch { return $false }
        }

        GetBanList = {
            <# Contrairement a ARK (fichier BanList.txt local), Conan Exiles expose une vraie
               commande RCON pour lire la liste des bannis - pas de lecture de fichier necessaire.
               Format de sortie NON verifie en conditions reelles - a confirmer au premier test. #>
            param($cfg)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                $raw = Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'listbans'
                @($raw -split "`r?`n" | ForEach-Object {
                    $id = $_.Trim()
                    if ([string]::IsNullOrWhiteSpace($id)) { return }
                    [PSCustomObject]@{ Name = '(nom inconnu)'; PlayerId = $id }
                })
            } catch { @() }
        }

        UnbanPlayer = {
            param($cfg, $playerId)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "unbanplayer $playerId" | Out-Null
                return $true
            } catch { return $false }
        }

        SendIngameMessage = {
            param($cfg, $message)
            try {
                $port = Get-GdSConanRconPort -Cfg $cfg
                $pass = Get-GdSConanRconPassword -Cfg $cfg
                Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "broadcast $message" | Out-Null
            } catch {}
        }

        ReadConfigValue = {
            param($cfg, $key)
            Read-GdSIniKeyValue -Path (Get-GdSConanEngineIniPath -Cfg $cfg) -Key $key
        }

        GetWorldSaveFiles = {
            <# Contrairement a ARK/Palworld, TOUTE la sauvegarde Conan Exiles vit dans un seul
               fichier SQLite (game.db) - pas de dossier par joueur/monde separe. #>
            param($cfg)
            $dir = Join-Path $cfg.ServerDir 'ConanSandbox\Saved'
            [PSCustomObject]@{
                SourceDir         = $dir
                MainFiles         = @('game.db')
                PlayerFilesDir    = $dir
                PlayerFilesFilter = @()
            }
        }

        TestSaveFileValid = {
            <# game.db est un vrai fichier SQLite - contrairement au format .ark non documente
               d'ARK, SQLite a un en-tete magique documente et stable ("SQLite format 3", 16
               octets) qu'on peut verifier reellement plutot que de se contenter de "existe et
               non-vide". #>
            param($path)
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            $file = Get-Item -LiteralPath $path
            if ($file.Length -lt 16) { return $false }
            $stream = [System.IO.File]::OpenRead($path)
            try {
                $header = New-Object byte[] 16
                $stream.Read($header, 0, 16) | Out-Null
            } finally { $stream.Close() }
            $expected = [System.Text.Encoding]::ASCII.GetBytes("SQLite format 3`0")
            -not (Compare-Object $header $expected)
        }

        ConfigFields = @(
            @{Key='ServerName'; Label='Nom du serveur (visible dans le navigateur Steam)'; Type='String'; Group='General'; Description='Nom du serveur affiche dans le navigateur de serveurs Conan Exiles et sur Steam.'}
            @{Key='AdminPassword'; Label='Mot de passe admin (en jeu)'; Type='String'; Group='General'; Description='Mot de passe utilise en jeu via "Server Settings > Make Me Admin" - distinct du mot de passe RCON.'}
            @{Key='RconPassword'; Label='Mot de passe RCON (distant)'; Type='String'; Group='General'; Description='Mot de passe pour la connexion RCON a distance - jamais le meme que le mot de passe admin en jeu sur Conan Exiles.'}

            @{Key='Port'; Label='Port de jeu'; Type='Int'; Group='Reseau'; Description='Port UDP principal du jeu - celui que les joueurs utilisent pour se connecter.'}
            @{Key='QueryPort'; Label='Port de requete (Steam)'; Type='Int'; Group='Reseau'; Description='Port UDP interroge par le navigateur de serveurs Steam pour afficher l''etat/le nombre de joueurs.'}
            @{Key='RCONPort'; Label='Port RCON'; Type='Int'; Group='Reseau'; Description='Port TCP RCON. Ne jamais l''exposer sur Internet - LAN/VPN/admin seulement.'}
            @{Key='MaxPlayers'; Label='Joueurs max'; Type='Int'; Group='Reseau'; Description='Nombre maximum de joueurs pouvant etre connectes en meme temps.'}

            @{Key='MaxNudity'; Label='Nudite max (0 aucune / 1 partielle / 2 complete)'; Type='Enum'; Options=@('0','1','2'); Group='General'; Description='Reglage MaxNudity de Conan Exiles dans ServerSettings.ini. Selon les clients/regions, le jeu peut limiter l''affichage cote joueur.'}

            @{Key='PlayerXPRateMultiplier'; Label='XP globale'; Type='Float'; Group='XP'; Description='Multiplicateur global d''experience. 1 = normal, 2 = deux fois plus vite.'}
            @{Key='PlayerXPKillMultiplier'; Label='XP de combat'; Type='Float'; Group='XP'; Description='Multiplicateur d''experience gagnee en tuant des ennemis.'}
            @{Key='PlayerXPHarvestMultiplier'; Label='XP de recolte'; Type='Float'; Group='XP'; Description='Multiplicateur d''experience gagnee en recoltant.'}
            @{Key='PlayerXPCraftMultiplier'; Label='XP de craft'; Type='Float'; Group='XP'; Description='Multiplicateur d''experience gagnee en fabriquant des objets.'}
            @{Key='PlayerXPTimeMultiplier'; Label='XP passive'; Type='Float'; Group='XP'; Description='Multiplicateur d''experience gagnee avec le temps.'}

            @{Key='HarvestAmountMultiplier'; Label='Quantite de recolte / drop ressources'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur de ressources recoltees. Si la cle est absente du .ini, GdS l''ajoute au prochain Enregistrer.'}
            @{Key='ItemConvertionMultiplier'; Label='Vitesse conversion objets'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur des conversions d''objets.'}
            @{Key='ThrallConversionMultiplier'; Label='Vitesse conversion thralls'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur de temps de conversion des thralls.'}
            @{Key='FuelBurnTimeMultiplier'; Label='Duree du carburant'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur de duree de combustion du carburant.'}
            @{Key='CraftingCostMultiplier'; Label='Cout de craft'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur du cout des recettes de fabrication.'}
            @{Key='AnimalPenCraftingTimeMultiplier'; Label='Temps enclos animaux'; Type='Float'; Group='Recolte et economie'; Description='Multiplicateur du temps de craft/elevage dans les enclos.'}

            @{Key='PlayerDamageMultiplier'; Label='Degats infliges joueur'; Type='Float'; Group='Joueur'; Description='Multiplicateur des degats infliges par les joueurs.'}
            @{Key='PlayerDamageTakenMultiplier'; Label='Degats recus joueur'; Type='Float'; Group='Joueur'; Description='Multiplicateur des degats recus par les joueurs.'}
            @{Key='PlayerHealthRegenSpeedScale'; Label='Regeneration sante'; Type='Float'; Group='Joueur'; Description='Multiplicateur de regeneration de sante des joueurs.'}
            @{Key='PlayerEncumbranceMultiplier'; Label='Poids / encombrement'; Type='Float'; Group='Joueur'; Description='Multiplicateur lie a l''encombrement du joueur.'}
            @{Key='PlayerEncumbrancePenaltyMultiplier'; Label='Penalite de poids'; Type='Float'; Group='Joueur'; Description='Multiplicateur de penalite quand le joueur est surcharge.'}
            @{Key='PlayerMovementSpeedScale'; Label='Vitesse de marche'; Type='Float'; Group='Joueur'; Description='Multiplicateur de vitesse de deplacement.'}
            @{Key='PlayerSprintSpeedScale'; Label='Vitesse de sprint'; Type='Float'; Group='Joueur'; Description='Multiplicateur de vitesse de sprint.'}
            @{Key='PlayerStaminaCostMultiplier'; Label='Cout endurance global'; Type='Float'; Group='Endurance'; Description='Multiplicateur du cout general en endurance.'}
            @{Key='PlayerStaminaCostSprintMultiplier'; Label='Cout endurance sprint'; Type='Float'; Group='Endurance'; Description='Multiplicateur du cout en endurance pendant le sprint.'}
            @{Key='PlayerStaminaRegenSpeedScale'; Label='Regeneration endurance'; Type='Float'; Group='Endurance'; Description='Multiplicateur de regeneration de l''endurance.'}
            @{Key='StaminaRegenerationTime'; Label='Delai regen endurance'; Type='Float'; Group='Endurance'; Description='Temps de regeneration de l''endurance.'}
            @{Key='StaminaExhaustionTime'; Label='Delai epuisement endurance'; Type='Float'; Group='Endurance'; Description='Temps d''epuisement/endurance vide.'}

            @{Key='NPCDamageMultiplier'; Label='Degats infliges NPC'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats infliges par les NPC.'}
            @{Key='NPCDamageTakenMultiplier'; Label='Degats recus NPC'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats recus par les NPC.'}
            @{Key='NPCHealthMultiplier'; Label='Sante NPC'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur de sante des NPC.'}
            @{Key='NPCRespawnMultiplier'; Label='Respawn NPC'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur de temps/frequence de respawn des NPC.'}
            @{Key='MinionDamageMultiplier'; Label='Degats thralls infliges'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats infliges par les thralls/minions.'}
            @{Key='MinionDamageTakenMultiplier'; Label='Degats thralls recus'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats recus par les thralls/minions.'}
            @{Key='ThrallDamageToPlayersMultiplier'; Label='Thralls -> joueurs'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats des thralls contre les joueurs.'}
            @{Key='ThrallDamageToNPCsMultiplier'; Label='Thralls -> NPC'; Type='Float'; Group='NPC et thralls'; Description='Multiplicateur des degats des thralls contre les NPC.'}

            @{Key='WorkshopMods'; Label='Mods (IDs Steam Workshop separes par virgules)'; Type='String'; Group='Mods'; Description='IDs Steam Workshop des mods a charger, separes par des virgules - genere le fichier ConanSandbox\Mods\modlist.txt, l''ordre de la liste determine l''ordre de chargement.'}

            @{Key='ExtraArgs'; Label='Arguments de lancement supplementaires (un par ligne)'; Type='Multiline'; Group='Avance'; Description='Arguments de ligne de commande ajoutes au lancement du serveur, un par ligne.'}
        )

        ReadConfigFields = {
            param($cfg)
            $values = @{}
            foreach ($key in @('ServerName', 'AdminPassword', 'RconPassword', 'Port', 'QueryPort', 'RCONPort', 'MaxPlayers')) {
                $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { '' }
            }
            $conanServerSettingDefaults = @{
                PlayerXPRateMultiplier = '1'; PlayerXPKillMultiplier = '1'; PlayerXPHarvestMultiplier = '1'
                PlayerXPCraftMultiplier = '1'; PlayerXPTimeMultiplier = '1'; HarvestAmountMultiplier = '1'
                ItemConvertionMultiplier = '1'; ThrallConversionMultiplier = '1'; FuelBurnTimeMultiplier = '1'
                CraftingCostMultiplier = '1'; AnimalPenCraftingTimeMultiplier = '1'; PlayerDamageMultiplier = '1'
                PlayerDamageTakenMultiplier = '1'; PlayerHealthRegenSpeedScale = '1'; PlayerEncumbranceMultiplier = '1'
                PlayerEncumbrancePenaltyMultiplier = '1'; PlayerMovementSpeedScale = '1'; PlayerSprintSpeedScale = '1'
                PlayerStaminaCostMultiplier = '1'; PlayerStaminaCostSprintMultiplier = '1'; PlayerStaminaRegenSpeedScale = '1'
                StaminaRegenerationTime = '3.75'; StaminaExhaustionTime = '3.75'; NPCDamageMultiplier = '1'
                NPCDamageTakenMultiplier = '1'; NPCHealthMultiplier = '1'; NPCRespawnMultiplier = '1'
                MinionDamageMultiplier = '1'; MinionDamageTakenMultiplier = '1'; ThrallDamageToPlayersMultiplier = '0.5'
                ThrallDamageToNPCsMultiplier = '0.5'; MaxNudity = '0'
            }
            $settingsIni = Get-GdSConanServerSettingsIniPath -Cfg $cfg
            if (Test-Path -LiteralPath $settingsIni) {
                $adminFromIni = Read-GdSIniKeyValue -Path $settingsIni -Key 'AdminPassword'
                if ($adminFromIni) { $values['AdminPassword'] = $adminFromIni }
                foreach ($key in $conanServerSettingDefaults.Keys) {
                    $iniValue = Read-GdSIniKeyValue -Path $settingsIni -Key $key
                    $values[$key] = if ($null -ne $iniValue) { [string]$iniValue } elseif ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { $conanServerSettingDefaults[$key] }
                }
            } else {
                foreach ($key in $conanServerSettingDefaults.Keys) {
                    $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { $conanServerSettingDefaults[$key] }
                }
            }
            $values['WorkshopMods'] = if ($cfg.PSObject.Properties['WorkshopMods']) { @($cfg.WorkshopMods) -join ',' } else { '' }
            $values['ExtraArgs'] = if ($cfg.PSObject.Properties['ExtraArgs']) { @($cfg.ExtraArgs) -join "`n" } else { '' }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            $conanServerSettingKeys = @(
                'PlayerXPRateMultiplier', 'PlayerXPKillMultiplier', 'PlayerXPHarvestMultiplier',
                'PlayerXPCraftMultiplier', 'PlayerXPTimeMultiplier', 'HarvestAmountMultiplier',
                'ItemConvertionMultiplier', 'ThrallConversionMultiplier', 'FuelBurnTimeMultiplier',
                'CraftingCostMultiplier', 'AnimalPenCraftingTimeMultiplier', 'PlayerDamageMultiplier',
                'PlayerDamageTakenMultiplier', 'PlayerHealthRegenSpeedScale', 'PlayerEncumbranceMultiplier',
                'PlayerEncumbrancePenaltyMultiplier', 'PlayerMovementSpeedScale', 'PlayerSprintSpeedScale',
                'PlayerStaminaCostMultiplier', 'PlayerStaminaCostSprintMultiplier', 'PlayerStaminaRegenSpeedScale',
                'StaminaRegenerationTime', 'StaminaExhaustionTime', 'NPCDamageMultiplier',
                'NPCDamageTakenMultiplier', 'NPCHealthMultiplier', 'NPCRespawnMultiplier',
                'MinionDamageMultiplier', 'MinionDamageTakenMultiplier', 'ThrallDamageToPlayersMultiplier',
                'ThrallDamageToNPCsMultiplier', 'MaxNudity'
            )
            foreach ($key in $values.Keys) {
                if ($key -in @('WorkshopMods', 'ExtraArgs') -or $key -in $conanServerSettingKeys) { continue }
                $val = $values[$key]
                if ($key -in @('Port', 'QueryPort', 'RCONPort', 'MaxPlayers')) { $val = [int]$val }
                if ($cfg.PSObject.Properties[$key]) { $cfg.$key = $val } else { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue $val }
            }
            $modsArray = @()
            if ($values.Contains('WorkshopMods')) {
                $modsArray = @(($values['WorkshopMods'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['WorkshopMods']) { $cfg.WorkshopMods = $modsArray } else { $cfg | Add-Member -NotePropertyName WorkshopMods -NotePropertyValue $modsArray }
            }
            if ($values.Contains('ExtraArgs')) {
                $extraArray = @(($values['ExtraArgs'] -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['ExtraArgs']) { $cfg.ExtraArgs = $extraArray } else { $cfg | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue $extraArray }
            }
            Assert-GdSConanPortLayout -Port $cfg.Port -QueryPort $cfg.QueryPort -RCONPort $cfg.RCONPort
            Save-GdSConfig -Config $cfg

            # Mirroir immediat dans les .ini si le serveur a deja tourne au moins une fois (sinon
            # ces fichiers n'existent pas encore) - meme principe que l'adaptateur ArkAscended.
            $engineIni = Get-GdSConanEngineIniPath -Cfg $cfg
            if ((Test-Path -LiteralPath $engineIni) -and $values.Contains('ServerName') -and $values['ServerName']) {
                Set-GdSIniKeyValue -Path $engineIni -Section 'OnlineSubsystemSteam' -Key 'ServerName' -Value $values['ServerName']
            }
            if ((Test-Path -LiteralPath $engineIni) -and $values.Contains('QueryPort') -and $values['QueryPort']) {
                Set-GdSIniKeyValue -Path $engineIni -Section 'OnlineSubsystemSteam' -Key 'ServerQueryPort' -Value ([string]$values['QueryPort'])
            }
            if ((Test-Path -LiteralPath $engineIni) -and $values.Contains('Port') -and $values['Port']) {
                Set-GdSIniKeyValue -Path $engineIni -Section 'URL' -Key 'Port' -Value ([string]$values['Port'])
            }

            $gameIni = Get-GdSConanGameIniPath -Cfg $cfg
            if ((Test-Path -LiteralPath $gameIni) -and $values.Contains('MaxPlayers') -and $values['MaxPlayers']) {
                Set-GdSIniKeyValue -Path $gameIni -Section '/script/engine.gamesession' -Key 'MaxPlayers' -Value ([string]$values['MaxPlayers'])
            }
            if ((Test-Path -LiteralPath $gameIni) -and $values.Contains('RconPassword') -and $values['RconPassword']) {
                Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconEnabled' -Value '1'
                Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconPassword' -Value $values['RconPassword']
            }
            if ((Test-Path -LiteralPath $gameIni) -and $values.Contains('RCONPort') -and $values['RCONPort']) {
                Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconPort' -Value ([string]$values['RCONPort'])
            }

            $settingsIni = Get-GdSConanServerSettingsIniPath -Cfg $cfg
            if ($values.Contains('AdminPassword') -and $values['AdminPassword']) {
                Set-GdSIniKeyValue -Path $settingsIni -Section 'ServerSettings' -Key 'AdminPassword' -Value $values['AdminPassword']
            }
            foreach ($key in $conanServerSettingKeys) {
                if ($values.Contains($key) -and -not [string]::IsNullOrWhiteSpace([string]$values[$key])) {
                    Set-GdSIniKeyValue -Path $settingsIni -Section 'ServerSettings' -Key $key -Value ([string]$values[$key])
                }
            }

            # modlist.txt (mecanisme propre a Conan Exiles, PAS un argument de ligne de commande
            # comme les mods ARK) - un chemin "*<id>.pak" par ligne, dans l'ordre de chargement.
            if ($values.Contains('WorkshopMods')) {
                $modListPath = Get-GdSConanModListPath -Cfg $cfg
                $modListDir = Split-Path -Parent $modListPath
                if (-not (Test-Path -LiteralPath $modListDir)) { New-Item -ItemType Directory -Path $modListDir -Force | Out-Null }
                $lines = @($modsArray | ForEach-Object { "*$_.pak" })
                Set-Content -LiteralPath $modListPath -Value $lines -Encoding UTF8
            }
        }

        GetLogPath = {
            param($cfg)
            Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Logs\ConanSandbox.log'
        }
    }

    Rust = @{
        <#
          Base sur la doc officielle Facepunch (wiki.facepunch.com/rust/Creating-a-server, relue le
          2026-09-12) - contrairement a l'adaptateur FarmingSimulator25 (aucune reference officielle
          exhaustive), la plupart des mecanismes de base (SteamCMD anonyme, ports, server.cfg,
          ownerid/moderatorid) sont documentes officiellement et fiables. RESTENT NON VERIFIES contre
          un vrai serveur (aucune installation reelle sur cette machine au moment de l'ecriture) :
            - Le format exact de sortie de "playerlist"/"banlist" en RCON (best guess ci-dessous,
              meme demarche que l'adaptateur ConanExiles pour "listplayers"/"listbans").
            - Le nom de fichier exact du/des fichiers de sauvegarde principaux sous server\<identity>\
              (GetWorldSaveFiles calcule "proceduralmap.<seed>.<worldsize>.sav" d'apres la convention
              documentee, mais une carte personnalisee ou un futur changement de Facepunch changerait
              ce nom - a confirmer au premier vrai lancement).
          ReadyLogPattern EN REVANCHE est confirme par la doc officielle ("look for Server startup
          complete and you should be able to connect").
        #>
        ProcessNames = @('RustDedicated.exe')
        # App ID Steam du serveur dedie Rust ("Rust Dedicated Server" sur Steam, telechargeable en
        # connexion anonyme SteamCMD) - fixe, propre au jeu.
        SteamAppId = '258550'

        ReadyLogPattern = 'Server startup complete'
        ReadyFallbackToResponsive = $true

        GetStartCommand = {
            param($cfg)
            if (-not $cfg.Identity) { throw "Identity non configure - impossible de construire la commande de demarrage." }
            Assert-GdSRustPortLayout -Port $cfg.Port -QueryPort $cfg.QueryPort -RCONPort $cfg.RCONPort

            $exe = Get-GdSRustExecutablePath -Cfg $cfg

            # Doc officielle : "Set only necessities like ports or rcon on the command line" - tout
            # le reste (nom/description/URL/image) est ecrit dans server.cfg par WriteConfigFields,
            # jamais duplique ici (server.cfg est prioritaire sur la ligne de commande au demarrage,
            # une meme valeur aux deux endroits ne casserait rien mais serait une source de confusion
            # inutile en cas de derive future entre les deux).
            Sync-GdSRustServerCfgFromConfig -Cfg $cfg -Create

            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add('-batchmode')
            $argsList.Add('-logfile')
            $argsList.Add('rustserverlog.txt')
            $argsList.Add("+server.identity")
            $argsList.Add("`"$($cfg.Identity)`"")
            if ($cfg.Port) { $argsList.Add('+server.port'); $argsList.Add([string]$cfg.Port) }
            if ($cfg.QueryPort) { $argsList.Add('+server.queryport'); $argsList.Add([string]$cfg.QueryPort) }
            if ($cfg.RCONPort) { $argsList.Add('+rcon.port'); $argsList.Add([string]$cfg.RCONPort) }
            if ($cfg.RconPassword) { $argsList.Add('+rcon.password'); $argsList.Add($cfg.RconPassword) }
            $argsList.Add('+rcon.web'); $argsList.Add('1')
            if ($cfg.Seed) { $argsList.Add('+server.seed'); $argsList.Add([string]$cfg.Seed) }
            if ($cfg.WorldSize) { $argsList.Add('+server.worldsize'); $argsList.Add([string]$cfg.WorldSize) }
            if ($cfg.MaxPlayers) { $argsList.Add('+server.maxplayers'); $argsList.Add([string]$cfg.MaxPlayers) }
            foreach ($extra in @($cfg.ExtraArgs)) { if ($extra) { $argsList.Add([string]$extra) } }

            [PSCustomObject]@{ Exe = $exe; Arguments = $argsList.ToArray(); WorkingDirectory = $cfg.ServerDir }
        }

        StopGraceful = {
            <# "quit" est la commande RCON officiellement documentee pour un arret propre (sauvegarde
               puis fermeture) - contrairement a "shutdownserver" (Conan) ou l'arret REST (Palworld). #>
            param($cfg, $waitSeconds, $message)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'quit' | Out-Null
                return $true
            } catch { return $false }
        }

        TestResponsive = {
            <# Rust devrait repondre en A2S UDP sur QueryPort, mais le premier vrai serveur MonServeurRust
               a prouve qu'un serveur peut etre sain, connecte a Steam3 et joignable en RCON WebSocket
               sans que la sonde locale A2S brute reponde. On garde donc A2S en premier, puis un repli
               RCON leger sur "serverinfo" pour ne pas marquer faux-negatif un Rust reellement en ligne. #>
            param($cfg)
            if ($cfg.QueryPort -and (Test-GdSUdpA2SInfoResponse -Port ([int]$cfg.QueryPort) -TimeoutMs 800)) {
                return $true
            }
            $rustAdapter = $script:GameAdapters['Rust']
            $logPath = & $rustAdapter.GetLogPath $cfg
            if ($logPath -and (Test-Path -LiteralPath $logPath) -and -not (Select-String -LiteralPath $logPath -Pattern $rustAdapter.ReadyLogPattern -SimpleMatch -Quiet)) {
                return $false
            }
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                $raw = Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'serverinfo' -TimeoutMs 1500
                if ([string]::IsNullOrWhiteSpace($raw)) { return $false }
                try {
                    $parsed = $raw | ConvertFrom-Json
                    return ($null -ne $parsed -and ($parsed.PSObject.Properties['Hostname'] -or $parsed.PSObject.Properties['Map'] -or $parsed.PSObject.Properties['MaxPlayers']))
                } catch {
                    return ($raw -match 'hostname:|players\s*:|version\s*:')
                }
            } catch { return $false }
        }

        GetPlayerCount = {
            <# Rust expose deja le nombre courant dans "serverinfo" (champ Players). On l'utilise
               pour le compteur UI parce que c'est plus leger et plus stable que de parser toute la
               liste "playerlist" a chaque tick. #>
            param($cfg)
            $port = Get-GdSRustRconPort -Cfg $cfg
            $pass = Get-GdSRustRconPassword -Cfg $cfg
            $raw = Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'serverinfo' -TimeoutMs 1500
            $parsed = $raw | ConvertFrom-Json
            if ($parsed.PSObject.Properties['Players']) { return [int]$parsed.Players }
            throw "Champ Players absent de serverinfo Rust."
        }

        GetPlayers = {
            <# Format reel confirme en conditions reelles (2026-09-13, serveur MonServeurRust) : la
               commande RCON "playerlist" renvoie un TABLEAU JSON d'objets joueur (jamais un objet
               keye par SteamID) - chaque element expose SteamID/DisplayName. L'ancien code iterait
               $parsed.PSObject.Properties, ce qui renvoie les proprietes du TABLEAU lui-meme (pas
               ses elements) sur un tableau PowerShell issu de ConvertFrom-Json - bug reel qui
               faisait toujours renvoyer une liste vide meme avec des joueurs connectes. #>
            param($cfg)
            $port = Get-GdSRustRconPort -Cfg $cfg
            $pass = Get-GdSRustRconPassword -Cfg $cfg
            $raw = Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'playerlist' -TimeoutMs 1500
            $result = New-Object System.Collections.Generic.List[object]
            try {
                # PAS de @() autour de l'appel ConvertFrom-Json ici : sur un tableau JSON a UN SEUL
                # element, ConvertFrom-Json renvoie deja un vrai System.Object[] de 1 element -
                # l'envelopper A NOUVEAU avec @() au moment de l'affectation le remballe dans un
                # tableau contenant CE tableau (parsed[0] devient alors le tableau, pas l'objet
                # joueur) - meme piege documente ailleurs dans ce projet (double emballage). On
                # wrap seulement au niveau du foreach, sur la variable deja assignee (sans danger).
                $parsed = $raw | ConvertFrom-Json
                foreach ($info in @($parsed)) {
                    $name = if ($info.PSObject.Properties['DisplayName']) { $info.DisplayName } else { [string]$info.SteamID }
                    $result.Add([PSCustomObject]@{ Name = $name; UserId = [string]$info.SteamID })
                }
            } catch {
                foreach ($line in ($raw -split "`r?`n")) {
                    $line = $line.Trim()
                    if (-not $line) { continue }
                    $result.Add([PSCustomObject]@{ Name = $line; UserId = $line })
                }
            }
            $result.ToArray()
        }

        KickPlayer = {
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                $reason = if ($message) { $message } else { 'Exclu par GDS Jeux' }
                Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "kick $userId `"$reason`"" | Out-Null
                return $true
            } catch { return $false }
        }

        BanPlayer = {
            <# "banid" (plutot que "ban") fonctionne meme si le joueur n'est pas connecte au moment
               du bannissement - confirme par la doc officielle des commandes serveur Rust. #>
            param($cfg, $userId, $message)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                $reason = if ($message) { $message } else { 'Banni par GDS Jeux' }
                Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "banid $userId `"banni`" `"$reason`"" | Out-Null
                return $true
            } catch { return $false }
        }

        GetBanList = {
            <# Format de sortie de "banlist" NON verifie en conditions reelles - a confirmer au
               premier test, meme reserve que ConanExiles.GetBanList a son epoque. #>
            param($cfg)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                $raw = Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'banlist'
                @($raw -split "`r?`n" | ForEach-Object {
                    $id = $_.Trim()
                    if ([string]::IsNullOrWhiteSpace($id)) { return }
                    [PSCustomObject]@{ Name = '(nom inconnu)'; PlayerId = $id }
                })
            } catch { @() }
        }

        UnbanPlayer = {
            param($cfg, $playerId)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "unban $playerId" | Out-Null
                return $true
            } catch { return $false }
        }

        SendIngameMessage = {
            param($cfg, $message)
            try {
                $port = Get-GdSRustRconPort -Cfg $cfg
                $pass = Get-GdSRustRconPassword -Cfg $cfg
                Invoke-GdSRustRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command "say $message" | Out-Null
            } catch {}
        }

        ReadConfigValue = {
            param($cfg, $key)
            Get-GdSRustCfgValue -Path (Get-GdSRustServerCfgPath -Cfg $cfg) -Key $key
        }

        GetWorldSaveFiles = {
            <# Convention documentee: server\<identity>\proceduralmap.<seed>.<worldsize>.sav pour une
               carte proceduralement generee - NON verifie contre un vrai serveur (voir note en tete
               d'adaptateur). Une carte personnalisee (server.levelurl) suivrait un autre nom, non
               gere ici pour l'instant. #>
            param($cfg)
            $dir = Join-Path $cfg.ServerDir "server\$($cfg.Identity)"
            $mainFile = if ($cfg.Seed -and $cfg.WorldSize) { "proceduralmap.$($cfg.Seed).$($cfg.WorldSize).sav" } else { $null }
            [PSCustomObject]@{
                SourceDir         = $dir
                MainFiles         = @($mainFile | Where-Object { $_ })
                PlayerFilesDir    = $dir
                PlayerFilesFilter = @('player.identifiers.db', 'player.blueprints.db', 'player.deaths.db', 'player.states.db', 'player.tokens.db')
            }
        }

        TestSaveFileValid = {
            <# Aucun en-tete magique documente/confirme pour le format .sav de Rust (contrairement
               au SQLite de Conan) - retombe sur la meme verification "existe et non-vide" que
               l'adaptateur ARK plutot que d'inventer une signature non verifiee. #>
            param($path)
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            (Get-Item -LiteralPath $path).Length -gt 0
        }

        ConfigFields = @(
            @{Key='Identity'; Label='Identite du serveur (nom du sous-dossier server\)'; Type='String'; Group='General'; Description='Nom interne du serveur - determine le dossier server\<identite>\ ou vivent server.cfg/users.cfg et la sauvegarde. Ne pas changer sur un serveur existant sans le vouloir : cela revient a demarrer un serveur "vide" a cote de l''ancien.'}
            @{Key='ServerName'; Label='Nom du serveur (navigateur Steam)'; Type='String'; Group='General'; Description='Nom affiche dans le navigateur de serveurs Rust et sur Steam (server.hostname).'}
            @{Key='Description'; Label='Description'; Type='Multiline'; Group='General'; Description='Description affichee dans la fenetre de connexion (server.description).'}
            @{Key='ServerUrl'; Label='Page web du serveur'; Type='String'; Group='General'; Description='URL affichee dans la fenetre de connexion Rust (server.url). Utiliser une page legere qui repond vite dans le navigateur Steam.'}
            @{Key='HeaderImage'; Label='Image de presentation'; Type='String'; Group='General'; Description='Image de presentation du serveur Rust (server.headerimage). Preferer une image directe 512x256 legere.'}
            @{Key='RconPassword'; Label='Mot de passe RCON'; Type='String'; Group='General'; Description='Mot de passe RCON (WebSocket, rcon.web) - ne jamais l''exposer sur Internet.'}

            @{Key='Port'; Label='Port de jeu'; Type='Int'; Group='Reseau'; Description='Port UDP principal du jeu - celui que les joueurs utilisent pour se connecter (server.port, 28015 par defaut).'}
            @{Key='QueryPort'; Label='Port de requete (Steam)'; Type='Int'; Group='Reseau'; Description='Port UDP interroge par le navigateur de serveurs Steam - doit etre different du port de jeu (server.queryport).'}
            @{Key='RCONPort'; Label='Port RCON (WebSocket)'; Type='Int'; Group='Reseau'; Description='Port TCP du RCON WebSocket (rcon.port) - protocole different du RCON binaire classique ARK/Conan.'}
            @{Key='MaxPlayers'; Label='Joueurs max'; Type='Int'; Group='Reseau'; Description='Nombre maximum de joueurs pouvant etre connectes en meme temps (server.maxplayers).'}

            @{Key='Seed'; Label='Seed de la carte'; Type='Int'; Group='Carte'; Description='Graine aleatoire de generation de la carte procedurale (server.seed). Changer cette valeur revient a generer une NOUVELLE carte (wipe) au prochain demarrage.'}
            @{Key='WorldSize'; Label='Taille de la carte'; Type='Int'; Group='Carte'; Description='Taille de la carte procedurale, de 1000 a 6000 (server.worldsize). Plus grand = plus de disque/RAM necessaires.'}

            @{Key='ExtraArgs'; Label='Arguments de lancement supplementaires (un par ligne)'; Type='Multiline'; Group='Avance'; Description='Convars supplementaires ajoutes au lancement du serveur, un par ligne (ex: +server.url "http://exemple.com").'}
        )

        ReadConfigFields = {
            param($cfg)
            $values = @{}
            foreach ($key in @('Identity', 'ServerName', 'Description', 'ServerUrl', 'HeaderImage', 'RconPassword', 'Port', 'QueryPort', 'RCONPort', 'MaxPlayers', 'Seed', 'WorldSize')) {
                $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { '' }
            }
            $values['ExtraArgs'] = if ($cfg.PSObject.Properties['ExtraArgs']) { @($cfg.ExtraArgs) -join "`n" } else { '' }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            foreach ($key in $values.Keys) {
                if ($key -eq 'ExtraArgs') { continue }
                $val = $values[$key]
                if ($key -in @('Port', 'QueryPort', 'RCONPort', 'MaxPlayers', 'Seed', 'WorldSize') -and $val) { $val = [int]$val }
                if ($cfg.PSObject.Properties[$key]) { $cfg.$key = $val } else { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue $val }
            }
            if ($values.Contains('ExtraArgs')) {
                $extraArray = @(($values['ExtraArgs'] -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['ExtraArgs']) { $cfg.ExtraArgs = $extraArray } else { $cfg | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue $extraArray }
            }
            Assert-GdSRustPortLayout -Port $cfg.Port -QueryPort $cfg.QueryPort -RCONPort $cfg.RCONPort
            Save-GdSConfig -Config $cfg

            # Mirroir immediat dans server.cfg pour les champs que le jeu ne lit QUE la. Le premier
            # vrai lancement Rust a confirme qu'attendre que le jeu cree ce fichier laisse le serveur
            # partir avec les valeurs par defaut ("My Untitled Rust Server").
            Sync-GdSRustServerCfgFromConfig -Cfg $cfg -Create
        }

        GetLogPath = {
            param($cfg)
            if ($cfg.Identity) {
                $log = Join-Path $cfg.ServerDir "server\$($cfg.Identity)\logs"
                if (Test-Path -LiteralPath $log) {
                    $latest = Get-ChildItem -LiteralPath $log -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                    if ($latest) { return $latest.FullName }
                }
            }
            Join-Path $cfg.ServerDir 'rustserverlog.txt'
        }
    }

    Valheim = @{
        <#
          Serveur dedie Valheim (Iron Gate). Base sur le guide officiel "A Guide to Dedicated
          Servers" (valheimgame.com, relu le 2026-12-27) et sur start_headless_server.bat livre avec
          le serveur :
            - SteamCMD anonyme, app 896660 (le serveur est gratuit, aucun compte requis).
            - Arguments : -name -port -world -password -public -savedir -logFile -saveinterval
              -backups -crossplay -preset. Le jeu utilise le port UDP choisi ET le suivant (Port+1 =
              port de requete Steam) : il n'y a donc qu'un seul port a regler.
            - Mot de passe : 5 caracteres minimum et jamais contenu dans le nom du serveur, sinon le
              serveur refuse de demarrer (verifie ici avant le lancement).
            - Arret propre : Ctrl+C dans la console du serveur (le monde est sauvegarde). Fermer la
              fenetre ou tuer le processus perd ce qui n'est pas encore sauvegarde. Valheim n'a ni
              RCON ni API : GDS Jeux envoie donc un vrai Ctrl+C (Send-GdSConsoleCtrlC) ; sous un
              service NSSM, NSSM envoie lui-meme Ctrl+C a l'arret (delai allonge pour Valheim dans
              Install-GdSWindowsService).
            - Sauvegardes : -savedir est TOUJOURS passe (dossier "saves" sous ServerDir) pour que
              le monde vive avec le serveur, et pas dans le profil Windows du compte qui le lance
              (un service tourne sous un autre compte que l'utilisateur).
            - Bannis/admins : adminlist.txt, bannedlist.txt, permittedlist.txt dans ce dossier, un
              identifiant par ligne.
        #>
        ProcessNames = @('valheim_server.exe')
        SteamAppId = '896660'

        ReadyLogPattern = 'Game server connected'
        ReadyFallbackToResponsive = $true

        GetStartCommand = {
            param($cfg)
            Assert-GdSValheimConfig -Cfg $cfg
            $exe = Join-Path $cfg.ServerDir 'valheim_server.exe'
            $saveDir = Get-GdSValheimSaveDir -Cfg $cfg
            if (-not (Test-Path -LiteralPath $saveDir)) { New-Item -ItemType Directory -Path $saveDir -Force | Out-Null }

            # Equivalent de "set SteamAppId=892970" du .bat officiel : Steamworks lit aussi
            # steam_appid.txt dans le dossier de travail, ce qui marche pareil en demarrage direct
            # et en service NSSM (sans variable d'environnement a transmettre).
            $appIdFile = Join-Path $cfg.ServerDir 'steam_appid.txt'
            if ((Test-Path -LiteralPath $cfg.ServerDir) -and -not (Test-Path -LiteralPath $appIdFile)) {
                Set-Content -LiteralPath $appIdFile -Value '892970' -Encoding ASCII
            }

            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add('-nographics')
            $argsList.Add('-batchmode')
            $argsList.Add('-name'); $argsList.Add("`"$($cfg.ServerName)`"")
            $argsList.Add('-port'); $argsList.Add([string]$cfg.Port)
            $argsList.Add('-world'); $argsList.Add("`"$($cfg.WorldName)`"")
            $argsList.Add('-password'); $argsList.Add("`"$($cfg.ServerPassword)`"")
            $argsList.Add('-public'); $argsList.Add($(if (ConvertTo-GdSValheimBool $cfg.Public) { '1' } else { '0' }))
            $argsList.Add('-savedir'); $argsList.Add("`"$saveDir`"")
            $argsList.Add('-logFile'); $argsList.Add("`"$(Get-GdSValheimLogPath -Cfg $cfg)`"")
            if ($cfg.SaveInterval) { $argsList.Add('-saveinterval'); $argsList.Add([string]$cfg.SaveInterval) }
            if ($cfg.PSObject.Properties['Backups'] -and "$($cfg.Backups)" -ne '') { $argsList.Add('-backups'); $argsList.Add([string]$cfg.Backups) }
            if ($cfg.Preset -and $cfg.Preset -ne 'Normal') { $argsList.Add('-preset'); $argsList.Add([string]$cfg.Preset) }
            if (ConvertTo-GdSValheimBool $cfg.Crossplay) { $argsList.Add('-crossplay') }
            foreach ($extra in @($cfg.ExtraArgs)) { if ($extra) { $argsList.Add([string]$extra) } }

            [PSCustomObject]@{ Exe = $exe; Arguments = $argsList.ToArray(); WorkingDirectory = $cfg.ServerDir }
        }

        StopGraceful = {
            <# Ctrl+C = arret propre officiel (le monde est sauvegarde avant de quitter). $false si
               le Ctrl+C n'a pas pu etre envoye : l'appelant passe alors a l'arret du service (NSSM
               envoie lui-meme Ctrl+C) ou du processus. #>
            param($cfg, $waitSeconds, $message)
            $proc = @(Get-GdSServerProcesses -ServerDir $cfg.ServerDir | Where-Object { $_.Name -eq 'valheim_server.exe' }) | Select-Object -First 1
            if (-not $proc) { return $false }
            Send-GdSConsoleCtrlC -ProcessId ([int]$proc.ProcessId)
        }

        TestResponsive = {
            <# Le port de requete Steam est Port+1 (requete A2S) ; avec le mode multiplateforme
               (PlayFab) ou un serveur prive, seul le journal du serveur dit qu'il est pret. #>
            param($cfg)
            if (-not (ConvertTo-GdSValheimBool $cfg.Crossplay) -and $cfg.Port -and (Test-GdSUdpA2SInfoResponse -Port ([int]$cfg.Port + 1) -TimeoutMs 800)) { return $true }
            # Vu a l'essai (2026-12-27, serveur prive -public 0) : le serveur ne repond pas a la
            # requete Steam meme quand il est pret. Repli : la ligne "Game server connected" de la
            # session en cours (journal ecrit apres le lancement du processus).
            Test-GdSValheimLogReady -Cfg $cfg
        }

        GetPlayerCount = {
            param($cfg)
            # Sans reponse Steam (multiplateforme, serveur prive) le nombre est inconnu : une
            # erreur ici donne "inconnu" a l'appelant (Get-GdSPlayerCount), jamais un faux 0.
            if (ConvertTo-GdSValheimBool $cfg.Crossplay) { throw 'Nombre de joueurs inconnu en multiplateforme.' }
            $info = Get-GdSUdpA2SInfo -Port ([int]$cfg.Port + 1) -TimeoutMs 1500
            if (-not $info) { throw 'Le serveur ne repond pas a la requete Steam.' }
            [int]$info.Players
        }

        GetPlayers = {
            <# Valheim n'expose aucune liste de joueurs a distance (ni RCON, ni API) : seul le nombre
               de joueurs est connu (GetPlayerCount, requete Steam). #>
            param($cfg)
            @()
        }

        KickPlayer = {
            <# Pas de commande distante : l'exclusion se fait en jeu (console F5, "kick"). #>
            param($cfg, $userId, $message)
            $false
        }

        BanPlayer = {
            <# bannedlist.txt : un identifiant par ligne (ID Steam, ou "Plateforme_ID" en
               multiplateforme, sensible a la casse selon le guide officiel). #>
            param($cfg, $userId, $message)
            try {
                Add-GdSValheimListEntry -Cfg $cfg -List 'bannedlist.txt' -Id $userId
                $true
            } catch { $false }
        }

        GetBanList = {
            param($cfg)
            @(Get-GdSValheimListEntries -Cfg $cfg -List 'bannedlist.txt' | ForEach-Object {
                [PSCustomObject]@{ Name = '(nom inconnu)'; PlayerId = $_ }
            })
        }

        UnbanPlayer = {
            param($cfg, $playerId)
            try {
                Remove-GdSValheimListEntry -Cfg $cfg -List 'bannedlist.txt' -Id $playerId
                $true
            } catch { $false }
        }

        SendIngameMessage = {
            param($cfg, $message)
            # Aucun moyen distant d'ecrire dans le chat Valheim - no-op silencieux, comme FS25.
        }

        ReadConfigValue = {
            param($cfg, $key)
            if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { $null }
        }

        GetWorldSaveFiles = {
            <# Format Valheim 1.0 (vu en vrai a l'essai du 2026-12-27) : un DOSSIER par monde,
               <savedir>\worlds_local\<Monde>\, avec _main.<N>.db2 (le monde), _main.<N>.fwl2
               (graine, nom), _main.<N>.chunks, des *.chunk et _main.<N>.ok ; N augmente a chaque
               sauvegarde du jeu. Les fichiers principaux verifies sont ceux du N le plus recent ;
               tout le dossier part dans PlayerFiles, pour qu'une restauration remette exactement
               le jeu de fichiers sauvegarde (et retire les sauvegardes plus recentes, sinon le jeu
               les chargerait). Ancien format (<Monde>.db + <Monde>.fwl) gere s'il est la. #>
            param($cfg)
            Get-GdSValheimSaveDescription -Cfg $cfg
        }

        GetSaveFilesFromBackup = {
            <# Meme description, mais avec le N de la sauvegarde ouverte (et non celui du monde
               actuel, souvent plus recent) - voir Resolve-GdSBackupSaveFiles. #>
            param($cfg, $backupFolder)
            Get-GdSValheimSaveDescription -Cfg $cfg -ScanDir $backupFolder
        }

        TestSaveFileValid = {
            <# Format binaire propre a Valheim, sans en-tete magique documente : meme verification
               "existe et non vide" que Rust/ARK. #>
            param($path)
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            (Get-Item -LiteralPath $path).Length -gt 0
        }

        ConfigFields = @(
            @{Key='ServerName'; Label='Nom du serveur (liste des serveurs)'; Type='String'; Group='General'; Description='Nom affiche dans la liste des serveurs Valheim (-name).'}
            @{Key='WorldName'; Label='Nom du monde'; Type='String'; Group='General'; Description='Monde a charger (-world). Un nom qui n''existe pas encore cree un NOUVEAU monde au prochain demarrage : ne pas le changer sur un serveur existant sans le vouloir.'}
            @{Key='ServerPassword'; Label='Mot de passe du serveur'; Type='String'; Group='General'; Description='Mot de passe demande aux joueurs (-password) : 5 caracteres minimum, et il ne doit pas faire partie du nom du serveur, sinon Valheim refuse de demarrer.'}
            @{Key='Public'; Label='Visible dans la liste publique'; Type='Bool'; Group='General'; Description='Coche : le serveur apparait dans la liste des serveurs de la communaute (-public 1). Decoche : on le rejoint seulement par son adresse IP.'}
            @{Key='Port'; Label='Port de jeu (UDP, utilise aussi le port suivant)'; Type='Int'; Group='Reseau'; Description='Port UDP du serveur (-port, 2456 par defaut). Valheim utilise aussi le port suivant (Port+1) pour la liste Steam : ouvre les deux dans le pare-feu et le routeur.'}
            @{Key='Crossplay'; Label='Multiplateforme (Xbox / Game Pass)'; Type='Bool'; Group='Reseau'; Description='Active le mode multiplateforme (-crossplay, service PlayFab) : les joueurs Xbox/Game Pass peuvent rejoindre et aucune redirection de port n''est necessaire. Le nombre de joueurs ne peut alors plus etre lu par GDS Jeux.'}
            @{Key='Preset'; Label='Difficulte du monde (preset)'; Type='Enum'; Options=@('Normal','Casual','Easy','Hard','Hardcore','Immersive','Hammer'); Group='Monde'; Description='Preset officiel des modificateurs du monde (-preset). Normal = jeu de base.'}
            @{Key='SaveInterval'; Label='Intervalle de sauvegarde du jeu (secondes)'; Type='Int'; Group='Monde'; Description='Frequence a laquelle Valheim sauvegarde lui-meme le monde (-saveinterval, 1800 par defaut = 30 minutes).'}
            @{Key='Backups'; Label='Copies automatiques gardees par le jeu'; Type='Int'; Group='Monde'; Description='Nombre de copies automatiques du monde gardees par Valheim lui-meme (-backups, 4 par defaut). Independant des sauvegardes de GDS Jeux.'}
            @{Key='ExtraArgs'; Label='Arguments de lancement supplementaires (un par ligne)'; Type='Multiline'; Group='Avance'; Description='Arguments ajoutes au lancement du serveur, un par ligne (ex. -modifier raids none).'}
        )

        ReadConfigFields = {
            param($cfg)
            $values = @{}
            foreach ($key in @('ServerName', 'WorldName', 'ServerPassword', 'Port', 'Preset', 'SaveInterval', 'Backups')) {
                $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { '' }
            }
            foreach ($key in @('Public', 'Crossplay')) {
                $values[$key] = [string](ConvertTo-GdSValheimBool $(if ($cfg.PSObject.Properties[$key]) { $cfg.$key } else { $false }))
            }
            $values['ExtraArgs'] = if ($cfg.PSObject.Properties['ExtraArgs']) { @($cfg.ExtraArgs) -join "`n" } else { '' }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            foreach ($key in $values.Keys) {
                if ($key -eq 'ExtraArgs') { continue }
                $val = $values[$key]
                if ($key -in @('Port', 'SaveInterval', 'Backups')) {
                    $val = if ("$val".Trim() -ne '') { [int]$val } else { $null }
                } elseif ($key -in @('Public', 'Crossplay')) {
                    $val = ConvertTo-GdSValheimBool $val
                } else {
                    $val = [string]$val
                }
                if ($cfg.PSObject.Properties[$key]) { $cfg.$key = $val } else { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue $val }
            }
            if ($values.Contains('ExtraArgs')) {
                $extraArray = @(($values['ExtraArgs'] -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                if ($cfg.PSObject.Properties['ExtraArgs']) { $cfg.ExtraArgs = $extraArray } else { $cfg | Add-Member -NotePropertyName ExtraArgs -NotePropertyValue $extraArray }
            }
            Assert-GdSValheimConfig -Cfg $cfg
            Save-GdSConfig -Config $cfg
        }

        GetLogPath = {
            param($cfg)
            Get-GdSValheimLogPath -Cfg $cfg
        }
    }

    FarmingSimulator25 = @{
        <#
          Adaptateur PROVISOIRE, jamais teste contre un vrai serveur (aucune installation reelle
          sur cette machine au moment ou ceci est ecrit - contrairement a Palworld/ARK qui ont
          chacun ete valides en conditions reelles avant d'etre fiables). Base sur de la
          documentation communautaire (GIANTS ne publie pas de reference officielle exhaustive),
          donc les points suivants sont a VERIFIER des qu'un vrai serveur existe, avant de faire
          confiance a cet adaptateur en production :
            - Nom exact du processus lance (ProcessNames ci-dessous est une hypothese).
            - Schema XML exact de dedicatedServerConfig.xml (noms/imbrication des balises).
            - URL et authentification reelles du "Web API" (lecture seule, joueurs/vehicules).
            - Absence confirmee de tout mecanisme d'arret distant (StopGraceful renvoie $false
              sans meme essayer, faute d'API connue - voir Stop-GdSServer qui bascule alors sur
              l'arret force apres le delai gracieux, comme prevu pour ce cas).
          Difference majeure avec Palworld/ARK : ce jeu n'a PAS de mode de telechargement anonyme -
          il faut posseder une licence reelle (Steam ou GIANTS directement). SteamCMD est lance
          avec SteamUsername seulement : le mot de passe/Steam Guard restent dans SteamCMD lors de
          la premiere connexion interactive, jamais dans GdSJeux ni dans ses logs.
        #>
        ProcessNames = @('dedicatedServer.exe')
        SteamAppId = '2300320'

        GetStartCommand = {
            param($cfg)
            if (-not $cfg.ProfileDir) { throw "ProfileDir non configure - impossible de construire la commande de demarrage." }
            $exe = Join-Path $cfg.ServerDir 'dedicatedServer.exe'
            # -profile pointe vers le dossier qui contient dedicated_server\dedicatedServerConfig.xml,
            # les sauvegardes (savegameN\) et les mods (mods\) - equivalent du "ServerDir" ARK, mais
            # SEPARE du dossier d'installation du jeu lui-meme (particularite documentee de ce jeu).
            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add('-profile')
            $argsList.Add("`"$($cfg.ProfileDir)`"")
            $argsList.Add('-server')
            [PSCustomObject]@{ Exe = $exe; Arguments = ($argsList -join ' '); WorkingDirectory = $cfg.ServerDir }
        }

        StopGraceful = {
            <# Aucune API/RCON distant connu pour demander un arret propre (voir note en tete
               d'adaptateur) - renvoie $false immediatement, ce qui fait basculer Stop-GdSServer
               sur l'arret force (Stop-Process) sans attendre pour rien. L'auto-save configure
               (AutoSaveInterval) reste le seul filet contre la perte de progression recente. #>
            param($cfg, $waitSeconds, $message)
            $false
        }

        TestResponsive = {
            <# Best-effort via le "Web API" (lecture seule, XML) s'il est active dans la config -
               voir Get-GdSFsWebApiUri. URL/format NON verifies contre un vrai serveur. #>
            param($cfg)
            try {
                $uri = Get-GdSFsWebApiUri -Cfg $cfg
                if (-not $uri) { return $false }
                Invoke-RestMethod -Uri $uri -TimeoutSec 5 -ErrorAction Stop | Out-Null
                $true
            } catch { return $false }
        }

        GetPlayers = {
            <# NON verifie contre un vrai serveur - le flux XML du Web API documente une liste de
               joueurs mais son schema exact n'a pas ete confirme en conditions reelles. Renvoie
               une liste vide plutot que de planter si le flux est absent/differe de l'hypothese. #>
            param($cfg)
            try {
                $uri = Get-GdSFsWebApiUri -Cfg $cfg
                if (-not $uri) { return @() }
                [xml]$xml = Invoke-RestMethod -Uri $uri -TimeoutSec 5 -ErrorAction Stop
                $result = New-Object System.Collections.Generic.List[object]
                foreach ($p in @($xml.SelectNodes('//Players/Player'))) {
                    $name = $p.name
                    if (-not $name) { $name = $p.GetAttribute('name') }
                    if (-not $name) { continue }
                    $result.Add([PSCustomObject]@{ Name = $name; UserId = $name })
                }
                $result.ToArray()
            } catch { @() }
        }

        KickPlayer = {
            <# Aucun mecanisme distant connu (voir note en tete d'adaptateur) - le panneau web
               ARK/Palworld-style pour exclure un joueur n'existe pas ici. Renvoie $false plutot
               que de pretendre reussir : la GUI doit traiter cet echec comme "non pris en charge
               pour ce jeu", pas comme une vraie tentative ratee. #>
            param($cfg, $userId, $message)
            $false
        }

        BanPlayer = {
            param($cfg, $userId, $message)
            $false
        }

        SendIngameMessage = {
            param($cfg, $message)
            # Aucun mecanisme distant connu pour envoyer un message en jeu - no-op silencieux,
            # meme principe que BanPlayer/KickPlayer ci-dessus.
        }

        ReadConfigValue = {
            param($cfg, $key)
            Get-GdSFsXmlValue -Path (Get-GdSFsConfigXmlPath -Cfg $cfg) -Key $key
        }

        GetWorldSaveFiles = {
            param($cfg)
            if (-not $cfg.ProfileDir) { throw "ProfileDir non configure - impossible de localiser la sauvegarde." }
            $slot = if ($cfg.SavegameIndex) { [int]$cfg.SavegameIndex } else { 1 }
            $dir = Join-Path $cfg.ProfileDir "savegame$slot"
            [PSCustomObject]@{
                SourceDir         = $dir
                MainFiles         = @('careerSavegame.xml')
                PlayerFilesDir    = $dir
                PlayerFilesFilter = @('farms.xml', 'vehicles.xml', 'economy.xml')
            }
        }

        TestSaveFileValid = {
            param($path)
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            (Get-Item -LiteralPath $path).Length -gt 0
        }

        # SteamUsername : nom d'utilisateur SEULEMENT (jamais de mot de passe ici) - voir la note
        # en tete d'adaptateur sur la connexion SteamCMD non-anonyme requise pour ce jeu.
        ConfigFields = @(
            @{Key='ServerName'; Label='Nom du serveur'; Type='String'; Group='General'; Description='Nom affiche dans le panneau web et pour les joueurs qui cherchent le serveur.'}
            @{Key='SteamUsername'; Label='Nom utilisateur Steam (licence serveur)'; Type='String'; Group='General'; Description='Nom du compte Steam/GIANTS proprietaire de la licence serveur - jamais le mot de passe, voir la documentation d''installation.'}
            @{Key='AdminPassword'; Label='Mot de passe admin (panneau web)'; Type='String'; Group='General'; Description='Mot de passe du panneau d''administration web du serveur.'}
            @{Key='GamePassword'; Label='Mot de passe de connexion (optionnel)'; Type='String'; Group='General'; Description='Mot de passe demande aux joueurs pour rejoindre - vide = serveur ouvert.'}
            @{Key='MapID'; Label='Carte (ex: MapUS, MapEU, MapAS)'; Type='String'; Group='General'; Description='Identifiant de la carte de depart.'}
            @{Key='SavegameIndex'; Label='Emplacement de sauvegarde (1-20)'; Type='Int'; Group='General'; Description='Slot de sauvegarde actif - determine aussi le dossier utilise pour les backups GdS.'}
            @{Key='Port'; Label='Port de jeu'; Type='Int'; Group='Reseau'; Description='Port UDP/TCP principal du jeu.'}
            @{Key='WebPort'; Label='Port panneau web (HTTP)'; Type='Int'; Group='Reseau'; Description='Port du panneau d''administration web - a ne jamais exposer directement sur Internet.'}
            @{Key='MaxPlayers'; Label='Joueurs max'; Type='Int'; Group='Reseau'; Description='Nombre maximum de joueurs pouvant etre connectes en meme temps (2-16 documente).'}
        )

        ReadConfigFields = {
            param($cfg)
            $values = @{}
            foreach ($key in @('ServerName', 'SteamUsername', 'AdminPassword', 'GamePassword', 'MapID', 'SavegameIndex', 'Port', 'WebPort', 'MaxPlayers')) {
                $values[$key] = if ($cfg.PSObject.Properties[$key]) { [string]$cfg.$key } else { '' }
            }
            $values
        }

        WriteConfigFields = {
            param($cfg, $values)
            foreach ($key in $values.Keys) {
                $val = $values[$key]
                if ($key -in @('SavegameIndex', 'Port', 'WebPort', 'MaxPlayers') -and $val) { $val = [int]$val }
                if ($cfg.PSObject.Properties[$key]) { $cfg.$key = $val } else { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue $val }
            }
            Save-GdSConfig -Config $cfg

            # Mirroir immediat dans dedicatedServerConfig.xml (le seul fichier que le jeu lit
            # reellement) si le profil existe deja - sinon un changement ici n'aurait aucun effet
            # avant le premier lancement, qui genere le fichier avec ses valeurs par defaut.
            $xmlPath = Get-GdSFsConfigXmlPath -Cfg $cfg
            if (Test-Path -LiteralPath $xmlPath) {
                $map = @{
                    ServerName    = 'game_name'
                    AdminPassword = 'admin_password'
                    GamePassword  = 'game_password'
                    MapID         = 'mapID'
                    SavegameIndex = 'savegame_index'
                    Port          = 'port'
                    MaxPlayers    = 'max_players'
                }
                foreach ($key in $values.Keys) {
                    if (-not $map.ContainsKey($key)) { continue }
                    Set-GdSFsXmlValue -Path $xmlPath -Key $map[$key] -Value ([string]$values[$key])
                }
            }
        }

        GetLogPath = {
            param($cfg)
            if ($cfg.ProfileDir) {
                $log = Join-Path $cfg.ProfileDir 'log.txt'
                if (Test-Path -LiteralPath $log) { return $log }
            }
            $null
        }
    }
}

function Get-GdSFsConfigXmlPath {
    <# Chemin de dedicatedServerConfig.xml pour un profil Farming Simulator 25 - sous ProfileDir
       (le dossier passe en -profile au lancement), PAS sous ServerDir (dossier d'installation du
       jeu, partage par tous les profils). Voir la note en tete de l'adaptateur FarmingSimulator25 -
       structure documentee communautairement, pas verifiee contre un vrai serveur. #>
    param($Cfg)
    if (-not $Cfg.ProfileDir) { throw "ProfileDir non configure - impossible de localiser dedicatedServerConfig.xml." }
    Join-Path $Cfg.ProfileDir 'dedicated_server\dedicatedServerConfig.xml'
}

function Get-GdSFsXmlValue {
    <# Lit le InnerText d'un element de premier niveau <Key> sous la racine du document - $null si
       le fichier ou l'element n'existe pas (jamais d'exception, meme principe que
       Read-GdSIniKeyValue pour un fichier absent). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        [xml]$xml = Get-Content -LiteralPath $Path -Raw
        $node = $xml.DocumentElement.SelectSingleNode($Key)
        if ($node) { return $node.InnerText }
        $null
    } catch { $null }
}

function Set-GdSFsXmlValue {
    <# Ecrit/cree un element de premier niveau <Key> sous la racine du document. Cree un document
       minimal (racine <dedicatedServerConfig>) si le fichier n'existe pas encore - best-effort,
       le vrai fichier genere par le jeu au premier lancement remplacera ce squelette de toute
       facon des que le serveur aura tourne une fois. N'ecrase JAMAIS d'autres elements existants,
       meme si leurs noms different de l'hypothese de schema de cet adaptateur (voir la note en
       tete d'adaptateur) - seul l'element <Key> demande est touche. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Key, [string]$Value)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if (Test-Path -LiteralPath $Path) {
        [xml]$xml = Get-Content -LiteralPath $Path -Raw
    } else {
        [xml]$xml = '<?xml version="1.0" encoding="utf-8"?><dedicatedServerConfig></dedicatedServerConfig>'
    }
    $node = $xml.DocumentElement.SelectSingleNode($Key)
    if (-not $node) {
        $node = $xml.CreateElement($Key)
        [void]$xml.DocumentElement.AppendChild($node)
    }
    $node.InnerText = $Value
    $xml.Save($Path)
}

function Get-GdSFsWebApiUri {
    <# URI best-effort du "Web API" en lecture seule - NON verifie contre un vrai serveur (voir
       note en tete d'adaptateur FarmingSimulator25). $null si WebPort n'est pas configure. #>
    param($Cfg)
    if (-not $Cfg.WebPort) { return $null }
    "http://127.0.0.1:$($Cfg.WebPort)/feed/dedicated-server-stats.xml"
}

function Get-GdSGameAdapterForEntry {
    <# Variante qui prend une entree de registre EXPLICITE plutot que le serveur actif -
       necessaire pour verifier un AUTRE serveur que l'actif sans y basculer (meme principe que
       Get-GdSServerStatusFor). #>
    param([Parameter(Mandatory)]$Entry)
    $gameName = if ($Entry.PSObject.Properties['Game'] -and $Entry.Game) { $Entry.Game } else { 'Palworld' }
    $adapter = $script:GameAdapters[$gameName]
    if (-not $adapter) { throw "Aucun adaptateur enregistre pour le jeu '$gameName'." }
    $adapter
}

function Get-GdSKnownGameNames {
    <# Liste stable des jeux installables connus par GdSJeux. La GUI s'en sert pour afficher les
       categories de jeu meme avant la creation du premier profil, afin qu'un nouvel adaptateur
       comme ConanExiles soit visible dans le choix d'installation sans attendre un serveur deja
       existant. #>
    $preferredOrder = @('Palworld', 'ArkAscended', 'FarmingSimulator25', 'ConanExiles', 'Rust', 'Valheim')
    $known = @($script:GameAdapters.Keys)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($game in $preferredOrder) {
        if ($known -contains $game) { $result.Add($game) }
    }
    foreach ($game in ($known | Sort-Object)) {
        if (-not $result.Contains($game)) { $result.Add($game) }
    }
    $result.ToArray()
}

function Get-GdSGameAdapter {
    <#
      Renvoie l'adaptateur du jeu du serveur ACTIF. Pour l'instant tous les profils sont
      Palworld (champ "Game" absent de servers.json = "Palworld" par defaut, retro-compatible
      avec les profils crees avant le multi-jeu) - un futur adaptateur ARK se selectionnera via
      ce meme champ, sans changer la signature de cette fonction ni celle de ses appelants.
    #>
    Get-GdSGameAdapterForEntry -Entry (Get-GdSActiveServerEntry)
}

function Get-GdSActiveGameName {
    <# Nom du jeu du serveur actif ('Palworld', 'ArkAscended', ...) - meme resolution que
       Get-GdSGameAdapterForEntry (champ "Game" absent = 'Palworld' par retro-compatibilite),
       mais renvoie le NOM plutot que l'adaptateur - utile pour la GUI qui doit savoir si un
       panneau specifique a un jeu (config Palworld, mods Palworld, etc.) s'applique au serveur
       actuellement selectionne avant d'appeler des fonctions qui ne concernent que ce jeu. #>
    $entry = Get-GdSActiveServerEntry
    if ($entry.PSObject.Properties['Game'] -and $entry.Game) { return $entry.Game }
    'Palworld'
}

function Get-GdSServerPlayers {
    <# Joueurs actuellement connectes au serveur actif, via l'adaptateur du jeu -
       @{ Name; UserId } chacun. Tableau vide si le serveur est arrete ou injoignable. #>
    try {
        if (-not (Get-GdSServerStatus).Running) { return @() }
        @(& (Get-GdSGameAdapter).GetPlayers (Get-GdSConfig))
    } catch {
        @()
    }
}

function Get-GdSServerPlayerCount {
    <# Nombre de joueurs actuellement connectes au serveur actif. Si l'adaptateur expose un
       compteur direct (Rust: serverinfo.Players), on le prefere a la liste detaillee; sinon on
       retombe sur GetPlayers.Count. #>
    try {
        if (-not (Get-GdSServerStatus).Running) { return 0 }
        $adapter = Get-GdSGameAdapter
        $cfg = Get-GdSConfig
        if ($adapter.ContainsKey('GetPlayerCount')) {
            return [int](& $adapter.GetPlayerCount $cfg)
        }
        return @(& $adapter.GetPlayers $cfg).Count
    } catch {
        return $null
    }
}

function Invoke-GdSKickPlayer {
    param([Parameter(Mandatory)][string]$UserId, [string]$Message = 'Expulse par un administrateur.')
    & (Get-GdSGameAdapter).KickPlayer (Get-GdSConfig) $UserId (Get-GdST $Message)
}

function Invoke-GdSBanPlayer {
    param([Parameter(Mandatory)][string]$UserId, [string]$Message = 'Banni par un administrateur.')
    & (Get-GdSGameAdapter).BanPlayer (Get-GdSConfig) $UserId (Get-GdST $Message)
}

function Get-GdSBanList {
    <# @() si l'adaptateur du jeu actif n'expose pas GetBanList - jamais d'exception, pour
       que la GUI puisse afficher un onglet Bannis vide plutot que planter sur un jeu futur
       sans mecanisme de bannissement cable. #>
    $adapter = Get-GdSGameAdapter
    if (-not $adapter.ContainsKey('GetBanList')) { return @() }
    @(& $adapter.GetBanList (Get-GdSConfig))
}

function Invoke-GdSUnbanPlayer {
    param([Parameter(Mandatory)][string]$PlayerId)
    $adapter = Get-GdSGameAdapter
    if (-not $adapter.ContainsKey('UnbanPlayer')) { throw 'Debannissement non pris en charge pour ce jeu.' }
    & $adapter.UnbanPlayer (Get-GdSConfig) $PlayerId
}

function Test-GdSAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------------------
# Annonces (Discord + jeu)
# ---------------------------------------------------------------------------

$script:DiscordEmbedThemes = @{
    Backup  = @{ Title = 'Sauvegarde';         Emoji = '💾'; Color = 3447003  }  # bleu
    Restart = @{ Title = 'Maintenance';        Emoji = '🔧'; Color = 15105570 }  # orange
    Online  = @{ Title = 'Serveur en ligne';   Emoji = '✅'; Color = 3066993  }  # vert
    Cheat   = @{ Title = 'Alerte anti-triche'; Emoji = '🛡️'; Color = 15158332 }  # rouge
    Test    = @{ Title = 'Test GDS Jeux';      Emoji = '🔌'; Color = 5793266  }  # blurple
    General = @{ Title = 'GDS Jeux';           Emoji = 'ℹ️'; Color = 9807270  }  # gris
}

function Get-GdSDiscordFooterText {
    <# Generique par jeu. Pour Palworld, lit le SettingsIniPath du profil explicitement resolu,
       y compris quand il n'est pas actif ; pour ARK, utilise son nom de session/config. #>
    param([string]$ServerName = (Get-GdSActiveServerName))
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $game = if ($resolved.Entry.PSObject.Properties['Game'] -and $resolved.Entry.Game) { $resolved.Entry.Game } else { 'Palworld' }
    if ($game -eq 'Palworld') {
        try {
            $settings = Get-PalWorldSettings -Path $resolved.Config.SettingsIniPath
            if ($settings.Contains('ServerName') -and $settings['ServerName'].Value) {
                return "GDS Jeux - $($settings['ServerName'].Value)"
            }
        } catch {}
        return 'GDS Jeux - Palworld'
    }
    if ($game -eq 'ArkAscended') {
        $cfg = $resolved.Config
        if ($cfg.PSObject.Properties['SessionName'] -and $cfg.SessionName) { return "GDS Jeux - $($cfg.SessionName)" }
        return 'GDS Jeux - ARK: Survival Ascended'
    }
    "GDS Jeux - $ServerName"
}

function Get-GdSDiscordFailureLogPath {
    Join-Path $PSScriptRoot '..\discord-errors.log'
}

function Write-GdSDiscordFailure {
    <# Garde une trace des envois Discord rates, sinon invisibles (best-effort). Retire toute URL :
       celle d'un webhook est un secret. Ne fait jamais echouer l'appelant. #>
    param([string]$Reason, [string]$ImagePath)
    try {
        $image = if ($ImagePath) { Split-Path -Leaf $ImagePath } else { 'aucune' }
        $clean = $Reason -replace 'https?://\S+', '[url]'
        Add-Content -LiteralPath (Get-GdSDiscordFailureLogPath) -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') image=$image $clean" -Encoding UTF8
    } catch { $null = $_ }
}

function Send-GdSDiscordWebhookEmbed {
    <# Logique d'envoi brute (embed + image optionnelle) vers UN webhook Discord explicite -
       extraite de Send-GdSDiscordMessage pour etre partagee avec Send-GdSArkClusterDiscordMessage
       (annonce groupee du cluster ARK, pas liee a un profil precis) sans dupliquer le code
       multipart/HTTP. Best-effort : n'echoue jamais l'appelant. #>
    param(
        [Parameter(Mandatory)][string]$WebhookUrl,
        [Parameter(Mandatory)][hashtable]$Embed,
        [string]$ImagePath,
        [string]$Username = 'GDS Jeux'
    )
    try {
        if ($ImagePath -and (Test-Path -LiteralPath $ImagePath)) {
            $fileName = Split-Path -Leaf $ImagePath
            $Embed.image = @{ url = "attachment://$fileName" }
            $payload = @{ username = $Username; embeds = @($Embed) } | ConvertTo-Json -Depth 6

            Add-Type -AssemblyName System.Net.Http
            $client = [System.Net.Http.HttpClient]::new()
            # Sans ceci, le defaut .NET est 100s - un webhook injoignable/lent bloquerait jusqu'a
            # 100s un chemin critique (ex: annonce de redemarrage planifie). 30s et non 10s : l'envoi
            # d'une image de 3 Mo depassait 10s (2026-11-08), et l'annonce etait perdue.
            $client.Timeout = [TimeSpan]::FromSeconds(30)
            $content = [System.Net.Http.MultipartFormDataContent]::new()
            try {
                $jsonPart = [System.Net.Http.StringContent]::new($payload, [System.Text.Encoding]::UTF8, 'application/json')
                $content.Add($jsonPart, 'payload_json')

                $fileBytes = [System.IO.File]::ReadAllBytes($ImagePath)
                $filePart = [System.Net.Http.ByteArrayContent]::new($fileBytes)
                $mediaType = if ($fileName -match '\.jpe?g$') { 'image/jpeg' } else { 'image/png' }
                $filePart.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($mediaType)
                $content.Add($filePart, 'files[0]', $fileName)

                $response = $client.PostAsync($WebhookUrl, $content).GetAwaiter().GetResult()
                $response.EnsureSuccessStatusCode() | Out-Null
            } finally {
                $content.Dispose()
                $client.Dispose()
            }
        } else {
            $body = @{ username = $Username; embeds = @($Embed) } | ConvertTo-Json -Depth 6
            Invoke-RestMethod -Uri $WebhookUrl -Method POST -Body $body -ContentType 'application/json; charset=utf-8' -TimeoutSec 10 | Out-Null
        }
    } catch {
        # best-effort : Discord n'est pas critique pour le serveur, mais l'echec reste consultable.
        Write-GdSDiscordFailure -Reason $_.Exception.Message -ImagePath $ImagePath
    }
}

function Convert-GdSDiscordMessage {
    <# Remplace le texte d'origine "en ligne" / "maintenance en cours" par celui choisi dans l'onglet
       Parametres (Discord.OnlineMessage / MaintenanceMessage). Tout le reste est garde tel quel :
       preavis, anticrash, "8/10 serveurs", et l'avertissement "API non fonctionnelle" ajoute apres. #>
    param([Parameter(Mandatory)][string]$Message, $Discord)
    if (-not $Discord) { return $Message }
    $rules = @(
        @{ Text = [string]$Discord.OnlineMessage; Pattern = '^(Le serveur est|Les \d+ serveurs ARK sont) de retour en ligne !' }
        @{ Text = [string]$Discord.MaintenanceMessage; Pattern = '^((Redemarrage|Arret) du serveur|Mise a jour et redemarrage des serveurs ARK) en cours\.\.\.$' }
    )
    foreach ($rule in $rules) {
        if ([string]::IsNullOrWhiteSpace($rule.Text)) { continue }
        $m = [regex]::Match($Message, $rule.Pattern)
        if ($m.Success) { return $rule.Text.Trim() + $Message.Substring($m.Length) }
    }
    $Message
}

function Set-GdSDiscordStyle {
    <# Ecrit texte et image des messages Discord dans un objet de config (en memoire seulement). #>
    param([Parameter(Mandatory)]$Discord, [Parameter(Mandatory)][hashtable]$Style)
    foreach ($key in @('OnlineMessage', 'OnlineImagePath', 'MaintenanceMessage', 'MaintenanceImagePath')) {
        if (-not $Style.ContainsKey($key)) { continue }
        $Discord | Add-Member -NotePropertyName $key -NotePropertyValue ([string]$Style[$key]) -Force
    }
}

function Save-GdSArkClusterDiscordStyle {
    <# Texte et image du message groupe ARK (ark-cluster-discord.json). Le webhook n'est pas touche. #>
    param([Parameter(Mandatory)][hashtable]$Style)
    $cluster = Get-GdSArkClusterDiscordConfig
    if (-not $cluster) { throw "ark-cluster-discord.json est absent ou illisible : rien n'a ete modifie." }
    Set-GdSDiscordStyle -Discord $cluster -Style $Style
    $path = Get-GdSArkClusterDiscordConfigPath
    Copy-Item -LiteralPath $path -Destination "$path.bak" -Force
    $cluster | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Send-GdSDiscordMessage {
    <#
      Poste un message dans le salon Discord configure (webhook), sous forme d'embed
      (titre, couleur, pied de page) selon $Kind pour une presentation soignee plutot qu'un
      simple message texte brut. Best-effort : n'echoue jamais l'appelant, une erreur Discord
      ne doit pas empecher une action serveur. -ServerName optionnel (defaut: serveur actif),
      pour poster au nom d'un AUTRE profil sans y basculer (actions groupees par jeu).
    #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Backup', 'Restart', 'Online', 'Cheat', 'Test', 'General')]
        [string]$Kind = 'General',
        [string]$ImagePath,
        [string]$ServerName = (Get-GdSActiveServerName),
        # Texte deja ecrit par quelqu'un (ligne du journal anti-triche, message de test) : envoye tel quel.
        [switch]$Raw
    )
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    if (-not $cfg.Discord -or -not $cfg.Discord.Enabled -or [string]::IsNullOrWhiteSpace($cfg.Discord.WebhookUrl)) { return }
    $theme = $script:DiscordEmbedThemes[$Kind]
    # Langue choisie (Parametres > Langue) : Convert-GdSDiscordMessage reconnait le texte francais
    # d'origine, la traduction se fait donc APRES, sur le texte final.
    $description = Convert-GdSDiscordMessage -Message $Message -Discord $cfg.Discord
    if (-not $Raw) { $description = Get-GdST $description }
    $embed = @{
        title       = "$($theme.Emoji) $(Get-GdST $theme.Title)"
        description = $description
        color       = $theme.Color
        footer      = @{ text = Get-GdSDiscordFooterText -ServerName $ServerName }
        timestamp   = (Get-Date).ToUniversalTime().ToString('o')
    }
    Send-GdSDiscordWebhookEmbed -WebhookUrl $cfg.Discord.WebhookUrl -Embed $embed -ImagePath $ImagePath
}

function Get-GdSArkClusterDiscordConfigPath {
    Join-Path $PSScriptRoot '..\ark-cluster-discord.json'
}

function Get-GdSArkClusterDiscordConfig {
    <# Config Discord PARTAGEE pour l'annonce groupee du cluster ARK (voir
       Invoke-ArkClusterStatus.ps1) - independante de tout profil individuel, pour que l'annonce
       "10 serveurs" ne depende pas d'un config.json de profil precis. $null si absente/invalide
       (l'appelant doit alors rester silencieux, pas planter). #>
    $path = Get-GdSArkClusterDiscordConfigPath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { $null }
}

function Send-GdSArkClusterDiscordMessage {
    <# Meme presentation (embed/theme/image) que Send-GdSDiscordMessage, mais pour LE CLUSTER ARK
       entier plutot qu'un profil precis : un seul message pour les 10 maps au lieu d'un par
       profil (demande explicite 2026-09-07, apres que le webhook genessis a montre que l'image
       fonctionnait mais qu'un message PAR SERVEUR serait du spam). Silencieux si la config
       cluster n'existe pas/n'a pas de webhook (best-effort, jamais bloquant). #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Backup', 'Restart', 'Online', 'Cheat', 'Test', 'General')]
        [string]$Kind = 'General',
        [string]$ImagePath,
        [switch]$Raw
    )
    $clusterCfg = Get-GdSArkClusterDiscordConfig
    if (-not $clusterCfg -or [string]::IsNullOrWhiteSpace($clusterCfg.WebhookUrl)) { return }
    $theme = $script:DiscordEmbedThemes[$Kind]
    $description = Convert-GdSDiscordMessage -Message $Message -Discord $clusterCfg
    if (-not $Raw) { $description = Get-GdST $description }
    $embed = @{
        title       = "$($theme.Emoji) $(Get-GdST $theme.Title)"
        description = $description
        color       = $theme.Color
        footer      = @{ text = (Get-GdSBrandedText -Text (Get-GdST 'GDS Jeux - Cluster ARK') -Style Suffix) }
        timestamp   = (Get-Date).ToUniversalTime().ToString('o')
    }
    Send-GdSDiscordWebhookEmbed -WebhookUrl $clusterCfg.WebhookUrl -Embed $embed -ImagePath $ImagePath
}

function Test-GdSArkServerResponsive {
    <# Sonde RCON (ListPlayers) pour un profil ARK DESIGNE PAR NOM, sans jamais toucher au serveur
       actif - utilisee par l'annonce groupee du cluster pour savoir quand un serveur est VRAIMENT
       de retour en jeu (RCON repond), pas juste "le processus existe" (voir aussi TestResponsive
       dans l'adaptateur ArkAscended, meme principe mais lie au profil actif). #>
    param([Parameter(Mandatory)][string]$ServerName)
    try {
        $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
        $port = Get-GdSArkRconPort -Cfg $cfg
        $pass = Get-GdSArkAdminPassword -Cfg $cfg
        Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'ListPlayers' -TimeoutMs 3000 | Out-Null
        $true
    } catch {
        $false
    }
}

function Send-GdSIngameAnnounce {
    <#
      Diffuse un message aux joueurs connectes via l'API REST du serveur. Best-effort :
      silencieux si le serveur est arrete ou si l'API REST n'est pas activee. -ServerName
      optionnel (defaut: serveur actif), pour un AUTRE profil sans y basculer.
    #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$ServerName = (Get-GdSActiveServerName),
        # Texte ecrit par l'administrateur (chat, annonces automatiques) : envoye tel quel.
        [switch]$Raw
    )
    if (-not $Raw) { $Message = Get-GdST $Message }
    try {
        if ((Get-GdSServerStatusFor -ServerName $ServerName).Running) {
            $resolved = Get-GdSConfigFor -ServerName $ServerName
            $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
            & $adapter.SendIngameMessage $resolved.Config $Message
        }
    } catch {
        # best-effort : ex. API REST desactivee dans PalWorldSettings.ini
    }
}

function Send-GdSAnnouncement {
    <# Diffuse un message a la fois dans le jeu (texte brut) et sur Discord (embed selon $Kind).
       -ServerName optionnel (defaut: serveur actif) - propage aux deux sous-appels, utilise par
       l'arret groupe par jeu pour prevenir les joueurs de CHAQUE serveur individuellement. #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Backup', 'Restart', 'Online', 'Cheat', 'Test', 'General')]
        [string]$Kind = 'General',
        [string]$ImagePath,
        [string]$ServerName = (Get-GdSActiveServerName)
    )
    Send-GdSIngameAnnounce -Message $Message -ServerName $ServerName
    Send-GdSDiscordMessage -Message $Message -Kind $Kind -ImagePath $ImagePath -ServerName $ServerName
}

function Get-GdSActionVerb {
    param([Parameter(Mandatory)][ValidateSet('Stop', 'Restart')][string]$Action)
    if ($Action -eq 'Restart') { return 'redemarrer' }
    return "s'arreter"
}

function Get-GdSActionNoun {
    param([Parameter(Mandatory)][ValidateSet('Stop', 'Restart')][string]$Action)
    if ($Action -eq 'Restart') { return 'Redemarrage' }
    return 'Arret'
}

function Invoke-GdSCountdownAction {
    <#
      Attente bloquante (jeu + Discord annonces seulement au debut et au moment de l'action -
      pas de rappels intermediaires, pour eviter de spammer plusieurs webhooks pour une seule
      action) puis execution. Concu pour un script headless (tache planifiee) ; l'UI GDS Jeux
      a sa propre version non-bloquante pilotee par un timer, avec le meme comportement.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Stop', 'Restart')][string]$Action,
        [Parameter(Mandatory)][int]$DelayMinutes,
        [switch]$Update,
        [int]$UpdateTimeoutMinutes = 45
    )
    $verb = Get-GdSActionVerb $Action
    $noun = Get-GdSActionNoun $Action
    $delayMinutes = [math]::Max(0, $DelayMinutes)
    $totalSeconds = $delayMinutes * 60

    if ($totalSeconds -le 0) {
        Send-GdSAnnouncement -Kind Restart -Message "Le serveur va $verb immediatement."
    } else {
        $unit = if ($delayMinutes -gt 1) { 'minutes' } else { 'minute' }
        Send-GdSAnnouncement -Kind Restart -Message "Le serveur va $verb dans $delayMinutes $unit."
    }

    $target = (Get-Date).AddSeconds($totalSeconds)
    while ((Get-Date) -lt $target) {
        Start-Sleep -Milliseconds 500
    }

    Send-GdSAnnouncement -Kind Restart -Message "$noun du serveur en cours..." -ImagePath (Get-GdSConfig).Discord.MaintenanceImagePath
    $waitSeconds = Get-GdSGracefulShutdownSeconds -Config (Get-GdSConfig)
    if ($Action -eq 'Restart') {
        if ($Update) {
            # Message specifique au jeu du serveur actif (bug reel corrige 2026-09-11 : c'etait
            # fige sur "Palworld/SteamCMD" meme pour un redemarrage programme ARK).
            $updateLabel = switch (Get-GdSActiveGameName) {
                'ArkAscended' { 'Ark Ascended/ArkApi' }
                default       { 'Palworld/SteamCMD' }
            }
            Send-GdSAnnouncement -Kind Restart -Message "Verification des mises a jour $updateLabel..."
        }
        $r = Restart-GdSServer -Graceful -WaitSeconds $waitSeconds -Update:$Update -UpdateTimeoutMinutes $UpdateTimeoutMinutes
        # Online : lu par Invoke-GdSScheduledRestartRecovery. On n'attend que si le serveur a
        # vraiment ete relance (sinon on attendrait pour rien un serveur en train de se fermer).
        # 15 min : une grosse carte ARK met parfois plus de 5 min a charger apres une mise a jour.
        $online = $false
        if ($r -and $r.Success -and $r.PSObject.Properties['UpdateInfo']) {
            $online = Wait-GdSServerOnlineAndAnnounce -TimeoutSeconds 900
        }
        if ($r) { $r | Add-Member -NotePropertyName Online -NotePropertyValue ([bool]$online) -Force }
        return $r
    } else {
        Stop-GdSServer -Graceful -WaitSeconds $waitSeconds
    }
}

function Get-GdSIncidentLogPath {
    Join-Path $PSScriptRoot '..\surveil-serveurs.log'
}

function Write-GdSIncidentLog {
    <# Journal unique des pannes de TOUTES les cartes (demande utilisateur 2026-12-14) : echecs de
       redemarrage/mise a jour, nouveaux essais, API desactivee/reactivee, relances de l'anticrash.
       Plusieurs taches peuvent ecrire en meme temps : quelques essais si le fichier est occupe.
       N'echoue jamais l'appelant. #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$ServerName = (Get-GdSActiveServerName)
    )
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  [$ServerName]  $Message"
    for ($i = 0; $i -lt 5; $i++) {
        try { Add-Content -LiteralPath (Get-GdSIncidentLogPath) -Value $line -Encoding UTF8 -ErrorAction Stop; return }
        catch { Start-Sleep -Milliseconds 200 }
    }
}

function Update-GdSScheduledRestartLock {
    <# Rafraichit le verrou du redemarrage programme s'il existe : l'anticrash le considere perime
       apres 20 min, alors qu'un redemarrage avec nouveaux essais peut durer plus longtemps. #>
    $lock = Get-GdSScheduledRestartLockPath
    if (Test-Path -LiteralPath $lock) {
        try { (Get-Item -LiteralPath $lock -Force).LastWriteTime = Get-Date } catch {}
    }
}

function Get-GdSRestartProblem {
    <# Raison lisible d'un redemarrage programme rate, $null s'il a reussi. #>
    param($Result)
    if (-not $Result) { return 'aucun resultat du redemarrage' }
    if (-not $Result.PSObject.Properties['UpdateInfo']) { return "arret impossible ($($Result.Message))" }
    if ($Result.UpdateInfo.GameUpdateError) { return "mise a jour du jeu echouee ($($Result.UpdateInfo.GameUpdateError))" }
    if (-not $Result.Success) { return "demarrage echoue ($($Result.Message))" }
    if ($Result.PSObject.Properties['Online'] -and -not $Result.Online) { return 'le serveur ne repond pas apres le demarrage' }
    $null
}

function Invoke-GdSScheduledRestartRecovery {
    <#
      Apres le redemarrage programme (Invoke-GdSCountdownAction) : si l'arret, la mise a jour, le
      demarrage ou le retour en ligne a echoue, reessaie (arret + mise a jour + demarrage) jusqu'a
      MaxAttempts essais au total, en le disant sur Discord a chaque fois. Demande de l'utilisateur
      2026-12-14 : toutes les cartes doivent etre en ligne et a jour chaque jour.
      Le delai entre deux essais (6 min) depasse le blocage de 5 min du cache SteamCMD apres un echec.
      Toujours un serveur demarre a la fin, meme sur l'ancienne version.
      API ARK (demande 2026-12-14) : si elle attend un fichier cache non publie, la carte est
      relancee tout de suite SANS l'API (reactivee a la publication, voir Invoke-GdSAsaApiAutoFix) ;
      si tous les essais echouent avec l'API active, un dernier essai est fait sans elle.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()]$FirstResult,
        [switch]$Update,
        [int]$MaxAttempts = 3,
        [int]$RetryDelayMinutes = 6,
        [scriptblock]$Log = {}
    )
    $name = Get-GdSActiveServerName
    $result = $FirstResult
    $problem = Get-GdSRestartProblem -Result $result
    $attempt = 1
    $say = {
        param($Text)
        & $Log $Text
        Write-GdSIncidentLog -Message $Text -ServerName $name
        Send-GdSDiscordMessage -Message $Text -Kind Restart
    }

    $apiOff = $null   # 'cache' ou 'echec' quand GdS a desactive l'API pendant cette reprise
    $retry = {
        param([bool]$WithUpdate)
        Update-GdSScheduledRestartLock
        $waitSeconds = Get-GdSGracefulShutdownSeconds -Config (Get-GdSConfig)
        $r = Restart-GdSServer -Graceful -WaitSeconds $waitSeconds -Update:$WithUpdate
        Update-GdSScheduledRestartLock
        $ok = $false
        if ($r -and $r.Success -and $r.PSObject.Properties['UpdateInfo']) {
            $ok = Wait-GdSServerOnlineAndAnnounce -TimeoutSeconds 900
        }
        if ($r) { $r | Add-Member -NotePropertyName Online -NotePropertyValue ([bool]$ok) -Force }
        $r
    }

    while ($problem) {
        # L'API attend un fichier pas encore publie : relancer avec l'API ne sert a rien, on
        # demarre tout de suite sans elle (reactivee automatiquement a la publication).
        if (-not $apiOff) {
            $stuck = Get-GdSAsaApiStuckCacheHash -Cfg (Get-GdSConfig)
            if ($stuck) {
                & $say "$name : l'API ARK n'est pas encore prete pour ce nouveau build (fichier pas publie par ses developpeurs). Je demarre la carte SANS l'API : boutique indisponible pour l'instant. Elle sera reactivee automatiquement des que le fichier sera publie."
                Set-GdSAsaApiAutoDisabledFor -ServerName $name -Reason cache -Hash $stuck
                $apiOff = 'cache'
                $attempt++
                $result = & $retry $false
                $problem = Get-GdSRestartProblem -Result $result
                continue
            }
        }
        if ($attempt -ge $MaxAttempts) {
            # Dernier recours (le "4e essai") : sans l'API, si elle etait active.
            if (-not $apiOff -and (Get-GdSActiveGameName) -eq 'ArkAscended' -and (Test-GdSAsaApiEnabled -Cfg (Get-GdSConfig))) {
                & $say "$name : toujours en erreur apres $attempt essais - $problem. Dernier essai SANS l'API ARK (boutique indisponible)."
                Set-GdSAsaApiAutoDisabledFor -ServerName $name -Reason echec
                $apiOff = 'echec'
                $attempt++
                $result = & $retry ([bool]$Update)
                $problem = Get-GdSRestartProblem -Result $result
                continue
            }
            break
        }
        $attempt++
        & $say "$name : erreur au redemarrage - $problem. Nouvel essai ($attempt/$MaxAttempts) dans $RetryDelayMinutes min (mise a jour puis redemarrage)."
        for ($i = 0; $i -lt $RetryDelayMinutes; $i++) {
            Update-GdSScheduledRestartLock
            Start-Sleep -Seconds 60
        }
        $result = & $retry ([bool]$Update)
        $problem = Get-GdSRestartProblem -Result $result
    }

    if (-not $problem) {
        if ($apiOff -eq 'echec') {
            & $say "$name : en ligne SANS l'API ARK apres $attempt essais - l'API semble etre la cause. Boutique indisponible : verifier son journal, puis la reactiver dans Parametres."
        } elseif ($attempt -gt 1 -and -not $apiOff) {
            & $say "$name : redemarrage reussi au $attempt e essai, le serveur est en ligne."
        }
        return [PSCustomObject]@{ Recovered = $true; Attempts = $attempt; Problem = $null; ApiAutoDisabled = $apiOff }
    }

    # Echec final : le serveur doit au moins tourner, meme sur la version deja installee.
    Clear-GdSProcessSnapshotCache
    if (-not (Get-GdSServerStatus).Running) {
        $s = Start-GdSServer
        & $Log "Demarrage de secours : $($s.Message)"
        if ($s.Success) { Wait-GdSServerOnlineAndAnnounce -TimeoutSeconds 900 | Out-Null }
    }
    $state = if ((Get-GdSServerStatus).Running) { 'le serveur tourne sur la version deja installee' } else { 'le serveur est HORS LIGNE' }
    & $say "$name : echec apres $attempt essais - $problem. $state. Intervention necessaire."
    [PSCustomObject]@{ Recovered = $false; Attempts = $attempt; Problem = $problem; ApiAutoDisabled = $apiOff }
}

function Get-GdSGracefulShutdownSeconds {
    param($Config)
    $seconds = 30
    if ($Config -and $Config.PSObject.Properties['GracefulShutdownSeconds']) {
        [int]::TryParse([string]$Config.GracefulShutdownSeconds, [ref]$seconds) | Out-Null
    }
    [math]::Max(10, $seconds)
}

function Get-GdSNoApiImageOr {
    <# Image "pas d'API" livree dans assets\, ou l'image habituelle si le fichier manque. #>
    param([string]$FallbackPath)
    $path = Join-Path $PSScriptRoot '..\assets\serveur_en_ligne_sans_api.jpg'
    if (Test-Path -LiteralPath $path) { (Resolve-Path -LiteralPath $path).Path } else { $FallbackPath }
}

function Get-GdSOnlineAnnouncement {
    <# Texte et image du "de retour en ligne" d'UN serveur ; signale l'API desactivee. #>
    param([Parameter(Mandatory)]$Cfg)
    $message = 'Le serveur est de retour en ligne !'
    $image = $Cfg.Discord.OnlineImagePath
    if ($Cfg.AsaApiDisabled) {
        $message += " L'API n'est pas fonctionnelle pour le moment : plugins et boutique indisponibles."
        $image = Get-GdSNoApiImageOr -FallbackPath $image
    }
    [PSCustomObject]@{ Message = $message; ImagePath = $image }
}

function Get-GdSArkClusterOnlineAnnouncement {
    <# Texte et image du message "en ligne" du cluster ARK. Comme le reste de cette annonce publique,
       ne nomme aucun serveur (demande 2026-09-11). #>
    param(
        [string[]]$OnlineNames = @(),
        [Parameter(Mandatory)][int]$TotalCount,
        [string]$ImagePath
    )
    $online = @($OnlineNames | Where-Object { $_ })
    $message = if ($online.Count -ge $TotalCount) {
        "Les $TotalCount serveurs ARK sont de retour en ligne !"
    } else {
        "$($online.Count)/$TotalCount serveurs ARK sont en ligne - le reste prend plus de temps que d'habitude a demarrer, verification en cours."
    }
    $noApi = 0
    foreach ($name in $online) {
        try { if ((Get-GdSConfigFor -ServerName $name).Config.AsaApiDisabled) { $noApi++ } } catch {}
    }
    if ($noApi -gt 0) {
        $message += if ($noApi -ge $online.Count) {
            "`nL'API n'est pas fonctionnelle pour le moment : plugins et boutique indisponibles."
        } else {
            "`nL'API n'est pas fonctionnelle sur $noApi de ces serveurs : plugins et boutique indisponibles sur ceux-ci."
        }
        $ImagePath = Get-GdSNoApiImageOr -FallbackPath $ImagePath
    }
    [PSCustomObject]@{ Message = $message; ImagePath = $ImagePath }
}

function Wait-GdSServerOnlineAndAnnounce {
    <#
      Sonde l'API REST du serveur (endpoint 'info') jusqu'a ce qu'elle reponde, ce qui indique
      que le monde a fini de charger et que le serveur accepte reellement des joueurs -
      c'est un signal plus fiable que "le processus existe". Annonce alors le retour en ligne.
      N'annonce rien si le delai maximum est depasse (silencieux, best-effort).
    #>
    param(
        [int]$TimeoutSeconds = 300,
        [int]$PollIntervalSeconds = 5
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Update-GdSScheduledRestartLock
        if ((Get-GdSServerStatus).Running) {
            $cfg = Get-GdSConfig
            if (& (Get-GdSGameAdapter).TestResponsive $cfg) {
                $online = Get-GdSOnlineAnnouncement -Cfg $cfg
                Send-GdSAnnouncement -Kind Online -Message $online.Message -ImagePath $online.ImagePath
                return $true
            }
            # pas encore pret (monde en cours de chargement) : on reessaie
        }
        Start-Sleep -Seconds $PollIntervalSeconds
    }
    return $false
}

# ---------------------------------------------------------------------------
# Processus serveur
# ---------------------------------------------------------------------------

$script:ProcessSnapshotCache = $null
$script:ProcessSnapshotCacheTime = [datetime]::MinValue

function Get-GdSAllProcessesSnapshot {
    <#
      Cache tres court (500ms) du tableau complet Win32_Process. Get-GdSServerProcesses (ci-
      dessous) est appelee UNE FOIS PAR SERVEUR a chaque tick GUI (3s, voir Update-ServerTabsStatus
      dans GdSJeux.ps1 - une pastille d'onglet par profil + une pastille agregee par groupe de
      jeu), et Get-CimInstance Win32_Process enumere TOUT le systeme a chaque appel (cout reel,
      pas juste theorique - une requete WMI complete du tableau de processus). Avec les 5 profils
      de test crees le 2026-08-30 (vise a terme jusqu'a 10+, voir CHANGELOG meme date), c'etait
      5 enumerations completes du systeme par tick au lieu d'une seule reutilisee - le plus gros
      cout non-throttle trouve en profilant le tick apres le fix backups/chat du 2026-08-29.
      Fenetre de 500ms (tres inferieure a l'intervalle du tick de 3s, donc invisible pour
      l'utilisateur) : tous les appels d'un meme tick tombent dans la meme fenetre et reutilisent
      le meme instantane ; un clic manuel (ex: "Actualiser") qui retombe hors fenetre redeclenche
      normalement une requete fraiche.
    #>
    $now = Get-Date
    if ($script:ProcessSnapshotCache -and ($now - $script:ProcessSnapshotCacheTime).TotalMilliseconds -lt 500) {
        return $script:ProcessSnapshotCache
    }
    # Portee de rafraichissement UI ouverte (voir Enter-GdSRefreshScope) : un instantane pris
    # depuis son ouverture reste valable jusqu'a sa fermeture, plutot que d'etre refait toutes les
    # 500 ms pendant un changement d'onglet. Clear-GdSProcessSnapshotCache force toujours du frais.
    if ($script:ProcessSnapshotCache -and $script:GdSRefreshScopeDepth -gt 0 -and
        $script:ProcessSnapshotCacheTime -ge $script:GdSRefreshScopeStartedAt) {
        return $script:ProcessSnapshotCache
    }
    $script:ProcessSnapshotCache = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $script:ProcessSnapshotCacheTime = $now
    $script:ProcessSnapshotCache
}

function Clear-GdSProcessSnapshotCache {
    <# A appeler avant/apres toute transition de processus. Sans cela, deux clics Demarrer dans
       la fenetre de cache de 500 ms voient tous deux l'ancien etat "arrete" et lancent deux fois. #>
    $script:ProcessSnapshotCache = $null
    $script:ProcessSnapshotCacheTime = [datetime]::MinValue
}

function Get-GdSServerProcesses {
    <# -ServerDir optionnel : par defaut celui du serveur ACTIF (comportement inchange).
       Le passer explicitement permet d'inspecter un AUTRE serveur sans y basculer (utilise par
       Get-GdSServerStatusFor pour les pastilles en ligne/hors ligne de tous les onglets). #>
    param([string]$ServerDir)
    if (-not $ServerDir) { $ServerDir = (Get-GdSConfig).ServerDir }
    # StartsWith("") renvoie TOUJOURS $true en .NET - un ServerDir vide ferait donc matcher
    # N'IMPORTE QUEL processus du systeme dont le nom correspond a l'adaptateur (PalServer.exe/
    # ArkAscendedServer.exe), y compris un vrai serveur de production externe a GdSJeux. Refuser
    # explicitement plutot que de laisser Where-Object tout accepter.
    if (-not $ServerDir) { return @() }
    Get-GdSAllProcessesSnapshot |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($ServerDir, [StringComparison]::OrdinalIgnoreCase) }
}

function Get-GdSServerStatusFor {
    <# Meme resultat (Running) que Get-GdSServerStatus, mais pour un serveur du registre
       DESIGNE PAR NOM, sans jamais changer le serveur actif - lecture pure, utilisee pour
       afficher une pastille verte/rouge par onglet sans perturber la session en cours.
       ProcessId/StartTime inclus (null si arrete) - utilises par Get-GdSServerReadyStateFor
       (detecter un journal pas encore tourne apres redemarrage) et par la GUI (detecter un
       redemarrage via PID different) sans dependre d'un simple booleen Running. #>
    param([Parameter(Mandatory)][string]$ServerName)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $ServerName } | Select-Object -First 1
    if (-not $entry) { return [PSCustomObject]@{ Running = $false; ProcessId = $null; StartTime = $null } }
    $configPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
    if (-not (Test-Path -LiteralPath $configPath)) { return [PSCustomObject]@{ Running = $false; ProcessId = $null; StartTime = $null } }
    try {
        $cfg = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
        $adapter = Get-GdSGameAdapterForEntry -Entry $entry
        $procs = Get-GdSServerProcesses -ServerDir $cfg.ServerDir
        $main = $null
        foreach ($procName in $adapter.ProcessNames) {
            $main = $procs | Where-Object { $_.Name -eq $procName } | Select-Object -First 1
            if ($main) { break }
        }
        $startTime = $null
        if ($main) { try { $startTime = $main.CreationDate } catch {} }
        [PSCustomObject]@{ Running = ($null -ne $main); ProcessId = if ($main) { $main.ProcessId } else { $null }; StartTime = $startTime }
    } catch {
        [PSCustomObject]@{ Running = $false; ProcessId = $null; StartTime = $null }
    }
}

function Get-GdSServerReadyStateFor {
    <#
      Etat a 3 valeurs pour un serveur DESIGNE PAR NOM (sans jamais toucher ActiveServer) :
      'Stopped' (processus arrete), 'Starting' (processus lance mais pas encore confirme pret),
      'Ready' (processus lance ET le marqueur de fin de demarrage du jeu (ReadyLogPattern de
      l'adaptateur) trouve dans son journal actuel).

      Pourquoi lire le journal plutot que se fier au seul processus : sur ARK: Survival Ascended,
      le processus existe des le lancement mais le serveur met souvent 1 a 5 minutes avant
      d'accepter vraiment des connexions - un simple "processus present = vert" induit en erreur.
      Confirme en conditions reelles (2026-08-30, profil ArkTest2) : la ligne exacte ecrite par le
      jeu une fois pret est "Server has completed startup and is now advertising for join." dans
      ShooterGame.log. ARK (comme tout jeu Unreal Engine) renomme l'ancien ShooterGame.log en
      ShooterGame-backup-<horodatage>.log a CHAQUE lancement et repart d'un fichier vide - verifie
      en conditions reelles (plusieurs fichiers ShooterGame-backup-*.log constates apres 3
      demarrages successifs).

      DEUX BUGS REELS trouves et corriges en testant (2026-08-30) :
      1) La rotation n'est PAS instantanee au lancement du processus - il existe une fenetre de
         quelques secondes ou l'ANCIEN ShooterGame.log (avec la ligne "advertising for join" de
         la session PRECEDENTE) est encore present au moment ou Start-GdSServerFor vient de
         rendre la main, avant que le moteur ait eu le temps de le re-ecrire. Confirme : premier
         test, 'Ready' retourne a la SECONDE meme du lancement.
      2) Tentative de correction #1 (comparer CreationTime du fichier au StartTime du process) a
         cree un FAUX-NEGATIF permanent : le moteur ne supprime/recree PAS le fichier a chaque
         session, il TRONQUE et re-ecrit le MEME fichier (rename de l'ancien contenu vers un
         backup, puis re-ecriture sur place) - la CreationTime NTFS reste donc celle du tout
         premier lancement (constate : 2026-08-29, alors que la session testee etait le
         2026-08-30), ce qui faisait retourner 'Starting' indefiniment meme apres un demarrage
         reellement complet (confirme : la ligne etait bien presente dans le journal, 69s apres
         lancement, mais l'etat restait bloque sur 'Starting' 5 minutes plus tard).
         Corrige avec LastWriteTime a la place (qui, lui, avance a chaque ligne ecrite - donc
         reste dans le passe tant que l'ancien contenu n'a pas ete remplace, puis rattrape/depasse
         StartTime des la premiere ligne ecrite par la nouvelle session).

      Jeu sans ReadyLogPattern connu (ex: Palworld pour l'instant) : retombe sur le comportement
      historique Running=Ready (pas de regression sur le vert/rouge deja en place).
    #>
    param([Parameter(Mandatory)][string]$ServerName)
    $status = Get-GdSServerStatusFor -ServerName $ServerName
    if (-not $status.Running) { return 'Stopped' }
    try {
        $resolved = Get-GdSConfigFor -ServerName $ServerName
        $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
        if (-not $adapter.ContainsKey('ReadyLogPattern') -or -not $adapter.ReadyLogPattern) { return 'Ready' }
        if (-not $adapter.ContainsKey('GetLogPath')) { return 'Ready' }
        $logPath = & $adapter.GetLogPath $resolved.Config
        $canFallbackToResponsive = ($adapter.ContainsKey('ReadyFallbackToResponsive') -and $adapter.ReadyFallbackToResponsive -and $adapter.ContainsKey('TestResponsive'))
        if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) {
            if ($canFallbackToResponsive -and (& $adapter.TestResponsive $resolved.Config)) { return 'Ready' }
            return 'Starting'
        }
        if ($status.StartTime -and (Get-Item -LiteralPath $logPath).LastWriteTime -lt $status.StartTime) {
            if ($canFallbackToResponsive -and (& $adapter.TestResponsive $resolved.Config)) { return 'Ready' }
            return 'Starting'
        }
        if (Select-String -LiteralPath $logPath -Pattern $adapter.ReadyLogPattern -SimpleMatch -Quiet) { return 'Ready' }
        'Starting'
    } catch {
        'Starting'
    }
}

function Get-GdSServerReadyState {
    <# Variante "serveur actif" de Get-GdSServerReadyStateFor - meme paire que
       Get-GdSServerStatus/Get-GdSServerStatusFor. #>
    Get-GdSServerReadyStateFor -ServerName (Get-GdSActiveServerName)
}

function Get-GdSServerStatus {
    $adapter = Get-GdSGameAdapter
    $procs = Get-GdSServerProcesses
    $main = $null
    foreach ($procName in $adapter.ProcessNames) {
        $main = $procs | Where-Object { $_.Name -eq $procName } | Select-Object -First 1
        if ($main) { break }
    }

    if (-not $main) {
        return [PSCustomObject]@{
            Running    = $false
            ProcessId  = $null
            StartTime  = $null
            Uptime     = $null
        }
    }

    $startTime = $null
    try { $startTime = $main.CreationDate } catch {}

    $uptime = $null
    if ($startTime) { $uptime = (Get-Date) - $startTime }

    [PSCustomObject]@{
        Running   = $true
        ProcessId = $main.ProcessId
        StartTime = $startTime
        Uptime    = $uptime
    }
}

function Get-PalServerLogPath {
    <#
      Le PalServer.log natif du serveur dedie n'est pas fiable (jamais ecrit sur cette
      installation). Si PalDefender est installe, on utilise plutot son journal (un nouveau
      fichier par session, dans PalDefender\Logs\) qui contient de vrais evenements exploitables
      (connexions, chat, triche, constructions...).
    #>
    param($Cfg = (Get-GdSConfig))
    $palDefenderLogDir = Join-Path $Cfg.ServerDir 'Pal\Binaries\Win64\PalDefender\Logs'
    if (Test-Path -LiteralPath $palDefenderLogDir) {
        $latest = Get-ChildItem -LiteralPath $palDefenderLogDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) { return $latest.FullName }
    }
    Join-Path $Cfg.ServerDir 'Pal\Saved\Logs\PalServer.log'
}

function Get-PalServerStartArguments {
    <# Args de lancement partages entre le demarrage direct (Start-Process) et le service
       Windows (NSSM) - une seule source de verite pour ne pas les laisser diverger.
       -Cfg optionnel (defaut : serveur actif, comportement inchange) - BUG REEL trouve par les
       tests Pester du 2026-08-30 : appelee SANS $cfg depuis
       GameAdapters.Palworld.GetStartCommand (qui pourtant RECOIT $cfg explicitement), donc
       Start-GdSServerFor sur un profil Palworld retombait sur Get-GdSConfig (serveur ACTIF)
       malgre son design "parallel-safe" - et si ActiveServer pointait vers un profil absent du
       registre de test (repro exact du test), declenchait meme l'auto-guerison de
       Get-GdSActiveServerEntry (Set-GdSActiveServer). Corrige en acceptant $Cfg explicitement,
       propage a Get-PalWorldSettings via son nouveau -Path. #>
    param($Cfg = (Get-GdSConfig))
    $settings = $null
    try { $settings = Get-PalWorldSettings -Path $Cfg.SettingsIniPath } catch {}

    $publicPort = 8211
    $queryPort  = 27030
    if ($settings) {
        if ($settings.Contains('PublicPort')) { $publicPort = $settings['PublicPort'].Value }
        if ($settings.Contains('QueryPort'))  { $queryPort  = $settings['QueryPort'].Value }
    }

    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("-port=$publicPort")
    $argsList.Add("-queryport=$queryPort")
    if ((Test-GdSSandboxConfig -Config $cfg) -and $cfg.LaunchArgs.PublicLobby) {
        throw "Annonce publique interdite pour un profil dev-sandbox. Desactive LaunchArgs.PublicLobby."
    }
    if ($cfg.LaunchArgs.PublicLobby)          { $argsList.Add('-publiclobby') }
    if ($cfg.LaunchArgs.UsePerfThreads)       { $argsList.Add('-useperfthreads') }
    if ($cfg.LaunchArgs.UseMultithreadForDS)  { $argsList.Add('-UseMultithreadForDS') }
    if ($cfg.LaunchArgs.NoAsyncLoadingThread) { $argsList.Add('-NoAsyncLoadingThread') }
    if ($cfg.LaunchArgs.EnableLogging)        { $argsList.Add('-logging') }
    return $argsList
}

function Get-GdSServerLogPath {
    <# Chemin du journal le plus pertinent pour le serveur actif, propre a son jeu (voir
       GetLogPath dans GameAdapters) - utilise par l'onglet Journal de la GUI. Remplace l'ancien
       appel direct a Get-PalServerLogPath qui restait code en dur sur Palworld peu importe le
       profil actif (bug trouve en test 2026-08-26 : l'onglet Journal affichait un message
       PalDefender sur un profil ARK). #>
    $cfg = Get-GdSConfig
    $adapter = Get-GdSGameAdapter
    if ($adapter.ContainsKey('GetLogPath')) { return & $adapter.GetLogPath $cfg }
    Get-PalServerLogPath
}

function Get-GdSChatMessages {
    <# Historique du chat en jeu du serveur actif, si l'adaptateur le supporte (voir
       GetChatMessages dans GameAdapters ci-dessus - pour l'instant Palworld uniquement).
       Tableau vide (jamais d'erreur) si le jeu actif n'a pas d'equivalent cable, utilise par le
       panneau Chat du Tableau de bord de la GUI. #>
    param([int]$TailLines = 800)
    $adapter = Get-GdSGameAdapter
    if (-not $adapter.ContainsKey('GetChatMessages')) { return @() }
    @(& $adapter.GetChatMessages (Get-GdSConfig) $TailLines)
}

function Get-GdSServiceName {
    <# Nom du service Windows pour le serveur actif - lu depuis son config.json (champ
       ServiceName). Si absent, ne retombe sur le nom fixe historique 'PalworldServer' QUE pour
       le profil 'Principal' (retro-compatibilite avec le service deja cree avant le
       multi-serveurs, meme principe que Get-GdSTaskName) - sinon erreur explicite plutot que de
       risquer de piloter silencieusement le service d'un AUTRE profil (deja arrive en test :
       un profil de test sans ServiceName visait par erreur le vrai service de production). #>
    $cfg = Get-GdSConfig
    if ($cfg.PSObject.Properties['ServiceName'] -and $cfg.ServiceName) { return $cfg.ServiceName }
    if ((Get-GdSActiveServerName) -eq 'Principal') { return 'PalworldServer' }
    throw "ServiceName non configure pour le profil '$(Get-GdSActiveServerName)' - obligatoire pour tout profil autre que 'Principal', pour ne jamais retomber par erreur sur le service Windows d'un autre serveur."
}

# Noms des taches planifiees Windows (2026-12-25, demande de Martin : chaque jeu porte son nom).
#   - nom historique : PalworldManager-<Famille>[-<Profil>] (tous les profils d'avant);
#   - nom par jeu    : GdSJeux-<Jeu>-<Famille>-<Profil> (profils crees apres cette version).
# Une tache existante n'est JAMAIS renommee ni recreee : on la trouve sous son nom actuel.
# Defaut pour un profil sans champ TaskNaming et sans tache existante :
$script:GdSTaskNamingDefault = 'Game'

function Get-GdSTaskLegacyName {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Family)
    if ($ServerName -eq 'Principal') { return "PalworldManager-$Family" }
    "PalworldManager-$Family-$ServerName"
}

function Get-GdSTaskGameName {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Family, [string]$Game = 'Palworld')
    if ([string]::IsNullOrWhiteSpace($Game)) { $Game = 'Palworld' }
    "GdSJeux-$Game-$Family-$ServerName"
}

function Get-GdSTaskNamingInfo {
    <# Jeu et choix de nommage d'un profil, lus dans servers.json (lecture seule). #>
    param([Parameter(Mandatory)][string]$ServerName)
    $game = 'Palworld'; $naming = ''
    try {
        $entry = @((Get-GdSServersRegistry).Servers) | Where-Object { $_.Name -eq $ServerName } | Select-Object -First 1
        if ($entry) {
            if ($entry.PSObject.Properties['Game'] -and $entry.Game) { $game = [string]$entry.Game }
            if ($entry.PSObject.Properties['TaskNaming'] -and $entry.TaskNaming) { $naming = [string]$entry.TaskNaming }
        }
    } catch {}
    [PSCustomObject]@{ Game = $game; Naming = $naming }
}

function Get-GdSTaskNameFor {
    <# Nom de la tache planifiee d'une famille (ex. 'CheatWatch') pour un profil designe par nom,
       sans jamais lire ActiveServer. Profil marque TaskNaming='Game' -> nom par jeu ;
       'Legacy' -> nom historique ; sans marque -> le nom sous lequel la tache existe deja
       (historique d'abord), sinon le defaut de cette version. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$Family
    )
    $info = Get-GdSTaskNamingInfo -ServerName $ServerName
    $legacy = Get-GdSTaskLegacyName -ServerName $ServerName -Family $Family
    $byGame = Get-GdSTaskGameName -ServerName $ServerName -Family $Family -Game $info.Game
    if ($info.Naming -eq 'Game') { return $byGame }
    if ($info.Naming -eq 'Legacy') { return $legacy }
    if (Get-GdSScheduledTaskCached -TaskName $legacy) { return $legacy }
    if (Get-GdSScheduledTaskCached -TaskName $byGame) { return $byGame }
    if ($script:GdSTaskNamingDefault -eq 'Game') { return $byGame }
    return $legacy
}

function Get-GdSTaskName {
    <# Meme chose que Get-GdSTaskNameFor, pour le serveur actif. #>
    param([Parameter(Mandatory)][string]$Family)
    Get-GdSTaskNameFor -ServerName (Get-GdSActiveServerName) -Family $Family
}

function Remove-GdSTaskAllNamesFor {
    <# Desactivation d'un automatisme : retire la tache sous ses DEUX noms possibles (historique et
       par jeu), pour qu'aucune ancienne tache oubliee ne continue de tourner. #>
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Family)
    $info = Get-GdSTaskNamingInfo -ServerName $ServerName
    foreach ($n in @((Get-GdSTaskLegacyName -ServerName $ServerName -Family $Family), (Get-GdSTaskGameName -ServerName $ServerName -Family $Family -Game $info.Game))) {
        if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue }
    }
}

function Remove-GdSTaskOrphanLegacyFor {
    <# Apres l'enregistrement d'une tache sous le nom par jeu : une tache historique du meme profil
       et de la meme famille (reste d'un ancien profil du meme nom) ferait le travail en double, on
       la retire. Ne fait RIEN quand le profil utilise le nom historique. #>
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Family)
    $legacy = Get-GdSTaskLegacyName -ServerName $ServerName -Family $Family
    if ((Get-GdSTaskNameFor -ServerName $ServerName -Family $Family) -eq $legacy) { return }
    if (Get-ScheduledTask -TaskName $legacy -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $legacy -Confirm:$false -ErrorAction SilentlyContinue }
}

function Get-GdSAutomationTaskFamilies {
    @('AntiCrash', 'AutoAnnounce', 'AutoBackup', 'BackupSummary', 'CheatWatch', 'DamageWatch', 'PublicIPCheck', 'ScheduledRestart')
}

$script:ScheduledTasksSnapshotCache = $null

function Get-GdSScheduledTaskCached {
    <#
      Meme resultat qu'un `Get-ScheduledTask -TaskName X -ErrorAction SilentlyContinue`, mais
      via un cache PARTAGE d'un seul appel groupe plutot qu'un appel individuel par famille de
      tache. Chaque appel individuel a `Get-ScheduledTask -TaskName ...` coute ~300-700ms
      (mesure en conditions reelles, 2026-08-30) - avec 7-8 familles de taches lues a CHAQUE
      changement de serveur actif (`Refresh-AllServerUI` cote GUI : ScheduledRestart, CheatWatch,
      DamageWatch, AntiCrash, AutoAnnounce, PublicIPCheck, BackupSummary), ca faisait 2 a 5
      SECONDES de blocage de l'UI a chaque clic d'onglet - signale par l'utilisateur ("entre les
      profils ark on voit une lenteur" - plusieurs profils ARK a switcher entre eux = cout
      cumule visible, contrairement a Palworld qui n'a qu'un seul profil pour l'instant). Un
      appel groupe (`Get-ScheduledTask -TaskName 'PalworldManager-*'`) coute le meme ~300-700ms
      UNE SEULE fois, puis les lookups par nom sont en memoire (quasi gratuits).

      Cache invalide EXPLICITEMENT (pas de duree de vie/TTL) par `Clear-GdSScheduledTasksCache` -
      appelee par la GUI juste apres tout Register-Gds*Task/Unregister-Gds*Task, pour ne jamais
      afficher un etat perime juste apres avoir active/desactive une tache (voir les boutons
      "Enregistrer" de chaque section Parametres). Un TTL base sur le temps aurait laisse une
      fenetre de course garantie : le clic "Enregistrer" appelle toujours Register/Unregister PUIS
      Refresh-XUI dans la meme poignee d'evenement, largement sous la seconde.
    #>
    param([Parameter(Mandatory)][string]$TaskName)
    if (-not $script:ScheduledTasksSnapshotCache) {
        $script:ScheduledTasksSnapshotCache = @{}
        foreach ($t in (Get-ScheduledTask -TaskName @('PalworldManager-*', 'GdSJeux-*') -ErrorAction SilentlyContinue)) {
            $script:ScheduledTasksSnapshotCache[$t.TaskName] = $t
        }
    }
    $script:ScheduledTasksSnapshotCache[$TaskName]
}

function Clear-GdSScheduledTasksCache {
    <# A appeler apres tout Register-Gds*Task/Unregister-Gds*Task, avant le prochain
       Get-GdSScheduledTaskCached - voir Get-GdSScheduledTaskCached. #>
    $script:ScheduledTasksSnapshotCache = $null
}

function Test-GdSWindowsServiceExists {
    # Un profil sans ServiceName configure (et different de 'Principal') n'a simplement pas de
    # service a verifier - Get-GdSServiceName leve une exception dans ce cas (voir plus haut),
    # qu'on traite ici comme "aucun service" plutot que de la laisser remonter : Start-GdSServer/
    # Stop-GdSServer doivent pouvoir basculer normalement sur le lancement direct du processus.
    try {
        $null -ne (Get-Service -Name (Get-GdSServiceName) -ErrorAction SilentlyContinue)
    } catch {
        $false
    }
}

function Get-GdSWindowsServiceInfo {
    # Meme raison que Test-GdSWindowsServiceExists : un profil sans ServiceName configure (et
    # different de 'Principal') n'a simplement pas de service - Get-GdSServiceName leve une
    # exception dans ce cas, qu'on traite ici comme "aucun service" plutot que de la laisser
    # remonter jusqu'a la GUI (appelee a chaque tick du tableau de bord).
    try {
        $svc = Get-Service -Name (Get-GdSServiceName) -ErrorAction SilentlyContinue
    } catch {
        return [PSCustomObject]@{ Exists = $false; Status = 'Absent'; StartType = $null }
    }
    if (-not $svc) { return [PSCustomObject]@{ Exists = $false; Status = 'Absent'; StartType = $null } }
    [PSCustomObject]@{ Exists = $true; Status = [string]$svc.Status; StartType = [string]$svc.StartType }
}

function Install-GdSWindowsService {
    <#
      Installe PalServer.exe comme service Windows via NSSM (le .exe ne comprend pas nativement
      le protocole SCM). Demarrage automatique au boot uniquement - AppExit=Exit (PAS Restart) :
      l'anticrash de GdSJeux (Watch-GdSAntiCrash) est la SEULE autorite de redemarrage, exactement
      comme il l'est deja pour le verrou de redemarrage programme (voir Test-GdSScheduledRestartInProgress)
      et pour l'arret volontaire (voir Set-GdSIntentionalStopFlag). Bug reel corrige (2026-09-08) :
      avec AppExit=Restart, un arret "propre" demande via l'API REST du jeu (Stop-GdSServer -Graceful,
      qui parle directement a PalServer.exe sans jamais passer par Stop-Service/SCM) faisait sortir le
      processus SANS que NSSM en soit informe - indiscernable pour NSSM d'un vrai crash, donc il
      relancait le serveur quelques secondes plus tard (AppRestartDelay), immediatement apres l'arret
      demande. L'anticrash de GdSJeux reste un filet fiable pour les vrais crashes (il verifie l'API
      du jeu, pas seulement l'existence du processus - plus robuste que la simple surveillance de
      process de NSSM) et respecte deja intentional-stop.flag, donc rien n'est perdu en retirant NSSM
      de la boucle de redemarrage.
    #>
    $cfg = Get-GdSConfig
    if (Test-GdSSandboxConfig -Config $cfg) {
        return [PSCustomObject]@{ Success = $false; Message = 'Service Windows interdit pour un profil dev-sandbox; utiliser le demarrage direct.' }
    }
    if (-not (Test-Path -LiteralPath $script:NssmPath)) {
        return [PSCustomObject]@{ Success = $false; Message = "nssm.exe introuvable dans $script:NssmPath" }
    }
    if (Test-GdSWindowsServiceExists) {
        return [PSCustomObject]@{ Success = $false; Message = "Le service '$(Get-GdSServiceName)' existe deja." }
    }

    $start = & (Get-GdSGameAdapter).GetStartCommand $cfg
    $exe = $start.Exe
    if (-not (Test-Path -LiteralPath $exe)) {
        return [PSCustomObject]@{ Success = $false; Message = "Executable introuvable: $exe" }
    }
    $argsString = if ($start.Arguments -is [string]) { $start.Arguments } else { $start.Arguments -join ' ' }

    $isPalworld = (Get-GdSActiveGameName) -eq 'Palworld'
    try {
        if ($isPalworld) {
            & $script:NssmPath install (Get-GdSServiceName) $exe $argsString | Out-Null
        } else {
            # Autres jeux (ARK...) : les arguments contiennent des guillemets que PowerShell 5.1
            # abime en ligne de commande. NSSM les relit dans le registre : on les y ecrit tels quels.
            & $script:NssmPath install (Get-GdSServiceName) $exe | Out-Null
            Set-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$(Get-GdSServiceName)\Parameters" -Name AppParameters -Value $argsString
        }
        & $script:NssmPath set (Get-GdSServiceName) AppDirectory $start.WorkingDirectory | Out-Null
        if ($isPalworld) {
            & $script:NssmPath set (Get-GdSServiceName) DisplayName (Get-GdSBrandedText -Text 'Palworld Dedicated Server' -Style Parentheses) | Out-Null
            & $script:NssmPath set (Get-GdSServiceName) Description 'Serveur dedie Palworld, gere par GDS Jeux (via NSSM).' | Out-Null
        } else {
            & $script:NssmPath set (Get-GdSServiceName) DisplayName "$(Get-GdSActiveServerName) (GDS Jeux)" | Out-Null
            & $script:NssmPath set (Get-GdSServiceName) Description 'Serveur de jeu gere par GDS Jeux (via NSSM).' | Out-Null
        }
        & $script:NssmPath set (Get-GdSServiceName) Start SERVICE_AUTO_START | Out-Null
        & $script:NssmPath set (Get-GdSServiceName) AppExit Default Exit | Out-Null
        if ((Get-GdSActiveGameName) -eq 'Valheim') {
            # Valheim s'arrete proprement (et sauvegarde le monde) sur Ctrl+C : NSSM l'envoie en
            # premier a l'arret du service, mais n'attend que 1,5 s par defaut avant de forcer.
            & $script:NssmPath set (Get-GdSServiceName) AppStopMethodConsole 60000 | Out-Null
        }
        $logDir = if ($isPalworld) { Join-Path $cfg.ServerDir 'Pal\Saved\Logs' } else { $cfg.ServerDir }
        & $script:NssmPath set (Get-GdSServiceName) AppStdout (Join-Path $logDir 'service_stdout.log') | Out-Null
        & $script:NssmPath set (Get-GdSServiceName) AppStderr (Join-Path $logDir 'service_stderr.log') | Out-Null
        [PSCustomObject]@{ Success = $true; Message = "Service '$(Get-GdSServiceName)' cree (demarrage automatique au boot)." }
    } catch {
        [PSCustomObject]@{ Success = $false; Message = "Echec de creation du service: $($_.Exception.Message)" }
    }
}

function Uninstall-GdSWindowsService {
    if (Test-GdSSandboxConfig -Config (Get-GdSConfig)) {
        return [PSCustomObject]@{ Success = $false; Message = 'Operation service interdite pour un profil dev-sandbox.' }
    }
    if (-not (Test-GdSWindowsServiceExists)) {
        return [PSCustomObject]@{ Success = $true; Message = "Aucun service a supprimer." }
    }
    try {
        if ((Get-Service -Name (Get-GdSServiceName)).Status -eq 'Running') {
            Stop-Service -Name (Get-GdSServiceName) -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
        }
        & $script:NssmPath remove (Get-GdSServiceName) confirm | Out-Null
        [PSCustomObject]@{ Success = $true; Message = 'Service Windows supprime.' }
    } catch {
        [PSCustomObject]@{ Success = $false; Message = "Echec de suppression: $($_.Exception.Message)" }
    }
}

function Start-GdSServer {
    $cfg = Get-GdSConfig
    Clear-GdSProcessSnapshotCache
    $status = Get-GdSServerStatus
    if ($status.Running) {
        return [PSCustomObject]@{ Success = $false; Message = "Le serveur tourne deja (PID $($status.ProcessId))." }
    }

    if ($cfg.PublicIP -and $cfg.PublicIP.AutoUpdate) {
        try { Update-GdSPublicIP | Out-Null } catch {}
    }

    $clusterProblem = Get-GdSArkClusterStartProblem -Cfg $cfg
    if ($clusterProblem) { return [PSCustomObject]@{ Success = $false; Message = $clusterProblem } }

    # Si un service Windows existe, on passe TOUJOURS par lui (Start-Service) plutot que de
    # lancer PalServer.exe directement : sinon on se retrouve avec deux processus qui se
    # disputent le meme port des que le service (ou son propre redemarrage automatique NSSM)
    # relance le serveur de son cote.
    if (-not (Test-GdSSandboxConfig -Config $cfg) -and (Test-GdSWindowsServiceExists)) {
        try {
            Start-Service -Name (Get-GdSServiceName) -ErrorAction Stop
            Start-Sleep -Seconds 2
            Clear-GdSProcessSnapshotCache
            $st = Get-GdSServerStatus
            Resume-GdSAutomationTasksFor -ServerName (Get-GdSActiveServerName) | Out-Null
            Clear-GdSIntentionalStopFlag
            return [PSCustomObject]@{ Success = $true; Message = 'Serveur demarre via le service Windows.'; ProcessId = $st.ProcessId }
        } catch {
            return [PSCustomObject]@{ Success = $false; Message = "Echec du demarrage du service: $($_.Exception.Message)" }
        }
    }

    $start = & (Get-GdSGameAdapter).GetStartCommand $cfg
    if (-not (Test-Path -LiteralPath $start.Exe)) {
        return [PSCustomObject]@{ Success = $false; Message = "Executable introuvable: $($start.Exe)" }
    }

    try {
        $proc = Start-Process -FilePath $start.Exe -ArgumentList $start.Arguments -WorkingDirectory $start.WorkingDirectory -WindowStyle Hidden -PassThru
        Clear-GdSProcessSnapshotCache
        Resume-GdSAutomationTasksFor -ServerName (Get-GdSActiveServerName) | Out-Null
        Clear-GdSIntentionalStopFlag
        [PSCustomObject]@{ Success = $true; Message = "Serveur demarre (PID $($proc.Id))."; ProcessId = $proc.Id }
    } catch {
        [PSCustomObject]@{ Success = $false; Message = "Echec du demarrage: $($_.Exception.Message)" }
    }
}

function Wait-GdSServerGone {
    <# Apres un arret force : attend que le processus ait vraiment disparu. Un serveur ARK de
       ~12 Go met souvent plus de 2 s a se fermer ; l'ancienne verification unique apres 2 s
       concluait a tort "impossible d'arreter", et le redemarrage programme abandonnait alors
       sans mise a jour ni relance (center, 2026-12-14, et ~20 nuits depuis septembre). #>
    param(
        [Parameter(Mandatory)][scriptblock]$IsRunning,
        [int]$TimeoutSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Seconds 2
        Clear-GdSProcessSnapshotCache
        if (-not (& $IsRunning)) { return $true }
    } while ((Get-Date) -lt $deadline)
    $false
}

function Stop-GdSServer {
    param(
        [switch]$Graceful,
        [int]$WaitSeconds = 30,
        [string]$Message = "Le serveur va s'arreter pour maintenance."
    )

    $status = Get-GdSServerStatus
    if (-not $status.Running) {
        return [PSCustomObject]@{ Success = $true; Message = "Le serveur n'est pas demarre." }
    }

    if ($Graceful) {
        $cfg = Get-GdSConfig
        $sentOk = & (Get-GdSGameAdapter).StopGraceful $cfg $WaitSeconds (Get-GdST $Message)
        if ($sentOk) {
            $deadline = (Get-Date).AddSeconds($WaitSeconds + 20)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 2
                if (-not (Get-GdSServerStatus).Running) {
                    Set-GdSIntentionalStopFlag
                    return [PSCustomObject]@{ Success = $true; Message = "Serveur arrete proprement (API)." }
                }
            }
        }
        # sinon (echec d'envoi ou delai depasse) : bascule sur l'arret force ci-dessous
    }

    # Meme logique que Start-GdSServer : si un service existe, on l'arrete PROPREMENT via SCM
    # (Stop-Service) plutot que de tuer le processus directement - sinon NSSM (configure pour
    # relancer automatiquement le processus a la moindre sortie inattendue) le relance aussitot.
    $cfg = Get-GdSConfig
    if (-not (Test-GdSSandboxConfig -Config $cfg) -and (Test-GdSWindowsServiceExists)) {
        try { Stop-Service -Name (Get-GdSServiceName) -Force -ErrorAction Stop } catch {}
    } else {
        Get-GdSServerProcesses | ForEach-Object {
            try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop } catch {}
        }
    }
    if (-not (Wait-GdSServerGone -IsRunning { (Get-GdSServerStatus).Running })) {
        return [PSCustomObject]@{ Success = $false; Message = "Impossible d'arreter completement le serveur." }
    }
    Set-GdSIntentionalStopFlag
    [PSCustomObject]@{ Success = $true; Message = "Serveur arrete (force)." }
}

function Restart-GdSServer {
    <#
      -Update declenche DEUX verifications independantes avant le redemarrage, jamais bloquantes
      (le serveur redemarre quand meme sur la version actuellement installee si l'une des deux
      echoue) : le jeu (SteamCMD) ET, pour un profil ARK avec l'API deja installee, l'API elle-
      meme (AsaApi) - avant, seule la mise a jour du jeu etait tentee ici, l'API ne se mettait a
      jour que via un clic manuel dans la GUI. Renvoie desormais un champ UpdateInfo (tentatives/
      erreurs des deux verifications) au lieu d'avaler les echecs en silence - une misconfiguration
      persistante (ex: SteamCmdPath vide) pouvait passer inapercue indefiniment, le redemarrage
      planifie continuant de "reussir" chaque nuit sans jamais reellement mettre a jour quoi que
      ce soit. Voir Invoke-ScheduledRestart.ps1 qui journalise desormais ces deux resultats. #>
    param(
        [switch]$Graceful,
        [int]$WaitSeconds = 30,
        [switch]$Update,
        [int]$UpdateTimeoutMinutes = 45
    )
    $stop = Stop-GdSServer -Graceful:$Graceful -WaitSeconds $WaitSeconds
    if (-not $stop.Success) { return $stop }
    Start-Sleep -Seconds 3

    $updateInfo = [PSCustomObject]@{
        GameUpdateAttempted = $false
        GameUpdateError     = $null
        ApiUpdateAttempted  = $false
        ApiUpdateResult     = $null
        ApiUpdateError      = $null
    }

    if ($Update) {
        $updateInfo.GameUpdateAttempted = $true
        try {
            $proc = Start-GdSServerUpdate
            $proc.WaitForExit($UpdateTimeoutMinutes * 60 * 1000) | Out-Null
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch {}
                $updateInfo.GameUpdateError = "Mise a jour interrompue apres $UpdateTimeoutMinutes min - voir update.log."
            } elseif ($proc.PSObject.Properties['GdSVerifiedUpdate'] -and $null -ne $proc.ExitCode -and $proc.ExitCode -ne 0) {
                # Mode cache partage seulement (voir Start-GdSSteamCmdAppUpdate). Avant 2026-09-25,
                # le resultat reel de SteamCMD n'etait jamais lu : un echec ARK (ex: "Error! App
                # state 0x6", ou jeu installe au mauvais endroit) etait journalise "OK".
                $updateInfo.GameUpdateError = "Echec SteamCMD (code $($proc.ExitCode)) - voir update.log."
            }
        } catch {
            # SteamCMD introuvable ou echec de lancement : on demarre quand meme le serveur
            # avec la version actuellement installee plutot que de bloquer le redemarrage -
            # l'erreur est capturee dans UpdateInfo au lieu d'etre avalee en silence.
            $updateInfo.GameUpdateError = $_.Exception.Message
        }

        try {
            $cfg = Get-GdSConfig
            if ((Get-GdSActiveGameName) -eq 'ArkAscended' -and (Test-GdSAsaApiEnabled -Cfg $cfg)) {
                $updateInfo.ApiUpdateAttempted = $true
                $updateInfo.ApiUpdateResult = Install-GdSAsaApiUpdate -Cfg $cfg
            }
        } catch {
            $updateInfo.ApiUpdateError = $_.Exception.Message
        }
    }

    $result = Start-GdSServer
    $result | Add-Member -NotePropertyName UpdateInfo -NotePropertyValue $updateInfo -Force
    $result
}

# ---------------------------------------------------------------------------
# Variantes "For" (parallel-safe) : memes actions que Start/Stop/Update-GdSServer mais sur un
# serveur DESIGNE PAR NOM, sans jamais lire/ecrire ActiveServer. Necessaire pour un vrai
# demarrage/arret/mise a jour SIMULTANE de plusieurs serveurs : les fonctions "actives"
# ci-dessus partagent toutes le meme pointeur global (servers.json/ActiveServer), donc les
# appeler en boucle pour plusieurs profils les force a s'executer en SERIE (chacune doit d'abord
# basculer ActiveServer avant de lire sa config), et un vrai parallelisme par jobs/threads
# ferait carrement la course sur ce pointeur partage - un job pourrait lire la config d'un AUTRE
# profil que celui vise si un second job bascule ActiveServer entre-temps pendant qu'il lit.
# Ces variantes lisent directement le config.json du profil demande (meme principe que
# Get-GdSServerStatusFor, deja utilise pour les pastilles en ligne/hors ligne par onglet), donc
# plusieurs appels dans n'importe quel ordre/timing ne peuvent jamais se marcher dessus -
# Start-Process etant deja non-bloquant, une simple boucle sequentielle suffit a lancer tous les
# processus en quasi-simultane (quelques ms d'ecart entre chaque lancement), sans le detour par
# ActiveServer et donc sans jamais faire bouger l'onglet actif de la GUI en cours d'usage.
# ---------------------------------------------------------------------------

function Get-GdSConfigFor {
    param([Parameter(Mandatory)][string]$ServerName)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $ServerName } | Select-Object -First 1
    if (-not $entry) { throw "Aucun profil nomme '$ServerName'." }
    $configPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Fichier de configuration introuvable: $configPath" }
    $cfg = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    [PSCustomObject]@{ Config = $cfg; Entry = $entry }
}

function Get-GdSServerDataPathFor {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$FileName)
    $registry = Get-GdSServersRegistry
    $entry = $registry.Servers | Where-Object { $_.Name -eq $ServerName } | Select-Object -First 1
    if (-not $entry) { throw "Aucun profil nomme '$ServerName'." }
    if ($entry.IsDefault) { return Join-Path $PSScriptRoot "..\$FileName" }
    $dir = Join-Path $PSScriptRoot "..\servers\$ServerName"
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Join-Path $dir $FileName
}

function Get-GdSServiceNameFor {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$ServerName)
    if ($Config.PSObject.Properties['ServiceName'] -and $Config.ServiceName) { return $Config.ServiceName }
    if ($ServerName -eq 'Principal') { return 'PalworldServer' }
    throw "ServiceName non configure pour le profil '$ServerName' - obligatoire pour tout profil autre que 'Principal', pour ne jamais retomber par erreur sur le service Windows d'un autre serveur."
}

function Test-GdSWindowsServiceExistsFor {
    <# IMPORTANT : ne PAS envelopper Get-GdSServiceNameFor dans un try/catch qui avale l'erreur.
       Cette fonction levait auparavant $false des qu'un profil non-'Principal' n'avait pas de
       ServiceName configure - au lieu de laisser remonter le throw explicite de
       Get-GdSServiceNameFor (protection deja en place pour la meme raison, voir son commentaire).
       Consequence reelle observee le 2026-08-31 sur 'MonServeurPalworld' (vrai serveur de production,
       ServiceName absent de son config.json) : Start/Stop-GdSServerFor croyaient qu'aucun service
       Windows n'existait et pilotaient a la place un PROCESSUS BRUT independant (Start-Process /
       Stop-Process sur le meme ServerDir que le vrai service NSSM 'PalworldServer'), en parallele
       et sans aucune coordination avec ce service - deux processus Palworld pouvant alors se
       disputer les memes ports reseau (symptome: un des deux devient un "zombie" qui tourne mais
       n'ecoute plus aucun port). Get-Service avec -ErrorAction SilentlyContinue gere deja
       correctement le cas normal "le nom de service est connu mais le service n'est pas encore
       installe" (retourne $null, pas d'exception) - aucun try/catch n'est necessaire pour ca. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$ServerName)
    $serviceName = Get-GdSServiceNameFor -Config $Config -ServerName $ServerName
    $null -ne (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)
}

function Start-GdSServerFor {
    param([Parameter(Mandatory)][string]$ServerName)
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $cfg = $resolved.Config
    Clear-GdSProcessSnapshotCache
    if ((Get-GdSServerStatusFor -ServerName $ServerName).Running) {
        return [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = 'Le serveur tourne deja.' }
    }
    $clusterProblem = Get-GdSArkClusterStartProblem -Cfg $cfg
    if ($clusterProblem) { return [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = $clusterProblem } }
    if (-not (Test-GdSSandboxConfig -Config $cfg) -and (Test-GdSWindowsServiceExistsFor -Config $cfg -ServerName $ServerName)) {
        try {
            Start-Service -Name (Get-GdSServiceNameFor -Config $cfg -ServerName $ServerName) -ErrorAction Stop
            Resume-GdSAutomationTasksFor -ServerName $ServerName | Out-Null
            Clear-GdSIntentionalStopFlag -ServerName $ServerName
            return [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'Serveur demarre via le service Windows.' }
        } catch {
            return [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = "Echec du demarrage du service: $($_.Exception.Message)" }
        }
    }
    $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
    $start = & $adapter.GetStartCommand $cfg
    if (-not (Test-Path -LiteralPath $start.Exe)) {
        return [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = "Executable introuvable: $($start.Exe)" }
    }
    try {
        $proc = Start-Process -FilePath $start.Exe -ArgumentList $start.Arguments -WorkingDirectory $start.WorkingDirectory -WindowStyle Hidden -PassThru
        Clear-GdSProcessSnapshotCache
        Resume-GdSAutomationTasksFor -ServerName $ServerName | Out-Null
        Clear-GdSIntentionalStopFlag -ServerName $ServerName
        [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = "Serveur demarre (PID $($proc.Id))."; ProcessId = $proc.Id }
    } catch {
        [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = "Echec du demarrage: $($_.Exception.Message)" }
    }
}

function Stop-GdSServerFor {
    <# Meme comportement que Stop-GdSServer (y compris -Graceful, qui tente l'API/RCON du jeu -
       DoExit pour ARK - avant de forcer), mais sur un serveur DESIGNE PAR NOM, sans jamais
       toucher ActiveServer - utilise par l'arret groupe par jeu pour appliquer les MEMES regles
       qu'un arret individuel (preavis deja envoye par l'appelant, puis arret propre) a chaque
       serveur du groupe independamment. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [switch]$Graceful,
        [int]$WaitSeconds = 30,
        [string]$Message = "Le serveur va s'arreter pour maintenance."
    )
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $cfg = $resolved.Config
    if (-not (Get-GdSServerStatusFor -ServerName $ServerName).Running) {
        return [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = "Le serveur n'est pas demarre." }
    }

    if ($Graceful) {
        $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
        $sentOk = & $adapter.StopGraceful $cfg $WaitSeconds (Get-GdST $Message)
        if ($sentOk) {
            $deadline = (Get-Date).AddSeconds($WaitSeconds + 20)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 2
                if (-not (Get-GdSServerStatusFor -ServerName $ServerName).Running) {
                    Set-GdSIntentionalStopFlag -ServerName $ServerName
                    return [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'Serveur arrete proprement (API).' }
                }
            }
        }
        # sinon (echec d'envoi ou delai depasse) : bascule sur l'arret force ci-dessous
    }

    if (-not (Test-GdSSandboxConfig -Config $cfg) -and (Test-GdSWindowsServiceExistsFor -Config $cfg -ServerName $ServerName)) {
        try { Stop-Service -Name (Get-GdSServiceNameFor -Config $cfg -ServerName $ServerName) -Force -ErrorAction Stop } catch {}
    } else {
        Get-GdSServerProcesses -ServerDir $cfg.ServerDir | ForEach-Object {
            try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop } catch {}
        }
    }
    if (-not (Wait-GdSServerGone -IsRunning { (Get-GdSServerStatusFor -ServerName $ServerName).Running })) {
        return [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = "Impossible d'arreter completement le serveur." }
    }
    Set-GdSIntentionalStopFlag -ServerName $ServerName
    [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'Serveur arrete.' }
}

function Suspend-GdSAutomationTasksFor {
    <# Met en pause les taches planifiees d'un profil sans les supprimer. C'est volontairement une
       suspension operationnelle, pas une modification de config : l'utilisateur peut les reactiver
       depuis l'onglet Parametres, et "tout deconnecter" ne change pas les valeurs sauvegardees. #>
    param([Parameter(Mandatory)][string]$ServerName)

    $disabled = @()
    $naming = Get-GdSTaskNamingInfo -ServerName $ServerName
    foreach ($family in (Get-GdSAutomationTaskFamilies)) {
        # Les deux noms possibles (historique et par jeu) : une tache est trouvee sous son nom actuel.
        $names = @((Get-GdSTaskLegacyName -ServerName $ServerName -Family $family), (Get-GdSTaskGameName -ServerName $ServerName -Family $family -Game $naming.Game))
        foreach ($taskName in $names) {
            $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if (-not $task) { continue }
            Disable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
            $disabled += $taskName
        }
    }
    Clear-GdSScheduledTasksCache
    @($disabled)
}

function Resume-GdSAutomationTasksFor {
    <# Inverse de Suspend-GdSAutomationTasksFor : reactive les taches planifiees d'un profil
       precedemment mises en pause (typiquement apres "tout deconnecter", quand on redemarre CE
       serveur via le bouton Demarrer). Ne cree jamais de tache : reactive seulement celles qui
       existent deja (une tache absente = automatisme non configure, on n'y touche pas).
       Enable-ScheduledTask est idempotent : l'appeler sur une tache deja active est sans effet,
       donc c'est sur de l'appeler a chaque demarrage. #>
    param([Parameter(Mandatory)][string]$ServerName)

    $enabled = @()
    $naming = Get-GdSTaskNamingInfo -ServerName $ServerName
    foreach ($family in (Get-GdSAutomationTaskFamilies)) {
        # Les deux noms possibles (historique et par jeu) : une tache est trouvee sous son nom actuel.
        $names = @((Get-GdSTaskLegacyName -ServerName $ServerName -Family $family), (Get-GdSTaskGameName -ServerName $ServerName -Family $family -Game $naming.Game))
        foreach ($taskName in $names) {
            $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if (-not $task) { continue }
            Enable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
            $enabled += $taskName
        }
    }
    Clear-GdSScheduledTasksCache
    @($enabled)
}

function Stop-GdSAllManagedServers {
    <# Arret global volontaire depuis l'icone de zone de notification. Pour que l'arret tienne, on
       suspend d'abord les taches GdS (AntiCrash/restart/etc.), sinon elles pourraient relancer les
       serveurs apres la fermeture du panneau. Les services NSSM existants sont laisses installes,
       mais remis en demarrage manuel avant l'arret : rouvrir GdSJeux ne demarre rien tout seul,
       et cliquer "Demarrer" sur un profil ne relance que CE service/profil. #>
    param(
        [switch]$Graceful,
        [int]$WaitSeconds = 30
    )

    $registry = Get-GdSServersRegistry
    $results = @()
    foreach ($entry in @($registry.Servers)) {
        if (-not $entry.Name) { continue }

        $result = [ordered]@{
            ServerName    = $entry.Name
            Game          = if ($entry.PSObject.Properties['Game'] -and $entry.Game) { $entry.Game } else { 'Palworld' }
            TasksDisabled = @()
            ServiceName   = $null
            ServiceManual = $false
            StopSuccess   = $false
            Message       = $null
        }

        try {
            $resolved = Get-GdSConfigFor -ServerName $entry.Name
            $cfg = $resolved.Config
            $result.TasksDisabled = @(Suspend-GdSAutomationTasksFor -ServerName $entry.Name)

            try {
                if (-not (Test-GdSSandboxConfig -Config $cfg)) {
                    $svcName = Get-GdSServiceNameFor -Config $cfg -ServerName $entry.Name
                    $result.ServiceName = $svcName
                    Set-Service -Name $svcName -StartupType Manual -ErrorAction Stop
                    $result.ServiceManual = $true
                }
            } catch {}

            $stop = Stop-GdSServerFor -ServerName $entry.Name -Graceful:$Graceful -WaitSeconds $WaitSeconds -Message "Tous les serveurs sont deconnectes depuis GDS Jeux."
            $result.StopSuccess = [bool]$stop.Success
            $result.Message = $stop.Message
        } catch {
            $result.Message = $_.Exception.Message
        }

        $results += [PSCustomObject]$result
    }
    Clear-GdSProcessSnapshotCache
    @($results)
}

function Start-GdSServerUpdateFor {
    param([Parameter(Mandatory)][string]$ServerName, [switch]$Validate)
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $cfg = $resolved.Config
    if ((Get-GdSServerStatusFor -ServerName $ServerName).Running) { throw "Arrete le serveur '$ServerName' avant de lancer la mise a jour." }
    if (-not (Test-Path $cfg.SteamCmdPath)) { throw "steamcmd.exe introuvable: $($cfg.SteamCmdPath)" }
    $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
    if (-not $adapter.SteamAppId) { throw "Aucun App ID Steam connu pour '$ServerName'." }

    $logFile = Get-GdSServerDataPathFor -ServerName $ServerName -FileName 'update.log'
    Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId $adapter.SteamAppId -LogFile $logFile -Validate:$Validate
}

# ---------------------------------------------------------------------------
# Actions groupees PAR JEU : le perimetre est fige par $Game des l'entree dans la fonction
# (jamais deduit d'un etat courant/actif qui pourrait changer), donc structurellement incapable
# de toucher un serveur d'un AUTRE jeu - meme logique de securite que Get-GdSServiceNameFor qui
# refuse de deviner un ServiceName plutot que de risquer de piloter le mauvais serveur.
# ---------------------------------------------------------------------------

function Get-GdSServerNamesForGame {
    <# Exclut les profils "fermes" (Closed=true, voir Set-GdSProfileClosed) - un profil ferme
       n'est deja plus demarrable depuis la GUI (bande d'onglets, voir Build-ServerTabs) ; sans ce
       filtre ici, une action groupee (Demarrer/Arreter/Mettre a jour tout) pouvait quand meme le
       demarrer/arreter en arriere-plan malgre le contrat annonce par Set-GdSProfileClosed - bug
       reel trouve en audit (2026-08-30), jamais rencontre manuellement car aucun profil de test
       n'avait encore ete ferme depuis l'ajout du bulk.

       Exclut aussi ExcludeFromBulk=true (ajoute le 2026-09-29) : un profil REEL, individuellement
       demarrable/geable depuis son propre onglet comme n'importe quel autre (contrairement a
       Closed), mais qui ne doit jamais etre touche par une action groupee (Demarrer/Arreter/Mettre
       a jour tout, Deploy-GdSArkShopToAllMaps). Cas d'usage : ArkShopTest - promu 11e serveur
       officiel le 2026-09-18 (Sandbox=false depuis, volontaire, ne pas y toucher - garde son
       service Windows, ses taches planifiees, la detection de conflit de ports), mais son
       config.json ArkShop est justement la SOURCE que "Deployer le shop" copie vers les 10 vraies
       maps : si on ne l'exclut pas explicitement, il finit lui-meme dans la liste des cibles et se
       fait arreter/redemarrer par ce bouton (constate en audit le 2026-09-29 - $mapNames incluait
       "ArkShopTest", qui aurait ete demarre par erreur puisqu'il etait alors deja arrete). #>
    param([Parameter(Mandatory)][string]$Game, [switch]$IncludeSandbox)
    $registry = Get-GdSServersRegistry
    @($registry.Servers | Where-Object {
        $g = if ($_.PSObject.Properties['Game'] -and $_.Game) { $_.Game } else { 'Palworld' }
        $isSandbox = $_.PSObject.Properties['Sandbox'] -and [bool]$_.Sandbox
        $isExcluded = $_.PSObject.Properties['ExcludeFromBulk'] -and [bool]$_.ExcludeFromBulk
        $g -eq $Game -and -not $_.Closed -and -not $isExcluded -and ($IncludeSandbox -or -not $isSandbox)
    } | Select-Object -ExpandProperty Name)
}

function Wait-GdSServersResponsive {
    <# Attend que tous les serveurs nommes repondent (TestResponsive de l'adaptateur), au plus
       -MaxMinutes. Ne renvoie rien : un serveur muet fait seulement durer l'attente jusqu'a la limite. #>
    param([string[]]$Names, [int]$MaxMinutes, [int]$PollSeconds)
    $waiting = @{}
    foreach ($name in $Names) {
        try {
            $resolved = Get-GdSConfigFor -ServerName $name
            $waiting[$name] = [PSCustomObject]@{ Config = $resolved.Config; Adapter = (Get-GdSGameAdapterForEntry -Entry $resolved.Entry) }
        } catch {}
    }
    $poll = [Math]::Max(1, $PollSeconds)
    $maxChecks = [int][Math]::Ceiling(($MaxMinutes * 60) / $poll)
    for ($check = 0; $check -lt $maxChecks -and $waiting.Count -gt 0; $check++) {
        Start-Sleep -Seconds $poll
        foreach ($name in @($waiting.Keys)) {
            $ready = $false
            try { $ready = [bool](& $waiting[$name].Adapter.TestResponsive $waiting[$name].Config) } catch {}
            if ($ready) { $waiting.Remove($name) }
        }
    }
}

function Start-GdSAllServersOfGame {
    <# Demarrage groupe en DEUX VAGUES :
       - vague 1 : les -FirstBatchSize premiers serveurs (5), lances sans attendre entre eux ;
       - attente que toutes les cartes lancees de la vague 1 repondent, au plus -BatchDelayMinutes
         (5 min) pour qu'une carte en panne ne bloque pas le reste (demande utilisateur 2026-11-08) ;
       - vague 2 : tous les autres ;
       - confirmation : verifie (TestResponsive de l'adaptateur) que chaque serveur lance repond,
         pendant au plus -ConfirmMinutes (10 min) apres la derniere vague ; s'arrete des que tous
         repondent. Un serveur non confirme est seulement signale, jamais arrete ni relance.
       Historique (2026-09-25) : 11 cartes ARK lancees d'un coup -> l'anticrash en a tue 8 en plein
       chargement (corrige par AntiCrash.StartupGraceMinutes) ; puis un demarrage UN PAR UN en
       attendant chaque serveur prenait plus de 40 min - refuse par l'utilisateur, remplace par ces
       deux vagues. Emet d'abord un objet par demarrage (Phase='Start', lu en direct par la GUI pour
       la progression), puis un objet par serveur confirme ou non (Phase='Confirm').
       -BatchDelayMinutes 0 et -ConfirmMinutes 0 = tout d'un coup, sans verification. Bloquant : la
       GUI l'appelle dans un Job. #>
    param(
        [Parameter(Mandatory)][string]$Game,
        [string[]]$ServerNames,
        [int]$FirstBatchSize = 5,
        [int]$BatchDelayMinutes = 5,
        [int]$ConfirmMinutes = 10,
        [int]$PollSeconds = 30,
        # Annonce Discord "de retour en ligne" a la fin de la verification (voir
        # Send-GdSBulkOnlineAnnouncement). Explicite pour qu'un appel de test n'envoie jamais rien.
        [switch]$AnnounceOnline
    )
    # -ServerNames : sous-ensemble (ex: "Redemarrer tout" ne relance que ceux bien arretes), limite
    # aux serveurs de CE jeu - jamais un serveur d'un autre jeu.
    $gameNames = @(Get-GdSServerNamesForGame -Game $Game)
    $names = if ($PSBoundParameters.ContainsKey('ServerNames')) { @($gameNames | Where-Object { $_ -in $ServerNames }) } else { $gameNames }
    $started = New-Object System.Collections.Generic.List[string]
    $firstWave = New-Object System.Collections.Generic.List[string]
    $launched = 0
    foreach ($name in $names) {
        # Deja en marche (ex: GdS relance pendant un demarrage groupe) : pas un echec, pas une place
        # dans la vague - seulement verifie avec les autres.
        if ((Get-GdSServerStatusFor -ServerName $name).Running) {
            [PSCustomObject]@{ Phase = 'Start'; ServerName = $name; Success = $true; Message = 'Deja en marche.' }
            $started.Add($name)
            continue
        }
        if ($launched -eq $FirstBatchSize -and $BatchDelayMinutes -gt 0) {
            Wait-GdSServersResponsive -Names $firstWave.ToArray() -MaxMinutes $BatchDelayMinutes -PollSeconds $PollSeconds
        }
        $launched++
        $result = Start-GdSServerFor -ServerName $name
        $result | Add-Member -NotePropertyName Phase -NotePropertyValue 'Start' -Force
        $result
        if ($result.Success) {
            $started.Add($name)
            if ($launched -le $FirstBatchSize) { $firstWave.Add($name) }
        }
    }
    if ($ConfirmMinutes -le 0 -or $started.Count -eq 0) { return }

    $pending = @{}
    foreach ($name in $started) {
        $resolved = Get-GdSConfigFor -ServerName $name
        $pending[$name] = [PSCustomObject]@{ Config = $resolved.Config; Adapter = (Get-GdSGameAdapterForEntry -Entry $resolved.Entry) }
    }
    $confirmedAt = @{}
    $poll = [Math]::Max(1, $PollSeconds)
    $maxChecks = [int][Math]::Ceiling(($ConfirmMinutes * 60) / $poll)
    for ($check = 0; $check -lt $maxChecks -and $confirmedAt.Count -lt $pending.Count; $check++) {
        Start-Sleep -Seconds $poll
        foreach ($name in @($pending.Keys)) {
            if ($confirmedAt.ContainsKey($name)) { continue }
            $ready = $false
            try { $ready = [bool](& $pending[$name].Adapter.TestResponsive $pending[$name].Config) } catch {}
            if ($ready) { $confirmedAt[$name] = [int][Math]::Round(($check + 1) * $poll / 60.0) }
        }
    }
    foreach ($name in $started) {
        $ok = $confirmedAt.ContainsKey($name)
        [PSCustomObject]@{
            Phase      = 'Confirm'
            ServerName = $name
            Ready      = $ok
            Message    = if ($ok) { "repond (~$($confirmedAt[$name]) min apres la fin du lancement)" } else { "ne repond pas encore apres $ConfirmMinutes min - a surveiller" }
        }
    }
    if ($AnnounceOnline) {
        $onlineNames = @($started | Where-Object { $confirmedAt.ContainsKey($_) })
        try { Send-GdSBulkOnlineAnnouncement -Game $Game -OnlineNames $onlineNames -TotalCount $started.Count } catch {}
    }
}

function Send-GdSBulkOnlineAnnouncement {
    <# Webhook Discord a la fin d'un demarrage/redemarrage groupe (demande utilisateur 2026-09-25).
       ARK : UN seul message sur le webhook du cluster (ark-cluster-discord.json), meme texte et
       meme image que l'annonce quotidienne Invoke-ArkClusterStatus.ps1, sans nommer de serveur.
       Autres jeux : le message "en ligne" habituel sur le webhook de chaque serveur confirme.
       Rien n'est envoye si aucun serveur ne repond. Best-effort, jamais bloquant. #>
    param(
        [Parameter(Mandatory)][string]$Game,
        [string[]]$OnlineNames = @(),
        [Parameter(Mandatory)][int]$TotalCount
    )
    $online = @($OnlineNames | Where-Object { $_ })
    if ($online.Count -eq 0) { return }
    if ($Game -eq 'ArkAscended') {
        $clusterCfg = Get-GdSArkClusterDiscordConfig
        $image = if ($clusterCfg) { $clusterCfg.OnlineImagePath } else { $null }
        $announcement = Get-GdSArkClusterOnlineAnnouncement -OnlineNames $online -TotalCount $TotalCount -ImagePath $image
        Send-GdSArkClusterDiscordMessage -Kind Online -Message $announcement.Message -ImagePath $announcement.ImagePath
        return
    }
    foreach ($name in $online) {
        try {
            $cfg = (Get-GdSConfigFor -ServerName $name).Config
            Send-GdSDiscordMessage -Kind Online -Message 'Le serveur est de retour en ligne !' -ImagePath $cfg.Discord.OnlineImagePath -ServerName $name
        } catch {}
    }
}

function Invoke-GdSBulkStopRestart {
    <# Execution d'un arret/redemarrage groupe arrive a echeance (appele dans un Job par la GUI,
       voir Step-BulkPendingStops) - avant, les arrets gracieux tournaient un par un sur le thread
       de la fenetre (GdS fige plusieurs minutes) et les redemarrages partaient tous d'un coup.
       1. Annonce + arret gracieux de tous les serveurs vises, EN PARALLELE (un Job chacun).
       2. Redemarrage des serveurs -RestartNames bien arretes, en deux vagues + confirmation
          (Start-GdSAllServersOfGame).
       Emet Phase='Stop' par serveur arrete, puis les objets Start/Confirm du redemarrage. #>
    param(
        [Parameter(Mandatory)][string]$Game,
        [string[]]$StopNames = @(),
        [string[]]$RestartNames = @()
    )
    $gameNames = @(Get-GdSServerNamesForGame -Game $Game)
    $targets = @(@($StopNames) + @($RestartNames) | Where-Object { $_ -and $_ -in $gameNames } | Select-Object -Unique)
    $stopped = New-Object System.Collections.Generic.List[string]
    foreach ($o in @(Stop-GdSServersParallel -Names $targets -RestartNames $RestartNames)) {
        $o
        if ($o.Success) { $stopped.Add([string]$o.ServerName) }
    }
    $toRestart = @($RestartNames | Where-Object { $_ -in $stopped })
    if ($toRestart.Count -gt 0) { Start-GdSAllServersOfGame -Game $Game -ServerNames $toRestart -AnnounceOnline }
}

function Invoke-GdSSingleStopRestart {
    <# Execution d'un arret/redemarrage INDIVIDUEL arrive a echeance (appele dans un Job par la GUI, voir
       Step-PalPendingAction) : annonce "en cours", arret gracieux puis, pour un redemarrage, relance. Un
       arret gracieux ARK dure reellement 15 a 65 s (sauvegarde du monde puis sortie) : execute sur le
       thread de la fenetre, il la figeait pendant tout ce temps (barre d'activite comprise, qui ne peut
       pas s'animer quand le thread est bloque). Renvoie UN objet { ServerName, Action, Success, Message }. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][ValidateSet('Stop', 'Restart')][string]$Action
    )
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    $noun = Get-GdSActionNoun $Action
    # Annonce (jeu + Discord) : meilleur effort, un echec d'annonce n'empeche jamais l'arret.
    try {
        Send-GdSAnnouncement -Kind Restart -Message "$noun du serveur en cours..." -ImagePath $cfg.Discord.MaintenanceImagePath -ServerName $ServerName
    } catch { $null = $_ }
    $r = Stop-GdSServerFor -ServerName $ServerName -Graceful -WaitSeconds (Get-GdSGracefulShutdownSeconds -Config $cfg)
    if ($r.Success -and $Action -eq 'Restart') {
        Start-Sleep -Seconds 3
        $r = Start-GdSServerFor -ServerName $ServerName
    }
    [PSCustomObject]@{ ServerName = $ServerName; Action = $Action; Success = [bool]$r.Success; Message = [string]$r.Message }
}

function Send-GdSAnnouncementToServers {
    <# Meme annonce (jeu + Discord) sur PLUSIEURS serveurs, un par un, meilleur effort (un serveur qui ne
       repond pas n'empeche pas les suivants). Appele dans un Job par la GUI (arret/redemarrage groupe) :
       envoyees sur le thread de la fenetre, ces annonces la figeaient au clic (RCON + webhook par serveur,
       jusqu'a plusieurs secondes de delai par serveur qui ne repond pas). Renvoie un objet par serveur. #>
    param(
        [Parameter(Mandatory)][string[]]$Names,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Backup', 'Restart', 'Online', 'Cheat', 'Test', 'General')]
        [string]$Kind = 'Restart'
    )
    foreach ($name in @($Names)) {
        try {
            Send-GdSAnnouncement -Kind $Kind -Message $Message -ServerName $name
            [PSCustomObject]@{ ServerName = $name; Success = $true; Message = '' }
        } catch {
            [PSCustomObject]@{ ServerName = $name; Success = $false; Message = $_.Exception.Message }
        }
    }
}

function Stop-GdSServersParallel {
    <# Annonce + arret gracieux de plusieurs serveurs EN MEME TEMPS (un Job chacun, 15 min max).
       Renvoie un objet Phase='Stop' par serveur. #>
    param([string[]]$Names = @(), [string[]]$RestartNames = @())
    $modulePath = Join-Path $PSScriptRoot 'GdSJeuxCore.psm1'
    $jobs = foreach ($name in $Names) {
        $isRestart = $name -in $RestartNames
        Start-Job -ScriptBlock {
            param($ModulePath, $Name, [bool]$IsRestart)
            Import-Module $ModulePath -Force -DisableNameChecking
            $cfg = (Get-GdSConfigFor -ServerName $Name).Config
            $verbMsg = if ($IsRestart) { 'Redemarrage du serveur en cours...' } else { 'Arret du serveur en cours...' }
            try { Send-GdSAnnouncement -Kind Restart -Message $verbMsg -ImagePath $cfg.Discord.MaintenanceImagePath -ServerName $Name } catch {}
            $r = Stop-GdSServerFor -ServerName $Name -Graceful -WaitSeconds (Get-GdSGracefulShutdownSeconds -Config $cfg)
            [PSCustomObject]@{ Phase = 'Stop'; ServerName = $Name; Success = [bool]$r.Success; Message = [string]$r.Message }
        } -ArgumentList $modulePath, $name, $isRestart -Name $name
    }
    foreach ($j in @($jobs)) {
        Wait-Job -Job $j -Timeout 900 | Out-Null
        $out = @(Receive-Job -Job $j -ErrorAction SilentlyContinue | Where-Object { $_.Phase -eq 'Stop' })
        $jobName = $j.Name
        Remove-Job -Job $j -Force
        if ($out.Count -eq 0) {
            [PSCustomObject]@{ Phase = 'Stop'; ServerName = $jobName; Success = $false; Message = "Arret sans reponse apres 15 min." }
        }
        foreach ($o in $out) {
            [PSCustomObject]@{ Phase = 'Stop'; ServerName = [string]$o.ServerName; Success = [bool]$o.Success; Message = [string]$o.Message }
        }
    }
}

function Stop-GdSAllServersOfGame {
    <# -Graceful/-WaitSeconds/-Message propages tels quels a Stop-GdSServerFor pour chaque
       serveur du jeu - voir Stop-GdSServerFor. Arret immediat (pas de "regles normales" de
       preavis aux joueurs) : c'est le "Step-BulkPendingStops" cote GUI (GdSJeux.ps1) qui gere le
       preavis/delai avant d'appeler ceci, exactement comme Step-PalPendingAction le fait pour un
       arret individuel. #>
    param(
        [Parameter(Mandatory)][string]$Game,
        [switch]$Graceful,
        [int]$WaitSeconds = 30,
        [string]$Message = "Le serveur va s'arreter pour maintenance."
    )
    Get-GdSServerNamesForGame -Game $Game | ForEach-Object { Stop-GdSServerFor -ServerName $_ -Graceful:$Graceful -WaitSeconds $WaitSeconds -Message $Message }
}

function Get-GdSArkShopConfigPath {
    <# Chemin du config.json d'ArkShop (plugin AsaApi) - identique pour ArkShopTest et les vraies
       maps, deja verifie/utilise par un agent web externe (arkshop-sync-to-map). #>
    param([Parameter(Mandatory)][string]$ServerDir)
    Join-Path $ServerDir 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop\config.json'
}

function Backup-GdSArkShopConfig {
    <# Meme convention que arkShopWrite.js (agent web externe) : copie horodatee dans un
       sous-dossier config-backups a cote du fichier, avant toute modification. #>
    param([Parameter(Mandatory)][string]$ConfigPath)
    $dir = Join-Path (Split-Path -Parent $ConfigPath) 'config-backups'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyy-MM-ddTHH-mm-ss-fff'
    $backupPath = Join-Path $dir "config-$stamp.json"
    Copy-Item -LiteralPath $ConfigPath -Destination $backupPath -Force
    $backupPath
}

function Sync-GdSArkShopToMap {
    <# Copie l'INTEGRALITE du config.json source (ArkShopTest) vers le config.json cible (une vraie
       map) - remplacement complet du fichier, pas une fusion champ par champ.

       Perimetre etendu le 2026-09-29 : la decision initiale du 2026-09-14 etait "copier UNIQUEMENT
       ShopItems", puis elargie le meme jour a Kits et aux points par temps de jeu (General.
       TimedPointsReward.Groups) au fur et a mesure que le site (site web externe) rendait ces champs
       editables - chaque elargissement demandait de se rappeler de mettre cette fonction a jour.
       Verification empirique le 2026-09-29 sur les 10 maps : Mysql, General (hors
       TimedPointsReward), SellItems et Messages sont DEJA identiques entre ArkShopTest et chaque
       map (seule difference vue: "30" vs "30.0" pour ShopDisplayTime, un artefact de serialisation
       JSON sans consequence, meme valeur). Rien n'est donc reellement propre a une map dans ce
       fichier - un remplacement complet est sur, plus simple, et n'oublie plus jamais un futur
       champ rendu editable depuis le site.

       Copie le texte brut du fichier source tel quel (pas de parse/reserialise JSON), pour un
       resultat identique octet pour octet au fichier ArkShopTest (evite tout risque de
       reformatage). Sauvegarde la cible avant d'ecrire (voir Backup-GdSArkShopConfig), ecriture
       atomique (temp + rename). #>
    param(
        [Parameter(Mandatory)][string]$SourceConfigPath,
        [Parameter(Mandatory)][string]$TargetConfigPath
    )
    if (-not (Test-Path -LiteralPath $SourceConfigPath)) { throw "config.json ArkShopTest introuvable: $SourceConfigPath" }
    if (-not (Test-Path -LiteralPath $TargetConfigPath)) { throw "config.json introuvable pour cette map: $TargetConfigPath" }

    $sourceRaw = Get-Content -LiteralPath $SourceConfigPath -Raw
    $sourceRaw | ConvertFrom-Json | Out-Null   # valide avant d'ecrire quoi que ce soit

    Backup-GdSArkShopConfig -ConfigPath $TargetConfigPath | Out-Null

    $tmpPath = "$TargetConfigPath.tmp"
    Set-Content -LiteralPath $tmpPath -Value $sourceRaw -Encoding utf8 -NoNewline
    Move-Item -LiteralPath $tmpPath -Destination $TargetConfigPath -Force
}

function Deploy-GdSArkShopToAllMaps {
    <#
      Deploie le catalogue de la boutique (ArkShopTest, jamais modifie ici) - l'integralite du
      config.json (voir Sync-GdSArkShopToMap) - sur les 10 vraies maps ARK de prod
      (Get-GdSServerNamesForGame exclut deja ArkShopTest via ExcludeFromBulk=true, tout profil
      Sandbox=true, et tout profil Closed) :
        1) Suspend les automatismes (AntiCrash/redemarrage programme) de chaque map avant de
           l'arreter - sinon un AntiCrash pourrait la redemarrer pendant l'operation. Arrete les
           maps une a une (Stop-GdSServerFor -Graceful, qui attend confirmation reelle de l'arret).
           Des qu'UNE map echoue a s'arreter dans le delai, on arrete la boucle et on ANNULE TOUT :
           les maps deja arretees par cette operation sont relancees, AUCUN config.json n'est
           touche - comportement explicitement demande par l'utilisateur (2026-09-14), la situation
           la plus sure plutot qu'un deploiement partiel.
        2) Seulement si les 10 maps sont confirmees arretees : copie le config.json d'ArkShopTest
           vers chacune (voir Sync-GdSArkShopToMap), en continuant meme si UNE copie echoue (rapporte
           dans le resultat, mais ne bloque pas les autres - contrairement a l'arret, un echec de
           copie n'a pas besoin d'annuler tout le lot puisque chaque fichier est independant).
        3) Redemarre les 10 maps (que la copie ait reussi ou non partout - ne jamais laisser une
           map de prod arretee suite a cette operation). Start-GdSServerFor reactive deja
           automatiquement les automatismes suspendus a l'etape 1.
      Renvoie un objet {Success, Message, Servers} - Servers est le detail par map (StopSuccess,
      SyncSuccess, StartSuccess, Message).
    #>
    param(
        [int]$StopWaitSeconds = 60,
        [string]$StopMessage = "Mise a jour de la boutique en cours - le serveur va redemarrer dans quelques minutes."
    )

    $mapNames = @(Get-GdSServerNamesForGame -Game 'ArkAscended')
    if ($mapNames.Count -eq 0) { throw "Aucune map ARK de production trouvee." }

    $testEntry = (Get-GdSServersRegistry).Servers | Where-Object { $_.Name -eq 'ArkShopTest' } | Select-Object -First 1
    if (-not $testEntry) { throw "Profil 'ArkShopTest' introuvable - impossible de trouver la source de la boutique." }
    $testCfg = (Get-GdSConfigFor -ServerName 'ArkShopTest').Config
    $sourceConfigPath = Get-GdSArkShopConfigPath -ServerDir $testCfg.ServerDir
    if (-not (Test-Path -LiteralPath $sourceConfigPath)) { throw "config.json ArkShop introuvable sur ArkShopTest: $sourceConfigPath" }

    $results = [ordered]@{}
    foreach ($name in $mapNames) {
        $results[$name] = [PSCustomObject]@{ ServerName = $name; StopSuccess = $false; SyncSuccess = $false; StartSuccess = $false; Message = $null }
    }

    # Phase 1 : arret de toutes les maps, une a la fois - s'arrete au premier echec.
    $stopped = @()
    foreach ($name in $mapNames) {
        Suspend-GdSAutomationTasksFor -ServerName $name | Out-Null
        $stop = Stop-GdSServerFor -ServerName $name -Graceful -WaitSeconds $StopWaitSeconds -Message $StopMessage
        $results[$name].StopSuccess = [bool]$stop.Success
        $results[$name].Message = $stop.Message
        if ($stop.Success) { $stopped += $name } else { break }
    }

    if ($stopped.Count -ne $mapNames.Count) {
        # Annulation : relance les maps deja arretees par cette operation, ne touche AUCUN fichier.
        foreach ($name in $stopped) {
            $start = Start-GdSServerFor -ServerName $name
            $results[$name].Message = "Arret annule (echec sur une autre map) - relance : $($start.Message)"
        }
        return [PSCustomObject]@{
            Success = $false
            Message = "Echec de l'arret d'au moins une map - operation annulee, aucun fichier de boutique modifie."
            Servers = @($results.Values)
        }
    }

    # Phase 2 : copie ShopItems sur chaque map (toutes deja confirmees arretees).
    foreach ($name in $mapNames) {
        try {
            $resolved = Get-GdSConfigFor -ServerName $name
            $targetConfigPath = Get-GdSArkShopConfigPath -ServerDir $resolved.Config.ServerDir
            Sync-GdSArkShopToMap -SourceConfigPath $sourceConfigPath -TargetConfigPath $targetConfigPath
            $results[$name].SyncSuccess = $true
        } catch {
            $results[$name].SyncSuccess = $false
            $results[$name].Message = "Echec copie config: $($_.Exception.Message)"
        }
    }

    # Phase 3 : redemarrage de toutes les maps, que la copie ait reussi ou non partout.
    foreach ($name in $mapNames) {
        $start = Start-GdSServerFor -ServerName $name
        $results[$name].StartSuccess = [bool]$start.Success
        if (-not $start.Success) { $results[$name].Message = "$($results[$name].Message) | Echec redemarrage: $($start.Message)" }
    }

    $allSynced = -not (@($results.Values) | Where-Object { -not $_.SyncSuccess })
    [PSCustomObject]@{
        Success = $allSynced
        Message = if ($allSynced) { 'Boutique deployee sur les 10 maps.' } else { 'Deploiement termine avec des erreurs - voir le detail par serveur.' }
        Servers = @($results.Values)
    }
}

function Get-GdSSteamLatestBuildCachePath {
    param([Parameter(Mandatory)][string]$AppId)
    Join-Path ([System.IO.Path]::GetTempPath()) "GdSJeux-steam-latest-build-$AppId.json"
}

function Get-GdSSteamLatestBuildCached {
    <# Dernier build public Steam d'une app, LU DEPUIS LE CACHE seulement (jamais de requete reseau
       ici - Refresh-Dashboard l'appelle a chaque tick de 3s). Renvoie $null si jamais verifie.
       Le cache est rempli par Update-GdSSteamLatestBuildCache (lance en Job cote GUI). #>
    param([Parameter(Mandatory)][string]$AppId)
    $path = Get-GdSSteamLatestBuildCachePath -AppId $AppId
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { $null }
}

function Update-GdSSteamLatestBuildCache {
    <# Interroge Steam (SteamCMD app_info_print, anonyme, plusieurs secondes) pour le buildid de la
       branche "public" et l'ecrit dans le cache. Lent - a lancer en Job, jamais sur le thread UI. #>
    param([Parameter(Mandatory)][string]$SteamCmdPath, [Parameter(Mandatory)][string]$AppId)
    if (-not (Test-Path -LiteralPath $SteamCmdPath)) { throw "steamcmd.exe introuvable: $SteamCmdPath" }
    $out = & $SteamCmdPath +login anonymous +app_info_update 1 +app_info_print $AppId +quit 2>&1 | Out-String
    $m = [regex]::Match($out, '"branches"\s*\{\s*"public"\s*\{\s*"buildid"\s*"(\d+)"')
    if (-not $m.Success) { throw "buildid public introuvable dans la reponse SteamCMD pour l'app $AppId." }
    $result = [PSCustomObject]@{ BuildId = $m.Groups[1].Value; CheckedAt = (Get-Date).ToString('o') }
    $result | ConvertTo-Json | Set-Content -LiteralPath (Get-GdSSteamLatestBuildCachePath -AppId $AppId) -Encoding utf8
    $result
}

$script:ArkVersionInfoCache = @{}

function Get-GdSArkVersionInfo {
    <# Infos de version d'un serveur ARK pour l'en-tete du tableau de bord :
       - ServerVersion : ligne "ARK Version: X" du ShooterGame.log (ce que le jeu declare lui-meme,
         numero lisible comme 93.28) - $null si le journal est absent/pas encore ecrit.
       - InstalledBuild : buildid Steam des fichiers installes (steamapps\appmanifest_<app>.acf).
       - LatestBuild : dernier buildid public Steam (cache, voir Update-GdSSteamLatestBuildCache).
       - UpToDate : $true/$false, ou $null tant qu'une des deux valeurs est inconnue.
       Steam ne publie PAS le numero de version lisible (93.28), seulement un buildid - la
       comparaison "a jour" se fait donc sur les buildid. Resultat mis en cache 60 s par serveur
       (appele a chaque tick du minuteur). #>
    param([Parameter(Mandatory)][string]$ServerName)
    $cached = $script:ArkVersionInfoCache[$ServerName]
    if ($cached -and ((Get-Date) - $cached.At).TotalSeconds -lt 60) { return $cached.Info }

    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    $appId = [string]$script:GameAdapters.ArkAscended.SteamAppId

    $installed = $null
    $manifest = Join-Path $cfg.ServerDir "steamapps\appmanifest_$appId.acf"
    if (Test-Path -LiteralPath $manifest) {
        $mm = [regex]::Match((Get-Content -LiteralPath $manifest -Raw), '"buildid"\s+"(\d+)"')
        if ($mm.Success) { $installed = $mm.Groups[1].Value }
    }

    $serverVersion = $null
    $logPath = Join-Path $cfg.ServerDir 'ShooterGame\Saved\Logs\ShooterGame.log'
    if (Test-Path -LiteralPath $logPath) {
        try {
            $fs = [System.IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite')
            $reader = New-Object System.IO.StreamReader($fs)
            try {
                for ($i = 0; $i -lt 400 -and -not $reader.EndOfStream; $i++) {
                    $vm = [regex]::Match($reader.ReadLine(), 'ARK Version:\s*([\d\.]+)')
                    if ($vm.Success) { $serverVersion = $vm.Groups[1].Value; break }
                }
            } finally { $reader.Dispose() }
        } catch {}
    }

    $latest = Get-GdSSteamLatestBuildCached -AppId $appId
    $latestBuild = if ($latest) { [string]$latest.BuildId } else { $null }
    $info = [PSCustomObject]@{
        ServerVersion  = $serverVersion
        InstalledBuild = $installed
        LatestBuild    = $latestBuild
        UpToDate       = if ($installed -and $latestBuild) { $installed -eq $latestBuild } else { $null }
        CheckedAt      = if ($latest) { $latest.CheckedAt } else { $null }
    }
    $script:ArkVersionInfoCache[$ServerName] = @{ At = (Get-Date); Info = $info }
    $info
}

function Update-GdSAllServersOfGame {
    <# Contrairement a Start/Stop-GdSAllServersOfGame (dont les fonctions "For" sous-jacentes ne
       levent jamais d'exception, juste Success=$false dans l'objet retourne),
       Start-GdSServerUpdateFor LEVE une exception si le serveur cible tourne deja (meme contrat
       que Start-GdSServerUpdate, la variante "serveur actif"). Sans ce try/catch, un seul
       serveur du groupe encore en marche faisait avorter TOUT le reste du lot - les serveurs
       suivants dans la liste n'etaient JAMAIS mis a jour, silencieusement du point de vue de
       l'appelant (juste une exception remontee pour le tout premier echec). Bug reel trouve en
       audit (2026-08-30) : la GUI se protege deja par une pre-verification (voir
       BtnBulkUpdate.Add_Click) qui bloque tout le lot si un seul serveur tourne, mais cette
       fonction reste appelable directement (script, futur usage programmatique) et doit rester
       robuste par elle-meme independamment de cette protection GUI. #>
    param([Parameter(Mandatory)][string]$Game, [switch]$Validate)
    foreach ($name in (Get-GdSServerNamesForGame -Game $Game)) {
        try {
            Start-GdSServerUpdateFor -ServerName $name -Validate:$Validate
        } catch {
            [PSCustomObject]@{ ServerName = $name; Success = $false; Message = $_.Exception.Message }
        }
    }
}

function Get-GdSInstalledBuildIdFor {
    <# buildid Steam des fichiers installes d'un profil (steamapps\appmanifest_<app>.acf), $null si inconnu. #>
    param([Parameter(Mandatory)]$Cfg, [Parameter(Mandatory)][string]$AppId)
    $manifest = Join-Path $Cfg.ServerDir "steamapps\appmanifest_$AppId.acf"
    if (-not (Test-Path -LiteralPath $manifest)) { return $null }
    $m = [regex]::Match((Get-Content -LiteralPath $manifest -Raw), '"buildid"\s+"(\d+)"')
    if ($m.Success) { $m.Groups[1].Value } else { $null }
}

function Update-GdSAddonFor {
    <# Met a jour le complement deja installe d'un profil (AsaApi pour ARK, PalDefender pour
       Palworld, Oxide pour Rust). N'installe jamais un complement absent. Renvoie $null s'il n'y a
       rien a mettre a jour pour ce jeu/profil. #>
    param([Parameter(Mandatory)]$Cfg, [Parameter(Mandatory)][string]$Game)
    $name = $null; $installed = $false
    switch ($Game) {
        'ArkAscended' { $name = 'API (AsaApi)'; $installed = Test-GdSAsaApiEnabled -Cfg $Cfg }
        'Palworld'    { $name = 'PalDefender'; $installed = Test-GdSPalDefenderInstalled -Cfg $Cfg }
        'Rust'        { $name = 'Oxide'; $installed = Test-GdSOxideInstalled -Cfg $Cfg }
    }
    if (-not $name -or -not $installed) { return $null }
    try {
        $r = switch ($Game) {
            'ArkAscended' { Install-GdSAsaApiUpdate -Cfg $Cfg }
            'Palworld'    { Install-GdSPalDefenderUpdate -Cfg $Cfg }
            'Rust'        { Install-GdSOxideUpdate -Cfg $Cfg }
        }
        $msg = if ($r.Updated) { "mis a jour vers $($r.Version)" } else { "deja a jour ($($r.Version))" }
        [PSCustomObject]@{ Name = $name; Success = $true; Message = $msg }
    } catch {
        [PSCustomObject]@{ Name = $name; Success = $false; Message = $_.Exception.Message }
    }
}

function Update-GdSAllServersOfGameFull {
    <# "Mettre a jour tout" complet (demande utilisateur 2026-09-25 - avant, seul SteamCMD etait
       lance, l'API n'etait pas mise a jour et les echecs n'etaient visibles que dans update.log) :
       1. complement de chaque serveur (API/PalDefender/Oxide, seulement s'il est deja installe) ;
       2. SteamCMD pour chaque serveur, en ATTENDANT le vrai resultat (code de sortie verifie en
          mode cache partage, update.log sinon) ;
       3. verification finale : build installee de chaque serveur comparee au dernier buildid
          public Steam.
       Synchrone et long (plusieurs minutes) : a lancer dans un Job. Renvoie un objet par serveur.
       Refuse un serveur en marche (meme contrat que Start-GdSServerUpdateFor). #>
    param(
        [Parameter(Mandatory)][string]$Game,
        [string[]]$ServerNames,
        [int]$TimeoutMinutes = 60
    )
    # -ServerNames : sous-ensemble (choisi via Show-GdSServerPickerDialog cote GUI, 2026-09-28),
    # limite aux serveurs de CE jeu - meme contrat que Start-GdSAllServersOfGame.
    $gameNames = @(Get-GdSServerNamesForGame -Game $Game)
    $names = if ($PSBoundParameters.ContainsKey('ServerNames')) { @($gameNames | Where-Object { $_ -in $ServerNames }) } else { $gameNames }
    if ($names.Count -eq 0) { return }

    $items = foreach ($name in $names) {
        $cfg = (Get-GdSConfigFor -ServerName $name).Config
        [PSCustomObject]@{ Name = $name; Cfg = $cfg; Addon = $null; Proc = $null; LogFile = $null; StartError = $null }
    }

    foreach ($it in $items) {
        if ((Get-GdSServerStatusFor -ServerName $it.Name).Running) { $it.StartError = "Serveur en marche - arrete-le avant la mise a jour."; continue }
        $it.Addon = Update-GdSAddonFor -Cfg $it.Cfg -Game $Game
    }

    # Lancement de tous les SteamCMD : en mode cache partage, le mutex du script fait qu'un seul
    # telecharge et que les autres copient ensuite depuis le cache.
    foreach ($it in $items) {
        if ($it.StartError) { continue }
        try {
            $it.LogFile = Get-GdSServerDataPathFor -ServerName $it.Name -FileName 'update.log'
            $it.Proc = Start-GdSServerUpdateFor -ServerName $it.Name
            if ($it.Proc -is [System.Diagnostics.Process]) { $null = $it.Proc.Handle }
        } catch { $it.StartError = $_.Exception.Message }
    }

    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $appId = $null
    $results = foreach ($it in $items) {
        $gameOk = $false; $gameMsg = $it.StartError
        if ($it.Proc) {
            $remainingMs = [int][Math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds)
            if (-not $it.Proc.WaitForExit($remainingMs)) {
                try { $it.Proc.Kill() } catch {}
                $gameMsg = "Interrompu apres $TimeoutMinutes min - voir update.log."
            } else {
                $logText = if ($it.LogFile -and (Test-Path -LiteralPath $it.LogFile)) { Get-Content -LiteralPath $it.LogFile -Raw } else { '' }
                $exit = $null
                try { $exit = $it.Proc.ExitCode } catch {}
                if ($it.Proc.PSObject.Properties['GdSVerifiedUpdate']) {
                    $gameOk = ($exit -eq 0)
                    if (-not $gameOk) {
                        $fail = [regex]::Matches($logText, 'ECHEC:\s*(.+)')
                        $gameMsg = if ($fail.Count -gt 0) { $fail[$fail.Count - 1].Groups[1].Value.Trim() } else { "Echec SteamCMD (code $exit) - voir update.log." }
                    }
                } else {
                    $gameOk = ($logText -match 'Success! App') -and ($logText -notmatch 'Error!')
                    if (-not $gameOk) {
                        $em = [regex]::Match($logText, 'Error!\s*(.+)')
                        $gameMsg = if ($em.Success) { "SteamCMD: Error! $($em.Groups[1].Value.Trim())" } else { "SteamCMD n'a pas confirme le succes - voir update.log." }
                    }
                }
            }
        }
        $adapter = Get-GdSGameAdapterForEntry -Entry ((Get-GdSConfigFor -ServerName $it.Name).Entry)
        $appId = [string]$adapter.SteamAppId
        [PSCustomObject]@{
            ServerName     = $it.Name
            GameSuccess    = $gameOk
            GameMessage    = if ($gameOk) { 'jeu a jour' } else { $gameMsg }
            AddonName      = if ($it.Addon) { $it.Addon.Name } else { $null }
            AddonSuccess   = if ($it.Addon) { $it.Addon.Success } else { $true }
            AddonMessage   = if ($it.Addon) { $it.Addon.Message } else { $null }
            InstalledBuild = Get-GdSInstalledBuildIdFor -Cfg $it.Cfg -AppId $appId
            LatestBuild    = $null
            UpToDate       = $null
            Success        = $gameOk -and (-not $it.Addon -or $it.Addon.Success)
        }
    }
    $results = @($results)
    # Assigne d'abord (retour protege par une virgule unaire), puis emet : un objet par serveur.
    $verified = Get-GdSFullUpdateVerification -Game $Game -Results $results
    if ($Game -eq 'ArkAscended') {
        # Constat seulement : la mise a jour du jeu a reussi, mais l'utilisateur doit savoir avant
        # de redemarrer si l'API bloquera le demarrage.
        $apiRows = @()
        try { $apiRows = @(Get-GdSAsaApiCacheReport -ServerNames $names) } catch {}
        foreach ($r in $verified) {
            $row = $apiRows | Where-Object { $_.ServerName -eq $r.ServerName } | Select-Object -First 1
            $blocked = [bool]($row -and $row.ApiEnabled -and ($row.CachePublished -eq $false))
            $r | Add-Member -NotePropertyName ApiCacheMissing -NotePropertyValue $blocked -Force
        }
    }
    $verified
}

function Get-GdSFullUpdateVerification {
    <# Etape 3 de Update-GdSAllServersOfGameFull, apres que TOUS les SteamCMD sont termines (jamais
       deux SteamCMD en meme temps sur la meme installation) : interroge Steam pour le dernier
       buildid public et le compare a la build installee de chaque serveur. #>
    param([Parameter(Mandatory)][string]$Game, [Parameter(Mandatory)]$Results)
    $first = (Get-GdSConfigFor -ServerName $Results[0].ServerName)
    $cfg = $first.Config
    $appId = [string](Get-GdSGameAdapterForEntry -Entry $first.Entry).SteamAppId
    $latest = $null
    try {
        if (-not ($cfg.PSObject.Properties['SteamUsername'] -and $cfg.SteamUsername)) {
            $latest = [string](Update-GdSSteamLatestBuildCache -SteamCmdPath $cfg.SteamCmdPath -AppId $appId).BuildId
        }
    } catch { $latest = $null }
    foreach ($r in $Results) {
        $r.LatestBuild = $latest
        $r.UpToDate = if ($latest -and $r.InstalledBuild) { $r.InstalledBuild -eq $latest } else { $null }
        if ($r.UpToDate -eq $false) {
            $r.Success = $false
            if ($r.GameSuccess) { $r.GameSuccess = $false; $r.GameMessage = "build installee $($r.InstalledBuild), Steam publie $latest" }
        }
    }
    , $Results
}

# ---------------------------------------------------------------------------
# Parsing du PalWorldSettings.ini (ligne OptionSettings=(...))
# ---------------------------------------------------------------------------

function Split-PalOptionSettings {
    param([Parameter(Mandatory)][string]$Inner)
    $parts = New-Object System.Collections.Generic.List[string]
    $depth = 0
    $inQuotes = $false
    $current = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Inner.Length; $i++) {
        $c = $Inner[$i]
        if ($c -eq '"') { $inQuotes = -not $inQuotes }
        if (-not $inQuotes) {
            if ($c -eq '(') { $depth++ }
            elseif ($c -eq ')') { $depth-- }
        }
        if ($c -eq ',' -and $depth -eq 0 -and -not $inQuotes) {
            $parts.Add($current.ToString())
            [void]$current.Clear()
        } else {
            [void]$current.Append($c)
        }
    }
    if ($current.Length -gt 0) { $parts.Add($current.ToString()) }
    return $parts
}

function ConvertFrom-PalOptionSettings {
    param([Parameter(Mandatory)][string]$Line)

    $trimmed = $Line.Trim()
    if ($trimmed -notmatch '^OptionSettings=\((.*)\)\s*$') {
        throw "Format inattendu pour la ligne OptionSettings."
    }
    $inner = $Matches[1]
    $pairs = Split-PalOptionSettings -Inner $inner

    $result = [ordered]@{}
    foreach ($pair in $pairs) {
        $eq = $pair.IndexOf('=')
        if ($eq -lt 0) { continue }
        $key = $pair.Substring(0, $eq).Trim()
        $rawValue = $pair.Substring($eq + 1).Trim()
        $isQuoted = $rawValue.StartsWith('"') -and $rawValue.EndsWith('"')
        $value = $rawValue
        if ($isQuoted) { $value = $rawValue.Substring(1, [Math]::Max(0, $rawValue.Length - 2)) }
        $result[$key] = [PSCustomObject]@{
            Value  = $value
            Quoted = $isQuoted
            Raw    = $rawValue
        }
    }
    return $result
}

function ConvertTo-PalOptionSettings {
    param([Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Fields)

    $parts = foreach ($key in $Fields.Keys) {
        $f = $Fields[$key]
        if ($f.Quoted) { "$key=`"$($f.Value)`"" }
        else { "$key=$($f.Value)" }
    }
    'OptionSettings=(' + ($parts -join ', ') + ')'
}

function Get-GdSRotatedFileBackups {
    param([Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Parent $Path
    $leaf = Split-Path -Leaf $Path
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match ('^' + [regex]::Escape($leaf) + '\.bak_\d{8}_\d{6}$') } |
        Sort-Object LastWriteTime, Name -Descending)
}

function Remove-GdSRotatedFileBackups {
    <#
      Garde les N plus recentes sauvegardes horodatees d'un fichier (file.ini.bak_yyyyMMdd_HHmmss)
      et supprime les plus anciennes. Deux copies suffisent pour revenir en arriere meme apres une
      sauvegarde ratee; evite l'accumulation de 4+ .bak par fichier dans les dossiers serveur.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateRange(1,99)][int]$KeepLatest = 2
    )
    $backups = @(Get-GdSRotatedFileBackups -Path $Path)
    if ($backups.Count -le $KeepLatest) { return @() }

    $removed = New-Object System.Collections.Generic.List[object]
    foreach ($backup in ($backups | Select-Object -Skip $KeepLatest)) {
        Remove-Item -LiteralPath $backup.FullName -Force
        $removed.Add($backup)
    }
    $removed.ToArray()
}

function Get-PalWorldSettingsPath {
    (Get-GdSConfig).SettingsIniPath
}

function Get-PalWorldSettingsRawLine {
    $path = Get-PalWorldSettingsPath
    $content = Get-Content -LiteralPath $path -Raw
    if ($content -notmatch '(?m)^OptionSettings=\(.*\)\s*$') {
        throw "Ligne OptionSettings introuvable dans $path"
    }
    $Matches[0].TrimEnd("`r","`n")
}

function Set-PalWorldSettingsRawLine {
    param([Parameter(Mandatory)][string]$Line)

    # valide le format avant d'ecrire quoi que ce soit
    ConvertFrom-PalOptionSettings -Line $Line | Out-Null

    $path = Get-PalWorldSettingsPath
    $content = Get-Content -LiteralPath $path -Raw
    if ($content -notmatch '(?m)^OptionSettings=\(.*\)\s*$') {
        throw "Ligne OptionSettings introuvable dans $path"
    }
    $originalLine = $Matches[0]

    $backupPath = "$path.bak_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Copy-Item -LiteralPath $path -Destination $backupPath -Force
    Remove-GdSRotatedFileBackups -Path $path -KeepLatest 2

    $newContent = $content.Replace($originalLine, $Line.TrimEnd("`r","`n"))
    Set-Content -LiteralPath $path -Value $newContent -Encoding UTF8 -NoNewline

    [PSCustomObject]@{ Success = $true; BackupPath = $backupPath }
}

function Initialize-GdSPalWorldSettingsIni {
    <# Palworld ne livre pas PalWorldSettings.ini : SteamCMD installe seulement
       DefaultPalWorldSettings.ini a la racine du serveur (methode officielle : le copier).
       Si le .ini attendu manque et que le modele existe, le copie a sa place. Ne remplace JAMAIS
       un .ini existant. Renvoie $true si PalWorldSettings.ini existe apres l'appel. #>
    #  Le jeu cree aussi un PalWorldSettings.ini VIDE (sans ligne OptionSettings) a son premier
    #  lancement s'il n'en trouve pas : ce fichier ne contient aucun reglage, il est remplace par
    #  le modele (copie .bak_ gardee). Un .ini qui a deja sa ligne OptionSettings n'est jamais touche.
    #  Renvoie $true si PalWorldSettings.ini est utilisable (ligne OptionSettings presente).
    param([Parameter(Mandatory)]$Cfg)
    $path = if ($Cfg.PSObject.Properties['SettingsIniPath']) { [string]$Cfg.SettingsIniPath } else { '' }
    if (-not $path) { return $false }
    $hasOptions = {
        param($p)
        if (-not (Test-Path -LiteralPath $p)) { return $false }
        $c = Get-Content -LiteralPath $p -Raw
        return ([bool]$c -and $c -match '(?m)^OptionSettings=')
    }
    if (& $hasOptions $path) { return $true }
    $serverDir = if ($Cfg.PSObject.Properties['ServerDir']) { [string]$Cfg.ServerDir } else { '' }
    if (-not $serverDir) { return $false }
    $template = Join-Path $serverDir 'DefaultPalWorldSettings.ini'
    if (-not (& $hasOptions $template)) { return $false }
    if (Test-Path -LiteralPath $path) {
        Copy-Item -LiteralPath $path -Destination ("$path.bak_" + (Get-Date -Format 'yyyyMMdd_HHmmss')) -Force
    } else {
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    }
    Copy-Item -LiteralPath $template -Destination $path -Force
    return (& $hasOptions $path)
}

function Get-PalWorldSettings {
    <# -Path optionnel (defaut : PalWorldSettings.ini du serveur ACTIF, comportement inchange
       pour tous les appelants existants) - permet de lire le .ini d'un AUTRE profil sans y
       basculer, utilise par Get-PalServerStartArguments pour rester "For"-safe (voir
       Start-GdSServerFor/GameAdapters.Palworld.GetStartCommand). #>
    param([string]$Path = (Get-PalWorldSettingsPath))
    $path = $Path
    if (-not (Test-Path $path)) { throw "PalWorldSettings.ini introuvable: $path" }
    $line = Get-Content -LiteralPath $path -Raw | Where-Object { $_ } |
        Select-String -Pattern '^OptionSettings=' | Select-Object -First 1
    if (-not $line) {
        $content = Get-Content -LiteralPath $path -Raw
        if ($content -match '(?m)^OptionSettings=.*$') { $line = $Matches[0] }
    } else {
        $line = $line.Line
    }
    if (-not $line) { throw "Ligne OptionSettings introuvable dans $path" }
    ConvertFrom-PalOptionSettings -Line $line
}

function Set-PalWorldSettingsValues {
    <#
      $Values : hashtable Key -> @{ Value = <string>; Quoted = <bool> }
      Seules les cles fournies sont modifiees ; le reste du fichier est preserve tel quel.
      Une copie de sauvegarde de l'ini est creee avant ecriture.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Values,
        [string]$Path = (Get-PalWorldSettingsPath)
    )

    $path = $Path
    if (-not (Test-Path $path)) { throw "PalWorldSettings.ini introuvable: $path" }

    $content = Get-Content -LiteralPath $path -Raw
    if ($content -notmatch '(?m)^OptionSettings=\(.*\)\s*$') {
        throw "Impossible de localiser la ligne OptionSettings dans le fichier."
    }
    $originalLine = $Matches[0]
    $fields = ConvertFrom-PalOptionSettings -Line $originalLine

    foreach ($key in $Values.Keys) {
        $v = $Values[$key]
        if (-not $fields.Contains($key)) {
            $fields[$key] = [PSCustomObject]@{ Value = [string]$v.Value; Quoted = [bool]$v.Quoted; Raw = '' }
        } else {
            $fields[$key].Value = [string]$v.Value
            $fields[$key].Quoted = [bool]$v.Quoted
        }
    }

    $newLine = ConvertTo-PalOptionSettings -Fields $fields

    $backupPath = "$path.bak_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Copy-Item -LiteralPath $path -Destination $backupPath -Force
    Remove-GdSRotatedFileBackups -Path $path -KeepLatest 2

    $newContent = $content.Replace($originalLine, $newLine)
    Set-Content -LiteralPath $path -Value $newContent -Encoding UTF8 -NoNewline

    [PSCustomObject]@{ Success = $true; BackupPath = $backupPath }
}

# ---------------------------------------------------------------------------
# IP publique (necessaire pour les joueurs hors reseau local quand le serveur
# est derriere un routeur/NAT avec IP dynamique)
# ---------------------------------------------------------------------------

function Get-GdSDetectedPublicIP {
    <#
      Detecte l'IP publique actuelle de la machine via un service HTTP externe.
      Plusieurs fournisseurs en repli si le premier ne repond pas. Retourne $null
      si aucun n'a pu etre joint (ex. pas d'acces internet a ce moment).
    #>
    $providers = @('https://api.ipify.org', 'https://ifconfig.me/ip', 'https://icanhazip.com')
    foreach ($url in $providers) {
        try {
            $ip = (Invoke-RestMethod -Uri $url -TimeoutSec 5).ToString().Trim()
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { return $ip }
        } catch {
            # fournisseur suivant
        }
    }
    return $null
}

function Update-GdSPublicIP {
    <#
      Compare l'IP publique detectee a celle enregistree dans PalWorldSettings.ini (champ
      PublicIP) et la met a jour si elle a change. Sans ce champ correctement renseigne
      derriere un routeur/NAT, les joueurs hors du reseau local ne peuvent pas se connecter
      meme si les ports sont ouverts. Un changement ne prend effet qu'au prochain
      demarrage/redemarrage du serveur (le jeu ne relit pas l'ini a chaud).
    #>
    $result = [PSCustomObject]@{ Success = $false; Changed = $false; OldIP = $null; NewIP = $null; Message = '' }

    # Get-PalWorldSettings/Set-PalWorldSettingsValues plus bas ne savent lire/ecrire QUE
    # PalWorldSettings.ini - sur un profil ARK (pas de ce fichier), l'appel echouait avec une
    # erreur "PalWorldSettings.ini introuvable" confuse, apres avoir deja depense jusqu'a 15s sur
    # 3 fournisseurs HTTP externes pour rien (voir Get-GdSDetectedPublicIP). Coupe court avant
    # meme la detection reseau. La case correspondante est maintenant masquee dans la GUI pour
    # tout profil non-Palworld (voir PublicIPSection), ceci est la garde cote donnees (config.json
    # edite a la main, ou profil cree avant ce correctif).
    if ((Get-GdSActiveGameName) -ne 'Palworld') {
        $result.Message = "IP publique automatique non disponible pour ce jeu (ecrit dans PalWorldSettings.ini, propre a Palworld)."
        return $result
    }

    $detected = Get-GdSDetectedPublicIP
    if (-not $detected) {
        $result.Message = "Impossible de detecter l'IP publique (aucun service n'a repondu)."
        return $result
    }
    $result.NewIP = $detected

    $settings = Get-PalWorldSettings
    $current = if ($settings.Contains('PublicIP')) { $settings['PublicIP'].Value } else { '' }
    $result.OldIP = $current

    if ($current -eq $detected) {
        $result.Success = $true
        $result.Message = "IP publique inchangee ($detected)."
        return $result
    }

    Set-PalWorldSettingsValues -Values @{ PublicIP = @{ Value = $detected; Quoted = $true } } | Out-Null
    $result.Success = $true
    $result.Changed = $true
    $oldLabel = if ([string]::IsNullOrWhiteSpace($current)) { '(vide)' } else { $current }
    $result.Message = "IP publique mise a jour : $oldLabel -> $detected (effective au prochain demarrage)."
    $cfg = Get-GdSConfig
    if ($cfg.PublicIP -and $cfg.PublicIP.NotifyDiscord) {
        Send-GdSDiscordMessage -Kind Restart -Message "IP publique du serveur mise a jour : $oldLabel -> $detected.`nElle sera appliquee au prochain demarrage/redemarrage du serveur."
    }
    return $result
}

# ---------------------------------------------------------------------------
# Mods
# ---------------------------------------------------------------------------

function Get-PalModSettings {
    $cfg = Get-GdSConfig
    $path = $cfg.ModSettingsIniPath
    $result = [ordered]@{ bGlobalEnableMod = 'False'; WorkshopRootDir = ''; ConfigVersion = '1.0' }
    if (Test-Path $path) {
        foreach ($line in Get-Content -LiteralPath $path) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*)\s*$') {
                $result[$Matches[1]] = $Matches[2]
            }
        }
    }
    $result
}

function Set-PalModSettings {
    param(
        [Parameter(Mandatory)][bool]$Enabled,
        [string]$WorkshopRootDir = ''
    )
    $cfg = Get-GdSConfig
    $path = $cfg.ModSettingsIniPath
    $lines = @(
        '[PalModSettings]',
        "bGlobalEnableMod=$([string]$Enabled)",
        "WorkshopRootDir=$WorkshopRootDir",
        'ConfigVersion=1.0'
    )
    Set-Content -LiteralPath $path -Value $lines -Encoding UTF8
}

function Get-PalModsFolderItems {
    $cfg = Get-GdSConfig
    if (-not (Test-Path $cfg.ModsDir)) { return @() }
    Get-ChildItem -LiteralPath $cfg.ModsDir -Force | ForEach-Object {
        [PSCustomObject]@{
            Name         = $_.Name
            IsFolder     = $_.PSIsContainer
            SizeKB       = if ($_.PSIsContainer) { [math]::Round(((Get-ChildItem $_.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1KB),1) } else { [math]::Round($_.Length / 1KB,1) }
            LastModified = $_.LastWriteTime
            FullName     = $_.FullName
        }
    }
}

# ---------------------------------------------------------------------------
# Liste des bannis
# ---------------------------------------------------------------------------

function Get-PalBanListPath {
    param($Cfg = (Get-GdSConfig))
    Join-Path $Cfg.ServerDir 'Pal\Saved\SaveGames\banlist.txt'
}

function Get-PalBanList {
    <#
      banlist.txt : une entree par ligne, "Nom,PlayerId" (nom parfois vide). PlayerId est
      l'identifiant hexadecimal interne au jeu (le meme que "playerId" renvoye par l'API
      /players), pas le SteamID64 - c'est aussi ce que l'API unban attend en pratique
      puisque c'est ce que le serveur a lui-meme enregistre dans ce fichier.
      -Cfg optionnel (defaut: profil actif) - permet a l'adaptateur Palworld de le proposer
      pour un cfg CIBLE explicite (voir GetBanList dans la table d'adaptateur), meme principe
      que le reste des fonctions Palworld qui ne doivent jamais deviner "le profil actif".
    #>
    param($Cfg = (Get-GdSConfig))
    $path = Get-PalBanListPath -Cfg $Cfg
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    Get-Content -LiteralPath $path | ForEach-Object {
        $line = $_.TrimEnd("`r")
        if ([string]::IsNullOrWhiteSpace($line)) { return }
        $idx = $line.LastIndexOf(',')
        if ($idx -lt 0) { return }
        $name = $line.Substring(0, $idx).Trim()
        $id = $line.Substring($idx + 1).Trim()
        if ([string]::IsNullOrWhiteSpace($id)) { return }
        [PSCustomObject]@{
            Name     = if ($name) { $name } else { '(nom inconnu)' }
            PlayerId = $id
        }
    }
}

# ---------------------------------------------------------------------------
# Surveillance triche PalDefender -> Discord
# ---------------------------------------------------------------------------

$script:CheatWatchPattern = '(?i)cheat|illegal|exploit'
$script:CheatWatchExcludePattern = '(?i)anti cheat|requires human judgement'

function Get-PalCheatWatchStatePath {
    Get-GdSServerDataPath -FileName 'cheatwatch_state.json'
}

function Watch-PalDefenderCheats {
    <#
      PalDefender n'a pas d'integration Discord native. Cette fonction repere les nouvelles
      lignes ecrites dans son journal depuis le dernier passage et transfere sur Discord
      celles qui ressemblent a une detection de triche (mot-cle cheat/illegal/exploit).
      Concue pour etre appelee periodiquement (tache planifiee) : garde sa position de
      lecture entre les appels dans un petit fichier d'etat JSON, pour ne traiter que les
      lignes vraiment nouvelles et rester leger meme sur un journal qui grossit.
    #>
    $statePath = Get-PalCheatWatchStatePath
    $logPath = Get-PalServerLogPath
    if (-not (Test-Path -LiteralPath $logPath)) { return 0 }

    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch {}
    }

    $currentLength = (Get-Item -LiteralPath $logPath).Length
    $offset = 0
    if ($state -and $state.LogPath -eq $logPath -and $state.Offset -le $currentLength) {
        $offset = [int64]$state.Offset
    }

    $newText = ''
    if ($currentLength -gt $offset) {
        $fs = [System.IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite')
        try {
            $fs.Seek($offset, 'Begin') | Out-Null
            $reader = New-Object System.IO.StreamReader($fs)
            $newText = $reader.ReadToEnd()
        } finally { $fs.Close() }
    }

    [PSCustomObject]@{ LogPath = $logPath; Offset = $currentLength } |
        ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8

    if (-not $newText) { return 0 }

    $alertCount = 0
    foreach ($line in ($newText -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match $script:CheatWatchPattern -and $line -notmatch $script:CheatWatchExcludePattern) {
            $clean = $line -replace '^\[\d{2}:\d{2}:\d{2}\]\[\w+\]\s*', ''
            Send-GdSDiscordMessage -Kind Cheat -Message $clean -Raw
            $alertCount++
        }
    }
    return $alertCount
}

function Get-PalCheatWatchTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'CheatWatch')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-PalCheatWatchTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)
    Unregister-PalCheatWatchTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-CheatWatch.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'CheatWatch') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'CheatWatch'
}

function Unregister-PalCheatWatchTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'CheatWatch'
}

# ---------------------------------------------------------------------------
# Surveillance degats impossibles -> avertissement, puis exclusion, puis
# bannissement temporaire (escalade 1/2/3 par joueur)
# ---------------------------------------------------------------------------

$script:DamageWatchPattern = "'([^']+)'\s+\(UserId=([^,]+),\s*IP=[^)]+\)\s+have tried to deal more damage \((\d+)\) than (\S+) threshold \((\d+)\)"

function Get-PalDamageWatchStatePath {
    Get-GdSServerDataPath -FileName 'damagewatch_state.json'
}

function Watch-PalDamageExploits {
    <#
      Repere dans le journal PalDefender les tentatives de degats depassant les seuils
      configures (pvpMaxToBuildingDamage, pvpMaxToPalDamage, etc.) et applique une escalade
      par joueur : 1re fois = avertissement dans le jeu, 2e fois = exclusion (kick), 3e fois =
      bannissement temporaire (leve automatiquement a l'echeance). Plusieurs lignes du meme
      joueur dans une fenetre de $CooldownSeconds comptent comme une seule tentative, pour ne
      pas faire exploser le compteur sur une rafale de paquets d'une seule action.
    #>
    $cfg = Get-GdSConfig
    $cooldownSeconds = 10
    $tempBanMinutes = 15
    if ($cfg.DamageWatch) {
        if ($cfg.DamageWatch.PSObject.Properties.Name -contains 'CooldownSeconds') { $cooldownSeconds = [int]$cfg.DamageWatch.CooldownSeconds }
        if ($cfg.DamageWatch.PSObject.Properties.Name -contains 'TempBanMinutes') { $tempBanMinutes = [int]$cfg.DamageWatch.TempBanMinutes }
    }

    $statePath = Get-PalDamageWatchStatePath
    $logPath = Get-PalServerLogPath
    if (-not (Test-Path -LiteralPath $logPath)) { return 0 }

    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch {}
    }

    $currentLength = (Get-Item -LiteralPath $logPath).Length
    $offset = 0
    if ($state -and $state.LogPath -eq $logPath -and $state.Offset -le $currentLength) {
        $offset = [int64]$state.Offset
    }

    $players = @{}
    if ($state -and $state.Players) {
        foreach ($prop in $state.Players.PSObject.Properties) {
            $players[$prop.Name] = @{
                Offenses        = [int]$prop.Value.Offenses
                LastOffenseTime = $prop.Value.LastOffenseTime
                BanUntil        = $prop.Value.BanUntil
                BanPlayerId     = $prop.Value.BanPlayerId
            }
        }
    }

    $newText = ''
    if ($currentLength -gt $offset) {
        $fs = [System.IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite')
        try {
            $fs.Seek($offset, 'Begin') | Out-Null
            $reader = New-Object System.IO.StreamReader($fs)
            $newText = $reader.ReadToEnd()
        } finally { $fs.Close() }
    }

    $actionCount = 0
    if ($newText) {
        foreach ($line in ($newText -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line -notmatch $script:DamageWatchPattern) { continue }

            $playerName    = $Matches[1]
            $userId        = $Matches[2]
            $dealt         = $Matches[3]
            $thresholdName = $Matches[4]
            $limit         = $Matches[5]

            if (-not $players.ContainsKey($userId)) {
                $players[$userId] = @{ Offenses = 0; LastOffenseTime = $null; BanUntil = $null; BanPlayerId = $null }
            }
            $p = $players[$userId]

            $now = Get-Date
            if ($p.LastOffenseTime) {
                if (((($now) - [datetime]$p.LastOffenseTime)).TotalSeconds -lt $cooldownSeconds) { continue }
            }
            $p.LastOffenseTime = $now.ToString('o')
            $p.Offenses = [int]$p.Offenses + 1
            $actionCount++

            $detail = "$playerName a tente $dealt de degats ($thresholdName, limite $limit)."

            if ($p.Offenses -eq 1) {
                Send-GdSIngameAnnounce -Message "Avertissement pour $playerName : degats anormaux detectes. Une recidive entrainera une exclusion du serveur."
                Send-GdSDiscordMessage -Kind Cheat -Message "Avertissement (1/3) - $detail" -ImagePath $cfg.DamageWatch.WarningImagePath
            } elseif ($p.Offenses -eq 2) {
                try { Invoke-PalApi -Method POST -Endpoint 'kick' -Body @{ userid = $userId; message = 'Degats anormaux detectes a nouveau - exclusion.' } | Out-Null } catch {}
                Send-GdSDiscordMessage -Kind Cheat -Message "Exclusion (2/3) - $detail"
            } else {
                try {
                    Invoke-PalApi -Method POST -Endpoint 'ban' -Body @{ userid = $userId; message = "Degats anormaux repetes - bannissement temporaire de $tempBanMinutes minutes." } | Out-Null
                    Start-Sleep -Seconds 1
                    $banEntry = Get-PalBanList | Where-Object { $_.Name -eq $userId } | Select-Object -First 1
                    if ($banEntry) { $p.BanPlayerId = $banEntry.PlayerId }
                    $p.BanUntil = $now.AddMinutes($tempBanMinutes).ToString('o')
                } catch {}
                Send-GdSDiscordMessage -Kind Cheat -Message "Bannissement temporaire ($tempBanMinutes min) - $detail" -ImagePath $cfg.DamageWatch.BanImagePath
                $p.Offenses = 0
            }
        }
    }

    foreach ($uid in @($players.Keys)) {
        $p = $players[$uid]
        if ($p.BanUntil -and (Get-Date) -ge [datetime]$p.BanUntil) {
            if ($p.BanPlayerId) {
                try { Invoke-PalApi -Method POST -Endpoint 'unban' -Body @{ userid = $p.BanPlayerId } | Out-Null } catch {}
            }
            Send-GdSDiscordMessage -Kind General -Message "Fin du bannissement temporaire pour $uid : il peut rejoindre a nouveau."
            $p.BanUntil = $null
            $p.BanPlayerId = $null
        }
    }

    [PSCustomObject]@{ LogPath = $logPath; Offset = $currentLength; Players = $players } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $statePath -Encoding UTF8

    return $actionCount
}

function Get-PalDamageWatchTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'DamageWatch')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-PalDamageWatchTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)
    Unregister-PalDamageWatchTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-DamageWatch.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'DamageWatch') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'DamageWatch'
}

function Unregister-PalDamageWatchTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'DamageWatch'
}

# ---------------------------------------------------------------------------
# Anti-crash : verifie que le serveur est bien en ligne ET accessible (pas
# seulement que le processus existe - un processus fige repond toujours "en
# marche" au sens de Get-GdSServerStatus). Redemarre automatiquement apres
# plusieurs echecs consecutifs, pour eviter un redemarrage inutile sur un
# simple ralentissement passager (gros autosave, chargement du monde, etc.).
# ---------------------------------------------------------------------------

function Get-GdSAntiCrashStatePath {
    Get-GdSServerDataPath -FileName 'anticrash_state.json'
}

function Get-GdSScheduledRestartLockPath {
    Get-GdSServerDataPath -FileName 'scheduledrestart.lock'
}

# Duree max qu'un verrou de redemarrage programme est repute valide, meme si jamais retire -
# filet de securite si Invoke-ScheduledRestart.ps1 plante avant son bloc finally (ne doit jamais
# bloquer l'anticrash indefiniment). Couvre largement le pire cas observe en prod : preavis +
# verification/mise a jour SteamCMD + arret + relance + confirmation en ligne des 10 profils ARK
# en meme temps a 5h00 peut prendre plus de 10 minutes (incident 2026-09-06).
$script:GdSScheduledRestartLockMaxAgeMinutes = 20

function Get-GdSIntentionalStopFlagPath {
    Get-GdSServerDataPath -FileName 'intentional-stop.flag'
}

function Get-GdSIntentionalStopFlagPathFor {
    param([Parameter(Mandatory)][string]$ServerName)
    Get-GdSServerDataPathFor -ServerName $ServerName -FileName 'intentional-stop.flag'
}

function Set-GdSIntentionalStopFlag {
    <# Marque un arret comme VOLONTAIRE (bouton Arreter, arret groupe, "tout deconnecter"...) -
       pose par Stop-GdSServer/Stop-GdSServerFor a chaque arret reussi, retire par
       Start-GdSServer/Start-GdSServerFor au demarrage suivant (voir Resume-GdSAutomationTasksFor,
       appele au meme endroit). Contrairement au verrou de redemarrage programme (expire au bout de
       20 min, doit toujours se resoudre vite), celui-ci n'expire JAMAIS tout seul : un serveur
       arrete expres peut rester eteint des heures pour de la maintenance, et l'anticrash ne doit
       jamais le "reparer" tant que personne ne l'a redemarre. Bug reel corrige le 2026-09-06 :
       l'anticrash interpretait un arret volontaire comme un plantage et relancait le serveur
       tout seul, quelques minutes apres qu'on l'ait arrete expres. #>
    param([string]$ServerName)
    $path = if ($ServerName) { Get-GdSIntentionalStopFlagPathFor -ServerName $ServerName } else { Get-GdSIntentionalStopFlagPath }
    New-Item -ItemType File -Path $path -Force | Out-Null
}

function Clear-GdSIntentionalStopFlag {
    <# Appelee a chaque demarrage (Start-GdSServer/Start-GdSServerFor). Remet aussi a zero le
       compteur d'echecs de l'anticrash : un compteur reste d'AVANT l'arret faisait demarrer le
       serveur suivant deja a "2/3" (constate 2026-09-25 sur aberration). #>
    param([string]$ServerName)
    $path = if ($ServerName) { Get-GdSIntentionalStopFlagPathFor -ServerName $ServerName } else { Get-GdSIntentionalStopFlagPath }
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    $statePath = if ($ServerName) { Get-GdSServerDataPathFor -ServerName $ServerName -FileName 'anticrash_state.json' } else { Get-GdSAntiCrashStatePath }
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            if ([int]$state.ConsecutiveFailures -ne 0) {
                $state.ConsecutiveFailures = 0
                $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
            }
        } catch {
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-GdSScheduledRestartInProgress {
    <# Vrai si CE profil (serveur actif) a un redemarrage programme en cours - pose par
       Invoke-ScheduledRestart.ps1 avant d'agir, retire dans son bloc finally. Utilise par
       Watch-GdSAntiCrash pour ne jamais declencher SON PROPRE redemarrage pendant que le
       redemarrage programme est deja en train de faire le travail (course constatee le
       2026-09-06 : les deux automatismes redemarraient le meme serveur en meme temps, chacun
       interpretant la fenetre de mise a jour/relance de l'autre comme un vrai plantage). #>
    $lockPath = Get-GdSScheduledRestartLockPath
    if (-not (Test-Path -LiteralPath $lockPath)) { return $false }
    try {
        $age = (Get-Date) - (Get-Item -LiteralPath $lockPath -Force).LastWriteTime
        return $age.TotalMinutes -lt $script:GdSScheduledRestartLockMaxAgeMinutes
    } catch {
        return $false
    }
}

function Watch-GdSAntiCrash {
    <#
      Appelee periodiquement par la tache planifiee "PalworldManager-AntiCrash".
      Verifie : 1) le processus existe, 2) l'API REST repond (endpoint 'info').
      Si l'un des deux echoue plusieurs fois de suite (ConsecutiveFailuresBeforeRestart),
      force un redemarrage complet et annonce l'incident + le retour en ligne.
    #>
    if (Test-GdSScheduledRestartInProgress) {
        return [PSCustomObject]@{ Action = 'Skipped'; Reason = 'Redemarrage programme en cours - anticrash suspendu pour ce cycle.' }
    }
    if (Test-Path -LiteralPath (Get-GdSIntentionalStopFlagPath)) {
        return [PSCustomObject]@{ Action = 'Skipped'; Reason = 'Serveur arrete volontairement - anticrash suspendu jusqu''au prochain demarrage.' }
    }

    $cfg = Get-GdSConfig
    $acCfg = $cfg.AntiCrash
    $threshold = [int]$acCfg.ConsecutiveFailuresBeforeRestart

    $statePath = Get-GdSAntiCrashStatePath
    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch {}
    }
    if (-not $state) { $state = [PSCustomObject]@{ ConsecutiveFailures = 0; LastRestartAt = $null } }

    function Save-State { $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8 }

    $status = Get-GdSServerStatus
    $reason = $null
    if (-not $status.Running) {
        $reason = 'Processus introuvable (arrete ou plante)'
    } elseif (-not (& (Get-GdSGameAdapter).TestResponsive $cfg)) {
        # Delai de grace au demarrage (incident 2026-09-25) : 11 cartes ARK lancees en meme temps
        # ont mis plus de 10 min a repondre en RCON ; l'anticrash (3 echecs x 2 min) les a prises
        # pour des serveurs bloques et les a tuees EN PLEIN CHARGEMENT, 8 d'un coup. Un processus
        # plus jeune que StartupGraceMinutes qui ne repond pas encore est en train de charger :
        # on n'incremente pas le compteur. Au-dela, un vrai blocage au chargement reste detecte.
        $graceMinutes = 15
        if ($acCfg -and $acCfg.PSObject.Properties['StartupGraceMinutes']) {
            [int]::TryParse([string]$acCfg.StartupGraceMinutes, [ref]$graceMinutes) | Out-Null
        }
        if ($status.Uptime -and $status.Uptime.TotalMinutes -lt $graceMinutes) {
            return [PSCustomObject]@{ Action = 'Skipped'; Reason = ("Demarrage en cours ({0:N0} min sur {1} min de grace) - le serveur charge encore." -f $status.Uptime.TotalMinutes, $graceMinutes) }
        }
        $reason = "Processus present mais ne repond pas aux verifications du jeu"
    }

    if (-not $reason) {
        $state.ConsecutiveFailures = 0
        Save-State
        return [PSCustomObject]@{ Action = 'OK'; Reason = 'Serveur en ligne et accessible.' }
    }

    $state.ConsecutiveFailures = [int]$state.ConsecutiveFailures + 1
    if ($state.ConsecutiveFailures -lt $threshold) {
        Save-State
        return [PSCustomObject]@{ Action = 'Waiting'; Reason = $reason; Failures = $state.ConsecutiveFailures; Threshold = $threshold }
    }

    # Seuil atteint : on agit. Reinitialise le compteur avant l'action pour ne pas
    # redemarrer en boucle si Start-GdSServer echoue lui-meme a repetition.
    $state.ConsecutiveFailures = 0
    $state.LastRestartAt = (Get-Date).ToString('o')
    Save-State

    Send-GdSAnnouncement -Kind Restart -Message "Anticrash : probleme detecte ($reason) - redemarrage automatique en cours..." -ImagePath $cfg.Discord.MaintenanceImagePath

    if ($status.Running) {
        # Processus present mais bloque : arret force puis redemarrage (Restart-GdSServer
        # sans -Graceful, car un serveur qui ne repond pas a l'API ne repondra pas non plus
        # a la demande d'arret propre via cette meme API).
        $result = Restart-GdSServer
    } else {
        $result = Start-GdSServer
    }

    Wait-GdSServerOnlineAndAnnounce | Out-Null
    return [PSCustomObject]@{ Action = 'Restarted'; Reason = $reason; Result = $result }
}

function Get-GdSAntiCrashTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'AntiCrash')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSAntiCrashTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)
    Unregister-GdSAntiCrashTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-AntiCrash.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    # -Priority 4 : cette tache relance le serveur, qui HERITE de la priorite de la tache. Le
    # defaut du Planificateur (7) = CPU BelowNormal + E/S et memoire basses -> pics de ping sous
    # charge (constate 2026-11-10 sur les 10 maps ARK). 4 = Normal sur les trois plans.
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -Priority 4

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'AntiCrash') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'AntiCrash'
}

function Unregister-GdSAntiCrashTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'AntiCrash'
}

function Get-PalCheatCount24h {
    <# Additionne les alertes de triche (cheatwatch.log) des dernieres 24h - pour affichage
       rapide au tableau de bord, sans avoir a ouvrir Discord. #>
    $logPath = Get-GdSServerDataPath -FileName 'cheatwatch.log'
    if (-not (Test-Path -LiteralPath $logPath)) { return 0 }
    $cutoff = (Get-Date).AddHours(-24)
    $total = 0
    Get-Content -LiteralPath $logPath -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_ -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s+(\d+) alerte') {
            try {
                $ts = [datetime]::ParseExact($matches[1], 'yyyy-MM-dd HH:mm:ss', $null)
                if ($ts -ge $cutoff) { $total += [int]$matches[2] }
            } catch {}
        }
    }
    return $total
}

# ---------------------------------------------------------------------------
# Annonces automatiques periodiques (site web, rappels, encouragements) -
# diffusees aux joueurs connectes, en rotation dans l'ordre configure.
# ---------------------------------------------------------------------------

function Get-GdSAutoAnnounceStatePath {
    Get-GdSServerDataPath -FileName 'autoannounce_state.json'
}

function Invoke-GdSAutoAnnounce {
    $cfg = Get-GdSConfig
    $messages = @($cfg.AutoAnnounce.Messages) | Where-Object { $_ -and $_.Trim() -ne '' }
    if ($messages.Count -eq 0) {
        return [PSCustomObject]@{ Sent = $false; Reason = 'Aucun message configure.' }
    }
    if (-not (Get-GdSServerStatus).Running) {
        return [PSCustomObject]@{ Sent = $false; Reason = 'Serveur arrete.' }
    }

    $statePath = Get-GdSAutoAnnounceStatePath
    $index = 0
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            $index = [int]$state.NextIndex
        } catch {}
    }
    if ($index -lt 0 -or $index -ge $messages.Count) { $index = 0 }

    $message = $messages[$index]
    Send-GdSIngameAnnounce -Message $message -Raw

    $nextIndex = ($index + 1) % $messages.Count
    [PSCustomObject]@{ NextIndex = $nextIndex } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8

    [PSCustomObject]@{ Sent = $true; Message = $message }
}

function Get-GdSAutoAnnounceTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'AutoAnnounce')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSAutoAnnounceTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)
    Unregister-GdSAutoAnnounceTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-AutoAnnounce.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'AutoAnnounce') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'AutoAnnounce'
}

function Unregister-GdSAutoAnnounceTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'AutoAnnounce'
}

# ---------------------------------------------------------------------------
# Sauvegardes
# ---------------------------------------------------------------------------

function Test-PalSavFile {
    <#
      Verifie qu'un fichier .sav Palworld n'est pas tronque/corrompu, sans le decompresser :
      l'entete (12 octets) contient la taille compressee et un magic "Pl.." ; la taille reelle
      du fichier doit correspondre exactement a taille_compressee + 12.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$ComputeHash
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return [PSCustomObject]@{ Path = $Path; Valid = $false; Reason = 'Fichier manquant'; Sha256 = $null }
    }
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $header = New-Object byte[] 12
            $read = $fs.Read($header, 0, 12)
            $actualSize = $fs.Length
        } finally { $fs.Close() }

        if ($read -lt 12) {
            return [PSCustomObject]@{ Path = $Path; Valid = $false; Reason = "Fichier trop petit ($actualSize octets)"; Sha256 = $null }
        }
        $compLen = [BitConverter]::ToUInt32($header, 4)
        $magic = [System.Text.Encoding]::ASCII.GetString($header[8..9])
        if ($magic -ne 'Pl') {
            return [PSCustomObject]@{ Path = $Path; Valid = $false; Reason = "Entete invalide (magic '$magic' attendu 'Pl')"; Sha256 = $null }
        }
        $expected = [int64]$compLen + 12
        if ($expected -ne $actualSize) {
            return [PSCustomObject]@{ Path = $Path; Valid = $false; Reason = "Taille incoherente (attendu $expected octets, reel $actualSize)"; Sha256 = $null }
        }

        $hash = $null
        if ($ComputeHash) { $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
        [PSCustomObject]@{ Path = $Path; Valid = $true; Reason = 'OK'; Sha256 = $hash }
    } catch {
        [PSCustomObject]@{ Path = $Path; Valid = $false; Reason = $_.Exception.Message; Sha256 = $null }
    }
}

function Get-GdSBackupDriveFreeBytes {
    param([Parameter(Mandatory)][string]$Path)
    $qualifier = Split-Path -Path $Path -Qualifier -ErrorAction SilentlyContinue
    if (-not $qualifier) { return $null }
    $drive = Get-PSDrive -Name $qualifier.TrimEnd(':') -ErrorAction SilentlyContinue
    if (-not $drive) { return $null }
    return $drive.Free
}

# ---------------------------------------------------------------------------
# Compression 7-Zip des sauvegardes
# ---------------------------------------------------------------------------

function Invoke-GdS7Zip {
    <#
      Execute 7z.exe et renvoie le code de sortie. $WorkingDirectory sert pour la compression
      (pour que l'archive contienne des chemins relatifs, sans le dossier parent).

      -ProgressActivity (optionnel) : ajoute -bsp1 (7z ecrit son pourcentage d'avancement sur
      stdout au lieu de l'ecraser en place sur la console) et relaie chaque pourcentage via
      Write-Progress, mappe sur l'intervalle ProgressMin..ProgressMax. Appele depuis un Job
      PowerShell arriere-plan (voir Remove-GdSServerProfileAndArchive), ces enregistrements
      Write-Progress sont lus en direct par le thread UI via $job.ChildJobs[0].Progress, sans
      attendre la fin du Job - c'est ce qui alimente la barre de progression du panneau.
    #>
    param(
        [Parameter(Mandatory)][string]$SevenZipPath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [string]$WorkingDirectory,
        [string]$ProgressActivity,
        [int]$ProgressMin = 0,
        [int]$ProgressMax = 100
    )
    $prevLocation = $null
    if ($WorkingDirectory) {
        $prevLocation = Get-Location
        Set-Location -LiteralPath $WorkingDirectory
    }
    try {
        if (-not $ProgressActivity) {
            & $SevenZipPath @ArgumentList *> $null
            return $LASTEXITCODE
        }

        # ProcessStartInfo.Arguments est une seule chaine (PowerShell 5.1 / .NET Framework, pas de
        # ArgumentList structure comme sur .NET moderne) - il faut donc citer soi-meme tout
        # argument contenant un espace (les chemins de ce projet en contiennent, ex: "C:\Server\
        # GDS Jeux\...").
        $quoted = $ArgumentList | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $SevenZipPath
        $psi.Arguments = ($quoted + '-bsp1') -join ' '
        $psi.WorkingDirectory = if ($WorkingDirectory) { $WorkingDirectory } else { (Get-Location).Path }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        while (-not $proc.StandardOutput.EndOfStream) {
            $line = $proc.StandardOutput.ReadLine()
            if ($line -match '(\d{1,3})%') {
                $pct = [Math]::Min(100, [int]$matches[1])
                $mapped = $ProgressMin + [int]([double]$pct / 100 * ($ProgressMax - $ProgressMin))
                Write-Progress -Activity $ProgressActivity -PercentComplete $mapped -Status "$pct%"
            }
        }
        $proc.WaitForExit()
        return $proc.ExitCode
    } finally {
        if ($prevLocation) { Set-Location -LiteralPath $prevLocation }
    }
}

function Compress-GdSBackupFolder {
    <#
      Compresse le contenu d'un dossier de sauvegarde en archive .7z a cote de lui, verifie
      l'archive (test CRC) puis supprime le dossier non compresse si tout est bon.
      Ne supprime jamais rien si la compression ou le test echoue : la sauvegarde non
      compressee reste utilisable.
    #>
    param([Parameter(Mandatory)][string]$FolderPath)

    $cfg = Get-GdSConfig
    $z7 = $cfg.Backup7Zip.SevenZipPath
    if ([string]::IsNullOrWhiteSpace($z7) -or -not (Test-Path -LiteralPath $z7)) {
        return [PSCustomObject]@{ Success = $false; ArchivePath = $null; Message = "7z.exe introuvable ($z7), sauvegarde conservee non compressee." }
    }

    $archive = "$FolderPath.7z"
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive -Force }

    $level = if ($cfg.Backup7Zip.CompressionLevel) { [int]$cfg.Backup7Zip.CompressionLevel } else { 5 }
    $ec = Invoke-GdS7Zip -SevenZipPath $z7 -WorkingDirectory $FolderPath -ArgumentList @('a', '-t7z', "-mx=$level", '-y', $archive, '*')
    if ($ec -ne 0) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{ Success = $false; ArchivePath = $null; Message = "Echec de compression 7z (code $ec), sauvegarde conservee non compressee." }
    }

    $testEc = Invoke-GdS7Zip -SevenZipPath $z7 -ArgumentList @('t', $archive)
    if ($testEc -ne 0) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{ Success = $false; ArchivePath = $null; Message = "Archive 7z invalide apres creation (test CRC echoue), sauvegarde conservee non compressee." }
    }

    Remove-Item -LiteralPath $FolderPath -Recurse -Force
    [PSCustomObject]@{ Success = $true; ArchivePath = $archive; Message = 'OK' }
}

function Get-GdSBackupManifestPath {
    param([Parameter(Mandatory)][string]$EntryPath)
    if ($EntryPath -like '*.7z') { return [System.IO.Path]::ChangeExtension($EntryPath, '.manifest.json') }
    return "$EntryPath.manifest.json"
}

$script:GdSBackupManifestCache = @{}

function Get-GdSBackupManifest {
    <# Manifeste lateral (.manifest.json) mis en cache par chemin + LastWriteTime : un manifeste
       est ecrit une fois a la creation de la sauvegarde et ne change plus. Sans cache, lister les
       1384 archives de valgueros relisait 1384 JSON a chaque changement d'onglet (~1.9 s mesure le
       2026-11-02). Un manifeste reecrit (date differente) est relu normalement. #>
    param([Parameter(Mandatory)][string]$EntryPath)
    $sidecar = Get-GdSBackupManifestPath -EntryPath $EntryPath
    $sidecarItem = Get-Item -LiteralPath $sidecar -ErrorAction SilentlyContinue
    if ($sidecarItem) {
        $cached = $script:GdSBackupManifestCache[$sidecar]
        if ($cached -and $cached.MTime -eq $sidecarItem.LastWriteTimeUtc) { return $cached.Manifest }
        try { $manifest = Get-Content -LiteralPath $sidecar -Raw | ConvertFrom-Json } catch { return $null }
        $script:GdSBackupManifestCache[$sidecar] = @{ MTime = $sidecarItem.LastWriteTimeUtc; Manifest = $manifest }
        return $manifest
    }
    if ($EntryPath -notlike '*.7z') {
        $internal = Join-Path $EntryPath 'manifest.json'
        if (Test-Path -LiteralPath $internal) {
            try { return Get-Content -LiteralPath $internal -Raw | ConvertFrom-Json } catch { return $null }
        }
    }
    return $null
}

function Get-GdSBackupWorkingFolder {
    <#
      Renvoie un dossier contenant Level.sav/LevelMeta.sav/Players pour une entree de sauvegarde.
      Pour une archive .7z, extrait vers un dossier temporaire (IsTemp=$true, a nettoyer par
      l'appelant) ; pour un dossier non compresse, renvoie directement son chemin (IsTemp=$false).
    #>
    param([Parameter(Mandatory)][string]$EntryPath)

    if ($EntryPath -notlike '*.7z') {
        return [PSCustomObject]@{ Path = $EntryPath; IsTemp = $false }
    }

    $cfg = Get-GdSConfig
    $z7 = $cfg.Backup7Zip.SevenZipPath
    if ([string]::IsNullOrWhiteSpace($z7) -or -not (Test-Path -LiteralPath $z7)) { throw "7z.exe introuvable ($z7) : impossible de lire l'archive $EntryPath." }

    $testEc = Invoke-GdS7Zip -SevenZipPath $z7 -ArgumentList @('t', $EntryPath)
    if ($testEc -ne 0) { throw "Archive 7z corrompue (echec du test CRC) : $EntryPath" }

    $temp = Join-Path $env:TEMP ("GdSJeux_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $temp | Out-Null
    $extractEc = Invoke-GdS7Zip -SevenZipPath $z7 -ArgumentList @('x', '-y', "-o$temp", $EntryPath)
    if ($extractEc -ne 0) {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
        throw "Echec de l'extraction de l'archive 7z (code $extractEc) : $EntryPath"
    }
    [PSCustomObject]@{ Path = $temp; IsTemp = $true }
}

function Copy-GdSGameSaveFileSafe {
    <#
      Copie un fichier de sauvegarde et verifie son integrite apres coup via $Validator
      (scriptblock TestSaveFileValid de l'adaptateur du jeu) plutot que de coder en dur la
      verification d'entete .sav de Palworld - un fichier de sauvegarde ARK (.ark) n'a pas le
      meme format et ne peut pas etre verifie de la meme facon. Si le serveur est en train
      d'ecrire dedans (autosave en cours), la copie peut etre tronquee : on reessaie quelques
      fois avant d'abandonner.
    #>
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestPath,
        [Parameter(Mandatory)][scriptblock]$Validator,
        [int]$MaxAttempts = 3,
        [int]$RetryDelaySeconds = 2
    )
    $result = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Copy-Item -LiteralPath $SourcePath -Destination $DestPath -Force
            if (& $Validator $DestPath) {
                $hash = (Get-FileHash -LiteralPath $DestPath -Algorithm SHA256).Hash
                return [PSCustomObject]@{ Valid = $true; Sha256 = $hash; Reason = 'OK' }
            }
            $result = [PSCustomObject]@{ Valid = $false; Sha256 = $null; Reason = 'Echec de la verification apres copie' }
        } catch {
            $result = [PSCustomObject]@{ Valid = $false; Sha256 = $null; Reason = $_.Exception.Message }
        }
        if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $RetryDelaySeconds }
    }
    return $result
}

function New-GdSBackup {
    param(
        [ValidateSet('Manual','Auto','PreRestore','PreClear')]
        [string]$Trigger = 'Manual'
    )
    $cfg = Get-GdSConfig
    $adapter = Get-GdSGameAdapter
    $save = Get-GdSWorldSaveFilesForConfig -ServerName (Get-GdSActiveServerName) -Config $cfg -Adapter $adapter
    $source = $save.SourceDir
    if (-not $source -or -not (Test-Path $source)) { throw "Dossier de sauvegarde du monde introuvable: $source" }
    if (-not $cfg.BackupDir) { throw "Dossier de sauvegardes (BackupDir) non configure pour ce serveur." }

    $serverWasRunning = [bool](Get-GdSServerStatus).Running
    if ($serverWasRunning -and $adapter.ContainsKey('PrepareBackup')) {
        try {
            & $adapter.PrepareBackup $cfg
        } catch {
            throw "Impossible de forcer la sauvegarde du jeu avant la copie externe: $($_.Exception.Message)"
        }
    }

    $freeBytes = Get-GdSBackupDriveFreeBytes -Path $cfg.BackupDir
    if ($null -ne $freeBytes -and $freeBytes -lt 200MB) {
        throw "Espace disque insuffisant sur le lecteur de sauvegardes (moins de 200 Mo libres). Sauvegarde annulee pour eviter une copie tronquee."
    }

    $day = Get-Date -Format 'yyyy-MM-dd'
    $stamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $baseDest = Join-Path (Join-Path $cfg.BackupDir $day) $stamp
    $dest = $baseDest
    $suffix = 2
    while (Test-Path -LiteralPath $dest) {
        $dest = "$baseDest`_$suffix"
        $suffix++
    }
    New-Item -ItemType Directory -Path $dest | Out-Null

    $errors = @()
    if ($null -ne $freeBytes -and $freeBytes -lt 2GB) {
        $errors += "Avertissement: espace disque faible sur le lecteur de sauvegardes ($([math]::Round($freeBytes/1MB)) Mo libres)."
    }

    $hashes = @{}
    foreach ($f in $save.MainFiles) {
        $srcFile = Join-Path $source $f
        if (Test-Path $srcFile) {
            $check = Copy-GdSGameSaveFileSafe -SourcePath $srcFile -DestPath (Join-Path $dest $f) -Validator $adapter.TestSaveFileValid
            if ($check.Valid) {
                $hashes[$f] = $check.Sha256
            } else {
                $errors += "Fichier corrompu apres copie: $f ($($check.Reason))"
            }
        } else {
            $errors += "Fichier manquant: $f"
        }
    }

    $playersFileCount = 0
    if ($save.PlayerFilesDir -and (Test-Path $save.PlayerFilesDir)) {
        $playersDest = Join-Path $dest 'PlayerFiles'
        New-Item -ItemType Directory -Force -Path $playersDest | Out-Null
        $filters = @($save.PlayerFilesFilter)
        $playerFilesFlat = $save.PSObject.Properties['PlayerFilesFlat'] -and [bool]$save.PlayerFilesFlat

        # Les fichiers par-joueur peuvent etre en cours d'ecriture par la sauvegarde AUTOMATIQUE
        # interne du jeu (independante de ce script) au moment ou on les copie - une collision
        # peut meme faire echouer la sauvegarde du jeu lui-meme (deja observe sur Palworld :
        # "Failed to save. Failed copy from backup."), et donc deconnecter les joueurs en ligne.
        # Robocopy retente deja chaque fichier verrouille (/R:2 /W:2), mais si l'ecart de compte
        # persiste (fichiers apparus/modifies pendant la copie), on retente la passe complete
        # quelques fois avant d'abandonner, plutot que de signaler une sauvegarde incomplete.
        $maxAttempts = 3
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $robocopyArgs = @($filters)
            if (-not $playerFilesFlat) { $robocopyArgs += '/E' }
            $robocopyArgs += @('/R:2', '/W:2')
            robocopy $save.PlayerFilesDir $playersDest @robocopyArgs | Out-Null
            $robocopyExitCode = $LASTEXITCODE
            # -Include avec -Recurse ne filtre pas de facon fiable les fichiers directement a la
            # racine du dossier source (gotcha connu de PowerShell) - critique ici car pour ARK,
            # PlayerFilesDir est LE MEME dossier que le fichier .ark principal : sans filtrage
            # fiable, celui-ci se retrouvait compte comme un "fichier joueur" en trop.
            $sourceFiles = if ($playerFilesFlat) {
                Get-ChildItem -LiteralPath $save.PlayerFilesDir -File -ErrorAction SilentlyContinue
            } else {
                Get-ChildItem -LiteralPath $save.PlayerFilesDir -File -Recurse -ErrorAction SilentlyContinue
            }
            $srcCount = ($sourceFiles |
                Where-Object { $name = $_.Name; $filters | Where-Object { $name -like $_ } } | Measure-Object).Count
            $destFiles = if ($playerFilesFlat) {
                Get-ChildItem -LiteralPath $playersDest -File -ErrorAction SilentlyContinue
            } else {
                Get-ChildItem -LiteralPath $playersDest -File -Recurse -ErrorAction SilentlyContinue
            }
            $playersFileCount = ($destFiles | Measure-Object).Count
            if ($robocopyExitCode -lt 8 -and $playersFileCount -eq $srcCount) { break }
            if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds 5 }
        }
        if ($robocopyExitCode -ge 8) { $errors += "Erreur copie des fichiers par-joueur (code $robocopyExitCode) apres $attempt tentative(s)" }
        if ($playersFileCount -ne $srcCount) { $errors += "Copie des fichiers par-joueur incomplete: $playersFileCount/$srcCount fichiers (apres $attempt tentative(s))." }
    }

    $finalPath = $dest
    if ($cfg.Backup7Zip -and $cfg.Backup7Zip.Enabled -and $errors.Count -eq 0) {
        $compress = Compress-GdSBackupFolder -FolderPath $dest
        if ($compress.Success) {
            $finalPath = $compress.ArchivePath
        } else {
            $errors += $compress.Message
        }
    }

    $manifest = [PSCustomObject]@{
        Timestamp         = (Get-Date).ToString('o')
        Trigger           = $Trigger
        ServerWasRunning  = $serverWasRunning
        MainFileHashes    = $hashes
        PlayersFileCount  = $playersFileCount
    }
    $manifest | ConvertTo-Json | Set-Content -LiteralPath (Get-GdSBackupManifestPath -EntryPath $finalPath) -Encoding UTF8

    # Les sauvegardes automatiques n'annoncent plus individuellement (ca spammait le jeu et
    # Discord toutes les IntervalMinutes) - un resume unique est envoye une fois par jour a la
    # place (voir Send-GdSBackupDailySummary). Une sauvegarde manuelle continue d'annoncer
    # immediatement, puisque l'admin qui la declenche s'attend a une confirmation tout de suite.
    if ($Trigger -eq 'Manual' -and $cfg.Announcements -and $cfg.Announcements.AnnounceBackups) {
        if ($errors.Count -eq 0) {
            Send-GdSAnnouncement -Kind Backup -Message "Sauvegarde manuelle du serveur effectuee avec succes."
        } else {
            Send-GdSAnnouncement -Kind Backup -Message "Sauvegarde manuelle du serveur terminee avec des erreurs."
        }
    }

    [PSCustomObject]@{
        Success = ($errors.Count -eq 0)
        Path    = $finalPath
        Errors  = $errors
    }
}

function Test-GdSBackupFolderMarker {
    <# Un dossier "est" une sauvegarde valide (non compressee) s'il contient au moins un des
       fichiers principaux du jeu actif (Level.sav pour Palworld, <Carte>.ark pour ARK...). #>
    param([Parameter(Mandatory)][string]$FolderPath, [Parameter(Mandatory)][string[]]$MainFiles)
    foreach ($f in $MainFiles) {
        if (Test-Path -LiteralPath (Join-Path $FolderPath $f)) { return $true }
    }
    return $false
}

function Get-GdSBackupEntryPaths {
    <#
      Renvoie le chemin de chaque sauvegarde valide : dossier contenant un fichier principal du
      jeu actif (non compresse, structure actuelle ou ancienne structure plate) ou archive .7z.
      Gere aussi le melange avec d'autres outils/sauvegardes manuelles deposees au meme endroit.
    #>
    $cfg = Get-GdSConfig
    if (-not $cfg.BackupDir -or -not (Test-Path $cfg.BackupDir)) { return @() }
    # GetWorldSaveFiles peut lever (ex: SaveDataDir Palworld introuvable/ambigu - voir
    # Resolve-GdSPalworldSaveDataDir) - ne doit jamais faire planter le listage des sauvegardes
    # existantes ni, par ricochet, les autres rafraichissements UI du meme cycle (timer 3s).
    try {
        $adapter = Get-GdSGameAdapter
        $mainFiles = (Get-GdSWorldSaveFilesForConfig -ServerName (Get-GdSActiveServerName) -Config $cfg -Adapter $adapter).MainFiles
    } catch {
        return @()
    }

    $found = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $cfg.BackupDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $top = $_
        if (Test-GdSBackupFolderMarker -FolderPath $top.FullName -MainFiles $mainFiles) {
            $found.Add($top.FullName)
        } else {
            Get-ChildItem -LiteralPath $top.FullName -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                if (Test-GdSBackupFolderMarker -FolderPath $_.FullName -MainFiles $mainFiles) { $found.Add($_.FullName) }
            }
            Get-ChildItem -LiteralPath $top.FullName -File -Filter '*.7z' -ErrorAction SilentlyContinue | ForEach-Object {
                $found.Add($_.FullName)
            }
        }
    }
    return $found
}

$script:GdSBackupSizeCache = @{}

function Get-GdSBackupSizeMB {
    <#
      Taille d'une sauvegarde non compressee, mise en cache par chemin complet (invalidee si le
      LastWriteTime du dossier change - une sauvegarde encore en cours d'ecriture reste donc
      recalculee tant qu'elle grossit, mais une sauvegarde terminee ne l'est plus jamais).
      Corrige le delai signale au changement d'onglet/serveur (2026-10-12) : sans cache,
      Get-GdSBackups refaisait un Get-ChildItem -Recurse + Measure-Object COMPLET sur CHAQUE
      sauvegarde non compressee a CHAQUE rafraichissement de l'UI (Refresh-BackupsUI est appelee
      par Refresh-AllServerUI a chaque bascule de serveur) - cout proportionnel au nombre de
      sauvegardes x leur taille, repete sans aucune raison si rien n'a change depuis.
    #>
    param([Parameter(Mandatory)][string]$EntryPath)
    $mtime = (Get-Item -LiteralPath $EntryPath).LastWriteTime
    $cached = $script:GdSBackupSizeCache[$EntryPath]
    if ($cached -and $cached.MTime -eq $mtime) { return $cached.SizeMB }
    $size = (Get-ChildItem -LiteralPath $EntryPath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    $sizeMB = [math]::Round($size / 1MB, 2)
    $script:GdSBackupSizeCache[$EntryPath] = @{ MTime = $mtime; SizeMB = $sizeMB }
    return $sizeMB
}

$script:GdSBackupsListCache = @{}
$script:GdSBackupsListCacheTtlSeconds = 20

function Get-GdSBackups {
    <#
      -Force : ignore le cache et recalcule tout de suite - utilise par les actions qui creent/
      suppriment/restaurent une sauvegarde (le resultat DOIT refleter l'action qu'on vient de
      faire), et par le bouton "Actualiser" explicite. Sans -Force, le resultat complet (liste +
      tailles) est mis en cache par serveur pendant GdSBackupsListCacheTtlSeconds (20s) : corrige
      le delai signale au changement d'onglet/serveur (2026-10-12) - mesure en conditions reelles
      sur MonServeurPalworld (2234 sauvegardes accumulees) : ~3.5s par appel, repete a chaque bascule de
      serveur par Refresh-AllServerUI. Le tick periodique (toutes les ~30s, voir GdSJeux.ps1) et
      ce TTL de 20s restent coherents : le cache a quasiment toujours expire avant le prochain
      tick, donc l'auto-refresh periodique ne montre jamais de donnees plus vieilles qu'avant.
    #>
    param([switch]$Force)
    $serverName = Get-GdSActiveServerName
    $cached = $script:GdSBackupsListCache[$serverName]
    if (-not $Force -and $cached -and ((Get-Date) - $cached.At).TotalSeconds -lt $script:GdSBackupsListCacheTtlSeconds) {
        return $cached.Result
    }
    # Cache expire (cas normal d'un changement d'onglet) : on relit seulement la LISTE des
    # sauvegardes (~150 ms) et on reprend telle quelle chaque ligne deja calculee au dernier passage
    # dont la sauvegarde a plus de 5 min (terminee : nom, date, declencheur et taille ne changent
    # plus). Seules les nouvelles sauvegardes et celles de moins de 5 min (archive possiblement
    # encore en ecriture) sont relues. Mesure 2026-11-02 : 2.6 s -> 0.15 s pour 1395 sauvegardes.
    # -Force relit tout, comme avant.
    $previousRows = @{}
    if (-not $Force -and $cached) {
        foreach ($row in $cached.Result) { $previousRows[$row.Path] = $row }
    }
    $result = @(Get-GdSBackupsUncached -EntryPaths @(Get-GdSBackupEntryPaths) -PreviousRows $previousRows)
    $script:GdSBackupsListCache[$serverName] = @{ At = Get-Date; Result = $result }
    return $result
}

function Get-GdSBackupRowsForPrewarm {
    <# Pour le prechauffage en arriere-plan (Job lance par la GUI au demarrage) : lignes de
       sauvegarde de chaque profil ouvert, en epinglant le profil EN MEMOIRE seulement
       (Set-GdSActiveServerInProcess, jamais d'ecriture dans servers.json). Un profil en erreur est
       simplement saute. #>
    $registry = Get-GdSServersRegistry
    foreach ($entry in @($registry.Servers | Where-Object { -not $_.Closed })) {
        try {
            Set-GdSActiveServerInProcess -Name $entry.Name
            $rows = @(Get-GdSBackupsUncached)
            [PSCustomObject]@{ ServerName = [string]$entry.Name; Rows = $rows }
        } catch {
            continue
        }
    }
}

function Import-GdSBackupsListCache {
    <# Depose dans le cache de Get-GdSBackups des lignes calculees ailleurs (Job de prechauffage).
       Marque le cache comme EXPIRE : le prochain Get-GdSBackups relit donc quand meme la liste sur
       disque (~150-250 ms), mais reprend ces lignes pour les sauvegardes terminees au lieu de tout
       relire (~2-2.7 s pour 1400 archives a la 1re visite d'un serveur, mesure 2026-11-02).
       N'ecrase jamais un cache deja rempli par la GUI elle-meme (plus recent). #>
    param([Parameter(Mandatory)][string]$ServerName, [object[]]$Rows)
    if ($script:GdSBackupsListCache.ContainsKey($ServerName)) { return }
    $clean = @($Rows | Where-Object { $_ -and $_.Path } | ForEach-Object {
        [PSCustomObject]@{
            Path      = [string]$_.Path
            Timestamp = [datetime]$_.Timestamp
            Trigger   = [string]$_.Trigger
            SizeMB    = $_.SizeMB
        }
    })
    $script:GdSBackupsListCache[$ServerName] = @{ At = [datetime]::MinValue; Result = $clean }
}

function Get-GdSBackupsUncached {
    param([string[]]$EntryPaths, [hashtable]$PreviousRows = @{})
    if ($null -eq $EntryPaths) { $EntryPaths = @(Get-GdSBackupEntryPaths) }
    $reuseBefore = (Get-Date).AddMinutes(-5)
    $EntryPaths | ForEach-Object {
        $entry = $_
        $previous = $PreviousRows[$entry]
        if ($previous -and $previous.Timestamp -lt $reuseBefore) { return $previous }
        $item = Get-Item -LiteralPath $entry
        $trigger = 'Legacy'
        $timestamp = $item.LastWriteTime
        $m = Get-GdSBackupManifest -EntryPath $entry
        if ($m) {
            $trigger = $m.Trigger
            try { $timestamp = [datetime]$m.Timestamp } catch {}
        }

        if ($item.PSIsContainer) {
            $sizeMB = Get-GdSBackupSizeMB -EntryPath $entry
        } else {
            $sizeMB = [math]::Round($item.Length / 1MB, 2)
        }
        [PSCustomObject]@{
            Path      = $entry
            Timestamp = $timestamp
            Trigger   = $trigger
            SizeMB    = $sizeMB
        }
    } | Sort-Object Timestamp -Descending
}

function Test-GdSBackupIntegrity {
    <#
      Verifie une sauvegarde : structure des fichiers .sav (entete/taille), coherence avec le
      hash enregistre dans manifest.json au moment de la creation (detecte une corruption
      survenue APRES coup, ex. bit rot disque) et completude du dossier Players.
      -Deep verifie aussi individuellement chaque fichier joueur (plus lent).
    #>
    param(
        [Parameter(Mandatory)][string]$BackupPath,
        [switch]$Deep
    )
    $issues = New-Object System.Collections.Generic.List[string]

    try {
        $work = Get-GdSBackupWorkingFolder -EntryPath $BackupPath
    } catch {
        return [PSCustomObject]@{ Path = $BackupPath; Valid = $false; Issues = @($_.Exception.Message) }
    }

    try {
        $manifest = Get-GdSBackupManifest -EntryPath $BackupPath
        $cfg = Get-GdSConfig
        $adapter = Get-GdSGameAdapter
        $save = Get-GdSWorldSaveFilesForConfig -ServerName (Get-GdSActiveServerName) -Config $cfg -Adapter $adapter
        $save = Resolve-GdSBackupSaveFiles -Adapter $adapter -Config $cfg -Save $save -BackupFolder $work.Path

        foreach ($f in $save.MainFiles) {
            $filePath = Join-Path $work.Path $f
            if (-not (Test-Path -LiteralPath $filePath)) {
                $issues.Add("$f`: fichier manquant dans la sauvegarde")
                continue
            }
            if (-not (& $adapter.TestSaveFileValid $filePath)) {
                $issues.Add("$f`: fichier invalide/tronque")
                continue
            }
            if ($manifest -and $manifest.MainFileHashes -and $manifest.MainFileHashes.PSObject.Properties[$f]) {
                $recordedHash = $manifest.MainFileHashes.$f
                $actualHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash
                if ($recordedHash -and $recordedHash -ne $actualHash) {
                    $issues.Add("$f`: hash different de celui enregistre a la creation (corruption survenue apres coup ?)")
                }
            }
        }

        $playersPath = Join-Path $work.Path 'PlayerFiles'
        if (Test-Path $playersPath) {
            $filters = @($save.PlayerFilesFilter)
            $playerFiles = Get-ChildItem -LiteralPath $playersPath -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $name = $_.Name; $filters | Where-Object { $name -like $_ } }
            if ($manifest -and $manifest.PlayersFileCount -and $playerFiles.Count -ne $manifest.PlayersFileCount) {
                $issues.Add("Fichiers par-joueur: $($playerFiles.Count) trouve(s), $($manifest.PlayersFileCount) attendu(s) selon le manifeste.")
            }
            if ($Deep) {
                foreach ($pf in $playerFiles) {
                    if (-not (& $adapter.TestSaveFileValid $pf.FullName)) { $issues.Add("PlayerFiles\$($pf.Name): fichier invalide/tronque") }
                }
            }
        }
    } finally {
        if ($work.IsTemp) { Remove-Item -LiteralPath $work.Path -Recurse -Force -ErrorAction SilentlyContinue }
    }

    [PSCustomObject]@{
        Path   = $BackupPath
        Valid  = ($issues.Count -eq 0)
        Issues = @($issues)
    }
}

function Test-AllGdSBackups {
    param([switch]$Deep)
    Get-GdSBackupEntryPaths | ForEach-Object { Test-GdSBackupIntegrity -BackupPath $_ -Deep:$Deep }
}

function Restore-GdSBackup {
    param(
        [Parameter(Mandatory)][string]$BackupPath,
        [switch]$StopServerIfRunning,
        [switch]$Force
    )
    $cfg = Get-GdSConfig
    if (-not $Force) {
        $integrity = Test-GdSBackupIntegrity -BackupPath $BackupPath
        if (-not $integrity.Valid) {
            throw "Sauvegarde potentiellement corrompue : $($integrity.Issues -join '; '). Utilise -Force pour restaurer quand meme."
        }
    }

    $adapter = Get-GdSGameAdapter
    $save = Get-GdSWorldSaveFilesForConfig -ServerName (Get-GdSActiveServerName) -Config $cfg -Adapter $adapter
    $work = Get-GdSBackupWorkingFolder -EntryPath $BackupPath
    try {
        $save = Resolve-GdSBackupSaveFiles -Adapter $adapter -Config $cfg -Save $save -BackupFolder $work.Path
        $primaryFile = $save.MainFiles | Select-Object -First 1
        if (-not (Test-Path (Join-Path $work.Path $primaryFile))) {
            throw "Sauvegarde invalide ($primaryFile manquant) : $BackupPath"
        }

        $status = Get-GdSServerStatus
        if ($status.Running) {
            if (-not $StopServerIfRunning) {
                throw "Le serveur tourne encore. Arrete-le avant de restaurer (ou relance avec l'arret automatique)."
            }
            # L'echec d'arret n'etait pas verifie : la restauration continuait et copiait par-dessus
            # un monde encore en cours d'ecriture par le serveur (copie tronquee/incoherente).
            $stopResult = Stop-GdSServer -Graceful -WaitSeconds 20
            if (-not $stopResult.Success) {
                throw "Impossible d'arreter le serveur avant la restauration : $($stopResult.Message)"
            }
        }

        $safety = New-GdSBackup -Trigger PreRestore

        $dest = $save.SourceDir
        foreach ($f in $save.MainFiles) {
            $srcFile = Join-Path $work.Path $f
            if (Test-Path -LiteralPath $srcFile) {
                Copy-Item -LiteralPath $srcFile -Destination (Join-Path $dest $f) -Force
            }
        }

        $playersBackup = Join-Path $work.Path 'PlayerFiles'
        if ($save.PlayerFilesDir -and (Test-Path $playersBackup)) {
            $filters = @($save.PlayerFilesFilter)
            $playerFilesFlat = $save.PSObject.Properties['PlayerFilesFlat'] -and [bool]$save.PlayerFilesFlat
            $backupPlayerFiles = @(Get-ChildItem -LiteralPath $playersBackup -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $name = $_.Name; $filters | Where-Object { $name -like $_ } })
            # ARK range le .ark principal et les fichiers joueur dans le meme dossier. Un
            # robocopy /MIR de PlayerFiles vers ce dossier supprimerait le .ark juste restaure.
            # On miroir donc seulement les motifs joueur declares par l'adaptateur, meme si la
            # sauvegarde ne contient aucun fichier joueur, pour retirer les profils orphelins.
            Get-ChildItem -LiteralPath $save.PlayerFilesDir -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $name = $_.Name; $filters | Where-Object { $name -like $_ } } |
                Remove-Item -Force -ErrorAction SilentlyContinue

            if ($backupPlayerFiles.Count -gt 0) {
                if ($playerFilesFlat) {
                    $duplicates = @($backupPlayerFiles | Group-Object Name | Where-Object Count -gt 1)
                    if ($duplicates.Count -gt 0) {
                        throw "Sauvegarde ARK ambigue: plusieurs copies du meme fichier joueur ($($duplicates.Name -join ', '))."
                    }
                }
                foreach ($pf in $backupPlayerFiles) {
                    # ARK exige un stockage plat a la racine de SavedArks\<MapName>. Une ancienne
                    # sauvegarde peut contenir PlayerFiles\PlayerFiles\<EOS>.arkprofile a la suite
                    # d'une restauration fautive : on aplatit volontairement par nom de fichier.
                    $relative = if ($playerFilesFlat) {
                        $pf.Name
                    } else {
                        $pf.FullName.Substring($playersBackup.Length).TrimStart('\', '/')
                    }
                    $destFile = Join-Path $save.PlayerFilesDir $relative
                    $destDir = Split-Path -Parent $destFile
                    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $pf.FullName -Destination $destFile -Force
                }
            }
        }

        [PSCustomObject]@{ Success = $true; SafetyBackupPath = $safety.Path }
    } finally {
        if ($work.IsTemp) { Remove-Item -LiteralPath $work.Path -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Clear-GdSArkCurrentSave {
    <#
      Vide la carte ARK active sans toucher au dossier des sauvegardes. Cree toujours une
      sauvegarde de securite avant suppression pour permettre un retour depuis l'onglet
      Sauvegardes. ARK doit etre arrete avant l'effacement, sinon il peut reecrire le monde en
      memoire a l'arret et annuler le vidage.
    #>
    param([switch]$StopServerIfRunning)

    if ((Get-GdSActiveGameName) -ne 'ArkAscended') {
        throw "Cette action est disponible seulement pour ARK: Survival Ascended."
    }

    $cfg = Get-GdSConfig
    $adapter = Get-GdSGameAdapter
    $save = Get-GdSWorldSaveFilesForConfig -ServerName (Get-GdSActiveServerName) -Config $cfg -Adapter $adapter

    $status = Get-GdSServerStatus
    if ($status.Running) {
        if (-not $StopServerIfRunning) {
            throw "Le serveur tourne encore. Arrete-le avant de vider la carte (ou relance avec l'arret automatique)."
        }
        $stopResult = Stop-GdSServer -Graceful -WaitSeconds 20
        if (-not $stopResult.Success) {
            throw "Impossible d'arreter le serveur avant de vider la carte : $($stopResult.Message)"
        }
    }

    if (-not $save.SourceDir -or -not (Test-Path -LiteralPath $save.SourceDir)) {
        throw "Dossier de sauvegarde du monde introuvable: $($save.SourceDir)"
    }

    $safety = New-GdSBackup -Trigger PreClear
    if (-not $safety.Success) {
        throw "Sauvegarde de securite incomplete, vidage annule : $($safety.Errors -join '; ')"
    }

    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($f in $save.MainFiles) {
        $path = Join-Path $save.SourceDir $f
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
            $removed.Add($path)
        }
    }

    if ($save.PlayerFilesDir -and (Test-Path -LiteralPath $save.PlayerFilesDir)) {
        $filters = @($save.PlayerFilesFilter)
        Get-ChildItem -LiteralPath $save.PlayerFilesDir -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $name = $_.Name; $filters | Where-Object { $name -like $_ } } |
            ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                $removed.Add($_.FullName)
            }
    }

    [PSCustomObject]@{
        Success          = $true
        SafetyBackupPath = $safety.Path
        SourceDir        = $save.SourceDir
        RemovedFiles     = @($removed)
    }
}

function Remove-GdSBackup {
    param([Parameter(Mandatory)][string]$BackupPath)
    if (Test-Path -LiteralPath $BackupPath -PathType Container) {
        Remove-Item -LiteralPath $BackupPath -Recurse -Force
    } else {
        Remove-Item -LiteralPath $BackupPath -Force
    }
    $sidecar = Get-GdSBackupManifestPath -EntryPath $BackupPath
    if (Test-Path -LiteralPath $sidecar) { Remove-Item -LiteralPath $sidecar -Force -ErrorAction SilentlyContinue }
}

function Remove-ExpiredGdSBackups {
    param(
        [int]$RetentionDays = 7,
        [int]$MinKeep = 3
    )
    $cfg = Get-GdSConfig
    $limit = (Get-Date).AddDays(-1 * $RetentionDays)
    $all = @(Get-GdSBackups)
    $all | Select-Object -Skip $MinKeep | Where-Object { $_.Timestamp -lt $limit } | ForEach-Object {
        Remove-GdSBackup -BackupPath $_.Path
    }
    # nettoie les dossiers "jour" vides
    if ($cfg.BackupDir -and (Test-Path $cfg.BackupDir)) {
        Get-ChildItem -LiteralPath $cfg.BackupDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if (-not (Get-ChildItem $_.FullName -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $_.FullName -Force -Recurse
            }
        }
    }
}

# ---------------------------------------------------------------------------
# API REST du serveur (port RESTAPIPort, auth Basic admin:AdminPassword)
# ---------------------------------------------------------------------------

function Invoke-PalApi {
    param(
        [Parameter(Mandatory)][string]$Endpoint,
        [ValidateSet('GET','POST')][string]$Method = 'GET',
        [hashtable]$Body = $null,
        # Config du serveur cible. Le defaut actif conserve les appels UI historiques, tandis que
        # les adaptateurs et fonctions "For" doivent toujours passer -Cfg explicitement.
        $Cfg = (Get-GdSConfig),
        # 15s par defaut (actions explicites : kick/ban/shutdown/announce - mieux vaut attendre
        # qu'abandonner trop tot une action importante). Get-GdSServerPlayers (endpoint 'players',
        # sondee a CHAQUE tick du minuteur de 3s, voir GameAdapters.Palworld.GetPlayers) passe un
        # delai plus court explicitement - un appel qui bloque toujours 15s sur un chemin appele
        # toutes les 3s gelerait l'UI bien plus longtemps que l'intervalle lui-meme.
        [int]$TimeoutSec = 15
    )
    $settings = Get-PalWorldSettings -Path $Cfg.SettingsIniPath
    $enabled = $settings['RESTAPIEnabled'].Value
    if ($enabled -ne 'True') { throw "L'API REST n'est pas activee dans PalWorldSettings.ini (RESTAPIEnabled=False)." }

    $port = $settings['RESTAPIPort'].Value
    $adminPassword = $settings['AdminPassword'].Value
    $pair = "admin:$adminPassword"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    $headers = @{ Authorization = "Basic $b64" }

    $uri = "http://127.0.0.1:$port/v1/api/$Endpoint"

    $params = @{
        Uri             = $uri
        Method          = $Method
        Headers         = $headers
        TimeoutSec      = $TimeoutSec
        ErrorAction     = 'Stop'
    }
    if ($Body) {
        $params.Body = ($Body | ConvertTo-Json)
        $params.ContentType = 'application/json'
    }

    Invoke-RestMethod @params
}

# ---------------------------------------------------------------------------
# Client RCON (protocole Source) - utilise par l'adaptateur ARK: Survival Ascended.
# Palworld n'utilise que son API REST ci-dessus ; ARK n'a pas d'equivalent REST et s'administre
# uniquement par RCON (demarrer/arreter/joueurs/kick/ban/chat). Implementation validee en
# conditions reelles (kick, ban, DoExit, ListPlayers) sur des serveurs ARK de production le
# 2026-08-24 avant d'etre portee ici.
# ---------------------------------------------------------------------------

function Invoke-GdSRcon {
    param(
        [Parameter(Mandatory)][string]$ServerHost,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)][string]$Command,
        [int]$TimeoutMs = 4000
    )
    $SERVERDATA_AUTH = 3
    $SERVERDATA_EXECCOMMAND = 2

    function New-PalRconPacket([int]$Id, [int]$Type, [string]$Body) {
        # Construit UN SEUL tableau byte[] des le depart (plutot que concatener header+payload
        # avec l'operateur + de PowerShell, qui peut produire un Object[] boxe au lieu d'un vrai
        # byte[] et faire echouer NetworkStream.Write a l'execution).
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $payloadLength = 8 + $bodyBytes.Length + 2
        $packet = New-Object byte[] (4 + $payloadLength)
        [BitConverter]::GetBytes($payloadLength).CopyTo($packet, 0)
        [BitConverter]::GetBytes($Id).CopyTo($packet, 4)
        [BitConverter]::GetBytes($Type).CopyTo($packet, 8)
        $bodyBytes.CopyTo($packet, 12)
        # La virgule unaire empeche PowerShell d'enumerer le tableau au passage dans le flux de
        # sortie de la fonction (sinon il ressort cote appelant comme Object[] au lieu du vrai
        # byte[] necessaire a NetworkStream.Write - meme piege que Write-JsonResult ailleurs
        # dans ce projet).
        return ,$packet
    }

    function Read-PalRconPacket($Stream, [int]$TimeoutMs) {
        $Stream.ReadTimeout = $TimeoutMs
        $lenBuf = New-Object byte[] 4
        $read = 0
        while ($read -lt 4) {
            $n = $Stream.Read($lenBuf, $read, 4 - $read)
            if ($n -le 0) { throw "Connexion RCON fermee (entete)." }
            $read += $n
        }
        $len = [BitConverter]::ToInt32($lenBuf, 0)
        $payload = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) {
            $n = $Stream.Read($payload, $read, $len - $read)
            if ($n -le 0) { throw "Connexion RCON fermee (corps)." }
            $read += $n
        }
        [PSCustomObject]@{
            Id   = [BitConverter]::ToInt32($payload, 0)
            Type = [BitConverter]::ToInt32($payload, 4)
            Body = [System.Text.Encoding]::UTF8.GetString($payload, 8, $len - 10)
        }
    }

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connectTask = $client.ConnectAsync($ServerHost, $Port)
        if (-not $connectTask.Wait($TimeoutMs)) { throw "Delai de connexion RCON depasse ($ServerHost`:$Port)." }
        $stream = $client.GetStream()

        $authPkt = New-PalRconPacket -Id 1 -Type $SERVERDATA_AUTH -Body $Password
        $stream.Write($authPkt, 0, $authPkt.Length)
        $authResp = Read-PalRconPacket -Stream $stream -TimeoutMs $TimeoutMs
        if ($authResp.Id -ne 1) { throw "Authentification RCON refusee (mot de passe incorrect ?)." }

        $cmdPkt = New-PalRconPacket -Id 2 -Type $SERVERDATA_EXECCOMMAND -Body $Command
        $stream.Write($cmdPkt, 0, $cmdPkt.Length)
        $resp = Read-PalRconPacket -Stream $stream -TimeoutMs $TimeoutMs
        return $resp.Body
    } finally {
        $client.Close()
    }
}

function Read-GdSIniKeyValue {
    <# Lecture simple cle=valeur dans un .ini standard (ARK GameUserSettings.ini) - equivalent du
       parsing deja valide cote un site web externe (readIniValue). Ne gere pas les sections, juste la
       premiere occurrence de la cle dans tout le fichier (suffisant : ARK ne repete pas ces cles
       entre sections). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $content = Get-Content -LiteralPath $Path -Raw
    $m = [regex]::Match($content, "(?m)^[ \t]*$([regex]::Escape($Key))[ \t]*=[ \t]*(?:""([^""\r\n]*)""|([^\r\n]*))")
    if ($m.Success) {
        if ($m.Groups[1].Success) { return $m.Groups[1].Value }
        return $m.Groups[2].Value.Trim()
    }
    return $null
}

function Set-GdSIniKeyValue {
    <# Ecrit cle=valeur dans une section d'un .ini standard (cree le fichier/dossier/section/cle
       au besoin) - utilise pour pre-configurer avant le tout premier demarrage d'un profil neuf
       les champs qu'ARK n'accepte QUE via le .ini (jamais en argument de ligne de commande),
       comme ServerAdminPassword. Ne fait que remplacer/ajouter la cle - laisse tout le reste du
       fichier intact. #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][string]$Key,
        # AllowEmptyString necessaire depuis le mirroir ActiveMods (ARK, voir GetStartCommand) :
        # une liste de mods vide doit pouvoir ecrire "ActiveMods=" (efface une ancienne valeur),
        # ce qu'un [string] Mandatory sans cet attribut rejette (PowerShell traite une chaine vide
        # comme "aucune valeur fournie" pour un parametre Mandatory).
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # IMPORTANT : envelopper tout le if/else dans @(...) - sinon un bloc qui ne produit aucun objet
    # (fichier absent) fait que $lines devient $null (pas un tableau vide), et le += suivant fait
    # alors de la CONCATENATION DE CHAINES au lieu d'un ajout au tableau (bug reel trouve et
    # corrige en testant ce cas precis avant toute utilisation reelle).
    $lines = @(if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path })

    $sectionHeader = "[$Section]"
    $sectionIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim() -eq $sectionHeader) { $sectionIdx = $i; break }
    }

    if ($sectionIdx -eq -1) {
        $lines += $sectionHeader
        $lines += "$Key=$Value"
    } else {
        $keyIdx = -1
        for ($i = $sectionIdx + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\[') { break }
            if ($lines[$i] -match "^$([regex]::Escape($Key))=") { $keyIdx = $i; break }
        }
        if ($keyIdx -eq -1) {
            $newLines = New-Object System.Collections.Generic.List[string]
            $newLines.AddRange([string[]]$lines[0..$sectionIdx])
            $newLines.Add("$Key=$Value")
            if (($sectionIdx + 1) -le ($lines.Count - 1)) {
                $newLines.AddRange([string[]]$lines[($sectionIdx + 1)..($lines.Count - 1)])
            }
            $lines = $newLines.ToArray()
        } else {
            $lines[$keyIdx] = "$Key=$Value"
        }
    }
    # Garde-fou anti-blocage : un attribut ReadOnly pose sur le .ini (edition manuelle, sync,
    # antivirus...) fait echouer Set-Content avec "acces refuse" et bloque tout demarrage/anticrash
    # (incident Island 2026-09-05 : serveur down ~3h, relance en boucle KO). On le retire avant d'ecrire.
    if (Test-Path -LiteralPath $Path) {
        $existingIni = Get-Item -LiteralPath $Path -Force
        if ($existingIni.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
            Set-ItemProperty -LiteralPath $Path -Name IsReadOnly -Value $false
        }
    }
    Set-Content -LiteralPath $Path -Value $lines -Encoding UTF8
}

function Get-GdSArkIniPath {
    param($Cfg)
    if ($Cfg.SettingsIniPath) { return $Cfg.SettingsIniPath }
    Join-Path $Cfg.ServerDir 'ShooterGame\Saved\Config\WindowsServer\GameUserSettings.ini'
}

function Get-GdSArkGameIniPath {
    <# Game.ini (regles de jeu - multiplicateurs de stats dino, points d'engramme, overrides de
       supply crate, etc.) vit dans le meme dossier que GameUserSettings.ini, jamais renseigne
       dans config.json (contrairement a SettingsIniPath) car il n'y a qu'un seul emplacement
       possible pour ce fichier. #>
    param($Cfg)
    Join-Path (Split-Path -Parent (Get-GdSArkIniPath -Cfg $Cfg)) 'Game.ini'
}

function Apply-GdSArkPreStartIniSettings {
    <# Rejoue des reglages .ini critiques juste avant chaque demarrage ARK. Utile pour les mods
       qui regenerent parfois leurs valeurs par defaut au cycle d'arret/demarrage : le profil peut
       declarer les cles a forcer sans durcir un mod precis dans le code. #>
    param($Cfg)
    if (-not $Cfg -or -not $Cfg.PSObject.Properties['ArkPreStartIniSettings']) { return }

    foreach ($setting in @($Cfg.ArkPreStartIniSettings)) {
        if (-not $setting) { continue }
        if (-not $setting.PSObject.Properties['Section'] -or -not $setting.Section) { continue }
        if (-not $setting.PSObject.Properties['Key'] -or -not $setting.Key) { continue }
        $value = ''
        if ($setting.PSObject.Properties['Value'] -and $null -ne $setting.Value) {
            $value = [string]$setting.Value
        }

        $file = if ($setting.PSObject.Properties['File'] -and $setting.File) { [string]$setting.File } else { 'GameUserSettings' }
        $path = switch -Regex ($file) {
            '^(Game|Game\.ini|GameIni)$' { Get-GdSArkGameIniPath -Cfg $Cfg; break }
            default { Get-GdSArkIniPath -Cfg $Cfg }
        }
        Set-GdSIniKeyValue -Path $path -Section ([string]$setting.Section) -Key ([string]$setting.Key) -Value $value
    }
}

function Get-GdSArkStackableItemCatalog {
    <# Catalogue local/offline pour l'assistant Game.ini. Les noms francais verifies sur cette
       machine gardent priorite; l'instantane assets\ark-stackable-items.csv complete la liste avec
       les objets empilables publies par le Wiki officiel de la communaute ARK. #>
    $items = @(
        @{ ClassString='PrimalItemResource_Wood_C'; NameFr='Bois'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Thatch_C'; NameFr='Chaume'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Stone_C'; NameFr='Pierre'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Flint_C'; NameFr='Silex'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Fibers_C'; NameFr='Fibres'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Hide_C'; NameFr='Peau'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Chitin_C'; NameFr='Chitine'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Keratin_C'; NameFr='Keratine'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_ChitinPaste_C'; NameFr='Ciment'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Metal_C'; NameFr='Metal brut'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_MetalIngot_C'; NameFr='Lingot de metal'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_ScrapMetal_C'; NameFr='Ferraille'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_ScrapMetalIngot_C'; NameFr='Lingot de ferraille'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Crystal_C'; NameFr='Cristal'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Obsidian_C'; NameFr='Obsidienne'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Oil_C'; NameFr='Huile'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Gasoline_C'; NameFr='Essence'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Charcoal_C'; NameFr='Charbon'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Sparkpowder_C'; NameFr='Poudre etincelante'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Gunpowder_C'; NameFr='Poudre a canon'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Polymer_C'; NameFr='Polymere'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Polymer_Organic_C'; NameFr='Polymere organique'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_CorruptedPolymer_C'; NameFr='Polymere corrompu'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Electronics_C'; NameFr='Electronique'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_BlackPearl_C'; NameFr='Perle noire'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Silicate_C'; NameFr='Silicate'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Silicon_C'; NameFr='Silice'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Sulfur_C'; NameFr='Soufre'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Gas_C'; NameFr='Gaz congele'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Sand_C'; NameFr='Sable'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Clay_C'; NameFr='Argile'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Silk_C'; NameFr='Soie'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Wool_C'; NameFr='Laine'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Pelt_C'; NameFr='Fourrure'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_FungalWood_C'; NameFr='Bois fongique'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Sap_C'; NameFr='Seve'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_RareFlower_C'; NameFr='Fleur rare'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_RareMushroom_C'; NameFr='Champignon rare'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_CommonMushroom_C'; NameFr='Champignon commun'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_AmmoniteBlood_C'; NameFr='Bile ammonite'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_AnglerGel_C'; NameFr='Gel de baudroie'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_LeechBlood_C'; NameFr='Sang de sangsue'; Category='Ressource' }
        @{ ClassString='PrimalItemResource_Element_C'; NameFr='Element'; Category='Element' }
        @{ ClassString='PrimalItemResource_ElementShard_C'; NameFr='Fragment d element'; Category='Element' }
        @{ ClassString='PrimalItemResource_ElementDustFromShards_C'; NameFr='Poussiere d element'; Category='Element' }
        @{ ClassString='PrimalItemResource_Gem_BioLum_C'; NameFr='Gemme bleue'; Category='Aberration' }
        @{ ClassString='PrimalItemResource_Gem_Fertile_C'; NameFr='Gemme verte'; Category='Aberration' }
        @{ ClassString='PrimalItemResource_Gem_Element_C'; NameFr='Gemme rouge'; Category='Aberration' }
        @{ ClassString='PrimalItemConsumable_Narcotic_C'; NameFr='Narcotique'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_BugRepellant_C'; NameFr='Repulsif insectes'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_CureLow_C'; NameFr='Antidote mineur'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_HealSoup_C'; NameFr='Bouillon medical'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_Honey_C'; NameFr='Miel'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_NamelessVenom_C'; NameFr='Venin de Nameless'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_JellyVenom_C'; NameFr='Bio-toxine'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_TheHorn_C'; NameFr='Corne'; Category='Consommable' }
        @{ ClassString='PrimalItemConsumable_SweetVeggieCake_C'; NameFr='Gateau vegetal'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_RawMeat_C'; NameFr='Viande crue'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_RawPrimeMeat_C'; NameFr='Viande prime crue'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_RawMutton_C'; NameFr='Mouton cru'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_RawMeat_Fish_C'; NameFr='Poisson cru'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_RawPrimeMeat_Fish_C'; NameFr='Poisson prime cru'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedMeat_C'; NameFr='Viande cuite'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedPrimeMeat_C'; NameFr='Viande prime cuite'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedLambChop_C'; NameFr='Cotelette cuite'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedMeat_Fish_C'; NameFr='Poisson cuit'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedPrimeMeat_Fish_C'; NameFr='Poisson prime cuit'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedMeat_Jerky_C'; NameFr='Viande sechee'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_CookedPrimeMeat_Jerky_C'; NameFr='Viande prime sechee'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_SpoiledMeat_C'; NameFr='Viande avariee'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_Veggie_Savoroot_C'; NameFr='Savoroot'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_Veggie_Longrass_C'; NameFr='Longrass'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_Veggie_Rockarrot_C'; NameFr='Rockarrot'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_Veggie_Citronal_C'; NameFr='Citronal'; Category='Nourriture' }
        @{ ClassString='PrimalItemConsumable_Berry_Amarberry_C'; NameFr='Amarberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Azulberry_C'; NameFr='Azulberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Tintoberry_C'; NameFr='Tintoberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Cianberry_C'; NameFr='Cianberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Magenberry_C'; NameFr='Magenberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Verdberry_C'; NameFr='Verdberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Mejoberry_C'; NameFr='Mejoberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Stimberry_C'; NameFr='Stimberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Berry_Narcoberry_C'; NameFr='Narcoberry'; Category='Baie' }
        @{ ClassString='PrimalItemConsumable_Mushroom_Aquatic_C'; NameFr='Champignon aquatic'; Category='Aberration' }
        @{ ClassString='PrimalItemConsumable_Mushroom_Ascerbic_C'; NameFr='Champignon ascerbic'; Category='Aberration' }
        @{ ClassString='PrimalItemConsumable_Mushroom_Auric_C'; NameFr='Champignon auric'; Category='Aberration' }
        @{ ClassString='PrimalItemAmmo_SimpleShotgunBullet_C'; NameFr='Cartouche fusil simple'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_AdvancedRifleBullet_C'; NameFr='Balle avancee'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_AdvancedSniperBullet_C'; NameFr='Balle sniper avancee'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_RefinedTranqDart_C'; NameFr='Flechette tranquillisante amelioree'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_TranqDart_C'; NameFr='Flechette tranquillisante'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_ArrowStone_C'; NameFr='Fleche pierre'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_ArrowFlame_C'; NameFr='Fleche enflammee'; Category='Munition' }
        @{ ClassString='PrimalItemAmmo_CompoundBowArrow_C'; NameFr='Fleche arc compose'; Category='Munition' }
        @{ ClassString='PrimalItemStructure_Turret_C'; NameFr='Tourelle auto'; Category='Structure' }
        @{ ClassString='PrimalItemStructure_HeavyTurret_C'; NameFr='Tourelle lourde'; Category='Structure' }
        @{ ClassString='PrimalItemStructure_TurretTek_C'; NameFr='Tourelle Tek'; Category='Structure' }
    )
    $catalog = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    # En anglais : nom officiel du jeu (assets\ark-stackable-items.csv, sinon cette petite liste).
    # La classe (ce que GDS ecrit dans Game.ini) ne change jamais.
    $english = Test-GdSUiTranslated
    $nameEn = @{}
    if ($english) {
        $nameEn = @{
            PrimalItemConsumable_Honey_C = 'Giant Bee Honey'
            PrimalItemConsumable_NamelessVenom_C = 'Nameless Venom'
            PrimalItemConsumable_RawPrimeMeat_C = 'Raw Prime Meat'
            PrimalItemConsumable_RawMutton_C = 'Raw Mutton'
            PrimalItemConsumable_RawPrimeMeat_Fish_C = 'Raw Prime Fish Meat'
            PrimalItemConsumable_Berry_Cianberry_C = 'Cianberry'
            PrimalItemConsumable_Berry_Magenberry_C = 'Magenberry'
            PrimalItemConsumable_Berry_Verdberry_C = 'Verdberry'
            PrimalItemStructure_Turret_C = 'Auto Turret'
            PrimalItemStructure_HeavyTurret_C = 'Heavy Auto Turret'
            PrimalItemStructure_TurretTek_C = 'Tek Turret'
        }
        $csvPath = Join-Path $PSScriptRoot '..\assets\ark-stackable-items.csv'
        if (Test-Path -LiteralPath $csvPath) {
            foreach ($row in @(Import-Csv -LiteralPath $csvPath)) {
                if ($row.ClassString -and $row.Name -and -not $nameEn.ContainsKey([string]$row.ClassString)) { $nameEn[[string]$row.ClassString] = [string]$row.Name }
            }
        }
    }
    foreach ($item in $items) {
        $shown = if ($english -and $nameEn.ContainsKey([string]$item.ClassString)) { $nameEn[[string]$item.ClassString] } else { $item.NameFr }
        $cat = Get-GdST $item.Category
        $catalog.Add([PSCustomObject]@{
            ClassString = $item.ClassString
            NameFr      = $shown
            Category    = $cat
            DefaultStack = $null
            Display     = "$shown - $($item.ClassString)"
            SearchText  = "$shown $($item.NameFr) $cat $($item.ClassString)"
        })
        $seen[[string]$item.ClassString] = $true
    }

    $nameFrOverrides = @{
        PrimalItemResource_PreservingSalt_C = 'Sel de conservation'
        PrimalItemResource_RawSalt_C = 'Sel brut'
    }
    $catalogPath = Join-Path $PSScriptRoot '..\assets\ark-stackable-items.csv'
    if (Test-Path -LiteralPath $catalogPath) {
        foreach ($item in @(Import-Csv -LiteralPath $catalogPath)) {
            $classString = [string]$item.ClassString
            if ($classString -notmatch '^PrimalItem[A-Za-z0-9_]+_C$' -or $seen.ContainsKey($classString)) { continue }
            $name = [string]$item.Name
            $nameFr = if (-not $english -and $nameFrOverrides.ContainsKey($classString)) { $nameFrOverrides[$classString] } else { $name }
            $category = [string]$item.Category
            $catalog.Add([PSCustomObject]@{
                ClassString = $classString
                NameFr      = $nameFr
                Category    = $category
                DefaultStack = [int]$item.DefaultStack
                Display     = if ($nameFr -ne $name) { "$nameFr / $name [$category] - $classString" } else { "$name [$category] - $classString" }
                SearchText  = "$nameFr $name $category $classString"
            })
            $seen[$classString] = $true
        }
    }

    @($catalog | Sort-Object Category, NameFr, ClassString)
}

function Get-GdSArkEngramCatalog {
    <# Instantane local des classes EngramEntry connues. Le ComboBox reste editable pour permettre
       les engrammes de mods qui ne figurent pas dans le catalogue officiel. #>
    # WPF accepte mal, via un Binding Image.Source, les chemins absolus qui contiennent encore
    # un segment ".." (Test-Path les accepte pourtant). Normaliser ici garantit que les cartes
    # de la galerie recoivent une vraie source d'image plutot qu'un cadre vide.
    $catalogPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\assets\ark-engram-entries.csv'))
    if (-not (Test-Path -LiteralPath $catalogPath)) { return @() }

    $assetRoot = [IO.Path]::GetFullPath((Split-Path -Parent $catalogPath))
    $fallbackIcon = Join-Path $assetRoot 'icon-ark.png'
    $english = Test-GdSUiTranslated
    @(Import-Csv -LiteralPath $catalogPath | ForEach-Object {
        $classString = [string]$_.EngramClass
        if ($classString -match '^EngramEntry_[A-Za-z0-9_]+_C$') {
            $name = [string]$_.Name
            $nameFr = [string]$_.NameFr
            $level = [string]$_.RequiredLevel
            $iconPath = ''
            if ([string]$_.IconFile) {
                $candidateIcon = Join-Path $assetRoot ([string]$_.IconFile -replace '/', '\')
                if (Test-Path -LiteralPath $candidateIcon) { $iconPath = $candidateIcon }
            }
            if (-not $iconPath -and (Test-Path -LiteralPath $fallbackIcon)) { $iconPath = $fallbackIcon }
            # En anglais : le nom officiel du jeu (colonne Name), sans le nom francais.
            $friendlyName = if ($nameFr -and -not $english) { $nameFr } else { $name }
            $subtitleParts = New-Object System.Collections.Generic.List[string]
            if ($nameFr -and $nameFr -ne $name -and -not $english) { $subtitleParts.Add($name) }
            if ($level -match '^\d+$') { $subtitleParts.Add((Get-GdST "Niveau $level")) }
            [PSCustomObject]@{
                EngramClass   = $classString
                Name          = $name
                NameFr        = $nameFr
                FriendlyName  = $friendlyName
                RequiredLevel = $level
                IconPath      = $iconPath
                IconUri       = if ($iconPath) { [Uri]$iconPath } else { $null }
                Subtitle      = ($subtitleParts -join ' - ')
                SearchText    = "$friendlyName $name $nameFr $classString"
                Display       = if ($english) {
                    if ($level -match '^\d+$') { "$name (level $level) - $classString" } else { "$name - $classString" }
                } elseif ($level -match '^\d+$') {
                    "$friendlyName (niveau $level) - $name - $classString"
                } else {
                    "$friendlyName - $name - $classString"
                }
            }
        }
    } | Sort-Object Name, EngramClass)
}

function Get-GdSArkStatMultiplierGroups {
    @(
        [PSCustomObject]@{ Prefix='PerLevelStatsMultiplier_Player'; Label=(Get-GdST 'Joueur - gain par niveau'); Display="$(Get-GdST 'Joueur - gain par niveau') (PerLevelStatsMultiplier_Player)" }
        [PSCustomObject]@{ Prefix='PlayerBaseStatMultipliers'; Label=(Get-GdST 'Joueur - stat de base'); Display="$(Get-GdST 'Joueur - stat de base') (PlayerBaseStatMultipliers)" }
        [PSCustomObject]@{ Prefix='PerLevelStatsMultiplier_DinoWild'; Label=(Get-GdST 'Dino sauvage - gain par niveau'); Display="$(Get-GdST 'Dino sauvage - gain par niveau') (PerLevelStatsMultiplier_DinoWild)" }
        [PSCustomObject]@{ Prefix='PerLevelStatsMultiplier_DinoTamed'; Label=(Get-GdST 'Dino apprivoise - gain par niveau'); Display="$(Get-GdST 'Dino apprivoise - gain par niveau') (PerLevelStatsMultiplier_DinoTamed)" }
        [PSCustomObject]@{ Prefix='PerLevelStatsMultiplier_DinoTamed_Add'; Label=(Get-GdST 'Dino apprivoise - bonus additionnel'); Display="$(Get-GdST 'Dino apprivoise - bonus additionnel') (PerLevelStatsMultiplier_DinoTamed_Add)" }
        [PSCustomObject]@{ Prefix='PerLevelStatsMultiplier_DinoTamed_Affinity'; Label=(Get-GdST 'Dino apprivoise - bonus affinite/imprint'); Display="$(Get-GdST 'Dino apprivoise - bonus affinite/imprint') (PerLevelStatsMultiplier_DinoTamed_Affinity)" }
    )
}

function Get-GdSArkStatIndexCatalog {
    @(
        [PSCustomObject]@{ Index=0; LabelFr=(Get-GdST 'Vie'); Display="[0] $(Get-GdST 'Vie')"; Description=(Get-GdST 'Health / points de vie.') }
        [PSCustomObject]@{ Index=1; LabelFr=(Get-GdST 'Endurance'); Display="[1] $(Get-GdST 'Endurance')"; Description=(Get-GdST 'Stamina.') }
        [PSCustomObject]@{ Index=2; LabelFr=(Get-GdST 'Torpeur'); Display="[2] $(Get-GdST 'Torpeur')"; Description=(Get-GdST 'Torpidity / inconscience.') }
        [PSCustomObject]@{ Index=3; LabelFr=(Get-GdST 'Oxygene'); Display="[3] $(Get-GdST 'Oxygene')"; Description=(Get-GdST 'Oxygen.') }
        [PSCustomObject]@{ Index=4; LabelFr=(Get-GdST 'Nourriture'); Display="[4] $(Get-GdST 'Nourriture')"; Description=(Get-GdST 'Food.') }
        [PSCustomObject]@{ Index=5; LabelFr=(Get-GdST 'Eau'); Display="[5] $(Get-GdST 'Eau')"; Description=(Get-GdST 'Water.') }
        [PSCustomObject]@{ Index=6; LabelFr=(Get-GdST 'Temperature'); Display="[6] $(Get-GdST 'Temperature')"; Description=(Get-GdST 'Temperature interne.') }
        [PSCustomObject]@{ Index=7; LabelFr=(Get-GdST 'Poids'); Display="[7] $(Get-GdST 'Poids')"; Description=(Get-GdST 'Weight / capacite de transport.') }
        [PSCustomObject]@{ Index=8; LabelFr=(Get-GdST 'Degats melee'); Display="[8] $(Get-GdST 'Degats melee')"; Description=(Get-GdST 'Melee damage.') }
        [PSCustomObject]@{ Index=9; LabelFr=(Get-GdST 'Vitesse'); Display="[9] $(Get-GdST 'Vitesse')"; Description=(Get-GdST 'Movement speed.') }
        [PSCustomObject]@{ Index=10; LabelFr=(Get-GdST 'Resistance'); Display="[10] $(Get-GdST 'Resistance')"; Description=(Get-GdST 'Temperature fortitude / resistance.') }
        [PSCustomObject]@{ Index=11; LabelFr=(Get-GdST 'Craft'); Display="[11] $(Get-GdST 'Craft')"; Description=(Get-GdST 'Crafting speed pour le joueur; bonus special selon creature.') }
    )
}

function Add-GdSArkGameModeLine {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][string]$Line,
        [Parameter(Mandatory)][string]$MatchPattern
    )
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    $lines = New-Object System.Collections.Generic.List[string]
    if ($textValue.Length -gt 0) {
        foreach ($lineText in ($textValue -split "`r?`n")) { $lines.Add($lineText) }
    }

    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $MatchPattern) {
            $lines[$i] = $Line
            return ($lines.ToArray() -join "`r`n")
        }
    }

    $sectionPattern = '^\s*\[/Script/ShooterGame\.ShooterGameMode\]\s*$'
    $sectionIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $sectionPattern) { $sectionIdx = $i; break }
    }
    if ($sectionIdx -eq -1) {
        if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.Add('') }
        $lines.Add('[/Script/ShooterGame.ShooterGameMode]')
        $lines.Add($Line)
        return ($lines.ToArray() -join "`r`n")
    }

    $insertIdx = $lines.Count
    for ($i = $sectionIdx + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[') { $insertIdx = $i; break }
    }
    $lines.Insert($insertIdx, $Line)
    $lines.ToArray() -join "`r`n"
}

function Set-GdSArkStackOverrideText {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('^PrimalItem[A-Za-z0-9_]+_C$')][string]$ItemClassString,
        [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$MaxItemQuantity,
        [bool]$IgnoreMultiplier = $true
    )
    $ignoreText = if ($IgnoreMultiplier) { 'True' } else { 'False' }
    $line = "ConfigOverrideItemMaxQuantity=(ItemClassString=`"$ItemClassString`",Quantity=(MaxItemQuantity=$MaxItemQuantity,bIgnoreMultiplier=$ignoreText))"
    $pattern = '^\s*ConfigOverrideItemMaxQuantity=\(ItemClassString="' + [regex]::Escape($ItemClassString) + '"'
    Add-GdSArkGameModeLine -Text $Text -Line $line -MatchPattern $pattern
}

function Test-GdSArkStackOverrideTextPresent {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('^PrimalItem[A-Za-z0-9_]+_C$')][string]$ItemClassString
    )
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    $pattern = '(?im)^\s*ConfigOverrideItemMaxQuantity=\(ItemClassString="' + [regex]::Escape($ItemClassString) + '"'
    return [regex]::IsMatch($textValue, $pattern)
}

function Get-GdSArkMissingStackableItemCatalog {
    param(
        [AllowNull()][string]$GameIniText,
        [object[]]$Catalog = $null
    )
    $items = if ($Catalog) { @($Catalog) } else { @(Get-GdSArkStackableItemCatalog) }
    # Game.ini lu UNE fois (ensemble des classes deja surchargees) puis simple recherche par
    # element, au lieu d'une regex sur tout le texte pour chacun des 762 elements du catalogue
    # (~750 ms a chaque changement d'onglet ARK, mesure 2026-11-02). Meme regle que
    # Test-GdSArkStackOverrideTextPresent : debut de ligne, insensible a la casse, nom exact.
    $present = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $textValue = if ($null -eq $GameIniText) { '' } else { [string]$GameIniText }
    foreach ($m in [regex]::Matches($textValue, '(?im)^\s*ConfigOverrideItemMaxQuantity=\(ItemClassString="([^"]*)"')) {
        [void]$present.Add($m.Groups[1].Value)
    }
    @($items | Where-Object {
        $_.PSObject.Properties['ClassString'] -and -not $present.Contains([string]$_.ClassString)
    })
}

function Get-GdSArkIniPresentSettingKeys {
    <# Ensemble "section`nkey" (minuscules) des reglages Key=Value presents dans un texte .ini, avec
       EXACTEMENT la meme regle que Test-GdSArkIniSettingTextPresent (qui reste la reference) : seul
       le PREMIER bloc d'une section compte (un 2e bloc [Section] plus bas est ignore), une ligne qui
       commence par '[' termine le bloc, comparaison insensible a la casse. Sert a verifier les 362
       reglages du catalogue en une seule lecture du texte au lieu d'une par reglage (~390 ms a chaque
       changement d'onglet ARK, mesure 2026-11-02). #>
    param([AllowNull()][string]$Text)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    if ($textValue.Length -eq 0) { return , $set }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $current = $null
    foreach ($line in ($textValue -split "`r?`n")) {
        if ($line -match '^\s*\[') {
            $header = [regex]::Match($line, '^\s*\[(.*)\]\s*$')
            if ($header.Success) {
                $name = $header.Groups[1].Value
                if ($null -ne $current -and [string]::Equals($name, $current, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                if ($seen.Add($name)) { $current = $name } else { $current = $null }
            } else {
                $current = $null
            }
            continue
        }
        if ($null -eq $current) { continue }
        $key = [regex]::Match($line, '^\s*([A-Za-z0-9_]+)\s*=')
        if ($key.Success) { [void]$set.Add("$current`n$($key.Groups[1].Value)") }
    }
    , $set
}

function Set-GdSArkStatMultiplierText {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_]+$')][string]$Prefix,
        [Parameter(Mandatory)][ValidateRange(0,11)][int]$Index,
        [Parameter(Mandatory)][double]$Multiplier
    )
    $value = $Multiplier.ToString('0.######', [System.Globalization.CultureInfo]::InvariantCulture)
    $line = "$Prefix[$Index]=$value"
    $pattern = '^\s*' + [regex]::Escape($Prefix) + '\[' + $Index + '\]\s*='
    Add-GdSArkGameModeLine -Text $Text -Line $line -MatchPattern $pattern
}

function Set-GdSArkEngramHiddenText {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('^EngramEntry_[A-Za-z0-9_]+_C$')][string]$EngramClassName
    )
    $line = "OverrideNamedEngramEntries=(EngramClassName=`"$EngramClassName`",EngramHidden=True)"
    $pattern = '^\s*OverrideNamedEngramEntries=\(EngramClassName="' + [regex]::Escape($EngramClassName) + '"'
    Add-GdSArkGameModeLine -Text $Text -Line $line -MatchPattern $pattern
}

function Remove-GdSArkEngramOverrideText {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('^EngramEntry_[A-Za-z0-9_]+_C$')][string]$EngramClassName
    )
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    $pattern = '^\s*OverrideNamedEngramEntries=\(EngramClassName="' + [regex]::Escape($EngramClassName) + '"'
    @(($textValue -split "`r?`n") | Where-Object { $_ -notmatch $pattern }) -join "`r`n"
}

function Set-GdSArkIniSettingText {
    <# Ajoute/remplace "Key=Value" sous une SECTION donnee ([ServerSettings], [/Script/ShooterGame.ShooterGameMode]...)
       dans le texte d'un .ini ARK. Si la cle existe deja DANS la section -> remplacee ; sinon inseree en fin
       de section ; section creee en fin de fichier si absente. Generalise Add-GdSArkGameModeLine a n'importe
       quelle section (sert le catalogue de reglages : chaque reglage sait son fichier et sa section). #>
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_]+$')][string]$Key,
        [Parameter(Mandatory)][string]$Value
    )
    $line = "$Key=$Value"
    $lines = New-Object System.Collections.Generic.List[string]
    $tv = if ($null -eq $Text) { '' } else { [string]$Text }
    if ($tv.Length -gt 0) { foreach ($l in ($tv -split "`r?`n")) { $lines.Add($l) } }

    $secPattern = '^\s*\[' + [regex]::Escape($Section) + '\]\s*$'
    $keyPattern = '^\s*' + [regex]::Escape($Key) + '\s*='

    $secIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match $secPattern) { $secIdx = $i; break } }

    if ($secIdx -eq -1) {
        if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.Add('') }
        $lines.Add("[$Section]")
        $lines.Add($line)
        return ($lines.ToArray() -join "`r`n")
    }

    $endIdx = $lines.Count
    for ($i = $secIdx + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*\[') { $endIdx = $i; break } }
    for ($i = $secIdx + 1; $i -lt $endIdx; $i++) {
        if ($lines[$i] -match $keyPattern) { $lines[$i] = $line; return ($lines.ToArray() -join "`r`n") }
    }
    $lines.Insert($endIdx, $line)
    ($lines.ToArray() -join "`r`n")
}

function Test-GdSArkIniSettingTextPresent {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_]+$')][string]$Key
    )
    $lines = @()
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    if ($textValue.Length -gt 0) { $lines = @($textValue -split "`r?`n") }

    $secPattern = '^\s*\[' + [regex]::Escape($Section) + '\]\s*$'
    $keyPattern = '^\s*' + [regex]::Escape($Key) + '\s*='
    $inSection = $false
    foreach ($line in $lines) {
        if ($line -match $secPattern) { $inSection = $true; continue }
        if ($inSection -and $line -match '^\s*\[') { return $false }
        if ($inSection -and $line -match $keyPattern) { return $true }
    }
    $false
}

function Get-GdSArkIniSettingTextValue {
    <# Lit une valeur simple Key=Value dans une section precise d'un texte .ini sans toucher au disque. #>
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_]+$')][string]$Key
    )
    $lines = @()
    $textValue = if ($null -eq $Text) { '' } else { [string]$Text }
    if ($textValue.Length -gt 0) { $lines = @($textValue -split "`r?`n") }

    $secPattern = '^\s*\[' + [regex]::Escape($Section) + '\]\s*$'
    $keyPattern = '^\s*' + [regex]::Escape($Key) + '\s*='
    $inSection = $false
    foreach ($line in $lines) {
        if ($line -match $secPattern) { $inSection = $true; continue }
        if ($inSection -and $line -match '^\s*\[') { return $null }
        if ($inSection -and $line -match $keyPattern) {
            $equalsIndex = $line.IndexOf('=')
            if ($equalsIndex -ge 0) { return $line.Substring($equalsIndex + 1).Trim() }
        }
    }
    $null
}

function Get-GdSArkMissingConfigSettingCatalog {
    param(
        [AllowNull()][string]$GameUserSettingsText,
        [AllowNull()][string]$GameIniText,
        [object[]]$Catalog = $null
    )
    $settings = if ($Catalog) { @($Catalog) } else { @(Get-GdSArkConfigSettingCatalog) }
    @($settings | Where-Object {
        $targetText = if ($_.File -eq 'Game') { $GameIniText } else { $GameUserSettingsText }
        -not (Test-GdSArkIniSettingTextPresent -Text $targetText -Section ([string]$_.Section) -Key ([string]$_.Key))
    })
}

function Get-GdSArkConfigSettingCatalog {
    <# Catalogue hors ligne des reglages ARK a proposer a l'ajout. L'instantane maintenu sous
       assets\ark-config-settings.csv couvre les reglages simples documentes pour ASA; la petite
       liste FR ci-dessous enrichit les reglages les plus courants sans limiter le catalogue. #>
    $gus = 'ServerSettings'
    $mode = '/Script/ShooterGame.ShooterGameMode'
    $defs = @(
        # --- Taux / recolte / XP (GameUserSettings [ServerSettings]) ---
        @{ Key='XPMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Multiplicateur global de gain d''XP.' }
        @{ Key='TamingSpeedMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse d''apprivoisement (plus haut = plus rapide).' }
        @{ Key='HarvestAmountMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Quantite de ressources recoltees par coup.' }
        @{ Key='HarvestHealthMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='PV des noeuds de recolte (plus haut = plus de coups avant epuisement).' }
        @{ Key='ResourcesRespawnPeriodMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Delai de reapparition des ressources (plus BAS = plus rapide).' }
        @{ Key='DinoCountMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Densite de creatures sauvages sur la carte.' }
        @{ Key='DifficultyOffset'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Offset de difficulte (0 a 1).' }
        @{ Key='OverrideOfficialDifficulty'; File='GameUserSettings'; Section=$gus; Default='5.0'; DescFr='Niveau max des dinos sauvages (5.0 = niveau 150).' }
        @{ Key='MaxTamedDinos'; File='GameUserSettings'; Section=$gus; Default='5000'; DescFr='Nombre maximum de dinos apprivoises sur le serveur.' }
        # --- Joueur / dino : besoins vitaux et combat (GameUserSettings) ---
        @{ Key='PlayerCharacterFoodDrainMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse de perte de faim des joueurs.' }
        @{ Key='PlayerCharacterWaterDrainMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse de perte de soif des joueurs.' }
        @{ Key='PlayerCharacterStaminaDrainMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse de perte d''endurance des joueurs.' }
        @{ Key='PlayerCharacterHealthRecoveryMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse de regeneration des PV des joueurs.' }
        @{ Key='DinoCharacterFoodDrainMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Vitesse de perte de faim des dinos.' }
        @{ Key='PlayerDamageMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Degats infliges par les joueurs.' }
        @{ Key='PlayerResistanceMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Resistance des joueurs (plus BAS = moins de degats subis).' }
        @{ Key='DinoDamageMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Degats des dinos SAUVAGES.' }
        @{ Key='TamedDinoDamageMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Degats des dinos APPRIVOISES.' }
        @{ Key='TamedDinoResistanceMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Resistance des dinos apprivoises.' }
        @{ Key='StructureResistanceMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Resistance des structures (plus BAS = detruites plus vite).' }
        @{ Key='StructureDamageMultiplier'; File='GameUserSettings'; Section=$gus; Default='1.0'; DescFr='Degats infliges par les structures (tourelles, pieges...).' }
        # --- Regles serveur (GameUserSettings) ---
        @{ Key='ServerPVE'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='True = mode PvE (pas de combat entre joueurs).' }
        @{ Key='AllowThirdPersonPlayer'; File='GameUserSettings'; Section=$gus; Default='True'; DescFr='Autorise la vue a la 3e personne.' }
        @{ Key='ShowMapPlayerLocation'; File='GameUserSettings'; Section=$gus; Default='True'; DescFr='Affiche la position du joueur sur la carte.' }
        @{ Key='EnablePVPGamma'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='Autorise le reglage gamma (luminosite) en PvP.' }
        @{ Key='DisableStructureDecayPVE'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='True = les structures ne se degradent pas en PvE.' }
        @{ Key='AllowFlyerCarryPvE'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='Autorise les volants a transporter des creatures en PvE.' }
        @{ Key='AllowCaveBuildingPvE'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='Autorise la construction dans les grottes en PvE.' }
        @{ Key='ClampItemSpoilingTimes'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='Limite les temps de peremption (evite les valeurs aberrantes).' }
        @{ Key='KickIdlePlayersPeriod'; File='GameUserSettings'; Section=$gus; Default='3600'; DescFr='Delai (secondes) avant d''expulser un joueur inactif.' }
        @{ Key='AllowRaidDinoFeeding'; File='GameUserSettings'; Section=$gus; Default='False'; DescFr='Autorise a nourrir/garder les Titanosaures.' }
        # --- Reproduction / bebes (Game.ini [ShooterGameMode]) ---
        @{ Key='MatingIntervalMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Intervalle entre 2 accouplements (plus BAS = plus rapide).' }
        @{ Key='EggHatchSpeedMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Vitesse d''incubation/eclosion des oeufs.' }
        @{ Key='BabyMatureSpeedMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Vitesse de croissance des bebes.' }
        @{ Key='BabyCuddleIntervalMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Intervalle entre les calins d''empreinte (plus BAS = plus souvent).' }
        @{ Key='BabyImprintAmountMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Gain d''empreinte par calin.' }
        @{ Key='BabyFoodConsumptionSpeedMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Vitesse de consommation de nourriture des bebes.' }
        @{ Key='LayEggIntervalMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Intervalle de ponte des oeufs (plus BAS = plus d''oeufs).' }
        @{ Key='CropGrowthSpeedMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Vitesse de pousse des cultures.' }
        # --- Tribu / peremption / divers (Game.ini) ---
        @{ Key='MaxNumberOfPlayersInTribe'; File='Game'; Section=$mode; Default='0'; DescFr='Taille max d''une tribu (0 = illimite).' }
        @{ Key='bAllowUnlimitedRespecs'; File='Game'; Section=$mode; Default='False'; DescFr='True = mindwipe (reset de points) illimite.' }
        @{ Key='GlobalSpoilingTimeMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Duree avant peremption des aliments (plus haut = plus long).' }
        @{ Key='GlobalItemDecompositionTimeMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Duree avant disparition des sacs/objets au sol.' }
        @{ Key='CustomRecipeEffectivenessMultiplier'; File='Game'; Section=$mode; Default='1.0'; DescFr='Efficacite des recettes de cuisine personnalisees.' }
        @{ Key='bPvEAllowStructuresAtSupplyDrops'; File='Game'; Section=$mode; Default='False'; DescFr='Autorise a construire pres des largages (beacons) en PvE.' }
    )
    $byTarget = @{}
    $catalogPath = Join-Path $PSScriptRoot '..\assets\ark-config-settings.csv'
    if (Test-Path -LiteralPath $catalogPath) {
        foreach ($row in @(Import-Csv -LiteralPath $catalogPath)) {
            $file = [string]$row.File
            $section = [string]$row.Section
            $key = [string]$row.Key
            if ($file -notin @('Game', 'GameUserSettings') -or -not $section -or $key -notmatch '^[A-Za-z][A-Za-z0-9_]*$') { continue }
            $target = "$file`n$section`n$key"
            $byTarget[$target] = [PSCustomObject]@{
                Key           = $key
                File          = $file
                Section       = $section
                Default       = [string]$row.Default
                DescFr        = [string]$row.Description
                ValueType     = [string]$row.ValueType
                Compatibility = [string]$row.Compatibility
                Source        = [string]$row.SourcePage
            }
        }
    }

    # Les descriptions francaises verifiees gardent priorite sur le texte anglais de la source.
    $english = Test-GdSUiTranslated
    foreach ($d in $defs) {
        $target = "$($d.File)`n$($d.Section)`n$($d.Key)"
        $existing = $byTarget[$target]
        # En anglais, la description anglaise de la source (CSV) est gardee telle quelle.
        if ($english -and $existing -and $existing.DescFr) { continue }
        $byTarget[$target] = [PSCustomObject]@{
            Key           = $d.Key
            File          = $d.File
            Section       = $d.Section
            Default       = $d.Default
            DescFr        = (Get-GdST $d.DescFr)
            ValueType     = if ($existing) { [string]$existing.ValueType } else { '' }
            Compatibility = if ($existing) { [string]$existing.Compatibility } else { 'Confirmed' }
            Source        = if ($existing) { [string]$existing.Source } else { 'Catalogue GDS Jeux' }
        }
    }

    @($byTarget.Values | ForEach-Object {
        $fileLabel = if ($_.File -eq 'Game') { 'Game.ini' } else { 'GameUserSettings.ini' }
        $defaultLabel = if ([string]::IsNullOrWhiteSpace([string]$_.Default)) { (Get-GdST '<valeur requise>') } else { [string]$_.Default }
        $compatLabel = if ($_.Compatibility -eq 'Confirmed') { 'ASA' } else { 'ASA ?' }
        [PSCustomObject]@{
            Key           = $_.Key
            File          = $_.File
            Section       = $_.Section
            Default       = $_.Default
            DescFr        = $_.DescFr
            ValueType     = $_.ValueType
            Compatibility = $_.Compatibility
            Source        = $_.Source
            FileLabel     = $fileLabel
            SearchText    = "$($_.Key) $($_.DescFr) $($_.ValueType) $fileLabel $($_.Section)"
            Display       = "$($_.Key) = $defaultLabel  [$fileLabel / $($_.Section) / $compatLabel] - $($_.DescFr)"
        }
    } | Sort-Object File, Section, Key)
}

function Get-GdSArkAdminPassword {
    param($Cfg)
    $pass = Read-GdSIniKeyValue -Path (Get-GdSArkIniPath -Cfg $Cfg) -Key 'ServerAdminPassword'
    if ($pass) { return $pass }
    # Meme repli que Get-GdSArkRconPort : un profil configure via RawCommandLine ne pre-seme
    # jamais le .ini (voir GetStartCommand), donc un .ini modifie manuellement ou desynchronise
    # peut ne pas avoir ServerAdminPassword alors que la config du profil, elle, l'a.
    if ($Cfg.AdminPassword) { return $Cfg.AdminPassword }
    throw "ServerAdminPassword introuvable (ni dans le .ini, ni dans la config du profil)."
}

function Get-GdSArkBanListPath {
    <# Deux emplacements documentes selon la source (racine du dossier serveur, ou
       ShooterGame\Saved comme le reste des fichiers d'etat ARK - voir Get-GdSArkIniPath) -
       on retourne celui qui existe reellement, avec un repli sur la racine (celui que RCON
       BanPlayer semble utiliser en pratique) si aucun des deux n'existe encore. #>
    param($Cfg)
    $savedPath = Join-Path $Cfg.ServerDir 'ShooterGame\Saved\BanList.txt'
    if (Test-Path -LiteralPath $savedPath) { return $savedPath }
    $rootPath = Join-Path $Cfg.ServerDir 'BanList.txt'
    if (Test-Path -LiteralPath $rootPath) { return $rootPath }
    $rootPath
}

function Get-GdSArkRconPort {
    param($Cfg)
    $fromIni = Read-GdSIniKeyValue -Path (Get-GdSArkIniPath -Cfg $Cfg) -Key 'RCONPort'
    if ($fromIni) { return [int]$fromIni }
    if ($Cfg.RCONPort) { return [int]$Cfg.RCONPort }
    throw "Port RCON introuvable (ni dans le .ini, ni dans la config du profil)."
}

function Invoke-GdSArkSaveWorldForConfig {
    <# Force ARK a persister le monde et les profils avant une copie externe ou un arret.
       Le court delai laisse le serveur terminer les ecritures disque lancees par RCON. #>
    param(
        [Parameter(Mandatory)]$Cfg,
        [ValidateRange(0, 30)][int]$SettleSeconds = 2
    )
    $port = Get-GdSArkRconPort -Cfg $Cfg
    $pass = Get-GdSArkAdminPassword -Cfg $Cfg
    $response = Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'SaveWorld'
    if ($SettleSeconds -gt 0) { Start-Sleep -Seconds $SettleSeconds }
    $response
}

function Get-GdSConanEngineIniPath {
    <# Engine.ini - nom du serveur, Port/QueryPort (section [OnlineSubsystemSteam]/[URL]). #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\Engine.ini'
}

function Assert-GdSConanPortLayout {
    <# Conan reserve automatiquement le port UDP "Port + 1" pour son pinger interne; il ne faut
       donc pas reutiliser ce numero comme QueryPort Steam. QueryPort (Steam/Source A2S, UDP) doit
       aussi rester separe de RCONPort (administration RCON, TCP) pour eviter les diagnostics
       trompeurs dans les logs et les regles firewall. #>
    param($Port, $QueryPort, $RCONPort)
    if (-not $Port -or -not $QueryPort) { return }

    $gamePort = [int]$Port
    $steamQueryPort = [int]$QueryPort
    $reservedPingerPort = $gamePort + 1
    if ($steamQueryPort -eq $reservedPingerPort) {
        throw "Configuration Conan invalide: QueryPort=$steamQueryPort tombe sur le port reserve automatiquement par Conan (Port+1). Garde Port=$gamePort et choisis un QueryPort separe, par exemple 27034."
    }
    if ($RCONPort) {
        $rconPortNumber = [int]$RCONPort
        if ($steamQueryPort -eq $rconPortNumber) {
            throw "Configuration Conan invalide: QueryPort et RCONPort utilisent tous les deux $steamQueryPort. Garde un port Steam Query UDP separe du port RCON TCP."
        }
    }
}

function Get-GdSConanExecutablePath {
    <# Steam installe Conan avec ConanSandboxServer.exe a la racine; certaines installations
       exposent surtout le binaire Shipping sous ConanSandbox\Binaries\Win64. On choisit le
       chemin existant pour eviter un faux "Executable introuvable" au demarrage. #>
    param($Cfg)
    $rootExe = Join-Path $Cfg.ServerDir 'ConanSandboxServer.exe'
    if (Test-Path -LiteralPath $rootExe) { return $rootExe }

    $nestedExe = Join-Path $Cfg.ServerDir 'ConanSandbox\Binaries\Win64\ConanSandboxServer.exe'
    if (Test-Path -LiteralPath $nestedExe) { return $nestedExe }

    $shippingExe = Join-Path $Cfg.ServerDir 'ConanSandbox\Binaries\Win64\ConanSandboxServer-Win64-Shipping.exe'
    if (Test-Path -LiteralPath $shippingExe) { return $shippingExe }

    $rootExe
}

function Get-GdSConanGameIniPath {
    <# Game.ini - MaxPlayers ([/script/engine.gamesession]) et RCON ([RconPlugin]) - fichier
       separe d'Engine.ini ET de ServerSettings.ini, contrairement a ARK ou tout vit dans un seul
       .ini. #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\Game.ini'
}

function Get-GdSConanServerSettingsIniPath {
    <# ServerSettings.ini - AdminPassword (admin EN JEU, distinct du mot de passe RCON de
       Game.ini) et regles de jeu (PvP, nudite, etc.). #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\ServerSettings.ini'
}

function Get-GdSConanModListPath {
    param($Cfg)
    Join-Path $Cfg.ServerDir 'ConanSandbox\Mods\modlist.txt'
}

function Get-GdSConanRconPort {
    param($Cfg)
    $fromIni = Read-GdSIniKeyValue -Path (Get-GdSConanGameIniPath -Cfg $Cfg) -Key 'RconPort'
    if ($fromIni) { return [int]$fromIni }
    if ($Cfg.RCONPort) { return [int]$Cfg.RCONPort }
    throw "Port RCON introuvable (ni dans Game.ini, ni dans la config du profil)."
}

function Get-GdSConanRconPassword {
    <# Distinct de l'AdminPassword (voir Get-GdSConanAdminPassword) - Conan Exiles authentifie le
       RCON avec son propre mot de passe, jamais le mot de passe admin en jeu. #>
    param($Cfg)
    $pass = Read-GdSIniKeyValue -Path (Get-GdSConanGameIniPath -Cfg $Cfg) -Key 'RconPassword'
    if ($pass) { return $pass }
    if ($Cfg.RconPassword) { return $Cfg.RconPassword }
    throw "RconPassword introuvable (ni dans Game.ini, ni dans la config du profil)."
}

function Get-GdSConanAdminPassword {
    param($Cfg)
    $pass = Read-GdSIniKeyValue -Path (Get-GdSConanServerSettingsIniPath -Cfg $Cfg) -Key 'AdminPassword'
    if ($pass) { return $pass }
    if ($Cfg.AdminPassword) { return $Cfg.AdminPassword }
    throw "AdminPassword introuvable (ni dans ServerSettings.ini, ni dans la config du profil)."
}

function Get-GdSRustExecutablePath {
    <# Contrairement a Conan/ARK, SteamCMD installe RustDedicated.exe directement a la racine du
       dossier d'installation (pas de sous-dossier imbrique de type ConanSandbox\Binaries\Win64) -
       confirme par la doc officielle (le .bat exemple lance "RustDedicated.exe" depuis la racine). #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'RustDedicated.exe'
}

function Get-GdSRustServerCfgPath {
    <# server.cfg - lu au demarrage, PRIORITAIRE sur la ligne de commande (doc officielle), jamais
       touche par le jeu lui-meme (edition manuelle uniquement, meme principe que les .ini ARK/
       Conan mais un format different : "cle valeur" separes par un espace, sans sections ni signe
       "="). #>
    param($Cfg)
    Join-Path $Cfg.ServerDir "server\$($Cfg.Identity)\cfg\server.cfg"
}

function Get-GdSRustCfgValue {
    <# Lecture cle/valeur du format PROPRE a server.cfg de Rust : "cle valeur" ou
       "cle ""valeur entre guillemets""", un par ligne, PAS le format cle=valeur des .ini ARK/Conan
       (Read-GdSIniKeyValue ne convient donc pas ici). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $content = Get-Content -LiteralPath $Path -Raw
    $m = [regex]::Match($content, "(?m)^$([regex]::Escape($Key))\s+""?([^""\r\n]*)""?\s*$")
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

function Set-GdSRustCfgValue {
    <# Ecrit "cle ""valeur""" dans server.cfg (cree le fichier/dossier au besoin) - remplace/ajoute
       la ligne, laisse tout le reste du fichier intact. Toujours entre guillemets, y compris pour
       les valeurs numeriques : Rust accepte les deux formats et ca evite un cas particulier de plus
       pour une valeur qui contiendrait un espace. #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $lines = @(if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path })
    # server.cfg est une suite de commandes ligne-par-ligne : une valeur multiligne casse le parsing
    # et peut empecher les commandes suivantes (server.url/headerimage) d'etre appliquees.
    $safeValue = ([string]$Value) -replace "(`r`n|`r|`n)+", ' | '
    $safeValue = $safeValue -replace '"', "'"
    $newLine = "$Key `"$safeValue`""

    $keyIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^$([regex]::Escape($Key))\s") { $keyIdx = $i; break }
    }
    if ($keyIdx -eq -1) {
        $lines += $newLine
    } else {
        $lines[$keyIdx] = $newLine
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, $utf8NoBom)
}

function Sync-GdSRustServerCfgFromConfig {
    <# Ecrit les champs de presentation Rust dans server.cfg. Rust garde server.cfg prioritaire et
       ne le cree pas toujours avec nos valeurs avant le premier lancement; on le prepare donc nous-
       memes pour eviter un serveur public "My Untitled Rust Server". #>
    param(
        [Parameter(Mandatory)]$Cfg,
        [switch]$Create
    )
    $cfgPath = Get-GdSRustServerCfgPath -Cfg $Cfg
    if (-not $Create -and -not (Test-Path -LiteralPath $cfgPath)) { return }

    if ($Cfg.PSObject.Properties['ServerName'] -and $Cfg.ServerName) {
        Set-GdSRustCfgValue -Path $cfgPath -Key 'server.hostname' -Value ([string]$Cfg.ServerName)
    }
    if ($Cfg.PSObject.Properties['Description']) {
        Set-GdSRustCfgValue -Path $cfgPath -Key 'server.description' -Value ([string]$Cfg.Description)
    }
    if ($Cfg.PSObject.Properties['ServerUrl']) {
        Set-GdSRustCfgValue -Path $cfgPath -Key 'server.url' -Value ([string]$Cfg.ServerUrl)
    }
    if ($Cfg.PSObject.Properties['HeaderImage']) {
        Set-GdSRustCfgValue -Path $cfgPath -Key 'server.headerimage' -Value ([string]$Cfg.HeaderImage)
    }
    if ($Cfg.PSObject.Properties['MaxPlayers'] -and $Cfg.MaxPlayers) {
        Set-GdSRustCfgValue -Path $cfgPath -Key 'server.maxplayers' -Value ([string]$Cfg.MaxPlayers)
    }
}

function Get-GdSUdpA2SInfo {
    <# Requete A2S_INFO (meme envoi que Test-GdSUdpA2SInfoResponse, challenge 0x41 compris) qui
       LIT la reponse : nom, carte, nombre de joueurs et maximum. $null si pas de reponse ou
       reponse dans un format inattendu. Utilise par Valheim (aucune autre source du nombre de
       joueurs). #>
    param(
        [string]$ServerHost = '127.0.0.1',
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 1500
    )
    $udp = New-Object System.Net.Sockets.UdpClient
    $udp.Client.ReceiveTimeout = $TimeoutMs
    try {
        $endpoint = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($ServerHost)), $Port
        $prefix = [byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x54)
        $payload = [System.Text.Encoding]::ASCII.GetBytes("Source Engine Query`0")
        $basePacket = New-Object byte[] ($prefix.Length + $payload.Length)
        [Array]::Copy($prefix, 0, $basePacket, 0, $prefix.Length)
        [Array]::Copy($payload, 0, $basePacket, $prefix.Length, $payload.Length)
        $challenge = $null
        for ($attempt = 0; $attempt -lt 2; $attempt++) {
            $packet = $basePacket
            if ($challenge) {
                $packet = New-Object byte[] ($basePacket.Length + $challenge.Length)
                [Array]::Copy($basePacket, 0, $packet, 0, $basePacket.Length)
                [Array]::Copy($challenge, 0, $packet, $basePacket.Length, $challenge.Length)
            }
            [void]$udp.Send($packet, $packet.Length, $endpoint)
            $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
            $response = $udp.Receive([ref]$remote)
            if ($response.Length -ge 9 -and $response[4] -eq 0x41 -and -not $challenge) {
                $challenge = New-Object byte[] 4
                [Array]::Copy($response, 5, $challenge, 0, 4)
                continue
            }
            return (ConvertFrom-GdSA2SInfoPacket -Bytes $response)
        }
        $null
    } catch { $null } finally { $udp.Close() }
}

function ConvertFrom-GdSA2SInfoPacket {
    <# Decode une reponse A2S_INFO (en-tete FF FF FF FF 'I') : protocole, nom, carte, dossier,
       jeu (chaines terminees par 0), id (2 octets), joueurs, maximum. Fonction separee pour etre
       testee sans reseau. #>
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -lt 6 -or $Bytes[4] -ne 0x49) { return $null }
    $pos = 6
    $strings = @()
    for ($i = 0; $i -lt 4; $i++) {
        $end = [Array]::IndexOf($Bytes, [byte]0, $pos)
        if ($end -lt 0) { return $null }
        $strings += [System.Text.Encoding]::UTF8.GetString($Bytes, $pos, $end - $pos)
        $pos = $end + 1
    }
    if ($Bytes.Length -lt $pos + 4) { return $null }
    [PSCustomObject]@{
        Name       = $strings[0]
        Map        = $strings[1]
        Players    = [int]$Bytes[$pos + 2]
        MaxPlayers = [int]$Bytes[$pos + 3]
    }
}

function Send-GdSConsoleCtrlC {
    <# Envoie un vrai Ctrl+C a la console d'un processus (arret propre officiel de Valheim : le
       monde est sauvegarde avant de quitter). Fait dans un PowerShell a part, cache : s'attacher
       a la console d'un autre processus demande de quitter la sienne, ce que GDS Jeux (ou une
       tache planifiee) ne doit jamais faire. $true si le Ctrl+C a ete envoye. Ne marche pas sur un
       processus d'une autre session (service NSSM) : NSSM envoie alors lui-meme Ctrl+C a l'arret
       du service. #>
    param([Parameter(Mandatory)][int]$ProcessId)
    $script = @"
`$sig = @'
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool AttachConsole(uint p);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool FreeConsole();
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool SetConsoleCtrlHandler(System.IntPtr h, bool add);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool GenerateConsoleCtrlEvent(uint e, uint g);
'@
`$k = Add-Type -MemberDefinition `$sig -Name GdSConsoleCtrl -Namespace GdSJeux -PassThru
[void]`$k::FreeConsole()
if (-not `$k::AttachConsole($ProcessId)) { exit 2 }
[void]`$k::SetConsoleCtrlHandler([System.IntPtr]::Zero, `$true)
if (-not `$k::GenerateConsoleCtrlEvent(0, 0)) { exit 3 }
Start-Sleep -Milliseconds 500
[void]`$k::FreeConsole()
exit 0
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
    try {
        $helper = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) -WindowStyle Hidden -PassThru -Wait -ErrorAction Stop
        return ($helper.ExitCode -eq 0)
    } catch {
        return $false
    }
}

function ConvertTo-GdSValheimBool {
    <# Cases a cocher Valheim : la grille Configuration envoie 'True'/'False' (texte), config.json
       garde un vrai booleen. #>
    param($Value)
    if ($Value -is [bool]) { return $Value }
    if ($null -eq $Value) { return $false }
    @('true', '1', 'yes', 'oui') -contains ([string]$Value).Trim().ToLowerInvariant()
}

function Get-GdSValheimSaveDir {
    <# Dossier passe a -savedir : mondes (worlds_local\) et listes admins/bannis. Toujours sous
       le dossier du serveur par defaut, jamais dans le profil Windows d'un compte. #>
    param($Cfg)
    if ($Cfg.PSObject.Properties['SaveDir'] -and $Cfg.SaveDir) { return [string]$Cfg.SaveDir }
    Join-Path $Cfg.ServerDir 'saves'
}

function Get-GdSValheimSaveDescription {
    <# Description des fichiers du monde Valheim pour New-GdSBackup/Restore-GdSBackup (voir
       l'adaptateur Valheim, GetWorldSaveFiles). -ScanDir : dossier ou chercher le N le plus
       recent (par defaut le dossier du monde ; pour une restauration, le dossier de la
       sauvegarde). #>
    param($Cfg, [string]$ScanDir)
    $saveDir = Get-GdSValheimSaveDir -Cfg $Cfg
    $world = if ($Cfg.WorldName) { [string]$Cfg.WorldName } else { 'Dedicated' }
    $worldsDir = Join-Path $saveDir 'worlds_local'
    $worldDir = Join-Path $worldsDir $world
    if (-not $ScanDir) { $ScanDir = $worldDir }

    $legacyDb = Join-Path $worldsDir "$world.db"
    $hasNew = (Test-Path -LiteralPath $ScanDir) -and @(Get-ChildItem -LiteralPath $ScanDir -Filter '_main.*.db2' -File -ErrorAction SilentlyContinue).Count -gt 0
    if (-not $hasNew -and -not $PSBoundParameters.ContainsKey('ScanDir') -and (Test-Path -LiteralPath $legacyDb)) {
        return [PSCustomObject]@{
            SourceDir         = $worldsDir
            MainFiles         = @("$world.db", "$world.fwl")
            PlayerFilesDir    = $worldsDir
            PlayerFilesFilter = @("$world.db", "$world.fwl", "$world.db.old", "$world.fwl.old")
            PlayerFilesFlat   = $true
        }
    }
    if (-not $hasNew -and $PSBoundParameters.ContainsKey('ScanDir') -and (Test-Path -LiteralPath (Join-Path $ScanDir "$world.db"))) {
        return [PSCustomObject]@{
            SourceDir         = $worldsDir
            MainFiles         = @("$world.db", "$world.fwl")
            PlayerFilesDir    = $worldsDir
            PlayerFilesFilter = @("$world.db", "$world.fwl", "$world.db.old", "$world.fwl.old")
            PlayerFilesFlat   = $true
        }
    }

    $number = 1
    if ($hasNew) {
        $numbers = @(Get-ChildItem -LiteralPath $ScanDir -Filter '_main.*.db2' -File -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.Name -match '^_main\.(\d+)\.db2$') { [int]$Matches[1] }
        })
        if ($numbers.Count) { $number = ($numbers | Measure-Object -Maximum).Maximum }
    }
    [PSCustomObject]@{
        SourceDir         = $worldDir
        MainFiles         = @("_main.$number.db2", "_main.$number.fwl2")
        PlayerFilesDir    = $worldDir
        PlayerFilesFilter = @('_main.*', '*.chunk')
        PlayerFilesFlat   = $true
    }
}

function Resolve-GdSBackupSaveFiles {
    <# Fichiers principaux a chercher DANS une sauvegarde ouverte. Pour la plupart des jeux, les
       memes noms que le monde actuel. Un adaptateur dont les noms changent a chaque sauvegarde
       du jeu (Valheim : _main.<N>.db2) fournit GetSaveFilesFromBackup. #>
    param([Parameter(Mandatory)]$Adapter, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Save, [Parameter(Mandatory)][string]$BackupFolder)
    if ($Adapter.ContainsKey('GetSaveFilesFromBackup')) { return (& $Adapter.GetSaveFilesFromBackup $Config $BackupFolder) }
    $Save
}

function Test-GdSValheimLogReady {
    <# $true si valheim_server.exe tourne et que le journal de CETTE session (ecrit apres le
       lancement du processus) contient "Game server connected". #>
    param($Cfg)
    $proc = @(Get-GdSServerProcesses -ServerDir $Cfg.ServerDir | Where-Object { $_.Name -eq 'valheim_server.exe' }) | Select-Object -First 1
    if (-not $proc) { return $false }
    $log = Get-GdSValheimLogPath -Cfg $Cfg
    if (-not (Test-Path -LiteralPath $log)) { return $false }
    try {
        if ($proc.CreationDate -and (Get-Item -LiteralPath $log).LastWriteTime -lt $proc.CreationDate) { return $false }
    } catch {}
    [bool](Select-String -LiteralPath $log -Pattern 'Game server connected' -SimpleMatch -Quiet)
}

function Get-GdSValheimLogPath {
    param($Cfg)
    Join-Path $Cfg.ServerDir 'valheim_server.log'
}

function Assert-GdSValheimConfig {
    <# Regles du serveur Valheim verifiees AVANT le lancement, pour un message clair plutot qu'un
       serveur qui s'arrete tout seul : nom et monde obligatoires, mot de passe de 5 caracteres
       minimum qui ne fait pas partie du nom (regle du jeu), pas de guillemets (ils casseraient la
       ligne de commande), port valide (le jeu prend aussi Port+1). #>
    param($Cfg)
    $name = [string]$Cfg.ServerName
    $world = [string]$Cfg.WorldName
    $password = [string]$Cfg.ServerPassword
    if (-not $name.Trim()) { throw "Valheim : le nom du serveur est obligatoire." }
    if (-not $world.Trim()) { throw "Valheim : le nom du monde est obligatoire." }
    foreach ($text in @($name, $world, $password)) {
        if ($text.Contains('"')) { throw "Valheim : le nom du serveur, le nom du monde et le mot de passe ne peuvent pas contenir de guillemets." }
    }
    if ($world -notmatch '^[\p{L}\p{N} _-]+$') {
        throw "Valheim : le nom du monde ne peut contenir que des lettres, des chiffres, des espaces, des tirets ou des soulignes."
    }
    if ($password.Length -lt 5) { throw "Valheim : le mot de passe du serveur doit contenir au moins 5 caracteres." }
    if ($name.IndexOf($password, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "Valheim : le mot de passe ne doit pas faire partie du nom du serveur (regle du jeu)."
    }
    $port = 0
    if (-not [int]::TryParse([string]$Cfg.Port, [ref]$port) -or $port -lt 1 -or $port -gt 65534) {
        throw "Valheim : port de jeu invalide (1 a 65534, le jeu utilise aussi le port suivant)."
    }
}

function Get-GdSValheimListPath {
    param($Cfg, [Parameter(Mandatory)][ValidateSet('adminlist.txt', 'bannedlist.txt', 'permittedlist.txt')][string]$List)
    Join-Path (Get-GdSValheimSaveDir -Cfg $Cfg) $List
}

function Get-GdSValheimListEntries {
    <# Identifiants d'une liste Valheim (une par ligne ; les lignes // sont des commentaires). #>
    param($Cfg, [Parameter(Mandatory)][string]$List)
    $path = Get-GdSValheimListPath -Cfg $Cfg -List $List
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('//') })
}

function Add-GdSValheimListEntry {
    param($Cfg, [Parameter(Mandatory)][string]$List, [Parameter(Mandatory)][string]$Id)
    $Id = $Id.Trim()
    if ($Id -notmatch '^[A-Za-z0-9_]{3,64}$') { throw "Identifiant de joueur invalide." }
    $path = Get-GdSValheimListPath -Cfg $Cfg -List $List
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (@(Get-GdSValheimListEntries -Cfg $Cfg -List $List) -ccontains $Id) { return }
    # Sans BOM : Valheim lirait sinon un caractere invisible devant le premier identifiant.
    $prefix = ''
    if ((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -gt 0) {
        $existing = [System.IO.File]::ReadAllText($path)
        if (-not $existing.EndsWith("`n")) { $prefix = "`r`n" }
    }
    [System.IO.File]::AppendAllText($path, "$prefix$Id`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Remove-GdSValheimListEntry {
    param($Cfg, [Parameter(Mandatory)][string]$List, [Parameter(Mandatory)][string]$Id)
    $path = Get-GdSValheimListPath -Cfg $Cfg -List $List
    if (-not (Test-Path -LiteralPath $path)) { return }
    $kept = @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -cne $Id.Trim() })
    $text = if ($kept.Count) { ($kept -join "`r`n") + "`r`n" } else { '' }
    [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-GdSUdpA2SInfoResponse {
    <# Sonde A2S_INFO minimale pour les ports query Steam. Certains serveurs recents peuvent repondre
       par un challenge (0x41), donc on gere aussi une seconde tentative avec le challenge fourni. #>
    param(
        [string]$ServerHost = '127.0.0.1',
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 800
    )
    $udp = New-Object System.Net.Sockets.UdpClient
    $udp.Client.ReceiveTimeout = $TimeoutMs
    try {
        $endpoint = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($ServerHost)), $Port
        $prefix = [byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x54)
        $payload = [System.Text.Encoding]::ASCII.GetBytes("Source Engine Query`0")
        $basePacket = New-Object byte[] ($prefix.Length + $payload.Length)
        [Array]::Copy($prefix, 0, $basePacket, 0, $prefix.Length)
        [Array]::Copy($payload, 0, $basePacket, $prefix.Length, $payload.Length)

        $challenge = $null
        for ($attempt = 0; $attempt -lt 2; $attempt++) {
            if ($challenge) {
                $packet = New-Object byte[] ($basePacket.Length + $challenge.Length)
                [Array]::Copy($basePacket, 0, $packet, 0, $basePacket.Length)
                [Array]::Copy($challenge, 0, $packet, $basePacket.Length, $challenge.Length)
            } else {
                $packet = $basePacket
            }

            [void]$udp.Send($packet, $packet.Length, $endpoint)
            $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
            $response = $udp.Receive([ref]$remote)
            if ($response.Length -ge 9 -and $response[4] -eq 0x41 -and -not $challenge) {
                $challenge = New-Object byte[] 4
                [Array]::Copy($response, 5, $challenge, 0, 4)
                continue
            }
            return ($response.Length -gt 0)
        }
        return $false
    } catch { return $false } finally { $udp.Close() }
}

function Assert-GdSRustPortLayout {
    <# Doc officielle : QueryPort doit etre different du port de jeu (rejet cote serveur au
       demarrage sinon) - RCONPort separe recommande mais pas une contrainte imposee par le jeu
       lui-meme ; on la garde quand meme ici par coherence avec les autres adaptateurs (ARK/Conan)
       et pour eviter un diagnostic RCON/Steam trompeur si les deux se retrouvaient identiques. #>
    param($Port, $QueryPort, $RCONPort)
    if (-not $Port -or -not $QueryPort) { return }
    if ([int]$Port -eq [int]$QueryPort) {
        throw "Configuration Rust invalide: QueryPort ne peut pas etre identique a Port ($Port)."
    }
    if ($RCONPort -and [int]$QueryPort -eq [int]$RCONPort) {
        throw "Configuration Rust invalide: QueryPort et RCONPort ne peuvent pas etre identiques ($QueryPort)."
    }
}

function Get-GdSRustRconPort {
    param($Cfg)
    if ($Cfg.RCONPort) { return [int]$Cfg.RCONPort }
    throw "Port RCON introuvable dans la config du profil."
}

function Get-GdSRustRconPassword {
    param($Cfg)
    if ($Cfg.RconPassword) { return $Cfg.RconPassword }
    throw "RconPassword introuvable dans la config du profil."
}

function Invoke-GdSRustRcon {
    <#
      RCON de Rust = WebSocket + messages JSON (ws://host:port/<password>), PAS le protocole RCON
      binaire classique Source Engine (SERVERDATA_AUTH/EXECCOMMAND) utilise par Invoke-GdSRcon pour
      ARK/Conan/Minecraft - Rust a retire son ancien RCON "raw socket" il y a plusieurs annees et
      n'accepte plus que rcon.web (confirme par la doc officielle : "rcon.web 1 is suggested", aucun
      mode TCP brut documente). NON verifie contre un vrai serveur au moment de l'ecriture (aucune
      installation Rust reelle sur cette machine) - a confirmer au premier test.
    #>
    param(
        [Parameter(Mandatory)][string]$ServerHost,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)][string]$Command,
        [int]$TimeoutMs = 4000
    )
    $uri = [Uri]("ws://${ServerHost}:${Port}/$Password")
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.CancelAfter($TimeoutMs)
    try {
        $ws.ConnectAsync($uri, $cts.Token).GetAwaiter().GetResult() | Out-Null

        $identifier = Get-Random -Minimum 1 -Maximum 999999
        $payload = [PSCustomObject]@{ Identifier = $identifier; Message = $Command; Name = 'GdSJeux' } | ConvertTo-Json -Compress
        $sendBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $sendSegment = New-Object System.ArraySegment[byte] (,$sendBytes)
        $ws.SendAsync($sendSegment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult() | Out-Null

        $buffer = New-Object byte[] 65536
        $recvSegment = New-Object System.ArraySegment[byte] (,$buffer)
        $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
        while ([DateTime]::UtcNow -lt $deadline) {
            $result = $ws.ReceiveAsync($recvSegment, $cts.Token).GetAwaiter().GetResult()
            if ($result.Count -le 0) { continue }
            $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $result.Count)
            try { $parsed = $text | ConvertFrom-Json } catch { continue }
            if ($parsed.Identifier -eq $identifier) { return $parsed.Message }
        }
        throw "Timeout RCON WebSocket Rust (aucune reponse avec l'identifiant $identifier)."
    } finally {
        $closeCts = $null
        try {
            if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $closeCts = New-Object System.Threading.CancellationTokenSource
                $closeCts.CancelAfter(500)
                $ws.CloseOutputAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'bye', $closeCts.Token).GetAwaiter().GetResult() | Out-Null
            }
        } catch { try { $ws.Abort() } catch {} }
        if ($closeCts) { $closeCts.Dispose() }
        $ws.Dispose()
        $cts.Dispose()
    }
}

function Get-GdSAllKnownPorts {
    <# Recense Port/QueryPort/RCONPort (+WebPort pour Farming Simulator) de TOUS les profils
       connus, tous jeux confondus - a la fois la valeur dans config.json ET, quand elle existe,
       la valeur reellement presente dans le fichier source du jeu (.ini pour ARK/Palworld) pour
       detecter une derive silencieuse entre "ce que GdSJeux croit" et "ce qui est reellement la".
       Palworld n'a pas de derive possible : son adaptateur lit/ecrit deja directement le .ini,
       ConfigValue et IniValue y sont donc toujours identiques par construction.
       Protocol distingue UDP (Port/QueryPort/PublicPort/WebPort) de TCP (RCONPort/RESTAPIPort) -
       jamais compare entre eux, ce sont deux espaces de ports independants au niveau reseau. #>
    $results = New-Object System.Collections.Generic.List[object]

    function Add-GdSPortResult {
        param([Alias('Profile')]$ProfileName, $Game, $Field, $Protocol, $ConfigValue, $IniValue, [bool]$Sandbox = $false)
        $cv = if ($ConfigValue) { [int]$ConfigValue } else { $null }
        $iv = if ($IniValue) { [int]$IniValue } else { $null }
        $results.Add([PSCustomObject]@{
            Profile     = $ProfileName
            Game        = $Game
            Field       = $Field
            Protocol    = $Protocol
            ConfigValue = $cv
            IniValue    = $iv
            Sandbox     = $Sandbox
            Drift       = ($null -ne $cv -and $null -ne $iv -and $cv -ne $iv)
        }) | Out-Null
    }

    $registry = Get-GdSServersRegistry
    foreach ($entry in $registry.Servers) {
        try {
            $resolved = Get-GdSConfigFor -ServerName $entry.Name
        } catch {
            continue
        }
        $cfg = $resolved.Config
        $isSandbox = ($entry.PSObject.Properties['Sandbox'] -and [bool]$entry.Sandbox) -or (Test-GdSSandboxConfig -Config $cfg)

        switch ($entry.Game) {
            'ArkAscended' {
                $iniPath = Get-GdSArkIniPath -Cfg $cfg
                $iniExists = Test-Path -LiteralPath $iniPath
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'Port' -Protocol 'UDP' `
                    -ConfigValue $cfg.Port -IniValue $(if ($iniExists) { Read-GdSIniKeyValue -Path $iniPath -Key 'Port' }) -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'QueryPort' -Protocol 'UDP' `
                    -ConfigValue $cfg.QueryPort -IniValue $(if ($iniExists) { Read-GdSIniKeyValue -Path $iniPath -Key 'QueryPort' }) -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'RCONPort' -Protocol 'TCP' `
                    -ConfigValue $cfg.RCONPort -IniValue $(if ($iniExists) { Read-GdSIniKeyValue -Path $iniPath -Key 'RCONPort' }) -Sandbox $isSandbox
            }
            'ConanExiles' {
                $engineIni = Get-GdSConanEngineIniPath -Cfg $cfg
                $engineIniExists = Test-Path -LiteralPath $engineIni
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'Port' -Protocol 'UDP' `
                    -ConfigValue $cfg.Port -IniValue $(if ($engineIniExists) { Read-GdSIniKeyValue -Path $engineIni -Key 'Port' }) -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'QueryPort' -Protocol 'UDP' `
                    -ConfigValue $cfg.QueryPort -IniValue $(if ($engineIniExists) { Read-GdSIniKeyValue -Path $engineIni -Key 'ServerQueryPort' }) -Sandbox $isSandbox
                $gameIni = Get-GdSConanGameIniPath -Cfg $cfg
                $gameIniExists = Test-Path -LiteralPath $gameIni
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'RCONPort' -Protocol 'TCP' `
                    -ConfigValue $cfg.RCONPort -IniValue $(if ($gameIniExists) { Read-GdSIniKeyValue -Path $gameIni -Key 'RconPort' }) -Sandbox $isSandbox
            }
            'Palworld' {
                try {
                    $settings = Get-PalWorldSettings -Path $cfg.SettingsIniPath
                } catch {
                    $settings = @{}
                }
                $getVal = { param($k) if ($settings.Contains($k)) { $settings[$k].Value } else { $null } }
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'PublicPort' -Protocol 'UDP' -ConfigValue (& $getVal 'PublicPort') -IniValue (& $getVal 'PublicPort') -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'QueryPort' -Protocol 'UDP' -ConfigValue (& $getVal 'QueryPort') -IniValue (& $getVal 'QueryPort') -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'RCONPort' -Protocol 'TCP' -ConfigValue (& $getVal 'RCONPort') -IniValue (& $getVal 'RCONPort') -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'RESTAPIPort' -Protocol 'TCP' -ConfigValue (& $getVal 'RESTAPIPort') -IniValue (& $getVal 'RESTAPIPort') -Sandbox $isSandbox
            }
            'FarmingSimulator25' {
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'Port' -Protocol 'UDP' -ConfigValue $cfg.Port -IniValue $null -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'WebPort' -Protocol 'TCP' -ConfigValue $cfg.WebPort -IniValue $null -Sandbox $isSandbox
            }
            'Valheim' {
                # Valheim prend le port choisi ET le suivant (requete Steam) : les deux sont
                # recenses pour que la detection de conflits voie aussi Port+1.
                $vPort = if ($cfg.Port) { [int]$cfg.Port } else { $null }
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'Port' -Protocol 'UDP' -ConfigValue $vPort -IniValue $vPort -Sandbox $isSandbox
                if ($vPort) {
                    Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'QueryPort' -Protocol 'UDP' -ConfigValue ($vPort + 1) -IniValue ($vPort + 1) -Sandbox $isSandbox
                }
            }
            'Rust' {
                # Pas de derive .ini possible a detecter ici : server.cfg n'est mirroir qu'a
                # l'ecriture GdSJeux elle-meme (WriteConfigFields), jamais lu en amont comme source
                # de verite pour les ports (contrairement a ARK/Conan) - ConfigValue = IniValue par
                # construction, comme Palworld.
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'Port' -Protocol 'UDP' -ConfigValue $cfg.Port -IniValue $cfg.Port -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'QueryPort' -Protocol 'UDP' -ConfigValue $cfg.QueryPort -IniValue $cfg.QueryPort -Sandbox $isSandbox
                Add-GdSPortResult -Profile $entry.Name -Game $entry.Game -Field 'RCONPort' -Protocol 'TCP' -ConfigValue $cfg.RCONPort -IniValue $cfg.RCONPort -Sandbox $isSandbox
            }
        }
    }
    # .ToArray() plutot que @($results) : envelopper directement un List[object] avec l'operateur
    # @() a produit une ArgumentException dans cet environnement (repro minimale confirmee, meme
    # sans aucune logique metier) - .ToArray() est de toute facon la conversion idiomatique
    # correcte pour un List<T>, aucune perte de robustesse par rapport a @().
    # Virgule unaire : sans elle, PowerShell deballe le tableau au passage dans le flux de sortie
    # de la fonction des qu'il ne contient qu'UN SEUL element (l'appelant recoit alors l'objet nu
    # au lieu d'un tableau a 1 element) - meme piege deja documente dans Invoke-GdSRcon plus haut.
    , $results.ToArray()
}

function Test-GdSPortConflict {
    <# Renvoie les profils (autres que -ExcludeProfile) qui utilisent deja $Port sur le meme
       $Protocol ('TCP'|'UDP') - compare a la fois la valeur config.json et la valeur .ini connues
       de chaque profil (voir Get-GdSAllKnownPorts), pour attraper une collision meme si elle
       n'existe que d'un cote d'une derive. Ignore par defaut les profils Sandbox/test parce
       qu'ils sont lances manuellement et peuvent reutiliser des ports de validation. Ne compare
       jamais TCP contre UDP. #>
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][ValidateSet('TCP', 'UDP')][string]$Protocol,
        [string]$ExcludeProfile,
        [switch]$IncludeSandbox
    )
    $all = Get-GdSAllKnownPorts
    $conflicts = @($all | Where-Object {
        $_.Protocol -eq $Protocol -and
        $_.Profile -ne $ExcludeProfile -and
        ($IncludeSandbox -or -not $_.Sandbox) -and
        (($_.ConfigValue -eq $Port) -or ($_.IniValue -eq $Port))
    })
    # Virgule unaire obligatoire ici : bug reel trouve en testant - avec exactement 1 conflit
    # trouve, l'appelant recevait l'objet nu (PSCustomObject) au lieu d'un tableau a 1 element,
    # et $hits.Count valait $null au lieu de 1. Meme piege que documente dans Invoke-GdSRcon et
    # maintenant dans Get-GdSAllKnownPorts.
    , $conflicts
}

function Enable-GdSArkChatLogSettings {
    <# Reglages minimums requis pour que l'onglet Chat voie les messages joueur via
       ServerGame*.log. Sans LogChatMessages=True, ARK log seulement les messages SERVER et le
       panel reste aveugle cote joueurs. #>
    param($Cfg)
    $iniPath = Get-GdSArkIniPath -Cfg $Cfg
    Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'LogChatMessages' -Value 'True'

    $flush = Read-GdSIniKeyValue -Path $iniPath -Key 'ChatLogFlushIntervalSeconds'
    $flushSeconds = 0.0
    $flushIsNumber = [double]::TryParse(
        [string]$flush,
        [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$flushSeconds
    )
    if (-not $flushIsNumber -or $flushSeconds -gt 5) {
        Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ChatLogFlushIntervalSeconds' -Value '5'
    }

    $split = Read-GdSIniKeyValue -Path $iniPath -Key 'ChatLogFileSplitIntervalSeconds'
    if (-not $split) {
        Set-GdSIniKeyValue -Path $iniPath -Section 'ServerSettings' -Key 'ChatLogFileSplitIntervalSeconds' -Value '86400'
    }
}

function Get-GdSArkRecentServerLogLines {
    param($Cfg, [int]$TailLines = 1200)
    $paths = New-Object System.Collections.Generic.List[string]
    # Un redemarrage de la carte archive ShooterGame.log en ShooterGame-backup-<date>.log : sans les relire,
    # l'IP et l'heure de connexion des joueurs deja en ligne avant le redemarrage disparaissent (colonnes
    # vides dans l'onglet Joueurs). Les 2 plus recents, du plus ancien au plus recent, AVANT le log courant :
    # les lignes recentes ecrasent les anciennes dans Get-GdSArkPlayerDetailsFromLogs.
    $logDir = Join-Path $Cfg.ServerDir 'ShooterGame\Saved\Logs'
    if (Test-Path -LiteralPath $logDir) {
        $backups = @(Get-ChildItem -LiteralPath $logDir -Filter 'ShooterGame-backup-*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 2)
        [array]::Reverse($backups)
        foreach ($b in $backups) { $paths.Add($b.FullName) }
    }
    $shooterLog = Join-Path $Cfg.ServerDir 'ShooterGame\Saved\Logs\ShooterGame.log'
    if (Test-Path -LiteralPath $shooterLog) { $paths.Add($shooterLog) }
    $serverGameLog = Get-GdSArkServerGameLogPath -Cfg $Cfg
    if ($serverGameLog -and (Test-Path -LiteralPath $serverGameLog) -and -not $paths.Contains($serverGameLog)) {
        $paths.Add($serverGameLog)
    }

    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($path in $paths) {
        try {
            foreach ($line in (Get-Content -LiteralPath $path -Tail $TailLines -ErrorAction Stop)) {
                $lines.Add($line)
            }
        } catch {}
    }
    $lines.ToArray()
}

function Get-GdSArkPlayerDetailsFromLogs {
    param($Cfg)
    $byUserId = @{}
    $byName = @{}

    foreach ($line in (Get-GdSArkRecentServerLogLines -Cfg $Cfg)) {
        if ($line -match 'IP for incoming account (?<id>\S+)\s+-\s+IP\s+(?<ip>\S+)') {
            $id = $Matches['id'].Trim()
            if (-not $byUserId.ContainsKey($id)) { $byUserId[$id] = @{} }
            $byUserId[$id]['IpAddress'] = $Matches['ip'].Trim()
            continue
        }

        if ($line -match '(?<time>\d{4}\.\d{2}\.\d{2}_\d{2}\.\d{2}\.\d{2}):\s+(?<name>.+?)\s+\[UniqueNetId:(?<id>\S+)\s+Platform:(?<platform>[^\]]+)\]\s+joined this ARK!') {
            $id = $Matches['id'].Trim()
            $name = $Matches['name'].Trim()
            if (-not $byUserId.ContainsKey($id)) { $byUserId[$id] = @{} }
            $byUserId[$id]['Name'] = $name
            $byUserId[$id]['Platform'] = $Matches['platform'].Trim()
            $byUserId[$id]['LastSeen'] = $Matches['time']
            $byName[$name] = $byUserId[$id]
            continue
        }

        if ($line -match '(?<time>\d{4}\.\d{2}\.\d{2}_\d{2}\.\d{2}\.\d{2}):\s+(?<name>.+?)\s+\((?<character>[^)]*)\):\s+.+$') {
            $name = $Matches['name'].Trim()
            if (-not $byName.ContainsKey($name)) { $byName[$name] = @{ Name = $name } }
            $byName[$name]['Character'] = $Matches['character'].Trim()
            $byName[$name]['LastSeen'] = $Matches['time']
        }
    }

    [PSCustomObject]@{ ByUserId = $byUserId; ByName = $byName }
}

function Get-GdSArkPlayerDetail {
    param($Details, [string]$Name, [string]$UserId)
    if ($Details -and $Details.ByUserId -and $Details.ByUserId.ContainsKey($UserId)) {
        $detail = $Details.ByUserId[$UserId]
        if ($Details.ByName -and $Details.ByName.ContainsKey($Name) -and $Details.ByName[$Name]['Character']) {
            $detail['Character'] = $Details.ByName[$Name]['Character']
        }
        return [PSCustomObject]$detail
    }
    if ($Details -and $Details.ByName -and $Details.ByName.ContainsKey($Name)) {
        return [PSCustomObject]$Details.ByName[$Name]
    }
    $null
}

function Get-GdSArkPlayerProfileFile {
    param($Cfg, [string]$UserId)
    if (-not $Cfg.MapName -or -not $UserId) { return $null }
    $saveDir = Join-Path $Cfg.ServerDir "ShooterGame\Saved\SavedArks\$($Cfg.MapName)"
    if (-not (Test-Path -LiteralPath $saveDir)) { return $null }
    $path = Join-Path $saveDir "$UserId.arkprofile"
    if (Test-Path -LiteralPath $path) { return Get-Item -LiteralPath $path }
    $null
}

# ---------------------------------------------------------------------------
# Chat ARK - ARK expose deux sources imparfaites :
# - ServerGame.*.log, fiable et persistant quand le serveur tourne avec -servergamelog;
# - RCON GetChat, qui renvoie les messages recus DEPUIS LE DERNIER APPEL puis VIDE son tampon cote
#   serveur (verifie en conditions reelles 2026-08-30 : un 2e appel immediat renvoie
#   "Server received, But no response!!" au lieu de re-livrer le meme message).
# Le panel lit donc le journal en priorite et garde un tampon RCON par ServerDir en complement.
# ---------------------------------------------------------------------------

$script:ArkChatBuffers = @{}

function Get-GdSArkServerGameLogPath {
    param($Cfg)
    $logDir = Join-Path $Cfg.ServerDir 'ShooterGame\Saved\Logs'
    if (Test-Path -LiteralPath $logDir) {
        $latest = Get-ChildItem -LiteralPath $logDir -Filter 'ServerGame*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) { return $latest.FullName }
    }
    $shooterLog = Join-Path $Cfg.ServerDir 'ShooterGame\Saved\Logs\ShooterGame.log'
    if (Test-Path -LiteralPath $shooterLog) { return $shooterLog }
    $null
}

function Convert-GdSArkServerGameChatLine {
    param([string]$Line)
    if (-not $Line) { return $null }
    if ($Line -match '\[UniqueNetId:') { return $null }

    $patterns = @(
        '^\[[^\]]+\]\[[^\]]+\](?<time>\d{4}\.\d{2}\.\d{2}_\d{2}\.\d{2}\.\d{2}):\s+(?<player>[^:]+):\s*(?<message>.*)$',
        '^(?<time>\d{4}\.\d{2}\.\d{2}_\d{2}\.\d{2}\.\d{2}):\s+(?<player>[^:]+):\s*(?<message>.*)$'
    )
    foreach ($pattern in $patterns) {
        if ($Line -match $pattern) {
            $time = $Matches['time']
            $player = $Matches['player'].Trim()
            $message = $Matches['message']
            $guild = ''
            if ($player -match '^(?<name>.+?)\s+\((?<character>[^)]*)\)$') {
                $player = $Matches['name'].Trim()
                $guild = $Matches['character'].Trim()
            }
            if (-not $player -or [string]::IsNullOrWhiteSpace($message)) { return $null }
            if ($player -match '\[UniqueNetId:') { return $null }
            if ($player -match '^(World Save Complete\. Took|Saving world|Server received, But no response!!)$') { return $null }
            if ($message -match '^(joined this ARK!|left this ARK!|was killed!|Server received, But no response!!)$') { return $null }
            return [PSCustomObject]@{
                Time    = $time
                Player  = $player
                Guild   = $guild
                Message = $message
            }
        }
    }
    $null
}

function Get-GdSArkChatFromServerGameLog {
    param($Cfg, [int]$TailLines = 800)
    $logPath = Get-GdSArkServerGameLogPath -Cfg $Cfg
    if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) { return @() }

    $readTail = [Math]::Max(($TailLines * 5), 300)
    $messages = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($line in (Get-Content -LiteralPath $logPath -Tail $readTail -ErrorAction Stop)) {
            $msg = Convert-GdSArkServerGameChatLine -Line $line
            if ($msg) { $messages.Add($msg) }
        }
    } catch {
        return @()
    }

    $start = [Math]::Max(0, $messages.Count - $TailLines)
    @($messages.GetRange($start, $messages.Count - $start))
}

function Add-GdSArkChatFromRcon {
    <# Interroge GetChat et ajoute les nouveaux messages au tampon persistant du serveur
       (identifie par ServerDir). Best-effort : n'importe quelle erreur RCON (serveur arrete,
       RCON pas encore pret) laisse simplement le tampon existant inchange. #>
    param($Cfg)
    try {
        $port = Get-GdSArkRconPort -Cfg $Cfg
        $pass = Get-GdSArkAdminPassword -Cfg $Cfg
        # -TimeoutMs court, meme raison que GetPlayers ci-dessus : sondee a chaque tick du
        # minuteur (3s), un serveur qui ne repond pas ne doit jamais bloquer l'UI plus longtemps
        # que l'intervalle du tick lui-meme.
        $raw = Invoke-GdSRcon -ServerHost '127.0.0.1' -Port $port -Password $pass -Command 'GetChat' -TimeoutMs 1500
    } catch {
        return
    }
    if (-not $script:ArkChatBuffers.ContainsKey($Cfg.ServerDir)) {
        $script:ArkChatBuffers[$Cfg.ServerDir] = New-Object System.Collections.Generic.List[object]
    }
    $buf = $script:ArkChatBuffers[$Cfg.ServerDir]
    $now = Get-Date
    foreach ($line in ($raw -split "`r?`n")) {
        $line = $line.Trim()
        if (-not $line -or $line -eq 'Server received, But no response!!') { continue }
        if ($line -notmatch '^([^:]+):\s?(.*)$') { continue }
        $buf.Add([PSCustomObject]@{ Time = $now; Player = $Matches[1].Trim(); Guild = ''; Message = $Matches[2] })
    }
    # Borne la taille pour ne pas grossir indefiniment sur un serveur tres bavard jamais consulte.
    while ($buf.Count -gt 2000) { $buf.RemoveAt(0) }
}

function Get-GdSArkChatBufferTail {
    param($Cfg, [int]$TailLines)
    if (-not $script:ArkChatBuffers.ContainsKey($Cfg.ServerDir)) { return @() }
    $buf = $script:ArkChatBuffers[$Cfg.ServerDir]
    $start = [Math]::Max(0, $buf.Count - $TailLines)
    @($buf.GetRange($start, $buf.Count - $start))
}

# ---------------------------------------------------------------------------
# Mise a jour du serveur (SteamCMD)
# ---------------------------------------------------------------------------

function Get-GdSSteamAppId {
    <# App ID Steam du serveur dedie pour le jeu du serveur ACTIF - fixe par jeu (voir
       $script:GameAdapters), jamais une valeur a saisir a la main : contrairement a
       SteamCmdPath (propre a la machine), l'App ID ne change jamais pour un jeu donne. #>
    $id = (Get-GdSGameAdapter).SteamAppId
    if (-not $id) { throw "Aucun App ID Steam connu pour le jeu '$(Get-GdSActiveGameName)'." }
    $id
}

function Get-GdSSteamLoginArgument {
    <# Palworld/ARK utilisent le telechargement anonyme. Farming Simulator 25 exige une licence :
       on passe seulement le NOM du compte Steam a SteamCMD, jamais le mot de passe. Si SteamCMD
       n'a pas deja une session mise en cache, il demandera le mot de passe/Steam Guard dans sa
       propre fenetre interactive. #>
    param($Cfg)
    $user = if ($Cfg.PSObject.Properties['SteamUsername']) { [string]$Cfg.SteamUsername } else { '' }
    $user = $user.Trim()
    if (-not $user) { return '+login anonymous' }
    if ($user -notmatch '^[A-Za-z0-9_.@-]+$') {
        throw "SteamUsername contient des caracteres non permis. Utilise seulement lettres, chiffres, point, tiret, underscore ou @."
    }
    "+login `"$user`""
}

function Test-GdSPathInside {
    <# $true si $Path est $Parent lui-meme ou un sous-dossier de $Parent (insensible a la casse). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Parent)
    $p = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $root = [System.IO.Path]::GetFullPath($Parent).TrimEnd('\')
    $p -eq $root -or $p.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)
}

function Get-GdSSteamCacheDir {
    <# Dossier du cache partage d'un jeu pour un steamcmd.exe donne : a COTE du dossier de steamcmd
       (<parent>\cache\<AppId>), jamais dedans ni dans un dossier serveur. Ex: steamcmd partage
       C:\Server\GdSJeux-steam\steamcmd\steamcmd.exe -> C:\Server\GdSJeux-steam\cache\2430930. #>
    param([Parameter(Mandatory)][string]$SteamCmdPath, [Parameter(Mandatory)][string]$AppId)
    $steamDir = Split-Path -LiteralPath ([System.IO.Path]::GetFullPath($SteamCmdPath))
    Join-Path (Split-Path -LiteralPath $steamDir) "cache\$AppId"
}

function Get-GdSSteamCacheUsers {
    <# Noms des profils qui partagent CE steamcmd.exe pour CE jeu (meme App ID). Le cache n'est
       utile qu'a partir de 2 profils : pour un seul serveur, il doublerait l'espace disque. #>
    param([Parameter(Mandatory)][string]$SteamCmdPath, [Parameter(Mandatory)][string]$AppId)
    $want = [System.IO.Path]::GetFullPath($SteamCmdPath)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @((Get-GdSServersRegistry).Servers)) {
        try {
            $adapter = Get-GdSGameAdapterForEntry -Entry $entry
            if ([string]$adapter.SteamAppId -ne $AppId) { continue }
            $c = (Get-GdSConfigFor -ServerName $entry.Name).Config
            if (-not $c.SteamCmdPath) { continue }
            if ([string]::Equals([System.IO.Path]::GetFullPath([string]$c.SteamCmdPath), $want, [StringComparison]::OrdinalIgnoreCase)) {
                $names.Add([string]$entry.Name)
            }
        } catch {}
    }
    , $names.ToArray()
}

function Start-GdSSteamCmdAppUpdate {
    <# Retourne toujours un Process (contrat inchange pour les appelants).
       - Plusieurs serveurs du MEME jeu sur le meme steamcmd.exe (ex: les cartes ARK) : lance
         tools\Invoke-GdSSteamUpdate.ps1 avec un cache partage - la mise a jour est telechargee UNE
         fois puis copiee vers chaque serveur (et un nouveau serveur de ce jeu s'installe par copie
         locale). Ce script verifie la vraie sortie de SteamCMD (code de sortie 1 si echec) ; le
         Process porte alors la propriete GdSVerifiedUpdate, lue par Restart-GdSServer et la GUI.
       - Un seul serveur pour ce jeu (Palworld, Rust, Conan aujourd'hui) ou session Steam nommee
         (FS25) : SteamCMD direct, exactement comme avant 2026-09-25. #>
    param(
        [Parameter(Mandatory)]$Cfg,
        [Parameter(Mandatory)][string]$AppId,
        [Parameter(Mandatory)][string]$LogFile,
        [switch]$Validate
    )
    $validateArg = if ($Validate) { 'validate' } else { '' }
    $steamArgs = @(
        "+force_install_dir `"$($Cfg.ServerDir)`"",
        (Get-GdSSteamLoginArgument -Cfg $Cfg),
        "+app_update $AppId $validateArg",
        '+quit'
    ) -join ' '

    $hasNamedSteamUser = $Cfg.PSObject.Properties['SteamUsername'] -and -not [string]::IsNullOrWhiteSpace([string]$Cfg.SteamUsername)
    if ($hasNamedSteamUser) {
        # Pas de redirection stdout pour une session Steam non-anonyme : si Steam Guard est requis,
        # SteamCMD doit rester interactif et rien de sensible ne doit etre capture dans update.log.
        return Start-Process -FilePath $Cfg.SteamCmdPath -ArgumentList $steamArgs -WorkingDirectory (Split-Path $Cfg.SteamCmdPath) -WindowStyle Normal -PassThru
    }

    $users = Get-GdSSteamCacheUsers -SteamCmdPath $Cfg.SteamCmdPath -AppId $AppId
    if ($users.Count -lt 2) {
        return Start-Process -FilePath $Cfg.SteamCmdPath -ArgumentList $steamArgs -WorkingDirectory (Split-Path $Cfg.SteamCmdPath) `
            -WindowStyle Minimized -RedirectStandardOutput $LogFile -PassThru
    }

    # Garde-fou (incident ARK 2026-09-25) : un steamcmd.exe DANS le dossier d'un serveur fait
    # installer le jeu dans le dossier de steamcmd au lieu du serveur - mise a jour perdue, sans
    # erreur visible. Le cache partage exige un steamcmd hors des dossiers serveurs.
    if (Test-GdSPathInside -Path (Split-Path -LiteralPath $Cfg.SteamCmdPath) -Parent $Cfg.ServerDir) {
        throw "steamcmd.exe ($($Cfg.SteamCmdPath)) est dans le dossier du serveur ($($Cfg.ServerDir)) : SteamCMD n'y installerait pas le jeu. Plusieurs serveurs de ce jeu partagent ce steamcmd : utilise un steamcmd partage hors des dossiers serveurs (ex: C:\GdSJeux-steam\steamcmd\steamcmd.exe)."
    }
    $helper = Join-Path $PSScriptRoot '..\tools\Invoke-GdSSteamUpdate.ps1'
    $helperArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$helper`"",
        '-SteamCmdPath', "`"$($Cfg.SteamCmdPath)`"",
        '-AppId', $AppId,
        '-TargetDir', "`"$($Cfg.ServerDir)`"",
        '-LogFile', "`"$LogFile`"",
        '-CacheDir', "`"$(Get-GdSSteamCacheDir -SteamCmdPath $Cfg.SteamCmdPath -AppId $AppId)`""
    )
    if ($Validate) { $helperArgs += '-Validate' }

    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList ($helperArgs -join ' ') `
        -WorkingDirectory (Split-Path $Cfg.SteamCmdPath) -WindowStyle Minimized -PassThru
    if ($proc -is [System.Diagnostics.Process]) {
        # Lire Handle tout de suite : sous PS 5.1, sans ca, ExitCode reste vide une fois le
        # processus termine.
        $null = $proc.Handle
    }
    $proc | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
    $proc
}

function Start-GdSServerUpdate {
    <#
      Lance SteamCMD en arriere-plan (non bloquant) et retourne le Process.
      L'appelant (UI) est responsable d'attendre/afficher la progression.
    #>
    param([switch]$Validate)
    $cfg = Get-GdSConfig
    $status = Get-GdSServerStatus
    if ($status.Running) { throw "Arrete le serveur avant de lancer la mise a jour." }
    if (-not (Test-Path $cfg.SteamCmdPath)) { throw "steamcmd.exe introuvable: $($cfg.SteamCmdPath)" }

    $logFile = Get-GdSServerDataPath -FileName 'update.log'
    $proc = Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId (Get-GdSSteamAppId) -LogFile $logFile -Validate:$Validate
    # Version publique : la GUI verifie a la fin que des fichiers du jeu sont bien arrives dans
    # ServerDir (SteamCMD direct ne donne pas de code de sortie fiable).
    if ($proc) {
        $proc | Add-Member -NotePropertyName GdSServerDir -NotePropertyValue ([string]$cfg.ServerDir) -Force
        # Lu par la GUI pendant l'installation pour afficher la progression de SteamCMD.
        $proc | Add-Member -NotePropertyName GdSLogFile -NotePropertyValue ([string]$logFile) -Force
    }
    $proc
}

function Get-GdSSteamCmdProgress {
    <# Derniere progression ecrite par SteamCMD dans son journal, ex.
       "Update state (0x61) downloading, progress: 25.34 (1306542189 / 5156542189)".
       Lit seulement la fin du fichier, en partage (SteamCMD ecrit encore dedans).
       Renvoie @{ Percent; Phase } ou $null si rien n'est encore lisible. #>
    param([AllowEmptyString()][AllowNull()][string]$LogFile)
    if ([string]::IsNullOrWhiteSpace($LogFile) -or -not (Test-Path -LiteralPath $LogFile)) { return $null }
    try {
        $fs = [System.IO.File]::Open($LogFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $take = [int][Math]::Min($fs.Length, 16384)
            if ($take -le 0) { return $null }
            [void]$fs.Seek(-$take, [System.IO.SeekOrigin]::End)
            $buf = New-Object byte[] $take
            [void]$fs.Read($buf, 0, $take)
        } finally {
            $fs.Dispose()
        }
        $text = [System.Text.Encoding]::UTF8.GetString($buf)
    } catch {
        return $null
    }
    $found = [regex]::Matches($text, 'Update state \(0x[0-9a-fA-F]+\)\s*([A-Za-z ]+?),\s*progress:\s*([0-9]+(?:\.[0-9]+)?)')
    if ($found.Count -eq 0) { return $null }
    $last = $found[$found.Count - 1]
    $raw = $last.Groups[1].Value.Trim().ToLowerInvariant()
    $phase = if ($raw -like '*download*') { 'telechargement' }
        elseif ($raw -like '*verif*') { 'verification' }
        elseif ($raw -like '*commit*') { 'finalisation' }
        elseif ($raw -like '*prealloc*' -or $raw -like '*reconfig*') { 'preparation' }
        else { $raw }
    [PSCustomObject]@{
        Percent = [double]::Parse($last.Groups[2].Value, [System.Globalization.CultureInfo]::InvariantCulture)
        Phase   = $phase
    }
}

function Test-GdSServerFilesPresent {
    <# $true si ServerDir contient autre chose que le dossier steamapps que SteamCMD cree des le
       debut (force_install_dir). Sert a detecter une installation qui n'a rien telecharge. #>
    param([AllowEmptyString()][AllowNull()][string]$ServerDir)
    if ([string]::IsNullOrWhiteSpace($ServerDir) -or -not (Test-Path -LiteralPath $ServerDir)) { return $false }
    $other = @(Get-ChildItem -LiteralPath $ServerDir -Force | Where-Object { $_.Name -ne 'steamapps' })
    return ($other.Count -gt 0)
}

# ---------------------------------------------------------------------------
# Mise a jour AsaApi (loader de plugins ARK: Survival Ascended) + plugins (ArkShop, etc.)
# ---------------------------------------------------------------------------
# AsaApi est un mecanisme de mise a jour COMPLETEMENT DIFFERENT du jeu lui-meme
# (Start-GdSServerUpdate ci-dessus) : pas de SteamCMD, distribue en zip unique sur les releases
# GitHub publiques du depot officiel https://github.com/ArkServerApi/AsaApi (confirme aout 2026 -
# l'ancien depot ServersHub/AsaApiLoader est deprecie, voir notes de version ASADedicatedManager
# 1.6.5.6). La plupart des plugins (ArkShop compris) sont eux distribues sur un site payant
# (ark-server-api.com) sans API publique - pas d'equivalent "verifier/telecharger" automatique
# possible, seulement une installation/mise a jour depuis un zip fourni par l'utilisateur.

function Copy-GdSTreePreservingUserFiles {
    <# Copie recursive d'un dossier source vers une destination, en ECRASANT tout fichier deja
       present SAUF les fichiers de donnees utilisateur (config.json, et bases de donnees SQLite
       *.db/*.db-shm/*.db-wal) qui existent DEJA a destination - meme principe que le bug connu
       documente dans ASADedicatedManager ("exclude ArkApi\Plugins\Permissions\config.json if
       exist when updating"), verifie de plus contre le contenu reel du zip AsaApi 2.03 (contient
       un config.json racine ET ArkApi\Plugins\Permissions\config.json). Utilisee par la mise a
       jour d'AsaApi et l'installation de plugins (ArkShop, etc.) pour ne jamais ecraser le shop,
       les permissions ou les soldes des joueurs deja en place. Renvoie la liste des chemins
       relatifs preserves (non ecrases). #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)
    $src = $Source.TrimEnd('\')
    $preserveNames = @('config.json')
    $preserveExtensions = @('.db', '.db-shm', '.db-wal')
    $preserved = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $src -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($src.Length).TrimStart('\')
        $destPath = Join-Path $Destination $rel
        $isUserData = ($_.Name -in $preserveNames) -or ($_.Extension -in $preserveExtensions)
        if ($isUserData -and (Test-Path -LiteralPath $destPath)) {
            $preserved.Add($rel)
            return
        }
        $destDir = Split-Path -Parent $destPath
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $destPath -Force
    }
    @($preserved)
}

function Get-GdSAsaApiBinDir {
    <# Dossier ou vivent AsaApiLoader.exe et ArkAscendedServer.exe - meme calcul que
       GetStartCommand de l'adaptateur ArkAscended (ligne dupliquee volontairement plutot que
       couplee, GetStartCommand prenant $cfg complet et non un profil quelconque). #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'ShooterGame\Binaries\Win64'
}

function Test-GdSAsaApiInstalled {
    param($Cfg)
    Test-Path -LiteralPath (Join-Path (Get-GdSAsaApiBinDir -Cfg $Cfg) 'AsaApiLoader.exe')
}

function Test-GdSAsaApiEnabled {
    <# Vrai si l'API est installee ET non desactivee sur ce profil (champ AsaApiDisabled, absent =
       active). Les mises a jour automatiques passent par ici ; Test-GdSAsaApiInstalled reste le
       test de presence physique des fichiers. #>
    param([Parameter(Mandatory)]$Cfg)
    (-not $Cfg.AsaApiDisabled) -and (Test-GdSAsaApiInstalled -Cfg $Cfg)
}

function Set-GdSAsaApiEnabledFor {
    <# Active/desactive l'API d'un profil designe par nom. Ne supprime aucun fichier : seul
       l'executable lance au prochain demarrage change (voir GetStartCommand). #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][bool]$Enabled
    )
    # Get-GdSConfigFor renvoie { Config; Entry } : c'est .Config qu'il faut modifier et sauvegarder.
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    $cfg | Add-Member -NotePropertyName AsaApiDisabled -NotePropertyValue (-not $Enabled) -Force
    # Un choix manuel (ou une reactivation) annule toujours une desactivation automatique.
    foreach ($p in 'AsaApiAutoDisabledReason', 'AsaApiAutoDisabledHash') { $cfg.PSObject.Properties.Remove($p) }
    Save-GdSConfigFor -ServerName $ServerName -Config $cfg
}

function Set-GdSAsaApiAutoDisabledFor {
    <# Desactivation de l'API PAR GDS (pas par l'utilisateur), avec sa raison :
       'cache' = fichier cache pas publie pour ce build -> reactivee automatiquement a sa publication
       (Invoke-GdSAsaApiAutoFix) ; 'echec' = la carte ne demarrait pas avec l'API -> pas de
       reactivation automatique (elle rebloquerait), l'utilisateur la reactive dans Parametres. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][ValidateSet('cache', 'echec')][string]$Reason,
        [string]$Hash
    )
    Set-GdSAsaApiEnabledFor -ServerName $ServerName -Enabled $false
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    $cfg | Add-Member -NotePropertyName AsaApiAutoDisabledReason -NotePropertyValue $Reason -Force
    if ($Hash) { $cfg | Add-Member -NotePropertyName AsaApiAutoDisabledHash -NotePropertyValue $Hash -Force }
    Save-GdSConfigFor -ServerName $ServerName -Config $cfg
}

function Get-GdSAsaApiStuckCacheHash {
    <# Empreinte de ArkAscendedServer.exe si la carte (API active) est bloquee au demarrage sur un
       fichier cache que les developpeurs de l'API n'ont pas encore publie, sinon $null.
       D'abord le journal de l'API (local, rapide), puis confirmation reseau : on ne conclut jamais
       a l'absence sur une simple panne reseau (Test-GdSAsaApiCachePublished renvoie alors $null). #>
    param([Parameter(Mandatory)]$Cfg)
    try {
        if (-not (Test-GdSAsaApiEnabled -Cfg $Cfg)) { return $null }
        $bin = Get-GdSAsaApiBinDir -Cfg $Cfg
        $log = Get-ChildItem -Path (Join-Path $bin 'logs\ArkApi_*.log') -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | Select-Object -Last 1
        if (-not $log -or ((Get-Date) - $log.LastWriteTime).TotalMinutes -gt 5) { return $null }
        $tail = @(Get-Content -LiteralPath $log.FullName -Tail 5)
        if (-not ($tail -match 'unavailable or invalid\. Retrying|no verified cache matches this executable')) { return $null }
        $hash = (Get-FileHash -LiteralPath (Join-Path $bin 'ArkAscendedServer.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((Test-GdSAsaApiCachePublished -Hash $hash -Urls @(Get-GdSAsaApiCacheUrls -Cfg $Cfg)) -eq $false) { return $hash }
    } catch {}
    $null
}

function Invoke-GdSAsaApiAutoFix {
    <#
      Appele par l'anticrash (toutes les 2 min, serveur actif). Demande utilisateur 2026-12-14 :
      GdS doit voir que c'est l'API qui bloque et agir seul, puis la remettre des que possible.
      - Carte bloquee sur un fichier cache non publie : API desactivee ('cache'), redemarrage
        immediat sans l'API (aucun joueur ne peut etre connecte : le monde n'est pas charge).
      - API desactivee par GdS pour 'cache' et fichier maintenant publie : API reactivee puis
        redemarrage avec le preavis habituel (Invoke-ScheduledRestart.ps1 dans un processus a part :
        annonces, mise a jour, nouveaux essais). Verification reseau au plus toutes les 10 min.
      Renvoie une ligne pour le journal, $null s'il n'y avait rien a faire.
    #>
    $name = Get-GdSActiveServerName
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return $null }
    if (Test-GdSScheduledRestartInProgress) { return $null }   # le redemarrage programme s'en occupe
    if (-not (Get-GdSServerStatus).Running) { return $null }   # l'anticrash le demarre d'abord
    $cfg = Get-GdSConfig

    $stuck = Get-GdSAsaApiStuckCacheHash -Cfg $cfg
    if ($stuck) {
        Set-GdSAsaApiAutoDisabledFor -ServerName $name -Reason cache -Hash $stuck
        Send-GdSDiscordMessage -Kind Restart -Message "$name : l'API ARK n'est pas encore prete pour ce nouveau build (fichier pas publie par ses developpeurs). Je demarre la carte SANS l'API : boutique indisponible pour l'instant. Elle sera reactivee automatiquement des que le fichier sera publie."
        $r = Restart-GdSServer -WaitSeconds 10
        $msg = "API bloquee (fichier cache absent) : API desactivee, redemarrage sans l'API - $($r.Message)"
        Write-GdSIncidentLog -Message $msg -ServerName $name
        return $msg
    }

    if ($cfg.AsaApiDisabled -and $cfg.AsaApiAutoDisabledReason -eq 'cache') {
        $stamp = Get-GdSServerDataPath -FileName 'asaapi-autoreenable.check'
        if ((Test-Path -LiteralPath $stamp) -and ((Get-Date) - (Get-Item -LiteralPath $stamp).LastWriteTime).TotalMinutes -lt 10) { return $null }
        Set-Content -LiteralPath $stamp -Value (Get-Date).ToString('o') -Encoding UTF8
        $hash = try { (Get-FileHash -LiteralPath (Join-Path (Get-GdSAsaApiBinDir -Cfg $cfg) 'ArkAscendedServer.exe') -Algorithm SHA256).Hash.ToLowerInvariant() } catch { $null }
        if (-not $hash -or (Test-GdSAsaApiCachePublished -Hash $hash -Urls @(Get-GdSAsaApiCacheUrls -Cfg $cfg)) -ne $true) { return $null }
        Set-GdSAsaApiEnabledFor -ServerName $name -Enabled $true
        Send-GdSDiscordMessage -Kind Restart -Message "$name : le fichier de l'API ARK est publie. Je reactive l'API (boutique) : redemarrage avec preavis de 5 min."
        $script = Join-Path $PSScriptRoot '..\Invoke-ScheduledRestart.ps1'
        Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$script`"", '-ServerName', "`"$name`"")
        $msg = "Fichier cache publie : API reactivee, redemarrage avec preavis lance."
        Write-GdSIncidentLog -Message $msg -ServerName $name
        return $msg
    }
    $null
}

function Set-GdSAsaApiEnabledForGame {
    <# Active/desactive l'API de toutes les cartes ARK ou elle est installee, en respectant les
       exclusions des actions groupees (Get-GdSServerNamesForGame). Renvoie les profils modifies. #>
    param([Parameter(Mandatory)][bool]$Enabled)
    foreach ($name in @(Get-GdSServerNamesForGame -Game 'ArkAscended')) {
        $cfg = (Get-GdSConfigFor -ServerName $name).Config
        if (Test-GdSAsaApiInstalled -Cfg $cfg) {
            Set-GdSAsaApiEnabledFor -ServerName $name -Enabled $Enabled
            $name
        }
    }
}

# ---------------------------------------------------------------------------
# Fichier cache d'AsaApi par build du jeu. Depuis AsaApi 2.x, l'API telecharge au demarrage
# <SHA-256 de ArkAscendedServer.exe>.zip ; tant que ses developpeurs ne l'ont pas publie pour un
# nouveau build, un serveur avec l'API reessaie sans fin et ne demarre pas (v97.17, 2026-11-08).
# ---------------------------------------------------------------------------

function Get-GdSAsaApiCacheStatePath {
    Join-Path $PSScriptRoot '..\asaapi-cache-state.json'
}

function Get-GdSAsaApiCacheUrls {
    <# Adresses de telechargement lues dans le config.json de l'API du serveur, sinon celles
       livrees avec AsaApi 2.1. #>
    param([Parameter(Mandatory)]$Cfg)
    $urls = @()
    try {
        $path = Join-Path (Get-GdSAsaApiBinDir -Cfg $Cfg) 'config.json'
        $download = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).settings.AutomaticCacheDownload
        $urls = @($download.DownloadCacheURLs) + @($download.DownloadCacheURL) | Where-Object { $_ }
    } catch {}
    if (-not $urls) {
        $urls = 'https://cdn.pelayori.com/cache/', 'https://cdn.shadowhunter.co.za/cache/', 'https://cdn.shadowhunter-systems.co.za/cache/'
    }
    $urls | Select-Object -Unique
}

function Get-GdSHttpStatus {
    <# Code HTTP d'une requete HEAD, $null si le serveur n'a pas pu etre joint. #>
    param([Parameter(Mandatory)][string]$Url)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        [int](Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 15).StatusCode
    } catch {
        if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { $null }
    }
}

function Test-GdSAsaApiCachePublished {
    <# $true si une adresse propose le fichier, $false si toutes repondent 404, $null si au moins
       une n'a pas pu repondre clairement (on ne conclut pas a l'absence sur une panne reseau). #>
    param([Parameter(Mandatory)][string]$Hash, [Parameter(Mandatory)][string[]]$Urls)
    $unknown = $false
    foreach ($url in $Urls) {
        $status = Get-GdSHttpStatus -Url "$($url.TrimEnd('/'))/$Hash.zip"
        if ($status -eq 200) { return $true }
        if ($status -ne 404) { $unknown = $true }
    }
    if ($unknown) { $null } else { $false }
}

function Get-GdSAsaApiCacheReport {
    <# Une ligne par carte ARK ou l'API est installee. Lent (empreinte + reseau) : a lancer en Job.
       L'empreinte n'est calculee qu'une fois par build (cartes aux executables identiques). #>
    param([string[]]$ServerNames)
    if (-not $PSBoundParameters.ContainsKey('ServerNames')) { $ServerNames = @(Get-GdSServerNamesForGame -Game 'ArkAscended') }
    $hashes = @{}
    $published = @{}
    foreach ($name in $ServerNames) {
        try {
            $cfg = (Get-GdSConfigFor -ServerName $name).Config
            if (-not (Test-GdSAsaApiInstalled -Cfg $cfg)) { continue }
            $exe = Get-Item -LiteralPath (Join-Path (Get-GdSAsaApiBinDir -Cfg $cfg) 'ArkAscendedServer.exe')
            $key = "$($exe.Length)|$($exe.LastWriteTimeUtc.Ticks)"
            if (-not $hashes.ContainsKey($key)) { $hashes[$key] = (Get-FileHash -LiteralPath $exe.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
            $hash = $hashes[$key]
            if (-not $published.ContainsKey($hash)) { $published[$hash] = Test-GdSAsaApiCachePublished -Hash $hash -Urls @(Get-GdSAsaApiCacheUrls -Cfg $cfg) }
            [PSCustomObject]@{ ServerName = $name; Hash = $hash; ApiEnabled = (-not $cfg.AsaApiDisabled); CachePublished = $published[$hash] }
        } catch {
            [PSCustomObject]@{ ServerName = $name; Hash = $null; ApiEnabled = $null; CachePublished = $null }
        }
    }
}

function Invoke-GdSAsaApiCacheWatch {
    <# Verifie les cartes et previent une seule fois sur Discord quand un fichier attendu (vu absent
       lors d'une verification precedente) vient d'etre publie. L'etat survit aux relances. #>
    $rows = @(Get-GdSAsaApiCacheReport)
    $path = Get-GdSAsaApiCacheStatePath
    $state = $null
    if (Test-Path -LiteralPath $path) { try { $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch {} }
    $missing = @($state.Missing | Where-Object { $_ })
    $notified = @($state.Notified | Where-Object { $_ })
    $newly = @()
    foreach ($group in ($rows | Where-Object { $_.Hash } | Group-Object Hash)) {
        $published = $group.Group[0].CachePublished
        if ($published -eq $false -and $missing -notcontains $group.Name) { $missing += $group.Name }
        if ($published -eq $true -and $missing -contains $group.Name) {
            if ($notified -notcontains $group.Name) {
                $waiting = @($group.Group | Where-Object { -not $_.ApiEnabled } | ForEach-Object { $_.ServerName })
                $message = "Le fichier de compatibilite de l'API ARK est publie pour le build installe."
                if ($waiting.Count -gt 0) { $message += "`nCartes ou reactiver l'API : $($waiting -join ', ')" }
                Send-GdSArkClusterDiscordMessage -Message $message -Kind General
                $notified += $group.Name
                $newly += $group.Name
            }
            $missing = @($missing | Where-Object { $_ -ne $group.Name })
        }
    }
    [PSCustomObject]@{ Missing = @($missing | Select-Object -Last 20); Notified = @($notified | Select-Object -Last 20) } |
        ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    [PSCustomObject]@{ Rows = $rows; NewlyPublished = ($newly.Count -gt 0) }
}

function Get-GdSAsaApiPreUpdateWarning {
    <# Avant une mise a jour : le fichier cache depend de l'executable du nouveau build, inconnu
       avant son telechargement. On avertit donc des qu'un build plus recent est annonce par Steam
       sur une carte dont l'API est active. Sans reseau (lecture du cache local seulement). #>
    param([Parameter(Mandatory)][string[]]$ServerNames)
    $latest = Get-GdSSteamLatestBuildCached -AppId '2430930'
    if (-not $latest) { return '' }
    foreach ($name in $ServerNames) {
        $cfg = (Get-GdSConfigFor -ServerName $name).Config
        if (-not (Test-GdSAsaApiEnabled -Cfg $cfg)) { continue }
        $installed = Get-GdSInstalledBuildIdFor -Cfg $cfg -AppId '2430930'
        if ($installed -and $installed -ne [string]$latest.BuildId) {
            return "`n`nATTENTION : un nouveau build du jeu ($($latest.BuildId)) va etre installe. L'API peut ne pas etre encore prete pour lui : le serveur ne demarrerait alors pas avec l'API. L'etat exact sera verifie juste apres la mise a jour."
        }
    }
    ''
}

function Get-GdSAsaApiVersionMarkerPath {
    param($Cfg)
    Join-Path (Get-GdSAsaApiBinDir -Cfg $Cfg) 'ArkApi\GdSAsaApiVersion.txt'
}

function Get-GdSAsaApiInstalledVersion {
    <# AsaApiLoader.exe et ArkApi\AsaApi.dll n'embarquent aucune version lisible
       (FileVersionInfo.FileVersion vide, verifie sur la release 2.03) et le zip officiel ne
       contient aucun fichier de version - le seul suivi possible est un marqueur ecrit par
       GdSJeux lui-meme apres chaque installation/mise a jour reussie. Absent = installe
       manuellement avant ce suivi (ou jamais mis a jour via GdSJeux) : $null plutot qu'une
       fausse version, pour que l'appelant sache qu'il ne peut pas comparer. #>
    param($Cfg)
    $path = Get-GdSAsaApiVersionMarkerPath -Cfg $Cfg
    if (Test-Path -LiteralPath $path) { return (Get-Content -LiteralPath $path -Raw).Trim() }
    $null
}

function Get-GdSAsaApiLatestRelease {
    <# API GitHub publique, pas d'authentification necessaire (releases publiques). Un seul asset
       .zip par release - verifie sur le tag 2.03 (AsaApi_2.03.zip). #>
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/ArkServerApi/AsaApi/releases/latest' -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 20
    $asset = $release.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1
    if (-not $asset) { throw "Aucun asset .zip trouve dans la derniere release AsaApi (tag $($release.tag_name))." }
    [PSCustomObject]@{ Tag = [string]$release.tag_name; DownloadUrl = [string]$asset.browser_download_url; AssetName = [string]$asset.name }
}

function Install-GdSAsaApiUpdate {
    <#
      Verifie/installe la derniere version d'AsaApi. Ne fait RIEN si AsaApi n'est pas deja
      installe sur ce profil (un serveur ARK "vanilla" reste vanilla tant que l'utilisateur ne
      l'installe pas explicitement une premiere fois via -FirstInstall) - evite qu'une simple
      mise a jour du jeu transforme silencieusement un serveur sans API en serveur avec API.
      Preserve toujours les config.json/bases de donnees des plugins deja installes (voir
      Copy-GdSTreePreservingUserFiles). Renvoie Updated=$false, Skipped=$true si AsaApi n'est pas
      installe ; Updated=$false, Skipped=$false si deja a jour ; Updated=$true sinon.
    #>
    param($Cfg, [switch]$FirstInstall, [switch]$Force)
    if (-not $FirstInstall -and -not (Test-GdSAsaApiInstalled -Cfg $Cfg)) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $true; Version = $null }
    }
    $latest = Get-GdSAsaApiLatestRelease
    $installed = Get-GdSAsaApiInstalledVersion -Cfg $Cfg
    if (-not $Force -and $installed -and $installed -eq $latest.Tag) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $false; Version = $installed }
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSAsaApi_$([guid]::NewGuid().ToString('N'))"
    $zipPath = Join-Path $tempDir 'AsaApi.zip'
    $extractDir = Join-Path $tempDir 'extract'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        Invoke-WebRequest -Uri $latest.DownloadUrl -OutFile $zipPath -TimeoutSec 120
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
        $binDir = Get-GdSAsaApiBinDir -Cfg $Cfg
        if (-not (Test-Path -LiteralPath $binDir)) { New-Item -ItemType Directory -Path $binDir -Force | Out-Null }
        Copy-GdSTreePreservingUserFiles -Source $extractDir -Destination $binDir | Out-Null
        Set-Content -LiteralPath (Get-GdSAsaApiVersionMarkerPath -Cfg $Cfg) -Value $latest.Tag -NoNewline
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = $latest.Tag }
}

function Update-GdSAsaApiForGame {
    <# Bouton "Verifier / mettre a jour l'API", depuis n'importe quelle carte : traite toutes les
       cartes ARK ou l'API est installee, y compris celles ou elle est decochee (leurs fichiers
       restent a jour, sans effet tant qu'elles demarrent en natif). Respecte les exclusions des
       actions groupees, sauf -IncludeServerName : la carte d'ou l'utilisateur a clique.
       Une carte allumee est sautee (fichiers verrouilles, et ne jamais deconnecter de joueurs) et
       l'echec d'une carte n'arrete pas les autres. Synchrone : a lancer dans un Job. #>
    param([string]$IncludeServerName)
    $names = @(Get-GdSServerNamesForGame -Game 'ArkAscended')
    if ($IncludeServerName -and $names -notcontains $IncludeServerName) { $names += $IncludeServerName }
    foreach ($name in $names) {
        $status = 'Erreur'; $version = $null; $message = $null
        try {
            $cfg = (Get-GdSConfigFor -ServerName $name).Config
            if (-not (Test-GdSAsaApiInstalled -Cfg $cfg)) { continue }
            if ((Get-GdSServerStatusFor -ServerName $name).Running) {
                $status = 'Allumee'
            } else {
                $r = Install-GdSAsaApiUpdate -Cfg $cfg
                $version = $r.Version
                $status = if ($r.Updated) { 'MiseAJour' } else { 'DejaAJour' }
            }
        } catch { $message = $_.Exception.Message }
        [PSCustomObject]@{ ServerName = $name; Status = $status; Version = $version; Message = $message }
    }
}

function Install-GdSArkPlugin {
    <#
      Installe/met a jour un plugin AsaApi (ArkShop, WebBuy, Permissions custom, etc.) depuis un
      zip fourni par l'utilisateur - la plupart de ces plugins (ArkShop compris) sont distribues
      sur un site payant (ark-server-api.com) sans API publique, donc pas d'equivalent
      "Get-GdSAsaApiLatestRelease" possible ici. Detecte si le zip contient un unique dossier
      racine (cas standard - son nom devient le nom du plugin, ses fichiers vont directement dans
      ArkApi\Plugins\<nom>) ou des fichiers directement a la racine (nom de plugin deduit du nom
      du fichier zip) - evite la duplication de dossier deja observee sur ce profil de test
      (ArkApi\Plugins\ArkShop\ArkShop\...), consequence d'une extraction manuelle sans cette
      detection. Preserve toujours les config.json/bases de donnees deja presents. Renvoie le nom
      du plugin installe.
    #>
    param($Cfg, [Parameter(Mandatory)][string]$ZipPath)
    if (-not (Test-Path -LiteralPath $ZipPath)) { throw "Fichier zip introuvable: $ZipPath" }
    if (-not (Test-GdSAsaApiInstalled -Cfg $Cfg)) { throw "AsaApi (AsaApiLoader.exe) n'est pas installe sur ce serveur - installe/mets d'abord a jour AsaApi." }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSArkPlugin_$([guid]::NewGuid().ToString('N'))"
    $extractDir = Join-Path $tempDir 'extract'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        Expand-Archive -LiteralPath $ZipPath -DestinationPath $extractDir -Force
        $topEntries = @(Get-ChildItem -LiteralPath $extractDir)
        if ($topEntries.Count -eq 1 -and $topEntries[0].PSIsContainer) {
            $pluginRoot = $topEntries[0].FullName
            $pluginName = $topEntries[0].Name
        } else {
            $pluginRoot = $extractDir
            $pluginName = [System.IO.Path]::GetFileNameWithoutExtension($ZipPath)
        }
        $destDir = Join-Path (Get-GdSAsaApiBinDir -Cfg $Cfg) "ArkApi\Plugins\$pluginName"
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        Copy-GdSTreePreservingUserFiles -Source $pluginRoot -Destination $destDir | Out-Null
        $pluginName
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Update-GdSArkShopFilesForGame {
    <# Bouton "Mise a jour ArkShop", depuis n'importe quelle carte : copie les fichiers choisis dans
       ArkApi\Plugins\ArkShop de toutes les cartes ARK ou ce dossier existe. config.json et bases de
       donnees deja presents ne sont jamais ecrases (Copy-GdSTreePreservingUserFiles). Exclusions des
       actions groupees respectees sauf -IncludeServerName (la carte du clic), carte allumee sautee
       (DLL verrouillee, ne jamais deconnecter de joueurs), l'echec d'une carte n'arrete pas les
       autres. Synchrone : a lancer dans un Job. #>
    param([Parameter(Mandatory)][string[]]$FilePaths, [string]$IncludeServerName)
    $stagingDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSArkShopFiles_$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
    try {
        # Copie prealable : un fichier source manquant annule tout avant de toucher une seule carte.
        foreach ($file in $FilePaths) { Copy-Item -LiteralPath $file -Destination $stagingDir -Force -ErrorAction Stop }
        $names = @(Get-GdSServerNamesForGame -Game 'ArkAscended')
        if ($IncludeServerName -and $names -notcontains $IncludeServerName) { $names += $IncludeServerName }
        foreach ($name in $names) {
            $status = 'Erreur'; $copied = 0; $preserved = @(); $message = $null
            try {
                $cfg = (Get-GdSConfigFor -ServerName $name).Config
                if (-not (Test-GdSAsaApiInstalled -Cfg $cfg)) { continue }
                $destDir = Join-Path (Get-GdSAsaApiBinDir -Cfg $cfg) 'ArkApi\Plugins\ArkShop'
                if (-not (Test-Path -LiteralPath $destDir)) {
                    $status = 'SansArkShop'
                } elseif ((Get-GdSServerStatusFor -ServerName $name).Running) {
                    $status = 'Allumee'
                } else {
                    $preserved = @(Copy-GdSTreePreservingUserFiles -Source $stagingDir -Destination $destDir)
                    $copied = $FilePaths.Count - $preserved.Count
                    $status = 'Installe'
                }
            } catch { $message = $_.Exception.Message }
            [PSCustomObject]@{ ServerName = $name; Status = $status; Copied = $copied; Preserved = $preserved; Message = $message }
        }
    } finally {
        Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-GdSArkModsCachePath {
    <# Les mods CurseForge n'ont qu'un ID numerique dans Mods/DisabledMods (le format -mods=/
       ActiveMods= confirme par la doc communautaire ARK Ascended) - ce petit fichier JSON sert
       UNIQUEMENT a garder un Nom/Url lisibles pour l'affichage dans la grille "Mods installes" de
       GdSJeux (l'utilisateur les fournit a la main via Install-GdSArkMod, voir onglet Mods -
       l'API de recherche CurseForge exige une cle 3rd-party approuvee manuellement par Overwolf,
       pas d'acces instantane comme umod.org/Rust, donc pas de recherche integree pour l'instant).
       Il n'influence jamais le lancement du serveur (seuls les champs Mods/DisabledMods et le
       mirroir ActiveMods dans le .ini comptent, voir GetStartCommand) - purement cosmetique/cache,
       peut etre supprime sans consequence fonctionnelle. #>
    param($Cfg)
    Join-Path (Get-GdSArkModsConfigObject -Cfg $Cfg).ServerDir 'gds_arkmods_cache.json'
}

function Get-GdSArkModsConfigObject {
    <# Juste l'objet config (accepte un config.json lu OU un resultat de Get-GdSConfigFor), SANS
       chercher le nom du serveur. Get-GdSArkModsConfigPayload, elle, relit servers.json + jusqu'a
       14 config.json pour trouver ce nom, dont seule l'ecriture (Save-GdSArkModsConfig) a besoin -
       appelee 4 a 5 fois par carte par les fonctions de lecture ci-dessous, ca coutait ~0.75 s a
       chaque changement d'onglet ARK (mesure 2026-11-02). Les fonctions de lecture utilisent donc
       celle-ci. #>
    param($Cfg)
    if ($Cfg.PSObject.Properties['Config']) { return $Cfg.Config }
    $Cfg
}

function Get-GdSArkModsConfigPayload {
    param($Cfg)
    if ($Cfg.PSObject.Properties['Config']) {
        $serverName = if ($Cfg.PSObject.Properties['Entry'] -and $Cfg.Entry.PSObject.Properties['Name']) { [string]$Cfg.Entry.Name } else { $null }
        return [PSCustomObject]@{ Config = $Cfg.Config; ServerName = $serverName }
    }

    $serverName = $null
    if ($Cfg.PSObject.Properties['ServerDir'] -and $Cfg.ServerDir) {
        try {
            $registry = Get-GdSServersRegistry
            foreach ($entry in @($registry.Servers)) {
                $configPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
                if (-not (Test-Path -LiteralPath $configPath)) { continue }
                $candidate = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                if ($candidate.PSObject.Properties['ServerDir'] -and [string]::Equals([string]$candidate.ServerDir, [string]$Cfg.ServerDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $serverName = [string]$entry.Name
                    break
                }
            }
        } catch {
            $serverName = $null
        }
    }

    [PSCustomObject]@{ Config = $Cfg; ServerName = $serverName }
}

function Save-GdSArkModsConfig {
    param($Cfg)
    $cfgPayload = Get-GdSArkModsConfigPayload -Cfg $Cfg
    if ($cfgPayload.ServerName) {
        Save-GdSConfigFor -ServerName $cfgPayload.ServerName -Config $cfgPayload.Config
        return
    }
    Save-GdSConfig -Config $cfgPayload.Config
}

$script:GdSJsonFileCache = @{}

function Read-GdSJsonFileCached {
    <# ConvertFrom-Json d'un fichier, garde en memoire tant que sa date de modification ET sa taille
       ne changent pas sur disque (relu sinon). $null si le fichier est absent ou vide ; une erreur
       de JSON remonte comme avant. Utilise par l'affichage des mods ARK, qui relisait a chaque
       changement d'onglet les config.json, gds_arkmods_cache.json et library.json (~100 Ko) des
       12 cartes (~250 ms, mesure 2026-11-02). LECTURE SEULE : l'objet renvoye est partage, ne pas
       le modifier. #>
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $item) { $script:GdSJsonFileCache.Remove($Path); return $null }
    $cached = $script:GdSJsonFileCache[$Path]
    if ($cached -and $cached.MTime -eq $item.LastWriteTimeUtc -and $cached.Length -eq $item.Length) { return $cached.Value }
    $raw = Get-Content -LiteralPath $Path -Raw
    $value = if ($raw) { $raw | ConvertFrom-Json } else { $null }
    $script:GdSJsonFileCache[$Path] = @{ MTime = $item.LastWriteTimeUtc; Length = $item.Length; Value = $value }
    $value
}

function Get-GdSArkModsCache {
    param($Cfg)
    $path = Get-GdSArkModsCachePath -Cfg (Get-GdSArkModsConfigObject -Cfg $Cfg)
    # Table neuve a chaque appel (Install-GdSArkMod la modifie avant de l'enregistrer) - seul le
    # JSON lu est partage, et il n'est jamais modifie.
    $obj = Read-GdSJsonFileCached -Path $path
    if (-not $obj) { return @{} }
    $map = @{}
    foreach ($prop in $obj.PSObject.Properties) { $map[$prop.Name] = $prop.Value }
    $map
}

function Save-GdSArkModsCache {
    param($Cfg, [Parameter(Mandatory)][hashtable]$Cache)
    $path = Get-GdSArkModsCachePath -Cfg (Get-GdSArkModsConfigObject -Cfg $Cfg)
    $Cache | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path -Encoding utf8
}

function Get-GdSArkLocalModsLibraryPath {
    param($Cfg)
    Join-Path (Get-GdSArkModsConfigObject -Cfg $Cfg).ServerDir 'ShooterGame\Binaries\Win64\ShooterGame\ModsUserData\83374\library.json'
}

function Get-GdSArkLocalModsMetadata {
    param($Cfg)
    $path = Get-GdSArkLocalModsLibraryPath -Cfg $Cfg
    try {
        $library = Read-GdSJsonFileCached -Path $path
        if (-not $library) { return @{} }
    } catch {
        return @{}
    }

    $map = @{}
    foreach ($mod in @($library.installedMods)) {
        if (-not $mod.details -or -not $mod.details.iD) { continue }
        $id = [string]$mod.details.iD
        $map[$id] = [PSCustomObject]@{
            Name = if ($mod.details.name) { [string]$mod.details.name } else { $id }
            Url  = if ($mod.details.links -and $mod.details.links.websiteUrl) { [string]$mod.details.links.websiteUrl } else { $null }
        }
    }
    $map
}

function Merge-GdSArkModsMetadata {
    param(
        [Parameter(Mandatory)][hashtable]$Target,
        [hashtable]$Source
    )
    if (-not $Source) { return }
    foreach ($id in @($Source.Keys)) {
        $meta = $Source[$id]
        if (-not $meta -or -not $meta.Name -or [string]$meta.Name -eq [string]$id) { continue }
        if ($Target[$id] -and $Target[$id].Name -and [string]$Target[$id].Name -ne [string]$id) { continue }
        $Target[$id] = [PSCustomObject]@{
            Name = [string]$meta.Name
            Url  = if ($meta.Url) { [string]$meta.Url } else { $null }
        }
    }
}

function Get-GdSArkKnownModsMetadata {
    <# Construit une petite memoire locale des noms CurseForge deja vus par le cluster ARK. Cela
       evite d'afficher seulement le numero quand on ajoute un mod deja telecharge sur une autre map,
       sans faire de requete reseau au demarrage ni utiliser l'API CurseForge protegee par cle. #>
    param($Cfg)
    $ownCfg = Get-GdSArkModsConfigObject -Cfg $Cfg
    $map = @{}
    Merge-GdSArkModsMetadata -Target $map -Source (Get-GdSArkModsCache -Cfg $ownCfg)
    Merge-GdSArkModsMetadata -Target $map -Source (Get-GdSArkLocalModsMetadata -Cfg $ownCfg)

    try {
        $registry = Get-GdSServersRegistry
        foreach ($entry in @($registry.Servers)) {
            if ($entry.Game -and [string]$entry.Game -ne 'ArkAscended') { continue }
            $configPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($entry.ConfigPath)" }
            $candidate = Read-GdSJsonFileCached -Path $configPath
            if (-not $candidate) { continue }
            if (-not $candidate.PSObject.Properties['ServerDir'] -or -not $candidate.ServerDir) { continue }
            Merge-GdSArkModsMetadata -Target $map -Source (Get-GdSArkModsCache -Cfg $candidate)
            Merge-GdSArkModsMetadata -Target $map -Source (Get-GdSArkLocalModsMetadata -Cfg $candidate)
        }
    } catch {
        # Meilleur effort seulement : l'affichage des noms ne doit jamais bloquer l'onglet Mods.
    }

    $map
}

function Get-GdSArkInstalledMods {
    <# Fusionne Mods (actifs) + DisabledMods (desactives, voir ConfigFields ArkAscended) avec le
       cache Nom/Url local (voir Get-GdSArkModsCache) - un ID sans entree dans le cache (ajoute a
       la main dans la config plutot que via la recherche) s'affiche avec son ID brut comme Nom
       plutot que d'echouer. #>
    param($Cfg)
    $cfg = Get-GdSArkModsConfigObject -Cfg $Cfg
    $cache = Get-GdSArkModsCache -Cfg $cfg
    $localMetadata = Get-GdSArkLocalModsMetadata -Cfg $cfg
    $knownMetadata = Get-GdSArkKnownModsMetadata -Cfg $cfg
    $activeMods = @(if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) } else { @() })
    $disabledMods = @(if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) } else { @() })
    $items = @()
    foreach ($id in $activeMods) {
        $meta = if ($cache[$id] -and $cache[$id].Name -and $cache[$id].Name -ne $id) { $cache[$id] } elseif ($localMetadata[$id]) { $localMetadata[$id] } elseif ($knownMetadata[$id]) { $knownMetadata[$id] } else { $cache[$id] }
        $items += [PSCustomObject]@{ Id = $id; Name = if ($meta) { $meta.Name } else { $id }; Url = if ($meta) { $meta.Url } else { $null }; Enabled = $true }
    }
    foreach ($id in $disabledMods) {
        $meta = if ($cache[$id] -and $cache[$id].Name -and $cache[$id].Name -ne $id) { $cache[$id] } elseif ($localMetadata[$id]) { $localMetadata[$id] } elseif ($knownMetadata[$id]) { $knownMetadata[$id] } else { $cache[$id] }
        $items += [PSCustomObject]@{ Id = $id; Name = if ($meta) { $meta.Name } else { $id }; Url = if ($meta) { $meta.Url } else { $null }; Enabled = $false }
    }
    $items
}

function Install-GdSArkMod {
    <# Contrairement a Install-GdSUmodPlugin (Rust), il n'y a AUCUN fichier a telecharger : le
       serveur ARK recupere lui-meme le mod via CurseForge au demarrage a partir de son ID (deja le
       comportement de -mods=.../ActiveMods=..., voir GetStartCommand) - "installer" un mod ARK
       revient juste a ajouter son ID au champ Mods et a memoriser son Nom/Url dans le cache local
       pour l'affichage. Ne fait rien si l'ID est deja present (actif ou desactive). #>
    param($Cfg, [Parameter(Mandatory)][string]$Id, [string]$Name, [string]$Url)
    $cfgPayload = Get-GdSArkModsConfigPayload -Cfg $Cfg
    $cfg = $cfgPayload.Config
    $activeMods = @(if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) } else { @() })
    $disabledMods = @(if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) } else { @() })
    if ($activeMods -contains $Id -or $disabledMods -contains $Id) { return $false }
    $activeMods += $Id
    if ($cfg.PSObject.Properties['Mods']) { $cfg.Mods = $activeMods } else { $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue $activeMods }
    Save-GdSArkModsConfig -Cfg $Cfg
    $cache = Get-GdSArkModsCache -Cfg $cfg
    $knownMetadata = Get-GdSArkKnownModsMetadata -Cfg $cfg
    $known = if ($knownMetadata[$Id]) { $knownMetadata[$Id] } else { $null }
    $resolvedName = if ($Name) { $Name } elseif ($known -and $known.Name -and [string]$known.Name -ne $Id) { [string]$known.Name } else { $null }
    $resolvedUrl = if ($Url) { $Url } elseif ($known -and $known.Url) { [string]$known.Url } else { $null }
    if ($resolvedName -or $resolvedUrl) {
        $cache[$Id] = @{ Name = if ($resolvedName) { $resolvedName } else { $Id }; Url = $resolvedUrl }
        Save-GdSArkModsCache -Cfg $cfg -Cache $cache
    }
    $true
}

function Set-GdSArkModEnabled {
    <# Deplace un ID de mod entre Mods (actif) et DisabledMods (desactive) - equivalent
       Set-GdSRustPluginEnabled (Rust) mais sur deux listes d'IDs plutot que deux dossiers, puisqu'un
       mod ARK n'a pas de fichier local a deplacer. Attention : les variables locales ne doivent
       JAMAIS s'appeler $enabled/$disabled ici - PowerShell n'est pas sensible a la casse sur les
       noms de variables, et le parametre $Enabled (bool) serait silencieusement ecrase par une
       variable locale $enabled (bug reel rencontre et corrige le 2026-09-13). #>
    param($Cfg, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][bool]$Enabled)
    $cfgPayload = Get-GdSArkModsConfigPayload -Cfg $Cfg
    $cfg = $cfgPayload.Config
    $activeMods = @(if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) } else { @() })
    $disabledMods = @(if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) } else { @() })
    $activeMods = @($activeMods | Where-Object { $_ -ne $Id })
    $disabledMods = @($disabledMods | Where-Object { $_ -ne $Id })
    if ($Enabled) { $activeMods += $Id } else { $disabledMods += $Id }
    if ($cfg.PSObject.Properties['Mods']) { $cfg.Mods = $activeMods } else { $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue $activeMods }
    if ($cfg.PSObject.Properties['DisabledMods']) { $cfg.DisabledMods = $disabledMods } else { $cfg | Add-Member -NotePropertyName DisabledMods -NotePropertyValue $disabledMods }
    Save-GdSArkModsConfig -Cfg $Cfg
}

function Remove-GdSArkMod {
    param($Cfg, [Parameter(Mandatory)][string]$Id)
    $cfgPayload = Get-GdSArkModsConfigPayload -Cfg $Cfg
    $cfg = $cfgPayload.Config
    $activeMods = @(if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) } else { @() })
    $disabledMods = @(if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) } else { @() })
    $activeMods = @($activeMods | Where-Object { $_ -ne $Id })
    $disabledMods = @($disabledMods | Where-Object { $_ -ne $Id })
    if ($cfg.PSObject.Properties['Mods']) { $cfg.Mods = $activeMods } else { $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue $activeMods }
    if ($cfg.PSObject.Properties['DisabledMods']) { $cfg.DisabledMods = $disabledMods } else { $cfg | Add-Member -NotePropertyName DisabledMods -NotePropertyValue $disabledMods }
    Save-GdSArkModsConfig -Cfg $Cfg
    $cache = Get-GdSArkModsCache -Cfg $cfg
    if ($cache.ContainsKey($Id)) { $cache.Remove($Id); Save-GdSArkModsCache -Cfg $cfg -Cache $cache }
}

function Get-GdSArkModsSyncPlan {
    <# Logique PURE de la synchro de mods entre serveurs ARK (aucune I/O, testee seule) : a partir des
       mods choisis sur la source (dans l'ordre de la source, avec leur etat actif/desactive) et des
       listes Mods/DisabledMods de la cible, calcule les nouvelles listes.
       - un mod absent de la cible est AJOUTE a la fin (ordre relatif de la source conserve - l'ordre de
         chargement compte pour ARK) dans l'etat qu'il a sur la source (actif ou desactive) ;
       - un mod deja present (actif OU desactive) n'est jamais duplique ; avec -AlignState seulement,
         son etat est aligne sur celui de la source ;
       - rien n'est jamais retire de la cible. #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceMods,
        [AllowEmptyCollection()][string[]]$TargetMods = @(),
        [AllowEmptyCollection()][string[]]$TargetDisabledMods = @(),
        [switch]$AlignState
    )
    $active = New-Object System.Collections.Generic.List[string]
    $off = New-Object System.Collections.Generic.List[string]
    foreach ($id in @($TargetMods)) { if ($id -and -not $active.Contains([string]$id)) { $active.Add([string]$id) } }
    foreach ($id in @($TargetDisabledMods)) { if ($id -and -not $off.Contains([string]$id)) { $off.Add([string]$id) } }
    $added = New-Object System.Collections.Generic.List[string]
    $present = New-Object System.Collections.Generic.List[string]
    $realigned = New-Object System.Collections.Generic.List[string]
    foreach ($mod in @($SourceMods)) {
        $id = [string]$mod.Id
        if (-not $id) { continue }
        $wasActive = $active.Contains($id)
        $wasOff = $off.Contains($id)
        if (-not $wasActive -and -not $wasOff) {
            if ($mod.Enabled) { $active.Add($id) } else { $off.Add($id) }
            $added.Add($id)
            continue
        }
        $present.Add($id)
        if ($AlignState) {
            if ($mod.Enabled -and $wasOff) {
                [void]$off.Remove($id); $active.Add($id); $realigned.Add($id)
            } elseif (-not $mod.Enabled -and $wasActive) {
                [void]$active.Remove($id); $off.Add($id); $realigned.Add($id)
            }
        }
    }
    [PSCustomObject]@{
        Mods           = @($active)
        DisabledMods   = @($off)
        Added          = @($added)
        AlreadyPresent = @($present)
        StateChanged   = @($realigned)
        Changed        = (($added.Count + $realigned.Count) -gt 0)
    }
}

function Get-GdSArkModsSyncTargets {
    <# Serveurs ARK Ascended vers lesquels on peut synchroniser les mods depuis $SourceServer : profils
       ArkAscended ouverts, hors source et hors profils bac a sable. Running = etat reel (un serveur deja
       lance devra redemarrer pour charger les mods ajoutes). #>
    param([Parameter(Mandatory)][string]$SourceServer)
    $registry = Get-GdSServersRegistry
    foreach ($entry in @($registry.Servers)) {
        if ([string]$entry.Game -ne 'ArkAscended') { continue }
        if ([string]$entry.Name -eq $SourceServer) { continue }
        if ($entry.PSObject.Properties['Closed'] -and $entry.Closed) { continue }
        if ($entry.PSObject.Properties['Sandbox'] -and $entry.Sandbox) { continue }
        $running = $false
        try { $running = [bool](Get-GdSServerStatusFor -ServerName ([string]$entry.Name)).Running } catch { $running = $false }
        [PSCustomObject]@{ Name = [string]$entry.Name; Running = $running }
    }
}

function Sync-GdSArkModsToServers {
    <# Copie les mods choisis d'un serveur ARK source vers les serveurs cibles choisis (ajout seulement,
       voir Get-GdSArkModsSyncPlan). Ne touche que les champs Mods/DisabledMods des PROFILS (jamais un .ini :
       ActiveMods est reecrit a chaque demarrage a partir de Mods, voir GetStartCommand) et jamais un
       serveur en cours d'execution - il devra redemarrer pour charger les nouveaux mods. Chaque profil
       modifie est sauvegarde avant ecriture (config.json.bak_<horodatage>) et ecrit par NOM via
       Save-GdSConfigFor (jamais le serveur actif). Un echec sur une cible n'arrete pas les autres.
       Retourne un objet par cible : Status = Updated | Unchanged | Skipped | Error. #>
    param(
        [Parameter(Mandatory)][string]$SourceServer,
        [Parameter(Mandatory)][string[]]$ModIds,
        [Parameter(Mandatory)][string[]]$TargetServers,
        [switch]$AlignState
    )
    $source = Get-GdSConfigFor -ServerName $SourceServer
    if ([string]$source.Entry.Game -ne 'ArkAscended') {
        throw "Le serveur source '$SourceServer' n'est pas un serveur ARK Ascended."
    }
    $wanted = @($ModIds | ForEach-Object { [string]$_ } | Where-Object { $_ } | Select-Object -Unique)
    if ($wanted.Count -eq 0) { throw 'Aucun mod selectionne.' }
    $installed = @(Get-GdSArkInstalledMods -Cfg $source)
    $selected = @($installed | Where-Object { $wanted -contains [string]$_.Id })
    $absent = @($wanted | Where-Object { @($selected | ForEach-Object { [string]$_.Id }) -notcontains $_ })
    if ($absent.Count -gt 0) { throw "Mod(s) absent(s) du serveur source '$SourceServer' : $($absent -join ', ')." }
    $knownNames = Get-GdSArkKnownModsMetadata -Cfg $source

    $results = @()
    foreach ($targetName in @($TargetServers | Where-Object { $_ } | Select-Object -Unique)) {
        $base = [ordered]@{ ServerName = $targetName; Status = ''; Added = @(); AlreadyPresent = @(); StateChanged = @(); Running = $false; RestartRequired = $false; Message = '' }
        if ($targetName -eq $SourceServer) {
            $base.Status = 'Skipped'; $base.Message = 'Serveur source.'
            $results += [PSCustomObject]$base
            continue
        }
        try {
            $resolved = Get-GdSConfigFor -ServerName $targetName
            if ([string]$resolved.Entry.Game -ne 'ArkAscended') {
                $base.Status = 'Skipped'; $base.Message = "Pas un serveur ARK Ascended."
                $results += [PSCustomObject]$base
                continue
            }
            $cfg = $resolved.Config
            $plan = Get-GdSArkModsSyncPlan -SourceMods $selected `
                -TargetMods @(if ($cfg.PSObject.Properties['Mods']) { @($cfg.Mods) } else { @() }) `
                -TargetDisabledMods @(if ($cfg.PSObject.Properties['DisabledMods']) { @($cfg.DisabledMods) } else { @() }) `
                -AlignState:$AlignState
            $base.Added = @($plan.Added); $base.AlreadyPresent = @($plan.AlreadyPresent); $base.StateChanged = @($plan.StateChanged)
            try { $base.Running = [bool](Get-GdSServerStatusFor -ServerName $targetName).Running } catch { $base.Running = $false }
            if (-not $plan.Changed) {
                $base.Status = 'Unchanged'; $base.Message = 'Deja a jour.'
                $results += [PSCustomObject]$base
                continue
            }
            $cfgPath = if ([System.IO.Path]::IsPathRooted($resolved.Entry.ConfigPath)) { $resolved.Entry.ConfigPath } else { Join-Path $PSScriptRoot "..\$($resolved.Entry.ConfigPath)" }
            if (Test-Path -LiteralPath $cfgPath) {
                Copy-Item -LiteralPath $cfgPath -Destination ("{0}.bak_{1}" -f $cfgPath, (Get-Date -Format 'yyyyMMdd_HHmmss')) -Force
            }
            if ($cfg.PSObject.Properties['Mods']) { $cfg.Mods = @($plan.Mods) } else { $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue @($plan.Mods) }
            if ($cfg.PSObject.Properties['DisabledMods']) { $cfg.DisabledMods = @($plan.DisabledMods) } else { $cfg | Add-Member -NotePropertyName DisabledMods -NotePropertyValue @($plan.DisabledMods) }
            Save-GdSConfigFor -ServerName $targetName -Config $cfg

            # Noms/URL lisibles pour la grille de la cible (cosmetique, meilleur effort - jamais bloquant).
            try {
                $cache = Get-GdSArkModsCache -Cfg $resolved
                $touched = $false
                foreach ($id in @($plan.Added)) {
                    $meta = $knownNames[$id]
                    if ($meta -and $meta.Name -and [string]$meta.Name -ne $id -and -not $cache.ContainsKey($id)) {
                        $cache[$id] = @{ Name = [string]$meta.Name; Url = if ($meta.Url) { [string]$meta.Url } else { $null } }
                        $touched = $true
                    }
                }
                if ($touched) { Save-GdSArkModsCache -Cfg $resolved -Cache $cache }
            } catch { $null = $_ }

            $base.Status = 'Updated'
            $base.RestartRequired = [bool]$base.Running
            $base.Message = if ($base.Running) { 'Modifie - redemarrage necessaire pour charger les mods.' } else { 'Modifie - pris en compte au prochain demarrage.' }
        } catch {
            $base.Status = 'Error'; $base.Message = $_.Exception.Message
        }
        $results += [PSCustomObject]$base
    }
    $results
}

function Get-GdSOxideRootDir {
    <# Contrairement a AsaApi (sous-dossier ShooterGame\Binaries\Win64), le zip officiel Oxide.Rust
       s'extrait DIRECTEMENT a la racine de l'installation Rust (il ajoute des DLL dans
       RustDedicated_Data\Managed\ et cree/peuple un dossier oxide\ a la racine) - equivalent
       "racine du serveur" pour ce jeu, jamais un sous-dossier imbrique. #>
    param($Cfg)
    $Cfg.ServerDir
}

function Test-GdSOxideInstalled {
    <# Detecte l'assembly injecte par Oxide plutot que le dossier oxide\ (qui peut n'exister
       qu'apres le tout premier lancement post-installation sur certaines versions du zip) - point
       de detection plus fiable, meme principe que AsaApiLoader.exe pour AsaApi. #>
    param($Cfg)
    Test-Path -LiteralPath (Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'RustDedicated_Data\Managed\Oxide.Rust.dll')
}

function Get-GdSOxideVersionMarkerPath {
    param($Cfg)
    Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\GdSOxideVersion.txt'
}

function Get-GdSOxideInstalledVersion {
    <# Meme demarche que Get-GdSAsaApiInstalledVersion : aucune version lisible de facon fiable
       dans les DLL Oxide elles-memes depuis ce script, seul un marqueur ecrit par GdSJeux apres
       chaque installation/mise a jour reussie permet la comparaison. Absent = installe
       manuellement avant ce suivi (ou jamais mis a jour via GdSJeux). #>
    param($Cfg)
    $path = Get-GdSOxideVersionMarkerPath -Cfg $Cfg
    if (Test-Path -LiteralPath $path) { return (Get-Content -LiteralPath $path -Raw).Trim() }
    $null
}

function Get-GdSOxideLatestRelease {
    <# Depot officiel OxideMod/Oxide.Rust (build CI publie a chaque mise a jour du jeu) - API
       GitHub publique, pas d'authentification necessaire. La release publie desormais AU MOINS
       deux .zip (ex: "Oxide.Rust-linux.zip" et "Oxide.Rust.zip") - il faut explicitement ecarter
       les builds Linux/Mac et ne jamais prendre "le premier .zip trouve" (bug reel 2026-09-13:
       RustDedicated est Windows ici, mais Oxide.Rust-linux.zip a ete installe par erreur, ce qui
       fait planter la couche Steamworks/A2S en boucle - serveur invisible sur Steam meme en LAN). #>
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/OxideMod/Oxide.Rust/releases/latest' -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 20
    $windowsAssets = $release.assets | Where-Object { $_.name -like '*.zip' -and $_.name -notmatch '(?i)linux|mac|osx' }
    $asset = $windowsAssets | Where-Object { $_.name -eq 'Oxide.Rust.zip' } | Select-Object -First 1
    if (-not $asset) { $asset = $windowsAssets | Select-Object -First 1 }
    if (-not $asset) { throw "Aucun asset .zip Windows trouve dans la derniere release Oxide.Rust (tag $($release.tag_name))." }
    [PSCustomObject]@{ Tag = [string]$release.tag_name; DownloadUrl = [string]$asset.browser_download_url; AssetName = [string]$asset.name }
}

function Install-GdSOxideUpdate {
    <#
      Verifie/installe la derniere version d'Oxide (equivalent Install-GdSAsaApiUpdate pour ARK).
      Ne fait RIEN si Oxide n'est pas deja installe sur ce profil sauf -FirstInstall - un serveur
      Rust "vanilla" reste vanilla tant que l'utilisateur ne l'installe pas explicitement une
      premiere fois. Preserve toujours les config.json/bases de donnees des plugins deja installes
      sous oxide\ (voir Copy-GdSTreePreservingUserFiles) - typiquement oxide\data\*.json et
      oxide\config\*.json des plugins deja configures. Renvoie Updated=$false, Skipped=$true si
      Oxide n'est pas installe ; Updated=$false, Skipped=$false si deja a jour ; Updated=$true
      sinon.
    #>
    param($Cfg, [switch]$FirstInstall, [switch]$Force)
    if (-not $FirstInstall -and -not (Test-GdSOxideInstalled -Cfg $Cfg)) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $true; Version = $null }
    }
    $latest = Get-GdSOxideLatestRelease
    $installed = Get-GdSOxideInstalledVersion -Cfg $Cfg
    if (-not $Force -and $installed -and $installed -eq $latest.Tag) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $false; Version = $installed }
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSOxide_$([guid]::NewGuid().ToString('N'))"
    $zipPath = Join-Path $tempDir 'Oxide.Rust.zip'
    $extractDir = Join-Path $tempDir 'extract'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        Invoke-WebRequest -Uri $latest.DownloadUrl -OutFile $zipPath -TimeoutSec 120
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
        $rootDir = Get-GdSOxideRootDir -Cfg $Cfg
        if (-not (Test-Path -LiteralPath $rootDir)) { New-Item -ItemType Directory -Path $rootDir -Force | Out-Null }
        Copy-GdSTreePreservingUserFiles -Source $extractDir -Destination $rootDir | Out-Null
        $markerPath = Get-GdSOxideVersionMarkerPath -Cfg $Cfg
        $markerDir = Split-Path -Parent $markerPath
        if (-not (Test-Path -LiteralPath $markerDir)) { New-Item -ItemType Directory -Path $markerDir -Force | Out-Null }
        Set-Content -LiteralPath $markerPath -Value $latest.Tag -NoNewline
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = $latest.Tag }
}

function Install-GdSRustPlugin {
    <#
      Installe/met a jour un plugin Oxide dans oxide\plugins\ - a la difference des plugins AsaApi
      (toujours un zip avec son propre dossier), la grande majorite des plugins Oxide/uMod sont
      distribues comme un SEUL fichier .cs (compile a la volee par Oxide au demarrage/reload), pas
      une archive. Accepte donc soit un .cs (copie directe, ecrase l'ancienne version du meme nom -
      c'est le but d'une mise a jour, la config/les donnees du plugin vivent SEPAREMENT sous
      oxide\config\ et oxide\data\ et ne sont jamais touchees ici), soit un .zip pour les plugins
      plus rares qui incluent des fichiers additionnels (meme logique de preservation que
      Copy-GdSTreePreservingUserFiles). Renvoie le nom du plugin installe (sans extension).
    #>
    param($Cfg, [Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Fichier de plugin introuvable: $Path" }
    if (-not (Test-GdSOxideInstalled -Cfg $Cfg)) { throw "Oxide n'est pas installe sur ce serveur - installe/mets d'abord a jour Oxide." }

    $pluginsDir = Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\plugins'
    if (-not (Test-Path -LiteralPath $pluginsDir)) { New-Item -ItemType Directory -Path $pluginsDir -Force | Out-Null }

    $extension = [System.IO.Path]::GetExtension($Path)
    if ($extension -eq '.cs') {
        $destPath = Join-Path $pluginsDir (Split-Path -Leaf $Path)
        Copy-Item -LiteralPath $Path -Destination $destPath -Force
        return [System.IO.Path]::GetFileNameWithoutExtension($Path)
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSRustPlugin_$([guid]::NewGuid().ToString('N'))"
    $extractDir = Join-Path $tempDir 'extract'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        Expand-Archive -LiteralPath $Path -DestinationPath $extractDir -Force
        Copy-GdSTreePreservingUserFiles -Source $extractDir -Destination $pluginsDir | Out-Null
        [System.IO.Path]::GetFileNameWithoutExtension($Path)
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-GdSRustDisabledPluginsDir {
    <# Sous-dossier dedie aux plugins desactives - Oxide ne charge que les .cs directement sous
       oxide\plugins\ (jamais les sous-dossiers), donc y deplacer un .cs suffit a le retirer du
       jeu sans toucher a sa config/donnees (oxide\config, oxide\data restent inchangees). #>
    param($Cfg)
    Join-Path (Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\plugins') '_disabled'
}

function Get-GdSRustInstalledPlugins {
    <# Liste les plugins Oxide installes (fichiers .cs sous oxide\plugins\, actifs ou desactives
       sous oxide\plugins\_disabled\) - equivalent Rust de Get-PalModsFolderItems, pour le panneau
       "Plugins installes" de l'onglet Mods. Renvoie un tableau vide (jamais une exception) si
       Oxide n'est pas installe ou si le dossier n'existe pas encore (aucun plugin installe). #>
    param($Cfg)
    $pluginsDir = Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\plugins'
    if (-not (Test-Path -LiteralPath $pluginsDir)) { return @() }
    # @(...) au moment de l'affectation garantit un vrai tableau PowerShell des maintenant (0, 1
    # ou N elements) ; la virgule unaire au retour empeche ensuite l'appelant de recevoir un objet
    # nu au lieu d'un tableau a 1 element - JAMAIS les deux empiles (double emballage = un tableau
    # a 1 element CONTENANT le vrai tableau, bug reel trouve par un test ici meme le 2026-09-13).
    $items = @(Get-ChildItem -LiteralPath $pluginsDir -Filter '*.cs' -File | ForEach-Object {
        [PSCustomObject]@{
            Name         = $_.Name
            SizeKB       = [math]::Round($_.Length / 1KB, 1)
            LastModified = $_.LastWriteTime
            FullName     = $_.FullName
            Enabled      = $true
        }
    })
    $disabledDir = Get-GdSRustDisabledPluginsDir -Cfg $Cfg
    if (Test-Path -LiteralPath $disabledDir) {
        $items += @(Get-ChildItem -LiteralPath $disabledDir -Filter '*.cs' -File | ForEach-Object {
            [PSCustomObject]@{
                Name         = $_.Name
                SizeKB       = [math]::Round($_.Length / 1KB, 1)
                LastModified = $_.LastWriteTime
                FullName     = $_.FullName
                Enabled      = $false
            }
        })
    }
    , $items
}

function Get-GdSRustPluginConfigFiles {
    <# Liste les fichiers de config JSON des plugins Oxide installes (oxide\config\*.json) - permet
       a la GUI de proposer un editeur generique (Better Loot, Building Health, etc. generent tous
       un .json de reglages sous ce dossier apres leur premier chargement par le serveur). Renvoie
       un tableau vide (jamais une exception) si Oxide n'est pas installe ou si aucune config
       n'existe encore (le plugin doit avoir tourne au moins une fois pour generer son .json). #>
    param($Cfg)
    $configDir = Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\config'
    if (-not (Test-Path -LiteralPath $configDir)) { return @() }
    $items = @(Get-ChildItem -LiteralPath $configDir -Filter '*.json' -File | ForEach-Object {
        [PSCustomObject]@{
            Name         = [System.IO.Path]::GetFileNameWithoutExtension($_.Name)
            FullName     = $_.FullName
            LastModified = $_.LastWriteTime
        }
    })
    , $items
}

function Set-GdSRustPluginEnabled {
    <# Active/desactive un plugin Oxide deja installe SANS le desinstaller : deplace son .cs entre
       oxide\plugins\ et oxide\plugins\_disabled\ (voir Get-GdSRustDisabledPluginsDir). La config
       et les donnees du plugin (oxide\config\, oxide\data\) ne sont jamais touchees - seul le .cs
       bouge, donc reactiver un plugin retrouve ses reglages existants. #>
    param($Cfg, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Enabled)
    $fileName = if ($Name -like '*.cs') { $Name } else { "$Name.cs" }
    $pluginsDir = Join-Path (Get-GdSOxideRootDir -Cfg $Cfg) 'oxide\plugins'
    $disabledDir = Get-GdSRustDisabledPluginsDir -Cfg $Cfg
    if ($Enabled) {
        $source = Join-Path $disabledDir $fileName
        $dest = Join-Path $pluginsDir $fileName
        if (-not (Test-Path -LiteralPath $source)) { throw "Plugin desactive introuvable: $fileName" }
    } else {
        $source = Join-Path $pluginsDir $fileName
        $dest = Join-Path $disabledDir $fileName
        if (-not (Test-Path -LiteralPath $source)) { throw "Plugin actif introuvable: $fileName" }
        if (-not (Test-Path -LiteralPath $disabledDir)) { New-Item -ItemType Directory -Path $disabledDir -Force | Out-Null }
    }
    Move-Item -LiteralPath $source -Destination $dest -Force
}

function Search-GdSUmodPlugins {
    <#
      Recherche de plugins sur umod.org pour un jeu donne. Le site principal (pages HTML
      /plugins, /plugins?query=...) est derriere une protection Cloudflare (JS challenge) qui
      bloque tout appel HTTP simple comme Invoke-RestMethod - INCLUANT depuis ce serveur, pas
      seulement dans l'environnement de dev. En revanche l'endpoint /plugins/search.json (verifie
      manuellement le 2026-09-13) repond directement en JSON SANS challenge, tout comme
      /plugins/<slug>.json et /plugins/<slug>.cs - ce sont ces 3 endpoints "assets" qui sont
      utilises ici et pour Install-GdSUmodPlugin, jamais les pages HTML.

      L'API pagine a 10 resultats par page (non configurable, "per_page" fixe cote serveur) - pour
      eviter de limiter l'utilisateur a seulement les 10 premiers (retour utilisateur reel du
      2026-09-13), -MaxPages recupere PLUSIEURS pages automatiquement et les concatene en une
      seule liste. Plafonne a 10 pages (100 resultats) par defaut pour rester raisonnable en
      nombre de requetes/temps de reponse - une recherche generique peut avoir des dizaines de
      pages, aucune raison de toutes les charger d'un coup.

      Renvoie un tableau d'objets (vide si aucun resultat), jamais une exception pour une
      recherche sans resultat.
    #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [string]$Game = 'rust',
        [int]$MaxPages = 10
    )
    $result = New-Object System.Collections.Generic.List[object]
    $total = 0
    $lastPage = 1
    $fetchedPages = 0
    for ($page = 1; $page -le $MaxPages; $page++) {
        $uri = "https://umod.org/plugins/search.json?query=$([uri]::EscapeDataString($Query))&game=$([uri]::EscapeDataString($Game))&page=$page"
        $response = Invoke-RestMethod -Uri $uri -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 20
        $total = [int]$response.total
        $lastPage = [int]$response.last_page
        $fetchedPages++
        foreach ($item in @($response.data)) {
            $result.Add([PSCustomObject]@{
                Name           = [string]$item.title
                Slug           = [string]$item.slug
                Author         = [string]$item.author
                Description    = [string]$item.description
                LatestVersion  = [string]$item.latest_release_version_formatted
                Downloads      = [int]$item.downloads
                DownloadUrl    = [string]$item.download_url
                Url            = [string]$item.url
            })
        }
        if ($page -ge $lastPage) { break }
    }
    [PSCustomObject]@{
        Results      = $result.ToArray()
        Total        = $total
        LastPage     = $lastPage
        FetchedPages = $fetchedPages
    }
}

function Install-GdSUmodPlugin {
    <#
      Telecharge le .cs d'un plugin umod.org par son slug (voir Search-GdSUmodPlugins pour trouver
      un slug) et l'installe via Install-GdSRustPlugin (meme garde-fous : refuse si Oxide n'est pas
      installe, ne touche jamais oxide\config\/oxide\data\). Recupere d'abord le detail JSON du
      plugin (/plugins/<slug>.json, verifie manuellement le 2026-09-13, aucun challenge Cloudflare)
      pour connaitre son download_url EXACT - le nom de fichier officiel est en PascalCase (ex:
      "Backpacks.cs") et doit correspondre au nom de la classe C# qu'Oxide compile ; reconstruire
      le nom depuis le slug (minuscules-avec-tirets, ex: "backpack-button" pour "BackpackButton")
      donnerait un nom de fichier different de la classe declaree dans le code.
    #>
    param($Cfg, [Parameter(Mandatory)][string]$Slug)
    $details = Invoke-RestMethod -Uri "https://umod.org/plugins/$Slug.json" -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 20
    if (-not $details.download_url) { throw "Aucune URL de telechargement trouvee pour le plugin '$Slug'." }
    $fileName = Split-Path -Leaf ([Uri]$details.download_url).LocalPath

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSUmodPlugin_$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        $csPath = Join-Path $tempDir $fileName
        # | Out-Null par prudence : Invoke-WebRequest -OutFile n'emet normalement rien, mais
        # aucune garantie absolue (et un test avec un mock qui laisse fuir une valeur l'a deja
        # prouve) - sans cette suppression, une sortie non voulue ici se retrouverait concatenee
        # au vrai retour de Install-GdSRustPlugin ci-dessous (PowerShell agrege TOUTES les sorties
        # non supprimees d'une fonction dans son flux de retour).
        Invoke-WebRequest -Uri $details.download_url -OutFile $csPath -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 30 | Out-Null
        Install-GdSRustPlugin -Cfg $Cfg -Path $csPath
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-GdSPalDefenderBinDir {
    <# Meme dossier que Get-PalServerLogPath (Pal\Binaries\Win64) - PalDefender s'installe par
       injection DLL (d3d9.dll charge PalDefender.dll via l'ordre de recherche Windows), pas dans
       un sous-dossier dedie comme AsaApi. #>
    param($Cfg)
    Join-Path $Cfg.ServerDir 'Pal\Binaries\Win64'
}

function Test-GdSPalDefenderInstalled {
    param($Cfg)
    Test-Path -LiteralPath (Join-Path (Get-GdSPalDefenderBinDir -Cfg $Cfg) 'PalDefender.dll')
}

function Get-GdSPalDefenderInstalledVersion {
    <# Contrairement a AsaApi, PalDefender.dll expose sa vraie version via
       VersionInfo.ProductVersion (verifie sur la 1.8.3 et la 1.9.1) - pas besoin d'un marqueur
       ecrit a la main comme pour AsaApi. #>
    param($Cfg)
    $dllPath = Join-Path (Get-GdSPalDefenderBinDir -Cfg $Cfg) 'PalDefender.dll'
    if (-not (Test-Path -LiteralPath $dllPath)) { return $null }
    $version = (Get-Item -LiteralPath $dllPath).VersionInfo.ProductVersion
    if ([string]::IsNullOrWhiteSpace($version)) { return $null }
    $version.Trim()
}

function Get-GdSPalDefenderLatestRelease {
    <# API GitHub publique. La release contient 3 assets : PalDefender.dll, d3d9.dll (le proxy qui
       charge PalDefender.dll dans le process du serveur dedie) et un PalDefender.zip (tout, y
       compris un Config.json par defaut qu'on ne veut jamais ecraser) - on ne prend que les 2
       .dll, jamais le zip. #>
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/Ultimeit/PalDefender/releases/latest' -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 20
    $palDefenderAsset = $release.assets | Where-Object { $_.name -eq 'PalDefender.dll' } | Select-Object -First 1
    $d3d9Asset = $release.assets | Where-Object { $_.name -eq 'd3d9.dll' } | Select-Object -First 1
    if (-not $palDefenderAsset -or -not $d3d9Asset) { throw "Assets PalDefender.dll/d3d9.dll introuvables dans la derniere release PalDefender (tag $($release.tag_name))." }
    [PSCustomObject]@{
        Tag            = ([string]$release.tag_name).TrimStart('v')
        PalDefenderUrl = [string]$palDefenderAsset.browser_download_url
        D3d9Url        = [string]$d3d9Asset.browser_download_url
    }
}

function Install-GdSPalDefenderUpdate {
    <#
      Verifie/installe la derniere version de PalDefender (anti-triche Palworld). Voir l'incident
      reel du 2026-09-08 : une mise a jour du jeu (Palworld v1.0.4) a rendu la 1.8.3 alors
      installee incompatible - PalDefender.dll plantait le serveur (0xc0000409) a chaque connexion
      de joueur, corrige manuellement en installant la 1.9.1. Ne fait RIEN si PalDefender n'est
      pas deja installe sur ce profil (meme philosophie qu'Install-GdSAsaApiUpdate : ne jamais
      installer silencieusement un outil tiers absent). L'ancienne version est renommee
      '.bak-<horodatage>' au lieu d'etre ecrasee - permet de revenir en arriere comme lors de
      l'incident. Le serveur doit etre arrete (les deux DLL sont verrouillees par le process
      sinon) - non revérifié ici, meme contrat qu'Install-GdSAsaApiUpdate qui laisse l'appelant
      s'en assurer.
    #>
    param($Cfg, [switch]$Force)
    if (-not (Test-GdSPalDefenderInstalled -Cfg $Cfg)) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $true; Version = $null }
    }
    $latest = Get-GdSPalDefenderLatestRelease
    $installed = Get-GdSPalDefenderInstalledVersion -Cfg $Cfg
    if (-not $Force -and $installed -and $installed -eq $latest.Tag) {
        return [PSCustomObject]@{ Updated = $false; Skipped = $false; Version = $installed }
    }

    $binDir = Get-GdSPalDefenderBinDir -Cfg $Cfg
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSPalDefender_$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        $newPalDefender = Join-Path $tempDir 'PalDefender.dll'
        $newD3d9 = Join-Path $tempDir 'd3d9.dll'
        Invoke-WebRequest -Uri $latest.PalDefenderUrl -OutFile $newPalDefender -TimeoutSec 60
        Invoke-WebRequest -Uri $latest.D3d9Url -OutFile $newD3d9 -TimeoutSec 60

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $currentPalDefender = Join-Path $binDir 'PalDefender.dll'
        $currentD3d9 = Join-Path $binDir 'd3d9.dll'
        if (Test-Path -LiteralPath $currentPalDefender) { Move-Item -LiteralPath $currentPalDefender -Destination (Join-Path $binDir "PalDefender.dll.bak-$stamp") -Force }
        if (Test-Path -LiteralPath $currentD3d9) { Move-Item -LiteralPath $currentD3d9 -Destination (Join-Path $binDir "d3d9.dll.bak-$stamp") -Force }
        Move-Item -LiteralPath $newPalDefender -Destination $currentPalDefender -Force
        Move-Item -LiteralPath $newD3d9 -Destination $currentD3d9 -Force
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = $latest.Tag }
}

# ---------------------------------------------------------------------------
# Tache planifiee - sauvegarde automatique
# ---------------------------------------------------------------------------

function Invoke-GdSAutoBackup {
    <#
      Coeur testable de la tache planifiee AutoBackup. Le script Invoke-AutoBackup.ps1 garde
      uniquement la selection du profil et l'ecriture du journal; cette fonction orchestre la
      sauvegarde puis la retention avec la config du profil actif.
    #>
    $cfg = Get-GdSConfig
    $result = New-GdSBackup -Trigger Auto
    Remove-ExpiredGdSBackups -RetentionDays $cfg.AutoBackup.RetentionDays
    [PSCustomObject]@{
        Backup        = $result
        RetentionDays = $cfg.AutoBackup.RetentionDays
    }
}

function Get-GdSAutoBackupTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'AutoBackup')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSAutoBackupTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)

    Unregister-GdSAutoBackupTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-AutoBackup.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""

    # Pas de -RepetitionDuration : Task Scheduler repete alors indefiniment.
    # (Utiliser [TimeSpan]::MaxValue provoque "Le code XML de la tache contient
    # une valeur incorrectement formatee ou hors limites" car P99999999D depasse
    # la limite du schema XML du Planificateur de taches.)
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)

    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'AutoBackup') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'AutoBackup'
}

function Unregister-GdSAutoBackupTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'AutoBackup'
}

# ---------------------------------------------------------------------------
# Resume quotidien des sauvegardes automatiques (jeu + Discord, une fois par jour)
# ---------------------------------------------------------------------------

function Send-GdSBackupDailySummary {
    <#
      Remplace les annonces individuelles des sauvegardes automatiques : lit autobackup.log,
      compte les sauvegardes des dernieres 24h (reussies vs en erreur) et envoie UN seul
      message (jeu + Discord) confirmant que tout est en ordre - ou detaillant les erreurs.
    #>
    $logFile = Get-GdSServerDataPath -FileName 'autobackup.log'

    if (-not (Test-Path $logFile)) {
        Send-GdSAnnouncement -Kind Backup -Message "Resume quotidien des sauvegardes : aucun journal de sauvegarde automatique trouve."
        return
    }

    $since = (Get-Date).AddHours(-24)
    $recentLines = Get-Content -LiteralPath $logFile -Encoding UTF8 | Where-Object {
        if ($_ -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s') {
            try { [datetime]$Matches[1] -ge $since } catch { $false }
        } else { $false }
    }

    $okLines = @($recentLines | Where-Object { $_ -match 'Backup OK' })
    $errorLines = @($recentLines | Where-Object { $_ -match 'Backup avec erreurs|ERREUR:' })
    $total = $okLines.Count + $errorLines.Count

    if ($total -eq 0) {
        $message = "Resume quotidien des sauvegardes : aucune sauvegarde automatique effectuee dans les dernieres 24h. Verifie que la tache planifiee est active."
    } elseif ($errorLines.Count -eq 0) {
        $message = "Resume quotidien des sauvegardes : $($okLines.Count)/$total sauvegardes automatiques reussies dans les dernieres 24h. Tout est en ordre."
    } else {
        $details = ($errorLines | ForEach-Object { $_ -replace '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\s+', '' }) -join "`n"
        $message = "Resume quotidien des sauvegardes : $($okLines.Count)/$total reussies, $($errorLines.Count) en erreur dans les dernieres 24h :`n$details"
    }

    Send-GdSAnnouncement -Kind Backup -Message $message
}

function Get-GdSBackupSummaryTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'BackupSummary')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSBackupSummaryTask {
    param([Parameter(Mandatory)][string]$TimeOfDay)

    Unregister-GdSBackupSummaryTask

    $serverName = Get-GdSActiveServerName
    $parsedTime = [datetime]::ParseExact($TimeOfDay, 'HH:mm', $null)
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-BackupDailySummary.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""

    $trigger = New-ScheduledTaskTrigger -Daily -At $parsedTime
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'BackupSummary') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'BackupSummary'
}

function Unregister-GdSBackupSummaryTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'BackupSummary'
}

# ---------------------------------------------------------------------------
# Tache planifiee - redemarrage quotidien programme
# ---------------------------------------------------------------------------

function Get-GdSScheduledRestartTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'ScheduledRestart')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSScheduledRestartTask {
    <#
      $TimeOfDay : heure a laquelle le serveur doit effectivement redemarrer (ex. '05:00').
      Le compte a rebours annonce (ShutdownWarningMinutes) demarre avant cette heure, pour que
      le redemarrage lui-meme tombe pile a $TimeOfDay.
    #>
    param(
        [Parameter(Mandatory)][string]$TimeOfDay,
        [int]$WarningMinutes = 5
    )
    Unregister-GdSScheduledRestartTask

    $serverName = Get-GdSActiveServerName
    $parsedTime = [datetime]::ParseExact($TimeOfDay, 'HH:mm', $null)
    $triggerTime = $parsedTime.AddMinutes(-1 * [math]::Max(0, $WarningMinutes))

    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-ScheduledRestart.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""

    $trigger = New-ScheduledTaskTrigger -Daily -At $triggerTime
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    # -Priority 4 : voir Register-GdSAntiCrashTask (le serveur relance herite de la priorite).
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -Priority 4

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'ScheduledRestart') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'ScheduledRestart'
}

function Unregister-GdSScheduledRestartTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'ScheduledRestart'
}

# ---------------------------------------------------------------------------
# Tache planifiee - annonce groupee du cluster ARK (UNE tache globale, pas par profil : contrairement
# aux autres familles ci-dessus, ceci ne depend d'aucun "serveur actif").
# ---------------------------------------------------------------------------

$script:GdSArkClusterStatusTaskName = 'GdSArkCluster-Status'

function Get-GdSArkClusterStatusTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName $script:GdSArkClusterStatusTaskName
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSArkClusterStatusTask {
    <#
      Tache unique, independante de tout profil : Invoke-ArkClusterStatus.ps1 envoie UN SEUL
      message Discord par etape (preavis, mise a jour, retour en ligne) pour l'ensemble du cluster
      ARK, au lieu d'un message par serveur - voir memoire 2026-09-07. Se declenche a
      $TimeOfDay - $WarningMinutes, comme Register-GdSScheduledRestartTask, pour rester synchronisee
      avec le redemarrage programme individuel de chaque map (toutes a la meme heure).
    #>
    param(
        [Parameter(Mandatory)][string]$TimeOfDay,
        [int]$WarningMinutes = 5
    )
    Unregister-GdSArkClusterStatusTask

    $parsedTime = [datetime]::ParseExact($TimeOfDay, 'HH:mm', $null)
    $triggerTime = $parsedTime.AddMinutes(-1 * [math]::Max(0, $WarningMinutes))

    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-ArkClusterStatus.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -WarningMinutes $WarningMinutes"

    $trigger = New-ScheduledTaskTrigger -Daily -At $triggerTime
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $script:GdSArkClusterStatusTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Unregister-GdSArkClusterStatusTask {
    Get-ScheduledTask -TaskName $script:GdSArkClusterStatusTaskName -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# Tache planifiee - verification periodique de l'IP publique
# ---------------------------------------------------------------------------

function Get-GdSPublicIPTaskState {
    $t = Get-GdSScheduledTaskCached -TaskName (Get-GdSTaskName -Family 'PublicIPCheck')
    if (-not $t) { return [PSCustomObject]@{ Exists = $false; State = 'Absent' } }
    [PSCustomObject]@{ Exists = $true; State = $t.State }
}

function Register-GdSPublicIPCheckTask {
    param([Parameter(Mandatory)][int]$IntervalMinutes)

    Unregister-GdSPublicIPCheckTask

    $serverName = Get-GdSActiveServerName
    $scriptPath = Join-Path $PSScriptRoot '..\Invoke-PublicIPCheck.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -ServerName `"$serverName`""

    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)

    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName (Get-GdSTaskName -Family 'PublicIPCheck') -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-GdSTaskOrphanLegacyFor -ServerName (Get-GdSActiveServerName) -Family 'PublicIPCheck'
}

function Unregister-GdSPublicIPCheckTask {
    Remove-GdSTaskAllNamesFor -ServerName (Get-GdSActiveServerName) -Family 'PublicIPCheck'
}

function Register-GdSEnabledAutomationTasks {
    <#
      Enregistre toutes les taches planifiees activees dans la config du serveur actif.
      Centralise le contrat des champs de config pour eviter les scripts de migration a la main
      qui confondent, par exemple, PublicIP.AutoUpdate avec un champ Enabled qui n'existe pas.
    #>
    $cfg = Get-GdSConfig
    $results = @()

    if ($cfg.AntiCrash -and $cfg.AntiCrash.Enabled) {
        Register-GdSAntiCrashTask -IntervalMinutes $cfg.AntiCrash.IntervalMinutes
        $results += [PSCustomObject]@{ Family = 'AntiCrash'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'AntiCrash') }
    }
    if ($cfg.AutoAnnounce -and $cfg.AutoAnnounce.Enabled) {
        Register-GdSAutoAnnounceTask -IntervalMinutes $cfg.AutoAnnounce.IntervalMinutes
        $results += [PSCustomObject]@{ Family = 'AutoAnnounce'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'AutoAnnounce') }
    }
    if ($cfg.AutoBackup -and $cfg.AutoBackup.Enabled) {
        Register-GdSAutoBackupTask -IntervalMinutes $cfg.AutoBackup.IntervalMinutes
        $results += [PSCustomObject]@{ Family = 'AutoBackup'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'AutoBackup') }
    }
    if ($cfg.AutoBackup -and $cfg.AutoBackup.DailySummaryEnabled) {
        Register-GdSBackupSummaryTask -TimeOfDay $cfg.AutoBackup.DailySummaryTime
        $results += [PSCustomObject]@{ Family = 'BackupSummary'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'BackupSummary') }
    }
    if ($cfg.CheatWatch -and $cfg.CheatWatch.Enabled) {
        Register-PalCheatWatchTask -IntervalMinutes $cfg.CheatWatch.IntervalMinutes
        $results += [PSCustomObject]@{ Family = 'CheatWatch'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'CheatWatch') }
    }
    if ($cfg.DamageWatch -and $cfg.DamageWatch.Enabled) {
        Register-PalDamageWatchTask -IntervalMinutes $cfg.DamageWatch.IntervalMinutes
        $results += [PSCustomObject]@{ Family = 'DamageWatch'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'DamageWatch') }
    }
    if ($cfg.PublicIP -and $cfg.PublicIP.AutoUpdate) {
        Register-GdSPublicIPCheckTask -IntervalMinutes $cfg.PublicIP.CheckIntervalMinutes
        $results += [PSCustomObject]@{ Family = 'PublicIPCheck'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'PublicIPCheck') }
    }
    if ($cfg.ScheduledRestart -and $cfg.ScheduledRestart.Enabled) {
        $warningMinutes = 5
        if ($cfg.Announcements -and $cfg.Announcements.PSObject.Properties.Name -contains 'ShutdownWarningMinutes') {
            $warningMinutes = $cfg.Announcements.ShutdownWarningMinutes
        }
        Register-GdSScheduledRestartTask -TimeOfDay $cfg.ScheduledRestart.TimeOfDay -WarningMinutes $warningMinutes
        $results += [PSCustomObject]@{ Family = 'ScheduledRestart'; Registered = $true; TaskName = (Get-GdSTaskName -Family 'ScheduledRestart') }
    }

    return @($results)
}

# ---------------------------------------------------------------------------
# Version publique : premier demarrage et mises a jour.
#
# Chaque installation est INDEPENDANTE : ses reglages (config.json, servers.json, servers\...)
# restent sur son ordinateur et ne sont jamais envoyes nulle part. Le seul acces Internet fait par
# GDS Jeux lui-meme pour sa propre mise a jour est une LECTURE de la page publique des versions
# (GitHub Releases) du depot indique dans update.json. Aucune cle, aucun compte, aucun lien avec
# une autre installation.
# ---------------------------------------------------------------------------

function Get-GdSCommunityName {
    <# Reglage MACHINE facultatif "CommunityName" du config.json a la racine (ex. le nom de ta
       communaute). Absent ou vide = rien. Seulement LU : GDS Jeux ne l'ecrit jamais tout seul. #>
    param([string]$Root = (Get-GdSRepoRoot))
    try {
        $path = Join-Path $Root 'config.json'
        if (-not (Test-Path -LiteralPath $path)) { return '' }
        $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($cfg.PSObject.Properties['CommunityName'] -and $cfg.CommunityName) { return ([string]$cfg.CommunityName).Trim() }
    } catch {}
    return ''
}

function Get-GdSBrandedText {
    <# Texte + nom de communaute (CommunityName du config.json) : 'GDS Jeux - Cluster ARK MaCommu'
       (Suffix) ou 'Palworld Dedicated Server (MaCommu)' (Parentheses). Sans CommunityName :
       Suffix = texte seul, Parentheses = '(GDS Jeux)'. #>
    param(
        [Parameter(Mandatory)][string]$Text,
        [ValidateSet('Suffix', 'Parentheses')][string]$Style = 'Suffix',
        [string]$Root = (Get-GdSRepoRoot)
    )
    $name = Get-GdSCommunityName -Root $Root
    if ($Style -eq 'Parentheses') {
        if ($name) { return "$Text ($name)" }
        return "$Text (GDS Jeux)"
    }
    if ($name) { return "$Text $name" }
    return $Text
}

function Get-GdSRepoRoot {
    Split-Path -Parent $PSScriptRoot
}

function Get-GdSUpdateLogPath {
    Join-Path (Get-GdSRepoRoot) 'gdsjeux-update.log'
}

function Write-GdSUpdateLog {
    param([Parameter(Mandatory)][string]$Message)
    try {
        "[$(Get-Date -Format o)] $Message" | Out-File -LiteralPath (Get-GdSUpdateLogPath) -Append -Encoding UTF8
    } catch {
        # best-effort, meme principe que les filets de crash de GdSJeux.ps1.
    }
}

function ConvertTo-GdSVersion {
    <# '1.2.3', 'v1.2.3' ou 'v1.2' -> [version]. $null si le texte n'est pas une version. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $m = [regex]::Match($Text.Trim(), '^[vV]?(\d+)(\.\d+){0,3}')
    if (-not $m.Success) { return $null }
    $clean = $m.Value.TrimStart('v', 'V')
    if ($clean -notmatch '\.') { $clean = "$clean.0" }
    try { return [version]$clean } catch { return $null }
}

function Test-GdSVersionNewer {
    <# $true seulement si $Candidate est une version valide STRICTEMENT plus recente que $Current. #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Candidate,
        [AllowNull()][AllowEmptyString()][string]$Current
    )
    $c = ConvertTo-GdSVersion -Text $Candidate
    if (-not $c) { return $false }
    $cur = ConvertTo-GdSVersion -Text $Current
    if (-not $cur) { $cur = [version]'0.0' }
    return ($c -gt $cur)
}

function Get-GdSInstalledVersion {
    param([string]$Root = (Get-GdSRepoRoot))
    $path = Join-Path $Root 'VERSION'
    if (-not (Test-Path -LiteralPath $path)) { return '0.0.0' }
    $text = (Get-Content -LiteralPath $path -Raw).Trim()
    if (ConvertTo-GdSVersion -Text $text) { return $text }
    return '0.0.0'
}

function Get-GdSUpdateSettings {
    <# Fusionne update.json (fourni avec chaque version : quel depot public lire) et
       update-settings.json (choix LOCAL de la personne, jamais remplace par une mise a jour).
       Repository vide = verification desactivee. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $root = $Root
    $settings = [PSCustomObject]@{ Repository = ''; AssetPattern = 'GdSJeux-Windows-*.zip'; CheckOnStartup = $true }
    $shipped = Join-Path $root 'update.json'
    if (Test-Path -LiteralPath $shipped) {
        try {
            $j = Get-Content -LiteralPath $shipped -Raw | ConvertFrom-Json
            if ($j.PSObject.Properties['Repository'] -and $j.Repository) { $settings.Repository = [string]$j.Repository }
            if ($j.PSObject.Properties['AssetPattern'] -and $j.AssetPattern) { $settings.AssetPattern = [string]$j.AssetPattern }
        } catch {
            Write-GdSUpdateLog "update.json illisible: $($_.Exception.Message)"
        }
    }
    $local = Join-Path $root 'update-settings.json'
    if (Test-Path -LiteralPath $local) {
        try {
            $l = Get-Content -LiteralPath $local -Raw | ConvertFrom-Json
            if ($l.PSObject.Properties['CheckOnStartup']) { $settings.CheckOnStartup = [bool]$l.CheckOnStartup }
        } catch {
            Write-GdSUpdateLog "update-settings.json illisible: $($_.Exception.Message)"
        }
    }
    if ($settings.Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { $settings.Repository = '' }
    return $settings
}

function Select-GdSReleaseUpdate {
    <# Logique pure (testable sans reseau) : a partir de la reponse de l'API GitHub
       "releases/latest", renvoie la mise a jour a proposer, ou $null. Exige le zip ET son
       fichier de controle .sha256 : sans controle, on ne propose rien. #>
    param(
        [Parameter(Mandatory)]$Release,
        [Parameter(Mandatory)][string]$InstalledVersion,
        [string]$AssetPattern = 'GdSJeux-Windows-*.zip'
    )
    if ($Release.PSObject.Properties['draft'] -and $Release.draft) { return $null }
    if ($Release.PSObject.Properties['prerelease'] -and $Release.prerelease) { return $null }
    $tag = [string]$Release.tag_name
    if (-not (Test-GdSVersionNewer -Candidate $tag -Current $InstalledVersion)) { return $null }
    $assets = @($Release.assets)
    $zip = $assets | Where-Object { $_.name -like $AssetPattern } | Select-Object -First 1
    if (-not $zip) { return $null }
    $sha = $assets | Where-Object { $_.name -eq "$($zip.name).sha256" } | Select-Object -First 1
    if (-not $sha) { return $null }
    foreach ($u in @($zip.browser_download_url, $sha.browser_download_url)) {
        if ([string]$u -notmatch '^https://github\.com/') { return $null }
    }
    [PSCustomObject]@{
        Version = (ConvertTo-GdSVersion -Text $tag).ToString()
        Tag     = $tag
        ZipName = [string]$zip.name
        ZipUrl  = [string]$zip.browser_download_url
        ShaUrl  = [string]$sha.browser_download_url
        Notes   = [string]$Release.body
        PageUrl = [string]$Release.html_url
    }
}

# ---------------------------------------------------------------------------
# Mise a jour d'une installation Git (production) - remplace l'ancien "git reset --hard origin/main".
# Regles (2026-12-25, a la demande de Martin : ne jamais defaire ce qui est deja en place) :
#   - suit la branche ACTIVE du dossier (et son suivi distant), jamais main en dur;
#   - avance seulement si c'est sans perte (git merge --ff-only), jamais reset --hard;
#   - refuse sans rien toucher s'il y a des fichiers suivis modifies a la main ou des commits
#     locaux qui ne sont pas sur GitHub;
#   - ne prend plus le texte normal que git ecrit sur stderr pour une erreur (cause de la panne
#     depuis le 2026-11-08 : $ErrorActionPreference = 'Stop' + stderr de git fetch);
#   - les reglages (config.json, servers.json, servers\, ark-cluster-discord.json...) ne sont pas
#     suivis par Git : une mise a jour ne peut pas les toucher.
# ---------------------------------------------------------------------------

function Invoke-GdSGit {
    <# Lance git dans $Root. Ne leve jamais d'exception : renvoie { Code; Output }.
       Code -1 = git introuvable. #>
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $ErrorActionPreference = 'Continue'
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        return [PSCustomObject]@{ Code = -1; Output = 'git introuvable' }
    }
    try {
        $out = & git -C $Root @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } catch {
        return [PSCustomObject]@{ Code = -1; Output = [string]$_.Exception.Message }
    }
    [PSCustomObject]@{ Code = $code; Output = ((@($out) -join "`n").Trim()) }
}

function Get-GdSGitRemoteHead {
    <# Commit de la branche distante, lu avec ls-remote (ne modifie rien), delai court.
       $null si injoignable. #>
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Remote,
        [Parameter(Mandatory)][string]$Branch,
        [int]$TimeoutSec = 6
    )
    $job = Start-Job -ScriptBlock {
        param($R, $Rem, $B)
        git -C $R ls-remote $Rem "refs/heads/$B" 2>$null
    } -ArgumentList $Root, $Remote, $Branch
    $done = Wait-Job -Job $job -Timeout $TimeoutSec
    if (-not $done) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        return $null
    }
    $line = Receive-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    if (-not $line) { return $null }
    $sha = ([string](@($line)[0]) -split '\s+')[0]
    if ($sha -match '^[0-9a-f]{40}$') { return $sha }
    return $null
}

function Get-GdSGitUpdateCheck {
    <# Meme forme que Get-GdSUpdateCheck. State : Available, UpToDate, DevClone (dossier Git
       illisible ou git absent), Disabled (branche sans suivi), Unreachable. #>
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$Installed = '0.0.0',
        [int]$TimeoutSec = 6
    )
    $result = [PSCustomObject]@{ State = ''; Installed = $Installed; Release = $null; Message = '' }
    $branch = Invoke-GdSGit -Root $Root -Arguments @('symbolic-ref', '--short', '-q', 'HEAD')
    $head = Invoke-GdSGit -Root $Root -Arguments @('rev-parse', 'HEAD')
    if ($branch.Code -ne 0 -or -not $branch.Output -or $head.Code -ne 0 -or $head.Output -notmatch '^[0-9a-f]{40}$') {
        $result.State = 'DevClone'
        $result.Message = "Ce dossier Git ne peut pas etre verifie (git absent, ou aucune branche active) : rien n'a ete fait."
        return $result
    }
    $b = $branch.Output
    $remote = Invoke-GdSGit -Root $Root -Arguments @('config', '--get', "branch.$b.remote")
    if ($remote.Code -ne 0 -or -not $remote.Output) {
        $result.State = 'Disabled'
        $result.Message = "La branche $b n'est reliee a aucune branche sur GitHub : pas de mise a jour automatique."
        return $result
    }
    # Branche suivie sur GitHub (branch.<nom>.merge) : peut porter un autre nom que la branche
    # locale (ex. locale public-main qui suit main du depot public). A defaut, meme nom.
    $merge = Invoke-GdSGit -Root $Root -Arguments @('config', '--get', "branch.$b.merge")
    $rb = if ($merge.Code -eq 0 -and $merge.Output -match '^refs/heads/(.+)$') { $Matches[1] } else { $b }
    $remoteSha = Get-GdSGitRemoteHead -Root $Root -Remote $remote.Output -Branch $rb -TimeoutSec $TimeoutSec
    if (-not $remoteSha) {
        Write-GdSUpdateLog "Verification Git impossible (branche $b, hors-ligne ou branche absente sur GitHub)."
        $result.State = 'Unreachable'
        $result.Message = "Impossible de verifier la branche $b sur GitHub pour l'instant (pas de connexion, ou branche absente)."
        return $result
    }
    if ($remoteSha -eq $head.Output) {
        $result.State = 'UpToDate'
        $result.Message = "GDS Jeux est a jour (branche $b)."
        return $result
    }
    $result.State = 'Available'
    $result.Release = [PSCustomObject]@{
        Kind      = 'Git'
        Version   = "$b @ $($remoteSha.Substring(0, 7))"
        Branch    = $b
        RemoteBranch = $rb
        Remote    = $remote.Output
        RemoteSha = $remoteSha
        LocalSha  = $head.Output
    }
    $result.Message = "Nouvelle version disponible sur la branche $b ($($remoteSha.Substring(0, 7)))."
    return $result
}

function Invoke-GdSGitSelfUpdate {
    <# Applique une mise a jour Git SANS PERTE. Renvoie { Success; Message; BackupDir }.
       Ne touche a rien si : fichiers suivis modifies a la main, commits locaux absents de GitHub,
       ou branche active differente de celle verifiee. #>
    param(
        [Parameter(Mandatory)]$Release,
        [string]$Root = (Get-GdSRepoRoot)
    )
    $fail = {
        param($msg)
        Write-GdSUpdateLog "Mise a jour Git refusee/echouee: $msg"
        [PSCustomObject]@{ Success = $false; Message = $msg; BackupDir = $null }
    }
    $branch = Invoke-GdSGit -Root $Root -Arguments @('symbolic-ref', '--short', '-q', 'HEAD')
    if ($branch.Code -ne 0 -or $branch.Output -ne $Release.Branch) {
        return (& $fail "La branche active a change depuis la verification : rien n'a ete touche.")
    }
    $dirty = Invoke-GdSGit -Root $Root -Arguments @('status', '--porcelain', '--untracked-files=no')
    if ($dirty.Code -ne 0) { return (& $fail "git status a echoue : rien n'a ete touche.") }
    if ($dirty.Output) {
        return (& $fail "Des fichiers du programme ont ete modifies a la main sur ce PC : rien n'a ete touche, pour ne rien perdre.")
    }
    $before = (Invoke-GdSGit -Root $Root -Arguments @('rev-parse', 'HEAD')).Output
    $rb = if ($Release.PSObject.Properties['RemoteBranch'] -and $Release.RemoteBranch) { [string]$Release.RemoteBranch } else { [string]$Release.Branch }
    $fetch = Invoke-GdSGit -Root $Root -Arguments @('fetch', $Release.Remote, $rb)
    if ($fetch.Code -ne 0) { return (& $fail "Telechargement impossible (git fetch, code $($fetch.Code)) : rien n'a ete touche.") }
    $target = "$($Release.Remote)/$rb"
    $anc = Invoke-GdSGit -Root $Root -Arguments @('merge-base', '--is-ancestor', 'HEAD', $target)
    if ($anc.Code -ne 0) {
        return (& $fail "Ce PC a des changements qui ne sont pas sur GitHub (branche $($Release.Branch)) : rien n'a ete touche, pour ne rien perdre.")
    }
    $merge = Invoke-GdSGit -Root $Root -Arguments @('merge', '--ff-only', $target)
    if ($merge.Code -ne 0) { return (& $fail "La mise a jour n'a pas pu avancer sans risque (code $($merge.Code)) : rien n'a ete touche.") }
    $after = (Invoke-GdSGit -Root $Root -Arguments @('rev-parse', 'HEAD')).Output
    Write-GdSUpdateLog "Mise a jour Git appliquee (branche $($Release.Branch)): $before -> $after"
    [PSCustomObject]@{ Success = $true; Message = "Branche $($Release.Branch) a jour."; BackupDir = $null }
}

function Get-GdSUpdateCheck {
    <#
      Verifie la derniere version publiee sur la page des versions (GitHub Releases) du depot
      indique dans update.json, sans rien modifier. Renvoie un objet :
        State     : Available, UpToDate, DevClone, Disabled, Unreachable ou Error
        Installed : version installee
        Release   : la mise a jour a proposer (State = Available)
        Message   : phrase claire pour la personne
      Ne leve jamais d'exception (bouton « Mettre a jour GDS Jeux » et verification au demarrage).
      -ForStartup : respecte CheckOnStartup de update-settings.json.
    #>
    param(
        [string]$Root = (Get-GdSRepoRoot),
        [switch]$ForStartup,
        [int]$TimeoutSec = 10
    )
    $installed = Get-GdSInstalledVersion -Root $Root
    $result = [PSCustomObject]@{ State = ''; Installed = $installed; Release = $null; Message = '' }
    # Un clone Git (production, postes de developpement) : mise a jour Git SANS PERTE de sa
    # propre branche (Get-GdSGitUpdateCheck), jamais par les versions publiques.
    if (Test-Path -LiteralPath (Join-Path $Root '.git')) {
        if ($ForStartup) {
            $s = Get-GdSUpdateSettings -Root $Root
            if (-not $s.CheckOnStartup) {
                $result.State = 'Disabled'
                $result.Message = 'La verification au demarrage est desactivee (update-settings.json).'
                return $result
            }
        }
        return (Get-GdSGitUpdateCheck -Root $Root -Installed $installed -TimeoutSec ([Math]::Min($TimeoutSec, 6)))
    }
    $settings = Get-GdSUpdateSettings -Root $Root
    if (-not $settings.Repository) {
        $result.State = 'Disabled'
        $result.Message = "Aucun depot de versions n'est indique dans update.json : la verification est desactivee."
        return $result
    }
    if ($ForStartup -and -not $settings.CheckOnStartup) {
        $result.State = 'Disabled'
        $result.Message = 'La verification au demarrage est desactivee (update-settings.json).'
        return $result
    }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$($settings.Repository)/releases/latest" -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec $TimeoutSec
    } catch {
        $err = [string]$_.Exception.Message
        Write-GdSUpdateLog "Verification de mise a jour impossible: $err"
        if ($err -match '\(404\)|404|Not Found|Introuvable') {
            $result.State = 'Unreachable'
            $result.Message = "Le depot des versions ($($settings.Repository)) n'est pas accessible : il est prive ou aucune version n'y est encore publiee."
        } else {
            $result.State = 'Error'
            $result.Message = "Impossible de verifier les mises a jour pour l'instant (pas de connexion Internet ?)."
        }
        return $result
    }
    $update = Select-GdSReleaseUpdate -Release $release -InstalledVersion $installed -AssetPattern $settings.AssetPattern
    if ($update) {
        $result.State = 'Available'
        $result.Release = $update
        $result.Message = "Nouvelle version disponible : $($update.Version) (tu as la version $installed)."
    } else {
        $result.State = 'UpToDate'
        $result.Message = "Tu as deja la derniere version de GDS Jeux ($installed)."
    }
    return $result
}

function Test-GdSUpdateAvailable {
    <# Verification au demarrage : renvoie la mise a jour a proposer, ou $null (hors-ligne,
       desactivee, depot prive, dossier Git, deja a jour). Ne bloque jamais le demarrage. #>
    $check = Get-GdSUpdateCheck -ForStartup -TimeoutSec 6
    if ($check.State -eq 'Available') { return $check.Release }
    return $null
}

function Test-GdSUpdateProtectedPath {
    <# $true pour tout ce qui appartient a CETTE installation et qu'une mise a jour ne doit
       jamais remplacer (reglages, profils, sauvegardes, journaux). Chemin relatif a la racine. #>
    param([Parameter(Mandatory)][string]$RelativePath)
    $rel = $RelativePath.Replace('/', '\').TrimStart('\')
    $lower = $rel.ToLowerInvariant()
    $files = @('config.json', 'servers.json', 'update-settings.json', 'ark-cluster-discord.json', 'asaapi-cache-state.json', 'cluster-share.json', 'ui-settings.json')
    if ($files -contains $lower) { return $true }
    $dirs = @('servers\', 'servers_archive\', 'backups\', 'migration-backups\', 'firewall-backups\',
        'security-backups\', 'update-backups\', 'dev-sandbox\', 'steamcmd\', '.git\', '.deploy-key\')
    foreach ($d in $dirs) { if ($lower.StartsWith($d)) { return $true } }
    $leaf = Split-Path -Leaf $lower
    if ($leaf -like '*.log' -or $leaf -like '*.bak_*') { return $true }
    return $false
}

function Invoke-GdSSelfUpdate {
    <#
      Installe une mise a jour proposee par Test-GdSUpdateAvailable :
        1. telecharge le zip et son .sha256, refuse tout zip dont l'empreinte ne correspond pas;
        2. copie de cote (update-backups\) chaque fichier du programme qui va changer;
        3. remplace ces fichiers. Les fichiers propres a l'installation (Test-GdSUpdateProtectedPath)
           ne sont jamais touches. En cas d'echec en cours de route, les fichiers deja remplaces
           sont remis comme avant.
      Renvoie [PSCustomObject]@{ Success; Message; BackupDir }.
    #>
    param([Parameter(Mandatory)]$Release)
    if ($Release.PSObject.Properties['Kind'] -and $Release.Kind -eq 'Git') {
        return (Invoke-GdSGitSelfUpdate -Release $Release)
    }
    $root = Get-GdSRepoRoot
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeux-maj-" + [guid]::NewGuid().ToString('N'))
    $backupDir = Join-Path $root ("update-backups\avant-{0}-{1}" -f $Release.Version, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    $replaced = New-Object System.Collections.Generic.List[string]
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $zip = Join-Path $work 'maj.zip'
        Invoke-WebRequest -Uri $Release.ZipUrl -OutFile $zip -UseBasicParsing -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 600
        $shaText = (Invoke-WebRequest -Uri $Release.ShaUrl -UseBasicParsing -Headers @{ 'User-Agent' = 'GdSJeux' } -TimeoutSec 60).Content
        if ($shaText -is [byte[]]) { $shaText = [System.Text.Encoding]::UTF8.GetString($shaText) }
        $expected = (([string]$shaText).Trim() -split '\s+')[0].ToLowerInvariant()
        $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expected -notmatch '^[0-9a-f]{64}$' -or $expected -ne $actual) {
            throw "Le fichier telecharge ne correspond pas a son empreinte de controle (SHA-256). Mise a jour annulee, rien n'a ete modifie."
        }

        $extract = Join-Path $work 'x'
        Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
        $src = $extract
        if (-not (Test-Path -LiteralPath (Join-Path $src 'GdSJeux.ps1'))) {
            $top = @(Get-ChildItem -LiteralPath $src)
            if ($top.Count -eq 1 -and $top[0].PSIsContainer) { $src = $top[0].FullName }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $src 'GdSJeux.ps1')) -or -not (Test-Path -LiteralPath (Join-Path $src 'Modules\GdSJeuxCore.psm1'))) {
            throw "L'archive ne contient pas GDS Jeux. Mise a jour annulee, rien n'a ete modifie."
        }

        # Liste des fichiers a remplacer (ignore ceux qui sont identiques, ex. tools\nssm.exe qui
        # peut etre verrouille par un service en marche).
        $plan = @()
        foreach ($f in (Get-ChildItem -LiteralPath $src -Recurse -File)) {
            $rel = $f.FullName.Substring($src.Length).TrimStart('\', '/')
            if (Test-GdSUpdateProtectedPath -RelativePath $rel) { continue }
            $dest = Join-Path $root $rel
            if (Test-Path -LiteralPath $dest) {
                if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash) { continue }
            }
            $plan += [PSCustomObject]@{ Source = $f.FullName; Dest = $dest; Rel = $rel; Existed = (Test-Path -LiteralPath $dest) }
        }
        if ($plan.Count -eq 0) {
            Write-GdSUpdateLog "Version $($Release.Version) : aucun fichier a remplacer."
            Set-Content -LiteralPath (Join-Path $root 'VERSION') -Value $Release.Version -Encoding ASCII
            return [PSCustomObject]@{ Success = $true; Message = 'Deja a jour.'; BackupDir = $null }
        }

        # 1) copie de cote de tout ce qui va changer
        foreach ($p in ($plan | Where-Object { $_.Existed })) {
            $b = Join-Path $backupDir $p.Rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $b) -Force | Out-Null
            Copy-Item -LiteralPath $p.Dest -Destination $b -Force
        }
        # 2) remplacement
        foreach ($p in $plan) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $p.Dest) -Force | Out-Null
            Copy-Item -LiteralPath $p.Source -Destination $p.Dest -Force
            $replaced.Add($p.Rel) | Out-Null
        }
        Write-GdSUpdateLog "Mise a jour $(Get-GdSInstalledVersion) -> $($Release.Version) appliquee ($($plan.Count) fichiers). Anciens fichiers: $backupDir"
        return [PSCustomObject]@{ Success = $true; Message = "Version $($Release.Version) installee."; BackupDir = $backupDir }
    } catch {
        $err = $_.Exception.Message
        # Remet comme avant ce qui a deja ete remplace.
        foreach ($rel in $replaced) {
            try {
                $b = Join-Path $backupDir $rel
                $dest = Join-Path $root $rel
                if (Test-Path -LiteralPath $b) { Copy-Item -LiteralPath $b -Destination $dest -Force }
                else { Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue }
            } catch {
                Write-GdSUpdateLog "Retour en arriere incomplet pour ${rel}: $($_.Exception.Message)"
            }
        }
        Write-GdSUpdateLog "Mise a jour echouee: $err"
        return [PSCustomObject]@{ Success = $false; Message = $err; BackupDir = $backupDir }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Find-GdSSevenZip {
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles '7-Zip\7z.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe') }
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}

function Find-GdSSteamCmd {
    $candidates = @((Join-Path (Get-GdSRepoRoot) 'steamcmd\steamcmd.exe'))
    if ($env:SystemDrive) {
        $candidates += (Join-Path $env:SystemDrive 'steamcmd\steamcmd.exe')
        $candidates += (Join-Path $env:SystemDrive 'SteamCMD\steamcmd.exe')
    }
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}

function Set-GdSMachineSetting {
    <# Ecrit un reglage MACHINE dans le config.json a la racine (gabarit des nouveaux profils). #>
    param(
        [Parameter(Mandatory)][ValidateSet('SteamCmdPath', 'SevenZipPath')][string]$Name,
        [Parameter(Mandatory)][string]$Value
    )
    $path = Join-Path (Get-GdSRepoRoot) 'config.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "config.json introuvable: $path" }
    $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if ($Name -eq 'SteamCmdPath') { $cfg.SteamCmdPath = $Value }
    else { $cfg.Backup7Zip.SevenZipPath = $Value }
    $cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-GdSSettingsFiles {
    <# Liste (chemins relatifs) des fichiers de REGLAGES de cette installation : ceux a la racine
       et le config.json (et autres .json) de chaque profil dans servers\<nom>\. Lecture seule. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($f in @('config.json', 'servers.json', 'ark-cluster-discord.json', 'update-settings.json', 'asaapi-cache-state.json', 'ui-settings.json')) {
        if (Test-Path -LiteralPath (Join-Path $Root $f) -PathType Leaf) { $list.Add($f) }
    }
    $servers = Join-Path $Root 'servers'
    if (Test-Path -LiteralPath $servers -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $servers -Directory -ErrorAction SilentlyContinue)) {
            foreach ($j in @(Get-ChildItem -LiteralPath $d.FullName -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
                $list.Add("servers\$($d.Name)\$($j.Name)")
            }
        }
    }
    return , $list.ToArray()
}

function Export-GdSSettings {
    <# Bouton « Exporter les reglages » : copie les fichiers de reglages dans un .zip. Ne modifie
       JAMAIS les originaux (lecture + copie vers un dossier temporaire). Renvoie { Path; Count }. #>
    param(
        [Parameter(Mandatory)][string]$Destination,
        [string]$Root = (Get-GdSRepoRoot)
    )
    $files = Get-GdSSettingsFiles -Root $Root
    if ($files.Count -eq 0) { throw "Aucun fichier de reglages trouve dans $Root." }
    $stage = Join-Path ([System.IO.Path]::GetTempPath()) ("GdS-export-" + [guid]::NewGuid().ToString('N'))
    try {
        foreach ($rel in $files) {
            $dst = Join-Path $stage $rel
            $dir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Copy-Item -LiteralPath (Join-Path $Root $rel) -Destination $dst -Force
        }
        $destDir = Split-Path -Parent $Destination
        if ($destDir -and -not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $Destination -Force
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
    [PSCustomObject]@{ Path = $Destination; Count = $files.Count }
}

function Initialize-GdSFirstRun {
    <#
      Premier demarrage d'une installation neuve : cree config.json (reglages de CET ordinateur) a
      partir de config.json.example, en detectant 7-Zip et SteamCMD s'ils sont deja installes.
      Ne fait rien si config.json existe deja (installation existante : jamais touchee).
    #>
    $root = Get-GdSRepoRoot
    $cfgPath = Join-Path $root 'config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        return [PSCustomObject]@{ IsFirstRun = $false; SteamCmdPath = $null; SevenZipPath = $null }
    }
    $example = Join-Path $root 'config.json.example'
    if (-not (Test-Path -LiteralPath $example)) { throw "config.json.example introuvable : installation incomplete." }
    $cfg = Get-Content -LiteralPath $example -Raw | ConvertFrom-Json
    $seven = Find-GdSSevenZip
    $cfg.Backup7Zip.SevenZipPath = if ($seven) { $seven } else { '' }
    $steam = Find-GdSSteamCmd
    if ($steam) { $cfg.SteamCmdPath = $steam }
    $cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $cfgPath -Encoding UTF8
    [PSCustomObject]@{ IsFirstRun = $true; SteamCmdPath = $steam; SevenZipPath = $seven }
}

function New-GdSDesktopShortcut {
    <# Cree le raccourci « GDS Jeux » (lanceur silencieux, avec l'icone) sur le bureau, ou dans
       -Folder. Remplace un raccourci du meme nom. Renvoie le chemin du .lnk. #>
    param([string]$Folder = [Environment]::GetFolderPath('Desktop'))
    if ([string]::IsNullOrWhiteSpace($Folder)) { throw "Bureau introuvable." }
    if (-not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
    $root = (Resolve-Path (Get-GdSRepoRoot)).Path
    $launcher = Join-Path $root 'Launch GdS Jeux (silencieux).vbs'
    if (-not (Test-Path -LiteralPath $launcher)) { throw "Lanceur introuvable : $launcher" }
    $lnk = Join-Path $Folder 'GDS Jeux.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($lnk)
    $sc.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    $sc.Arguments = '"' + $launcher + '"'
    $sc.WorkingDirectory = $root
    $icon = Join-Path $root 'assets\gdsjeux-logo.ico'
    if (Test-Path -LiteralPath $icon) { $sc.IconLocation = $icon }
    $sc.Description = 'GDS Jeux - gestionnaire de serveurs de jeu'
    $sc.Save()
    return $lnk
}

# ============================================================================================
# Cluster ARK (version publique) - option eteinte par defaut. Rien ne change pour un profil sans
# dossier de cluster, ni pour un profil qui rejoue une ligne de commande capturee (RawCommandLine).
# Le "pont" est un petit fichier gdsjeux-cluster.json dans le dossier du cluster : le premier
# GDS Jeux le cree, les autres le lisent pour rejoindre le meme cluster (meme ID, meme dossier).
# ============================================================================================

$script:GdSArkClusterBridgeFileName = 'gdsjeux-cluster.json'

function New-GdSArkClusterId {
    <# Identifiant de cluster : lettres et chiffres seulement (ARK l'accepte tel quel sur la
       ligne de commande, sans guillemets). #>
    'gds' + ([guid]::NewGuid().ToString('N').Substring(0, 12))
}

function Test-GdSArkClusterIdFormat {
    param([string]$ClusterId)
    return [bool]($ClusterId -match '^[A-Za-z0-9_-]{3,64}$')
}

function Get-GdSArkClusterBridge {
    <# Lit le pont d'un dossier de cluster. Erreur claire si le dossier ne repond pas, si le
       fichier manque ou si son identifiant est invalide. #>
    param([Parameter(Mandatory)][string]$Folder)
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
        throw "Dossier de cluster introuvable ou injoignable : $Folder"
    }
    $file = Join-Path $Folder $script:GdSArkClusterBridgeFileName
    if (-not (Test-Path -LiteralPath $file)) {
        throw "Ce dossier n'est pas un cluster GDS Jeux (fichier $script:GdSArkClusterBridgeFileName absent). Cree d'abord le cluster sur le premier GDS Jeux."
    }
    try { $bridge = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json } catch {
        throw "Le fichier $script:GdSArkClusterBridgeFileName de ce dossier est illisible."
    }
    if (-not (Test-GdSArkClusterIdFormat -ClusterId ([string]$bridge.ClusterId))) {
        throw "Identifiant de cluster invalide dans $script:GdSArkClusterBridgeFileName."
    }
    return $bridge
}

function New-GdSArkCluster {
    <# Premier GDS Jeux : cree le dossier du cluster sur CE PC et y ecrit le pont. Refuse un
       dossier qui est deja un cluster, pour ne jamais changer l'ID d'un cluster existant. #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [string]$Name = 'Cluster ARK'
    )
    if ([string]::IsNullOrWhiteSpace($Folder)) { throw 'Choisis un dossier pour le cluster.' }
    $file = Join-Path $Folder $script:GdSArkClusterBridgeFileName
    if (Test-Path -LiteralPath $file) {
        throw "Ce dossier contient deja un cluster. Utilise plutot Rejoindre un cluster."
    }
    if (-not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
    $bridge = [PSCustomObject]@{
        Format       = 1
        ClusterId    = New-GdSArkClusterId
        Name         = $Name
        HostComputer = $env:COMPUTERNAME
        LocalPath    = (Resolve-Path -LiteralPath $Folder).Path
        CreatedAt    = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    }
    $bridge | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $file -Encoding UTF8
    return $bridge
}

function Test-GdSArkClusterFolder {
    <# $true seulement si le dossier repond ET accepte l'ecriture (ARK y ecrit les transferts). #>
    param([Parameter(Mandatory)][string]$Folder)
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
        return [PSCustomObject]@{ Ok = $false; Message = "Le dossier du cluster ne repond pas : $Folder" }
    }
    $probe = Join-Path $Folder ('.gdsjeux-test-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Set-Content -LiteralPath $probe -Value 'test' -Encoding ASCII -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    } catch {
        return [PSCustomObject]@{ Ok = $false; Message = "Le dossier du cluster refuse l'ecriture : $Folder" }
    }
    return [PSCustomObject]@{ Ok = $true; Message = 'Dossier du cluster joignable.' }
}

function Get-GdSArkClusterStartProblem {
    <# Verification avant demarrage. $null = rien a signaler. Seulement pour un profil ARK qui a
       un dossier de cluster et PAS de ligne de commande capturee : sinon ARK demarrerait avec un
       dossier local et les transferts par l'obelisque sembleraient disparaitre. #>
    param([Parameter(Mandatory)]$Cfg)
    if (-not $Cfg.PSObject.Properties['ClusterDirOverride']) { return $null }
    if ([string]::IsNullOrWhiteSpace([string]$Cfg.ClusterDirOverride)) { return $null }
    if ($Cfg.PSObject.Properties['RawCommandLine'] -and $Cfg.RawCommandLine) { return $null }
    $folder = [string]$Cfg.ClusterDirOverride
    $test = Test-GdSArkClusterFolder -Folder $folder
    if (-not $test.Ok) {
        return "$($test.Message). Le serveur n'a pas ete demarre, pour ne pas perdre les transferts du cluster. Verifie que le PC du cluster est allume et que le partage repond."
    }
    $file = Join-Path $folder $script:GdSArkClusterBridgeFileName
    if ((Test-Path -LiteralPath $file) -and $Cfg.ClusterId) {
        try { $bridge = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $bridge = $null }
        if ($bridge -and $bridge.ClusterId -and ([string]$bridge.ClusterId -ne [string]$Cfg.ClusterId)) {
            return "L'ID de cluster de ce serveur ($($Cfg.ClusterId)) ne correspond pas a celui du dossier ($($bridge.ClusterId)). Utilise Rejoindre un cluster pour corriger."
        }
    }
    return $null
}

function Add-GdSArkProfileToCluster {
    <# Relie un profil ARK au cluster d'un dossier (local sur le premier PC, chemin reseau
       \\PC\partage sur les autres). Lit l'ID dans le pont, puis ecrit ClusterId et
       ClusterDirOverride dans le config.json de CE profil seulement. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$Folder
    )
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $cfg = $resolved.Config
    if ($resolved.Entry.Game -ne 'ArkAscended') { throw "Le cluster ne concerne que les serveurs ARK." }
    if ($cfg.PSObject.Properties['RawCommandLine'] -and $cfg.RawCommandLine) {
        throw "Ce serveur rejoue sa propre ligne de commande capturee : GDS Jeux ne la modifie pas. Ajoute -clusterid et -ClusterDirOverride dans cette ligne si tu veux le relier."
    }
    $bridge = Get-GdSArkClusterBridge -Folder $Folder
    $test = Test-GdSArkClusterFolder -Folder $Folder
    if (-not $test.Ok) { throw $test.Message }
    foreach ($pair in @(@('ClusterId', [string]$bridge.ClusterId), @('ClusterDirOverride', $Folder))) {
        if ($cfg.PSObject.Properties[$pair[0]]) { $cfg.($pair[0]) = $pair[1] } else { $cfg | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] }
    }
    Save-GdSConfigFor -ServerName $ServerName -Config $cfg
    return $bridge
}

function Remove-GdSArkProfileFromCluster {
    <# Retire le profil du cluster (vide ses deux champs). Ne touche pas au dossier du cluster. #>
    param([Parameter(Mandatory)][string]$ServerName)
    $resolved = Get-GdSConfigFor -ServerName $ServerName
    $cfg = $resolved.Config
    foreach ($key in @('ClusterId', 'ClusterDirOverride')) {
        if ($cfg.PSObject.Properties[$key]) { $cfg.$key = '' }
    }
    Save-GdSConfigFor -ServerName $ServerName -Config $cfg
}

function Get-GdSArkClusterStatusFor {
    <# Texte court pour l'onglet Parametres. #>
    param([Parameter(Mandatory)][string]$ServerName)
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    if ($cfg.PSObject.Properties['RawCommandLine'] -and $cfg.RawCommandLine) {
        return 'Ce serveur rejoue sa ligne de commande capturee : le cluster se regle dans cette ligne.'
    }
    if (-not $cfg.PSObject.Properties['ClusterDirOverride'] -or -not $cfg.ClusterDirOverride) {
        return 'Pas de cluster pour ce serveur.'
    }
    $test = Test-GdSArkClusterFolder -Folder ([string]$cfg.ClusterDirOverride)
    $state = if ($test.Ok) { 'joignable' } else { 'NE REPOND PAS' }
    return "Cluster $($cfg.ClusterId) - dossier $($cfg.ClusterDirOverride) ($state)."
}

function Test-GdSArkClusterShareName {
    param([string]$ShareName)
    return [bool]($ShareName -match '^[A-Za-z0-9_-]{1,40}$')
}

function Get-GdSLocalIPv4Addresses {
    <# Adresses IPv4 de ce PC (pour le chemin reseau via VPN, ou le nom du PC ne passe pas). #>
    try {
        @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            Select-Object -ExpandProperty IPAddress)
    } catch { @() }
}

# ============================================================================================
# Cluster ARK entre deux PC SANS mot de passe Windows a taper (2026-12-25, choix de Martin).
# Windows refuse le partage reseau vers un compte sans mot de passe. GDS Jeux cree donc, SEULEMENT
# au clic sur « Partager le dossier », un compte Windows reserve au cluster :
#   - mot de passe long au hasard, jamais affiche, garde chiffre (DPAPI) dans cluster-share.json
#     (fichier local, hors Git, protege contre les mises a jour);
#   - interdit d'ouvrir une session a l'ecran, en bureau a distance, en tache ou en service;
#     cache de l'ecran de connexion; membre d'aucun groupe;
#   - droit Modifier seulement sur le dossier du cluster et son partage;
#   - partage joignable seulement depuis les adresses choisies (regle de pare-feu dediee).
# Le chemin copie pour l'autre PC contient la cle (#cle=...); « Rejoindre » l'enregistre dans le
# Gestionnaire d'identification Windows de l'autre PC, sans rien demander.
# « Arreter le partage » retire tout ce que GDS Jeux a cree (compte, droits, regle, partage).
# ============================================================================================

$script:GdSClusterAccountName = 'gdsjeux-cluster'
$script:GdSClusterAccountMarker = 'GdS Jeux - cluster ARK, partage seulement'
$script:GdSClusterCredComment = 'GdS Jeux - cluster ARK'
$script:GdSClusterFirewallRuleName = 'GdSJeux-ClusterArk-SMB'
$script:GdSClusterDenyRights = @('SeDenyInteractiveLogonRight', 'SeDenyRemoteInteractiveLogonRight', 'SeDenyBatchLogonRight', 'SeDenyServiceLogonRight')

function Initialize-GdSClusterNative {
    if ('GdSClusterNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class GdSClusterNative {
    [StructLayout(LayoutKind.Sequential)]
    struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)]
    struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr systemName, ref LSA_OBJECT_ATTRIBUTES attrs, uint access, out IntPtr handle);
    [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr handle, byte[] sid, LSA_UNICODE_STRING[] rights, uint count);
    [DllImport("advapi32.dll")] static extern uint LsaRemoveAccountRights(IntPtr handle, byte[] sid, bool all, LSA_UNICODE_STRING[] rights, uint count);
    [DllImport("advapi32.dll")] static extern uint LsaEnumerateAccountRights(IntPtr handle, byte[] sid, out IntPtr rights, out uint count);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr handle);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr p);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);

    static IntPtr OpenPolicy() {
        LSA_OBJECT_ATTRIBUTES a = new LSA_OBJECT_ATTRIBUTES();
        a.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
        IntPtr h;
        uint st = LsaOpenPolicy(IntPtr.Zero, ref a, 0x00000800 | 0x00000010 | 0x00000001, out h);
        if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        return h;
    }
    static LSA_UNICODE_STRING Str(string s) {
        LSA_UNICODE_STRING u = new LSA_UNICODE_STRING();
        u.Buffer = Marshal.StringToHGlobalUni(s);
        u.Length = (ushort)(s.Length * 2);
        u.MaximumLength = (ushort)(s.Length * 2 + 2);
        return u;
    }
    public static void AddRight(byte[] sid, string right) {
        IntPtr h = OpenPolicy();
        LSA_UNICODE_STRING[] r = new LSA_UNICODE_STRING[] { Str(right) };
        try {
            uint st = LsaAddAccountRights(h, sid, r, 1);
            if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        } finally { Marshal.FreeHGlobal(r[0].Buffer); LsaClose(h); }
    }
    public static void RemoveAllRights(byte[] sid) {
        IntPtr h = OpenPolicy();
        try {
            uint st = LsaRemoveAccountRights(h, sid, true, null, 0);
            if (st != 0 && st != 0xC0000034) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        } finally { LsaClose(h); }
    }
    public static string[] GetRights(byte[] sid) {
        IntPtr h = OpenPolicy();
        List<string> list = new List<string>();
        try {
            IntPtr p; uint n;
            uint st = LsaEnumerateAccountRights(h, sid, out p, out n);
            if (st == 0xC0000034) return list.ToArray();
            if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
            int size = Marshal.SizeOf(typeof(LSA_UNICODE_STRING));
            for (int i = 0; i < n; i++) {
                LSA_UNICODE_STRING u = (LSA_UNICODE_STRING)Marshal.PtrToStructure(new IntPtr(p.ToInt64() + i * size), typeof(LSA_UNICODE_STRING));
                list.Add(Marshal.PtrToStringUni(u.Buffer, u.Length / 2));
            }
            LsaFreeMemory(p);
        } finally { LsaClose(h); }
        return list.ToArray();
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct CREDENTIAL {
        public uint Flags; public uint Type; public string TargetName; public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize; public IntPtr CredentialBlob; public uint Persist;
        public uint AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredWrite(ref CREDENTIAL c, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredRead(string target, uint type, uint flags, out IntPtr cred);
    [DllImport("advapi32.dll")] static extern void CredFree(IntPtr p);

    public static void WriteCredential(string target, string user, string secret, string comment) {
        byte[] blob = System.Text.Encoding.Unicode.GetBytes(secret);
        CREDENTIAL c = new CREDENTIAL();
        c.Type = 2; c.TargetName = target; c.UserName = user; c.Comment = comment; c.Persist = 2;
        c.CredentialBlobSize = (uint)blob.Length;
        c.CredentialBlob = Marshal.AllocHGlobal(blob.Length);
        try {
            Marshal.Copy(blob, 0, c.CredentialBlob, blob.Length);
            if (!CredWrite(ref c, 0)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            for (int i = 0; i < blob.Length; i++) { Marshal.WriteByte(c.CredentialBlob, i, 0); blob[i] = 0; }
            Marshal.FreeHGlobal(c.CredentialBlob);
        }
    }
    public static string ReadCredentialComment(string target) {
        IntPtr p;
        if (!CredRead(target, 2, 0, out p)) return null;
        try {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            return c.Comment == null ? "" : c.Comment;
        } finally { CredFree(p); }
    }
    public static bool DeleteCredential(string target) { return CredDelete(target, 2, 0); }
}
'@
}

function Get-GdSClusterSharePath {
    param([string]$Root = (Get-GdSRepoRoot))
    Join-Path $Root 'cluster-share.json'
}

function New-GdSClusterSecret {
    <# Mot de passe aleatoire : 32 caracteres, majuscules, minuscules et chiffres (regle de
       complexite de Windows respectee). Jamais affiche. #>
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'.ToCharArray()
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        do {
            $bytes = New-Object byte[] 32
            $rng.GetBytes($bytes)
            $s = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
        } until ($s -cmatch '[A-Z]' -and $s -cmatch '[a-z]' -and $s -match '[0-9]')
    } finally { $rng.Dispose() }
    return $s
}

function ConvertTo-GdSSecureText {
    param([Parameter(Mandatory)][string]$Text)
    $ss = New-Object System.Security.SecureString
    foreach ($c in $Text.ToCharArray()) { $ss.AppendChar($c) }
    $ss.MakeReadOnly()
    return $ss
}

function Get-GdSClusterShareState {
    <# Etat du partage cree par GDS Jeux sur CE PC ($null si aucun). Le secret reste chiffre. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $path = Get-GdSClusterSharePath -Root $Root
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-GdSClusterShareSecret {
    <# Dechiffre le mot de passe du compte (meme utilisateur Windows seulement). $null si illisible. #>
    param($State)
    if (-not $State -or -not $State.Secret) { return $null }
    try {
        $ss = ConvertTo-SecureString -String ([string]$State.Secret) -ErrorAction Stop
        return [System.Net.NetworkCredential]::new('', $ss).Password
    } catch { return $null }
}

function ConvertTo-GdSClusterJoinKey {
    <# Cle a coller avec le chemin : base64 de {u = PC\compte, p = mot de passe}. #>
    param([Parameter(Mandatory)][string]$User, [Parameter(Mandatory)][string]$Secret)
    $json = (@{ u = $User; p = $Secret } | ConvertTo-Json -Compress)
    [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
}

function ConvertFrom-GdSArkClusterJoinText {
    <# « \\PC\partage#cle=... » -> { Folder; User; Secret }. Sans cle : User et Secret vides.
       Erreur claire si la cle est abimee (copie incomplete). #>
    param([Parameter(Mandatory)][string]$Text)
    $t = $Text.Trim()
    $result = [PSCustomObject]@{ Folder = $t; User = ''; Secret = '' }
    $i = $t.IndexOf('#cle=')
    if ($i -lt 0) { return $result }
    $result.Folder = $t.Substring(0, $i).Trim().TrimEnd('\')
    $key = $t.Substring($i + 5).Trim()
    try {
        $obj = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($key)) | ConvertFrom-Json
    } catch { throw "La cle du chemin copie est incomplete ou abimee. Recopie-la avec Copier le chemin pour rejoindre." }
    if (-not $obj.u -or -not $obj.p) { throw "La cle du chemin copie est incomplete. Recopie-la avec Copier le chemin pour rejoindre." }
    $result.User = [string]$obj.u
    $result.Secret = [string]$obj.p
    return $result
}

function Get-GdSUncHost {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -match '^\\\\([^\\]+)\\') { return $Matches[1] }
    return ''
}

function Set-GdSClusterCredential {
    <# Autre PC : enregistre l'identifiant du compte reserve dans le Gestionnaire d'identification
       Windows (pour l'adresse du PC du cluster), sans ligne de commande ni fenetre. #>
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$User, [Parameter(Mandatory)][string]$Secret)
    $hostName = Get-GdSUncHost -Path $Folder
    if (-not $hostName) { throw "Chemin reseau invalide : $Folder" }
    Initialize-GdSClusterNative
    [GdSClusterNative]::WriteCredential($hostName, $User, $Secret, $script:GdSClusterCredComment)
    return $hostName
}

function Remove-GdSClusterCredential {
    <# Retire l'identifiant enregistre pour ce PC, seulement s'il a ete cree par GDS Jeux. #>
    param([Parameter(Mandatory)][string]$HostName)
    Initialize-GdSClusterNative
    $comment = [GdSClusterNative]::ReadCredentialComment($HostName)
    if ($comment -ne $script:GdSClusterCredComment) { return $false }
    return [GdSClusterNative]::DeleteCredential($HostName)
}

function Remove-GdSClusterCredentialIfUnused {
    <# Apres « Quitter le cluster » sur l'autre PC : retire la cle enregistree pour ce PC du cluster
       si plus aucun profil de CE PC ne s'en sert. Seulement une cle creee par GDS Jeux. #>
    param([AllowEmptyString()][string]$Folder)
    if (-not $Folder -or -not $Folder.StartsWith('\\')) { return $false }
    $hostName = Get-GdSUncHost -Path $Folder
    if (-not $hostName) { return $false }
    foreach ($e in @((Get-GdSServersRegistry).Servers)) {
        try {
            $c = (Get-GdSConfigFor -ServerName ([string]$e.Name)).Config
            if ($c.PSObject.Properties['ClusterDirOverride'] -and (Get-GdSUncHost -Path ([string]$c.ClusterDirOverride + '\')) -eq $hostName) { return $false }
        } catch {}
    }
    return (Remove-GdSClusterCredential -HostName $hostName)
}

function Join-GdSArkClusterFromText {
    <# « Rejoindre un cluster » : accepte un dossier local, un chemin reseau, ou un chemin copie
       avec sa cle. Enregistre la cle s'il y en a une, puis relie le profil. #>
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Text)
    $parsed = ConvertFrom-GdSArkClusterJoinText -Text $Text
    if ($parsed.User) {
        if (-not $parsed.Folder.StartsWith('\\')) { throw "Une cle va seulement avec un chemin reseau (\\PC\partage)." }
        Set-GdSClusterCredential -Folder $parsed.Folder -User $parsed.User -Secret $parsed.Secret | Out-Null
    }
    return (Add-GdSArkProfileToCluster -ServerName $ServerName -Folder $parsed.Folder)
}

function Test-GdSClusterAddressList {
    <# Adresses permises par la regle de pare-feu : IPv4, IPv4/masque, ou plages separees par des
       virgules. Refuse « Any » et tout ce qui ouvrirait le partage a Internet entier. #>
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    foreach ($a in ($Text -split ',')) {
        $x = $a.Trim()
        if ($x -notmatch '^(\d{1,3}\.){3}\d{1,3}(/(\d|[12]\d|3[0-2]))?$') { return $false }
        if ($x -match '/(\d+)$' -and [int]$Matches[1] -lt 8) { return $false }
    }
    return $true
}

function Get-GdSClusterAccountSidBytes {
    param([Parameter(Mandatory)]$Sid)
    $bytes = New-Object byte[] ($Sid.BinaryLength)
    $Sid.GetBinaryForm($bytes, 0)
    return , $bytes
}

function Get-GdSClusterAccountNtName {
    <# Nom exact « PC\compte » tel que Windows le connait, obtenu depuis le SID du compte (jamais
       reconstruit a la main : sur certains PC le nom de la machine differe de COMPUTERNAME, ou un
       Windows en francais nomme autrement ses comptes, et Windows refusait alors le nom avec
       « Le mappage entre le nom de compte et l'ID de securite n'a pas ete effectue »). #>
    param([Parameter(Mandatory)]$Sid)
    try { return ([System.Security.Principal.SecurityIdentifier]$Sid).Translate([System.Security.Principal.NTAccount]).Value } catch { return $null }
}

function Invoke-GdSClusterStep {
    <# Une etape du partage, avec son nom dans le message d'erreur (pour savoir laquelle a echoue). #>
    param([Parameter(Mandatory)][string]$Step, [Parameter(Mandatory)][scriptblock]$Action)
    try { & $Action } catch { throw "Partage du cluster, etape « $Step » : $($_.Exception.Message)" }
}

function Save-GdSClusterShareState {
    param([Parameter(Mandatory)]$State, [string]$Root = (Get-GdSRepoRoot))
    $State | ConvertTo-Json | Set-Content -LiteralPath (Get-GdSClusterSharePath -Root $Root) -Encoding UTF8
}

function New-GdSArkClusterShareAccess {
    <# PC du cluster (administrateur) : compte reserve + droits refuses + partage + pare-feu.
       Ne touche a aucun autre compte, partage ou regle. Renvoie { ShareName; Paths }. #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$AllowedAddresses,
        [string]$ShareName = 'cluster-ark',
        [string]$Root = (Get-GdSRepoRoot)
    )
    if (-not (Test-GdSArkClusterShareName -ShareName $ShareName)) { throw 'Nom de partage invalide : lettres, chiffres, - et _ seulement.' }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { throw "Dossier introuvable : $Folder" }
    if (-not (Test-GdSAdmin)) { throw "Il faut lancer GDS Jeux en tant qu'administrateur pour partager le dossier." }
    if (-not (Test-GdSClusterAddressList -Text $AllowedAddresses)) { throw "Adresses invalides : mets une adresse IP (ex. 192.168.1.25) ou un reseau (ex. 192.168.1.0/24), separes par des virgules." }
    $full = (Resolve-Path -LiteralPath $Folder).Path.TrimEnd('\')
    $name = $script:GdSClusterAccountName
    $state = Get-GdSClusterShareState -Root $Root
    $secret = Get-GdSClusterShareSecret -State $state
    $user = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
    if ($user -and $user.Description -ne $script:GdSClusterAccountMarker) {
        throw "Un compte Windows nomme $name existe deja et n'a pas ete cree par GDS Jeux : rien n'a ete fait."
    }
    $existingShare = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
    if ($existingShare -and ([string]$existingShare.Path).TrimEnd('\') -ne $full) {
        throw "Un partage nomme $ShareName existe deja pour un autre dossier : rien n'a ete fait."
    }
    $createdShare = $false
    if ($state -and $state.PSObject.Properties['CreatedShare']) { $createdShare = [bool]$state.CreatedShare }

    if (-not $secret -or -not $user) { $secret = New-GdSClusterSecret }
    $ss = ConvertTo-GdSSecureText -Text $secret
    Invoke-GdSClusterStep 'compte reserve' {
        if (-not $user) {
            $script:GdSClusterTmpUser = New-LocalUser -Name $name -Password $ss -Description $script:GdSClusterAccountMarker -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires -ErrorAction Stop
        } else {
            Set-LocalUser -Name $name -Password $ss -ErrorAction Stop
            Enable-LocalUser -Name $name -ErrorAction SilentlyContinue
            $script:GdSClusterTmpUser = $user
        }
    }
    $user = $script:GdSClusterTmpUser
    $script:GdSClusterTmpUser = $null
    $sid = $user.SID
    $account = Get-GdSClusterAccountNtName -Sid $sid
    if (-not $account) { throw "Partage du cluster : Windows ne retrouve pas le compte $name qu'il vient de creer." }
    $addresses = @($AllowedAddresses -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # Etat garde DES MAINTENANT (mot de passe chiffre) : si une etape suivante echoue, un nouvel
    # essai ou « Arreter le partage » retrouve et nettoie ce qui a deja ete fait.
    $stateObj = [PSCustomObject]@{
        Account          = $name
        Computer         = ($account -split '\\')[0]
        Sid              = $sid.Value
        ShareName        = $ShareName
        Folder           = $full
        AllowedAddresses = ($addresses -join ',')
        CreatedShare     = $createdShare
        Secret           = (ConvertFrom-SecureString -SecureString $ss)
    }
    Save-GdSClusterShareState -State $stateObj -Root $Root

    # Membre d'aucun groupe (New-LocalUser n'en ajoute pas ; on retire quand meme Utilisateurs).
    try { Remove-LocalGroupMember -SID 'S-1-5-32-545' -Member $user -ErrorAction SilentlyContinue } catch {}
    Invoke-GdSClusterStep 'refus des ouvertures de session' {
        Initialize-GdSClusterNative
        $sidBytes = Get-GdSClusterAccountSidBytes -Sid $sid
        foreach ($r in $script:GdSClusterDenyRights) { [GdSClusterNative]::AddRight($sidBytes, $r) }
        $reg = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
        if (-not (Test-Path -LiteralPath $reg)) { New-Item -Path $reg -Force | Out-Null }
        New-ItemProperty -Path $reg -Name $name -Value 0 -PropertyType DWord -Force | Out-Null
    }

    Invoke-GdSClusterStep 'partage reseau' {
        $made = $false
        if ($existingShare) {
            try {
                Grant-SmbShareAccess -Name $ShareName -AccountName $account -AccessRight Change -Force -ErrorAction Stop | Out-Null
            } catch {
                # Le partage existant porte souvent un droit vers un compte que Windows ne
                # retrouve plus (ancienne version du bouton) : on refait CE partage (meme nom, meme
                # dossier), cette fois seulement pour le compte reserve. Les fichiers ne bougent pas.
                Remove-SmbShare -Name $ShareName -Force -ErrorAction Stop
                New-SmbShare -Name $ShareName -Path $full -ChangeAccess $account -ErrorAction Stop | Out-Null
                $made = $true
            }
        } else {
            New-SmbShare -Name $ShareName -Path $full -ChangeAccess $account -ErrorAction Stop | Out-Null
            $made = $true
        }
        if ($made) { $stateObj.CreatedShare = $true; Save-GdSClusterShareState -State $stateObj -Root $Root }
    }
    Invoke-GdSClusterStep 'droits sur le dossier' {
        $out = & icacls.exe $full /grant "*$($sid.Value):(OI)(CI)M" 2>&1
        if ($LASTEXITCODE -ne 0) { throw (@($out) -join ' ') }
    }
    Invoke-GdSClusterStep 'pare-feu' {
        $rule = Get-NetFirewallRule -Name $script:GdSClusterFirewallRuleName -ErrorAction SilentlyContinue
        if ($rule) {
            Set-NetFirewallRule -Name $script:GdSClusterFirewallRuleName -RemoteAddress $addresses -Enabled True -ErrorAction Stop
        } else {
            New-NetFirewallRule -Name $script:GdSClusterFirewallRuleName -DisplayName 'GDS Jeux - cluster ARK (partage)' -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress $addresses -Action Allow -Profile Any -ErrorAction Stop | Out-Null
        }
    }
    return [PSCustomObject]@{ ShareName = $ShareName; Paths = @(Get-GdSArkClusterJoinPaths -Folder $full -Root $Root) }
}

function Remove-GdSArkClusterShareAccess {
    <# « Arreter le partage » : retire seulement ce que GDS Jeux a cree. Le dossier du cluster et
       ses fichiers ne sont jamais effaces. #>
    param([string]$Root = (Get-GdSRepoRoot))
    if (-not (Test-GdSAdmin)) { throw "Il faut lancer GDS Jeux en tant qu'administrateur pour arreter le partage." }
    $state = Get-GdSClusterShareState -Root $Root
    $name = $script:GdSClusterAccountName
    $user = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
    $ours = ($user -and $user.Description -eq $script:GdSClusterAccountMarker)
    $account = if ($ours) { Get-GdSClusterAccountNtName -Sid $user.SID } else { $null }
    $shareName = if ($state -and $state.ShareName) { [string]$state.ShareName } else { 'cluster-ark' }
    $share = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue
    if ($share) {
        if ($state -and $state.CreatedShare) { Remove-SmbShare -Name $shareName -Force -ErrorAction Stop }
        elseif ($account) { Revoke-SmbShareAccess -Name $shareName -AccountName $account -Force -ErrorAction SilentlyContinue | Out-Null }
    }
    if ($ours -and $state -and $state.Folder -and (Test-Path -LiteralPath ([string]$state.Folder))) {
        & icacls.exe ([string]$state.Folder) /remove:g "*$($user.SID.Value)" 2>&1 | Out-Null
    }
    Remove-NetFirewallRule -Name $script:GdSClusterFirewallRuleName -ErrorAction SilentlyContinue
    if ($ours) {
        Initialize-GdSClusterNative
        [GdSClusterNative]::RemoveAllRights((Get-GdSClusterAccountSidBytes -Sid $user.SID))
        Remove-LocalUser -Name $name -ErrorAction Stop
    }
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList' -Name $name -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Get-GdSClusterSharePath -Root $Root) -Force -ErrorAction SilentlyContinue
}

function Get-GdSArkClusterJoinPaths {
    <# Chemins a coller dans « Rejoindre un cluster » sur un AUTRE PC (bouton « Copier le chemin
       pour rejoindre », demande de Martin du 2026-12-25 : ne plus avoir a l'ecrire a la main).
       - dossier deja reseau (\\PC\partage) : ce chemin tel quel;
       - dossier local partage : \\NOMDUPC\partage, puis \\IP\partage pour chaque adresse IPv4
         (a travers un VPN comme WireGuard, c'est le chemin avec l'adresse IP qui marche);
       - dossier local pas encore partage : liste vide (il faut d'abord « Partager le dossier »).
       Lecture seule. #>
    param([Parameter(Mandatory)][string]$Folder, [string]$Root = (Get-GdSRepoRoot))
    $f = $Folder.Trim()
    if ($f.StartsWith('\\')) { return $f.TrimEnd('\') }
    $full = $f.TrimEnd('\')
    try { $full = (Resolve-Path -LiteralPath $f -ErrorAction Stop).Path.TrimEnd('\') } catch {}
    $share = $null
    try {
        $share = @(Get-SmbShare -ErrorAction Stop | Where-Object {
                $_.Path -and (@($full, $f.TrimEnd('\')) -contains ([string]$_.Path).TrimEnd('\')) -and -not ([string]$_.Name).EndsWith('$')
            }) | Select-Object -First 1
    } catch { $share = $null }
    if (-not $share) { return @() }
    $paths = New-Object System.Collections.Generic.List[string]
    $paths.Add("\\$env:COMPUTERNAME\$($share.Name)")
    foreach ($ip in @(Get-GdSLocalIPv4Addresses)) { if ($ip) { $paths.Add("\\$ip\$($share.Name)") } }
    # Partage avec compte reserve (cree par GDS Jeux) : la cle va avec chaque chemin, pour que
    # l'autre PC n'ait rien a taper.
    $state = Get-GdSClusterShareState -Root $Root
    if ($state -and [string]$state.ShareName -eq [string]$share.Name) {
        $secret = Get-GdSClusterShareSecret -State $state
        if ($secret) {
            $key = ConvertTo-GdSClusterJoinKey -User "$($state.Computer)\$($state.Account)" -Secret $secret
            $withKey = @($paths | ForEach-Object { "$_#cle=$key" })
            return $withKey
        }
    }
    return $paths.ToArray()
}

function Get-GdSArkClusterJoinDefault {
    <# Texte propose d'avance dans « Rejoindre un cluster » : un chemin reseau deja copie (presse-
       papiers), sinon le dossier de cluster deja utilise par un profil de CE PC (sur le premier PC,
       son dossier local). Vide si rien. Lecture seule. #>
    param(
        [AllowNull()][AllowEmptyString()][string]$ClipboardText,
        [string]$ServerName
    )
    $clip = if ($ClipboardText) { $ClipboardText.Trim() } else { '' }
    if ($clip -match '^\\\\[^\\\s]+\\[^\\\r\n]+' -and $clip -notmatch '[\r\n]') { return $clip }
    $names = New-Object System.Collections.Generic.List[string]
    if ($ServerName) { $names.Add($ServerName) }
    try {
        foreach ($e in @((Get-GdSServersRegistry).Servers)) { if ($e.Name -and $e.Name -ne $ServerName) { $names.Add([string]$e.Name) } }
    } catch {}
    foreach ($n in $names) {
        try {
            $cfg = (Get-GdSConfigFor -ServerName $n).Config
            if ($cfg.PSObject.Properties['ClusterDirOverride'] -and $cfg.ClusterDirOverride) { return ([string]$cfg.ClusterDirOverride) }
        } catch {}
    }
    return ''
}

function New-GdSArkClusterShare {
    <# Partage le dossier du cluster sur le reseau local (premier PC seulement, administrateur
       requis) : droit Modifier pour UN compte Windows, au partage et sur le dossier. Renvoie les
       chemins reseau a donner aux autres PC. Le partage n'est jamais ouvert a Tout le monde. #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$ShareName,
        [Parameter(Mandatory)][string]$Account
    )
    if (-not (Test-GdSArkClusterShareName -ShareName $ShareName)) { throw 'Nom de partage invalide : lettres, chiffres, - et _ seulement.' }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { throw "Dossier introuvable : $Folder" }
    if (-not (Test-GdSAdmin)) { throw "Il faut lancer GDS Jeux en tant qu'administrateur pour partager le dossier." }
    $existing = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.Path.TrimEnd('\') -ne (Resolve-Path -LiteralPath $Folder).Path.TrimEnd('\')) {
            throw "Un partage nomme $ShareName existe deja pour un autre dossier."
        }
    } else {
        New-SmbShare -Name $ShareName -Path $Folder -ChangeAccess $Account -ErrorAction Stop | Out-Null
    }
    & icacls.exe $Folder /grant "$($Account):(OI)(CI)M" | Out-Null
    $paths = @("\\$env:COMPUTERNAME\$ShareName")
    foreach ($ip in (Get-GdSLocalIPv4Addresses)) { $paths += "\\$ip\$ShareName" }
    return [PSCustomObject]@{ ShareName = $ShareName; Paths = $paths }
}

function Set-GdSServiceAccountFor {
    <# Fait tourner le service Windows d'un profil sous un compte Windows (au lieu de Systeme
       local), pour qu'il ait acces au dossier du cluster d'un autre PC des que l'ordinateur
       est allume. Le mot de passe est remis a Windows (via NSSM, qui accorde aussi le droit
       "ouvrir une session en tant que service") et n'est jamais garde par GDS Jeux. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][System.Management.Automation.PSCredential]$Credential
    )
    $plain = $Credential.GetNetworkCredential().Password
    if ([string]::IsNullOrEmpty($plain)) {
        throw "Ce compte Windows n'a pas de mot de passe : Windows ne laisse pas un service tourner sous un compte sans mot de passe. Coche plutot Ouvrir GDS Jeux a l'ouverture de la session Windows et Demarrer ce serveur quand GDS Jeux s'ouvre."
    }
    if (-not (Test-GdSAdmin)) { throw "Il faut lancer GDS Jeux en tant qu'administrateur pour changer le compte du service." }
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    $serviceName = Get-GdSServiceNameFor -Config $cfg -ServerName $ServerName
    if (-not (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) {
        throw "Ce serveur n'a pas encore de service Windows. Cree-le d'abord (bouton Creer le service)."
    }
    if (-not (Test-Path -LiteralPath $script:NssmPath)) { throw "nssm.exe introuvable dans $script:NssmPath" }
    $user = $Credential.UserName
    if ($user -notmatch '\\' -and $user -notmatch '@') { $user = ".\$user" }
    $out = & $script:NssmPath set $serviceName ObjectName $user $plain 2>&1
    $plain = $null
    if ($LASTEXITCODE -ne 0) { throw "Windows a refuse ce compte pour le service : $($out -join ' ')" }
    return "Le service $serviceName tourne maintenant sous le compte $user."
}

function Get-GdSStartWithWindowsShortcutPath {
    <# Raccourci dans le dossier Demarrage de la session Windows (aucun droit administrateur). #>
    param([string]$StartupFolder = [Environment]::GetFolderPath('Startup'))
    Join-Path $StartupFolder 'GDS Jeux.lnk'
}

function Test-GdSStartWithWindows {
    param([string]$StartupFolder = [Environment]::GetFolderPath('Startup'))
    Test-Path -LiteralPath (Get-GdSStartWithWindowsShortcutPath -StartupFolder $StartupFolder)
}

function Set-GdSStartWithWindows {
    <# Mode sans service : GDS Jeux s'ouvre tout seul a l'ouverture de la session Windows, puis
       demarre lui-meme les serveurs marques "demarrer a l'ouverture de GDS Jeux". Utile quand le
       compte Windows n'a pas de mot de passe (un service ne peut pas tourner sous ce compte). #>
    param(
        [Parameter(Mandatory)][bool]$Enabled,
        [string]$StartupFolder = [Environment]::GetFolderPath('Startup')
    )
    $lnk = Get-GdSStartWithWindowsShortcutPath -StartupFolder $StartupFolder
    if (-not $Enabled) {
        if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force }
        return $false
    }
    New-GdSDesktopShortcut -Folder $StartupFolder | Out-Null
    return $true
}

function Set-GdSProfileAutoStart {
    <# Marque un profil a demarrer quand GDS Jeux s'ouvre (eteint par defaut). #>
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][bool]$Enabled)
    $cfg = (Get-GdSConfigFor -ServerName $ServerName).Config
    if ($cfg.PSObject.Properties['AutoStartWithGdS']) { $cfg.AutoStartWithGdS = $Enabled } else { $cfg | Add-Member -NotePropertyName AutoStartWithGdS -NotePropertyValue $Enabled }
    Save-GdSConfigFor -ServerName $ServerName -Config $cfg
}

function Test-GdSProfileAutoStart {
    param([Parameter(Mandatory)]$Config)
    return [bool]($Config.PSObject.Properties['AutoStartWithGdS'] -and $Config.AutoStartWithGdS -eq $true)
}

function Get-GdSAutoStartServerNames {
    <# Profils marques "demarrer a l'ouverture de GDS Jeux", ouverts (pas fermes), sans service
       Windows (un service demarre deja tout seul avec Windows). -Among : limite aux noms releves
       a l'ouverture de GDS Jeux, pour que cocher la case plus tard ne demarre rien sur-le-champ. #>
    param([string[]]$Among)
    $names = @()
    foreach ($entry in @((Get-GdSServersRegistry).Servers)) {
        if (-not $entry -or ($entry.PSObject.Properties['Closed'] -and $entry.Closed)) { continue }
        if ($PSBoundParameters.ContainsKey('Among') -and (@($Among) -notcontains $entry.Name)) { continue }
        if (-not (Test-GdSProfileConfigExists -Entry $entry)) { continue }
        try { $cfg = (Get-GdSConfigFor -ServerName $entry.Name).Config } catch { continue }
        if (-not (Test-GdSProfileAutoStart -Config $cfg)) { continue }
        $hasService = $false
        try { $hasService = Test-GdSWindowsServiceExistsFor -Config $cfg -ServerName $entry.Name } catch { $hasService = $false }
        if ($hasService) { continue }
        $names += $entry.Name
    }
    return $names
}

function Get-GdSHelpLinks {
    <# Liens d'aide montres dans la fenetre (boutons "Guide" et "Nous joindre" du bandeau du haut).
       Guide : la page docs\GUIDE.html (s'ouvre dans le navigateur), sinon docs\GUIDE.md ; avec la
       langue English, le guide anglais (GUIDE.en.html, sinon GUIDE.en.md) s'il est la.
       Contact : le serveur Discord de GDS Jeux. #>
    param([string]$Root = (Get-GdSRepoRoot), [string]$Language = '')
    if (-not $Language) { $Language = Get-GdSUiLanguage -Root $Root }
    $names = if ($Language -eq 'en') { @('GUIDE.en.html', 'GUIDE.en.md', 'GUIDE.html', 'GUIDE.md') } else { @('GUIDE.html', 'GUIDE.md') }
    $guide = Join-Path $Root ('docs\' + $names[-1])
    foreach ($n in $names) {
        $c = Join-Path $Root ('docs\' + $n)
        if (Test-Path -LiteralPath $c) { $guide = $c; break }
    }
    [PSCustomObject]@{
        GuidePath  = $guide
        GuideFound = (Test-Path -LiteralPath $guide)
        ContactUrl = 'https://discord.gg/XmEFgNcSGw'
    }
}

function Repair-GdSDesktopShortcut {
    <# Un raccourci deja cree garde l'ancienne icone : Windows memorise l'image par nom de fichier.
       L'icone a donc un nouveau nom, et ce raccourci est refait vers elle au demarrage. Ne cree
       jamais de raccourci, et ne touche pas a celui d'une autre installation. $true si refait. #>
    param([string]$Folder = [Environment]::GetFolderPath('Desktop'))
    if ([string]::IsNullOrWhiteSpace($Folder)) { return $false }
    $lnk = Join-Path $Folder 'GDS Jeux.lnk'
    if (-not (Test-Path -LiteralPath $lnk)) { return $false }
    $root = (Resolve-Path (Get-GdSRepoRoot)).Path
    $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
    $launcher = Join-Path $root 'Launch GdS Jeux (silencieux).vbs'
    if ($sc.Arguments.Trim('"') -ne $launcher) { return $false }
    if ($sc.IconLocation -like '*\gdsjeux-logo.ico*') { return $false }
    New-GdSDesktopShortcut -Folder $Folder | Out-Null
    return $true
}

function Install-GdSSteamCmd {
    <# Telecharge SteamCMD (outil gratuit de Valve) depuis son adresse officielle dans
       <dossier GDS Jeux>\steamcmd et l'inscrit dans les reglages machine. Renvoie le chemin. #>
    param([string]$Destination = (Join-Path (Get-GdSRepoRoot) 'steamcmd'))
    $exe = Join-Path $Destination 'steamcmd.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $zip = Join-Path $Destination 'steamcmd.zip'
        Invoke-WebRequest -Uri 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd.zip' -OutFile $zip -UseBasicParsing -TimeoutSec 300
        Expand-Archive -LiteralPath $zip -DestinationPath $Destination -Force
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $exe)) { throw "steamcmd.exe introuvable apres le telechargement." }
    # Premier lancement de SteamCMD : il se met a jour lui-meme et peut quitter sans executer la
    # suite. Le lancer une fois a vide ici evite que la toute premiere installation d'un serveur
    # ne telecharge rien (vu a l'essai sur un PC neuf : seul un dossier steamapps vide restait).
    $bootstrap = Start-Process -FilePath $exe -ArgumentList '+quit' -WorkingDirectory $Destination -WindowStyle Minimized -PassThru
    if ($bootstrap -and -not $bootstrap.WaitForExit(600000)) {
        try { $bootstrap.Kill() } catch {}
    }
    Set-GdSMachineSetting -Name SteamCmdPath -Value $exe
    return $exe
}

# ---------------------------------------------------------------- langue de l'interface
# Le francais reste la langue de base : sans ui-settings.json, ou avec "Language": "fr", rien ne
# change. En anglais, les textes de la fenetre sont traduits a l'affichage depuis lang\en.json
# (texte francais exact -> texte anglais). Un texte absent du fichier reste en francais. Les
# reperes que GDS Jeux relit lui-meme (journaux, .ini) ne passent jamais par ici.
$script:GdSUiLanguages = @('fr', 'en')
$script:GdSLangTable = $null
$script:GdSLangTemplates = @()

function Get-GdSUiSettingsPath {
    param([string]$Root = (Get-GdSRepoRoot))
    Join-Path $Root 'ui-settings.json'
}

function Get-GdSUiLanguage {
    <# 'fr' (defaut) ou 'en', lu dans ui-settings.json. Un fichier absent ou illisible = 'fr'. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $path = Get-GdSUiSettingsPath -Root $Root
    if (-not (Test-Path -LiteralPath $path)) { return 'fr' }
    try {
        $s = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $lang = [string]$s.Language
        if ($script:GdSUiLanguages -contains $lang.ToLowerInvariant()) { return $lang.ToLowerInvariant() }
    } catch { Write-Verbose "ui-settings.json illisible : francais par defaut ($($_.Exception.Message))" }
    return 'fr'
}

function Set-GdSUiLanguage {
    <# Enregistre la langue choisie dans ui-settings.json, en gardant les autres cles du fichier. #>
    param(
        [Parameter(Mandatory)][ValidateSet('fr', 'en')][string]$Language,
        [string]$Root = (Get-GdSRepoRoot)
    )
    $path = Get-GdSUiSettingsPath -Root $Root
    $data = [ordered]@{}
    if (Test-Path -LiteralPath $path) {
        try {
            $old = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $old.PSObject.Properties) { $data[$p.Name] = $p.Value }
        } catch { Write-Verbose "ui-settings.json illisible : remplace ($($_.Exception.Message))" }
    }
    $data['Language'] = $Language
    ([PSCustomObject]$data) | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Initialize-GdSLanguage {
    <# Charge la table de traduction de la langue choisie. En francais (ou si lang\<langue>.json
       manque ou est illisible), la table reste vide et tout s'affiche en francais. #>
    param(
        [string]$Root = (Get-GdSRepoRoot),
        [string]$Language = ''
    )
    if (-not $Language) { $Language = Get-GdSUiLanguage -Root $Root }
    $script:GdSLangTable = $null
    $script:GdSLangTemplates = @()
    if ($Language -eq 'fr') { return 'fr' }
    $file = Join-Path $Root "lang\$Language.json"
    if (-not (Test-Path -LiteralPath $file)) { return 'fr' }
    try {
        $json = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        $table = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
        $templates = New-Object System.Collections.Generic.List[object]
        foreach ($p in $json.PSObject.Properties) {
            if (-not $p.Name -or $null -eq $p.Value) { continue }
            $fr = [string]$p.Name; $en = [string]$p.Value
            if (-not $table.ContainsKey($fr)) { $table[$fr] = $en }
            # Meme texte sans les sauts de ligne/espaces au bord : un message assemble en morceaux
            # ("Question ?`n`n" + details) se traduit morceau par morceau.
            $frTrim = $fr.Trim(); $enTrim = $en.Trim()
            if ($frTrim -and -not $table.ContainsKey($frTrim)) { $table[$frTrim] = $enTrim }
            # Texte a trous ({0}, {1}...) : les valeurs (noms, chiffres) sont reprises telles quelles.
            if ($fr -match '\{\d\}') {
                $parts = [regex]::Split($fr, '(\{\d\})')
                $pattern = ''; $literal = 0; $order = New-Object System.Collections.Generic.List[int]
                foreach ($part in $parts) {
                    if ($part -match '^\{(\d)\}$') { $pattern += '(.*?)'; $order.Add([int]$Matches[1]) }
                    else { $pattern += [regex]::Escape($part); $literal += $part.Length }
                }
                if ($literal -lt 3) { continue }
                $templates.Add([PSCustomObject]@{
                    Regex   = New-Object System.Text.RegularExpressions.Regex ('^' + $pattern + '$'), ([System.Text.RegularExpressions.RegexOptions]::Singleline)
                    En      = $en
                    Order   = $order.ToArray()
                    Literal = $literal
                })
            }
        }
        $script:GdSLangTemplates = @($templates | Sort-Object Literal -Descending)
        $script:GdSLangTable = $table
        return $Language
    } catch {
        Write-Verbose "lang\$Language.json illisible : francais ($($_.Exception.Message))"
        return 'fr'
    }
}

function Test-GdSUiTranslated {
    <# Vrai quand une autre langue que le francais est chargee (Parametres > Langue). Sert aux
       catalogues ARK qui ont deja leur propre nom anglais officiel (assets\*.csv). #>
    $null -ne $script:GdSLangTable
}

function Get-GdST {
    <# Texte de l'interface dans la langue choisie : la traduction si elle existe, sinon le texte
       francais tel quel. #>
    param([AllowEmptyString()][string]$Text, [int]$Depth = 0)
    if ($null -eq $script:GdSLangTable -or [string]::IsNullOrEmpty($Text)) { return $Text }
    $t = $null
    if ($script:GdSLangTable.TryGetValue($Text, [ref]$t)) { return $t }
    if ($Depth -gt 2) { return $Text }
    # 1) Texte a trous : chaque valeur captee est elle-meme traduite si c'est un texte connu
    #    (ex. "Erreur (Nouveau serveur): ..."), sinon gardee telle quelle (nom de serveur, chiffre).
    foreach ($tpl in @($script:GdSLangTemplates)) {
        $m = $tpl.Regex.Match($Text)
        if (-not $m.Success) { continue }
        $out = [string]$tpl.En
        for ($i = 0; $i -lt $tpl.Order.Length; $i++) {
            $val = Get-GdST -Text $m.Groups[$i + 1].Value -Depth ($Depth + 1)
            $out = $out.Replace('{' + $tpl.Order[$i] + '}', $val)
        }
        return $out
    }
    # 2) Message en plusieurs lignes : chaque ligne traduite a part.
    if ($Text.Contains("`n")) {
        $lines = $Text -split "`n"
        if ($lines.Count -gt 1) {
            return (($lines | ForEach-Object { if ($_.Trim()) { Get-GdST -Text $_ -Depth ($Depth + 1) } else { $_ } }) -join "`n")
        }
    }
    # 3) Mot en minuscule ('activer') : meme traduction que sa forme avec majuscule ('Activer').
    if ($Text.Length -gt 1 -and [char]::IsLower($Text[0])) {
        $cap = [string]([char]::ToUpperInvariant($Text[0])) + $Text.Substring(1)
        if ($script:GdSLangTable.TryGetValue($cap, [ref]$t) -and $t) { return [string]([char]::ToLowerInvariant($t[0])) + $t.Substring(1) }
    }
    # 4) Espaces au bord : traduit le coeur et garde les espaces.
    $core = $Text.Trim()
    if ($core -and $core -ne $Text -and $script:GdSLangTable.TryGetValue($core, [ref]$t)) {
        return $Text.Replace($core, $t)
    }
    return $Text
}

function Invoke-GdSLocalizeXaml {
    <# Traduit en place les textes visibles d'un XAML (Content, Text, Header, ToolTip, Title)
       avant son chargement. Les liaisons {Binding ...} et les noms ne sont jamais touches. #>
    param([Parameter(Mandatory)][xml]$Xaml)
    # Modifie le document en place et ne renvoie rien : renvoyer un XmlDocument depuis une
    # fonction PowerShell le decouperait en noeuds.
    if ($null -eq $script:GdSLangTable) { return }
    foreach ($attrName in @('Content', 'Text', 'Header', 'ToolTip', 'Title')) {
        foreach ($node in @($Xaml.SelectNodes("//*[@$attrName]"))) {
            $v = $node.GetAttribute($attrName)
            if ($v -and -not $v.StartsWith('{')) {
                $t = Get-GdST $v
                if ($t -ne $v) { $node.SetAttribute($attrName, $t) }
            }
        }
    }
}

# ---------------------------------------------------------------- couleurs et image de fond
# Parametres > Apparence (2026-12-27, demande de Martin) : theme sombre ou clair, couleur d'accent
# au choix, image de fond choisie parmi celles de GDS Jeux, son ajustement et sa transparence.
# Tout est garde dans ui-settings.json (propre a cet ordinateur, protege des mises a jour).
# Sans reglage, tout reste exactement comme avant : theme sombre, accent vert #7ed957.
# Les couleurs d'origine de la fenetre (ecrites en dur dans le XAML et le code) sont traduites a
# l'affichage vers le theme choisi : les fonds, bordures et textes prennent la teinte de l'accent,
# le vert d'accent devient la couleur choisie. Les couleurs d'etat (rouge, orange) restent.
$script:GdSDefaultAccent = '#7ed957'
$script:GdSThemeNames = @('sombre', 'clair')
$script:GdSBackgroundFits = @('coin', 'coin-grand', 'remplir', 'ajuster', 'centre')
$script:GdSThemePalette = $null

# Couleurs neutres d'origine (fonds, bordures, textes) : elles suivent la teinte de l'accent.
$script:GdSThemeNeutralColors = @(
    '#0d1117', '#0f140d', '#10140f', '#12180f', '#16211a', '#1a1f18', '#1a221c', '#1a2418',
    '#1b2118', '#1c2420', '#1c2620', '#222b25', '#243128', '#33413a', '#3d4a3f', '#4a5a4d',
    '#5a6b5c', '#9db3a4', '#c9d1d9', '#eef2ee', '#f4fff2'
)
# Couleurs d'accent d'origine : le vert principal, son survol et le vert fonce des selections.
$script:GdSThemeAccentColors = @('#7ed957', '#5cb33a', '#2f6f42')
# Couleurs nommees utilisees par la fenetre, vues comme leur equivalent.
$script:GdSThemeNamedColors = @{ 'white' = '#eef2ee'; 'lightgreen' = '#90ee90'; 'indianred' = '#cd5c5c' }

function Get-GdSAccentPresets {
    <# Couleurs d'accent proposees dans Parametres > Apparence. Name = francais (traduit par
       lang\en.json comme le reste de la fenetre). #>
    @(
        [PSCustomObject]@{ Key = 'vert';   Name = "Vert (d'origine)"; Hex = '#7ed957' }
        [PSCustomObject]@{ Key = 'bleu';   Name = 'Bleu';    Hex = '#4fa3f7' }
        [PSCustomObject]@{ Key = 'cyan';   Name = 'Turquoise'; Hex = '#3fc8c0' }
        [PSCustomObject]@{ Key = 'violet'; Name = 'Violet';  Hex = '#a98bf5' }
        [PSCustomObject]@{ Key = 'rose';   Name = 'Rose';    Hex = '#f27ab8' }
        [PSCustomObject]@{ Key = 'rouge';  Name = 'Rouge';   Hex = '#ef6b5b' }
        [PSCustomObject]@{ Key = 'orange'; Name = 'Orange';  Hex = '#f5a142' }
        [PSCustomObject]@{ Key = 'jaune';  Name = 'Jaune';   Hex = '#e8cf4a' }
        [PSCustomObject]@{ Key = 'gris';   Name = 'Gris';    Hex = '#b4bcc4' }
    )
}

function ConvertTo-GdSHexColor {
    <# '#RRGGBB' en minuscules, ou $null si le texte n'est pas une couleur. Accepte 'RRGGBB',
       '#RGB' et les quelques noms de couleur utilises par la fenetre. #>
    param([AllowEmptyString()][AllowNull()][string]$Color)
    if ([string]::IsNullOrWhiteSpace($Color)) { return $null }
    $c = $Color.Trim().ToLowerInvariant()
    if ($script:GdSThemeNamedColors.ContainsKey($c)) { return $script:GdSThemeNamedColors[$c] }
    if (-not $c.StartsWith('#')) { $c = '#' + $c }
    if ($c -match '^#[0-9a-f]{3}$') { $c = '#' + $c[1] + $c[1] + $c[2] + $c[2] + $c[3] + $c[3] }
    if ($c -match '^#[0-9a-f]{6}$') { return $c }
    return $null
}

function ConvertTo-GdSHsl {
    <# '#RRGGBB' -> @(H 0-360, S 0-1, L 0-1). #>
    param([Parameter(Mandatory)][string]$Hex)
    $r = [Convert]::ToInt32($Hex.Substring(1, 2), 16) / 255.0
    $g = [Convert]::ToInt32($Hex.Substring(3, 2), 16) / 255.0
    $b = [Convert]::ToInt32($Hex.Substring(5, 2), 16) / 255.0
    $max = [Math]::Max($r, [Math]::Max($g, $b)); $min = [Math]::Min($r, [Math]::Min($g, $b))
    $l = ($max + $min) / 2.0
    if ($max -eq $min) { return @(0.0, 0.0, $l) }
    $d = $max - $min
    $s = if ($l -gt 0.5) { $d / (2.0 - $max - $min) } else { $d / ($max + $min) }
    if ($max -eq $r) { $h = (($g - $b) / $d) + $(if ($g -lt $b) { 6 } else { 0 }) }
    elseif ($max -eq $g) { $h = (($b - $r) / $d) + 2 }
    else { $h = (($r - $g) / $d) + 4 }
    return @(($h * 60.0), $s, $l)
}

function ConvertFrom-GdSHsl {
    <# H 0-360, S 0-1, L 0-1 -> '#rrggbb'. #>
    param([double]$H, [double]$S, [double]$L)
    $S = [Math]::Max(0.0, [Math]::Min(1.0, $S)); $L = [Math]::Max(0.0, [Math]::Min(1.0, $L))
    $H = (($H % 360) + 360) % 360
    $c = (1 - [Math]::Abs(2 * $L - 1)) * $S
    $x = $c * (1 - [Math]::Abs((($H / 60.0) % 2) - 1))
    $m = $L - $c / 2
    if ($H -lt 60) { $rgb = @($c, $x, 0) } elseif ($H -lt 120) { $rgb = @($x, $c, 0) }
    elseif ($H -lt 180) { $rgb = @(0, $c, $x) } elseif ($H -lt 240) { $rgb = @(0, $x, $c) }
    elseif ($H -lt 300) { $rgb = @($x, 0, $c) } else { $rgb = @($c, 0, $x) }
    $hex = '#'
    foreach ($v in $rgb) { $hex += ([int][Math]::Round(($v + $m) * 255)).ToString('x2') }
    $hex
}

function Get-GdSUiSettingValue {
    <# Une cle de ui-settings.json, ou $Default si le fichier ou la cle manque. #>
    param([Parameter(Mandatory)][string]$Name, $Default = $null, [string]$Root = (Get-GdSRepoRoot))
    $path = Get-GdSUiSettingsPath -Root $Root
    if (-not (Test-Path -LiteralPath $path)) { return $Default }
    try {
        $s = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($s.PSObject.Properties[$Name] -and $null -ne $s.$Name) { return $s.$Name }
    } catch { Write-Verbose "ui-settings.json illisible ($($_.Exception.Message))" }
    return $Default
}

function Set-GdSUiSettingValue {
    <# Enregistre une cle dans ui-settings.json en gardant les autres. #>
    param([Parameter(Mandatory)][string]$Name, $Value, [string]$Root = (Get-GdSRepoRoot))
    $path = Get-GdSUiSettingsPath -Root $Root
    $data = [ordered]@{}
    if (Test-Path -LiteralPath $path) {
        try {
            $old = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $old.PSObject.Properties) { $data[$p.Name] = $p.Value }
        } catch { Write-Verbose "ui-settings.json illisible : remplace ($($_.Exception.Message))" }
    }
    $data[$Name] = $Value
    ([PSCustomObject]$data) | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-GdSAppearanceSettings {
    <# Reglages d'apparence, toujours valides (une valeur inconnue reprend la valeur d'origine) :
       Theme 'sombre'|'clair', Accent '#rrggbb', Background 'auto'|'aucune'|<fichier bg_*.png>,
       BackgroundFit (voir $script:GdSBackgroundFits), BackgroundOpacity 0-60 (%). #>
    param([string]$Root = (Get-GdSRepoRoot))
    $theme = ([string](Get-GdSUiSettingValue -Name 'Theme' -Default 'sombre' -Root $Root)).ToLowerInvariant()
    if ($script:GdSThemeNames -notcontains $theme) { $theme = 'sombre' }
    $accent = ConvertTo-GdSHexColor ([string](Get-GdSUiSettingValue -Name 'AccentColor' -Default $script:GdSDefaultAccent -Root $Root))
    if (-not $accent) { $accent = $script:GdSDefaultAccent }
    $bg = [string](Get-GdSUiSettingValue -Name 'Background' -Default 'auto' -Root $Root)
    if ($bg -ne 'aucune' -and $bg -ne 'auto') {
        $choices = @(Get-GdSBackgroundImageChoices -Root $Root | ForEach-Object { $_.File })
        if ($choices -notcontains $bg) { $bg = 'auto' }
    }
    $fit = ([string](Get-GdSUiSettingValue -Name 'BackgroundFit' -Default 'coin' -Root $Root)).ToLowerInvariant()
    if ($script:GdSBackgroundFits -notcontains $fit) { $fit = 'coin' }
    $opacity = 16
    try { $opacity = [int](Get-GdSUiSettingValue -Name 'BackgroundOpacity' -Default 16 -Root $Root) } catch { $opacity = 16 }
    $opacity = [Math]::Max(0, [Math]::Min(60, $opacity))
    [PSCustomObject]@{ Theme = $theme; Accent = $accent; Background = $bg; BackgroundFit = $fit; BackgroundOpacity = $opacity }
}

function Get-GdSBackgroundImageChoices {
    <# Images de fond proposees : les illustrations bg_*.png de assets\, avec un nom lisible. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $names = @{
        'bg_ark.png' = 'ARK: Survival Ascended'; 'bg_conan.png' = 'Conan Exiles'; 'bg_palworld.png' = 'Palworld'
        'bg_rust.png' = 'Rust'; 'bg_farmingsimulator25.png' = 'Farming Simulator 25'; 'bg_valheim.png' = 'Valheim'
    }
    $dir = Join-Path $Root 'assets'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -Filter 'bg_*.png' -File | Sort-Object Name | ForEach-Object {
        $label = if ($names.ContainsKey($_.Name)) { $names[$_.Name] } else { $_.BaseName.Substring(3) }
        [PSCustomObject]@{ File = $_.Name; Name = $label }
    })
}

function Get-GdSBackgroundLayout {
    <# Placement de l'image de fond selon l'ajustement choisi. Width/Height = $null : toute la
       place de l'onglet. Stretch/AlignmentX/AlignmentY vont a l'ImageBrush.
       'coin' (par defaut) : petite image collee au coin en bas a droite - avant, l'image en
       hauteur flottait au milieu d'un cadre large au lieu d'etre dans le coin. #>
    param([string]$Fit = 'coin')
    switch ($Fit) {
        'coin-grand' { [PSCustomObject]@{ Width = 900; Height = 620; HAlign = 'Right'; VAlign = 'Bottom'; Margin = '0,0,16,16'; Stretch = 'Uniform'; AlignmentX = 'Right'; AlignmentY = 'Bottom' } }
        'remplir'    { [PSCustomObject]@{ Width = $null; Height = $null; HAlign = 'Stretch'; VAlign = 'Stretch'; Margin = '0'; Stretch = 'UniformToFill'; AlignmentX = 'Center'; AlignmentY = 'Center' } }
        'ajuster'    { [PSCustomObject]@{ Width = $null; Height = $null; HAlign = 'Stretch'; VAlign = 'Stretch'; Margin = '0'; Stretch = 'Uniform'; AlignmentX = 'Right'; AlignmentY = 'Bottom' } }
        'centre'     { [PSCustomObject]@{ Width = $null; Height = $null; HAlign = 'Stretch'; VAlign = 'Stretch'; Margin = '16'; Stretch = 'Uniform'; AlignmentX = 'Center'; AlignmentY = 'Center' } }
        default      { [PSCustomObject]@{ Width = 640; Height = 420; HAlign = 'Right'; VAlign = 'Bottom'; Margin = '0,0,16,16'; Stretch = 'Uniform'; AlignmentX = 'Right'; AlignmentY = 'Bottom' } }
    }
}

function Get-GdSThemeAccentShades {
    <# Accent choisi -> ses trois nuances (principal, survol, selection) pour un theme. Le
       principal est garde assez clair pour que le texte fonce reste lisible dessus. #>
    param([Parameter(Mandatory)][string]$Accent, [string]$Theme = 'sombre')
    $hsl = ConvertTo-GdSHsl $Accent
    $h = $hsl[0]; $s = $hsl[1]; $l = [Math]::Max(0.5, [Math]::Min(0.78, $hsl[2]))
    $main = if ($Accent -eq $script:GdSDefaultAccent) { $Accent } else { ConvertFrom-GdSHsl $h $s $l }
    @{
        Main     = $main
        Hover    = ConvertFrom-GdSHsl $h $s ($l - 0.13)
        Selected = if ($Theme -eq 'clair') { ConvertFrom-GdSHsl $h ([Math]::Min(0.55, $s)) 0.82 } else { ConvertFrom-GdSHsl $h ([Math]::Min(0.45, $s * 0.7)) 0.31 }
        Text     = if ($Theme -eq 'clair') { ConvertFrom-GdSHsl $h $s 0.33 } else { $main }
    }
}

function Get-GdSThemePalette {
    <# Table couleur d'origine -> couleur du theme, pour chaque role ('Background', 'Foreground').
       Theme sombre + accent vert d'origine = table vide : la fenetre reste identique. #>
    param([string]$Theme = 'sombre', [string]$Accent = $script:GdSDefaultAccent)
    $Accent = ConvertTo-GdSHexColor $Accent
    if (-not $Accent) { $Accent = $script:GdSDefaultAccent }
    if ($script:GdSThemeNames -notcontains $Theme) { $Theme = 'sombre' }
    $bgMap = @{}; $fgMap = @{}
    if ($Theme -eq 'sombre' -and $Accent -eq $script:GdSDefaultAccent) {
        return [PSCustomObject]@{ Theme = $Theme; Accent = $Accent; Identity = $true; Background = $bgMap; Foreground = $fgMap; Shades = (Get-GdSThemeAccentShades -Accent $Accent -Theme $Theme) }
    }
    $shades = Get-GdSThemeAccentShades -Accent $Accent -Theme $Theme
    $accentHsl = ConvertTo-GdSHsl $Accent
    $origAccentSat = (ConvertTo-GdSHsl $script:GdSDefaultAccent)[1]
    # Les neutres prennent la teinte de l'accent, en gardant leur faible saturation (un accent
    # gris donne des fonds gris).
    $satScale = [Math]::Min(1.0, $accentHsl[1] / $origAccentSat)
    $keepHue = ($Accent -eq $script:GdSDefaultAccent)
    foreach ($c in $script:GdSThemeNeutralColors) {
        $hsl = ConvertTo-GdSHsl $c
        $h = if ($keepHue) { $hsl[0] } else { $accentHsl[0] }
        $s = if ($keepHue) { $hsl[1] } else { $hsl[1] * $satScale }
        $l = $hsl[2]
        # Texte fonce pose sur l'accent (onglet choisi, bouton principal) : reste fonce partout.
        $fgMap[$c] = if ($l -lt 0.3) { ConvertFrom-GdSHsl $h $s $l } else { $null }
        if ($Theme -eq 'clair') {
            $l = 0.98 - ($l * 0.95)
            $s = [Math]::Min($s, 0.3)
        }
        $bgMap[$c] = ConvertFrom-GdSHsl $h $s $l
        if (-not $fgMap[$c]) { $fgMap[$c] = $bgMap[$c] }
    }
    $bgMap['#7ed957'] = $shades.Main; $fgMap['#7ed957'] = $shades.Text
    $bgMap['#5cb33a'] = $shades.Hover; $fgMap['#5cb33a'] = $shades.Text
    $bgMap['#2f6f42'] = $shades.Selected; $fgMap['#2f6f42'] = $shades.Text
    [PSCustomObject]@{ Theme = $Theme; Accent = $Accent; Identity = $false; Background = $bgMap; Foreground = $fgMap; Shades = $shades }
}

function Initialize-GdSTheme {
    <# Charge le theme choisi (ui-settings.json) pour la suite du demarrage. Renvoie la palette. #>
    param([string]$Root = (Get-GdSRepoRoot))
    $s = Get-GdSAppearanceSettings -Root $Root
    $script:GdSThemePalette = Get-GdSThemePalette -Theme $s.Theme -Accent $s.Accent
    $script:GdSThemePalette
}

function Get-GdSActiveThemePalette {
    <# Palette chargee en ce moment (celle de la fenetre ouverte). #>
    $script:GdSThemePalette
}

function Get-GdSThemeColor {
    <# Couleur d'origine -> couleur du theme charge. Role 'Foreground' pour un texte, sinon fond
       ou bordure. Une couleur inconnue (rouge, orange d'etat) reste telle quelle en theme sombre ;
       en theme clair, un texte clair est fonce et un fond fonce est eclairci pour rester lisible. #>
    param(
        [AllowEmptyString()][AllowNull()][string]$Color,
        [ValidateSet('Background', 'Foreground')][string]$Role = 'Background',
        $Palette = $script:GdSThemePalette
    )
    if ($null -eq $Palette -or $Palette.Identity) { return $Color }
    $hex = ConvertTo-GdSHexColor $Color
    if (-not $hex) { return $Color }
    $map = if ($Role -eq 'Foreground') { $Palette.Foreground } else { $Palette.Background }
    if ($map.ContainsKey($hex)) { return $map[$hex] }
    if ($Palette.Theme -eq 'clair') {
        $hsl = ConvertTo-GdSHsl $hex
        if ($Role -eq 'Foreground' -and $hsl[2] -gt 0.5) { return (ConvertFrom-GdSHsl $hsl[0] $hsl[1] 0.36) }
        if ($Role -eq 'Background' -and $hsl[2] -lt 0.3) { return (ConvertFrom-GdSHsl $hsl[0] ([Math]::Min($hsl[1], 0.5)) (0.98 - ($hsl[2] * 0.95))) }
    }
    return $Color
}

function Test-GdSThemeStatusColor {
    <# Vrai pour une couleur d'etat (rouge, orange...) : ni neutre ni accent. #>
    param([string]$Color)
    $hex = ConvertTo-GdSHexColor $Color
    if (-not $hex) { return $false }
    -not ($script:GdSThemeNeutralColors -contains $hex -or $script:GdSThemeAccentColors -contains $hex)
}

function Invoke-GdSThemeXaml {
    <# Applique le theme charge aux couleurs ecrites dans un XAML avant son chargement (attributs
       Background, Foreground, BorderBrush, Fill... et Setter Value). Rien ne change en theme
       d'origine. Un texte blanc pose sur un fond d'etat (bouton rouge) reste blanc. #>
    param([Parameter(Mandatory)][xml]$Xaml, $Palette = $script:GdSThemePalette)
    # Modifie le document en place et ne renvoie rien (voir Invoke-GdSLocalizeXaml).
    if ($null -eq $Palette -or $Palette.Identity) { return }
    $fgProps = @('Foreground', 'CaretBrush')
    foreach ($node in @($Xaml.SelectNodes('//*[@*]'))) {
        $setterProp = if ($node.LocalName -eq 'Setter') { $node.GetAttribute('Property') } else { $null }
        $ownBg = $node.GetAttribute('Background')
        foreach ($attr in @($node.Attributes)) {
            $v = $attr.Value
            if (-not $v -or $v.StartsWith('{')) { continue }
            $hex = ConvertTo-GdSHexColor $v
            if (-not $hex) { continue }
            # Seuls les noms de couleur connus sont touches, jamais un texte qui ressemble a une
            # couleur (ex. Tag="abc").
            $isNamed = -not $v.Trim().StartsWith('#')
            if ($setterProp -and $attr.LocalName -ne 'Value') { continue }
            $propName = if ($setterProp) { $setterProp } else { $attr.LocalName }
            if ($propName -notmatch '(Background|Foreground|BorderBrush|Fill|Stroke|Brush|Color)$') { continue }
            $role = if ($fgProps -contains $propName) { 'Foreground' } else { 'Background' }
            if ($isNamed -and $role -ne 'Foreground') { continue }
            if ($isNamed -and $ownBg -and (Test-GdSThemeStatusColor $ownBg)) { continue }
            $new = Get-GdSThemeColor -Color $v -Role $role -Palette $Palette
            if ($new -and $new -ne $v) { $attr.Value = $new }
        }
    }
}

# ---------------------------------------------------------------- couleurs changees sans redemarrer
# (2026-12-28, demande de Martin) Le theme est d'abord applique au XAML avant son chargement
# (Invoke-GdSThemeXaml). Pour changer de couleur fenetre ouverte : les styles de la fenetre sont
# relus depuis le XAML d'origine avec la nouvelle palette et remplaces, puis chaque couleur posee
# directement sur un element (dans le XAML ou par le code) est retrouvee et repeinte.
$script:GdSThemeStatusColors = @('#f0ad4e', '#d9534f', '#f0c419', '#e0a930', '#8f2a24', '#7a2f2f', '#3a3320', '#3a2a1c', '#cd5c5c', '#90ee90')

function Get-GdSThemeReverseMap {
    <# Couleur affichee avec une palette -> couleur d'origine, pour chaque role. Sert a retrouver
       d'ou vient une couleur deja peinte pour la repeindre avec une autre palette. #>
    param($Palette = $script:GdSThemePalette)
    $maps = @{ Background = @{}; Foreground = @{} }
    $origins = @($script:GdSThemeNeutralColors) + @($script:GdSThemeAccentColors) + @($script:GdSThemeStatusColors) + @('White')
    foreach ($role in @('Background', 'Foreground')) {
        foreach ($o in $origins) {
            $shown = ConvertTo-GdSHexColor (Get-GdSThemeColor -Color $o -Role $role -Palette $Palette)
            if ($o -eq 'White' -and ($null -eq $Palette -or $Palette.Identity)) { $shown = '#ffffff' }
            if ($shown -and -not $maps[$role].ContainsKey($shown)) { $maps[$role][$shown] = $o }
        }
    }
    $maps
}

function Convert-GdSThemeShownColor {
    <# Couleur affichee avec la palette From -> la meme couleur avec la palette To. $null si la
       couleur ne vient pas du theme (couleur d'un jeu, d'une image...). #>
    param(
        [Parameter(Mandatory)][string]$Color,
        [ValidateSet('Background', 'Foreground')][string]$Role = 'Background',
        [Parameter(Mandatory)]$ReverseMap,
        $To
    )
    $hex = ConvertTo-GdSHexColor $Color
    if (-not $hex) { return $null }
    $origin = $ReverseMap[$Role][$hex]
    if (-not $origin) { return $null }
    ConvertTo-GdSHexColor (Get-GdSThemeColor -Color $origin -Role $Role -Palette $To)
}

function ConvertTo-GdSWpfHex {
    <# Couleur WPF (#AARRGGBB) -> '#rrggbb', ou $null si elle est transparente en partie. #>
    param($Color)
    if ($null -eq $Color -or $Color.A -ne 255) { return $null }
    ('#{0:x2}{1:x2}{2:x2}' -f $Color.R, $Color.G, $Color.B)
}

function Update-GdSWindowTheme {
    <# Repeint une fenetre WPF deja ouverte avec une nouvelle palette, sans la recharger.
       $OriginalXaml = le XAML de la fenetre AVANT Invoke-GdSThemeXaml (copie gardee au demarrage).
       Renvoie le nombre de couleurs repeintes. La palette chargee du module devient $To, pour les
       couleurs que le code pose ensuite (onglets serveur, etats...). #>
    param(
        [Parameter(Mandatory)]$Window,
        [Parameter(Mandatory)][xml]$OriginalXaml,
        [Parameter(Mandatory)]$From,
        [Parameter(Mandatory)]$To
    )
    $reverse = Get-GdSThemeReverseMap -Palette $From
    $bc = New-Object System.Windows.Media.BrushConverter
    $styleMap = @{}

    # 1) Styles de la fenetre : relus du XAML d'origine avec la nouvelle palette.
    $res = $OriginalXaml.DocumentElement.ChildNodes | Where-Object { $_.LocalName -like '*.Resources' } | Select-Object -First 1
    if ($res) {
        # Texte avec les xmlns declares : le lecteur XAML en a besoin pour TargetType="TextBlock".
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">')
        foreach ($n in @($res.ChildNodes)) {
            if ($n.NodeType -ne [System.Xml.XmlNodeType]::Element -or $n.LocalName -ne 'Style') { continue }
            [void]$sb.Append($n.OuterXml)
        }
        [void]$sb.Append('</ResourceDictionary>')
        [xml]$doc = $sb.ToString()
        Invoke-GdSThemeXaml -Xaml $doc -Palette $To
        $dict = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $doc))
        foreach ($key in @($dict.Keys)) {
            $old = $Window.Resources[$key]
            if ($old) { $styleMap[$old] = $dict[$key] }
            $Window.Resources[$key] = $dict[$key]
        }
    }

    # 2) Couleurs posees sur les elements, et styles simples des ressources locales (ex. cellules).
    $repaint = {
        param($brushValue, [string]$role)
        if ($brushValue -isnot [System.Windows.Media.SolidColorBrush]) { return $null }
        $hex = ConvertTo-GdSWpfHex $brushValue.Color
        if (-not $hex) { return $null }
        $new = Convert-GdSThemeShownColor -Color $hex -Role $role -ReverseMap $reverse -To $To
        if (-not $new -or $new -eq $hex) { return $null }
        $b = $bc.ConvertFromString($new)
        $b.Opacity = $brushValue.Opacity
        return $b
    }
    $count = 0
    $seen = New-Object 'System.Collections.Generic.HashSet[object]'
    $stack = New-Object System.Collections.Generic.Stack[object]
    $stack.Push($Window)
    while ($stack.Count -gt 0) {
        $node = $stack.Pop()
        if ($node -isnot [System.Windows.DependencyObject] -or -not $seen.Add($node)) { continue }

        if ($node -is [System.Windows.FrameworkElement] -and $node -ne $Window -and $node.Resources.Count -gt 0) {
            foreach ($key in @($node.Resources.Keys)) {
                $st = $node.Resources[$key]
                if ($st -isnot [System.Windows.Style] -or $st.Triggers.Count -gt 0) { continue }
                $copy = New-Object System.Windows.Style ($st.TargetType, $st.BasedOn)
                foreach ($s in $st.Setters) {
                    $v = $s.Value
                    if ($s -is [System.Windows.Setter] -and $v -is [System.Windows.Media.SolidColorBrush]) {
                        $role = if ($s.Property.Name -match 'Foreground|CaretBrush') { 'Foreground' } else { 'Background' }
                        $nb = & $repaint $v $role
                        if ($nb) { $v = $nb }
                    }
                    if ($s -is [System.Windows.Setter]) { $copy.Setters.Add((New-Object System.Windows.Setter ($s.Property, $v))) } else { $copy.Setters.Add($s) }
                }
                $styleMap[$st] = $copy
                $node.Resources[$key] = $copy
            }
        }
        if ($node -is [System.Windows.FrameworkElement] -and $node.Style -and $styleMap.ContainsKey($node.Style)) {
            $node.Style = $styleMap[$node.Style]
        }

        $locals = New-Object System.Collections.Generic.List[object]
        $e = $node.GetLocalValueEnumerator()
        while ($e.MoveNext()) { $locals.Add($e.Current) }
        $ownBgOrigin = $null
        foreach ($entry in $locals) {
            if ($entry.Property.Name -eq 'Background' -and $entry.Value -is [System.Windows.Media.SolidColorBrush]) {
                $h = ConvertTo-GdSWpfHex $entry.Value.Color
                if ($h) { $ownBgOrigin = $reverse['Background'][$h] }
            }
        }
        foreach ($entry in $locals) {
            $name = $entry.Property.Name
            if ($name -notmatch '(Background|Foreground|BorderBrush|Fill|Stroke|CaretBrush)$') { continue }
            $role = if ($name -match 'Foreground|CaretBrush') { 'Foreground' } else { 'Background' }
            # Texte blanc pose sur un bouton d'etat (rouge) : reste blanc.
            if ($role -eq 'Foreground' -and $ownBgOrigin -and (Test-GdSThemeStatusColor $ownBgOrigin)) { continue }
            $nb = & $repaint $entry.Value $role
            if ($nb) { $node.SetValue($entry.Property, $nb); $count++ }
        }

        foreach ($child in [System.Windows.LogicalTreeHelper]::GetChildren($node)) { if ($child -is [System.Windows.DependencyObject]) { $stack.Push($child) } }
        if ($node -is [System.Windows.Media.Visual]) {
            $nChildren = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($node)
            for ($i = 0; $i -lt $nChildren; $i++) { $stack.Push([System.Windows.Media.VisualTreeHelper]::GetChild($node, $i)) }
        }
    }
    $script:GdSThemePalette = $To
    $count
}

# Taches planifiees et Jobs importent le module sans passer par GdSJeux.ps1 : la langue choisie
# (ui-settings.json) est donc chargee des l'import, pour les messages aux joueurs et Discord.
try { Initialize-GdSLanguage | Out-Null } catch { $script:GdSLangTable = $null }
try { Initialize-GdSTheme | Out-Null } catch { $script:GdSThemePalette = $null }

Export-ModuleMember -Function * -Variable *
