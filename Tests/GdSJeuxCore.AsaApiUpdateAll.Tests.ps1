<#
  Bouton de mise a jour de l'API depuis n'importe quelle carte : toutes les cartes ou l'API est
  installee sont traitees. Tout est simule (aucun vrai profil, aucun telechargement).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeux.ps1 - Jobs de telechargement sans evenements de progression' {
    $gui = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\GdSJeux.ps1')
    $calls = 'Update-GdSAsaApiForGame -IncludeServerName', 'if \(\$FirstInstall\) \{ Install-GdSAsaApiUpdate', 'if \(\$FirstInstall\) \{ Install-GdSOxideUpdate', 'Install-GdSPalDefenderUpdate -Cfg \$cfg$', 'Update-GdSAllServersOfGameFull -Game \$Game'
    foreach ($call in $calls) {
        It "coupe la progression avant : $call" {
            $i = 0..($gui.Count - 1) | Where-Object { $gui[$_] -match $call } | Select-Object -First 1
            $gui[$i - 1] | Should Match "ProgressPreference = 'SilentlyContinue'"
        }
    }
}

Describe 'GdSJeuxCore - Update-GdSAsaApiForGame' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }
    Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { @('A', 'B', 'SansApi', 'Allumee') }
    Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
        param($ServerName)
        [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $ServerName }; Entry = $null }
    }
    Mock -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -MockWith { param($Cfg) $Cfg.ServerDir -ne 'SansApi' }
    Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ Running = ($ServerName -eq 'Allumee') } }

    It 'met a jour chaque carte avec l API, saute les allumees et ignore celles sans API' {
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith {
            param($Cfg)
            [PSCustomObject]@{ Updated = ($Cfg.ServerDir -eq 'A'); Skipped = $false; Version = '2.1' }
        }
        $rows = @(Update-GdSAsaApiForGame)
        ($rows.ServerName -join ',') | Should Be 'A,B,Allumee'
        ($rows.Status -join ',') | Should Be 'MiseAJour,DejaAJour,Allumee'
        Assert-MockCalled -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
    }

    It 'continue apres l echec d une carte' {
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith {
            param($Cfg)
            if ($Cfg.ServerDir -eq 'A') { throw 'fichier verrouille' }
            [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = '2.1' }
        }
        $rows = @(Update-GdSAsaApiForGame)
        $rows[0].Status | Should Be 'Erreur'
        $rows[0].Message | Should Be 'fichier verrouille'
        $rows[1].Status | Should Be 'MiseAJour'
    }

    It 'inclut la carte du clic meme exclue des actions groupees, une seule fois' {
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = '2.1' } }
        (@(Update-GdSAsaApiForGame -IncludeServerName 'Exclue').ServerName -join ',') | Should Be 'A,B,Allumee,Exclue'
        (@(Update-GdSAsaApiForGame -IncludeServerName 'A').ServerName -join ',') | Should Be 'A,B,Allumee'
    }
}
