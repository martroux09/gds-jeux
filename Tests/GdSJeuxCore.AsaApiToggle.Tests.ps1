<#
  Case "Activer l'API" (ARK) : AsaApiDisabled force l'executable natif et retire l'API des mises a
  jour automatiques, sans rien changer pour un profil sans ce champ. Tout se passe dans un dossier
  temporaire ; les sauvegardes de config sont simulees (aucun vrai profil touche).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function New-ToggleCfg {
    param([bool]$Disabled, [switch]$NoField)
    $cfg = [PSCustomObject]@{ ServerDir = $global:ToggleDir; RawCommandLine = 'TheIsland_WP?listen -port=1' }
    if (-not $NoField) { $cfg | Add-Member -NotePropertyName AsaApiDisabled -NotePropertyValue $Disabled }
    $cfg
}

function Invoke-ToggleStart {
    InModuleScope GdSJeuxCore { & $script:GameAdapters.ArkAscended.GetStartCommand $global:ToggleCfg }
}

Describe 'GdSJeuxCore - activation/desactivation de l API ARK' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    BeforeAll {
        $global:ToggleDir = Join-Path ([System.IO.Path]::GetTempPath()) "GdSApiToggle_$([guid]::NewGuid().ToString('N'))"
        $bin = Join-Path $global:ToggleDir 'ShooterGame\Binaries\Win64'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        'x' | Set-Content -LiteralPath (Join-Path $bin 'AsaApiLoader.exe')
    }
    AfterAll { Remove-Item -LiteralPath $global:ToggleDir -Recurse -Force }

    It 'garde le chargeur pour un profil sans le champ' {
        $global:ToggleCfg = New-ToggleCfg -NoField
        (Split-Path -Leaf (Invoke-ToggleStart).Exe) | Should Be 'AsaApiLoader.exe'
    }

    It 'lance l executable natif avec les memes arguments quand l API est desactivee' {
        $global:ToggleCfg = New-ToggleCfg -Disabled $true
        $start = Invoke-ToggleStart
        (Split-Path -Leaf $start.Exe) | Should Be 'ArkAscendedServer.exe'
        $start.Arguments | Should Be 'TheIsland_WP?listen -port=1'
    }

    It 'garde le chargeur quand le champ vaut false' {
        $global:ToggleCfg = New-ToggleCfg -Disabled $false
        (Split-Path -Leaf (Invoke-ToggleStart).Exe) | Should Be 'AsaApiLoader.exe'
    }

    It 'distingue API installee et API active' {
        $off = New-ToggleCfg -Disabled $true
        Test-GdSAsaApiInstalled -Cfg $off | Should Be $true
        Test-GdSAsaApiEnabled -Cfg $off | Should Be $false
        Test-GdSAsaApiEnabled -Cfg (New-ToggleCfg -NoField) | Should Be $true
    }

    It 'ne met pas a jour une API desactivee' {
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith { throw 'ne doit pas etre appele' }
        Update-GdSAddonFor -Cfg (New-ToggleCfg -Disabled $true) -Game 'ArkAscended' | Should Be $null
        Assert-MockCalled -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -Times 0 -Scope It
    }

    It 'enregistre le choix sur le profil designe' {
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = 'X' }; Entry = [PSCustomObject]@{ Name = 'Carte' } } }
        Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }
        Set-GdSAsaApiEnabledFor -ServerName 'Carte' -Enabled $false
        Assert-MockCalled -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -Times 1 -Scope It -ParameterFilter {
            $ServerName -eq 'Carte' -and $Config.AsaApiDisabled -eq $true -and $Config.ServerDir -eq 'X' -and -not $Config.Entry
        }
    }
}
