<#
  Capture-GdSApparence.ps1 - images de la fenetre principale avec plusieurs apparences
  (Parametres > Apparence), sans lancer GDS Jeux ni toucher a un serveur.

  Lit le XAML de GdSJeux.ps1, applique la langue et le theme comme au demarrage, place l'image de
  fond comme Update-GdSBackgroundLayout, puis enregistre un PNG par apparence et par onglet.
  Sert a verifier les couleurs dans GitHub Actions (aucun ecran ici) ; ne lit ni n'ecrit aucun
  reglage de l'installation.

  Exemple : .\tools\Capture-GdSApparence.ps1 -OutDir .\captures-apparence
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutDir)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
[System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly
Import-Module (Join-Path $root 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

$script = [System.IO.File]::ReadAllText((Join-Path $root 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8)
$m = [regex]::Match($script, "(?s)\[xml\]\`$xaml = @'\r?\n(.*?)\r?\n'@")
if (-not $m.Success) { throw 'XAML de la fenetre principale introuvable' }

$cases = @(
    @{ Name = 'origine';          Theme = 'sombre'; Accent = '#7ed957'; Bg = 'bg_ark.png';      Fit = 'coin';       Opacity = 16; Lang = 'fr' }
    @{ Name = 'sombre-bleu';      Theme = 'sombre'; Accent = '#4fa3f7'; Bg = 'bg_ark.png';      Fit = 'coin-grand'; Opacity = 25; Lang = 'fr' }
    @{ Name = 'sombre-violet';    Theme = 'sombre'; Accent = '#a98bf5'; Bg = 'bg_palworld.png'; Fit = 'remplir';    Opacity = 12; Lang = 'fr' }
    @{ Name = 'clair-vert';       Theme = 'clair';  Accent = '#7ed957'; Bg = 'bg_rust.png';     Fit = 'coin';       Opacity = 16; Lang = 'fr' }
    @{ Name = 'clair-orange-en';  Theme = 'clair';  Accent = '#f5a142'; Bg = 'bg_conan.png';    Fit = 'ajuster';    Opacity = 20; Lang = 'en' }
    # Ouverte avec les couleurs d'origine puis repeinte sans redemarrer (Update-GdSWindowTheme).
    @{ Name = 'direct-clair-bleu'; Theme = 'clair'; Accent = '#4fa3f7'; Bg = 'bg_ark.png';      Fit = 'coin';       Opacity = 16; Lang = 'fr'; Live = $true }
    @{ Name = 'direct-sombre-rose'; Theme = 'sombre'; Accent = '#f27ab8'; Bg = 'bg_ark.png';    Fit = 'coin';       Opacity = 16; Lang = 'fr'; Live = $true }
)

foreach ($c in $cases) {
    Initialize-GdSLanguage -Root $root -Language $c.Lang | Out-Null
    $palette = Get-GdSThemePalette -Theme $c.Theme -Accent $c.Accent
    $startPalette = if ($c.Live) { Get-GdSThemePalette -Theme 'sombre' -Accent '#7ed957' } else { $palette }
    [xml]$x = $m.Groups[1].Value
    Invoke-GdSLocalizeXaml -Xaml $x
    $originalXaml = $x.Clone()
    Invoke-GdSThemeXaml -Xaml $x -Palette $startPalette
    $window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    $window.WindowState = 'Normal'
    $window.WindowStartupLocation = 'Manual'
    $window.Left = 0; $window.Top = 0; $window.Width = 1600; $window.Height = 900
    $window.ShowActivated = $false

    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit(); $bmp.UriSource = New-Object System.Uri((Join-Path $root "assets\$($c.Bg)"), [System.UriKind]::Absolute)
    $bmp.CacheOption = 'OnLoad'; $bmp.EndInit()
    $brush = $window.FindName('GameThemeImageBrush')
    $layout = Get-GdSBackgroundLayout -Fit $c.Fit
    $brush.ImageSource = $bmp; $brush.Stretch = $layout.Stretch; $brush.AlignmentX = $layout.AlignmentX; $brush.AlignmentY = $layout.AlignmentY
    $banner = $window.FindName('HeaderBannerImage')
    $bannerFile = Join-Path $root 'assets\gdsjeux-banniere.jpg'
    if (-not (Test-Path -LiteralPath $bannerFile)) { $bannerFile = Join-Path $root ('assets\banner_' + ($c.Bg -replace '^bg_', '')) }
    if ($banner -and (Test-Path -LiteralPath $bannerFile)) {
        $bb = New-Object System.Windows.Media.Imaging.BitmapImage
        $bb.BeginInit(); $bb.UriSource = New-Object System.Uri($bannerFile, [System.UriKind]::Absolute); $bb.CacheOption = 'OnLoad'; $bb.EndInit()
        $banner.Source = $bb
    }
    $stack = New-Object System.Collections.Generic.Stack[object]; $stack.Push($window)
    while ($stack.Count -gt 0) {
        $node = $stack.Pop()
        if ($node -is [System.Windows.Shapes.Rectangle] -and [string]$node.Tag -eq 'GdSFond') {
            $node.Width = if ($layout.Width) { [double]$layout.Width } else { [double]::NaN }
            $node.Height = if ($layout.Height) { [double]$layout.Height } else { [double]::NaN }
            $node.HorizontalAlignment = $layout.HAlign; $node.VerticalAlignment = $layout.VAlign
            $node.Margin = $layout.Margin; $node.Opacity = $c.Opacity / 100.0
            continue
        }
        if ($node -is [System.Windows.DependencyObject]) {
            foreach ($child in [System.Windows.LogicalTreeHelper]::GetChildren($node)) { if ($child -is [System.Windows.DependencyObject]) { $stack.Push($child) } }
        }
    }
    # Quelques valeurs de demonstration pour que les combos d'Apparence ne soient pas vides.
    foreach ($pair in @(@('CmbUiTheme', $(if ($c.Theme -eq 'clair') { 1 } else { 0 })), @('CmbUiBackgroundFit', [array]::IndexOf(@('coin', 'coin-grand', 'remplir', 'ajuster', 'centre'), $c.Fit)), @('CmbUiLanguage', $(if ($c.Lang -eq 'en') { 1 } else { 0 })))) {
        $cb = $window.FindName($pair[0]); if ($cb) { $cb.SelectedIndex = [int]$pair[1] }
    }
    $acc = $window.FindName('CmbUiAccent')
    if ($acc) { $it = New-Object System.Windows.Controls.ComboBoxItem; $it.Content = $c.Accent; [void]$acc.Items.Add($it); $acc.SelectedIndex = 0 }
    $bgc = $window.FindName('CmbUiBackground')
    if ($bgc) { $it = New-Object System.Windows.Controls.ComboBoxItem; $it.Content = $c.Bg; [void]$bgc.Items.Add($it); $bgc.SelectedIndex = 0 }
    $sw = $window.FindName('UiAccentSwatch'); if ($sw) { $sw.Background = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($palette.Shades.Main) }
    $sl = $window.FindName('SldUiBackgroundOpacity'); if ($sl) { $sl.Value = $c.Opacity }
    $ot = $window.FindName('UiBackgroundOpacityText'); if ($ot) { $ot.Text = "$($c.Opacity) %" }

    $window.Show()
    $tabs = $window.FindName('MainTabs')
    if ($c.Live) {
        # Les onglets sont parcourus une fois avant (comme quelqu'un qui a deja clique dedans).
        for ($i = 0; $i -lt $tabs.Items.Count; $i++) { $tabs.SelectedIndex = $i; $window.UpdateLayout() }
        $n = Update-GdSWindowTheme -Window $window -OriginalXaml $originalXaml -From $startPalette -To $palette
        Write-Host "Repeint sans redemarrer : $n couleurs"
    }
    $targets = @(@{ Index = 0; Suffix = 'tableau-de-bord' })
    for ($i = 0; $i -lt $tabs.Items.Count; $i++) {
        $h = [string]$tabs.Items[$i].Header
        if ($h -eq 'Parametres' -or $h -eq 'Settings') { $targets += @{ Index = $i; Suffix = 'parametres' } }
        if ($h -eq 'Sauvegardes' -or $h -eq 'Backups') { $targets += @{ Index = $i; Suffix = 'sauvegardes' } }
    }
    foreach ($t in $targets) {
        $tabs.SelectedIndex = $t.Index
        $frame = New-Object System.Windows.Threading.DispatcherFrame
        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromMilliseconds(700)
        $timer.Add_Tick({ $timer.Stop(); $frame.Continue = $false }.GetNewClosure())
        $timer.Start()
        [System.Windows.Threading.Dispatcher]::PushFrame($frame)
        $w = [int]$window.ActualWidth; $h = [int]$window.ActualHeight
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($window)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $file = Join-Path $OutDir ("{0}-{1}.png" -f $c.Name, $t.Suffix)
        $fs = [System.IO.File]::Create($file); try { $enc.Save($fs) } finally { $fs.Dispose() }
        Write-Host "Capture : $file"
    }
    $window.Close()
}
Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
