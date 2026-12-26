<#
  Tests Pester - demarrage groupe en deux vagues (2026-09-25).

  Historique : 11 cartes ARK lancees d'un coup -> l'anticrash en a tue 8 en plein chargement ;
  puis un demarrage un par un en attendant chaque serveur prenait plus de 40 min. Regle voulue par
  l'utilisateur : 5 serveurs, attendre qu'ils repondent (5 min max, 2026-11-08), les autres, puis
  verifier pendant 10 min max qu'ils repondent.
  Tout est mocke : aucun vrai serveur, processus ou RCON.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - Start-GdSAllServersOfGame (deux vagues + confirmation)' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { @('A', 'B', 'C', 'D', 'E', 'F', 'G') }
    Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
        param($ServerName)
        [PSCustomObject]@{ Config = [PSCustomObject]@{ Name = $ServerName }; Entry = [PSCustomObject]@{ Name = $ServerName; Game = 'ArkAscended' } }
    }
    Mock -CommandName Get-GdSGameAdapterForEntry -ModuleName GdSJeuxCore -MockWith {
        [PSCustomObject]@{ TestResponsive = { param($cfg) $global:Stagger_Events.Add("probe:$($cfg.Name)"); $cfg.Name -notin $global:Stagger_NeverReady } }
    }

    BeforeEach {
        $global:Stagger_Events = New-Object System.Collections.Generic.List[string]
        $global:Stagger_NeverReady = @()
        $global:Stagger_FailOn = ''
        $global:Stagger_Running = @()
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ Running = ($ServerName -in $global:Stagger_Running) } }
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith { param($Seconds) $global:Stagger_Events.Add("sleep:$Seconds") }
        Mock -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            $global:Stagger_Events.Add("start:$ServerName")
            [PSCustomObject]@{ ServerName = $ServerName; Success = ($ServerName -ne $global:Stagger_FailOn); Message = 'x' }
        }
    }

    It 'demarre 5 serveurs puis les autres des que les 5 repondent' {
        Start-GdSAllServersOfGame -Game 'ArkAscended' -ConfirmMinutes 0 | Out-Null

        (@($global:Stagger_Events | Where-Object { $_ -notlike 'probe:*' }) -join ',') | Should Be 'start:A,start:B,start:C,start:D,start:E,sleep:30,start:F,start:G'
        (@($global:Stagger_Events | Where-Object { $_ -like 'probe:*' } | Sort-Object) -join ',') | Should Be 'probe:A,probe:B,probe:C,probe:D,probe:E'
    }

    It 'attend la derniere carte de la vague 1 avant de lancer la vague 2' {
        $global:Stagger_NeverReady = @('E')
        $global:Stagger_Sleeps = 0
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith {
            param($Seconds)
            $global:Stagger_Sleeps++
            if ($global:Stagger_Sleeps -ge 3) { $global:Stagger_NeverReady = @() }
            $global:Stagger_Events.Add("sleep:$Seconds")
        }
        Start-GdSAllServersOfGame -Game 'ArkAscended' -ConfirmMinutes 0 | Out-Null

        (@($global:Stagger_Events | Where-Object { $_ -notlike 'probe:*' }) -join ',') | Should Be 'start:A,start:B,start:C,start:D,start:E,sleep:30,sleep:30,sleep:30,start:F,start:G'
    }

    It 'lance la vague 2 apres 5 min au plus si une carte ne repond jamais' {
        $global:Stagger_NeverReady = @('C')
        Start-GdSAllServersOfGame -Game 'ArkAscended' -ConfirmMinutes 0 | Out-Null

        $iF = $global:Stagger_Events.IndexOf('start:F')
        @($global:Stagger_Events[0..$iF] | Where-Object { $_ -eq 'sleep:30' }).Count | Should Be 10
    }

    It 'n attend pas une carte dont le lancement a echoue' {
        $global:Stagger_FailOn = 'A'
        Start-GdSAllServersOfGame -Game 'ArkAscended' -ConfirmMinutes 0 | Out-Null

        @($global:Stagger_Events | Where-Object { $_ -eq 'probe:A' }).Count | Should Be 0
        $global:Stagger_Events -contains 'start:F' | Should Be $true
    }

    It '-BatchDelayMinutes 0 lance tout sans attendre' {
        Start-GdSAllServersOfGame -Game 'ArkAscended' -BatchDelayMinutes 0 -ConfirmMinutes 0 | Out-Null

        @($global:Stagger_Events | Where-Object { $_ -like 'sleep:*' }).Count | Should Be 0
    }

    It 'verifie ensuite que tout repond et s arrete des que c est le cas' {
        $r = @(Start-GdSAllServersOfGame -Game 'ArkAscended')

        @($r | Where-Object Phase -eq 'Start').Count | Should Be 7
        $confirms = @($r | Where-Object Phase -eq 'Confirm')
        $confirms.Count | Should Be 7
        @($confirms | Where-Object Ready).Count | Should Be 7
        # Un tour d'attente de la vague 1 et un tour de verification finale : tout repond au premier essai.
        @($global:Stagger_Events | Where-Object { $_ -eq 'sleep:30' }).Count | Should Be 2
    }

    It 'signale sans bloquer un serveur qui ne repond pas apres 10 min (et ne l arrete pas)' {
        $global:Stagger_NeverReady = @('C')
        $r = @(Start-GdSAllServersOfGame -Game 'ArkAscended')

        $c = $r | Where-Object { $_.Phase -eq 'Confirm' -and $_.ServerName -eq 'C' }
        $c.Ready | Should Be $false
        $c.Message | Should Match '10 min'
        # C est dans la vague 1 : 10 attentes (5 min) puis 20 verifications (10 min) au plus.
        @($global:Stagger_Events | Where-Object { $_ -eq 'sleep:30' }).Count | Should Be 30
    }

    It 'ne verifie pas un serveur dont le demarrage a echoue' {
        $global:Stagger_FailOn = 'A'
        $r = @(Start-GdSAllServersOfGame -Game 'ArkAscended')

        @($r | Where-Object { $_.Phase -eq 'Confirm' -and $_.ServerName -eq 'A' }).Count | Should Be 0
        @($global:Stagger_Events | Where-Object { $_ -eq 'probe:A' }).Count | Should Be 0
    }

    It 'saute un serveur deja en marche (OK, verifie) sans lui donner une place dans la vague' {
        $global:Stagger_Running = @('A', 'B')
        $r = @(Start-GdSAllServersOfGame -Game 'ArkAscended' -ConfirmMinutes 0)

        ($global:Stagger_Events -join ',') | Should Be 'start:C,start:D,start:E,start:F,start:G'
        @($r | Where-Object { $_.Success }).Count | Should Be 7
        ($r | Where-Object ServerName -eq 'A').Message | Should Match 'Deja en marche'
    }

    It 'n envoie aucun webhook sans -AnnounceOnline' {
        Mock -CommandName Send-GdSBulkOnlineAnnouncement -ModuleName GdSJeuxCore -MockWith { }
        Start-GdSAllServersOfGame -Game 'ArkAscended' | Out-Null

        Assert-MockCalled -CommandName Send-GdSBulkOnlineAnnouncement -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'avec -AnnounceOnline, annonce a la fin avec les serveurs confirmes' {
        $global:Stagger_NeverReady = @('C')
        Mock -CommandName Send-GdSBulkOnlineAnnouncement -ModuleName GdSJeuxCore -MockWith {
            param($Game, $OnlineNames, $TotalCount)
            $global:Stagger_Announce = "$($OnlineNames.Count)/$TotalCount"
        }
        Start-GdSAllServersOfGame -Game 'ArkAscended' -AnnounceOnline | Out-Null

        $global:Stagger_Announce | Should Be '6/7'
    }

    It '-ServerNames limite aux serveurs demandes de ce jeu' {
        Start-GdSAllServersOfGame -Game 'ArkAscended' -ServerNames @('B', 'Z') -ConfirmMinutes 0 | Out-Null

        ($global:Stagger_Events -join ',') | Should Be 'start:B'
    }
}

Describe 'GdSJeuxCore - Invoke-GdSBulkStopRestart (arret parallele puis redemarrage en vagues)' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { @('A', 'B', 'C') }

    It 'relance seulement les serveurs "Restart" bien arretes, via Start-GdSAllServersOfGame' {
        Mock -CommandName Stop-GdSServersParallel -ModuleName GdSJeuxCore -MockWith {
            param($Names)
            $global:Stagger_Stopped = @($Names)
            foreach ($n in $Names) { [PSCustomObject]@{ Phase = 'Stop'; ServerName = $n; Success = ($n -ne 'B'); Message = 'm' } }
        }
        Mock -CommandName Start-GdSAllServersOfGame -ModuleName GdSJeuxCore -MockWith {
            param($Game, $ServerNames)
            $global:Stagger_Restarted = @($ServerNames)
        }

        $r = @(Invoke-GdSBulkStopRestart -Game 'ArkAscended' -StopNames @('C') -RestartNames @('A', 'B', 'X'))

        # 'X' n'est pas un serveur de ce jeu : jamais arrete ni relance.
        ($global:Stagger_Stopped -join ',') | Should Be 'C,A,B'
        @($r | Where-Object Phase -eq 'Stop').Count | Should Be 3
        ($global:Stagger_Restarted -join ',') | Should Be 'A'
    }
}

Describe 'GdSJeuxCore - Send-GdSBulkOnlineAnnouncement (webhook fin de demarrage)' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Get-GdSArkClusterDiscordConfig -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ WebhookUrl = 'x'; OnlineImagePath = 'img.png' } }

    BeforeEach {
        $global:Stagger_Msgs = New-Object System.Collections.Generic.List[string]
        Mock -CommandName Send-GdSArkClusterDiscordMessage -ModuleName GdSJeuxCore -MockWith { param($Message, $Kind, $ImagePath) $global:Stagger_Msgs.Add("$Kind|$Message|$ImagePath") }
        Mock -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -MockWith { param($Message, $Kind, $ImagePath, $ServerName) $global:Stagger_Msgs.Add("$Kind|$ServerName") }
    }

    It 'ARK : un seul message cluster "tous de retour en ligne" avec l image en ligne' {
        Send-GdSBulkOnlineAnnouncement -Game 'ArkAscended' -OnlineNames @('A', 'B', 'C') -TotalCount 3

        $global:Stagger_Msgs.Count | Should Be 1
        $global:Stagger_Msgs[0] | Should Be 'Online|Les 3 serveurs ARK sont de retour en ligne !|img.png'
    }

    It 'ARK : message partiel X/N si certains ne repondent pas encore' {
        Send-GdSBulkOnlineAnnouncement -Game 'ArkAscended' -OnlineNames @('A', 'B') -TotalCount 3

        $global:Stagger_Msgs[0] | Should Match '^Online\|2/3 serveurs ARK sont en ligne'
    }

    It 'rien n est envoye si aucun serveur ne repond' {
        Send-GdSBulkOnlineAnnouncement -Game 'ArkAscended' -OnlineNames @() -TotalCount 3

        $global:Stagger_Msgs.Count | Should Be 0
    }

    It 'autre jeu : message "en ligne" par serveur confirme, sur son propre webhook' {
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Config = [PSCustomObject]@{ Discord = [PSCustomObject]@{ OnlineImagePath = '' } } } }
        Send-GdSBulkOnlineAnnouncement -Game 'Palworld' -OnlineNames @('P1', 'P2') -TotalCount 2

        ($global:Stagger_Msgs -join ',') | Should Be 'Online|P1,Online|P2'
    }
}

Remove-Variable -Name Stagger_Msgs,Stagger_Announce -Scope Global -ErrorAction SilentlyContinue
Remove-Variable -Name Stagger_Events,Stagger_NeverReady,Stagger_FailOn,Stagger_Restarted,Stagger_Stopped,Stagger_Running,Stagger_Sleeps -Scope Global -ErrorAction SilentlyContinue
