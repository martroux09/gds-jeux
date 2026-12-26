<#
  Tests Pester des automatismes restants de la Phase 3.

  Isolation : toutes les frontieres dangereuses sont mockees (reseau, REST jeu, Discord,
  sauvegarde, retention, redemarrage). Les seuls fichiers reels sont des journaux/etats crees sous
  %TEMP%, puis supprimes a la fin.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:GdSTest_Root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPesterAutomations_" + [guid]::NewGuid().ToString('N'))
$global:GdSTest_StateDir = Join-Path $global:GdSTest_Root 'state'
New-Item -ItemType Directory -Path $global:GdSTest_Root -Force | Out-Null
New-Item -ItemType Directory -Path $global:GdSTest_StateDir -Force | Out-Null

function New-TestConfig {
    param([hashtable]$Fields = @{})
    $defaults = @{
        ServerDir = (Join-Path $global:GdSTest_Root 'server')
        AutoAnnounce = @{ Messages = @('Message A', 'Message B') }
        AutoBackup = @{ RetentionDays = 7 }
        Announcements = @{ ShutdownWarningMinutes = 0 }
        ScheduledRestart = @{ UpdateBeforeRestart = $true }
        PublicIP = @{ NotifyDiscord = $false }
        Discord = @{ MaintenanceImagePath = ''; OnlineImagePath = '' }
        GracefulShutdownSeconds = 60
    }
    foreach ($k in $Fields.Keys) { $defaults[$k] = $Fields[$k] }
    [PSCustomObject]$defaults
}

function Set-TestConfig {
    param([Parameter(Mandatory)]$Config)
    $global:GdSTest_Config = $Config
}

function Set-TestServerRunning {
    param([bool]$Running)
    $global:GdSTest_ServerRunning = $Running
}

function New-TestPalLog {
    param([string]$Content = '')
    $dir = Join-Path $global:GdSTest_Root 'logs'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'paldefender.log'
    Set-Content -LiteralPath $path -Value $Content -Encoding UTF8 -NoNewline
    $global:GdSTest_LogPath = $path
    $path
}

function Add-TestPalLogContent {
    param([Parameter(Mandatory)][string]$Content)
    Add-Content -LiteralPath $global:GdSTest_LogPath -Value $Content -Encoding UTF8 -NoNewline
}

function Get-TestStateFile {
    param([Parameter(Mandatory)][string]$FileName)
    Join-Path $global:GdSTest_StateDir $FileName
}

Describe 'GdSJeuxCore - automatismes Phase 3' {

    Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Config }
    Mock -CommandName Get-GdSServerStatus -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $global:GdSTest_ServerRunning; ProcessId = 1234 } }
    Mock -CommandName Get-GdSServerDataPath -ModuleName GdSJeuxCore -MockWith {
        param($FileName)
        Join-Path $global:GdSTest_StateDir $FileName
    }
    Mock -CommandName Get-PalServerLogPath -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_LogPath }
    Mock -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName New-GdSBackup -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true; Path = 'X:\backup'; Errors = @() } }
    Mock -CommandName Remove-ExpiredGdSBackups -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Get-GdSActiveGameName -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_GameName }
    Mock -CommandName Get-GdSDetectedPublicIP -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_DetectedIP }
    Mock -CommandName Get-PalWorldSettings -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_PalSettings }
    Mock -CommandName Set-PalWorldSettingsValues -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true; Message = 'Restart mocked'; UpdateInfo = [PSCustomObject]@{ GameUpdateError = $null } } }
    Mock -CommandName Wait-GdSServerOnlineAndAnnounce -ModuleName GdSJeuxCore -MockWith { $true }
    Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'TestPal' }
    Mock -CommandName Register-GdSAntiCrashTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-GdSAutoAnnounceTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-GdSAutoBackupTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-GdSBackupSummaryTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-PalCheatWatchTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-PalDamageWatchTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-GdSPublicIPCheckTask -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Register-GdSScheduledRestartTask -ModuleName GdSJeuxCore -MockWith { }

    BeforeEach {
        Set-TestConfig -Config (New-TestConfig)
        Set-TestServerRunning $true
        $global:GdSTest_GameName = 'Palworld'
        $global:GdSTest_DetectedIP = '203.0.113.42'
        $global:GdSTest_PalSettings = @{ PublicIP = @{ Value = '203.0.113.10'; Quoted = $true } }
        $global:GdSTest_LogPath = $null
        Remove-Item -LiteralPath (Join-Path $global:GdSTest_StateDir '*') -Force -ErrorAction SilentlyContinue
    }

    Context 'AutoAnnounce' {
        It 'n envoie rien quand aucun message n est configure' {
            Set-TestConfig -Config (New-TestConfig @{ AutoAnnounce = @{ Messages = @('', '   ') } })

            $r = Invoke-GdSAutoAnnounce

            $r.Sent | Should Be $false
            $r.Reason | Should Be 'Aucun message configure.'
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It 'n envoie rien quand le serveur est arrete' {
            Set-TestServerRunning $false

            $r = Invoke-GdSAutoAnnounce

            $r.Sent | Should Be $false
            $r.Reason | Should Be 'Serveur arrete.'
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It 'envoie les messages en rotation et persiste le prochain index' {
            $first = Invoke-GdSAutoAnnounce
            $second = Invoke-GdSAutoAnnounce

            $first.Message | Should Be 'Message A'
            $second.Message | Should Be 'Message B'
            Assert-MockCalled -CommandName Send-GdSIngameAnnounce -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
            ((Get-Content -LiteralPath (Get-TestStateFile 'autoannounce_state.json') -Raw | ConvertFrom-Json).NextIndex) | Should Be 0
        }
    }

    Context 'AutoBackup' {
        It 'cree un backup auto puis applique la retention configuree' {
            Set-TestConfig -Config (New-TestConfig @{ AutoBackup = @{ RetentionDays = 14 } })

            $r = Invoke-GdSAutoBackup

            $r.Backup.Success | Should Be $true
            $r.RetentionDays | Should Be 14
            Assert-MockCalled -CommandName New-GdSBackup -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Trigger -eq 'Auto' }
            Assert-MockCalled -CommandName Remove-ExpiredGdSBackups -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $RetentionDays -eq 14 }
        }
    }

    Context 'BackupSummary' {
        It 'annonce qu aucune sauvegarde recente n existe quand le journal est absent' {
            Send-GdSBackupDailySummary

            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Kind -eq 'Backup' -and $Message -like '*aucun journal*'
            }
        }

        It 'resume les backups reussis et les erreurs des dernieres 24h seulement' {
            $log = Get-TestStateFile 'autobackup.log'
            $old = (Get-Date).AddDays(-2).ToString('yyyy-MM-dd HH:mm:ss')
            $now = (Get-Date).AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss')
            @(
                "$old  Backup OK -> ancien",
                "$now  Backup OK -> recent-ok",
                "$now  ERREUR: recent-fail"
            ) | Set-Content -LiteralPath $log -Encoding UTF8

            Send-GdSBackupDailySummary

            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Kind -eq 'Backup' -and $Message -like '*1/2 reussies, 1 en erreur*' -and $Message -like '*recent-fail*' -and $Message -notlike '*ancien*'
            }
        }
    }

    Context 'CheatWatch' {
        It 'transmet uniquement les nouvelles lignes suspectes et ignore les faux positifs connus' {
            New-TestPalLog -Content "[12:00:00][Info] requires human judgement anti cheat note`r`n[12:00:01][Info] Illegal item detected`r`n" | Out-Null

            $count = Watch-PalDefenderCheats

            $count | Should Be 1
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Kind -eq 'Cheat' -and $Message -like '*Illegal item detected*'
            }
        }

        It 'reprend a l offset precedent et ne renvoie pas les anciennes alertes' {
            New-TestPalLog -Content "[12:00:00][Info] cheat old`r`n" | Out-Null
            Watch-PalDefenderCheats | Out-Null
            Add-TestPalLogContent -Content "[12:00:01][Info] exploit new`r`n"

            $count = Watch-PalDefenderCheats

            $count | Should Be 1
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
        }
    }

    Context 'PublicIPCheck' {
        It 'coupe court pour un profil non Palworld sans detection reseau ni ecriture ini' {
            $global:GdSTest_GameName = 'ArkAscended'

            $r = Update-GdSPublicIP

            $r.Success | Should Be $false
            $r.Changed | Should Be $false
            Assert-MockCalled -CommandName Get-GdSDetectedPublicIP -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Set-PalWorldSettingsValues -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It 'ne reecrit pas PalWorldSettings quand l IP publique est inchangee' {
            $global:GdSTest_PalSettings = @{ PublicIP = @{ Value = '203.0.113.42'; Quoted = $true } }

            $r = Update-GdSPublicIP

            $r.Success | Should Be $true
            $r.Changed | Should Be $false
            Assert-MockCalled -CommandName Set-PalWorldSettingsValues -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It 'met a jour PublicIP et notifie Discord seulement si demande' {
            Set-TestConfig -Config (New-TestConfig @{ PublicIP = @{ NotifyDiscord = $true } })

            $r = Update-GdSPublicIP

            $r.Success | Should Be $true
            $r.Changed | Should Be $true
            Assert-MockCalled -CommandName Set-PalWorldSettingsValues -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Values.PublicIP.Value -eq '203.0.113.42' -and $Values.PublicIP.Quoted -eq $true
            }
            Assert-MockCalled -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Kind -eq 'Restart' -and $Message -like '*IP publique du serveur mise a jour*'
            }
        }
    }

    Context 'Register-GdSEnabledAutomationTasks' {
        It 'enregistre les automatismes actives avec les vrais noms de champs de config' {
            Set-TestConfig -Config (New-TestConfig @{
                AntiCrash = @{ Enabled = $true; IntervalMinutes = 2 }
                AutoAnnounce = @{ Enabled = $true; IntervalMinutes = 60; Messages = @('A') }
                AutoBackup = @{ Enabled = $true; IntervalMinutes = 31; RetentionDays = 90; DailySummaryEnabled = $true; DailySummaryTime = '08:00' }
                CheatWatch = @{ Enabled = $true; IntervalMinutes = 1 }
                DamageWatch = @{ Enabled = $true; IntervalMinutes = 1 }
                # Regression 2026-09-01 : la procedure Phase 3 regardait par erreur
                # PublicIP.Enabled. Le vrai contrat UI/module est PublicIP.AutoUpdate.
                PublicIP = @{ Enabled = $false; AutoUpdate = $true; CheckIntervalMinutes = 15; NotifyDiscord = $true }
                ScheduledRestart = @{ Enabled = $true; TimeOfDay = '05:00'; UpdateBeforeRestart = $true }
                Announcements = @{ ShutdownWarningMinutes = 5 }
            })

            $registered = Register-GdSEnabledAutomationTasks

            @($registered).Count | Should Be 8
            @($registered | Where-Object { $_.Family -eq 'PublicIPCheck' }).Count | Should Be 1
            Assert-MockCalled -CommandName Register-GdSAntiCrashTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 2 }
            Assert-MockCalled -CommandName Register-GdSAutoAnnounceTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 60 }
            Assert-MockCalled -CommandName Register-GdSAutoBackupTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 31 }
            Assert-MockCalled -CommandName Register-GdSBackupSummaryTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $TimeOfDay -eq '08:00' }
            Assert-MockCalled -CommandName Register-PalCheatWatchTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 1 }
            Assert-MockCalled -CommandName Register-PalDamageWatchTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 1 }
            Assert-MockCalled -CommandName Register-GdSPublicIPCheckTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $IntervalMinutes -eq 15 }
            Assert-MockCalled -CommandName Register-GdSScheduledRestartTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $TimeOfDay -eq '05:00' -and $WarningMinutes -eq 5 }
        }
    }

    Context 'ScheduledRestart' {
        It 'annonce, redemarre avec update et respecte le delai gracieux configure' {
            $r = Invoke-GdSCountdownAction -Action Restart -DelayMinutes 0 -Update

            $r.Success | Should Be $true
            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 3 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Graceful -eq $true -and $WaitSeconds -eq 60 -and $Update -eq $true
            }
            Assert-MockCalled -CommandName Wait-GdSServerOnlineAndAnnounce -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It 'utilise un minimum raisonnable quand le delai gracieux est absent' {
            $cfg = New-TestConfig
            $cfg.PSObject.Properties.Remove('GracefulShutdownSeconds')
            Set-TestConfig -Config $cfg

            Invoke-GdSCountdownAction -Action Restart -DelayMinutes 0 | Out-Null

            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
                $Graceful -eq $true -and $WaitSeconds -eq 30
            }
        }
    }
}

Describe 'GdSJeuxCore - Restart-GdSServer, UpdateInfo (jeu + API, jamais bloquant)' {
    <#
      2026-09-02 : les 10 serveurs ARK reels avaient SteamCmdPath vide dans leur config.json -
      Restart-GdSServer avalait l echec en silence (le redemarrage planifie de 05:00 "reussissait"
      chaque nuit sans jamais reellement mettre a jour le jeu). Ces tests couvrent le nouveau champ
      UpdateInfo qui rend cet echec visible, et la nouvelle verification API (ARK seulement, et
      seulement si deja installee) ajoutee au meme passage. #>
    Mock -CommandName Stop-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true } }
    Mock -CommandName Start-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true; Message = 'demarre'; ProcessId = 111 } }
    Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith { }

    BeforeEach {
        $global:GdSRestart_Cfg = [PSCustomObject]@{ ServerDir = 'X:\server' }
        $global:GdSRestart_Game = 'Palworld'
        $global:GdSRestart_AsaInstalled = $false
        Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:GdSRestart_Cfg }
        Mock -CommandName Get-GdSActiveGameName -ModuleName GdSJeuxCore -MockWith { $global:GdSRestart_Game }
        Mock -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -MockWith { $global:GdSRestart_AsaInstalled }
    }

    It "renvoie GameUpdateError au lieu de planter quand SteamCmdPath est vide/introuvable" {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith { throw "steamcmd.exe introuvable: " }

        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.Success | Should Be $true
        $r.UpdateInfo.GameUpdateAttempted | Should Be $true
        $r.UpdateInfo.GameUpdateError | Should Match 'steamcmd.exe introuvable'
        Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }

    It "ne tente jamais la verification API pour un profil Palworld" {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ HasExited = $true } }
        $global:GdSRestart_Game = 'Palworld'
        $global:GdSRestart_AsaInstalled = $true

        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.UpdateInfo.ApiUpdateAttempted | Should Be $false
        Assert-MockCalled -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It "ne tente jamais la verification API pour un profil ARK sans API deja installee" {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ HasExited = $true } }
        $global:GdSRestart_Game = 'ArkAscended'
        $global:GdSRestart_AsaInstalled = $false

        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.UpdateInfo.ApiUpdateAttempted | Should Be $false
    }

    It "verifie/met a jour l API pour un profil ARK ou elle est deja installee" {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ HasExited = $true } }
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = 'v2.05' } }
        $global:GdSRestart_Game = 'ArkAscended'
        $global:GdSRestart_AsaInstalled = $true

        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.UpdateInfo.ApiUpdateAttempted | Should Be $true
        $r.UpdateInfo.ApiUpdateResult.Updated | Should Be $true
        $r.UpdateInfo.ApiUpdateResult.Version | Should Be 'v2.05'
        $r.UpdateInfo.ApiUpdateError | Should Be $null
        Assert-MockCalled -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }

    It "n'attend/ne verifie rien quand -Update n'est pas demande" {
        $r = Restart-GdSServer -Graceful -WaitSeconds 10

        $r.UpdateInfo.GameUpdateAttempted | Should Be $false
        $r.UpdateInfo.ApiUpdateAttempted | Should Be $false
        Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }
}

Remove-Item -LiteralPath $global:GdSTest_Root -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name GdSTest_Root,GdSTest_StateDir,GdSTest_Config,GdSTest_ServerRunning,GdSTest_GameName,GdSTest_DetectedIP,GdSTest_PalSettings,GdSTest_LogPath -Scope Global -ErrorAction SilentlyContinue
