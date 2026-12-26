<#
  Tests Pester pour l'adaptateur Rust (2026-09-12) - meme convention que les autres suites
  d'adaptateur (GdSJeuxCore.ConanExiles.Tests.ps1) : de VRAIS fichiers dans un dossier temporaire
  jetable, aucun vrai serveur ni servers.json touche. Couvre le format PROPRE de server.cfg (cle
  valeur separes par un espace, sans sections, contrairement au format cle=valeur des .ini ARK/
  Conan), le calcul du nom de fichier de sauvegarde procedural, et l'absence de sonde RCON
  automatique en repli dans TestResponsive (RCON de Rust = WebSocket, jamais le protocole Source
  binaire classique d'Invoke-GdSRcon).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$script:RustTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxRustTests_" + [guid]::NewGuid().ToString('N'))

function New-RustTestConfig {
    param([string]$Name = 'rust-test')
    $dir = Join-Path $script:RustTestRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [PSCustomObject]@{
        ServerDir     = $dir
        Identity      = $Name
        ServerName    = 'Serveur de test'
        Description   = 'Description de test'
        ServerUrl     = 'http://example.test/rust/'
        HeaderImage   = 'http://example.test/rust/header.jpg'
        RconPassword  = 'rcon456'
        Port          = 28015
        QueryPort     = 28017
        RCONPort      = 28016
        MaxPlayers    = 50
        Seed          = 1234
        WorldSize     = 4000
        ExtraArgs     = @()
    }
}

Describe 'GdSJeuxCore - adaptateur Rust (2026-09-12)' {
    # SECURITE CRITIQUE : Save-GdSConfig (sans "For") ecrit TOUJOURS sur le serveur ACTUELLEMENT
    # ACTIF, quel que soit le $cfg passe en parametre (piege documente le 2026-09-09/11, meme patron
    # que GdSJeuxCore.ConfigAdapters.Tests.ps1 / GdSJeuxCore.ConanExiles.Tests.ps1) - sans ce mock,
    # WriteConfigFields appele ci-dessous avec un $cfg de test factice ecraserait le config.json du
    # VRAI serveur actif sur cette machine. Jamais d'appel a WriteConfigFields dans un test sans ce
    # mock.
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Game = 'Rust' })

    Context 'Get-GdSGameAdapterForEntry' {
        It "renvoie bien l'adaptateur Rust avec toutes les cles attendues" {
            $adapter.SteamAppId | Should Be '258550'
            (@($adapter.ProcessNames) -contains 'RustDedicated.exe') | Should Be $true
            $adapter.ReadyLogPattern | Should Be 'Server startup complete'
            $adapter.ReadyFallbackToResponsive | Should Be $true
            foreach ($key in @('GetStartCommand','StopGraceful','TestResponsive','GetPlayers','GetPlayerCount','KickPlayer','BanPlayer','GetBanList','UnbanPlayer','SendIngameMessage','GetWorldSaveFiles','TestSaveFileValid','ConfigFields','ReadConfigFields','WriteConfigFields','GetLogPath')) {
                $adapter.ContainsKey($key) | Should Be $true
            }
        }

        It "publie Rust dans la liste des jeux installables" {
            (@(Get-GdSKnownGameNames) -contains 'Rust') | Should Be $true
        }

        It "ne bloque pas Rust par un ValidateSet fige sur New-GdSServerProfile -Game" {
            $gameParam = (Get-Command New-GdSServerProfile).Parameters['Game']
            $validateSet = @($gameParam.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
            $validateSet.Count | Should Be 0
        }
    }

    Context 'GetStartCommand - identity, ports, seed/worldsize' {
        It "ecrit l'exe a la racine du dossier d'installation (pas de sous-dossier imbrique)" {
            $cfg = New-RustTestConfig -Name 'exe-path'
            $result = & $adapter.GetStartCommand $cfg

            $result.Exe | Should Be (Join-Path $cfg.ServerDir 'RustDedicated.exe')
            $result.WorkingDirectory | Should Be $cfg.ServerDir
        }

        It "passe identity/ports/seed/worldsize/maxplayers en ligne de commande" {
            $cfg = New-RustTestConfig -Name 'args'
            $result = & $adapter.GetStartCommand $cfg
            $joined = $result.Arguments -join ' '

            $joined | Should Match '-logfile rustserverlog\.txt'
            $joined | Should Match 'server\.identity "args"'
            $joined | Should Match 'server\.port 28015'
            $joined | Should Match 'server\.queryport 28017'
            $joined | Should Match 'rcon\.port 28016'
            $joined | Should Match 'rcon\.password rcon456'
            $joined | Should Match 'server\.seed 1234'
            $joined | Should Match 'server\.worldsize 4000'
            $joined | Should Match 'server\.maxplayers 50'
        }

        It "prepare server.cfg avant le premier lancement pour eviter les valeurs Rust par defaut" {
            $cfg = New-RustTestConfig -Name 'preseed-cfg'
            $cfgPath = Get-GdSRustServerCfgPath -Cfg $cfg

            Test-Path -LiteralPath $cfgPath | Should Be $false
            & $adapter.GetStartCommand $cfg | Out-Null

            Test-Path -LiteralPath $cfgPath | Should Be $true
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.hostname') | Should Be 'Serveur de test'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.description') | Should Be 'Description de test'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.maxplayers') | Should Be '50'
        }

        It "refuse QueryPort identique au port de jeu" {
            $cfg = New-RustTestConfig -Name 'bad-query-port'
            $cfg.QueryPort = $cfg.Port

            { & $adapter.GetStartCommand $cfg } | Should Throw 'QueryPort ne peut pas etre identique a Port'
        }

        It "refuse QueryPort identique au RCONPort" {
            $cfg = New-RustTestConfig -Name 'query-rcon-same-port'
            $cfg.QueryPort = 28016
            $cfg.RCONPort = 28016

            { & $adapter.GetStartCommand $cfg } | Should Throw 'QueryPort et RCONPort'
        }

        It "refuse de construire la commande sans Identity configuree" {
            $cfg = New-RustTestConfig -Name 'no-identity'
            $cfg.Identity = ''

            { & $adapter.GetStartCommand $cfg } | Should Throw 'Identity non configure'
        }
    }

    Context 'TestResponsive - query UDP avec repli RCON WebSocket' {
        It "renvoie true des que le query port repond sans appeler RCON" {
            Mock -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -MockWith { $true }
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { throw 'RCON ne doit pas etre appele' }
            $cfg = New-RustTestConfig -Name 'responsive-no-rcon'

            & $adapter.TestResponsive $cfg | Should Be $true

            Assert-MockCalled -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "retombe sur serverinfo RCON quand le query port ne repond pas" {
            Mock -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -MockWith { $false }
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '{"Hostname":"Serveur de test","Map":"Procedural Map","MaxPlayers":50}' }
            $cfg = New-RustTestConfig -Name 'responsive-rcon-fallback'

            & $adapter.TestResponsive $cfg | Should Be $true

            Assert-MockCalled -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "ne sonde pas RCON pendant le chargement si le log existe sans marqueur Ready" {
            Mock -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -MockWith { $false }
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { throw 'RCON ne doit pas etre appele' }
            $cfg = New-RustTestConfig -Name 'responsive-loading-log'
            Set-Content -LiteralPath (Join-Path $cfg.ServerDir 'rustserverlog.txt') -Value 'Loading world...' -Encoding UTF8

            & $adapter.TestResponsive $cfg | Should Be $false

            Assert-MockCalled -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "renvoie false si query et RCON echouent tous les deux" {
            Mock -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -MockWith { $false }
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { throw 'RCON indisponible' }
            $cfg = New-RustTestConfig -Name 'responsive-false'

            & $adapter.TestResponsive $cfg | Should Be $false

            Assert-MockCalled -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }

    Context 'GetPlayers (2026-09-13) - format REEL de "playerlist" confirme contre MonServeurRust' {
        It "lit le compteur fiable depuis serverinfo.Players pour le badge de l'interface" {
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '{"Hostname":"MonServeurRust","MaxPlayers":50,"Players":3,"Queued":0,"Joining":0,"Map":"Procedural Map"}' }
            $cfg = New-RustTestConfig -Name 'getplayercount-serverinfo'

            & $adapter.GetPlayerCount $cfg | Should Be 3

            Assert-MockCalled -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "echoue explicitement si serverinfo ne contient pas Players (fallback gere par l'appelant)" {
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '{"Hostname":"MonServeurRust","MaxPlayers":50}' }
            $cfg = New-RustTestConfig -Name 'getplayercount-missing-field'

            { & $adapter.GetPlayerCount $cfg } | Should Throw 'Players'
        }

        It "parse le tableau JSON reel (jamais un objet keye) et expose Name=DisplayName / UserId=SteamID" {
            # Reponse RCON reelle observee sur le serveur MonServeurRust avec un joueur connecte -
            # BUG REEL trouve ici : l'ancien code iterait $parsed.PSObject.Properties en supposant
            # un objet keye par SteamID (comme ARK), alors que "playerlist" renvoie un TABLEAU JSON
            # direct - ca renvoyait toujours une liste vide meme avec des joueurs connectes.
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '[{"SteamID":"76561190000000001","OwnerSteamID":"0","DisplayName":"joueur1","Ping":15,"Address":"192.168.1.50:60688","EntityId":620569,"ConnectedSeconds":2128,"ViolationLevel":0.0,"CurrentLevel":0.0,"Health":5.088514,"Position":{"x":-2116.10522,"y":21.5491447,"z":1915.60449},"IsMuted":false,"TeamID":0}]' }
            $cfg = New-RustTestConfig -Name 'getplayers-real-format'

            $result = @(& $adapter.GetPlayers $cfg)

            $result.Count | Should Be 1
            $result[0].Name | Should Be 'joueur1'
            $result[0].UserId | Should Be '76561190000000001'
        }

        It "gere un tableau JSON a PLUSIEURS joueurs (pas de piege de double-emballage a 2+ elements)" {
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '[{"SteamID":"1","DisplayName":"alice"},{"SteamID":"2","DisplayName":"bob"}]' }
            $cfg = New-RustTestConfig -Name 'getplayers-two-players'

            $result = @(& $adapter.GetPlayers $cfg)

            $result.Count | Should Be 2
            (@($result | ForEach-Object { $_.Name }) -contains 'alice') | Should Be $true
            (@($result | ForEach-Object { $_.Name }) -contains 'bob') | Should Be $true
        }

        It "renvoie un tableau vide (pas une exception) quand playerlist renvoie []" {
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '[]' }
            $cfg = New-RustTestConfig -Name 'getplayers-empty'

            $result = @(& $adapter.GetPlayers $cfg)

            $result.Count | Should Be 0
        }
    }

    Context 'Set-GdSRustCfgValue / Get-GdSRustCfgValue - format PROPRE a server.cfg' {
        It "ecrit et relit une cle au format 'cle ""valeur""' (pas cle=valeur)" {
            $path = Join-Path $script:RustTestRoot 'cfgvalue\server.cfg'
            Set-GdSRustCfgValue -Path $path -Key 'server.hostname' -Value 'Mon Serveur'

            $raw = Get-Content -LiteralPath $path -Raw
            $raw | Should Match 'server\.hostname "Mon Serveur"'
            $raw | Should Not Match 'server\.hostname='

            (Get-GdSRustCfgValue -Path $path -Key 'server.hostname') | Should Be 'Mon Serveur'
        }

        It "remplace une valeur existante sans dupliquer la ligne" {
            $path = Join-Path $script:RustTestRoot 'cfgvalue-replace\server.cfg'
            Set-GdSRustCfgValue -Path $path -Key 'server.maxplayers' -Value '10'
            Set-GdSRustCfgValue -Path $path -Key 'server.maxplayers' -Value '25'

            $lines = @(Get-Content -LiteralPath $path | Where-Object { $_ -match '^server\.maxplayers' })
            $lines.Count | Should Be 1
            (Get-GdSRustCfgValue -Path $path -Key 'server.maxplayers') | Should Be '25'
        }

        It 'normalise une valeur multiligne pour ne jamais casser server.cfg' {
            $path = Join-Path $script:RustTestRoot 'cfgvalue-multiline\server.cfg'
            Set-GdSRustCfgValue -Path $path -Key 'server.description' -Value "Ligne 1`nLigne 2`r`nLigne 3"

            $lines = @(Get-Content -LiteralPath $path)
            $lines.Count | Should Be 1
            $lines[0] | Should Be 'server.description "Ligne 1 | Ligne 2 | Ligne 3"'
        }
    }

    Context 'ReadConfigFields / WriteConfigFields - round-trip' {
        It 'ecrit puis relit les memes valeurs (identite/ports/seed/worldsize/mots de passe)' {
            $cfg = New-RustTestConfig -Name 'roundtrip'
            $values = @{
                Identity     = 'roundtrip'
                ServerName   = 'RoundTrip'
                Description  = 'Une description'
                ServerUrl    = 'http://example.test/rust/'
                HeaderImage  = 'http://example.test/rust/header.jpg'
                RconPassword = 'rconRT'
                Port         = '28020'
                QueryPort    = '28022'
                RCONPort     = '28021'
                MaxPlayers   = '20'
                Seed         = '999'
                WorldSize    = '3000'
                ExtraArgs    = "+foo bar`n+baz qux"
            }
            & $adapter.WriteConfigFields $cfg $values
            $read = & $adapter.ReadConfigFields $cfg

            $read['ServerName'] | Should Be 'RoundTrip'
            $read['ServerUrl'] | Should Be 'http://example.test/rust/'
            $read['HeaderImage'] | Should Be 'http://example.test/rust/header.jpg'
            $read['Port'] | Should Be '28020'
            $read['QueryPort'] | Should Be '28022'
            $read['RCONPort'] | Should Be '28021'
            $read['MaxPlayers'] | Should Be '20'
            $read['Seed'] | Should Be '999'
            $read['WorldSize'] | Should Be '3000'
        }

        It "mirroir ServerName/Description/ServerUrl/HeaderImage/MaxPlayers dans server.cfg quand il existe deja" {
            $cfg = New-RustTestConfig -Name 'mirror-cfg'
            $cfgPath = Get-GdSRustServerCfgPath -Cfg $cfg
            New-Item -ItemType Directory -Path (Split-Path -Parent $cfgPath) -Force | Out-Null
            Set-Content -LiteralPath $cfgPath -Value 'server.hostname "Ancien nom"' -Encoding UTF8

            & $adapter.WriteConfigFields $cfg @{
                ServerName  = 'Nouveau nom'
                Description = 'Nouvelle description'
                ServerUrl   = 'http://example.test/rust/'
                HeaderImage = 'http://example.test/rust/header.jpg'
                MaxPlayers  = '30'
            }

            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.hostname') | Should Be 'Nouveau nom'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.description') | Should Be 'Nouvelle description'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.url') | Should Be 'http://example.test/rust/'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.headerimage') | Should Be 'http://example.test/rust/header.jpg'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.maxplayers') | Should Be '30'
        }

        It "cree server.cfg s'il n'existe pas encore pendant l'enregistrement" {
            $cfg = New-RustTestConfig -Name 'create-cfg-on-save'
            $cfgPath = Get-GdSRustServerCfgPath -Cfg $cfg

            & $adapter.WriteConfigFields $cfg @{ ServerName = 'Nom sauvegarde'; Description = 'Description sauvegardee'; MaxPlayers = '25' }

            Test-Path -LiteralPath $cfgPath | Should Be $true
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.hostname') | Should Be 'Nom sauvegarde'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.description') | Should Be 'Description sauvegardee'
            (Get-GdSRustCfgValue -Path $cfgPath -Key 'server.maxplayers') | Should Be '25'
        }
    }

    Context 'TestSaveFileValid - existe et non-vide (pas de signature magique confirmee pour Rust)' {
        It 'renvoie false pour un fichier absent' {
            & $adapter.TestSaveFileValid (Join-Path $script:RustTestRoot 'absent.sav') | Should Be $false
        }
        It 'renvoie false pour un fichier vide' {
            $path = Join-Path $script:RustTestRoot 'vide.sav'
            New-Item -ItemType File -Path $path -Force | Out-Null
            & $adapter.TestSaveFileValid $path | Should Be $false
        }
        It 'renvoie true pour un fichier non-vide' {
            $path = Join-Path $script:RustTestRoot 'valide.sav'
            [System.IO.File]::WriteAllBytes($path, [byte[]](1..10))
            & $adapter.TestSaveFileValid $path | Should Be $true
        }
    }

    Context 'GetWorldSaveFiles - nom de fichier procedural calcule depuis seed/worldsize' {
        It "pointe vers server\<identity>\proceduralmap.<seed>.<worldsize>.sav" {
            $cfg = New-RustTestConfig -Name 'worldsave'
            $result = & $adapter.GetWorldSaveFiles $cfg
            $result.SourceDir | Should Be (Join-Path $cfg.ServerDir 'server\worldsave')
            $result.MainFiles | Should Be 'proceduralmap.1234.4000.sav'
        }
    }

    Context 'Oxide/plugins Rust (2026-09-12) - equivalent AsaApi/plugins ARK' {
        It "Test-GdSOxideInstalled renvoie false quand l'assembly Oxide n'est pas presente" {
            $cfg = New-RustTestConfig -Name 'oxide-absent'
            Test-GdSOxideInstalled -Cfg $cfg | Should Be $false
        }

        It "Test-GdSOxideInstalled renvoie true quand RustDedicated_Data\Managed\Oxide.Rust.dll existe" {
            $cfg = New-RustTestConfig -Name 'oxide-present'
            $managedDir = Join-Path $cfg.ServerDir 'RustDedicated_Data\Managed'
            New-Item -ItemType Directory -Path $managedDir -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $managedDir 'Oxide.Rust.dll') -Force | Out-Null

            Test-GdSOxideInstalled -Cfg $cfg | Should Be $true
        }

        It "Get-GdSOxideLatestRelease ecarte l'asset Linux et prend Oxide.Rust.zip (Windows) - regression bug reel 2026-09-13" {
            # Bug reel: la release GitHub publie desormais Oxide.Rust-linux.zip ET Oxide.Rust.zip ;
            # prendre "le premier .zip trouve" sans filtrer a installe la version Linux sur un
            # serveur Windows, ce qui a fait planter Steamworks en boucle (serveur invisible sur
            # Steam meme en local). Get-GdSOxideLatestRelease doit toujours choisir la build Windows.
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{
                    tag_name = '2.0.7716'
                    assets   = @(
                        [PSCustomObject]@{ name = 'Oxide.Rust-linux.zip'; browser_download_url = 'https://example.test/Oxide.Rust-linux.zip' }
                        [PSCustomObject]@{ name = 'Oxide.Rust.zip'; browser_download_url = 'https://example.test/Oxide.Rust.zip' }
                    )
                }
            }

            $release = Get-GdSOxideLatestRelease

            $release.AssetName | Should Be 'Oxide.Rust.zip'
            $release.DownloadUrl | Should Be 'https://example.test/Oxide.Rust.zip'
        }

        It "Install-GdSOxideUpdate ne fait rien (Skipped=true) si Oxide n'est pas installe et -FirstInstall n'est pas demande" {
            $cfg = New-RustTestConfig -Name 'oxide-not-installed'
            $result = Install-GdSOxideUpdate -Cfg $cfg
            $result.Skipped | Should Be $true
            $result.Updated | Should Be $false
        }

        It "Install-GdSRustPlugin refuse un chemin de fichier introuvable" {
            $cfg = New-RustTestConfig -Name 'plugin-missing-file'
            { Install-GdSRustPlugin -Cfg $cfg -Path (Join-Path $script:RustTestRoot 'absent.cs') } | Should Throw 'introuvable'
        }

        It "Install-GdSRustPlugin refuse d'installer si Oxide n'est pas installe" {
            $cfg = New-RustTestConfig -Name 'plugin-no-oxide'
            $csPath = Join-Path $script:RustTestRoot 'MonPlugin.cs'
            Set-Content -LiteralPath $csPath -Value '// plugin' -Encoding UTF8
            { Install-GdSRustPlugin -Cfg $cfg -Path $csPath } | Should Throw "n'est pas installe"
        }

        It "Install-GdSRustPlugin copie un fichier .cs directement dans oxide\plugins\" {
            $cfg = New-RustTestConfig -Name 'plugin-cs'
            $managedDir = Join-Path $cfg.ServerDir 'RustDedicated_Data\Managed'
            New-Item -ItemType Directory -Path $managedDir -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $managedDir 'Oxide.Rust.dll') -Force | Out-Null
            $csPath = Join-Path $script:RustTestRoot 'Backpacks.cs'
            Set-Content -LiteralPath $csPath -Value '// contenu du plugin' -Encoding UTF8

            $pluginName = Install-GdSRustPlugin -Cfg $cfg -Path $csPath

            $pluginName | Should Be 'Backpacks'
            $destPath = Join-Path $cfg.ServerDir 'oxide\plugins\Backpacks.cs'
            Test-Path -LiteralPath $destPath | Should Be $true
            (Get-Content -LiteralPath $destPath -Raw) | Should Match 'contenu du plugin'
        }

        It "Install-GdSRustPlugin preserve la config/donnees existantes d'un plugin lors d'une MAJ via .cs" {
            $cfg = New-RustTestConfig -Name 'plugin-cs-preserve-config'
            $managedDir = Join-Path $cfg.ServerDir 'RustDedicated_Data\Managed'
            New-Item -ItemType Directory -Path $managedDir -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $managedDir 'Oxide.Rust.dll') -Force | Out-Null
            $configDir = Join-Path $cfg.ServerDir 'oxide\config'
            New-Item -ItemType Directory -Path $configDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $configDir 'Backpacks.json') -Value '{"reglages":"existants"}' -Encoding UTF8

            $csPath = Join-Path $script:RustTestRoot 'Backpacks-v2.cs'
            Set-Content -LiteralPath $csPath -Value '// nouvelle version' -Encoding UTF8
            Install-GdSRustPlugin -Cfg $cfg -Path $csPath | Out-Null

            # Install-GdSRustPlugin ne touche jamais oxide\config\ - seul oxide\plugins\ est
            # ecrit, la config/les donnees du plugin restent intactes independamment du .cs.
            (Get-Content -LiteralPath (Join-Path $configDir 'Backpacks.json') -Raw) | Should Match 'reglages'
        }
    }

    Context 'Search-GdSUmodPlugins / Install-GdSUmodPlugin (2026-09-13) - recherche/installation depuis umod.org' {
        It "Search-GdSUmodPlugins interroge /plugins/search.json (jamais les pages HTML bloquees par Cloudflare) et mappe les champs" {
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                param($Uri)
                $Uri | Should Match '^https://umod\.org/plugins/search\.json\?query=backpack&game=rust&page=1$'
                [PSCustomObject]@{
                    current_page = 1
                    last_page    = 1
                    total        = 1
                    data         = @(
                        [PSCustomObject]@{ title = 'Backpacks'; slug = 'backpacks'; author = 'WhiteThunder'; description = 'Extra inventory space'; latest_release_version_formatted = 'v3.17.7'; downloads = 340125; download_url = 'https://umod.org/plugins/Backpacks.cs'; url = 'https://umod.org/plugins/backpacks' }
                    )
                }
            }

            $result = Search-GdSUmodPlugins -Query 'backpack' -Game 'rust'

            $result.Total | Should Be 1
            $result.LastPage | Should Be 1
            $result.Results.Count | Should Be 1
            $result.Results[0].Name | Should Be 'Backpacks'
            $result.Results[0].Slug | Should Be 'backpacks'
            $result.Results[0].Author | Should Be 'WhiteThunder'
            $result.Results[0].DownloadUrl | Should Be 'https://umod.org/plugins/Backpacks.cs'
            Assert-MockCalled -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "Search-GdSUmodPlugins renvoie un tableau vide (pas une exception) quand aucun resultat" {
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ current_page = 1; last_page = 1; total = 0; data = @() }
            }

            $result = Search-GdSUmodPlugins -Query 'xyzintrouvable'

            $result.Total | Should Be 0
            $result.Results.Count | Should Be 0
        }

        It "Search-GdSUmodPlugins recupere PLUSIEURS pages et les concatene (pas juste les 10 premiers resultats)" {
            $script:CallCount = 0
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                param($Uri)
                $script:CallCount++
                $pageNum = [int][regex]::Match($Uri, 'page=(\d+)').Groups[1].Value
                [PSCustomObject]@{
                    current_page = $pageNum
                    last_page    = 3
                    total        = 25
                    data         = @([PSCustomObject]@{ title = "Plugin$pageNum"; slug = "plugin$pageNum"; author = 'X'; description = 'D'; latest_release_version_formatted = 'v1'; downloads = 1; download_url = "https://umod.org/plugins/Plugin$pageNum.cs"; url = 'https://umod.org/plugins/x' })
                }
            }

            $result = Search-GdSUmodPlugins -Query 'kits' -Game 'rust'

            $result.FetchedPages | Should Be 3
            $result.Results.Count | Should Be 3
            $result.Results[0].Name | Should Be 'Plugin1'
            $result.Results[2].Name | Should Be 'Plugin3'
            Assert-MockCalled -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -Times 3 -Exactly -Scope It
            Remove-Variable -Name CallCount -Scope Script -ErrorAction SilentlyContinue
        }

        It "Search-GdSUmodPlugins respecte -MaxPages sans aller jusqu'a la derniere page" {
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ current_page = 1; last_page = 20; total = 200; data = @([PSCustomObject]@{ title = 'P'; slug = 'p'; author = ''; description = ''; latest_release_version_formatted = ''; downloads = 0; download_url = ''; url = '' }) }
            }

            $result = Search-GdSUmodPlugins -Query 'x' -Game 'rust' -MaxPages 2

            $result.FetchedPages | Should Be 2
            $result.Results.Count | Should Be 2
            Assert-MockCalled -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
        }

        It "Install-GdSUmodPlugin recupere le download_url exact (PascalCase) puis installe via Install-GdSRustPlugin" {
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
                param($Uri)
                $Uri | Should Be 'https://umod.org/plugins/backpacks.json'
                [PSCustomObject]@{ download_url = 'https://umod.org/plugins/Backpacks.cs' }
            }
            Mock -CommandName Invoke-WebRequest -ModuleName GdSJeuxCore -MockWith {
                param($Uri, $OutFile)
                $Uri | Should Be 'https://umod.org/plugins/Backpacks.cs'
                Set-Content -LiteralPath $OutFile -Value '// contenu telecharge' -Encoding UTF8
            }

            $cfg = New-RustTestConfig -Name 'umod-install'
            $managedDir = Join-Path $cfg.ServerDir 'RustDedicated_Data\Managed'
            New-Item -ItemType Directory -Path $managedDir -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $managedDir 'Oxide.Rust.dll') -Force | Out-Null

            $pluginName = Install-GdSUmodPlugin -Cfg $cfg -Slug 'backpacks'

            $pluginName | Should Be 'Backpacks'
            $destPath = Join-Path $cfg.ServerDir 'oxide\plugins\Backpacks.cs'
            Test-Path -LiteralPath $destPath | Should Be $true
            (Get-Content -LiteralPath $destPath -Raw) | Should Match 'contenu telecharge'
            Assert-MockCalled -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-WebRequest -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "Install-GdSUmodPlugin leve une exception explicite si le detail JSON n'a pas de download_url" {
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ download_url = '' } }
            $cfg = New-RustTestConfig -Name 'umod-no-download-url'

            { Install-GdSUmodPlugin -Cfg $cfg -Slug 'inexistant' } | Should Throw 'Aucune URL de telechargement'
        }
    }

    Context 'Get-GdSRustInstalledPlugins (2026-09-13) - panneau "Plugins installes"' {
        It "renvoie un tableau vide quand oxide\plugins n'existe pas encore" {
            $cfg = New-RustTestConfig -Name 'installed-none'
            $result = Get-GdSRustInstalledPlugins -Cfg $cfg
            @($result).Count | Should Be 0
        }

        It "liste uniquement les fichiers .cs (jamais les sous-dossiers config/data) avec taille et date" {
            $cfg = New-RustTestConfig -Name 'installed-some'
            $pluginsDir = Join-Path $cfg.ServerDir 'oxide\plugins'
            New-Item -ItemType Directory -Path $pluginsDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $pluginsDir 'Backpacks.cs') -Value '// plugin 1' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $pluginsDir 'AdminRadar.cs') -Value '// plugin 2 plus long' -Encoding UTF8
            New-Item -ItemType Directory -Path (Join-Path $cfg.ServerDir 'oxide\config') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $cfg.ServerDir 'oxide\config\Backpacks.json') -Value '{}' -Encoding UTF8

            # PAS de @(...) autour de l'appel ici : Get-GdSRustInstalledPlugins protege deja son
            # propre retour avec une virgule unaire - envelopper A NOUVEAU avec @() imbriquerait le
            # tableau (Count=1 contenant le vrai tableau de 2) au lieu de l'aplatir, meme piege que
            # Get-GdSAllKnownPorts documente ailleurs dans ce projet - jamais les deux empiles.
            $result = Get-GdSRustInstalledPlugins -Cfg $cfg

            $result.Count | Should Be 2
            (@($result | ForEach-Object { $_.Name }) -contains 'Backpacks.cs') | Should Be $true
            (@($result | ForEach-Object { $_.Name }) -contains 'AdminRadar.cs') | Should Be $true
            ($result | Where-Object { $_.Name -eq 'Backpacks.cs' }).SizeKB | Should Not Be $null
        }

        It "signale Enabled=true pour les plugins actifs et Enabled=false pour ceux sous _disabled" {
            $cfg = New-RustTestConfig -Name 'installed-mixed-state'
            $pluginsDir = Join-Path $cfg.ServerDir 'oxide\plugins'
            $disabledDir = Join-Path $pluginsDir '_disabled'
            New-Item -ItemType Directory -Path $disabledDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $pluginsDir 'Backpacks.cs') -Value '// actif' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $disabledDir 'AdminRadar.cs') -Value '// desactive' -Encoding UTF8

            $result = Get-GdSRustInstalledPlugins -Cfg $cfg

            $result.Count | Should Be 2
            ($result | Where-Object { $_.Name -eq 'Backpacks.cs' }).Enabled | Should Be $true
            ($result | Where-Object { $_.Name -eq 'AdminRadar.cs' }).Enabled | Should Be $false
        }
    }

    Context 'Get-GdSRustPluginConfigFiles (2026-09-13) - editeur de config plugin' {
        It "renvoie un tableau vide quand oxide\config n'existe pas encore" {
            $cfg = New-RustTestConfig -Name 'pluginconfig-none'
            $result = Get-GdSRustPluginConfigFiles -Cfg $cfg
            @($result).Count | Should Be 0
        }

        It "liste les .json sous oxide\config avec le nom sans extension" {
            $cfg = New-RustTestConfig -Name 'pluginconfig-some'
            $configDir = Join-Path $cfg.ServerDir 'oxide\config'
            New-Item -ItemType Directory -Path $configDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $configDir 'BetterLoot.json') -Value '{"a":1}' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $configDir 'BuildingHealth.json') -Value '{"b":2}' -Encoding UTF8

            $result = Get-GdSRustPluginConfigFiles -Cfg $cfg

            $result.Count | Should Be 2
            (@($result | ForEach-Object { $_.Name }) -contains 'BetterLoot') | Should Be $true
            (@($result | ForEach-Object { $_.Name }) -contains 'BuildingHealth') | Should Be $true
        }
    }

    Context 'Set-GdSRustPluginEnabled (2026-09-13) - active/desactive sans desinstaller' {
        It "desactive un plugin actif en le deplacant vers oxide\plugins\_disabled sans toucher sa config" {
            $cfg = New-RustTestConfig -Name 'toggle-disable'
            $pluginsDir = Join-Path $cfg.ServerDir 'oxide\plugins'
            New-Item -ItemType Directory -Path $pluginsDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $pluginsDir 'Backpacks.cs') -Value '// v1' -Encoding UTF8
            $configDir = Join-Path $cfg.ServerDir 'oxide\config'
            New-Item -ItemType Directory -Path $configDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $configDir 'Backpacks.json') -Value '{"reglages":"existants"}' -Encoding UTF8

            Set-GdSRustPluginEnabled -Cfg $cfg -Name 'Backpacks' -Enabled $false

            Test-Path -LiteralPath (Join-Path $pluginsDir 'Backpacks.cs') | Should Be $false
            Test-Path -LiteralPath (Join-Path $pluginsDir '_disabled\Backpacks.cs') | Should Be $true
            (Get-Content -LiteralPath (Join-Path $configDir 'Backpacks.json') -Raw) | Should Match 'reglages'
        }

        It "reactive un plugin desactive en le ramenant dans oxide\plugins" {
            $cfg = New-RustTestConfig -Name 'toggle-enable'
            $disabledDir = Join-Path $cfg.ServerDir 'oxide\plugins\_disabled'
            New-Item -ItemType Directory -Path $disabledDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $disabledDir 'AdminRadar.cs') -Value '// desactive' -Encoding UTF8

            Set-GdSRustPluginEnabled -Cfg $cfg -Name 'AdminRadar.cs' -Enabled $true

            Test-Path -LiteralPath (Join-Path $disabledDir 'AdminRadar.cs') | Should Be $false
            Test-Path -LiteralPath (Join-Path $cfg.ServerDir 'oxide\plugins\AdminRadar.cs') | Should Be $true
        }

        It "leve une exception explicite si le plugin actif a desactiver est introuvable" {
            $cfg = New-RustTestConfig -Name 'toggle-missing-active'
            { Set-GdSRustPluginEnabled -Cfg $cfg -Name 'Inexistant' -Enabled $false } | Should Throw 'introuvable'
        }

        It "leve une exception explicite si le plugin desactive a reactiver est introuvable" {
            $cfg = New-RustTestConfig -Name 'toggle-missing-disabled'
            { Set-GdSRustPluginEnabled -Cfg $cfg -Name 'Inexistant' -Enabled $true } | Should Throw 'introuvable'
        }
    }

    Context 'Assert-GdSRustPortLayout' {
        It 'ne leve rien quand tous les ports sont distincts' {
            { Assert-GdSRustPortLayout -Port 28015 -QueryPort 28017 -RCONPort 28016 } | Should Not Throw
        }
        It 'ne leve rien quand Port/QueryPort sont absents (rien a valider)' {
            { Assert-GdSRustPortLayout -Port $null -QueryPort $null -RCONPort 28016 } | Should Not Throw
        }
    }
}
