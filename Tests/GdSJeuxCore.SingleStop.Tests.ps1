<#
  Tests Pester - arret/redemarrage individuel et annonces groupees executes EN ARRIERE-PLAN par la GUI.

  Contexte (2026-09-26) : un arret gracieux ARK dure reellement 15 a 65 s (sauvegarde du monde puis sortie).
  Execute sur le thread de la fenetre (Step-PalPendingAction), il la figeait pendant tout ce temps ; les
  annonces de l'arret groupe (RCON + Discord par serveur) la figeaient aussi au clic. Invoke-GdSSingleStopRestart
  et Send-GdSAnnouncementToServers sont maintenant appelees dans un Job.

  Regles a ne JAMAIS regresser :
    - l'arret est TOUJOURS gracieux, avec la duree d'attente du profil ;
    - un echec d'annonce n'empeche jamais l'arret ;
    - un redemarrage ne relance QUE si l'arret a reussi ;
    - une annonce qui echoue sur un serveur n'empeche pas les suivants.

  Isolation : registre, annonces, arret/demarrage et Start-Sleep sont MOCKES - aucun vrai serveur touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - Invoke-GdSSingleStopRestart (arret/redemarrage individuel)' {

    BeforeEach {
        $global:SingleStopCalls = New-Object System.Collections.Generic.List[string]
        $global:SingleStopStopResult = [PSCustomObject]@{ Success = $true; Message = 'Serveur arrete proprement (API).' }
        $global:SingleStopStartResult = [PSCustomObject]@{ Success = $true; Message = 'Serveur demarre (PID 42).' }
        $global:SingleStopAnnounceThrows = $false
        $global:SingleStopWait = $null

        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            [PSCustomObject]@{
                Config = [PSCustomObject]@{ GracefulShutdownSeconds = 45; Discord = [PSCustomObject]@{ MaintenanceImagePath = 'C:\img\maintenance.png' } }
                Entry  = [PSCustomObject]@{ Name = $ServerName; Game = 'ArkAscended' }
            }
        }
        Mock -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -MockWith {
            param($Message, $Kind, $ImagePath, $ServerName)
            $global:SingleStopCalls.Add("announce:$ServerName")
            if ($global:SingleStopAnnounceThrows) { throw 'webhook injoignable' }
        }
        Mock -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName, [switch]$Graceful, $WaitSeconds)
            $global:SingleStopCalls.Add("stop:$ServerName")
            $global:SingleStopWait = @{ Graceful = [bool]$Graceful; Wait = $WaitSeconds }
            $global:SingleStopStopResult
        }
        Mock -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            $global:SingleStopCalls.Add("start:$ServerName")
            $global:SingleStopStartResult
        }
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith { param($Seconds) }
    }

    It "arrete en gracieux avec la duree d'attente du profil, annonce d'abord, et ne relance pas pour un simple arret" {
        $r = Invoke-GdSSingleStopRestart -ServerName 'Island' -Action 'Stop'
        @($global:SingleStopCalls) | Should Be @('announce:Island', 'stop:Island')
        $global:SingleStopWait.Graceful | Should Be $true
        $global:SingleStopWait.Wait | Should Be 45
        $r.Success | Should Be $true
        $r.ServerName | Should Be 'Island'
        $r.Action | Should Be 'Stop'
        $r.Message | Should Be 'Serveur arrete proprement (API).'
    }

    It "relance apres un arret reussi pour un redemarrage, et renvoie le resultat du demarrage" {
        $r = Invoke-GdSSingleStopRestart -ServerName 'center' -Action 'Restart'
        @($global:SingleStopCalls) | Should Be @('announce:center', 'stop:center', 'start:center')
        $r.Success | Should Be $true
        $r.Message | Should Be 'Serveur demarre (PID 42).'
        $r.Action | Should Be 'Restart'
    }

    It "ne relance PAS quand l'arret echoue (le serveur tourne encore)" {
        $global:SingleStopStopResult = [PSCustomObject]@{ Success = $false; Message = "Impossible d'arreter completement le serveur." }
        $r = Invoke-GdSSingleStopRestart -ServerName 'center' -Action 'Restart'
        @($global:SingleStopCalls) | Should Be @('announce:center', 'stop:center')
        $r.Success | Should Be $false
        $r.Message | Should Be "Impossible d'arreter completement le serveur."
    }

    It "arrete quand meme si l'annonce echoue" {
        $global:SingleStopAnnounceThrows = $true
        $r = Invoke-GdSSingleStopRestart -ServerName 'Scorch' -Action 'Stop'
        $r.Success | Should Be $true
        (@($global:SingleStopCalls) -contains 'stop:Scorch') | Should Be $true
    }

    It "rapporte l'echec du demarrage apres un arret reussi" {
        $global:SingleStopStartResult = [PSCustomObject]@{ Success = $false; Message = 'Executable introuvable: X' }
        $r = Invoke-GdSSingleStopRestart -ServerName 'Island' -Action 'Restart'
        $r.Success | Should Be $false
        $r.Message | Should Be 'Executable introuvable: X'
    }

    It "refuse une action inconnue" {
        { Invoke-GdSSingleStopRestart -ServerName 'Island' -Action 'Explose' } | Should Throw
    }
}

Describe 'GdSJeuxCore - Send-GdSAnnouncementToServers (annonces groupees)' {

    It "annonce sur chaque serveur et continue quand un serveur echoue" {
        $global:AnnounceSent = New-Object System.Collections.Generic.List[string]
        Mock -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -MockWith {
            param($Message, $Kind, $ImagePath, $ServerName)
            if ($ServerName -eq 'B') { throw 'RCON refuse' }
            $global:AnnounceSent.Add("$ServerName|$Kind|$Message")
        }

        $r = @(Send-GdSAnnouncementToServers -Names @('A', 'B', 'C') -Message 'Le serveur va s''arreter dans 5 minutes.' -Kind Restart)

        $r.Count | Should Be 3
        ($r | Where-Object { $_.ServerName -eq 'A' }).Success | Should Be $true
        $b = $r | Where-Object { $_.ServerName -eq 'B' }
        $b.Success | Should Be $false
        $b.Message | Should Match 'RCON refuse'
        ($r | Where-Object { $_.ServerName -eq 'C' }).Success | Should Be $true
        @($global:AnnounceSent) | Should Be @("A|Restart|Le serveur va s'arreter dans 5 minutes.", "C|Restart|Le serveur va s'arreter dans 5 minutes.")
    }
}
