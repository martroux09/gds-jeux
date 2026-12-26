<#
  Tests Pester pour les fonctions "For" de GdSJeuxCore.psm1 (Get-GdSConfigFor, Start/Stop-GdSServerFor,
  Get-GdSServerStatusFor/ReadyStateFor, Get-GdSServerNamesForGame, Update-GdSAllServersOfGame,
  Get-GdSScheduledTaskCached) - la famille de fonctions ajoutee le 2026-08-30 pour permettre des
  actions "vraiment paralleles" sur plusieurs serveurs sans jamais toucher $script:ActiveServerName
  ni le fichier servers.json partage (voir CHANGELOG.md, sections 2026-08-30).

  Ecrits pour Pester 3.4 (seule version installee sur cette machine) : Mock ne peut etre appele
  qu'A L'INTERIEUR d'un bloc Describe (contrainte Pester 3.4) - tout le fichier est donc UN SEUL
  Describe englobant, avec des Context pour chaque fonction testee plutot que plusieurs Describe
  au top-niveau.

  PIEGE PESTER 3.4 TROUVE EN ECRIVANT CES TESTS (documente ici pour ne pas le re-decouvrir plus
  tard) : un scriptblock `-MockWith` pour un mock `-ModuleName` s'execute dans le scope du MODULE
  cible, sans AUCUNE fermeture (closure) sur les variables locales OU $script: du fichier de test -
  meme une variable assignee juste avant le Mock ressort $null a l'interieur du -MockWith (verifie
  par test isole avant d'ecrire la suite ci-dessous). Seules les variables $global: traversent
  correctement cette frontiere de scope. D'ou le pattern utilise partout ici : les mocks lisent
  $global:GdSTest_* (definis une seule fois en haut), et chaque It modifie juste la VALEUR de ces
  variables globales plutot que de re-declarer un Mock avec des donnees en dur.

  Isolation : AUCUN de ces tests ne touche le vrai servers.json ni les vrais serveurs (Palworld de
  production, les 10 ARK geres par ASADedicatedManager). Get-GdSServersRegistry est systematiquement
  mockee ; les config.json pointes par le registre de test sont de VRAIS fichiers, mais dans un
  dossier temporaire jetable (nettoye a la fin du fichier). Get-CimInstance/Get-Service/
  Start-Process/Get-ScheduledTask sont mockees : aucun vrai processus, service ou tache planifiee
  n'est jamais demarre/arrete/interroge par ces tests.

  Plusieurs tests encodent directement un bug REEL trouve et corrige le 2026-08-30 (voir les
  commentaires "REGRESSION" sur chaque It) - le but est qu'un futur changement qui les
  reintroduirait fasse echouer ces tests immediatement.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:GdSTest_Root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPesterTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:GdSTest_Root -Force | Out-Null

function New-TestConfigFile {
    <# Ecrit un VRAI fichier config.json de test (pas un mock) et renvoie son chemin absolu -
       Get-GdSConfigFor accepte un ConfigPath absolu tel quel (voir son code), donc les tests
       n'ont jamais besoin de toucher au vrai layout du projet (servers\<Nom>\config.json). #>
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
        [switch]$Closed,
        [switch]$Sandbox,
        [hashtable]$ConfigFields = @{}
    )
    $configPath = New-TestConfigFile -Name $Name -Fields $ConfigFields
    [PSCustomObject]@{ Name = $Name; ConfigPath = $configPath; IsDefault = $false; Game = $Game; Closed = [bool]$Closed; Sandbox = [bool]$Sandbox }
}

function Set-TestRegistry {
    <# Definit le registre que le mock de Get-GdSServersRegistry doit renvoyer - voir la note sur
       le piege Pester 3.4 en haut du fichier : passe par $global: expres.
       -Servers PAS Mandatory : un parametre de type [array] marque Mandatory refuse un
       argument @() (tableau vide) comme "aucune valeur fournie" avec certains lieurs de
       parametres - trouve en testant (ParameterBindingValidationException des le premier
       appel avec Servers=@()). #>
    param([array]$Servers = @(), [string]$ActiveServer = 'Placeholder')
    $global:GdSTest_Registry = [PSCustomObject]@{ Servers = @($Servers); ActiveServer = $ActiveServer }
}

function Set-TestProcesses {
    <# Definit la liste de "processus" que le mock de Get-CimInstance doit renvoyer. #>
    param([array]$Processes = @())
    $global:GdSTest_Processes = @($Processes)
}

function New-TestProcess {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$ExecutablePath, [int]$ProcessId = 1, [datetime]$CreationDate = (Get-Date))
    [PSCustomObject]@{ Name = $Name; ExecutablePath = $ExecutablePath; ProcessId = $ProcessId; CreationDate = $CreationDate }
}

Describe 'GdSJeuxCore - fonctions "For" (parallel-safe, 2026-08-30)' {

    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Registry }
    Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Processes }
    # Sans ce mock, Get-GdSServerDataPathFor (utilisee par Set/Clear-GdSIntentionalStopFlag dans
    # Stop/Start-GdSServerFor) resout un chemin RELATIF AU VRAI MODULE (Modules\..\servers\<Nom>\),
    # et ecrirait donc de vrais fichiers dans le vrai depot pendant les tests - piege de la meme
    # famille que celui documente plus haut sur Get-GdSActiveServerEntry/Save-GdSServersRegistry.
    Mock -CommandName Get-GdSServerDataPathFor -ModuleName GdSJeuxCore -MockWith {
        param($ServerName, $FileName)
        $dir = Join-Path $global:GdSTest_Root $ServerName
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Join-Path $dir $FileName
    }
    Mock -CommandName Get-Service -ModuleName GdSJeuxCore -MockWith {
        param($Name)
        if (-not $Name -and $PSBoundParameters.ContainsKey('Name')) { $Name = $PSBoundParameters['Name'] }
        if (-not $Name -and $args.Count -gt 0) { $Name = $args[0] }
        if (-not $Name -and $global:GdSTest_ServiceNameQueue -and $global:GdSTest_ServiceNameQueue.Count -gt 0) {
            $Name = $global:GdSTest_ServiceNameQueue[0]
            $global:GdSTest_ServiceNameQueue = @($global:GdSTest_ServiceNameQueue | Select-Object -Skip 1)
        }
        $global:GdSTest_LastServiceName = $Name
        if ($global:GdSTest_ServiceNames -and $global:GdSTest_ServiceNames -contains $Name) {
            return [PSCustomObject]@{ Name = $Name; Status = 'Running'; StartType = 'Automatic' }
        }
        $null
    }
    Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Id = 999 } }
    Mock -CommandName Stop-Process -ModuleName GdSJeuxCore -MockWith {}
    Mock -CommandName Stop-Service -ModuleName GdSJeuxCore -MockWith {
        param($Name)
        if (-not $Name -and $PSBoundParameters.ContainsKey('Name')) { $Name = $PSBoundParameters['Name'] }
        if (-not $Name -and $args.Count -gt 0) { $Name = $args[0] }
        $global:GdSTest_StoppedServiceNames += $Name
    }
    Mock -CommandName Set-Service -ModuleName GdSJeuxCore -MockWith {
        param($Name, $StartupType)
        if (-not $Name -and $PSBoundParameters.ContainsKey('Name')) { $Name = $PSBoundParameters['Name'] }
        if (-not $StartupType -and $PSBoundParameters.ContainsKey('StartupType')) { $StartupType = $PSBoundParameters['StartupType'] }
        if (-not $Name -and $args.Count -gt 0) { $Name = $args[0] }
        if (-not $Name) { $Name = $global:GdSTest_LastServiceName }
        $global:GdSTest_SetServiceCalls += [PSCustomObject]@{ Name = $Name; StartupType = [string]$StartupType }
    }
    Mock -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
        param($TaskName)
        if (-not $TaskName -and $PSBoundParameters.ContainsKey('TaskName')) { $TaskName = $PSBoundParameters['TaskName'] }
        if (-not $TaskName -and $args.Count -gt 0) { $TaskName = $args[0] }
        if ($global:GdSTest_ScheduledTaskNames -and $global:GdSTest_ScheduledTaskNames -contains $TaskName) {
            return [PSCustomObject]@{ TaskName = $TaskName; State = 'Ready' }
        }
        @()
    }
    Mock -CommandName Disable-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
        param($TaskName)
        if (-not $TaskName -and $PSBoundParameters.ContainsKey('TaskName')) { $TaskName = $PSBoundParameters['TaskName'] }
        if (-not $TaskName -and $args.Count -gt 0) { $TaskName = $args[0] }
        $global:GdSTest_DisabledTaskNames += $TaskName
        [PSCustomObject]@{ TaskName = $TaskName; State = 'Disabled' }
    }
    Mock -CommandName Enable-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
        param($TaskName)
        if (-not $TaskName -and $PSBoundParameters.ContainsKey('TaskName')) { $TaskName = $PSBoundParameters['TaskName'] }
        if (-not $TaskName -and $args.Count -gt 0) { $TaskName = $args[0] }
        $global:GdSTest_EnabledTaskNames += $TaskName
        [PSCustomObject]@{ TaskName = $TaskName; State = 'Ready' }
    }
    Mock -CommandName Set-GdSActiveServer -ModuleName GdSJeuxCore -MockWith {}

    Context 'Get-GdSConfigFor' {

        BeforeEach { Set-TestRegistry -Servers @() }

        It "leve une exception pour un profil absent du registre" {
            { Get-GdSConfigFor -ServerName 'Inexistant' } | Should Throw
        }

        It "leve une exception si le fichier config.json resolu n'existe pas sur disque" {
            $entry = [PSCustomObject]@{ Name = 'Fantome'; ConfigPath = (Join-Path $global:GdSTest_Root 'nexistepas.json'); IsDefault = $false; Game = 'Palworld' }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Fantome'
            { Get-GdSConfigFor -ServerName 'Fantome' } | Should Throw
        }

        It "renvoie la config ET l'entree pour un profil valide" {
            $entry = New-TestRegistryEntry -Name 'Valide' -Game 'ArkAscended'
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Valide'
            $result = Get-GdSConfigFor -ServerName 'Valide'
            $result.Entry.Name | Should Be 'Valide'
            $result.Entry.Game | Should Be 'ArkAscended'
            $result.Config.ServerDir | Should Not BeNullOrEmpty
        }
    }

    Context 'Get-GdSServerNamesForGame' {

        It "ne renvoie que les serveurs du jeu demande" {
            $pal = New-TestRegistryEntry -Name 'PalA' -Game 'Palworld'
            $ark1 = New-TestRegistryEntry -Name 'ArkA' -Game 'ArkAscended'
            $ark2 = New-TestRegistryEntry -Name 'ArkB' -Game 'ArkAscended'
            Set-TestRegistry -Servers @($pal, $ark1, $ark2) -ActiveServer 'PalA'

            $names = @(Get-GdSServerNamesForGame -Game 'ArkAscended')

            $names.Count | Should Be 2
            ($names -contains 'ArkA') | Should Be $true
            ($names -contains 'ArkB') | Should Be $true
            ($names -contains 'PalA') | Should Be $false
        }

        It "retombe sur 'Palworld' quand le champ Game est absent/vide (retro-compatibilite)" {
            $legacy = New-TestRegistryEntry -Name 'Ancien' -Game ''
            Set-TestRegistry -Servers @($legacy) -ActiveServer 'Ancien'

            $names = @(Get-GdSServerNamesForGame -Game 'Palworld')

            ($names -contains 'Ancien') | Should Be $true
        }

        It "REGRESSION 2026-08-30 : exclut les profils fermes (Closed=true) du perimetre des actions groupees" {
            # Bug reel trouve en testant : les actions groupees (Demarrer/Arreter/Mettre a jour
            # tout) pouvaient toucher un profil que l'utilisateur avait volontairement ferme via
            # le "x" d'un onglet - violation du contrat de Set-GdSProfileClosed. Corrige en
            # filtrant -not $_.Closed.
            $open = New-TestRegistryEntry -Name 'Ouvert' -Game 'ArkAscended'
            $closed = New-TestRegistryEntry -Name 'Ferme' -Game 'ArkAscended' -Closed
            Set-TestRegistry -Servers @($open, $closed) -ActiveServer 'Ouvert'

            $names = @(Get-GdSServerNamesForGame -Game 'ArkAscended')

            ($names -contains 'Ouvert') | Should Be $true
            ($names -contains 'Ferme') | Should Be $false
        }

        It 'exclut les profils sandbox des actions groupees sauf demande explicite' {
            $prod = New-TestRegistryEntry -Name 'Prod' -Game 'Palworld'
            $sandbox = New-TestRegistryEntry -Name 'BacASable' -Game 'Palworld' -Sandbox
            Set-TestRegistry -Servers @($prod, $sandbox) -ActiveServer 'Prod'

            $normal = @(Get-GdSServerNamesForGame -Game 'Palworld')
            $avecSandbox = @(Get-GdSServerNamesForGame -Game 'Palworld' -IncludeSandbox)

            ($normal -contains 'Prod') | Should Be $true
            ($normal -contains 'BacASable') | Should Be $false
            ($avecSandbox -contains 'BacASable') | Should Be $true
        }
    }

    Context 'Get-GdSServerStatusFor' {

        BeforeEach {
            InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }
            Set-TestProcesses @()
        }

        It "renvoie Running=false et ProcessId=null pour un profil absent du registre" {
            Set-TestRegistry -Servers @()
            $status = Get-GdSServerStatusFor -ServerName 'Inconnu'
            $status.Running | Should Be $false
            $status.ProcessId | Should Be $null
        }

        It "renvoie Running=false quand aucun processus ne correspond au ServerDir" {
            $entry = New-TestRegistryEntry -Name 'ArretePourVrai' -Game 'Palworld'
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArretePourVrai'
            $status = Get-GdSServerStatusFor -ServerName 'ArretePourVrai'
            $status.Running | Should Be $false
        }

        It "renvoie Running=true avec le bon ProcessId/StartTime quand un processus correspondant existe" {
            $serverDir = Join-Path $global:GdSTest_Root 'EnMarche\install'
            $entry = New-TestRegistryEntry -Name 'EnMarche' -Game 'Palworld' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'EnMarche'
            $fakeStart = (Get-Date).AddMinutes(-5)
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe') -ProcessId 4242 -CreationDate $fakeStart)

            $status = Get-GdSServerStatusFor -ServerName 'EnMarche'

            $status.Running | Should Be $true
            $status.ProcessId | Should Be 4242
            $status.StartTime | Should Be $fakeStart
        }
    }

    Context 'Get-GdSServerReadyStateFor' {

        BeforeEach {
            InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }
            Set-TestProcesses @()
        }

        It "renvoie 'Stopped' quand le serveur n'est pas demarre" {
            $entry = New-TestRegistryEntry -Name 'Arrete' -Game 'ArkAscended'
            Set-TestRegistry -Servers @($entry) -ActiveServer 'Arrete'
            Get-GdSServerReadyStateFor -ServerName 'Arrete' | Should Be 'Stopped'
        }

        It "renvoie 'Ready' des que le processus tourne pour un jeu SANS ReadyLogPattern (Palworld)" {
            $serverDir = Join-Path $global:GdSTest_Root 'PalReady\install'
            $entry = New-TestRegistryEntry -Name 'PalReady' -Game 'Palworld' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'PalReady'
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe'))

            Get-GdSServerReadyStateFor -ServerName 'PalReady' | Should Be 'Ready'
        }

        It "REGRESSION 2026-08-30 (faux-positif) : renvoie 'Starting', pas 'Ready', si le journal est plus ancien que le demarrage du processus meme s'il contient deja la ligne de fin de demarrage" {
            # Bug reel #1 : au tout premier test, l'etat passait 'Ready' a la SECONDE meme du
            # demarrage du processus, car le moteur ARK n'a pas encore eu le temps de basculer sur
            # un journal frais - l'ancien ShooterGame.log (avec la ligne de la session
            # PRECEDENTE) etait encore lu. Un journal dont la derniere ecriture precede le
            # demarrage du processus doit etre traite comme perime, meme s'il contient deja la
            # ligne recherchee.
            $serverDir = Join-Path $global:GdSTest_Root 'ArkStaleLog\install'
            $logDir = Join-Path $serverDir 'ShooterGame\Saved\Logs'
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            $logPath = Join-Path $logDir 'ShooterGame.log'
            Set-Content -LiteralPath $logPath -Value 'Server has completed startup and is now advertising for join.' -Encoding UTF8
            (Get-Item -LiteralPath $logPath).LastWriteTime = (Get-Date).AddMinutes(-10)

            $entry = New-TestRegistryEntry -Name 'ArkStaleLog' -Game 'ArkAscended' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArkStaleLog'
            Set-TestProcesses @(New-TestProcess -Name 'ArkAscendedServer.exe' -ExecutablePath (Join-Path $serverDir 'ArkAscendedServer.exe') -CreationDate (Get-Date))

            Get-GdSServerReadyStateFor -ServerName 'ArkStaleLog' | Should Be 'Starting'
        }

        It "renvoie 'Ready' quand le journal est ecrit APRES le demarrage du processus et contient la ligne de fin de demarrage" {
            $serverDir = Join-Path $global:GdSTest_Root 'ArkFreshReady\install'
            $logDir = Join-Path $serverDir 'ShooterGame\Saved\Logs'
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            $logPath = Join-Path $logDir 'ShooterGame.log'

            $entry = New-TestRegistryEntry -Name 'ArkFreshReady' -Game 'ArkAscended' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArkFreshReady'
            $processStart = (Get-Date).AddMinutes(-2)
            Set-TestProcesses @(New-TestProcess -Name 'ArkAscendedServer.exe' -ExecutablePath (Join-Path $serverDir 'ArkAscendedServer.exe') -CreationDate $processStart)

            Set-Content -LiteralPath $logPath -Value 'Server has completed startup and is now advertising for join.' -Encoding UTF8
            (Get-Item -LiteralPath $logPath).LastWriteTime = (Get-Date)

            Get-GdSServerReadyStateFor -ServerName 'ArkFreshReady' | Should Be 'Ready'
        }

        It "REGRESSION 2026-08-30 (faux-negatif) : renvoie 'Starting' quand le journal frais ne contient pas encore la ligne" {
            # Bug reel #2 : la 1ere correction (comparer CreationTime plutot que LastWriteTime)
            # restait bloquee sur 'Starting' meme APRES un vrai demarrage complet, car
            # CreationTime NTFS ne change pas quand le moteur tronque/reecrit le meme fichier. Le
            # code reel utilise LastWriteTime (verifie ci-dessus qu'il redevient 'Ready') - ce
            # test-ci verifie juste le cas normal "pas encore pret" avec un journal deja frais.
            $serverDir = Join-Path $global:GdSTest_Root 'ArkNotYet\install'
            $logDir = Join-Path $serverDir 'ShooterGame\Saved\Logs'
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            $logPath = Join-Path $logDir 'ShooterGame.log'

            $entry = New-TestRegistryEntry -Name 'ArkNotYet' -Game 'ArkAscended' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArkNotYet'
            $processStart = (Get-Date).AddMinutes(-1)
            Set-TestProcesses @(New-TestProcess -Name 'ArkAscendedServer.exe' -ExecutablePath (Join-Path $serverDir 'ArkAscendedServer.exe') -CreationDate $processStart)

            Set-Content -LiteralPath $logPath -Value 'Loading world...' -Encoding UTF8
            (Get-Item -LiteralPath $logPath).LastWriteTime = (Get-Date)

            Get-GdSServerReadyStateFor -ServerName 'ArkNotYet' | Should Be 'Starting'
        }

        It "renvoie 'Ready' pour Rust si le journal manque mais que RCON serverinfo repond" {
            Mock -CommandName Test-GdSUdpA2SInfoResponse -ModuleName GdSJeuxCore -MockWith { $false }
            Mock -CommandName Invoke-GdSRustRcon -ModuleName GdSJeuxCore -MockWith { '{"Hostname":"Rust Pret","Map":"Procedural Map","MaxPlayers":50}' }
            $serverDir = Join-Path $global:GdSTest_Root 'RustReadyFallback\install'
            $entry = New-TestRegistryEntry -Name 'RustReadyFallback' -Game 'Rust' -ConfigFields @{
                ServerDir    = $serverDir
                Identity     = 'RustReadyFallback'
                QueryPort    = 28017
                RCONPort     = 28016
                RconPassword = 'test'
            }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'RustReadyFallback'
            Set-TestProcesses @(New-TestProcess -Name 'RustDedicated.exe' -ExecutablePath (Join-Path $serverDir 'RustDedicated.exe') -CreationDate (Get-Date))

            Get-GdSServerReadyStateFor -ServerName 'RustReadyFallback' | Should Be 'Ready'
        }
    }

    Context 'Start-GdSServerFor / Stop-GdSServerFor' {

        BeforeEach {
            InModuleScope GdSJeuxCore { $script:ProcessSnapshotCache = $null }
            Set-TestProcesses @()
        }

        It "ne touche JAMAIS ActiveServer (invariant central de la famille 'For')" {
            $serverDir = Join-Path $global:GdSTest_Root 'JamaisActif\install'
            $entry = New-TestRegistryEntry -Name 'JamaisActif' -Game 'Palworld' -ConfigFields @{ ServerDir = $serverDir; ServiceName = 'PalworldServer_JamaisActif' }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'AutreServeur'

            Start-GdSServerFor -ServerName 'JamaisActif' | Out-Null

            # -Scope It : par defaut Assert-MockCalled compte les appels sur tout le Context/
            # Describe englobant (pas juste ce It) - piege Pester 3.4 trouve en testant (un
            # compte "2" alors qu'aucun appel n'avait lieu dans CE test precisement).
            Assert-MockCalled -CommandName Set-GdSActiveServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "renvoie Success=false et ne lance PAS de nouveau processus si le serveur tourne deja" {
            $serverDir = Join-Path $global:GdSTest_Root 'DejaEnMarche\install'
            $entry = New-TestRegistryEntry -Name 'DejaEnMarche' -Game 'Palworld' -ConfigFields @{ ServerDir = $serverDir }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'DejaEnMarche'
            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe'))

            $r = Start-GdSServerFor -ServerName 'DejaEnMarche'

            $r.Success | Should Be $false
            Assert-MockCalled -CommandName Start-Process -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It 'invalide le cache apres demarrage pour bloquer un second lancement rapproche' {
            $serverDir = Join-Path $global:GdSTest_Root 'DoubleClic\install'
            $settingsPath = Join-Path $serverDir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
            $entry = New-TestRegistryEntry -Name 'DoubleClic' -Game 'Palworld' -ConfigFields @{
                ServerDir = $serverDir
                SettingsIniPath = $settingsPath
                ServiceName = 'PalworldServer_DoubleClic'
                LaunchArgs = [PSCustomObject]@{
                    PublicLobby = $false; UsePerfThreads = $false; UseMultithreadForDS = $false
                    NoAsyncLoadingThread = $false; EnableLogging = $false
                }
            }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'DoubleClic'
            New-Item -ItemType File -Path (Join-Path $serverDir 'PalServer.exe') -Force | Out-Null
            $global:GdSTest_StartServerDir = $serverDir
            Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith {
                $global:GdSTest_Processes = @([PSCustomObject]@{
                    Name = 'PalServer.exe'
                    ExecutablePath = (Join-Path $global:GdSTest_StartServerDir 'PalServer.exe')
                    ProcessId = 999
                    CreationDate = Get-Date
                })
                [PSCustomObject]@{ Id = 999 }
            }

            $first = Start-GdSServerFor -ServerName 'DoubleClic'
            $second = Start-GdSServerFor -ServerName 'DoubleClic'

            $first.Success | Should Be $true
            $second.Success | Should Be $false
            Assert-MockCalled -CommandName Start-Process -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "Stop-GdSServerFor renvoie Success=true sans rien arreter si le serveur n'est deja pas en marche" {
            $entry = New-TestRegistryEntry -Name 'DejaArrete' -Game 'Palworld'
            Set-TestRegistry -Servers @($entry) -ActiveServer 'DejaArrete'

            $r = Stop-GdSServerFor -ServerName 'DejaArrete'

            $r.Success | Should Be $true
            Assert-MockCalled -CommandName Stop-Process -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
            Assert-MockCalled -CommandName Set-GdSActiveServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "Stop-GdSServerFor pose le marqueur d'arret volontaire, Start-GdSServerFor le retire" {
            # Bug reel corrige le 2026-09-06 : sans ce marqueur, l'anticrash croyait qu'un arret
            # volontaire (bouton Arreter, arret groupe) etait un plantage et relancait le serveur
            # tout seul quelques minutes plus tard.
            # Pas de ServiceName : passe par la branche Stop-Process (pas Stop-Service), pour que
            # notre mock puisse simuler l'arret reel en vidant $global:GdSTest_Processes - sinon
            # Get-GdSServerStatusFor voit toujours le processus "present" apres l'arret et
            # Stop-GdSServerFor renvoie Success=false (piege trouve en ecrivant ce test).
            # Sandbox=true court-circuite Test-GdSWindowsServiceExistsFor (via Test-GdSSandboxConfig)
            # pour rester sur la branche Stop-Process/Start-Process, sans avoir besoin de mocker
            # aussi Get-Service/Stop-Service/ServiceName pour ce test.
            $serverDir = Join-Path $global:GdSTest_Root 'ArretPuisDemarre\install'
            $entry = New-TestRegistryEntry -Name 'ArretPuisDemarre' -Game 'Palworld' -ConfigFields @{ ServerDir = $serverDir; Sandbox = $true }
            Set-TestRegistry -Servers @($entry) -ActiveServer 'ArretPuisDemarre'
            $flagPath = Join-Path $global:GdSTest_Root 'ArretPuisDemarre\intentional-stop.flag'
            New-Item -ItemType File -Path (Join-Path $serverDir 'PalServer.exe') -Force | Out-Null

            Set-TestProcesses @(New-TestProcess -Name 'PalServer-Win64-Shipping-Cmd.exe' -ExecutablePath (Join-Path $serverDir 'PalServer-Win64-Shipping-Cmd.exe'))
            # $global:GdSTest_Processes assigne directement (pas via Set-TestProcesses) : un
            # -MockWith pour un Mock -ModuleName s'execute dans le scope du module cible et ne voit
            # aucune fonction/variable du fichier de test, seules les $global:* traversent (piege
            # documente en tete de fichier).
            Mock -CommandName Stop-Process -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Processes = @() }
            $stopResult = Stop-GdSServerFor -ServerName 'ArretPuisDemarre'
            $stopResult.Success | Should Be $true
            Test-Path -LiteralPath $flagPath | Should Be $true

            Set-TestProcesses @()
            Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Id = 1000 } }
            $startResult = Start-GdSServerFor -ServerName 'ArretPuisDemarre'
            $startResult.Success | Should Be $true
            Test-Path -LiteralPath $flagPath | Should Be $false
        }
    }

    Context 'Update-GdSAllServersOfGame' {

        It "REGRESSION 2026-08-30 : continue le lot meme si Start-GdSServerUpdateFor leve une exception pour un serveur" {
            # Bug reel : Start-GdSServerUpdateFor LEVE une exception (serveur deja en marche) au
            # lieu de renvoyer Success=false comme Start/Stop-GdSServerFor - sans try/catch dans
            # la boucle, UN SEUL serveur en marche dans le lot faisait avorter tout le
            # ForEach-Object, les serveurs suivants n'etant jamais traites.
            $a = New-TestRegistryEntry -Name 'Casse' -Game 'ArkAscended'
            $b = New-TestRegistryEntry -Name 'Ok1' -Game 'ArkAscended'
            $c = New-TestRegistryEntry -Name 'Ok2' -Game 'ArkAscended'
            Set-TestRegistry -Servers @($a, $b, $c) -ActiveServer 'Ok1'

            Mock -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -MockWith {
                param($ServerName, [switch]$Validate)
                if ($ServerName -eq 'Casse') { throw "Arrete le serveur 'Casse' avant de lancer la mise a jour." }
                [PSCustomObject]@{ Id = 1234; ServerName = $ServerName }
            }

            $results = @(Update-GdSAllServersOfGame -Game 'ArkAscended')

            $results.Count | Should Be 3
            Assert-MockCalled -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -Times 3 -Exactly -Scope It
        }
    }

    Context 'Stop-GdSAllManagedServers' {

        BeforeEach {
            $global:GdSTest_ServiceNames = @()
            $global:GdSTest_ServiceNameQueue = @()
            $global:GdSTest_LastServiceName = $null
            $global:GdSTest_StoppedServiceNames = @()
            $global:GdSTest_SetServiceCalls = @()
            $global:GdSTest_ScheduledTaskNames = @()
            $global:GdSTest_DisabledTaskNames = @()
            Set-TestProcesses @()
            InModuleScope GdSJeuxCore {
                $script:ScheduledTasksSnapshotCache = $null
                $script:ProcessSnapshotCache = $null
            }
        }

        It "suspend les taches et met les services en manuel sans toucher ActiveServer" {
            $pal = New-TestRegistryEntry -Name 'PalA' -Game 'Palworld' -ConfigFields @{ ServiceName = 'GdS_PalA' }
            $ark = New-TestRegistryEntry -Name 'ArkA' -Game 'ArkAscended' -ConfigFields @{ ServiceName = 'GdS_ArkA' }
            Set-TestRegistry -Servers @($pal, $ark) -ActiveServer 'PalA'
            $global:GdSTest_ServiceNames = @('GdS_PalA', 'GdS_ArkA')
            $global:GdSTest_ServiceNameQueue = @('GdS_PalA', 'GdS_ArkA')
            $global:GdSTest_ScheduledTaskNames = @(
                'PalworldManager-AntiCrash-PalA',
                'PalworldManager-ScheduledRestart-PalA',
                'PalworldManager-AutoBackup-ArkA'
            )

            $results = @(Stop-GdSAllManagedServers)

            $results.Count | Should Be 2
            ($results | Where-Object ServerName -eq 'PalA').ServiceName | Should Be 'GdS_PalA'
            ($results | Where-Object ServerName -eq 'ArkA').ServiceName | Should Be 'GdS_ArkA'
            ($global:GdSTest_DisabledTaskNames -contains 'PalworldManager-AntiCrash-PalA') | Should Be $true
            ($global:GdSTest_DisabledTaskNames -contains 'PalworldManager-ScheduledRestart-PalA') | Should Be $true
            ($global:GdSTest_DisabledTaskNames -contains 'PalworldManager-AutoBackup-ArkA') | Should Be $true
            @($global:GdSTest_SetServiceCalls | Where-Object { $_.Name -eq 'GdS_PalA' -and $_.StartupType -eq 'Manual' }).Count | Should Be 1
            @($global:GdSTest_SetServiceCalls | Where-Object { $_.Name -eq 'GdS_ArkA' -and $_.StartupType -eq 'Manual' }).Count | Should Be 1
            Assert-MockCalled -CommandName Set-GdSActiveServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }
    }

    Context 'Resume-GdSAutomationTasksFor' {

        BeforeEach {
            $global:GdSTest_ScheduledTaskNames = @()
            $global:GdSTest_EnabledTaskNames = @()
            InModuleScope GdSJeuxCore { $script:ScheduledTasksSnapshotCache = $null }
        }

        It "reactive uniquement les taches existantes du profil vise, jamais une tache absente" {
            $global:GdSTest_ScheduledTaskNames = @(
                'PalworldManager-AntiCrash-ArkA',
                'PalworldManager-AutoBackup-ArkA'
            )

            $enabled = @(Resume-GdSAutomationTasksFor -ServerName 'ArkA')

            ($global:GdSTest_EnabledTaskNames -contains 'PalworldManager-AntiCrash-ArkA') | Should Be $true
            ($global:GdSTest_EnabledTaskNames -contains 'PalworldManager-AutoBackup-ArkA') | Should Be $true
            # une famille sans tache enregistree n'est jamais reactivee (aucune creation)
            ($global:GdSTest_EnabledTaskNames -contains 'PalworldManager-ScheduledRestart-ArkA') | Should Be $false
            $enabled.Count | Should Be 2
        }
    }

    Context 'Get-GdSScheduledTaskCached / Clear-GdSScheduledTasksCache' {

        BeforeEach {
            InModuleScope GdSJeuxCore { $script:ScheduledTasksSnapshotCache = $null }
        }

        It "REGRESSION 2026-08-30 : un 2e appel reutilise le cache (n'appelle PAS Get-ScheduledTask une 2e fois)" {
            Mock -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
                @([PSCustomObject]@{ TaskName = 'PalworldManager-CheatWatch-Test' })
            }

            Get-GdSScheduledTaskCached -TaskName 'PalworldManager-CheatWatch-Test' | Out-Null
            Get-GdSScheduledTaskCached -TaskName 'PalworldManager-CheatWatch-Test' | Out-Null

            Assert-MockCalled -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }

        It "Clear-GdSScheduledTasksCache force un appel frais au prochain Get-GdSScheduledTaskCached" {
            Mock -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
                @([PSCustomObject]@{ TaskName = 'PalworldManager-AntiCrash-Test' })
            }

            Get-GdSScheduledTaskCached -TaskName 'PalworldManager-AntiCrash-Test' | Out-Null
            Clear-GdSScheduledTasksCache
            Get-GdSScheduledTaskCached -TaskName 'PalworldManager-AntiCrash-Test' | Out-Null

            Assert-MockCalled -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
        }
    }
}

# Nettoyage - dossier temporaire + variables globales de test jamais laisses apres le passage de
# la suite.
Remove-Item -LiteralPath $global:GdSTest_Root -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name GdSTest_Root, GdSTest_Registry, GdSTest_Processes, GdSTest_StartServerDir, GdSTest_ServiceNames, GdSTest_ServiceNameQueue, GdSTest_LastServiceName, GdSTest_StoppedServiceNames, GdSTest_SetServiceCalls, GdSTest_ScheduledTaskNames, GdSTest_DisabledTaskNames, GdSTest_EnabledTaskNames -Scope Global -ErrorAction SilentlyContinue
