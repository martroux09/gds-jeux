<#
  Tests Pester pour l'adaptateur ConanExiles (2026-09-11) - meme convention que les autres suites
  d'adaptateur (GdSJeuxCore.PortConflicts.Tests.ps1) : de VRAIS fichiers dans un dossier temporaire
  jetable, aucun vrai serveur ni servers.json touche. Couvre le pre-semis des 3 fichiers .ini
  distincts (Engine.ini/Game.ini/ServerSettings.ini - contrairement au .ini unique d'ARK), la
  generation de modlist.txt (mecanisme de mods propre a Conan, pas un argument -mods= comme ARK),
  et la validation reelle de l'en-tete SQLite de game.db.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$script:ConanTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxConanTests_" + [guid]::NewGuid().ToString('N'))

function New-ConanTestConfig {
    param([string]$Name = 'conan-test')
    $dir = Join-Path $script:ConanTestRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [PSCustomObject]@{
        ServerDir     = $dir
        ServerName    = 'Serveur de test'
        AdminPassword = 'admin123'
        RconPassword  = 'rcon456'
        Port          = 7777
        QueryPort     = 27015
        RCONPort      = 25575
        MaxPlayers    = 40
        ExtraArgs     = @()
    }
}

Describe 'GdSJeuxCore - adaptateur ConanExiles (2026-09-11)' {
    # SECURITE CRITIQUE : Save-GdSConfig (sans "For") ecrit TOUJOURS sur le serveur ACTUELLEMENT
    # ACTIF, quel que soit le $cfg passe en parametre (piege deja documente le 2026-09-09, meme
    # patron que GdSJeuxCore.ConfigAdapters.Tests.ps1) - sans ce mock, WriteConfigFields appele
    # ci-dessous avec un $cfg de test factice ecraserait le config.json du VRAI serveur actif sur
    # cette machine. Incident reel survenu le 2026-09-11 : ce mock manquait dans une premiere
    # version de ce fichier, et l'execution des tests a ecrase le config.json reel du profil ARK
    # 'Island' (actif a ce moment), causant une vraie panne de demarrage. Jamais d'appel a
    # WriteConfigFields dans un test sans ce mock.
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Game = 'ConanExiles' })

    Context 'Get-GdSGameAdapterForEntry' {
        It "renvoie bien l'adaptateur ConanExiles avec toutes les cles attendues" {
            $adapter.SteamAppId | Should Be '443030'
            (@($adapter.ProcessNames) -contains 'ConanSandboxServer.exe') | Should Be $true
            (@($adapter.ProcessNames) -contains 'ConanSandboxServer-Win64-Shipping.exe') | Should Be $true
            foreach ($key in @('GetStartCommand','StopGraceful','TestResponsive','GetPlayers','KickPlayer','BanPlayer','GetBanList','UnbanPlayer','SendIngameMessage','GetWorldSaveFiles','TestSaveFileValid','ConfigFields','ReadConfigFields','WriteConfigFields','GetLogPath')) {
                $adapter.ContainsKey($key) | Should Be $true
            }
        }

        It "publie ConanExiles dans la liste des jeux installables" {
            (@(Get-GdSKnownGameNames) -contains 'ConanExiles') | Should Be $true
        }

        It "expose les reglages Conan utiles (XP/drop/poids/sante/endurance) dans Configuration" {
            $keys = @($adapter.ConfigFields | ForEach-Object { $_.Key })

            foreach ($key in @(
                'PlayerXPRateMultiplier', 'HarvestAmountMultiplier', 'PlayerEncumbranceMultiplier',
                'PlayerHealthRegenSpeedScale', 'PlayerStaminaCostMultiplier', 'PlayerStaminaRegenSpeedScale',
                'NPCHealthMultiplier', 'ThrallConversionMultiplier', 'MaxNudity'
            )) {
                ($keys -contains $key) | Should Be $true
            }
        }

        It "ne bloque pas ConanExiles par un ValidateSet fige sur New-GdSServerProfile -Game" {
            $gameParam = (Get-Command New-GdSServerProfile).Parameters['Game']
            $validateSet = @($gameParam.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
            $validateSet.Count | Should Be 0
        }
    }

    Context 'GetStartCommand - pre-semis des 3 fichiers ini distincts' {
        It "ecrit l'exe/les arguments et pre-seme Engine.ini/Game.ini/ServerSettings.ini separement" {
            $cfg = New-ConanTestConfig -Name 'preseed'
            $result = & $adapter.GetStartCommand $cfg

            $result.Exe | Should Be (Join-Path $cfg.ServerDir 'ConanSandboxServer.exe')
            ($result.Arguments -join ' ') | Should Match '-Port=7777'
            ($result.Arguments -join ' ') | Should Match '-QueryPort=27015'
            ($result.Arguments -join ' ') | Should Match '-MaxPlayers=40'

            $engineIni = Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\Engine.ini'
            $gameIni = Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\Game.ini'
            $settingsIni = Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\ServerSettings.ini'
            Test-Path -LiteralPath $engineIni | Should Be $true
            Test-Path -LiteralPath $gameIni | Should Be $true
            Test-Path -LiteralPath $settingsIni | Should Be $true

            (Read-GdSIniKeyValue -Path $engineIni -Key 'ServerName') | Should Be 'Serveur de test'
            (Read-GdSIniKeyValue -Path $gameIni -Key 'MaxPlayers') | Should Be '40'
            (Read-GdSIniKeyValue -Path $gameIni -Key 'RconPassword') | Should Be 'rcon456'
            (Read-GdSIniKeyValue -Path $gameIni -Key 'RconPort') | Should Be '25575'
            (Read-GdSIniKeyValue -Path $settingsIni -Key 'AdminPassword') | Should Be 'admin123'
        }

        It "utilise ConanSandboxServer.exe a la racine quand Steam l'a installe la" {
            $cfg = New-ConanTestConfig -Name 'root-exe'
            $rootExe = Join-Path $cfg.ServerDir 'ConanSandboxServer.exe'
            New-Item -ItemType File -Path $rootExe -Force | Out-Null

            $result = & $adapter.GetStartCommand $cfg

            $result.Exe | Should Be $rootExe
            $result.WorkingDirectory | Should Be $cfg.ServerDir
        }

        It "retombe sur le binaire Shipping si le lanceur racine est absent" {
            $cfg = New-ConanTestConfig -Name 'shipping-exe'
            $shippingDir = Join-Path $cfg.ServerDir 'ConanSandbox\Binaries\Win64'
            New-Item -ItemType Directory -Path $shippingDir -Force | Out-Null
            $shippingExe = Join-Path $shippingDir 'ConanSandboxServer-Win64-Shipping.exe'
            New-Item -ItemType File -Path $shippingExe -Force | Out-Null

            $result = & $adapter.GetStartCommand $cfg

            $result.Exe | Should Be $shippingExe
            $result.WorkingDirectory | Should Be $shippingDir
        }

        It "n'ECRASE PAS une valeur deja presente dans Game.ini (RconPassword manuel)" {
            $cfg = New-ConanTestConfig -Name 'no-overwrite'
            $gameIniDir = Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer'
            New-Item -ItemType Directory -Path $gameIniDir -Force | Out-Null
            $gameIni = Join-Path $gameIniDir 'Game.ini'
            Set-GdSIniKeyValue -Path $gameIni -Section 'RconPlugin' -Key 'RconPort' -Value '99999'

            & $adapter.GetStartCommand $cfg | Out-Null

            (Read-GdSIniKeyValue -Path $gameIni -Key 'RconPort') | Should Be '99999'
        }

        It "refuse QueryPort=Port+1 parce que Conan reserve ce port automatiquement" {
            $cfg = New-ConanTestConfig -Name 'bad-query-port'
            $cfg.Port = 7785
            $cfg.QueryPort = 7786

            { & $adapter.GetStartCommand $cfg } | Should Throw 'QueryPort=7786'
        }

        It "refuse QueryPort identique au RCONPort" {
            $cfg = New-ConanTestConfig -Name 'query-rcon-same-port'
            $cfg.QueryPort = 27034
            $cfg.RCONPort = 27034

            { & $adapter.GetStartCommand $cfg } | Should Throw 'QueryPort et RCONPort'
        }
    }

    Context 'WriteConfigFields - generation de modlist.txt (mecanisme propre a Conan)' {
        It "genere ConanSandbox\Mods\modlist.txt au format *<id>.pak, un par ligne, dans l'ordre" {
            $cfg = New-ConanTestConfig -Name 'modlist'
            $values = @{ WorkshopMods = '935408,939055, 928501 ' }
            & $adapter.WriteConfigFields $cfg $values

            $modListPath = Join-Path $cfg.ServerDir 'ConanSandbox\Mods\modlist.txt'
            Test-Path -LiteralPath $modListPath | Should Be $true
            $lines = @(Get-Content -LiteralPath $modListPath)
            $lines[0] | Should Be '*935408.pak'
            $lines[1] | Should Be '*939055.pak'
            $lines[2] | Should Be '*928501.pak'
        }
    }

    Context 'TestResponsive - sonde sans RCON automatique' {
        It "ne sonde pas Conan avec Invoke-GdSRcon pour eviter le spam RCON help" {
            Mock -CommandName Invoke-GdSRcon -ModuleName GdSJeuxCore -MockWith { throw 'RCON ne doit pas etre appele' }
            $cfg = New-ConanTestConfig -Name 'responsive-no-rcon'

            & $adapter.TestResponsive $cfg | Should Be $false

            Assert-MockCalled -CommandName Invoke-GdSRcon -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }

    Context 'ReadConfigFields / WriteConfigFields - round-trip' {
        It 'ecrit puis relit les memes valeurs (Port/QueryPort/RCONPort/MaxPlayers/mots de passe)' {
            $cfg = New-ConanTestConfig -Name 'roundtrip'
            $values = @{
                ServerName    = 'RoundTrip'
                AdminPassword = 'adminRT'
                RconPassword  = 'rconRT'
                Port          = '7001'
                QueryPort     = '7005'
                RCONPort      = '7003'
                MaxPlayers    = '10'
                PlayerXPRateMultiplier = '2.5'
                HarvestAmountMultiplier = '3'
                PlayerEncumbranceMultiplier = '4'
                PlayerHealthRegenSpeedScale = '1.25'
                PlayerStaminaCostMultiplier = '0.5'
                PlayerStaminaRegenSpeedScale = '2'
                NPCHealthMultiplier = '1.5'
                ThrallConversionMultiplier = '0.25'
                MaxNudity = '2'
                WorkshopMods  = '111,222'
                ExtraArgs     = "-foo`n-bar"
            }
            & $adapter.WriteConfigFields $cfg $values
            $read = & $adapter.ReadConfigFields $cfg

            $read['ServerName'] | Should Be 'RoundTrip'
            $read['Port'] | Should Be '7001'
            $read['QueryPort'] | Should Be '7005'
            $read['RCONPort'] | Should Be '7003'
            $read['MaxPlayers'] | Should Be '10'
            $read['PlayerXPRateMultiplier'] | Should Be '2.5'
            $read['HarvestAmountMultiplier'] | Should Be '3'
            $read['PlayerEncumbranceMultiplier'] | Should Be '4'
            $read['PlayerHealthRegenSpeedScale'] | Should Be '1.25'
            $read['PlayerStaminaCostMultiplier'] | Should Be '0.5'
            $read['PlayerStaminaRegenSpeedScale'] | Should Be '2'
            $read['NPCHealthMultiplier'] | Should Be '1.5'
            $read['ThrallConversionMultiplier'] | Should Be '0.25'
            $read['MaxNudity'] | Should Be '2'
            $read['WorkshopMods'] | Should Be '111,222'
        }

        It "cree ServerSettings.ini au besoin pour les reglages Conan avances" {
            $cfg = New-ConanTestConfig -Name 'advanced-settings-new-ini'
            $settingsIni = Join-Path $cfg.ServerDir 'ConanSandbox\Saved\Config\WindowsServer\ServerSettings.ini'

            & $adapter.WriteConfigFields $cfg @{
                PlayerXPRateMultiplier = '2'
                HarvestAmountMultiplier = '2.75'
                PlayerStaminaRegenSpeedScale = '1.5'
                MaxNudity = '1'
            }

            Test-Path -LiteralPath $settingsIni | Should Be $true
            (Read-GdSIniKeyValue -Path $settingsIni -Key 'PlayerXPRateMultiplier') | Should Be '2'
            (Read-GdSIniKeyValue -Path $settingsIni -Key 'HarvestAmountMultiplier') | Should Be '2.75'
            (Read-GdSIniKeyValue -Path $settingsIni -Key 'PlayerStaminaRegenSpeedScale') | Should Be '1.5'
            (Read-GdSIniKeyValue -Path $settingsIni -Key 'MaxNudity') | Should Be '1'
        }
    }

    Context 'TestSaveFileValid - vrai en-tete magique SQLite' {
        It 'renvoie false pour un fichier absent' {
            & $adapter.TestSaveFileValid (Join-Path $script:ConanTestRoot 'absent.db') | Should Be $false
        }
        It "renvoie false pour un fichier qui n'a pas l'en-tete SQLite" {
            $path = Join-Path $script:ConanTestRoot 'invalide.db'
            [System.IO.File]::WriteAllBytes($path, [System.Text.Encoding]::ASCII.GetBytes('PAS SQLITE DU TOUT'))
            & $adapter.TestSaveFileValid $path | Should Be $false
        }
        It "renvoie true pour un fichier avec le vrai en-tete SQLite" {
            $path = Join-Path $script:ConanTestRoot 'valide.db'
            $bytes = [System.Text.Encoding]::ASCII.GetBytes("SQLite format 3`0") + [byte[]](1..50)
            [System.IO.File]::WriteAllBytes($path, $bytes)
            & $adapter.TestSaveFileValid $path | Should Be $true
        }
    }

    Context 'GetWorldSaveFiles - un seul fichier SQLite, pas un dossier de sauvegardes' {
        It 'pointe vers ConanSandbox\Saved\game.db (contrairement au dossier multi-fichiers ARK/Palworld)' {
            $cfg = New-ConanTestConfig -Name 'worldsave'
            $result = & $adapter.GetWorldSaveFiles $cfg
            $result.SourceDir | Should Be (Join-Path $cfg.ServerDir 'ConanSandbox\Saved')
            $result.MainFiles | Should Be 'game.db'
        }
    }
}
