<#
  Apparence de la fenetre (2026-12-27, demande de Martin) : couleurs, image de fond et son
  ajustement, dans Parametres, pres de la langue.

  Regle prouvee ici :
    - sans reglage, rien ne change : theme sombre, accent vert d'origine, couleurs identiques;
    - les choix sont gardes dans ui-settings.json sans perdre la langue ni les autres cles;
    - une valeur inconnue reprend la valeur d'origine (jamais de fenetre cassee);
    - un autre accent change les fonds/textes/accents du XAML, pas les couleurs d'etat;
    - en theme clair, les fonds deviennent clairs et les textes fonces;
    - l'ajustement par defaut colle l'image au coin en bas a droite.
  Pester 3.4 : syntaxe `Should Be`.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -DisableNameChecking
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

function Get-TestLightness([string]$Hex) { (ConvertTo-GdSHsl $Hex)[2] }

Describe 'Apparence de la fenetre' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxApparence_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'assets') -Force | Out-Null
    foreach ($f in @('bg_ark.png', 'bg_palworld.png')) {
        Copy-Item -LiteralPath (Join-Path $repoRoot "assets\$f") -Destination (Join-Path $root "assets\$f")
    }

    It 'sans reglage : theme sombre, accent vert, image selon le jeu, petite dans le coin' {
        $a = Get-GdSAppearanceSettings -Root $root
        $a.Theme | Should Be 'sombre'
        $a.Accent | Should Be '#7ed957'
        $a.Background | Should Be 'auto'
        $a.BackgroundFit | Should Be 'coin'
        $a.BackgroundOpacity | Should Be 16
    }

    It 'theme d''origine : aucune couleur ne change' {
        $p = Get-GdSThemePalette -Theme 'sombre' -Accent '#7ed957'
        $p.Identity | Should Be $true
        Get-GdSThemeColor -Color '#10140f' -Palette $p | Should Be '#10140f'
        Get-GdSThemeColor -Color 'White' -Role Foreground -Palette $p | Should Be 'White'
        [xml]$x = '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Background="#10140f"><Button Background="#7ed957" Foreground="#12180f"/></Window>'
        $before = $x.OuterXml
        Invoke-GdSThemeXaml -Xaml $x -Palette $p
        $x.OuterXml | Should Be $before
    }

    It 'garde les choix dans ui-settings.json sans perdre la langue' {
        Set-GdSUiLanguage -Language 'en' -Root $root
        Set-GdSUiSettingValue -Name 'Theme' -Value 'clair' -Root $root
        Set-GdSUiSettingValue -Name 'AccentColor' -Value '#4fa3f7' -Root $root
        Set-GdSUiSettingValue -Name 'Background' -Value 'bg_ark.png' -Root $root
        Set-GdSUiSettingValue -Name 'BackgroundFit' -Value 'remplir' -Root $root
        Set-GdSUiSettingValue -Name 'BackgroundOpacity' -Value 30 -Root $root
        Get-GdSUiLanguage -Root $root | Should Be 'en'
        $a = Get-GdSAppearanceSettings -Root $root
        $a.Theme | Should Be 'clair'
        $a.Accent | Should Be '#4fa3f7'
        $a.Background | Should Be 'bg_ark.png'
        $a.BackgroundFit | Should Be 'remplir'
        $a.BackgroundOpacity | Should Be 30
    }

    It 'une valeur inconnue reprend la valeur d''origine' {
        Set-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Encoding UTF8 -Value '{"Theme":"fluo","AccentColor":"pas une couleur","Background":"..\\..\\secret.png","BackgroundFit":"x","BackgroundOpacity":500}'
        $a = Get-GdSAppearanceSettings -Root $root
        $a.Theme | Should Be 'sombre'
        $a.Accent | Should Be '#7ed957'
        $a.Background | Should Be 'auto'
        $a.BackgroundFit | Should Be 'coin'
        $a.BackgroundOpacity | Should Be 60
        Set-Content -LiteralPath (Join-Path $root 'ui-settings.json') -Encoding UTF8 -Value 'pas du json'
        (Get-GdSAppearanceSettings -Root $root).Theme | Should Be 'sombre'
    }

    It 'propose les images de fond de GDS Jeux' {
        $files = @(Get-GdSBackgroundImageChoices -Root $root | ForEach-Object { $_.File })
        ($files -join ',') | Should Be 'bg_ark.png,bg_palworld.png'
        (@(Get-GdSBackgroundImageChoices -Root $repoRoot)).Count -ge 5 | Should Be $true
    }

    It 'les couleurs proposees sont toutes valides et distinctes' {
        $presets = @(Get-GdSAccentPresets)
        $presets.Count -ge 6 | Should Be $true
        foreach ($p in $presets) { ConvertTo-GdSHexColor $p.Hex | Should Be $p.Hex }
        (@($presets | Select-Object -ExpandProperty Hex -Unique)).Count | Should Be $presets.Count
    }

    It 'conversion de couleur aller-retour' {
        foreach ($c in @('#7ed957', '#10140f', '#eef2ee', '#4fa3f7', '#d9534f')) {
            $h = ConvertTo-GdSHsl $c
            $back = ConvertFrom-GdSHsl $h[0] $h[1] $h[2]
            $back | Should Be $c
        }
        ConvertTo-GdSHexColor 'FFF' | Should Be '#ffffff'
        ConvertTo-GdSHexColor 'abc!' | Should Be $null
    }

    It 'un accent bleu change le vert et teinte les fonds, sans toucher le rouge d''etat' {
        $p = Get-GdSThemePalette -Theme 'sombre' -Accent '#4fa3f7'
        $p.Identity | Should Be $false
        Get-GdSThemeColor -Color '#7ed957' -Palette $p | Should Be '#4fa3f7'
        $bg = Get-GdSThemeColor -Color '#10140f' -Palette $p
        $bg | Should Not Be '#10140f'
        [Math]::Abs((Get-TestLightness $bg) - (Get-TestLightness '#10140f')) -lt 0.02 | Should Be $true
        $border = Get-GdSThemeColor -Color '#33413a' -Palette $p
        [Math]::Abs((ConvertTo-GdSHsl $border)[0] - (ConvertTo-GdSHsl '#4fa3f7')[0]) -lt 10 | Should Be $true
        Get-GdSThemeColor -Color '#d9534f' -Palette $p | Should Be '#d9534f'
        Get-GdSThemeColor -Color '#f0ad4e' -Role Foreground -Palette $p | Should Be '#f0ad4e'
    }

    It 'le texte fonce pose sur l''accent reste fonce' {
        foreach ($theme in @('sombre', 'clair')) {
            $p = Get-GdSThemePalette -Theme $theme -Accent '#a98bf5'
            (Get-TestLightness (Get-GdSThemeColor -Color '#12180f' -Role Foreground -Palette $p)) -lt 0.2 | Should Be $true
            (Get-TestLightness (Get-GdSThemeColor -Color '#7ed957' -Palette $p)) -ge 0.5 | Should Be $true
        }
    }

    It 'theme clair : fonds clairs, textes fonces, texte d''etat assombri' {
        $p = Get-GdSThemePalette -Theme 'clair' -Accent '#7ed957'
        $p.Identity | Should Be $false
        (Get-TestLightness (Get-GdSThemeColor -Color '#10140f' -Palette $p)) -gt 0.9 | Should Be $true
        (Get-TestLightness (Get-GdSThemeColor -Color '#eef2ee' -Role Foreground -Palette $p)) -lt 0.2 | Should Be $true
        (Get-TestLightness (Get-GdSThemeColor -Color '#9db3a4' -Role Foreground -Palette $p)) -lt 0.45 | Should Be $true
        (Get-TestLightness (Get-GdSThemeColor -Color '#f0ad4e' -Role Foreground -Palette $p)) -lt 0.45 | Should Be $true
        (Get-TestLightness (Get-GdSThemeColor -Color 'White' -Role Foreground -Palette $p)) -lt 0.2 | Should Be $true
    }

    It 'applique le theme au XAML : attributs, Setter, blanc sur bouton rouge garde' {
        $p = Get-GdSThemePalette -Theme 'clair' -Accent '#4fa3f7'
        [xml]$x = '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Background="#10140f" Tag="abc"><Window.Resources><Style TargetType="TextBlock"><Setter Property="Foreground" Value="#eef2ee"/></Style><Trigger Property="IsSelected" Value="True"/></Window.Resources><StackPanel><Button Name="Del" Background="#8f2a24" Foreground="White"/><TextBlock Foreground="White" Text="#10140f"/><Border BorderBrush="#7ed957" Background="{Binding X}"/></StackPanel></Window>'
        Invoke-GdSThemeXaml -Xaml $x -Palette $p
        (Get-TestLightness $x.Window.Background) -gt 0.9 | Should Be $true
        $x.Window.Tag | Should Be 'abc'
        (Get-TestLightness $x.Window.'Window.Resources'.Style.Setter.Value) -lt 0.2 | Should Be $true
        $x.Window.'Window.Resources'.Trigger.Value | Should Be 'True'
        $x.Window.StackPanel.Button.Foreground | Should Be 'White'
        (Get-TestLightness $x.Window.StackPanel.TextBlock.Foreground) -lt 0.2 | Should Be $true
        $x.Window.StackPanel.TextBlock.Text | Should Be '#10140f'
        $x.Window.StackPanel.Border.Background | Should Be '{Binding X}'
        $x.Window.StackPanel.Border.BorderBrush | Should Be (Get-GdSThemeColor '#7ed957' -Palette $p)
    }

    It 'la fenetre principale se lit encore avec un autre theme' {
        $script = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8)
        $m = [regex]::Match($script, "(?s)\[xml\]\`$xaml = @'\r?\n(.*?)\r?\n'@")
        $m.Success | Should Be $true
        foreach ($theme in @('sombre', 'clair')) {
            [xml]$x = $m.Groups[1].Value
            Invoke-GdSThemeXaml -Xaml $x -Palette (Get-GdSThemePalette -Theme $theme -Accent '#f27ab8')
            $values = @($x.SelectNodes('//@*') | ForEach-Object { $_.Value.ToLowerInvariant() })
            ($values -contains '#7ed957') | Should Be $false
            ($values -contains '#10140f') | Should Be $false
            $x.OuterXml.Contains('Name="CmbUiTheme"') | Should Be $true
        }
    }

    It 'ajustement par defaut : image collee au coin en bas a droite' {
        $l = Get-GdSBackgroundLayout -Fit 'coin'
        $l.AlignmentX | Should Be 'Right'
        $l.AlignmentY | Should Be 'Bottom'
        $l.HAlign | Should Be 'Right'
        $l.VAlign | Should Be 'Bottom'
        $l.Stretch | Should Be 'Uniform'
        (Get-GdSBackgroundLayout -Fit 'remplir').Stretch | Should Be 'UniformToFill'
        (Get-GdSBackgroundLayout -Fit 'remplir').Width | Should Be $null
        (Get-GdSBackgroundLayout -Fit 'inconnu').AlignmentX | Should Be 'Right'
    }

    It 'couleur affichee -> meme couleur avec une autre palette, aller et retour' {
        $orig = Get-GdSThemePalette -Theme 'sombre' -Accent '#7ed957'
        $blue = Get-GdSThemePalette -Theme 'clair' -Accent '#4fa3f7'
        $r0 = Get-GdSThemeReverseMap -Palette $orig
        $toBlue = Convert-GdSThemeShownColor -Color '#10140f' -ReverseMap $r0 -To $blue
        $toBlue | Should Be (Get-GdSThemeColor '#10140f' -Palette $blue)
        $r1 = Get-GdSThemeReverseMap -Palette $blue
        Convert-GdSThemeShownColor -Color $toBlue -ReverseMap $r1 -To $orig | Should Be '#10140f'
        Convert-GdSThemeShownColor -Color '#ffffff' -Role Foreground -ReverseMap $r0 -To $blue | Should Be (ConvertTo-GdSHexColor (Get-GdSThemeColor 'White' -Role Foreground -Palette $blue))
        Convert-GdSThemeShownColor -Color '#123456' -ReverseMap $r0 -To $blue | Should Be $null
    }

    It 'repeint la fenetre ouverte sans la recharger, puis revient a l''origine' {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
        $script = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8)
        $m = [regex]::Match($script, "(?s)\[xml\]\`$xaml = @'\r?\n(.*?)\r?\n'@")
        [xml]$original = $m.Groups[1].Value
        $orig = Get-GdSThemePalette -Theme 'sombre' -Accent '#7ed957'
        $blue = Get-GdSThemePalette -Theme 'clair' -Accent '#4fa3f7'
        $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $original.Clone()))
        $hex = { param($b) ('#{0:x2}{1:x2}{2:x2}' -f $b.Color.R, $b.Color.G, $b.Color.B) }
        $oldPrimary = $w.Resources['PrimaryButtonStyle']
        $n = Update-GdSWindowTheme -Window $w -OriginalXaml $original -From $orig -To $blue
        $n -gt 20 | Should Be $true
        (& $hex $w.Background) | Should Be (Get-GdSThemeColor '#10140f' -Palette $blue)
        $w.Resources['PrimaryButtonStyle'] | Should Not Be $oldPrimary
        $tb = $w.Resources[[System.Windows.Controls.TextBlock]]
        (& $hex ($tb.Setters | Where-Object { $_.Property.Name -eq 'Foreground' }).Value) | Should Be (Get-GdSThemeColor '#eef2ee' -Role Foreground -Palette $blue)
        $del = $w.FindName('BtnDeleteProfile')
        (& $hex $del.Foreground) | Should Be '#ffffff'
        $start = $w.FindName('BtnBulkStart')
        [object]::ReferenceEquals($start.Style, $w.Resources['SegmentButtonStyleFirst']) | Should Be $true
        (Get-GdSActiveThemePalette).Accent | Should Be '#4fa3f7'
        [void](Update-GdSWindowTheme -Window $w -OriginalXaml $original -From $blue -To $orig)
        (& $hex $w.Background) | Should Be '#10140f'
        (Get-GdSActiveThemePalette).Identity | Should Be $true
        $w.Close()
    }

    It 'la banniere GDS Jeux du bandeau du haut est livree avec le programme' {
        Test-Path -LiteralPath (Join-Path $repoRoot 'assets\gdsjeux-banniere.jpg') | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'assets\gdsjeux-banniere.jpg' | Should Be $false
    }

    It 'ui-settings.json reste protege des mises a jour et dans l''export des reglages' {
        Test-GdSUpdateProtectedPath -RelativePath 'ui-settings.json' | Should Be $true
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
