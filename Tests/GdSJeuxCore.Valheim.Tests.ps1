<#
  Tests Pester pour l'adaptateur Valheim (2026-12-27) - meme convention que les autres suites
  d'adaptateur : de VRAIS fichiers dans un dossier temporaire jetable, aucun vrai serveur ni
  servers.json touche. Le vrai telechargement/demarrage/arret est fait a part par
  tools\Test-GdSValheimEssai.ps1 (workflow "Essai Valheim").
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$script:ValheimTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxValheimTests_" + [guid]::NewGuid().ToString('N'))

function New-ValheimTestConfig {
    param([string]$Name = 'valheim-test')
    $dir = Join-Path $script:ValheimTestRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [PSCustomObject]@{
        ServerDir      = $dir
        ServerName     = 'Serveur de test'
        WorldName      = 'Monde1'
        ServerPassword = 'viking123'
        Public         = $true
        Crossplay      = $false
        Port           = 2456
        Preset         = 'Normal'
        SaveInterval   = 1800
        Backups        = 4
        ExtraArgs      = @()
    }
}

Describe 'GdSJeuxCore - adaptateur Valheim (2026-12-27)' {
    # Meme garde-fou que les autres suites : Save-GdSConfig ecrit sur le serveur ACTIF, jamais
    # d'appel a WriteConfigFields dans un test sans ce mock.
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Game = 'Valheim' })

    Context 'Adaptateur' {
        It "a l'App ID du serveur dedie, son processus et toutes les cles attendues" {
            $adapter.SteamAppId | Should Be '896660'
            (@($adapter.ProcessNames) -contains 'valheim_server.exe') | Should Be $true
            foreach ($key in @('GetStartCommand','StopGraceful','TestResponsive','GetPlayers','GetPlayerCount','KickPlayer','BanPlayer','GetBanList','UnbanPlayer','SendIngameMessage','ReadConfigValue','GetWorldSaveFiles','TestSaveFileValid','ConfigFields','ReadConfigFields','WriteConfigFields','GetLogPath')) {
                $adapter.ContainsKey($key) | Should Be $true
            }
        }

        It "publie Valheim dans la liste des jeux installables, en dernier" {
            $games = @(Get-GdSKnownGameNames)
            ($games -contains 'Valheim') | Should Be $true
            $games[-1] | Should Be 'Valheim'
        }
    }

    Context 'GetStartCommand' {
        It "construit la ligne officielle (nom, port, monde, mot de passe, public, savedir, journal)" {
            $cfg = New-ValheimTestConfig -Name 'start'
            $result = & $adapter.GetStartCommand $cfg
            $line = $result.Arguments -join ' '

            $result.Exe | Should Be (Join-Path $cfg.ServerDir 'valheim_server.exe')
            $result.WorkingDirectory | Should Be $cfg.ServerDir
            $line | Should Match '^-nographics -batchmode '
            $line.Contains('-name "Serveur de test"') | Should Be $true
            $line.Contains('-port 2456') | Should Be $true
            $line.Contains('-world "Monde1"') | Should Be $true
            $line.Contains('-password "viking123"') | Should Be $true
            $line.Contains('-public 1') | Should Be $true
            $line.Contains("-savedir `"$(Join-Path $cfg.ServerDir 'saves')`"") | Should Be $true
            $line.Contains("-logFile `"$(Join-Path $cfg.ServerDir 'valheim_server.log')`"") | Should Be $true
            $line.Contains('-crossplay') | Should Be $false
            $line.Contains('-preset') | Should Be $false
        }

        It "cree le dossier des mondes et steam_appid.txt (892970) sans l'ecraser" {
            $cfg = New-ValheimTestConfig -Name 'appid'
            & $adapter.GetStartCommand $cfg | Out-Null
            Test-Path -LiteralPath (Join-Path $cfg.ServerDir 'saves') | Should Be $true
            (Get-Content -LiteralPath (Join-Path $cfg.ServerDir 'steam_appid.txt') -Raw).Trim() | Should Be '892970'

            Set-Content -LiteralPath (Join-Path $cfg.ServerDir 'steam_appid.txt') -Value 'manuel'
            & $adapter.GetStartCommand $cfg | Out-Null
            (Get-Content -LiteralPath (Join-Path $cfg.ServerDir 'steam_appid.txt') -Raw).Trim() | Should Be 'manuel'
        }

        It "ajoute -public 0, -crossplay, -preset et les arguments supplementaires" {
            $cfg = New-ValheimTestConfig -Name 'options'
            $cfg.Public = $false
            $cfg.Crossplay = $true
            $cfg.Preset = 'Hard'
            $cfg.ExtraArgs = @('-modifier raids none')
            $line = (& $adapter.GetStartCommand $cfg).Arguments -join ' '
            $line.Contains('-public 0') | Should Be $true
            $line.Contains('-crossplay') | Should Be $true
            $line.Contains('-preset Hard') | Should Be $true
            $line.EndsWith('-modifier raids none') | Should Be $true
        }

        It "refuse un mot de passe de moins de 5 caracteres" {
            $cfg = New-ValheimTestConfig -Name 'short-pass'
            $cfg.ServerPassword = 'abc'
            { & $adapter.GetStartCommand $cfg } | Should Throw 'au moins 5 caracteres'
        }

        It "refuse un mot de passe qui fait partie du nom du serveur" {
            $cfg = New-ValheimTestConfig -Name 'pass-in-name'
            $cfg.ServerName = 'Les Vikings du Nord'
            $cfg.ServerPassword = 'vikings'
            { & $adapter.GetStartCommand $cfg } | Should Throw 'partie du nom du serveur'
        }

        It "refuse des guillemets, un nom de monde invalide et un port hors limites" {
            $cfg = New-ValheimTestConfig -Name 'bad-values'
            $cfg.ServerName = 'Mon "serveur"'
            { & $adapter.GetStartCommand $cfg } | Should Throw 'guillemets'
            $cfg = New-ValheimTestConfig -Name 'bad-world'
            $cfg.WorldName = '..\autre'
            { & $adapter.GetStartCommand $cfg } | Should Throw 'nom du monde'
            $cfg = New-ValheimTestConfig -Name 'bad-port'
            $cfg.Port = 65535
            { & $adapter.GetStartCommand $cfg } | Should Throw 'port de jeu invalide'
        }
    }

    Context 'Configuration' {
        It "relit les reglages avec les cases a cocher en True/False" {
            $cfg = New-ValheimTestConfig -Name 'read'
            $values = & $adapter.ReadConfigFields $cfg
            $values['WorldName'] | Should Be 'Monde1'
            $values['Public'] | Should Be 'True'
            $values['Crossplay'] | Should Be 'False'
            $values['Port'] | Should Be '2456'
        }

        It "ecrit les reglages (nombres, cases, arguments) et refuse une valeur invalide" {
            $cfg = New-ValheimTestConfig -Name 'write'
            & $adapter.WriteConfigFields $cfg @{ Port = '2466'; Public = 'False'; Crossplay = 'True'; SaveInterval = '600'; ExtraArgs = "-modifier raids none`n`n-instanceid 2" }
            $cfg.Port | Should Be 2466
            $cfg.Public | Should Be $false
            $cfg.Crossplay | Should Be $true
            $cfg.SaveInterval | Should Be 600
            @($cfg.ExtraArgs).Count | Should Be 2
            { & $adapter.WriteConfigFields $cfg @{ ServerPassword = '1234' } } | Should Throw 'au moins 5 caracteres'
        }

        It "chaque reglage de l'onglet Configuration est lu et ecrit" {
            $cfg = New-ValheimTestConfig -Name 'fields'
            $keys = @($adapter.ConfigFields | ForEach-Object { $_.Key })
            $read = & $adapter.ReadConfigFields $cfg
            foreach ($key in $keys) { $read.ContainsKey($key) | Should Be $true }
        }
    }

    Context 'Sauvegardes et listes' {
        It "decrit le dossier du monde Valheim 1.0 (_main.N.db2/.fwl2, N le plus recent)" {
            $cfg = New-ValheimTestConfig -Name 'save-files'
            $worldDir = Join-Path (Join-Path (Join-Path $cfg.ServerDir 'saves') 'worlds_local') 'Monde1'
            New-Item -ItemType Directory -Path $worldDir -Force | Out-Null
            foreach ($n in @('_main.2.db2', '_main.2.fwl2', '_main.10.db2', '_main.10.fwl2', '_main.10.ok', '00_00__0_1.chunk')) {
                Set-Content -LiteralPath (Join-Path $worldDir $n) -Value 'x'
            }
            $save = & $adapter.GetWorldSaveFiles $cfg
            $save.SourceDir | Should Be $worldDir
            ($save.MainFiles -join ',') | Should Be '_main.10.db2,_main.10.fwl2'
            $save.PlayerFilesDir | Should Be $worldDir
            ($save.PlayerFilesFilter -join ',') | Should Be '_main.*,*.chunk'
            $save.PlayerFilesFlat | Should Be $true
        }

        It "une sauvegarde ouverte donne SON numero, pas celui du monde actuel" {
            $cfg = New-ValheimTestConfig -Name 'save-backup'
            $backupDir = Join-Path $cfg.ServerDir 'backup-ouverte'
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $backupDir '_main.3.db2') -Value 'x'
            $current = & $adapter.GetWorldSaveFiles $cfg
            $resolved = Resolve-GdSBackupSaveFiles -Adapter $adapter -Config $cfg -Save $current -BackupFolder $backupDir
            ($resolved.MainFiles -join ',') | Should Be '_main.3.db2,_main.3.fwl2'
            $other = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Game = 'Rust' })
            $same = [PSCustomObject]@{ MainFiles = @('a.sav') }
            (Resolve-GdSBackupSaveFiles -Adapter $other -Config $cfg -Save $same -BackupFolder $backupDir).MainFiles | Should Be 'a.sav'
        }

        It "garde l'ancien format (<Monde>.db + .fwl) s'il est la" {
            $cfg = New-ValheimTestConfig -Name 'save-legacy'
            $worlds = Join-Path (Join-Path $cfg.ServerDir 'saves') 'worlds_local'
            New-Item -ItemType Directory -Path $worlds -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $worlds 'Monde1.db') -Value 'x'
            $save = & $adapter.GetWorldSaveFiles $cfg
            $save.SourceDir | Should Be $worlds
            ($save.MainFiles -join ',') | Should Be 'Monde1.db,Monde1.fwl'
        }

        It "un fichier de monde vide est refuse, un fichier non vide accepte" {
            $cfg = New-ValheimTestConfig -Name 'valid'
            $empty = Join-Path $cfg.ServerDir 'vide.db'
            New-Item -ItemType File -Path $empty -Force | Out-Null
            & $adapter.TestSaveFileValid $empty | Should Be $false
            Set-Content -LiteralPath $empty -Value 'donnees'
            & $adapter.TestSaveFileValid $empty | Should Be $true
        }

        It "bannit et debannit dans bannedlist.txt, sans doublon ni BOM" {
            $cfg = New-ValheimTestConfig -Name 'bans'
            & $adapter.BanPlayer $cfg '76561198000000001' '' | Should Be $true
            & $adapter.BanPlayer $cfg 'Steam_76561198000000002' '' | Should Be $true
            & $adapter.BanPlayer $cfg '76561198000000001' '' | Should Be $true
            $path = Join-Path (Join-Path $cfg.ServerDir 'saves') 'bannedlist.txt'
            $bytes = [System.IO.File]::ReadAllBytes($path)
            $bytes[0] | Should Be ([byte][char]'7')
            @(& $adapter.GetBanList $cfg).Count | Should Be 2
            & $adapter.UnbanPlayer $cfg '76561198000000001' | Should Be $true
            $left = @(& $adapter.GetBanList $cfg)
            $left.Count | Should Be 1
            $left[0].PlayerId | Should Be 'Steam_76561198000000002'
            & $adapter.BanPlayer $cfg 'pas bon;' '' | Should Be $false
        }

        It "ne pretend pas pouvoir exclure un joueur a distance" {
            $cfg = New-ValheimTestConfig -Name 'kick'
            & $adapter.KickPlayer $cfg '76561198000000001' '' | Should Be $false
        }
    }

    Context 'Requete Steam (A2S_INFO)' {
        It "lit le nombre de joueurs et le maximum d'une reponse A2S_INFO" {
            $bytes = [byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x49, 0x11) + [System.Text.Encoding]::UTF8.GetBytes("Serveur`0Monde1`0valheim`0Valheim`0") + [byte[]](0, 0, 3, 10, 0)
            $info = ConvertFrom-GdSA2SInfoPacket -Bytes $bytes
            $info.Name | Should Be 'Serveur'
            $info.Players | Should Be 3
            $info.MaxPlayers | Should Be 10
        }

        It "refuse une reponse tronquee ou d'un autre type" {
            ConvertFrom-GdSA2SInfoPacket -Bytes ([byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x41, 1, 2, 3, 4)) | Should Be $null
            ConvertFrom-GdSA2SInfoPacket -Bytes ([byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x49, 0x11, 65)) | Should Be $null
        }

        It "recense le port de jeu ET le port suivant pour les conflits" {
            Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ Servers = @([PSCustomObject]@{ Name = 'V1'; Game = 'Valheim'; ConfigPath = 'servers\V1\config.json' }) }
            }
            Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = 'C:\V1'; Port = 2456 }; Entry = $null }
            }
            $all = Get-GdSAllKnownPorts
            $ports = @($all | Where-Object { $_.Profile -eq 'V1' })
            ($ports | ForEach-Object { "$($_.Field)=$($_.ConfigValue)/$($_.Protocol)" }) -join ',' | Should Be 'Port=2456/UDP,QueryPort=2457/UDP'
        }
    }

    Context 'Traductions' {
        It "chaque reglage Valheim a sa traduction anglaise" {
            $root = Join-Path $PSScriptRoot '..'
            Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
            try {
                foreach ($f in @($adapter.ConfigFields)) {
                    foreach ($t in @([string]$f.Label, [string]$f.Description)) {
                        (Get-GdST $t) -ceq $t | Should Be $false
                    }
                }
                Get-GdST 'Monde' | Should Be 'World'
            } finally {
                Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
            }
        }
    }
}

if (Test-Path -LiteralPath $script:ValheimTestRoot) { Remove-Item -LiteralPath $script:ValheimTestRoot -Recurse -Force -ErrorAction SilentlyContinue }
