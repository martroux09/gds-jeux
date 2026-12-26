<#
  Bouton "Mise a jour ArkShop" : les fichiers choisis vont dans ArkApi\Plugins\ArkShop de chaque
  carte. Profils simules, copies reelles uniquement dans le TestDrive de Pester.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - Update-GdSArkShopFilesForGame' {
    $global:GdSArkShopTestRoot = Join-Path $TestDrive 'maps'
    $global:GdSArkShopTestRel = 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop'
    $sourceDir = Join-Path $TestDrive 'source'
    New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
    $dll = Join-Path $sourceDir 'ArkShop.dll'
    $config = Join-Path $sourceDir 'config.json'

    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }
    Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { @('A', 'B', 'SansApi', 'SansDossier', 'Allumee') }
    Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
        param($ServerName)
        [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = (Join-Path $global:GdSArkShopTestRoot $ServerName) }; Entry = $null }
    }
    Mock -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -MockWith { param($Cfg) (Split-Path -Leaf $Cfg.ServerDir) -ne 'SansApi' }
    Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ Running = ($ServerName -eq 'Allumee') } }

    function Reset-Maps {
        Remove-Item -LiteralPath $global:GdSArkShopTestRoot -Recurse -Force -ErrorAction SilentlyContinue
        foreach ($m in 'A', 'B', 'Allumee') {
            $d = Join-Path (Join-Path $global:GdSArkShopTestRoot $m) $global:GdSArkShopTestRel
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $d 'ArkShop.dll') -Value 'ancienne'
            Set-Content -LiteralPath (Join-Path $d 'config.json') -Value 'boutique'
        }
        Set-Content -LiteralPath $dll -Value 'nouvelle'
        Set-Content -LiteralPath $config -Value 'config neuve'
    }
    function Get-MapFile($Map, $Name) {
        (Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path $global:GdSArkShopTestRoot $Map) $global:GdSArkShopTestRel) $Name)) -join ''
    }

    It 'remplace la DLL sur les cartes arretees et saute les autres' {
        Reset-Maps
        $rows = @(Update-GdSArkShopFilesForGame -FilePaths $dll)
        ($rows.ServerName -join ',') | Should Be 'A,B,SansDossier,Allumee'
        ($rows.Status -join ',') | Should Be 'Installe,Installe,SansArkShop,Allumee'
        Get-MapFile 'A' 'ArkShop.dll' | Should Be 'nouvelle'
        Get-MapFile 'B' 'ArkShop.dll' | Should Be 'nouvelle'
        Get-MapFile 'Allumee' 'ArkShop.dll' | Should Be 'ancienne'
    }

    It 'ne remplace jamais un config.json existant, meme selectionne' {
        Reset-Maps
        $rows = @(Update-GdSArkShopFilesForGame -FilePaths @($dll, $config))
        $rows[0].Copied | Should Be 1
        (@($rows[0].Preserved) -join ',') | Should Be 'config.json'
        Get-MapFile 'A' 'config.json' | Should Be 'boutique'
        Get-MapFile 'A' 'ArkShop.dll' | Should Be 'nouvelle'
    }

    It 'n ecrit sur aucune carte si un fichier source manque' {
        Reset-Maps
        { Update-GdSArkShopFilesForGame -FilePaths @($dll, (Join-Path $sourceDir 'absent.dll')) } | Should Throw
        Get-MapFile 'A' 'ArkShop.dll' | Should Be 'ancienne'
    }

    It 'inclut la carte du clic une seule fois' {
        Reset-Maps
        (@(Update-GdSArkShopFilesForGame -FilePaths $dll -IncludeServerName 'A').ServerName -join ',') | Should Be 'A,B,SansDossier,Allumee'
    }

    Remove-Variable -Name GdSArkShopTestRoot, GdSArkShopTestRel -Scope Global -ErrorAction SilentlyContinue
}
