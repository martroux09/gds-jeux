<#
  Tests Pester - adaptateur Farming Simulator 25 (Phase 4, 3e jeu, 2026-09-05).

  IMPORTANT : contrairement aux adaptateurs Palworld/ARK, celui-ci n'a jamais ete valide contre un
  vrai serveur (aucune installation reelle sur cette machine au moment ou ce fichier est ecrit -
  voir la note en tete de l'adaptateur FarmingSimulator25 dans GdSJeuxCore.psm1). Ces tests
  couvrent uniquement la logique PURE qu'on peut verifier sans serveur reel : construction de la
  ligne de commande, lecture/ecriture XML, et le comportement "echec propre" des capacites
  reellement absentes pour ce jeu (arret distant, kick/ban, message en jeu). Ils ne prouvent PAS
  que le schema XML ou l'URL du Web API correspondent a la realite - a refaire des qu'un vrai
  serveur existe (meme demarche que Palworld/ARK en leur temps).

  Isolation : aucun vrai fichier de jeu, aucun process, aucun reseau reel (Invoke-RestMethod mocke
  dans le Context Web API). Tout sous un dossier temporaire jetable.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:FsTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxFsTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:FsTestRoot -Force | Out-Null

function New-FsCfg {
    param(
        [string]$ServerName = 'FermeTest',
        [int]$WebPort = 8080
    )
    [PSCustomObject]@{
        ServerDir     = (Join-Path $global:FsTestRoot 'install')
        ProfileDir    = (Join-Path $global:FsTestRoot 'profile')
        ServerName    = $ServerName
        SteamUsername = 'compte_test'
        AdminPassword = 'admin_secret'
        GamePassword  = ''
        MapID         = 'MapUS'
        SavegameIndex = 1
        Port          = 10823
        WebPort       = $WebPort
        MaxPlayers    = 8
    }
}

function Invoke-FsAdapter {
    param([Parameter(Mandatory)][string]$Method, [object[]]$Arguments = @())
    $global:FsAdapterMethod = $Method
    $global:FsAdapterArguments = $Arguments
    InModuleScope GdSJeuxCore {
        $adapter = $script:GameAdapters['FarmingSimulator25']
        $callArgs = $global:FsAdapterArguments
        & $adapter[$global:FsAdapterMethod] @callArgs
    }
}

Describe 'GdSJeuxCore - adaptateur FarmingSimulator25 (provisoire, non valide contre un vrai serveur)' {

    Context 'GetStartCommand' {
        It "construit l'exe et les arguments -profile/-server depuis ProfileDir" {
            $cfg = New-FsCfg
            $start = Invoke-FsAdapter -Method 'GetStartCommand' -Arguments @($cfg)

            $start.Exe | Should Be (Join-Path $cfg.ServerDir 'dedicatedServer.exe')
            $start.Arguments | Should Match ([regex]::Escape('-profile'))
            $start.Arguments | Should Match ([regex]::Escape($cfg.ProfileDir))
            $start.Arguments | Should Match ([regex]::Escape('-server'))
            $start.WorkingDirectory | Should Be $cfg.ServerDir
        }

        It "leve une exception explicite si ProfileDir est absent" {
            $cfg = New-FsCfg
            $cfg.PSObject.Properties.Remove('ProfileDir')

            { Invoke-FsAdapter -Method 'GetStartCommand' -Arguments @($cfg) } | Should Throw
        }
    }

    Context 'Capacites reellement absentes pour ce jeu (echec propre, jamais une exception)' {
        It "StopGraceful renvoie false immediatement (aucune API d'arret distant connue)" {
            $cfg = New-FsCfg
            (Invoke-FsAdapter -Method 'StopGraceful' -Arguments @($cfg, 30, 'test')) | Should Be $false
        }

        It "KickPlayer renvoie false (aucun mecanisme distant connu)" {
            $cfg = New-FsCfg
            (Invoke-FsAdapter -Method 'KickPlayer' -Arguments @($cfg, 'joueur1', 'raison')) | Should Be $false
        }

        It "BanPlayer renvoie false (aucun mecanisme distant connu)" {
            $cfg = New-FsCfg
            (Invoke-FsAdapter -Method 'BanPlayer' -Arguments @($cfg, 'joueur1', 'raison')) | Should Be $false
        }

        It "SendIngameMessage ne leve jamais d'exception (no-op)" {
            $cfg = New-FsCfg
            { Invoke-FsAdapter -Method 'SendIngameMessage' -Arguments @($cfg, 'salut') } | Should Not Throw
        }
    }

    Context 'GetWorldSaveFiles' {
        It "pointe vers le dossier savegame<N> sous ProfileDir selon SavegameIndex" {
            $cfg = New-FsCfg
            $cfg.SavegameIndex = 3

            $save = Invoke-FsAdapter -Method 'GetWorldSaveFiles' -Arguments @($cfg)

            $save.SourceDir | Should Be (Join-Path $cfg.ProfileDir 'savegame3')
            ($save.MainFiles -contains 'careerSavegame.xml') | Should Be $true
        }

        It "retombe sur le slot 1 si SavegameIndex n'est pas configure" {
            $cfg = New-FsCfg
            $cfg.PSObject.Properties.Remove('SavegameIndex')

            $save = Invoke-FsAdapter -Method 'GetWorldSaveFiles' -Arguments @($cfg)

            $save.SourceDir | Should Be (Join-Path $cfg.ProfileDir 'savegame1')
        }
    }

    Context 'TestSaveFileValid' {
        It "false si le fichier n'existe pas" {
            (Invoke-FsAdapter -Method 'TestSaveFileValid' -Arguments @((Join-Path $global:FsTestRoot 'inexistant.xml'))) | Should Be $false
        }

        It "true si le fichier existe et n'est pas vide" {
            $f = Join-Path $global:FsTestRoot 'careerSavegame.xml'
            'contenu' | Set-Content -LiteralPath $f -Encoding UTF8
            (Invoke-FsAdapter -Method 'TestSaveFileValid' -Arguments @($f)) | Should Be $true
        }
    }

    Context 'Lecture/ecriture XML (Get-GdSFsXmlValue / Set-GdSFsXmlValue)' {
        It "cree un dedicatedServerConfig.xml minimal si absent, puis relit la valeur ecrite" {
            $global:FsXmlTestPath = Join-Path $global:FsTestRoot ("xml_" + [guid]::NewGuid().ToString('N') + "\dedicatedServerConfig.xml")

            InModuleScope GdSJeuxCore {
                Set-GdSFsXmlValue -Path $global:FsXmlTestPath -Key 'game_name' -Value 'Ma Ferme'
            }

            Test-Path -LiteralPath $global:FsXmlTestPath | Should Be $true
            InModuleScope GdSJeuxCore {
                Get-GdSFsXmlValue -Path $global:FsXmlTestPath -Key 'game_name'
            } | Should Be 'Ma Ferme'
        }

        It "met a jour une valeur existante sans la dupliquer ni toucher les autres elements" {
            $global:FsXmlTestPath = Join-Path $global:FsTestRoot ("xml_" + [guid]::NewGuid().ToString('N') + "\dedicatedServerConfig.xml")
            New-Item -ItemType Directory -Path (Split-Path -Parent $global:FsXmlTestPath) -Force | Out-Null
            '<?xml version="1.0" encoding="utf-8"?><dedicatedServerConfig><game_name>Ancien</game_name><max_players>8</max_players></dedicatedServerConfig>' | Set-Content -LiteralPath $global:FsXmlTestPath -Encoding UTF8

            InModuleScope GdSJeuxCore {
                Set-GdSFsXmlValue -Path $global:FsXmlTestPath -Key 'game_name' -Value 'Nouveau'
            }

            $xml = [xml](Get-Content -LiteralPath $global:FsXmlTestPath -Raw)
            $xml.DocumentElement.SelectSingleNode('game_name').InnerText | Should Be 'Nouveau'
            $xml.DocumentElement.SelectSingleNode('max_players').InnerText | Should Be '8'
        }

        It "Get-GdSFsXmlValue renvoie null (pas une exception) si le fichier n'existe pas" {
            InModuleScope GdSJeuxCore {
                Get-GdSFsXmlValue -Path 'X:\chemin\inexistant\dedicatedServerConfig.xml' -Key 'game_name'
            } | Should Be $null
        }
    }

    Context 'ReadConfigFields / WriteConfigFields' {
        It "round-trip : ecrit dans config.json puis relit les memes valeurs" {
            $cfg = New-FsCfg
            Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

            Invoke-FsAdapter -Method 'WriteConfigFields' -Arguments @($cfg, @{ ServerName = 'Renomme'; MaxPlayers = '12' }) | Out-Null
            $values = Invoke-FsAdapter -Method 'ReadConfigFields' -Arguments @($cfg)

            $cfg.ServerName | Should Be 'Renomme'
            $cfg.MaxPlayers | Should Be 12
            $values['ServerName'] | Should Be 'Renomme'
        }

        It "mirroir le champ dans dedicatedServerConfig.xml si le fichier existe deja" {
            $cfg = New-FsCfg
            Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
            $xmlPath = Join-Path $cfg.ProfileDir 'dedicated_server\dedicatedServerConfig.xml'
            New-Item -ItemType Directory -Path (Split-Path -Parent $xmlPath) -Force | Out-Null
            '<?xml version="1.0" encoding="utf-8"?><dedicatedServerConfig><game_name>Ancien</game_name></dedicatedServerConfig>' | Set-Content -LiteralPath $xmlPath -Encoding UTF8

            Invoke-FsAdapter -Method 'WriteConfigFields' -Arguments @($cfg, @{ ServerName = 'MirroirOK' }) | Out-Null

            $xml = [xml](Get-Content -LiteralPath $xmlPath -Raw)
            $xml.DocumentElement.SelectSingleNode('game_name').InnerText | Should Be 'MirroirOK'
        }
    }

    Context 'TestResponsive / GetPlayers - jamais d exception si le Web API est injoignable' {
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { throw 'connexion refusee (aucun vrai serveur)' }

        It "TestResponsive renvoie false sans planter" {
            $cfg = New-FsCfg
            (Invoke-FsAdapter -Method 'TestResponsive' -Arguments @($cfg)) | Should Be $false
        }

        It "GetPlayers renvoie un tableau vide sans planter" {
            $cfg = New-FsCfg
            @(Invoke-FsAdapter -Method 'GetPlayers' -Arguments @($cfg)).Count | Should Be 0
        }

        It "TestResponsive renvoie false si WebPort n'est pas configure (avant meme d'appeler le reseau)" {
            $cfg = New-FsCfg
            $cfg.PSObject.Properties.Remove('WebPort')
            (Invoke-FsAdapter -Method 'TestResponsive' -Arguments @($cfg)) | Should Be $false
            Assert-MockCalled -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }

    Context 'Installation SteamCMD avec licence Steam (jamais de mot de passe stocke)' {
        It "construit un login Steam nomme pour FS25 et garde anonymous pour les jeux qui n'ont pas SteamUsername" {
            Get-GdSSteamLoginArgument -Cfg ([PSCustomObject]@{ SteamUsername = 'compte_test.fs25' }) | Should Be '+login "compte_test.fs25"'
            Get-GdSSteamLoginArgument -Cfg ([PSCustomObject]@{}) | Should Be '+login anonymous'
        }

        It "refuse un nom Steam dangereux avant de construire la ligne SteamCMD" {
            { Get-GdSSteamLoginArgument -Cfg ([PSCustomObject]@{ SteamUsername = 'compte";+quit' }) } | Should Throw
        }

        It "Start-GdSServerUpdateFor utilise le compte FS25 et une fenetre interactive, sans redirection de log" {
            $root = Join-Path $global:FsTestRoot ("install_" + [guid]::NewGuid().ToString('N'))
            $profile = Join-Path $global:FsTestRoot ("profile_" + [guid]::NewGuid().ToString('N'))
            $steam = Join-Path $global:FsTestRoot 'steamcmd.exe'
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            New-Item -ItemType Directory -Path $profile -Force | Out-Null
            'fake' | Set-Content -LiteralPath $steam -Encoding UTF8

            $configPath = Join-Path $global:FsTestRoot 'fs_update_config.json'
            [PSCustomObject]@{
                ServerDir     = $root
                ProfileDir    = $profile
                SteamCmdPath  = $steam
                SteamUsername = 'compte_test'
                Port          = 10823
                WebPort       = 8080
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

            $registryPath = Join-Path $global:FsTestRoot 'fs_update_servers.json'
            [PSCustomObject]@{
                ActiveServer = 'FsInstall'
                Servers      = @([PSCustomObject]@{
                    Name       = 'FsInstall'
                    ConfigPath = $configPath
                    IsDefault  = $false
                    Game       = 'FarmingSimulator25'
                })
            } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $registryPath -Encoding UTF8

            $global:FsRegistryPath = $registryPath
            $global:FsStartProcessArgs = $null
            Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { @() }
            Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith {
                $global:FsStartProcessArgs = [PSCustomObject]@{
                    FilePath               = $FilePath
                    ArgumentList           = $ArgumentList
                    WorkingDirectory       = $WorkingDirectory
                    WindowStyle            = [string]$WindowStyle
                    HasRedirectStdoutParam = $PSBoundParameters.ContainsKey('RedirectStandardOutput')
                }
                [PSCustomObject]@{ Id = 4242; HasExited = $false }
            }

            InModuleScope GdSJeuxCore {
                $script:ServersRegistryPath = $global:FsRegistryPath
                $script:ActiveServerName = $null
                $script:ActiveServerNameIsPinned = $false
            }

            Start-GdSServerUpdateFor -ServerName 'FsInstall' -Validate | Out-Null

            $global:FsStartProcessArgs.FilePath | Should Be $steam
            $global:FsStartProcessArgs.ArgumentList | Should Match ([regex]::Escape('+login "compte_test"'))
            $global:FsStartProcessArgs.ArgumentList | Should Not Match 'anonymous'
            $global:FsStartProcessArgs.ArgumentList | Should Match '2300320'
            $global:FsStartProcessArgs.WindowStyle | Should Be 'Normal'
            $global:FsStartProcessArgs.HasRedirectStdoutParam | Should Be $false
        }
    }
}

Remove-Item -LiteralPath $global:FsTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name FsTestRoot, FsAdapterMethod, FsAdapterArguments, FsXmlTestPath, FsRegistryPath, FsStartProcessArgs -Scope Global -ErrorAction SilentlyContinue
