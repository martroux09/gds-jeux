<#
  Tests Pester - version ARK affichee dans l'en-tete du tableau de bord (demande utilisateur
  2026-09-20) : "version" du serveur (ligne "ARK Version" du ShooterGame.log) + statut de mise a
  jour (buildid installe compare au dernier buildid public Steam, mis en cache).

  Fichiers temporaires jetables uniquement. Get-GdSConfigFor et Get-GdSSteamLatestBuildCached sont
  mockes. Variables de test en portee $global: (un -MockWith Pester s'execute dans le contexte du
  module, $script: y pointe vers le module - voir GdSJeuxCore.ArkShopDeploy.Tests.ps1).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -WarningAction SilentlyContinue

$global:ArkVersionTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSArkVersionTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ArkVersionTestRoot -Force | Out-Null

function New-ArkVersionServerDir {
    param([string]$Name, [string]$LogLine, [string]$BuildId)
    $dir = Join-Path $global:ArkVersionTestRoot $Name
    New-Item -ItemType Directory -Path (Join-Path $dir 'ShooterGame\Saved\Logs') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir 'steamapps') -Force | Out-Null
    if ($LogLine) { Set-Content -LiteralPath (Join-Path $dir 'ShooterGame\Saved\Logs\ShooterGame.log') -Value @('[2026.09.20-09.15.03:800][  0]LogInit: debut', $LogLine, 'autre ligne') -Encoding utf8 }
    if ($BuildId) { Set-Content -LiteralPath (Join-Path $dir 'steamapps\appmanifest_2430930.acf') -Value "`"AppState`"`n{`n`t`"appid`"`t`t`"2430930`"`n`t`"buildid`"`t`t`"$BuildId`"`n}" -Encoding utf8 }
    $dir
}

Describe 'GdSJeuxCore - Get-GdSArkVersionInfo' {

    It "lit la version dans le journal, le buildid installe, et signale a jour quand le dernier build est identique" {
        $global:ArkVersionTestDir = New-ArkVersionServerDir -Name 'srvA' -LogLine '[2026.09.20-09.15.03:800][  0]ARK Version: 93.28' -BuildId '25359944'
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $global:ArkVersionTestDir } } }
        Mock -CommandName Get-GdSSteamLatestBuildCached -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BuildId = '25359944'; CheckedAt = (Get-Date).ToString('o') } }

        $info = Get-GdSArkVersionInfo -ServerName 'testA'

        $info.ServerVersion | Should Be '93.28'
        $info.InstalledBuild | Should Be '25359944'
        $info.LatestBuild | Should Be '25359944'
        $info.UpToDate | Should Be $true
    }

    It "signale UpToDate=false quand Steam a un build plus recent que celui installe" {
        $global:ArkVersionTestDir = New-ArkVersionServerDir -Name 'srvB' -LogLine '[2026.09.20-09.15.03:800][  0]ARK Version: 93.28' -BuildId '25359944'
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $global:ArkVersionTestDir } } }
        Mock -CommandName Get-GdSSteamLatestBuildCached -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BuildId = '25400000'; CheckedAt = (Get-Date).ToString('o') } }

        $info = Get-GdSArkVersionInfo -ServerName 'testB'

        $info.UpToDate | Should Be $false
        $info.LatestBuild | Should Be '25400000'
    }

    It "renvoie des valeurs nulles (jamais une exception) quand journal, manifeste et cache Steam sont absents" {
        $global:ArkVersionTestDir = New-ArkVersionServerDir -Name 'srvC'
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $global:ArkVersionTestDir } } }
        Mock -CommandName Get-GdSSteamLatestBuildCached -ModuleName GdSJeuxCore -MockWith { $null }

        $info = Get-GdSArkVersionInfo -ServerName 'testC'

        $info.ServerVersion | Should BeNullOrEmpty
        $info.InstalledBuild | Should BeNullOrEmpty
        $info.UpToDate | Should BeNullOrEmpty
    }
}

Describe 'GdSJeuxCore - cache du dernier build Steam' {
    It "Get-GdSSteamLatestBuildCached renvoie null quand rien n'a jamais ete verifie" {
        $path = Get-GdSSteamLatestBuildCachePath -AppId '999001'
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        Get-GdSSteamLatestBuildCached -AppId '999001' | Should BeNullOrEmpty
    }

    It "Get-GdSSteamLatestBuildCached relit un cache existant" {
        $path = Get-GdSSteamLatestBuildCachePath -AppId '999002'
        '{"BuildId":"123","CheckedAt":"2026-09-20T07:00:00.0000000-04:00"}' | Set-Content -LiteralPath $path -Encoding utf8
        try { (Get-GdSSteamLatestBuildCached -AppId '999002').BuildId | Should Be '123' }
        finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }

    It "Update-GdSSteamLatestBuildCache leve une exception explicite si steamcmd.exe est introuvable" {
        { Update-GdSSteamLatestBuildCache -SteamCmdPath 'C:\introuvable\steamcmd.exe' -AppId '999003' } | Should Throw
    }
}

Remove-Item -LiteralPath $global:ArkVersionTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name ArkVersionTestRoot, ArkVersionTestDir -Scope Global -ErrorAction SilentlyContinue
