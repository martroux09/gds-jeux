<#
  Tests Pester pour Watch-PalDamageExploits (GdSJeuxCore.psm1) - fonction appelee par la tache
  planifiee Windows "PalworldManager-DamageWatch" qui lit le journal PalDefender et applique une
  escalade REELLE par joueur : 1re offense = avertissement, 2e = exclusion (kick API), 3e =
  bannissement temporaire (ban API). Jamais testee jusqu'ici (voir audit Phase 3, ROADMAP.md,
  2026-08-31) alors qu'elle peut bannir un vrai joueur en production - c'est le risque que ces
  tests couvrent.

  Meme convention Pester 3.4 que Tests\GdSJeuxCore.For.Tests.ps1 (Mock -ModuleName sans fermeture
  sur les variables locales, donc tout passe par $global:GdSTest_*).

  Isolation : Get-GdSServersRegistry, Get-GdSServerDataPath, Invoke-PalApi, Get-PalBanList,
  Send-GdSIngameAnnounce, Send-GdSDiscordMessage et Save-GdSServersRegistry sont tous mockes - aucun
  vrai appel REST/kick/ban, aucun fichier d'etat du VRAI projet. Le journal PalDefender est un VRAI
  fichier texte dans un dossier temporaire jetable (meme esprit que les autres suites : ne mocker
  que les frontieres OS/reseau, garder le vrai code de lecture/offset/regex sous test).

  PIEGE REEL TROUVE EN ECRIVANT CES TESTS (voir Tests\GdSJeuxCore.AntiCrash.Tests.ps1 pour le detail
  complet) : Get-GdSActiveServerName met le nom du serveur actif en cache pour tout le processus ;
  changer juste $global:GdSTest_Registry entre deux It sans re-epingler explicitement declenche le
  garde-fou de fallback de Get-GdSActiveServerEntry, qui APPELLE POUR DE VRAI Save-GdSServersRegistry
  (chemin fige sur le vrai servers.json, independant du mock de lecture) - a REELLEMENT ecrase le
  servers.json du projet la premiere fois. Corrige par deux filets : Save-GdSServersRegistry mockee
  ET chaque It appelle Set-GdSActiveServerInProcess pour epingler son profil, exactement comme le
  fait Invoke-DamageWatch.ps1 en production.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:GdSTest_Root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPesterDamageWatch_" + [guid]::NewGuid().ToString('N'))
$global:GdSTest_StateDir = Join-Path $global:GdSTest_Root 'state'
New-Item -ItemType Directory -Path $global:GdSTest_Root -Force | Out-Null
New-Item -ItemType Directory -Path $global:GdSTest_StateDir -Force | Out-Null

function New-TestConfigFile {
    param(
        [Parameter(Mandatory)][string]$Name,
        [hashtable]$Fields = @{}
    )
    $dir = Join-Path $global:GdSTest_Root $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'config.json'
    $defaults = @{ ServerDir = (Join-Path $dir 'install'); SteamCmdPath = (Join-Path $global:GdSTest_Root 'fake_steamcmd.exe') }
    foreach ($k in $Fields.Keys) { $defaults[$k] = $Fields[$k] }
    ($defaults | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $path -Encoding UTF8
    New-Item -ItemType Directory -Path $defaults.ServerDir -Force | Out-Null
    $path
}

function New-TestRegistryEntry {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Game = 'Palworld',
        [hashtable]$ConfigFields = @{}
    )
    $configPath = New-TestConfigFile -Name $Name -Fields $ConfigFields
    [PSCustomObject]@{ Name = $Name; ConfigPath = $configPath; IsDefault = $false; Game = $Game }
}

function Set-TestRegistry {
    param([array]$Servers = @(), [string]$ActiveServer = 'Placeholder')
    $global:GdSTest_Registry = [PSCustomObject]@{ Servers = @($Servers); ActiveServer = $ActiveServer }
}

function New-TestDamageLine {
    param(
        [Parameter(Mandatory)][string]$PlayerName,
        [Parameter(Mandatory)][string]$UserId,
        [int]$Damage = 500,
        [string]$ThresholdName = 'pvpMaxToBuildingDamage',
        [int]$Limit = 100
    )
    "'$PlayerName' (UserId=$UserId, IP=1.2.3.4) have tried to deal more damage ($Damage) than $ThresholdName threshold ($Limit)`r`n"
}

function New-TestDamageLogFile {
    <# Cree le journal PalDefender initial (contenu optionnel) et renvoie son chemin absolu. #>
    param([Parameter(Mandatory)][string]$ServerDir, [string]$InitialContent = '')
    $dir = Join-Path $ServerDir 'Pal\Binaries\Win64\PalDefender\Logs'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'session1.log'
    Set-Content -LiteralPath $path -Value $InitialContent -Encoding UTF8 -NoNewline
    $path
}

function Add-TestLogContent {
    param([Parameter(Mandatory)][string]$LogPath, [Parameter(Mandatory)][string]$Content)
    Add-Content -LiteralPath $LogPath -Value $Content -Encoding UTF8 -NoNewline
}

function Set-TestDamageWatchState {
    <# Pre-seme directement damagewatch_state.json - evite d'attendre de vrais delais de cooldown
       pour simuler une 2e/3e offense ou une expiration de ban. #>
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [Parameter(Mandatory)][int64]$Offset,
        [hashtable]$Players = @{}
    )
    $path = Join-Path $global:GdSTest_StateDir 'damagewatch_state.json'
    [PSCustomObject]@{ LogPath = $LogPath; Offset = $Offset; Players = $Players } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-TestDamageWatchState {
    $path = Join-Path $global:GdSTest_StateDir 'damagewatch_state.json'
    if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } else { $null }
}

Describe 'GdSJeuxCore - Watch-PalDamageExploits (audit Phase 3, 2026-08-31)' {

    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Registry }
    Mock -CommandName Get-GdSServerDataPath -ModuleName GdSJeuxCore -MockWith {
        param($FileName)
        Join-Path $global:GdSTest_StateDir $FileName
    }
    Mock -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ ok = $true } }
    Mock -CommandName Get-PalBanList -ModuleName GdSJeuxCore -MockWith { @() }
    Mock -CommandName Save-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { }

    BeforeEach {
        InModuleScope GdSJeuxCore {
            $script:ActiveServerName = $null
            $script:ActiveServerNameIsPinned = $false
        }
        Remove-Item -LiteralPath (Join-Path $global:GdSTest_StateDir 'damagewatch_state.json') -ErrorAction SilentlyContinue
    }

    Context '1re offense' {
        It "avertit dans le jeu et sur Discord, sans aucune action API" {
            $serverDir = Join-Path $global:GdSTest_Root 'Avert\install'
            $entry = New-TestRegistryEntry -Name 'Avert' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 10; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Avert'
            Set-GdSActiveServerInProcess -Name 'Avert'
            $logPath = New-TestDamageLogFile -ServerDir $serverDir -InitialContent (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1')

            $count = Watch-PalDamageExploits

            $count | Should Be 1
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Avertissement*1/3*' }
            Assert-MockCalled -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            (Get-TestDamageWatchState).Players.U1.Offenses | Should Be 1
        }
    }

    Context '2e offense (hors cooldown)' {
        It 'exclut le joueur (kick) au lieu de le rebannir' {
            $serverDir = Join-Path $global:GdSTest_Root 'Kick\install'
            $entry = New-TestRegistryEntry -Name 'Kick' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 10; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Kick'
            Set-GdSActiveServerInProcess -Name 'Kick'
            $logPath = New-TestDamageLogFile -ServerDir $serverDir
            $offset = (Get-Item -LiteralPath $logPath).Length
            Set-TestDamageWatchState -LogPath $logPath -Offset $offset -Players @{
                U1 = @{ Offenses = 1; LastOffenseTime = (Get-Date).AddMinutes(-10).ToString('o'); BanUntil = $null; BanPlayerId = $null }
            }
            Add-TestLogContent -LogPath $logPath -Content (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1')

            $count = Watch-PalDamageExploits

            $count | Should Be 1
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Endpoint -eq 'kick' -and $Body.userid -eq 'U1' }
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Exclusion*2/3*' }
            (Get-TestDamageWatchState).Players.U1.Offenses | Should Be 2
        }
    }

    Context '3e offense (hors cooldown)' {
        It 'bannit temporairement, retrouve le PlayerId via Get-PalBanList et remet le compteur a 0' {
            $serverDir = Join-Path $global:GdSTest_Root 'Ban\install'
            $entry = New-TestRegistryEntry -Name 'Ban' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 10; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Ban'
            Set-GdSActiveServerInProcess -Name 'Ban'
            $logPath = New-TestDamageLogFile -ServerDir $serverDir
            $offset = (Get-Item -LiteralPath $logPath).Length
            Set-TestDamageWatchState -LogPath $logPath -Offset $offset -Players @{
                U1 = @{ Offenses = 2; LastOffenseTime = (Get-Date).AddMinutes(-10).ToString('o'); BanUntil = $null; BanPlayerId = $null }
            }
            Add-TestLogContent -LogPath $logPath -Content (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1')
            Mock -CommandName Get-PalBanList -ModuleName GdSJeuxCore -MockWith { @([PSCustomObject]@{ Name = 'U1'; PlayerId = 'hexid123' }) }

            $count = Watch-PalDamageExploits

            $count | Should Be 1
            Assert-MockCalled -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Endpoint -eq 'ban' -and $Body.userid -eq 'U1' }
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Bannissement temporaire*' }
            $state = Get-TestDamageWatchState
            $state.Players.U1.Offenses | Should Be 0
            $state.Players.U1.BanPlayerId | Should Be 'hexid123'
            $state.Players.U1.BanUntil | Should Not BeNullOrEmpty
        }
    }

    Context 'Rafale dans la fenetre de cooldown' {
        It "ne compte qu'une seule offense pour 2 lignes rapprochees du meme joueur" {
            $serverDir = Join-Path $global:GdSTest_Root 'Cooldown\install'
            $entry = New-TestRegistryEntry -Name 'Cooldown' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 30; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Cooldown'
            Set-GdSActiveServerInProcess -Name 'Cooldown'
            $content = (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1') + (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1')
            $logPath = New-TestDamageLogFile -ServerDir $serverDir -InitialContent $content

            $count = Watch-PalDamageExploits

            $count | Should Be 1
            (Get-TestDamageWatchState).Players.U1.Offenses | Should Be 1
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }

    Context 'Expiration d un bannissement temporaire' {
        It 'debannit via API et nettoie le compteur, meme sans nouveau contenu dans le journal' {
            $serverDir = Join-Path $global:GdSTest_Root 'Unban\install'
            $entry = New-TestRegistryEntry -Name 'Unban' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 10; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Unban'
            Set-GdSActiveServerInProcess -Name 'Unban'
            $logPath = New-TestDamageLogFile -ServerDir $serverDir
            $offset = (Get-Item -LiteralPath $logPath).Length
            Set-TestDamageWatchState -LogPath $logPath -Offset $offset -Players @{
                U1 = @{ Offenses = 0; LastOffenseTime = (Get-Date).AddHours(-1).ToString('o'); BanUntil = (Get-Date).AddMinutes(-1).ToString('o'); BanPlayerId = 'hexid123' }
            }

            $count = Watch-PalDamageExploits

            Assert-MockCalled -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Endpoint -eq 'unban' -and $Body.userid -eq 'hexid123' }
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*in du bannissement*' }
            $state = Get-TestDamageWatchState
            $state.Players.U1.BanUntil | Should BeNullOrEmpty
            $state.Players.U1.BanPlayerId | Should BeNullOrEmpty
        }
    }

    Context 'Aucun nouveau contenu' {
        It "ne fait rien si le journal n'a pas grandi depuis le dernier passage" {
            $serverDir = Join-Path $global:GdSTest_Root 'RAS\install'
            $entry = New-TestRegistryEntry -Name 'RAS' -ConfigFields @{ ServerDir = $serverDir; DamageWatch = @{ CooldownSeconds = 10; TempBanMinutes = 15 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'RAS'
            Set-GdSActiveServerInProcess -Name 'RAS'
            $logPath = New-TestDamageLogFile -ServerDir $serverDir -InitialContent (New-TestDamageLine -PlayerName 'Joueur1' -UserId 'U1')
            $offset = (Get-Item -LiteralPath $logPath).Length
            Set-TestDamageWatchState -LogPath $logPath -Offset $offset -Players @{}

            $count = Watch-PalDamageExploits

            $count | Should Be 0
            Assert-MockCalled -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }
}

Remove-Item -LiteralPath $global:GdSTest_Root -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name GdSTest_Root, GdSTest_StateDir, GdSTest_Registry -Scope Global -ErrorAction SilentlyContinue
