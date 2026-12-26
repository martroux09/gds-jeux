<#
  Tests Pester - nouveaux essais apres un redemarrage programme rate (Invoke-GdSScheduledRestartRecovery).

  Demande utilisateur 2026-12-14 : toutes les cartes doivent etre en ligne et a jour chaque jour ; si
  l'arret, la mise a jour, le demarrage ou le retour en ligne rate, GdS reessaie et le dit sur Discord.

  Isolation : Restart/Start/statut serveur, Discord, attente en ligne, verrou et Start-Sleep sont
  MOCKES - aucun vrai serveur, aucun vrai webhook.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function New-RecoveryResult {
    param([bool]$Success = $true, [string]$UpdateError, [bool]$Online = $true, [switch]$NoUpdateInfo, [string]$Message = 'Serveur demarre (PID 1).')
    $r = [PSCustomObject]@{ Success = $Success; Message = $Message }
    if (-not $NoUpdateInfo) {
        $r | Add-Member -NotePropertyName UpdateInfo -NotePropertyValue ([PSCustomObject]@{ GameUpdateError = $UpdateError })
        $r | Add-Member -NotePropertyName Online -NotePropertyValue $Online
    }
    $r
}

Describe 'GdSJeuxCore - Get-GdSRestartProblem' {
    It 'aucun probleme quand tout a reussi' {
        Get-GdSRestartProblem -Result (New-RecoveryResult) | Should BeNullOrEmpty
    }
    It "signale l'arret impossible (pas d'UpdateInfo)" {
        Get-GdSRestartProblem -Result (New-RecoveryResult -Success $false -NoUpdateInfo -Message "Impossible d'arreter completement le serveur.") | Should Match 'arret impossible'
    }
    It 'signale la mise a jour echouee' {
        Get-GdSRestartProblem -Result (New-RecoveryResult -UpdateError 'Echec SteamCMD (code 1)') | Should Match 'mise a jour du jeu echouee'
    }
    It 'signale un serveur qui ne repond pas' {
        Get-GdSRestartProblem -Result (New-RecoveryResult -Online $false) | Should Match 'ne repond pas'
    }
}

Describe 'GdSJeuxCore - Invoke-GdSScheduledRestartRecovery' {

    BeforeEach {
        $global:RecDiscord = New-Object System.Collections.Generic.List[string]
        $global:RecRestarts = 0
        $global:RecRestartResults = @()
        $global:RecWaitingCache = $false
        $global:RecRunning = $true
        $global:RecStarts = 0
        Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'center' }
        Mock -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -MockWith { param($Message, $Kind) $global:RecDiscord.Add($Message) }
        $global:RecIncidents = New-Object System.Collections.Generic.List[string]
        Mock -CommandName Write-GdSIncidentLog -ModuleName GdSJeuxCore -MockWith { param($Message, $ServerName) $global:RecIncidents.Add("$ServerName|$Message") }
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith { param($Seconds) }
        Mock -CommandName Update-GdSScheduledRestartLock -ModuleName GdSJeuxCore -MockWith { }
        Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ GracefulShutdownSeconds = 60 } }
        $global:RecApiEnabled = $false
        $global:RecAutoDisabled = New-Object System.Collections.Generic.List[string]
        Mock -CommandName Get-GdSAsaApiStuckCacheHash -ModuleName GdSJeuxCore -MockWith { param($Cfg) if ($global:RecWaitingCache) { 'abc123' } else { $null } }
        Mock -CommandName Get-GdSActiveGameName -ModuleName GdSJeuxCore -MockWith { 'ArkAscended' }
        Mock -CommandName Test-GdSAsaApiEnabled -ModuleName GdSJeuxCore -MockWith { param($Cfg) $global:RecApiEnabled }
        Mock -CommandName Set-GdSAsaApiAutoDisabledFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName, $Reason, $Hash)
            $global:RecAutoDisabled.Add("$ServerName|$Reason|$Hash")
            $global:RecWaitingCache = $false
            $global:RecApiEnabled = $false
        }
        $global:RecOnlineSeq = @()
        $global:RecOnlineCalls = 0
        Mock -CommandName Wait-GdSServerOnlineAndAnnounce -ModuleName GdSJeuxCore -MockWith {
            param($TimeoutSeconds)
            $v = if ($global:RecOnlineCalls -lt @($global:RecOnlineSeq).Count) { $global:RecOnlineSeq[$global:RecOnlineCalls] } else { $true }
            $global:RecOnlineCalls++
            $v
        }
        Mock -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -MockWith {
            param([switch]$Graceful, $WaitSeconds, [switch]$Update)
            $r = $global:RecRestartResults[$global:RecRestarts]
            $global:RecRestarts++
            $r
        }
        Mock -CommandName Clear-GdSProcessSnapshotCache -ModuleName GdSJeuxCore -MockWith { }
        Mock -CommandName Get-GdSServerStatus -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $global:RecRunning } }
        Mock -CommandName Start-GdSServer -ModuleName GdSJeuxCore -MockWith { $global:RecStarts++; $global:RecRunning = $true; [PSCustomObject]@{ Success = $true; Message = 'Serveur demarre (PID 2).' } }
    }

    It 'ne fait rien et ne dit rien quand le premier redemarrage a reussi' {
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult) -Update
        $r.Recovered | Should Be $true
        $r.Attempts | Should Be 1
        $global:RecRestarts | Should Be 0
        $global:RecDiscord.Count | Should Be 0
    }

    It "reessaie apres un arret impossible (cas center 2026-12-14) et l'annonce sur Discord" {
        $global:RecRestartResults = @(New-RecoveryResult)
        $first = New-RecoveryResult -Success $false -NoUpdateInfo -Message "Impossible d'arreter completement le serveur."
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult $first -Update
        $r.Recovered | Should Be $true
        $r.Attempts | Should Be 2
        $global:RecRestarts | Should Be 1
        $global:RecDiscord[0] | Should Match 'center : erreur au redemarrage - arret impossible.*Nouvel essai \(2/3\)'
        $global:RecDiscord[1] | Should Match 'reussi au 2 e essai'
        $global:RecIncidents.Count | Should Be 2
        $global:RecIncidents[0] | Should Match '^center\|center : erreur au redemarrage'
    }

    It "s'arrete apres 3 essais, laisse le serveur tourner et demande une intervention" {
        $global:RecRestartResults = @((New-RecoveryResult -UpdateError 'Echec SteamCMD'), (New-RecoveryResult -UpdateError 'Echec SteamCMD'))
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -UpdateError 'Echec SteamCMD') -Update
        $r.Recovered | Should Be $false
        $r.Attempts | Should Be 3
        $global:RecRestarts | Should Be 2
        $global:RecDiscord[-1] | Should Match 'echec apres 3 essais.*version deja installee.*Intervention necessaire'
    }

    It "demarre le serveur en secours s'il est arrete apres le dernier essai" {
        $global:RecRunning = $false
        $global:RecRestartResults = @((New-RecoveryResult -Success $false -Message 'Echec du demarrage'), (New-RecoveryResult -Success $false -Message 'Echec du demarrage'))
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -Success $false -Message 'Echec du demarrage') -Update
        $r.Recovered | Should Be $false
        $global:RecStarts | Should Be 1
    }

    It "API bloquee sur un fichier cache non publie : desactive l'API et relance tout de suite, sans attendre ni mettre a jour" {
        $global:RecWaitingCache = $true
        $global:RecRestartResults = @(New-RecoveryResult)
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -Online $false) -Update
        $r.Recovered | Should Be $true
        $r.ApiAutoDisabled | Should Be 'cache'
        @($global:RecAutoDisabled) | Should Be @('center|cache|abc123')
        $global:RecRestarts | Should Be 1
        $global:RecDiscord.Count | Should Be 1
        $global:RecDiscord[0] | Should Match 'SANS l.API.*reactivee automatiquement'
        Assert-MockCalled Start-Sleep -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It -ParameterFilter { $Seconds -eq 60 }
        Assert-MockCalled Restart-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { -not $Update }
    }

    It "4e essai SANS l'API quand les 3 essais echouent avec l'API active, et le dit sur Discord" {
        $global:RecApiEnabled = $true
        $global:RecRestartResults = @((New-RecoveryResult), (New-RecoveryResult), (New-RecoveryResult))
        $global:RecOnlineSeq = @($false, $false, $true)
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -Online $false) -Update
        $r.Recovered | Should Be $true
        $r.Attempts | Should Be 4
        $r.ApiAutoDisabled | Should Be 'echec'
        @($global:RecAutoDisabled) | Should Be @('center|echec|')
        $global:RecDiscord[2] | Should Match 'Dernier essai SANS l.API'
        $global:RecDiscord[-1] | Should Match "en ligne SANS l'API ARK apres 4 essais.*reactiver dans Parametres"
    }

    It "pas de 4e essai sans l'API quand l'API est deja desactivee" {
        $global:RecRestartResults = @((New-RecoveryResult), (New-RecoveryResult))
        $global:RecOnlineSeq = @($false, $false)
        $r = Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -Online $false) -Update
        $r.Attempts | Should Be 3
        $global:RecAutoDisabled.Count | Should Be 0
    }

    It "attend le delai entre deux essais en rafraichissant le verrou (anticrash suspendu)" {
        $global:RecRestartResults = @(New-RecoveryResult)
        Invoke-GdSScheduledRestartRecovery -FirstResult (New-RecoveryResult -Online $false) -Update -RetryDelayMinutes 6 | Out-Null
        Assert-MockCalled Start-Sleep -ModuleName GdSJeuxCore -Times 6 -Exactly -Scope It -ParameterFilter { $Seconds -eq 60 }
        Assert-MockCalled Update-GdSScheduledRestartLock -ModuleName GdSJeuxCore -Times 7 -Scope It
    }
}
