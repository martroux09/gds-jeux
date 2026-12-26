<#
  Tests Pester - attente apres un arret force (Wait-GdSServerGone).

  Incident reel 2026-12-14 : center (~12 Go) n'avait pas fini de se fermer 2 s apres l'arret force ;
  Stop-GdSServer concluait "impossible d'arreter" et le redemarrage programme abandonnait sans mise
  a jour ni relance (~20 nuits touchees depuis septembre). On attend maintenant jusqu'a 30 s.

  Isolation : Start-Sleep, Get-Date et l'etat du serveur sont simules - aucun vrai serveur touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - Wait-GdSServerGone' {

    BeforeEach {
        $global:StopWaitClock = [datetime]'2026-12-14 04:00:00'
        $global:StopWaitChecks = 0
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith {
            param($Seconds)
            $global:StopWaitClock = $global:StopWaitClock.AddSeconds($Seconds)
        }
        Mock -CommandName Get-Date -ModuleName GdSJeuxCore -MockWith { $global:StopWaitClock }
        Mock -CommandName Clear-GdSProcessSnapshotCache -ModuleName GdSJeuxCore -MockWith { }
    }

    It 'reussit quand le processus met plus de 2 s a disparaitre (cas center)' {
        $r = Wait-GdSServerGone -IsRunning { $global:StopWaitChecks++; $global:StopWaitChecks -lt 5 }
        $r | Should Be $true
        $global:StopWaitChecks | Should Be 5
    }

    It 'echoue seulement apres le delai quand le processus ne disparait jamais' {
        $r = Wait-GdSServerGone -IsRunning { $global:StopWaitChecks++; $true } -TimeoutSeconds 30
        $r | Should Be $false
        $global:StopWaitChecks | Should Be 15
    }

    It 'reussit des la premiere verification quand le processus est deja parti' {
        $r = Wait-GdSServerGone -IsRunning { $global:StopWaitChecks++; $false }
        $r | Should Be $true
        $global:StopWaitChecks | Should Be 1
    }
}
