<#
  Tests Pester - Phase 4 : parcours de gestion ARK Ascended en sandbox.

  Objectif : prouver qu'un profil ARK jetable peut passer les actions attendues d'un gestionnaire
  serveur sans toucher aux vrais ARK du host : demarrage, statut/ready, RCON admin, backup,
  integrite, restauration et mise a jour SteamCMD.

  Le test utilise de vrais fichiers temporaires et le vrai adaptateur ArkAscended. Les frontieres
  dangereuses sont mockees : processus Windows, services, RCON reseau et SteamCMD.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function Initialize-ArkLifecycleCase {
    param([Parameter(Mandatory)][string]$Root)

    $serverDir = Join-Path $Root 'ark-server'
    $binDir = Join-Path $serverDir 'ShooterGame\Binaries\Win64'
    $iniDir = Join-Path $serverDir 'ShooterGame\Saved\Config\WindowsServer'
    $saveDir = Join-Path $serverDir 'ShooterGame\Saved\SavedArks\TheIsland_WP'
    $logDir = Join-Path $serverDir 'ShooterGame\Saved\Logs'
    $backupDir = Join-Path $Root 'backups'

    foreach ($dir in @($binDir, $iniDir, $saveDir, $logDir, $backupDir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $exe = Join-Path $binDir 'ArkAscendedServer.exe'
    $steam = Join-Path $Root 'steamcmd.exe'
    New-Item -ItemType File -Path $exe -Force | Out-Null
    New-Item -ItemType File -Path $steam -Force | Out-Null

    'ARK_WORLD_BEFORE' | Set-Content -LiteralPath (Join-Path $saveDir 'TheIsland_WP.ark') -Encoding UTF8
    'PROFILE_BEFORE' | Set-Content -LiteralPath (Join-Path $saveDir '11111111111111111.arkprofile') -Encoding UTF8
    'TRIBE_BEFORE' | Set-Content -LiteralPath (Join-Path $saveDir '22222222222222222.arktribe') -Encoding UTF8
    'TRIBUTE_BEFORE' | Set-Content -LiteralPath (Join-Path $saveDir '33333333333333333.arktributetribe') -Encoding UTF8

    $cfgPath = Join-Path $Root 'config.json'
    $cfg = [PSCustomObject]@{
        Sandbox                = $true
        ServerDir              = $serverDir
        SteamCmdPath           = $steam
        MapName                = 'TheIsland_WP'
        SessionName            = 'GdS ARK Sandbox'
        AdminPassword          = 'ark_lifecycle_test_pw'
        Culture                = 'fr'
        Port                   = 47777
        QueryPort              = 47015
        RCONPort               = 47020
        MaxPlayers             = 10
        ClusterId              = 'GdSArkLifecycle'
        ClusterDirOverride     = ''
        Mods                   = @('111', '222')
        ExtraArgs              = @('-NoBattlEye')
        BackupDir              = $backupDir
        Backup7Zip             = [PSCustomObject]@{ Enabled = $false; SevenZipPath = $null }
        Announcements          = [PSCustomObject]@{ AnnounceBackups = $false; ShutdownWarningMinutes = 5 }
        Discord                = [PSCustomObject]@{ Enabled = $false; WebhookUrl = ''; OnlineImagePath = ''; MaintenanceImagePath = '' }
        GracefulShutdownSeconds = 10
        SettingsIniPath        = Join-Path $iniDir 'GameUserSettings.ini'
    }
    $cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $cfgPath -Encoding UTF8

    $global:ArkLifecycleRoot = $Root
    $global:ArkLifecycleConfigPath = $cfgPath
    $global:ArkLifecycleServerDir = $serverDir
    $global:ArkLifecycleExe = $exe
    $global:ArkLifecycleSaveDir = $saveDir
    $global:ArkLifecycleProcesses = @()
    $global:ArkLifecycleStartProcessCalls = @()
    $global:ArkLifecycleStopProcessCalls = @()
    $global:ArkLifecycleRconCommands = @()
    $global:ArkLifecycleRegistry = [PSCustomObject]@{
        ActiveServer = 'ArkLifecycleSandbox'
        Servers      = @([PSCustomObject]@{
            Name       = 'ArkLifecycleSandbox'
            ConfigPath = $cfgPath
            IsDefault  = $false
            Game       = 'ArkAscended'
            Sandbox    = $true
            Closed     = $false
        })
    }

    InModuleScope GdSJeuxCore {
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
        $script:ProcessSnapshotCache = $null
        $script:ScheduledTasksSnapshotCache = $null
        $script:ArkChatBuffers = @{}
    }
}

Describe 'GdSJeuxCore - parcours ARK Ascended sandbox' {

    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:ArkLifecycleRegistry }
    Mock -CommandName Save-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { param($Registry) $global:ArkLifecycleRegistry = $Registry }
    Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { $global:ArkLifecycleProcesses }
    Mock -CommandName Get-Service -ModuleName GdSJeuxCore -MockWith { $null }
    Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith {
        InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }
    }
    Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith {
        param($FilePath, $ArgumentList, $WorkingDirectory, $WindowStyle, [switch]$PassThru, $RedirectStandardOutput)
        $global:ArkLifecycleStartProcessCalls += [PSCustomObject]@{
            FilePath               = $FilePath
            ArgumentList           = $ArgumentList
            WorkingDirectory       = $WorkingDirectory
            RedirectStandardOutput = $RedirectStandardOutput
        }
        if ((Split-Path -Leaf $FilePath) -eq 'ArkAscendedServer.exe') {
            $global:ArkLifecycleProcesses = @([PSCustomObject]@{
                Name           = 'ArkAscendedServer.exe'
                ExecutablePath = $global:ArkLifecycleExe
                ProcessId      = 47120
                CreationDate   = (Get-Date).AddSeconds(-5)
            })
            return [PSCustomObject]@{ Id = 47120 }
        }
        [PSCustomObject]@{ Id = 47200; HasExited = $true; WaitForExit = { param($timeout) $true } }
    }
    Mock -CommandName Stop-Process -ModuleName GdSJeuxCore -MockWith {
        param($Id)
        $global:ArkLifecycleStopProcessCalls += $Id
        $global:ArkLifecycleProcesses = @()
    }
    Mock -CommandName Invoke-GdSRcon -ModuleName GdSJeuxCore -MockWith {
        param($ServerHost, $Port, $Password, $Command, $TimeoutMs)
        $global:ArkLifecycleRconCommands += $Command
        if ($Command -eq 'ListPlayers') {
            return "0. AdminOne, abcdef1234567890`n1. PlayerTwo, 1234567890abcdef"
        }
        if ($Command -eq 'DoExit') {
            $global:ArkLifecycleProcesses = @()
            InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }
        }
        'OK'
    }

    BeforeEach {
        Initialize-ArkLifecycleCase -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        Set-GdSActiveServerInProcess -Name 'ArkLifecycleSandbox'
    }

    It 'demarre, detecte ready, gere joueurs/chat/kick/ban et arrete proprement via RCON' {
        $start = Start-GdSServerFor -ServerName 'ArkLifecycleSandbox'

        $start.Success | Should Be $true
        $start.ProcessId | Should Be 47120
        Assert-MockCalled -CommandName Start-Process -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        Assert-MockCalled -CommandName Save-GdSServersRegistry -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It

        $cfg = Get-Content -LiteralPath $global:ArkLifecycleConfigPath -Raw | ConvertFrom-Json
        $ini = $cfg.SettingsIniPath
        Read-GdSIniKeyValue -Path $ini -Key 'ServerAdminPassword' | Should Be 'ark_lifecycle_test_pw'
        Read-GdSIniKeyValue -Path $ini -Key 'RCONEnabled' | Should Be 'True'
        Read-GdSIniKeyValue -Path $ini -Key 'RCONPort' | Should Be '47020'
        (($global:ArkLifecycleStartProcessCalls[0].ArgumentList -join ' ') -match 'ark_lifecycle_test_pw') | Should Be $false

        $status = Get-GdSServerStatusFor -ServerName 'ArkLifecycleSandbox'
        $status.Running | Should Be $true

        $log = Join-Path $global:ArkLifecycleServerDir 'ShooterGame\Saved\Logs\ShooterGame.log'
        'Server has completed startup and is now advertising for join.' | Set-Content -LiteralPath $log -Encoding UTF8
        @(
            '[2026.09.02-15.11.26:312][628]IP for incoming account 1234567890abcdef - IP 192.168.1.50'
            '[2026.09.02-15.11.29:042][709]2026.09.02_15.11.29: PlayerTwo [UniqueNetId:1234567890abcdef Platform:None] joined this ARK!'
            '[2026.09.02-15.18.02:000][552]2026.09.02_15.18.02: PlayerTwo (Humain): salut depuis le jeu'
        ) | Add-Content -LiteralPath $log -Encoding UTF8
        'PROFILE_ONLINE' | Set-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '1234567890abcdef.arkprofile') -Encoding UTF8
        (Get-Item -LiteralPath $log).LastWriteTime = Get-Date
        Get-GdSServerReadyStateFor -ServerName 'ArkLifecycleSandbox' | Should Be 'Ready'

        $players = @(Get-GdSServerPlayers)
        $players.Count | Should Be 2
        $players[0].Name | Should Be 'AdminOne'
        $players[1].Name | Should Be 'PlayerTwo'
        $players[1].UserId | Should Be '1234567890abcdef'
        $players[1].Character | Should Be 'Humain'
        $players[1].IpAddress | Should Be '192.168.1.50'
        $players[1].Platform | Should Be 'None'
        $players[1].ProfileId | Should Be '1234567890abcdef.arkprofile'

        Send-GdSIngameAnnounce -ServerName 'ArkLifecycleSandbox' -Message 'Message de test ARK'
        Invoke-GdSKickPlayer -UserId 'abcdef1234567890' | Should Be $true
        Invoke-GdSBanPlayer -UserId '1234567890abcdef' | Should Be $true

        $serverGameLog = Join-Path $global:ArkLifecycleServerDir 'ShooterGame\Saved\Logs\ServerGame.47120.2026.09.02_15.17.34.log'
        @(
            '[2026.09.02-15.17.34:357][551]2026.09.02_15.17.34: SERVER: Message de test ARK'
            '[2026.09.02-15.18.02:000][552]2026.09.02_15.18.02: PlayerTwo (Humain): salut depuis le jeu'
            '[2026.09.02-15.18.06:000][553]2026.09.02_15.18.06: World Save Complete. Took: 0.530533'
            '[2026.09.02-15.18.08:000][553]2026.09.02_15.18.08: PlayerTwo [UniqueNetId:1234567890abcdef Platform:None] joined this ARK!'
        ) | Set-Content -LiteralPath $serverGameLog -Encoding UTF8
        (Get-Item -LiteralPath $serverGameLog).LastWriteTime = Get-Date

        $chat = @(Get-GdSChatMessages -TailLines 10)
        $chat.Count | Should Be 2
        @($chat | Where-Object { $_.Player -eq 'PlayerTwo' -and $_.Message -eq 'salut depuis le jeu' }).Count | Should Be 1
        @($chat | Where-Object { $_.Player -eq 'PlayerTwo' -and $_.Guild -eq 'Humain' }).Count | Should Be 1
        @($chat | Where-Object { $_.Player -match 'World Save' }).Count | Should Be 0
        @($chat | Where-Object { $_.Message -match 'joined this ARK' }).Count | Should Be 0

        ($global:ArkLifecycleRconCommands -contains 'ListPlayers') | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'GetChat') | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'ServerChat Message de test ARK') | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'KickPlayer abcdef1234567890') | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'BanPlayer 1234567890abcdef') | Should Be $true

        # RCON BanPlayer est mocke (aucun vrai serveur) - on simule ici le fichier que le vrai
        # serveur ARK ecrit lui-meme (BanList.txt) pour prouver que GetBanList le lit correctement.
        $banListPath = Join-Path $global:ArkLifecycleServerDir 'ShooterGame\Saved\BanList.txt'
        "1234567890abcdef`n" | Set-Content -LiteralPath $banListPath -Encoding UTF8

        $bans = @(Get-GdSBanList)
        $bans.Count | Should Be 1
        $bans[0].PlayerId | Should Be '1234567890abcdef'

        Invoke-GdSUnbanPlayer -PlayerId '1234567890abcdef' | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'UnbanPlayer 1234567890abcdef') | Should Be $true

        $stop = Stop-GdSServerFor -ServerName 'ArkLifecycleSandbox' -Graceful -WaitSeconds 1
        $stop.Success | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'SaveWorld') | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'DoExit') | Should Be $true
        [array]::IndexOf($global:ArkLifecycleRconCommands, 'SaveWorld') | Should BeLessThan ([array]::IndexOf($global:ArkLifecycleRconCommands, 'DoExit'))
        @($global:ArkLifecycleStopProcessCalls).Count | Should Be 0
    }

    It 'retrouve IP et heure de connexion dans un log ShooterGame archive apres un redemarrage' {
        $logDir = Join-Path $global:ArkLifecycleServerDir 'ShooterGame\Saved\Logs'
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        # Log courant vide de connexions (carte redemarree) ; les lignes de connexion sont dans l'archive.
        'Server has completed startup and is now advertising for join.' | Set-Content -LiteralPath (Join-Path $logDir 'ShooterGame.log') -Encoding UTF8
        @(
            '[2026.09.02-15.11.26:312][628]IP for incoming account 1234567890abcdef - IP 192.168.1.50'
            '[2026.09.02-15.11.29:042][709]2026.09.02_15.11.29: PlayerTwo [UniqueNetId:1234567890abcdef Platform:None] joined this ARK!'
        ) | Set-Content -LiteralPath (Join-Path $logDir 'ShooterGame-backup-2026.09.02-15.30.00.log') -Encoding UTF8
        $global:ArkDetailsCfg = [PSCustomObject]@{ ServerDir = $global:ArkLifecycleServerDir }

        InModuleScope GdSJeuxCore {
            $details = Get-GdSArkPlayerDetailsFromLogs -Cfg $global:ArkDetailsCfg
            $details.ByUserId['1234567890abcdef']['IpAddress'] | Should Be '192.168.1.50'
            $details.ByUserId['1234567890abcdef']['LastSeen'] | Should Be '2026.09.02_15.11.29'
        }
    }

    It 'sauvegarde, verifie et restaure un monde ARK avec fichiers joueur' {
        $backup = New-GdSBackup -Trigger Manual

        $backup.Success | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backup.Path 'TheIsland_WP.ark')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backup.Path 'PlayerFiles\11111111111111111.arkprofile')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backup.Path 'PlayerFiles\22222222222222222.arktribe')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backup.Path 'PlayerFiles\33333333333333333.arktributetribe')) | Should Be $true

        $integrity = Test-GdSBackupIntegrity -BackupPath $backup.Path -Deep
        $integrity.Valid | Should Be $true
        @($integrity.Issues).Count | Should Be 0

        'ARK_WORLD_AFTER_BAD_CHANGE' | Set-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'TheIsland_WP.ark') -Encoding UTF8
        'EXTRA_ORPHAN' | Set-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'orphan.arkprofile') -Encoding UTF8

        $restore = Restore-GdSBackup -BackupPath $backup.Path

        $restore.Success | Should Be $true
        $restore.SafetyBackupPath | Should Not Be $backup.Path
        (Get-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'TheIsland_WP.ark') -Raw) | Should Match 'ARK_WORLD_BEFORE'
        (Get-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '11111111111111111.arkprofile') -Raw) | Should Match 'PROFILE_BEFORE'
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'PlayerFiles\11111111111111111.arkprofile')) | Should Be $false
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'orphan.arkprofile')) | Should Be $false
        (Test-Path -LiteralPath $restore.SafetyBackupPath) | Should Be $true
    }

    It 'force SaveWorld avant de copier un serveur ARK en cours execution' {
        Start-GdSServerFor -ServerName 'ArkLifecycleSandbox' | Out-Null
        $global:ArkLifecycleRconCommands = @()

        $backup = New-GdSBackup -Trigger Auto

        $backup.Success | Should Be $true
        ($global:ArkLifecycleRconCommands -contains 'SaveWorld') | Should Be $true
    }

    It 'ignore un ancien sous-dossier PlayerFiles lors de la creation du backup ARK' {
        $wrongDir = Join-Path $global:ArkLifecycleSaveDir 'PlayerFiles'
        New-Item -ItemType Directory -Path $wrongDir -Force | Out-Null
        'STALE_NESTED_PROFILE' | Set-Content -LiteralPath (Join-Path $wrongDir 'nested.arkprofile') -Encoding UTF8

        $backup = New-GdSBackup -Trigger Manual

        $backup.Success | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backup.Path 'PlayerFiles\nested.arkprofile')) | Should Be $false
        @(Get-ChildItem -LiteralPath (Join-Path $backup.Path 'PlayerFiles') -File).Count | Should Be 3
    }

    It 'aplatit un ancien backup ARK imbrique dans PlayerFiles lors de la restauration' {
        $legacy = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $legacyPlayers = Join-Path $legacy 'PlayerFiles\PlayerFiles'
        New-Item -ItemType Directory -Path $legacyPlayers -Force | Out-Null
        'LEGACY_WORLD' | Set-Content -LiteralPath (Join-Path $legacy 'TheIsland_WP.ark') -Encoding UTF8
        'LEGACY_PROFILE' | Set-Content -LiteralPath (Join-Path $legacyPlayers '11111111111111111.arkprofile') -Encoding UTF8

        $restore = Restore-GdSBackup -BackupPath $legacy -Force

        $restore.Success | Should Be $true
        (Get-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '11111111111111111.arkprofile') -Raw) | Should Match 'LEGACY_PROFILE'
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'PlayerFiles\11111111111111111.arkprofile')) | Should Be $false
    }

    It 'restaure aussi le miroir des fichiers joueur quand la sauvegarde ARK est vide cote joueurs' {
        Get-ChildItem -LiteralPath $global:ArkLifecycleSaveDir -File |
            Where-Object { $_.Name -like '*.arkprofile' -or $_.Name -like '*.arktribe' -or $_.Name -like '*.arktributetribe' } |
            Remove-Item -Force

        $backup = New-GdSBackup -Trigger Manual
        $backup.Success | Should Be $true
        @(Get-ChildItem -LiteralPath (Join-Path $backup.Path 'PlayerFiles') -File -Recurse -ErrorAction SilentlyContinue).Count | Should Be 0

        'EXTRA_ORPHAN' | Set-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'orphan.arkprofile') -Encoding UTF8
        $restore = Restore-GdSBackup -BackupPath $backup.Path

        $restore.Success | Should Be $true
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'orphan.arkprofile')) | Should Be $false
    }

    It 'vide la carte ARK active en gardant une sauvegarde de securite restaurable' {
        $clear = Clear-GdSArkCurrentSave

        $clear.Success | Should Be $true
        (Test-Path -LiteralPath $clear.SafetyBackupPath) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $clear.SafetyBackupPath 'TheIsland_WP.ark')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $clear.SafetyBackupPath 'PlayerFiles\11111111111111111.arkprofile')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'TheIsland_WP.ark')) | Should Be $false
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '11111111111111111.arkprofile')) | Should Be $false
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '22222222222222222.arktribe')) | Should Be $false
        (Test-Path -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '33333333333333333.arktributetribe')) | Should Be $false

        $restore = Restore-GdSBackup -BackupPath $clear.SafetyBackupPath

        $restore.Success | Should Be $true
        (Get-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir 'TheIsland_WP.ark') -Raw) | Should Match 'ARK_WORLD_BEFORE'
        (Get-Content -LiteralPath (Join-Path $global:ArkLifecycleSaveDir '11111111111111111.arkprofile') -Raw) | Should Match 'PROFILE_BEFORE'
    }

    It 'lance une mise a jour ARK via SteamCMD avec AppId ASA et refuse si le serveur tourne' {
        $proc = Start-GdSServerUpdateFor -ServerName 'ArkLifecycleSandbox' -Validate

        $proc.Id | Should Be 47200
        $call = $global:ArkLifecycleStartProcessCalls[0]
        # Un seul profil ARK : SteamCMD direct, pas de cache partage (voir SteamCache.Tests).
        $call.FilePath | Should Be (Join-Path $global:ArkLifecycleRoot 'steamcmd.exe')
        $call.ArgumentList | Should Match 'app_update 2430930 validate'
        $escapedServerDir = [regex]::Escape($global:ArkLifecycleServerDir)
        $call.ArgumentList | Should Match $escapedServerDir

        $global:ArkLifecycleProcesses = @([PSCustomObject]@{
            Name           = 'ArkAscendedServer.exe'
            ExecutablePath = $global:ArkLifecycleExe
            ProcessId      = 47120
            CreationDate   = Get-Date
        })
        InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }

        { Start-GdSServerUpdateFor -ServerName 'ArkLifecycleSandbox' } | Should Throw
    }
}

Remove-Variable -Name ArkLifecycleRoot,ArkLifecycleConfigPath,ArkLifecycleServerDir,ArkLifecycleExe,ArkLifecycleSaveDir,ArkLifecycleProcesses,ArkLifecycleStartProcessCalls,ArkLifecycleStopProcessCalls,ArkLifecycleRconCommands,ArkLifecycleRegistry -Scope Global -ErrorAction SilentlyContinue
