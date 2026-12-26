<#
  Tests Pester pour Watch-GdSAntiCrash (GdSJeuxCore.psm1) - fonction appelee periodiquement par la
  tache planifiee Windows "PalworldManager-AntiCrash" pour redemarrer le serveur reel en cas de
  plantage/gel. Jamais testee jusqu'ici (voir audit Phase 3, ROADMAP.md, 2026-08-31) alors qu'elle
  declenche un vrai redemarrage en production - c'est le risque que ces tests couvrent.

  Meme convention Pester 3.4 que Tests\GdSJeuxCore.For.Tests.ps1 : Mock -ModuleName n'a AUCUNE
  fermeture sur les variables locales/$script: du fichier de test (seules les $global: traversent),
  donc tout etat dynamique passe par $global:GdSTest_*.

  Isolation : Get-GdSServersRegistry, Get-CimInstance, Get-GdSServerDataPath, Invoke-PalApi,
  Start-GdSServer, Restart-GdSServer, Send-GdSAnnouncement, Wait-GdSServerOnlineAndAnnounce et
  Save-GdSServersRegistry sont tous mockes - aucun vrai processus, appel REST, fichier d'etat du
  VRAI projet ou redemarrage n'est jamais declenche par ces tests.

  PIEGE REEL TROUVE EN ECRIVANT CES TESTS (le meme bug que celui documente sur
  Set-GdSActiveServerInProcess, retrouve independamment ici) : Get-GdSActiveServerName met le nom
  du serveur actif en cache dans $script:ActiveServerName pour tout le processus. Si un It change
  juste $global:GdSTest_Registry (via Set-TestRegistry) SANS re-epingler explicitement le nouveau
  nom, le cache perime ne correspond plus a aucune entree du nouveau registre mocke -
  Get-GdSActiveServerEntry declenche alors son garde-fou de fallback ET APPELLE POUR DE VRAI
  Save-GdSServersRegistry (chemin fige sur le vrai servers.json du depot, independant du mock de
  lecture) - ce qui a REELLEMENT ecrase le servers.json du projet avec le registre de test le temps
  d'ecrire ce fichier. Corrige par deux filets superposes : Save-GdSServersRegistry mockee (aucune
  ecriture disque possible quoi qu'il arrive) ET chaque It appelle Set-GdSActiveServerInProcess
  pour epingler explicitement son profil - exactement comme le font Invoke-AntiCrash.ps1 et les 7
  autres scripts de tache planifiee en production.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:GdSTest_Root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPesterAntiCrash_" + [guid]::NewGuid().ToString('N'))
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

function Set-TestProcesses {
    param([array]$Processes = @())
    $global:GdSTest_Processes = @($Processes)
}

function New-TestProcess {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$ExecutablePath, [int]$ProcessId = 1, [datetime]$CreationDate = (Get-Date))
    [PSCustomObject]@{ Name = $Name; ExecutablePath = $ExecutablePath; ProcessId = $ProcessId; CreationDate = $CreationDate }
}

function Get-TestAntiCrashState {
    $path = Join-Path $global:GdSTest_StateDir 'anticrash_state.json'
    if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } else { $null }
}

Describe 'GdSJeuxCore - Watch-GdSAntiCrash (audit Phase 3, 2026-08-31)' {

    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Registry }
    Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Processes }
    Mock -CommandName Get-GdSServerDataPath -ModuleName GdSJeuxCore -MockWith {
        param($FileName)
        Join-Path $global:GdSTest_StateDir $FileName
    }
    Mock -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Wait-GdSServerOnlineAndAnnounce -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Start-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true } }
    Mock -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true } }
    Mock -CommandName Save-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { }

    BeforeEach {
        InModuleScope GdSJeuxCore {
            $script:ProcessSnapshotCache = $null
            $script:ActiveServerName = $null
            $script:ActiveServerNameIsPinned = $false
        }
        Set-TestProcesses @()
        Remove-Item -LiteralPath (Join-Path $global:GdSTest_StateDir 'anticrash_state.json') -ErrorAction SilentlyContinue
        # Sans ce nettoyage, un verrou/marqueur cree par un It precedent (les deux partagent le
        # meme $global:GdSTest_StateDir, vu que Get-GdSServerDataPath est mocke sur un chemin fixe
        # plutot que par profil) reste present et fausse silencieusement les tests suivants - bug
        # reel trouve en ecrivant les tests "Redemarrage programme en cours"/"Arret volontaire".
        Remove-Item -LiteralPath (Join-Path $global:GdSTest_StateDir 'scheduledrestart.lock') -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $global:GdSTest_StateDir 'intentional-stop.flag') -ErrorAction SilentlyContinue
    }

    Context 'Serveur en ligne et repond' {
        It "renvoie Action=OK, remet le compteur a 0 et n'agit jamais" {
            $serverDir = Join-Path $global:GdSTest_Root 'OK\install'
            $entry = New-TestRegistryEntry -Name 'OK' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 2 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'OK'
            Set-GdSActiveServerInProcess -Name 'OK'
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe'))
            Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ ok = $true } }

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'OK'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            (Get-TestAntiCrashState).ConsecutiveFailures | Should Be 0
        }
    }

    Context 'Sous le seuil de redemarrage' {
        It "n'agit pas et se contente d'incrementer le compteur" {
            $serverDir = Join-Path $global:GdSTest_Root 'SousSeuil\install'
            $entry = New-TestRegistryEntry -Name 'SousSeuil' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 3 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'SousSeuil'
            Set-GdSActiveServerInProcess -Name 'SousSeuil'
            Set-TestProcesses @()

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Waiting'
            $r.Failures | Should Be 1
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }

    Context 'Seuil atteint - processus absent' {
        It 'demarre le serveur (pas un redemarrage) et annonce l incident' {
            $serverDir = Join-Path $global:GdSTest_Root 'Absent\install'
            $entry = New-TestRegistryEntry -Name 'Absent' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Absent'
            Set-GdSActiveServerInProcess -Name 'Absent'
            Set-TestProcesses @()

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Restarted'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
            (Get-TestAntiCrashState).ConsecutiveFailures | Should Be 0
            (Get-TestAntiCrashState).LastRestartAt | Should Not BeNullOrEmpty
        }
    }

    Context 'Seuil atteint - processus present mais ne repond pas' {
        It 'redemarre (le processus existe deja, ce n est pas un simple demarrage)' {
            $serverDir = Join-Path $global:GdSTest_Root 'Fige\install'
            $entry = New-TestRegistryEntry -Name 'Fige' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Fige'
            Set-GdSActiveServerInProcess -Name 'Fige'
            # Demarre depuis 1h : hors du delai de grace au demarrage (voir Context suivant).
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe') -CreationDate (Get-Date).AddHours(-1))
            Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith { throw 'API ne repond pas' }

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Restarted'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }

    Context 'Delai de grace au demarrage (incident 2026-09-25)' {
        It "ne compte pas d'echec pour un serveur qui charge encore (processus recent, ne repond pas)" {
            # 11 cartes ARK lancees ensemble ont mis > 10 min a repondre : l'anticrash en a tue 8
            # en plein chargement. Un processus jeune qui ne repond pas encore = chargement.
            $serverDir = Join-Path $global:GdSTest_Root 'Charge\install'
            $entry = New-TestRegistryEntry -Name 'Charge' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Charge'
            Set-GdSActiveServerInProcess -Name 'Charge'
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe') -CreationDate (Get-Date).AddMinutes(-5))
            Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith { throw 'pas encore pret' }

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Skipped'
            $r.Reason | Should Match 'Demarrage en cours'
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Get-TestAntiCrashState | Should Be $null
        }

        It "respecte StartupGraceMinutes du profil (0 = pas de grace)" {
            $serverDir = Join-Path $global:GdSTest_Root 'SansGrace\install'
            $entry = New-TestRegistryEntry -Name 'SansGrace' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1; StartupGraceMinutes = 0 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'SansGrace'
            Set-GdSActiveServerInProcess -Name 'SansGrace'
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe') -CreationDate (Get-Date).AddMinutes(-5))
            Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith { throw 'bloque' }

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Restarted'
        }

        It "Clear-GdSIntentionalStopFlag (appele a chaque demarrage) remet le compteur d'echecs a 0" {
            $entry = New-TestRegistryEntry -Name 'Compteur' -ConfigFields @{ AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 3 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Compteur'
            Set-GdSActiveServerInProcess -Name 'Compteur'
            [PSCustomObject]@{ ConsecutiveFailures = 2; LastRestartAt = 'x' } | ConvertTo-Json |
                Set-Content -LiteralPath (Join-Path $global:GdSTest_StateDir 'anticrash_state.json') -Encoding UTF8

            Clear-GdSIntentionalStopFlag

            (Get-TestAntiCrashState).ConsecutiveFailures | Should Be 0
            (Get-TestAntiCrashState).LastRestartAt | Should Be 'x'
        }
    }

    Context 'Redemarrage programme en cours (verrou scheduledrestart.lock)' {
        It "ne fait rien et n'incremente pas le compteur tant que le verrou est recent" {
            # Course reelle constatee le 2026-09-06 : le redemarrage programme de 5h00 (mise a jour
            # SteamCMD + arret + relance, plusieurs minutes) et l'anticrash (verifie toutes les 2
            # minutes independamment) redemarraient le MEME serveur en meme temps, chacun
            # interpretant la fenetre de transition de l'autre comme un vrai plantage.
            $serverDir = Join-Path $global:GdSTest_Root 'EnRedemarrage\install'
            $entry = New-TestRegistryEntry -Name 'EnRedemarrage' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'EnRedemarrage'
            Set-GdSActiveServerInProcess -Name 'EnRedemarrage'
            Set-TestProcesses @()
            New-Item -ItemType File -Path (Join-Path $global:GdSTest_StateDir 'scheduledrestart.lock') -Force | Out-Null

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Skipped'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Send-GdSAnnouncement -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Get-TestAntiCrashState | Should Be $null
        }

        It "ignore un verrou perime (filet de securite, redemarrage programme jamais nettoye)" {
            $serverDir = Join-Path $global:GdSTest_Root 'VerrouPerime\install'
            $entry = New-TestRegistryEntry -Name 'VerrouPerime' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'VerrouPerime'
            Set-GdSActiveServerInProcess -Name 'VerrouPerime'
            Set-TestProcesses @()
            $lockPath = Join-Path $global:GdSTest_StateDir 'scheduledrestart.lock'
            New-Item -ItemType File -Path $lockPath -Force | Out-Null
            (Get-Item -LiteralPath $lockPath).LastWriteTime = (Get-Date).AddMinutes(-30)

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Restarted'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }

    Context 'Arret volontaire (marqueur intentional-stop.flag)' {
        It "ne fait rien tant que le marqueur d'arret volontaire est present" {
            # Bug reel constate le 2026-09-06, meme famille que le verrou de redemarrage
            # programme : arreter un serveur expres (bouton Arreter, arret groupe...) faisait
            # croire a l'anticrash que le serveur avait plante, qui le relancait tout seul
            # quelques minutes plus tard - impossible de laisser un serveur eteint volontairement.
            $serverDir = Join-Path $global:GdSTest_Root 'ArretVolontaire\install'
            $entry = New-TestRegistryEntry -Name 'ArretVolontaire' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArretVolontaire'
            Set-GdSActiveServerInProcess -Name 'ArretVolontaire'
            Set-TestProcesses @()
            New-Item -ItemType File -Path (Join-Path $global:GdSTest_StateDir 'intentional-stop.flag') -Force | Out-Null

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Skipped'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Get-TestAntiCrashState | Should Be $null
        }

        It "n'expire jamais tout seul (contrairement au verrou de redemarrage programme)" {
            $serverDir = Join-Path $global:GdSTest_Root 'ArretVieux\install'
            $entry = New-TestRegistryEntry -Name 'ArretVieux' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 1 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArretVieux'
            Set-GdSActiveServerInProcess -Name 'ArretVieux'
            Set-TestProcesses @()
            $flagPath = Join-Path $global:GdSTest_StateDir 'intentional-stop.flag'
            New-Item -ItemType File -Path $flagPath -Force | Out-Null
            (Get-Item -LiteralPath $flagPath).LastWriteTime = (Get-Date).AddDays(-2)

            $r = Watch-GdSAntiCrash

            $r.Action | Should Be 'Skipped'
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }

    Context 'Apres un redemarrage declenche' {
        It "repart a 1 (pas de boucle de redemarrage) si l echec continue juste apres" {
            # Seuil=2 expres : avec seuil=1 un redemarrage se declenche a CHAQUE appel en echec,
            # ce qui ne permettrait jamais d'observer un retour a 'Waiting' et ne prouverait rien
            # sur la remise a zero du compteur (piege trouve en ecrivant ce test).
            $serverDir = Join-Path $global:GdSTest_Root 'PasDeBoucle\install'
            $entry = New-TestRegistryEntry -Name 'PasDeBoucle' -ConfigFields @{ ServerDir = $serverDir; AntiCrash = @{ ConsecutiveFailuresBeforeRestart = 2 } }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'PasDeBoucle'
            Set-GdSActiveServerInProcess -Name 'PasDeBoucle'
            Set-TestProcesses @()

            $first = Watch-GdSAntiCrash
            $second = Watch-GdSAntiCrash
            $third = Watch-GdSAntiCrash

            $first.Action | Should Be 'Waiting'
            $second.Action | Should Be 'Restarted'
            $third.Action | Should Be 'Waiting'
            $third.Failures | Should Be 1
            Assert-MockCalled -CommandName Start-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }
}

Remove-Item -LiteralPath $global:GdSTest_Root -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name GdSTest_Root, GdSTest_StateDir, GdSTest_Registry, GdSTest_Processes -Scope Global -ErrorAction SilentlyContinue
