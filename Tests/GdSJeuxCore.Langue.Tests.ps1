<#
  Langue de la fenetre (2026-12-26, demande de Martin) : francais par defaut, anglais au choix.

  Regle prouvee ici :
    - sans ui-settings.json, la langue est le francais et aucun texte ne change;
    - le choix est enregistre dans ui-settings.json (protege des mises a jour), sans perdre les
      autres cles du fichier;
    - en anglais, les textes visibles d'un XAML sont traduits, les liaisons {...} jamais touchees;
    - un texte absent de lang\en.json reste en francais;
    - chaque texte de lang\en.json existe vraiment dans GdSJeux.ps1 (pas de traduction orpheline).
  Pester 3.4 : syntaxe `Should Be`.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -DisableNameChecking
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

Describe 'Langue de la fenetre' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxLangue_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'lang') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'lang\en.json') -Destination (Join-Path $root 'lang\en.json')

    It 'francais par defaut, sans fichier de reglage' {
        Get-GdSUiLanguage -Root $root | Should Be 'fr'
        Initialize-GdSLanguage -Root $root | Should Be 'fr'
        Get-GdST 'Demarrer' | Should Be 'Demarrer'
    }

    It 'enregistre le choix sans perdre les autres cles' {
        Set-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Value '{"Autre":"garde"}' -Encoding UTF8
        Set-GdSUiLanguage -Language 'en' -Root $root
        Get-GdSUiLanguage -Root $root | Should Be 'en'
        $s = Get-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Raw | ConvertFrom-Json
        $s.Autre | Should Be 'garde'
    }

    It 'une valeur inconnue ou un fichier illisible donne le francais' {
        Set-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Value '{"Language":"xx"}' -Encoding UTF8
        Get-GdSUiLanguage -Root $root | Should Be 'fr'
        Set-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Value 'pas du json' -Encoding UTF8
        Get-GdSUiLanguage -Root $root | Should Be 'fr'
    }

    It 'en anglais, traduit un texte connu et garde un texte inconnu' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Should Be 'en'
        Get-GdST 'Demarrer' | Should Be 'Start'
        Get-GdST 'Texte absent du fichier' | Should Be 'Texte absent du fichier'
        Get-GdST '' | Should Be ''
    }

    It 'traduit les attributs visibles du XAML et laisse les liaisons' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        [xml]$x = '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="Choisir les serveurs"><StackPanel><Button Name="B" Content="Annuler" ToolTip="Inconnu"/><TextBlock Text="{Binding Nom}"/><TabItem Header="Parametres"/></StackPanel></Window>'
        Invoke-GdSLocalizeXaml -Xaml $x
        $x.Window.Title | Should Be 'Choose servers'
        $x.Window.StackPanel.Button.Content | Should Be 'Cancel'
        $x.Window.StackPanel.Button.ToolTip | Should Be 'Unknown'
        $x.Window.StackPanel.Button.Name | Should Be 'B'
        $x.Window.StackPanel.TextBlock.Text | Should Be '{Binding Nom}'
        $x.Window.StackPanel.TabItem.Header | Should Be 'Settings'
    }

    It 'en francais, le XAML reste identique' {
        Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
        [xml]$x = '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"><Button Content="Annuler"/></Window>'
        Invoke-GdSLocalizeXaml -Xaml $x
        $x.Window.Button.Content | Should Be 'Annuler'
    }

    It 'ui-settings.json est protege des mises a jour' {
        Test-GdSUpdateProtectedPath -RelativePath 'ui-settings.json' | Should Be $true
    }

    It 'chaque texte de lang\en.json existe dans GdSJeux.ps1 ou le module' {
        $script = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8) +
            [System.IO.File]::ReadAllText((Join-Path $repoRoot 'Modules\GdSJeuxCore.psm1'), [System.Text.Encoding]::UTF8)
        $json = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'lang\en.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $orphans = @()
        foreach ($p in $json.PSObject.Properties) {
            $probe = ($p.Name -split "`n")[0]
            # dans le script, une apostrophe peut etre doublee ('l''API') dans une chaine simple
            if (-not ($script.Contains($probe) -or $script.Contains($probe.Replace("'", "''")))) { $orphans += $p.Name }
        }
        ($orphans -join ' | ') | Should Be ''
    }

    It 'la fenetre principale se lit encore une fois traduite' {
        $script = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8)
        $m = [regex]::Match($script, "(?s)\[xml\]\`$xaml = @'\r?\n(.*?)\r?\n'@")
        $m.Success | Should Be $true
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        [xml]$x = $m.Groups[1].Value
        Invoke-GdSLocalizeXaml -Xaml $x
        $x.OuterXml.Contains('Content="Start"') | Should Be $true
        $x.OuterXml.Contains('Header="Dashboard"') | Should Be $true
    }

    It 'les champs de l''onglet Configuration ont tous leur traduction' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        $missing = @()
        $adapters = & (Get-Module GdSJeuxCore) { $script:GameAdapters }
        @($adapters.Keys).Count | Should Be 5
        foreach ($game in @($adapters.Keys)) {
            foreach ($f in @($adapters[$game].ConfigFields)) {
                foreach ($t in @([string]$f.Label, [string]$f.Group, [string]$f.Description)) {
                    if ($t -and (Get-GdST $t) -ceq $t -and $t -notin @('Description','Cluster','Mods','XP','Stamina.','General')) { $missing += $t }
                }
            }
        }
        ($missing -join ' | ') | Should Be ''
        Get-GdST 'Nom de session (visible dans le browser de serveurs)' | Should Be 'Session name (shown in the server browser)'
        Get-GdST 'Absent' | Should Be 'Missing'
    }

    Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
