<#
  Tests Pester - Phase 2 : isolation stricte de l'adaptateur Palworld entre deux profils.

  Le profil actif A et le profil vise B utilisent toujours des .ini, ports, mots de passe,
  dossiers serveur et journaux distincts sous un dossier temporaire. Le but est de faire echouer
  toute regression ou un scriptblock qui recoit cfgB retomberait implicitement sur A.

  Aucun serveur, service, tache planifiee, servers.json reel ou API reseau n'est touche :
  Invoke-RestMethod et la persistance de config sont mockes au niveau du module.

  Pester 3.4 : InModuleScope sans arguments ; les entrees passent donc par $global:*.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:PalIsolationRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPalIsolation_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:PalIsolationRoot -Force | Out-Null

function New-PalIsolationIni {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][int]$RestPort,
        [Parameter(Mandatory)][string]$AdminPassword
    )
    $parent = Split-Path -Parent $Path
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $publicPort = $RestPort - 10
    $queryPort = $RestPort + 1
    $rconPort = $RestPort + 2
    @"
[/Script/Pal.PalGameWorldSettings]
OptionSettings=(ServerName="$ServerName",AdminPassword="$AdminPassword",PublicPort=$publicPort,QueryPort=$queryPort,RESTAPIEnabled=True,RESTAPIPort=$RestPort,RCONEnabled=True,RCONPort=$rconPort,bIsPvP=False)
"@ | Set-Content -LiteralPath $Path -Encoding UTF8 -NoNewline
}

function New-PalIsolationConfig {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$RestPort)
    $serverDir = Join-Path $global:PalIsolationRoot $Name
    $ini = Join-Path $serverDir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
    New-PalIsolationIni -Path $ini -ServerName $Name -RestPort $RestPort -AdminPassword ("secret_" + $Name)
    [PSCustomObject]@{
        ServerDir       = $serverDir
        SettingsIniPath = $ini
        SaveDataDir     = ''
        LaunchArgs      = [PSCustomObject]@{
            PublicLobby = $false; UsePerfThreads = $false; UseMultithreadForDS = $false
            NoAsyncLoadingThread = $false; EnableLogging = $false
        }
    }
}

function Invoke-PalIsolationAdapter {
    param([Parameter(Mandatory)][string]$Method, [object[]]$Arguments = @())
    $global:PalIsolationMethod = $Method
    $global:PalIsolationArguments = $Arguments
    InModuleScope GdSJeuxCore {
        $adapter = $script:GameAdapters['Palworld']
        $callArgs = $global:PalIsolationArguments
        & $adapter[$global:PalIsolationMethod] @callArgs
    }
}

Describe 'GdSJeuxCore - isolation Palworld entre profil actif et profil vise' {

    Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:PalIsolationActiveCfg }
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }
    # Ce fichier court-circuite le registre via Get-GdSConfigFor mocke (pas de vraie entree
    # 'TargetProfile' dans Get-GdSServersRegistry) - Set/Clear-GdSIntentionalStopFlag (appelees par
    # Stop/Start-GdSServerFor) passent par Get-GdSServerDataPathFor, qui ferait sinon un vrai lookup
    # de registre et leverait "Aucun profil nomme". Mock direct, plus simple qu'ajouter un registre
    # complet juste pour ce chemin.
    Mock -CommandName Get-GdSServerDataPathFor -ModuleName GdSJeuxCore -MockWith {
        param($ServerName, $FileName)
        $dir = Join-Path $global:PalIsolationRoot $ServerName
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Join-Path $dir $FileName
    }

    BeforeEach {
        $caseName = [guid]::NewGuid().ToString('N')
        $global:PalIsolationActiveCfg = New-PalIsolationConfig -Name ("Active_" + $caseName) -RestPort 48121
        $global:PalIsolationTargetCfg = New-PalIsolationConfig -Name ("Target_" + $caseName) -RestPort 48221
        $global:PalIsolationApiCalls = @()
        $global:PalIsolationRestCall = $null
    }

    It 'lit ReadConfigValue et ReadConfigFields uniquement dans le ini du cfg vise' {
        $single = Invoke-PalIsolationAdapter -Method 'ReadConfigValue' -Arguments @($global:PalIsolationTargetCfg, 'ServerName')
        $all = Invoke-PalIsolationAdapter -Method 'ReadConfigFields' -Arguments @($global:PalIsolationTargetCfg)

        $single | Should Be (Split-Path -Leaf $global:PalIsolationTargetCfg.ServerDir)
        $all['ServerName'] | Should Be (Split-Path -Leaf $global:PalIsolationTargetCfg.ServerDir)
        $all['RESTAPIPort'] | Should Be '48221'
    }

    It 'ecrit et sauvegarde uniquement le ini vise sans modifier le ini actif' {
        $activeBefore = Get-Content -LiteralPath $global:PalIsolationActiveCfg.SettingsIniPath -Raw

        Invoke-PalIsolationAdapter -Method 'WriteConfigFields' -Arguments @(
            $global:PalIsolationTargetCfg,
            @{ ServerName = 'Target_Apres'; RESTAPIPort = '48231'; bIsPvP = 'True' }
        ) | Out-Null

        $activeAfter = Get-Content -LiteralPath $global:PalIsolationActiveCfg.SettingsIniPath -Raw
        $targetAfter = Get-Content -LiteralPath $global:PalIsolationTargetCfg.SettingsIniPath -Raw
        $activeAfter | Should Be $activeBefore
        $targetAfter | Should Match 'ServerName="Target_Apres"'
        $targetAfter | Should Match 'RESTAPIPort=48231'
        $targetAfter | Should Match 'bIsPvP=True'
        @((Get-ChildItem -LiteralPath (Split-Path -Parent $global:PalIsolationTargetCfg.SettingsIniPath) -Filter 'PalWorldSettings.ini.bak_*')).Count | Should Be 1
        @((Get-ChildItem -LiteralPath (Split-Path -Parent $global:PalIsolationActiveCfg.SettingsIniPath) -Filter 'PalWorldSettings.ini.bak_*')).Count | Should Be 0
    }

    It 'construit URI et Basic Auth de Invoke-PalApi depuis le cfg vise' {
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith {
            param($Uri, $Method, $Headers, $TimeoutSec, $ErrorAction, $Body, $ContentType)
            $global:PalIsolationRestCall = [PSCustomObject]@{
                Uri        = $Uri
                Method     = $Method
                Headers    = $Headers
                TimeoutSec = $TimeoutSec
                Body       = $Body
            }
            [PSCustomObject]@{ servername = 'Target' }
        }

        InModuleScope GdSJeuxCore {
            Invoke-PalApi -Cfg $global:PalIsolationTargetCfg -Endpoint 'info' -TimeoutSec 4 | Out-Null
        }

        $global:PalIsolationRestCall.Uri | Should Be 'http://127.0.0.1:48221/v1/api/info'
        $global:PalIsolationRestCall.TimeoutSec | Should Be 4
        $encoded = $global:PalIsolationRestCall.Headers.Authorization.Substring(6)
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
        $decoded | Should Be ('admin:secret_' + (Split-Path -Leaf $global:PalIsolationTargetCfg.ServerDir))
    }

    It 'construit la commande de demarrage exclusivement avec les ports et options du cfg vise' {
        $global:PalIsolationActiveCfg.LaunchArgs = [PSCustomObject]@{
            PublicLobby = $true; UsePerfThreads = $false; UseMultithreadForDS = $false
            NoAsyncLoadingThread = $false; EnableLogging = $false
        }
        $global:PalIsolationTargetCfg.LaunchArgs = [PSCustomObject]@{
            PublicLobby = $false; UsePerfThreads = $true; UseMultithreadForDS = $true
            NoAsyncLoadingThread = $true; EnableLogging = $true
        }

        $start = Invoke-PalIsolationAdapter -Method 'GetStartCommand' -Arguments @($global:PalIsolationTargetCfg)
        $args = @($start.Arguments)

        ($args -contains '-port=48211') | Should Be $true
        ($args -contains '-queryport=48222') | Should Be $true
        ($args -contains '-port=48111') | Should Be $false
        ($args -contains '-queryport=48122') | Should Be $false
        ($args -contains '-publiclobby') | Should Be $false
        ($args -contains '-useperfthreads') | Should Be $true
        ($args -contains '-UseMultithreadForDS') | Should Be $true
        ($args -contains '-NoAsyncLoadingThread') | Should Be $true
        ($args -contains '-logging') | Should Be $true
        $start.WorkingDirectory | Should Be $global:PalIsolationTargetCfg.ServerDir
    }

    It 'refuse fail-closed une annonce publique pour un profil sandbox' {
        $global:PalIsolationTargetCfg | Add-Member -NotePropertyName Sandbox -NotePropertyValue $true -Force
        $global:PalIsolationTargetCfg.LaunchArgs.PublicLobby = $true

        { Invoke-PalIsolationAdapter -Method 'GetStartCommand' -Arguments @($global:PalIsolationTargetCfg) } | Should Throw
    }

    It 'propage cfg a toutes les operations REST de l adaptateur Palworld' {
        Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith {
            param($Endpoint, $Method, $Body, $TimeoutSec, $Cfg)
            $global:PalIsolationApiCalls += [PSCustomObject]@{
                Endpoint = $Endpoint
                CfgPath  = if ($Cfg) { $Cfg.SettingsIniPath } else { $null }
            }
            if ($Endpoint -eq 'players') {
                return [PSCustomObject]@{ players = @([PSCustomObject]@{ name = 'JoueurB'; userId = 'uid-b' }) }
            }
            [PSCustomObject]@{ ok = $true }
        }

        $stop = Invoke-PalIsolationAdapter -Method 'StopGraceful' -Arguments @($global:PalIsolationTargetCfg, 1, 'maintenance')
        $responsive = Invoke-PalIsolationAdapter -Method 'TestResponsive' -Arguments @($global:PalIsolationTargetCfg)
        $players = @(Invoke-PalIsolationAdapter -Method 'GetPlayers' -Arguments @($global:PalIsolationTargetCfg))
        $kick = Invoke-PalIsolationAdapter -Method 'KickPlayer' -Arguments @($global:PalIsolationTargetCfg, 'uid-b', 'test')
        $ban = Invoke-PalIsolationAdapter -Method 'BanPlayer' -Arguments @($global:PalIsolationTargetCfg, 'uid-b', 'test')
        Invoke-PalIsolationAdapter -Method 'SendIngameMessage' -Arguments @($global:PalIsolationTargetCfg, 'bonjour') | Out-Null

        $stop | Should Be $true
        $responsive | Should Be $true
        $players[0].Name | Should Be 'JoueurB'
        $kick | Should Be $true
        $ban | Should Be $true
        @($global:PalIsolationApiCalls).Count | Should Be 6
        @($global:PalIsolationApiCalls | Where-Object { $_.CfgPath -ne $global:PalIsolationTargetCfg.SettingsIniPath }).Count | Should Be 0
        (@($global:PalIsolationApiCalls.Endpoint | Sort-Object) -join ',') | Should Be 'announce,ban,info,kick,players,shutdown'
    }

    It 'Stop-GdSServerFor gracieux envoie le shutdown au cfg cible puis constate son arret' {
        $global:PalIsolationStatusCalls = 0
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{
                Config = $global:PalIsolationTargetCfg
                Entry  = [PSCustomObject]@{ Name = 'TargetProfile'; Game = 'Palworld' }
            }
        }
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith {
            $global:PalIsolationStatusCalls++
            [PSCustomObject]@{ Running = ($global:PalIsolationStatusCalls -eq 1) }
        }
        Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith {
            param($Endpoint, $Method, $Body, $TimeoutSec, $Cfg)
            $global:PalIsolationApiCalls += [PSCustomObject]@{ Endpoint = $Endpoint; CfgPath = $Cfg.SettingsIniPath }
            [PSCustomObject]@{ ok = $true }
        }
        Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith {}
        Mock -CommandName Stop-Process -ModuleName GdSJeuxCore -MockWith {}

        $result = Stop-GdSServerFor -ServerName 'TargetProfile' -Graceful -WaitSeconds 1

        $result.Success | Should Be $true
        $result.Message | Should Match 'proprement'
        @($global:PalIsolationApiCalls).Count | Should Be 1
        $global:PalIsolationApiCalls[0].Endpoint | Should Be 'shutdown'
        $global:PalIsolationApiCalls[0].CfgPath | Should Be $global:PalIsolationTargetCfg.SettingsIniPath
        Assert-MockCalled -CommandName Stop-Process -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'Send-GdSIngameAnnounce avec ServerName non actif propage le cfg cible' {
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{
                Config = $global:PalIsolationTargetCfg
                Entry  = [PSCustomObject]@{ Name = 'TargetProfile'; Game = 'Palworld' }
            }
        }
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $true } }
        Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith {
            param($Endpoint, $Method, $Body, $TimeoutSec, $Cfg)
            $global:PalIsolationApiCalls += [PSCustomObject]@{ Endpoint = $Endpoint; CfgPath = $Cfg.SettingsIniPath; Body = $Body }
            [PSCustomObject]@{ ok = $true }
        }

        Send-GdSIngameAnnounce -ServerName 'TargetProfile' -Message 'sandbox uniquement'

        @($global:PalIsolationApiCalls).Count | Should Be 1
        $global:PalIsolationApiCalls[0].Endpoint | Should Be 'announce'
        $global:PalIsolationApiCalls[0].CfgPath | Should Be $global:PalIsolationTargetCfg.SettingsIniPath
        $global:PalIsolationApiCalls[0].Body.message | Should Be 'sandbox uniquement'
    }

    It 'lit le journal et le chat uniquement sous ServerDir du cfg vise' {
        foreach ($cfg in @($global:PalIsolationActiveCfg, $global:PalIsolationTargetCfg)) {
            New-Item -ItemType Directory -Path (Join-Path $cfg.ServerDir 'Pal\Binaries\Win64\PalDefender\Logs') -Force | Out-Null
        }
        $activeLog = Join-Path $global:PalIsolationActiveCfg.ServerDir 'Pal\Binaries\Win64\PalDefender\Logs\active.log'
        $targetLog = Join-Path $global:PalIsolationTargetCfg.ServerDir 'Pal\Binaries\Win64\PalDefender\Logs\target.log'
        '[12:00:00][info] {"event":"chat","timestamp":"12:00","playername":"JoueurA","details":["Global","message A","GuildeA"]}' | Set-Content -LiteralPath $activeLog -Encoding UTF8
        '[12:00:01][info] {"event":"chat","timestamp":"12:00","playername":"JoueurB","details":["Global","message B","GuildeB"]}' | Set-Content -LiteralPath $targetLog -Encoding UTF8

        $resolvedLog = Invoke-PalIsolationAdapter -Method 'GetLogPath' -Arguments @($global:PalIsolationTargetCfg)
        $chat = @(Invoke-PalIsolationAdapter -Method 'GetChatMessages' -Arguments @($global:PalIsolationTargetCfg, 20))

        $resolvedLog | Should Be $targetLog
        @($chat).Count | Should Be 1
        $chat[0].Player | Should Be 'JoueurB'
        $chat[0].Message | Should Be 'message B'
    }

    It 'auto-detecte le monde vise sans jamais persister depuis le scriptblock adaptateur' {
        $world = Join-Path $global:PalIsolationTargetCfg.ServerDir 'Pal\Saved\SaveGames\0\TARGET_GUID'
        New-Item -ItemType Directory -Path $world -Force | Out-Null
        'payload' | Set-Content -LiteralPath (Join-Path $world 'Level.sav') -Encoding UTF8

        $save = Invoke-PalIsolationAdapter -Method 'GetWorldSaveFiles' -Arguments @($global:PalIsolationTargetCfg)

        $save.SourceDir | Should Be $world
        $global:PalIsolationTargetCfg.SaveDataDir | Should Be $world
        Assert-MockCalled -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        Assert-MockCalled -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'persiste une auto-detection par nom explicite avec Save-GdSConfigFor' {
        $world = Join-Path $global:PalIsolationTargetCfg.ServerDir 'Pal\Saved\SaveGames\0\TARGET_GUID'
        New-Item -ItemType Directory -Path $world -Force | Out-Null
        'payload' | Set-Content -LiteralPath (Join-Path $world 'Level.sav') -Encoding UTF8
        $global:PalIsolationServerName = 'TargetProfile'

        InModuleScope GdSJeuxCore {
            $adapter = $script:GameAdapters['Palworld']
            Get-GdSWorldSaveFilesForConfig -ServerName $global:PalIsolationServerName -Config $global:PalIsolationTargetCfg -Adapter $adapter | Out-Null
        }

        Assert-MockCalled -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter {
            $ServerName -eq $global:PalIsolationServerName -and $Config.SettingsIniPath -eq $global:PalIsolationTargetCfg.SettingsIniPath
        }
        Assert-MockCalled -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'construit le footer Discord depuis le ini du profil vise non actif' {
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{
                Config = $global:PalIsolationTargetCfg
                Entry  = [PSCustomObject]@{ Name = 'TargetProfile'; Game = 'Palworld' }
            }
        }
        Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'ActiveProfile' }

        $footer = Get-GdSDiscordFooterText -ServerName 'TargetProfile'

        $footer | Should Be ('GDS Jeux - ' + (Split-Path -Leaf $global:PalIsolationTargetCfg.ServerDir))
    }

    It 'GetBanList lit le banlist.txt du cfg vise, jamais celui du profil actif' {
        foreach ($cfg in @($global:PalIsolationActiveCfg, $global:PalIsolationTargetCfg)) {
            New-Item -ItemType Directory -Path (Join-Path $cfg.ServerDir 'Pal\Saved\SaveGames') -Force | Out-Null
        }
        "JoueurActif,aaaa`n" | Set-Content -LiteralPath (Join-Path $global:PalIsolationActiveCfg.ServerDir 'Pal\Saved\SaveGames\banlist.txt') -Encoding UTF8
        "JoueurVise,bbbb`n" | Set-Content -LiteralPath (Join-Path $global:PalIsolationTargetCfg.ServerDir 'Pal\Saved\SaveGames\banlist.txt') -Encoding UTF8

        $bans = @(Invoke-PalIsolationAdapter -Method 'GetBanList' -Arguments @($global:PalIsolationTargetCfg))

        $bans.Count | Should Be 1
        $bans[0].Name | Should Be 'JoueurVise'
        $bans[0].PlayerId | Should Be 'bbbb'
    }

    It 'UnbanPlayer envoie le debannissement au cfg vise, pas au profil actif' {
        Mock -CommandName Invoke-PalApi -ModuleName GdSJeuxCore -MockWith {
            param($Endpoint, $Method, $Body, $TimeoutSec, $Cfg)
            $global:PalIsolationApiCalls += [PSCustomObject]@{ Endpoint = $Endpoint; CfgPath = $Cfg.SettingsIniPath; Body = $Body }
            [PSCustomObject]@{ ok = $true }
        }

        $result = Invoke-PalIsolationAdapter -Method 'UnbanPlayer' -Arguments @($global:PalIsolationTargetCfg, 'bbbb')

        $result | Should Be $true
        @($global:PalIsolationApiCalls).Count | Should Be 1
        $global:PalIsolationApiCalls[0].Endpoint | Should Be 'unban'
        $global:PalIsolationApiCalls[0].CfgPath | Should Be $global:PalIsolationTargetCfg.SettingsIniPath
        $global:PalIsolationApiCalls[0].Body.userid | Should Be 'bbbb'
    }
}

Remove-Item -LiteralPath $global:PalIsolationRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name PalIsolationRoot, PalIsolationMethod, PalIsolationArguments, PalIsolationActiveCfg, PalIsolationTargetCfg, PalIsolationApiCalls, PalIsolationRestCall, PalIsolationServerName, PalIsolationStatusCalls -Scope Global -ErrorAction SilentlyContinue
