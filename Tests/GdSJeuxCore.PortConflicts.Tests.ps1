<#
  Tests Pester pour Get-GdSAllKnownPorts / Test-GdSPortConflict (2026-09-09) - la detection de
  ports en double CROISEE TOUS JEUX ajoutee suite a un vrai audit ou 8 des 10 maps ARK de
  production se sont averees avoir un config.json desynchronise de leur .ini reel. Meme
  convention de test que GdSJeuxCore.For.Tests.ps1 : Get-GdSServersRegistry est mockee (Pester 3.4
  exige que Mock soit appele DANS un Describe, d'ou le pattern $global:GdSTest_* pour traverser la
  frontiere de scope du -ModuleName), mais les config.json/.ini pointes sont de VRAIS fichiers
  dans un dossier temporaire jetable - aucun vrai servers.json ni vrai serveur n'est touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:GdSTest_PortsRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPortTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:GdSTest_PortsRoot -Force | Out-Null

function New-TestArkEntry {
    <# Cree un vrai config.json ARK + (optionnel) un vrai GameUserSettings.ini a l'emplacement
       standard sous ServerDir, pour pouvoir tester la lecture ini ET la detection de derive. #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [int]$Port = 7777,
        [int]$QueryPort = 27015,
        [int]$RCONPort = 27020,
        [hashtable]$IniPorts,
        [switch]$Sandbox
    )
    $dir = Join-Path $global:GdSTest_PortsRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $serverDir = Join-Path $dir 'install'
    New-Item -ItemType Directory -Path $serverDir -Force | Out-Null
    $configPath = Join-Path $dir 'config.json'
    @{ ServerDir = $serverDir; Port = $Port; QueryPort = $QueryPort; RCONPort = $RCONPort; Sandbox = [bool]$Sandbox } |
        ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8

    if ($IniPorts) {
        $iniDir = Join-Path $serverDir 'ShooterGame\Saved\Config\WindowsServer'
        New-Item -ItemType Directory -Path $iniDir -Force | Out-Null
        $iniPath = Join-Path $iniDir 'GameUserSettings.ini'
        $lines = @('[ServerSettings]')
        if ($IniPorts.Contains('QueryPort')) { $lines += "QueryPort=$($IniPorts['QueryPort'])" }
        if ($IniPorts.Contains('RCONPort')) { $lines += "RCONPort=$($IniPorts['RCONPort'])" }
        $lines += '[SessionSettings]'
        if ($IniPorts.Contains('Port')) { $lines += "Port=$($IniPorts['Port'])" }
        Set-Content -LiteralPath $iniPath -Value $lines -Encoding UTF8
    }

    [PSCustomObject]@{ Name = $Name; ConfigPath = $configPath; IsDefault = $false; Game = 'ArkAscended'; Sandbox = [bool]$Sandbox }
}

function Set-TestPortRegistry {
    param([array]$Servers = @())
    $global:GdSTest_PortsRegistry = [PSCustomObject]@{ Servers = @($Servers); ActiveServer = 'Placeholder' }
}

Describe 'GdSJeuxCore - Get-GdSAllKnownPorts / Test-GdSPortConflict (audit 2026-09-09)' {

    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_PortsRegistry }

    It "detecte un conflit quand deux profils partagent le meme port sur le meme protocole" {
        $a = New-TestArkEntry -Name 'MapA' -RCONPort 27020
        $b = New-TestArkEntry -Name 'MapB' -RCONPort 27020
        Set-TestPortRegistry -Servers @($a, $b)

        $hits = Test-GdSPortConflict -Port 27020 -Protocol 'TCP' -ExcludeProfile 'MapA'

        $hits.Count | Should Be 1
        $hits[0].Profile | Should Be 'MapB'
    }

    It "ne compare JAMAIS TCP et UDP entre eux (RCONPort TCP vs QueryPort UDP au meme numero)" {
        # Cas reel trouve en audit : Scorch.QueryPort (UDP) == genessis.RCONPort (TCP), 26999 dans
        # les deux cas - ce n'est PAS un vrai conflit reseau (espaces de ports independants).
        $scorch = New-TestArkEntry -Name 'Scorch' -QueryPort 26999
        $genessis = New-TestArkEntry -Name 'genessis' -RCONPort 26999
        Set-TestPortRegistry -Servers @($scorch, $genessis)

        $tcpHits = Test-GdSPortConflict -Port 26999 -Protocol 'TCP' -ExcludeProfile 'genessis'
        $udpHits = Test-GdSPortConflict -Port 26999 -Protocol 'UDP' -ExcludeProfile 'Scorch'

        $tcpHits.Count | Should Be 0
        $udpHits.Count | Should Be 0
    }

    It "exclut le profil en cours d'edition de sa propre detection" {
        $a = New-TestArkEntry -Name 'MapA' -Port 7777
        Set-TestPortRegistry -Servers @($a)

        $hits = Test-GdSPortConflict -Port 7777 -Protocol 'UDP' -ExcludeProfile 'MapA'

        $hits.Count | Should Be 0
    }

    It "ignore les profils sandbox/test dans la detection normale de conflit" {
        $prod = New-TestArkEntry -Name 'ProdMap' -RCONPort 27020
        $sandbox = New-TestArkEntry -Name 'TestMap' -RCONPort 27020 -Sandbox
        Set-TestPortRegistry -Servers @($prod, $sandbox)

        $hits = Test-GdSPortConflict -Port 27020 -Protocol 'TCP' -ExcludeProfile 'ProdMap'
        $auditHits = Test-GdSPortConflict -Port 27020 -Protocol 'TCP' -ExcludeProfile 'ProdMap' -IncludeSandbox

        $hits.Count | Should Be 0
        $auditHits.Count | Should Be 1
        $auditHits[0].Profile | Should Be 'TestMap'
        $auditHits[0].Sandbox | Should Be $true
    }

    It "detecte une derive quand le .ini reel differe de config.json (sans rien modifier)" {
        $a = New-TestArkEntry -Name 'MapDerive' -QueryPort 27020 -RCONPort 27019 -IniPorts @{ QueryPort = 7779; RCONPort = 27020 }
        Set-TestPortRegistry -Servers @($a)

        $all = Get-GdSAllKnownPorts
        $queryRow = $all | Where-Object { $_.Profile -eq 'MapDerive' -and $_.Field -eq 'QueryPort' }
        $rconRow = $all | Where-Object { $_.Profile -eq 'MapDerive' -and $_.Field -eq 'RCONPort' }

        $queryRow.ConfigValue | Should Be 27020
        $queryRow.IniValue | Should Be 7779
        $queryRow.Drift | Should Be $true
        $rconRow.Drift | Should Be $true
    }

    It "ne signale aucune derive quand config.json et le .ini sont deja identiques" {
        $a = New-TestArkEntry -Name 'MapOk' -Port 7772 -QueryPort 27010 -RCONPort 27009 -IniPorts @{ Port = 7772; QueryPort = 27010; RCONPort = 27009 }
        Set-TestPortRegistry -Servers @($a)

        $all = Get-GdSAllKnownPorts | Where-Object { $_.Profile -eq 'MapOk' }

        ($all | Where-Object { $_.Drift }).Count | Should Be 0
    }
}

Remove-Item -LiteralPath $global:GdSTest_PortsRoot -Recurse -Force -ErrorAction SilentlyContinue
