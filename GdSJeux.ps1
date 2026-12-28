#Requires -Version 5.1
<#
  GDS Jeux - Gestionnaire de serveurs de jeu (Palworld, ARK: Survival Ascended, ...)
  Demarrage / arret / redemarrage, sauvegardes + rollback, configuration serveur,
  gestion des mods, controle des joueurs, mise a jour SteamCMD - via adaptateurs par jeu.
#>

param()

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Windows.Forms, System.Drawing, Microsoft.VisualBasic

# Fenetres de message dans la langue choisie (Parametres > Langue / Language) : le texte et le titre
# passent par Get-GdST quand le module est charge ; avant (erreur tres tot au demarrage), francais.
$script:GdSMsgBox = New-Object psobject
$script:GdSMsgBox | Add-Member -MemberType ScriptMethod -Name Show -Value {
    param($Text, $Title, $Buttons = 'OK', $Icon = 'None')
    $Text = [string]$Text; $Title = [string]$Title
    if (Get-Command Get-GdST -ErrorAction SilentlyContinue) {
        try { $Text = Get-GdST $Text; $Title = Get-GdST $Title } catch { }
    }
    [System.Windows.MessageBox]::Show($Text, $Title, $Buttons, $Icon)
}

# Rendu WPF logiciel (pas de Direct3D) pour tout le processus - doit etre fixe AVANT la creation de
# la premiere fenetre (splash compris). Bug reel du 2026-09-25 : GdSJeux lance a 08:31, session RDP
# deconnectee a 08:51 puis reconnectee a 16:09 -> fenetre figee (aucun clic ne repondait, seul
# "minimiser" marchait) alors que le thread UI repondait en 0 ms. C'est le probleme connu de WPF en
# rendu materiel : le peripherique D3D est perdu a la deconnexion RDP et le rendu ne reprend pas.
# Le rendu logiciel n'a pas ce probleme ; cout negligeable pour une interface de gestion comme ici.
[System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly

# Filet de securite permanent : journalise toute exception non geree, sur N'IMPORTE QUEL thread,
# dans gdsjeux-crash.log au lieu de laisser le processus mourir sans aucune trace.
# $ErrorActionPreference='Stop' rend toute erreur PowerShell terminante ; sans ce filet, une
# exception dans un gestionnaire d'evenement WPF/WinForms (StateChanged, Closing, timer...) tuerait
# le processus SANS message, SANS entree Journal des evenements Windows (observe en trouvant le
# vrai bug du 2026-09-05 ci-dessous : le vrai coupable etait ShowDialog()+Hide(), pas une
# exception, mais ce filet reste utile pour tout futur probleme du meme genre).
# DispatcherUnhandledException.Handled=$true : logue et CONTINUE plutot que de crasher - un outil
# de gestion de serveurs cense tourner en continu doit survivre a une erreur ponctuelle plutot que
# de disparaitre silencieusement.
$script:GdSCrashLogPath = Join-Path $PSScriptRoot 'gdsjeux-crash.log'
$script:SplashWindow = $null
[System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($exSender, [System.UnhandledExceptionEventArgs]$exArgs)
    [void]$exSender
    try {
        "[$(Get-Date -Format o)] AppDomain UnhandledException (IsTerminating=$($exArgs.IsTerminating)):`n$($exArgs.ExceptionObject)" |
            Out-File $script:GdSCrashLogPath -Append -Encoding UTF8
    } catch {
        # best-effort : si meme l'ecriture du log de crash echoue (disque plein, permissions...),
        # on ne peut plus rien logger de toute facon - ne pas relancer une 2e exception ici.
    }
})
if (-not [System.Windows.Application]::Current) {
    [void](New-Object System.Windows.Application)
}
[System.Windows.Application]::Current.add_DispatcherUnhandledException({
    param($dispSender, [System.Windows.Threading.DispatcherUnhandledExceptionEventArgs]$dispArgs)
    [void]$dispSender
    try {
        "[$(Get-Date -Format o)] DispatcherUnhandledException:`n$($dispArgs.Exception)" |
            Out-File $script:GdSCrashLogPath -Append -Encoding UTF8
        $dispArgs.Handled = $true
    } catch {
        # best-effort, meme raison que le handler AppDomain ci-dessus.
    }
})

# Filet pour les erreurs de DEMARRAGE (avant que la boucle d'evenements WPF tourne) : les handlers
# ci-dessus ne couvrent QUE le message loop. Une erreur terminante pendant l'execution synchrone du
# script (import module, chargement XAML, 1er Refresh-Dashboard...) est geree par PowerShell lui-meme
# -> ecrite sur stderr et le processus se ferme. Lance par "Launch GdS Jeux (silencieux).vbs"
# (WindowStyle Hidden), stderr est jete : GdS "se ferme immediatement" SANS trace ni message. Ce trap
# journalise l'erreur dans gdsjeux-crash.log ET l'affiche, pour ne plus jamais mourir en silence.
trap {
    try {
        "[$(Get-Date -Format o)] STARTUP FATAL (trap):`n$($_ | Out-String)`nScriptStackTrace:`n$($_.ScriptStackTrace)" |
            Out-File $script:GdSCrashLogPath -Append -Encoding UTF8
    } catch {}
    if ($script:SplashWindow) { try { $script:SplashWindow.Hide() } catch {} }
    try {
        $script:GdSMsgBox.Show(
            "GDS Jeux n'a pas pu demarrer :`n`n$($_.Exception.Message)`n`nDetails complets dans gdsjeux-crash.log",
            'GDS Jeux - erreur au demarrage', 'OK', 'Error') | Out-Null
    } catch {}
    break
}

# Ecran de demarrage (logo assets\gdsjeux-demarrage.png) - affiche immediatement, avant meme
# l'import du module, la verification de mise a jour et la construction du gros XAML principal
# (le plus long a charger), pour ne jamais laisser voir une fenetre vide/blanche pendant ce temps (signale par l'utilisateur,
# 2026-08-30). System.Windows.SplashScreen (la classe WPF native prevue pour ca) NE MARCHE PAS
# ici - son constructeur attend une ressource EMBARQUEE dans un assembly compile a la build (pack
# URI), pas un simple chemin de fichier sur disque ; leve "resourceAssembly ne peut pas etre null"
# des le premier essai en conditions reelles. Fenetre WPF minimale a la place (sans bordure/chrome,
# fond sombre uni PLEIN ECRAN - pas juste centree/transparente comme un premier essai : l'espace
# autour laissait voir la fenetre principale vide en dessous pendant le chargement, signale par
# l'utilisateur) - fermee automatiquement via l'evenement ContentRendered de la fenetre PRINCIPALE
# plus bas (une seule fois, au tout premier rendu reel) plutot qu'un delai fixe arbitraire.
try {
    $splashImagePath = Join-Path $PSScriptRoot 'assets\gdsjeux-demarrage.png'
    if (Test-Path -LiteralPath $splashImagePath) {
        $splashBitmap = New-Object System.Windows.Media.Imaging.BitmapImage
        $splashBitmap.BeginInit()
        $splashBitmap.UriSource = New-Object System.Uri($splashImagePath, [System.UriKind]::Absolute)
        $splashBitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $splashBitmap.EndInit()

        $splashImage = New-Object System.Windows.Controls.Image
        $splashImage.Source = $splashBitmap
        $splashImage.Width = 620
        $splashImage.Height = 620
        $splashImage.Stretch = 'Uniform'
        $splashImage.HorizontalAlignment = 'Center'
        $splashImage.VerticalAlignment = 'Center'

        $splashBorder = New-Object System.Windows.Controls.Border
        $splashBorder.CornerRadius = New-Object System.Windows.CornerRadius(14)
        $splashBorder.ClipToBounds = $true
        $splashBorder.Child = $splashImage
        $splashBorder.HorizontalAlignment = 'Center'
        $splashBorder.VerticalAlignment = 'Center'

        # Grid (pas juste le Border en Content direct) : couvre tout l'ecran avec le fond sombre,
        # l'image reste centree au milieu de cette etendue plutot que de dimensionner la fenetre a
        # la taille de l'image (SizeToContent, utilise par le premier essai).
        $splashRoot = New-Object System.Windows.Controls.Grid
        $splashRoot.Background = (New-Object System.Windows.Media.BrushConverter).ConvertFromString('#10140f')
        [void]$splashRoot.Children.Add($splashBorder)

        $script:SplashWindow = New-Object System.Windows.Window
        $script:SplashWindow.WindowStyle = 'None'
        $script:SplashWindow.Background = (New-Object System.Windows.Media.BrushConverter).ConvertFromString('#10140f')
        $script:SplashWindow.Topmost = $true
        $script:SplashWindow.ShowInTaskbar = $false
        $script:SplashWindow.ResizeMode = 'NoResize'
        $script:SplashWindow.WindowState = 'Maximized'
        $script:SplashWindow.Content = $splashRoot
        $script:SplashWindow.Show()
        # Force un vrai passage de rendu tout de suite (sinon la fenetre peut rester invisible
        # jusqu'au prochain traitement du message pump, retardé par le travail synchrone qui suit).
        $script:SplashWindow.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Render, [action]{})
        # Duree minimale d'affichage (voir ContentRendered plus bas, pres de la construction de
        # $window) - sans ca, sur une machine ou le chargement est rapide, l'image disparaissait
        # trop vite pour vraiment se voir (retour utilisateur 2026-08-30 : "je trouve sa un peu
        # trop court").
        $script:SplashShownAt = Get-Date
    }
} catch {
    $script:SplashWindow = $null
    # Best-effort : l'absence/l'echec de l'ecran de demarrage ne doit jamais empecher l'appli de
    # se lancer.
}

# L'ecran de demarrage couvre tout et reste au-dessus : il faut le cacher avant chaque question,
# sinon elle s'ouvre derriere lui et GDS Jeux semble fige. On le cache sans le fermer : fermer la
# seule fenetre ouverte arreterait l'application WPF avant la fenetre principale.
function Hide-GdSSplash {
    if ($script:SplashWindow) { try { $script:SplashWindow.Hide() } catch {} }
}
function Show-GdSSplash {
    if (-not $script:SplashWindow) { return }
    try {
        $script:SplashWindow.Show()
        $script:SplashWindow.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Render, [action]{})
    } catch {}
}

# Version publique : premier demarrage puis verification de mise a jour, AVANT la fenetre principale
# (l'ecran de demarrage est deja affiche). Chaque installation est independante : ses reglages
# restent sur cet ordinateur.
# Best-effort : aucune de ces deux etapes ne doit empecher GDS Jeux de demarrer.
$script:GdSModuleLoaded = $false
try {
    Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
    $script:GdSModuleLoaded = $true
} catch {
    # L'erreur reapparaitra plus bas et sera journalisee par le trap de demarrage.
}

if ($script:GdSModuleLoaded) {
    try { $script:GdSUiLanguage = Initialize-GdSLanguage -Root $PSScriptRoot } catch { }
}

if ($script:GdSModuleLoaded) {
    # 1) Premier demarrage : cree config.json (reglages de CET ordinateur), detecte 7-Zip et
    #    SteamCMD, et propose de telecharger SteamCMD s'il manque.
    try {
        $firstRun = Initialize-GdSFirstRun
        if ($firstRun.IsFirstRun) {
            Hide-GdSSplash
            $welcome = "Bienvenue dans GDS Jeux!`n`nC'est le premier demarrage sur cet ordinateur. Tes reglages sont crees ici, juste pour cet ordinateur : ils ne sont envoyes nulle part.`n`n"
            if ($firstRun.SevenZipPath) {
                $welcome += "7-Zip trouve : $($firstRun.SevenZipPath)`n"
            } else {
                $welcome += "7-Zip n'est pas installe. Il sert a compresser les sauvegardes : tu peux l'installer depuis 7-zip.org, puis indiquer son chemin dans les Parametres.`n"
            }
            if ($firstRun.SteamCmdPath) {
                $welcome += "SteamCMD trouve : $($firstRun.SteamCmdPath)`n"
                $script:GdSMsgBox.Show($welcome, 'GDS Jeux - bienvenue', 'OK', 'Information') | Out-Null
            } else {
                $welcome += "`nSteamCMD (l'outil gratuit de Valve qui installe les serveurs de jeu) n'est pas encore installe.`n`nVeux-tu que GDS Jeux le telecharge maintenant dans son dossier ? Ca peut prendre une ou deux minutes."
                $answer = $script:GdSMsgBox.Show($welcome, 'GDS Jeux - bienvenue', 'YesNo', 'Question')
                if ($answer -eq 'Yes') {
                    try {
                        $steamExe = Install-GdSSteamCmd
                        $script:GdSMsgBox.Show("SteamCMD est installe : $steamExe", 'GDS Jeux - SteamCMD', 'OK', 'Information') | Out-Null
                    } catch {
                        $script:GdSMsgBox.Show("SteamCMD n'a pas pu etre telecharge :`n$($_.Exception.Message)`n`nTu pourras indiquer son chemin plus tard dans les Parametres.", 'GDS Jeux - SteamCMD', 'OK', 'Warning') | Out-Null
                    }
                }
            }
        }
        if ($firstRun.IsFirstRun) {
            $wantShortcut = $script:GdSMsgBox.Show("Veux-tu un raccourci GDS Jeux sur ton bureau ?", 'GDS Jeux - raccourci', 'YesNo', 'Question')
            if ($wantShortcut -eq 'Yes') {
                try {
                    New-GdSDesktopShortcut | Out-Null
                } catch {
                    $script:GdSMsgBox.Show("Le raccourci n'a pas pu etre cree :`n$($_.Exception.Message)", 'GDS Jeux - raccourci', 'OK', 'Warning') | Out-Null
                }
            }
        }
    } catch {
        Hide-GdSSplash
        $script:GdSMsgBox.Show("Le premier demarrage n'a pas pu preparer tes reglages :`n$($_.Exception.Message)", 'GDS Jeux - premier demarrage', 'OK', 'Warning') | Out-Null
    }

    Show-GdSSplash

    # Raccourci deja sur le bureau avec l'ancienne icone : refait avec la bonne. Best-effort.
    try { Repair-GdSDesktopShortcut | Out-Null } catch {}

    # 2) Mise a jour : lit la page publique des versions (update.json). Rien n'est installe sans
    #    ton accord, et tes reglages, profils et sauvegardes ne sont jamais remplaces.
    try {
        $update = Test-GdSUpdateAvailable
        if ($update) {
            Hide-GdSSplash
            if ($update.PSObject.Properties['Kind'] -and $update.Kind -eq 'Git') {
                $question = "Une nouvelle version de GDS Jeux est disponible sur GitHub : $($update.Version).`n`n" +
                    "Tes reglages, tes serveurs et tes sauvegardes ne sont pas touches. La mise a jour avance seulement si rien ne peut etre perdu ; sinon elle ne touche a rien.`n`n" +
                    "Installer la mise a jour maintenant ?"
            } else {
                $question = "Une nouvelle version de GDS Jeux est disponible : $($update.Version) (tu as la version $(Get-GdSInstalledVersion)).`n`n" +
                    "Tes reglages, tes serveurs et tes sauvegardes ne sont pas touches, et les anciens fichiers du programme sont gardes dans le dossier update-backups.`n`n" +
                    "Installer la mise a jour maintenant ?"
            }
            $answer = $script:GdSMsgBox.Show($question, 'GDS Jeux - mise a jour', 'YesNo', 'Question')
            if ($answer -eq 'Yes') {
                $result = Invoke-GdSSelfUpdate -Release $update
                if ($result.Success) {
                    $script:GdSMsgBox.Show(
                        "La version $($update.Version) est installee.`n`nRelance GDS Jeux pour demarrer sur la nouvelle version.",
                        'GDS Jeux - mise a jour appliquee', 'OK', 'Information') | Out-Null
                    exit 0
                }
                $script:GdSMsgBox.Show(
                    "La mise a jour n'a pas pu etre installee, GDS Jeux continue sur ta version actuelle.`n`n$($result.Message)`n`nDetails dans gdsjeux-update.log",
                    'GDS Jeux - mise a jour', 'OK', 'Warning') | Out-Null
            }
        }
    } catch {
        # best-effort : la mise a jour ne doit jamais empecher GDS Jeux de demarrer.
    }
    Show-GdSSplash
}

# Module deja importe plus haut (avant la verification de mise a jour). S'il n'a pas pu l'etre,
# on reessaie ici pour que l'erreur reelle remonte au trap de demarrage (gdsjeux-crash.log).
if (-not $script:GdSModuleLoaded) {
    Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
}

# Langue de la fenetre (Parametres > Langue / Language). Francais par defaut : sans choix, rien ne
# change. Best-effort : un fichier de langue absent ou illisible laisse tout en francais.
$script:GdSUiLanguage = 'fr'
try { $script:GdSUiLanguage = Initialize-GdSLanguage -Root $PSScriptRoot } catch { $script:GdSUiLanguage = 'fr' }

# ===========================================================================
# XAML - structure de la fenetre
# ===========================================================================

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GDS Jeux - Gestionnaire de serveurs de jeu" Height="760" Width="1040"
        WindowStartupLocation="CenterScreen" WindowState="Maximized" FontSize="13" Background="#10140f">
    <Window.Resources>
        <Style TargetType="TextBlock">
            <Setter Property="Foreground" Value="#eef2ee"/>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="Foreground" Value="#eef2ee"/>
        </Style>
        <Style TargetType="Label">
            <Setter Property="Foreground" Value="#eef2ee"/>
        </Style>
        <Style TargetType="TabControl">
            <Setter Property="Background" Value="#10140f"/>
            <Setter Property="BorderThickness" Value="0"/>
        </Style>
        <Style TargetType="TabItem">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabItem">
                        <Border Name="TabBorder" Background="#1a221c" BorderBrush="#33413a" BorderThickness="1,1,1,0"
                                CornerRadius="10,10,0,0" Margin="0,0,3,0" Padding="14,8">
                            <ContentPresenter ContentSource="Header" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="TabBorder" Property="Background" Value="#7ed957"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="IsSelected" Value="True">
                    <Setter Property="Foreground" Value="#12180f"/>
                    <Setter Property="FontWeight" Value="Bold"/>
                </Trigger>
                <Trigger Property="IsSelected" Value="False">
                    <Setter Property="Foreground" Value="#9db3a4"/>
                </Trigger>
            </Style.Triggers>
        </Style>
        <!-- Bouton par defaut = neutre/secondaire (bordure, fond sombre). La plupart des actions
             de ce logiciel (Enregistrer, Actualiser, Parcourir, Annuler...) sont routinieres -
             tout mettre en vert vif par defaut (ancien comportement) diluait le signal du vert :
             plus rien ne ressortait vraiment. Reserve desormais a PrimaryButtonStyle (ci-dessous)
             pour les quelques actions reellement "principales" (demarrer, creer). Rayon de coin
             resserre (18 -> 8) : moins "app mobile en pilule", plus "console d'instruments". -->
        <Style TargetType="Button">
            <Setter Property="Background" Value="#1b2118"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#3d4a3f"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="8">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#243128"/>
                                <Setter TargetName="BtnBorder" Property="BorderBrush" Value="#5a6b5c"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Boutons "principaux" (peu nombreux, delibere) : demarrer un serveur, creer/installer.
             Style explicite (Style="{StaticResource PrimaryButtonStyle}"), jamais applique par
             defaut - c'est ce qui lui redonne son sens de signal fort. -->
        <Style x:Key="PrimaryButtonStyle" TargetType="Button">
            <Setter Property="Background" Value="#7ed957"/>
            <Setter Property="Foreground" Value="#12180f"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}" CornerRadius="8">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#5cb33a"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Segments d'un groupe de boutons "bout a bout" formant UN rectangle continu (ex: les 4
             actions groupees du Tableau de bord - Demarrer/Mettre a jour/Redemarrer/Arreter tout).
             3 variantes (coin arrondi code EN DUR dans chaque Border, pas de coin arrondi au
             milieu) plutot qu'un seul style + un Border englobant a coins arrondis avec
             ClipToBounds="True" (piege WPF trouve en testant : ClipToBounds decoupe seulement au
             RECTANGLE englobant, PAS a la forme arrondie du CornerRadius - les coins carres des
             boutons plats depassaient donc visiblement le coin arrondi du cadre). Chaque bouton
             garde sa bordure droite comme separateur (BorderThickness pose au cas par cas sur
             chaque Button, "0" sur le dernier segment). -->
        <Style x:Key="SegmentButtonStyleFirst" TargetType="Button">
            <Setter Property="Background" Value="#1b2118"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#3d4a3f"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}" CornerRadius="8,0,0,8"
                                BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#243128"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="SegmentButtonStyle" TargetType="Button">
            <Setter Property="Background" Value="#1b2118"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#3d4a3f"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#243128"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="SegmentButtonStyleLast" TargetType="Button">
            <Setter Property="Background" Value="#1b2118"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#3d4a3f"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}" CornerRadius="0,8,8,0"
                                BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#243128"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="4"/>
            <Setter Property="CaretBrush" Value="#7ed957"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8">
                            <ScrollViewer x:Name="PART_ContentHost" Margin="6,2"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="DataGrid">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="RowBackground" Value="#1c2420"/>
            <Setter Property="AlternatingRowBackground" Value="#222b25"/>
            <Setter Property="HorizontalGridLinesBrush" Value="#33413a"/>
            <Setter Property="VerticalGridLinesBrush" Value="#33413a"/>
        </Style>
        <Style TargetType="DataGridColumnHeader">
            <Setter Property="Background" Value="#16211a"/>
            <Setter Property="Foreground" Value="#7ed957"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
        </Style>
        <Style TargetType="Expander">
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="Background" Value="#1a221c"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
        </Style>
        <Style TargetType="ScrollViewer">
            <Setter Property="Background" Value="Transparent"/>
        </Style>
        <Style TargetType="GroupBox">
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="GroupBox">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <Border Grid.Row="0" Grid.RowSpan="2" Background="#10140f" BorderBrush="{TemplateBinding BorderBrush}"
                                    BorderThickness="1" CornerRadius="10" Margin="0,10,0,0"/>
                            <Border Grid.Row="0" Background="#10140f" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"
                                    CornerRadius="6" Padding="8,3" HorizontalAlignment="Left" Margin="14,0,0,0">
                                <ContentPresenter ContentSource="Header" TextElement.Foreground="#7ed957" TextElement.FontWeight="Bold"/>
                            </Border>
                            <ContentPresenter Grid.Row="1" Margin="{TemplateBinding Padding}"/>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBox">
            <!-- Le theme WPF natif du ComboBox (chrome de la fleche, popup, coins) ignore les
                 simples Setter Background/Foreground/BorderBrush ci-dessous - contrairement a
                 Button/TextBox qui ont deja leur propre ControlTemplate plus haut, ceci restait
                 blanc/carre par-dessus le fond sombre. Meme langage visuel que TextBox
                 (fond #1c2420, bordure #33413a, coins arrondis 8) + fleche/accent vert #7ed957
                 comme le reste de l'app (DataGridColumnHeader, PrimaryButtonStyle, CaretBrush). -->
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="6,4"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="24"/>
                            </Grid.ColumnDefinitions>
                            <Border Name="MainBorder" Grid.ColumnSpan="2" Background="{TemplateBinding Background}"
                                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                                    CornerRadius="8"/>
                            <ContentPresenter Name="ContentSite" Grid.Column="0" IsHitTestVisible="False"
                                               Margin="{TemplateBinding Padding}" VerticalAlignment="Center" HorizontalAlignment="Left"
                                               Content="{TemplateBinding SelectionBoxItem}"
                                               ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                               ContentTemplateSelector="{TemplateBinding ItemTemplateSelector}"/>
                            <TextBox Name="PART_EditableTextBox" Grid.Column="0" Margin="{TemplateBinding Padding}"
                                     VerticalAlignment="Center" Background="Transparent" Foreground="{TemplateBinding Foreground}"
                                     CaretBrush="#7ed957" BorderThickness="0" Focusable="True" Visibility="Collapsed"
                                     IsReadOnly="{TemplateBinding IsReadOnly}"/>
                            <ToggleButton Name="ToggleBtn" Grid.Column="1" Focusable="False" ClickMode="Press"
                                          Background="Transparent" BorderThickness="0"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="{TemplateBinding Background}"/>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <TextBlock Grid.Column="1" Text="&#9662;" Foreground="#7ed957" FontSize="10"
                                       HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                            <Popup Name="PART_Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                                   AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                                <Border Background="#1c2420" BorderBrush="#33413a" BorderThickness="1" CornerRadius="8"
                                        MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}"
                                        MaxHeight="240" Margin="0,2,0,0">
                                    <ScrollViewer Margin="3" SnapsToDevicePixels="True">
                                        <ItemsPresenter/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsEditable" Value="True">
                                <Setter TargetName="PART_EditableTextBox" Property="Visibility" Value="Visible"/>
                                <Setter TargetName="ContentSite" Property="Visibility" Value="Collapsed"/>
                            </Trigger>
                            <Trigger Property="IsEditable" Value="False">
                                <Setter TargetName="ToggleBtn" Property="Grid.ColumnSpan" Value="2"/>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="MainBorder" Property="BorderBrush" Value="#5a6b5c"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="MainBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBoxItem">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="Padding" Value="6,4"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBoxItem">
                        <Border Name="ItemBorder" Background="{TemplateBinding Background}" CornerRadius="6" Margin="2,1">
                            <ContentPresenter Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ItemBorder" Property="Background" Value="#2f6f42"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="ItemBorder" Property="Background" Value="#243128"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <!-- Illustration thematique du jeu actif (dinosaure ARK, Pal, barbare Conan, rouille
             Rust, ferme FS25) - filigrane des ONGLETS uniquement (le bandeau du haut utilise une
             simple <Image> nommee "HeaderBannerImage", pas ce Brush - voir plus bas - car un
             ImageBrush en fond de bandeau se fait TOUJOURS recadrer/zoomer par UniformToFill quand
             le conteneur est extremement plat, ce qu'un <Image Stretch="Uniform"> evite en
             affichant l'image a sa vraie proportion). Une SEULE instance d'ImageBrush partagee ici :
             Update-GameThemeAssets (GdSJeux.ps1) modifie juste sa propriete ImageSource, WPF
             propage automatiquement ce changement partout ou "GameThemeBrush" est reference
             (StaticResource suffit ici, pas besoin de DynamicResource, car c'est la MEME instance
             de Brush qui est mutee, jamais remplacee). x:Name (pas juste Name) est indispensable
             ici : ImageBrush n'est pas un FrameworkElement, un simple Name="..." plante
             XamlReader.Load au demarrage (lecon du 2026-08-28, voir CHANGELOG). -->
        <!-- Stretch="Uniform" (pas UniformToFill) : montre l'image COMPLETE sans rognage/zoom -
             UniformToFill remplissait tout le Rectangle en recadrant sur le centre, donnant
             l'effet "trop proche, on ne voit pas l'image" signale par l'utilisateur. -->
        <!-- AlignmentX/Y : l'image reste collee au coin en bas a droite du cadre (une image en hauteur
             flottait avant au milieu du cadre large). Parametres > Apparence peut changer tout ca. -->
        <ImageBrush x:Key="GameThemeBrush" x:Name="GameThemeImageBrush" Stretch="Uniform" AlignmentX="Right" AlignmentY="Bottom"/>
    </Window.Resources>
    <DockPanel>
        <!-- Fond du bandeau SOLIDE (#10140f, jamais recadre) - l'illustration thematique s'affiche
             a sa VRAIE proportion (Stretch="Uniform", jamais UniformToFill) dans une simple
             <Image> ancree a droite, hauteur fixe. UniformToFill recadrait TOUJOURS l'image pour
             remplir toute la largeur du bandeau (extremement plat, bien plus que n'importe quel
             ratio d'image raisonnable genere), ne laissant voir qu'un fragment agrandi (hanches,
             cou, porte...) - retour utilisateur 2026-09-13, corrige definitivement en changeant
             de technique plutot que de deviner un ratio source encore plus extreme. -->
        <Border DockPanel.Dock="Top" Padding="16,10" Background="#10140f">
            <DockPanel LastChildFill="False">
                <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="GDS Jeux" Foreground="White" FontSize="20" FontWeight="Bold"/>
                    <TextBlock Text=" - Gestionnaire de serveurs de jeu" Foreground="#9db3a4" FontSize="14" Margin="8,5,0,0"/>
                    <Button Name="BtnHelpGuide" Content="Guide" Padding="12,3" Margin="24,0,0,0" VerticalAlignment="Center" ToolTip="Ouvrir le guide de GDS Jeux en francais"/>
                    <Button Name="BtnHelpContact" Content="Nous joindre" Padding="12,3" Margin="8,0,0,0" VerticalAlignment="Center" ToolTip="Ouvrir le serveur Discord de GDS Jeux pour poser une question"/>
                </StackPanel>
                <Image Name="HeaderBannerImage" DockPanel.Dock="Right" Stretch="Uniform" Height="58"
                       HorizontalAlignment="Right" VerticalAlignment="Center"/>
            </DockPanel>
        </Border>

        <Border DockPanel.Dock="Bottom" Background="#16211a" Padding="10,4">
            <DockPanel>
                <!-- Barre indeterminee affichee pendant toute action passant par Invoke-Safe -
                     feedback visuel demande par l'utilisateur (2026-09-11) : sans ca, une action
                     synchrone (ex: Start-GdSServer, creation de sauvegarde) bloque le thread UI
                     WPF sans aucun signe visible que l'appli travaille encore. -->
                <ProgressBar Name="GlobalBusyBar" DockPanel.Dock="Right" Width="80" Height="10"
                             Margin="10,0,0,0" IsIndeterminate="True" Visibility="Collapsed"/>
                <TextBlock Name="GlobalStatusText" Text="Pret." Foreground="#9db3a4"/>
            </DockPanel>
        </Border>

        <Border DockPanel.Dock="Top" Background="#16211a" BorderBrush="#33413a" BorderThickness="0,0,0,1" Padding="8,6">
            <StackPanel>
                <ScrollViewer HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Disabled">
                    <StackPanel Name="GameGroupsPanel" Orientation="Horizontal"/>
                </ScrollViewer>
                <ScrollViewer HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Disabled" Margin="0,4,0,0">
                    <StackPanel Name="ServerTabsPanel" Orientation="Horizontal"/>
                </ScrollViewer>
            </StackPanel>
        </Border>

        <Grid>
        <TabControl Name="MainTabs" Margin="8">

            <!-- ============================= DASHBOARD ============================= -->
            <TabItem Header="Tableau de bord">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Background="#10140f">
                <Grid>
                <Rectangle Tag="GdSFond" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                <StackPanel Margin="10">
                    <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="12" Margin="0,0,0,10">
                        <StackPanel>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                <TextBlock Text="Serveur actif : " FontWeight="Bold" FontSize="17"/>
                                <TextBlock Name="ActiveServerNameText" Text="-" FontWeight="Bold" FontSize="17" Foreground="#7ed957"/>
                                <TextBlock Name="ActiveServerGameText" Text="" FontSize="13" Foreground="#9db3a4" VerticalAlignment="Bottom" Margin="10,0,0,3"/>
                            </StackPanel>
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="Etat: " FontWeight="Bold"/>
                                <TextBlock Name="StatusText" Text="Inconnu"/>
                                <TextBlock Text="   Joueurs: " FontWeight="Bold" Margin="20,0,0,0"/>
                                <TextBlock Name="TopPlayersCountText" Text="-"/>
                                <TextBlock Text="   PID: " FontWeight="Bold" Margin="20,0,0,0"/>
                                <TextBlock Name="PidText" Text="-"/>
                                <TextBlock Text="   Temps de fonctionnement: " FontWeight="Bold" Margin="20,0,0,0"/>
                                <TextBlock Name="UptimeText" Text="-"/>
                                <TextBlock Text="   Triche detectee (24h): " FontWeight="Bold" Margin="20,0,0,0"/>
                                <TextBlock Name="Cheat24hText" Text="-"/>
                                <Button Name="BtnReloadProfile" Content="Recharger profils" Padding="6,3" Margin="20,0,0,0"/>
                            </StackPanel>
                            <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                                <TextBlock Text="Service Windows: " FontWeight="Bold"/>
                                <TextBlock Name="ServiceStateText" Text="Non installe"/>
                                <Button Name="BtnCreateService" Content="Creer le service (demarrage auto au boot)" Padding="6,3" Margin="16,0,0,0"/>
                                <Button Name="BtnRemoveService" Content="Supprimer le service" Padding="6,3" Margin="8,0,0,0"/>
                            </StackPanel>
                            <StackPanel Name="DeleteProfilePanel" Orientation="Horizontal" Margin="0,10,0,0">
                                <TextBlock Text="Profil de serveur : " FontWeight="Bold"/>
                                <Button Name="BtnDeleteProfile" Content="Supprimer ce serveur (archive puis retire)" Padding="6,3" Margin="16,0,0,0" Background="#8f2a24" Foreground="White"/>
                            </StackPanel>
                            <StackPanel Name="DeleteProfileProgressPanel" Orientation="Horizontal" Margin="0,10,0,0" Visibility="Collapsed">
                                <TextBlock Name="DeleteProfileProgressText" Text="Suppression en cours..." VerticalAlignment="Center" Margin="0,0,10,0" Foreground="#9db3a4"/>
                                <ProgressBar Name="DeleteProfileProgressBar" Width="240" Height="18" Minimum="0" Maximum="100" Value="0"/>
                            </StackPanel>
                        </StackPanel>
                    </Border>

                    <!-- WrapPanel plutot que StackPanel : cette ligne combine desormais les
                         actions individuelles ET groupees (voir plus bas) - si la fenetre n'est
                         pas assez large pour tout tenir, le surplus redescend proprement a la
                         ligne suivante au lieu d'etre coupe/deborder du cadre (constate en reel
                         par l'utilisateur avec un StackPanel : le bandeau groupe sortait du cadre,
                         coupe au milieu de "Arreter tout"). -->
                    <WrapPanel Orientation="Horizontal" Margin="0,0,0,10">
                        <Button Name="BtnStart" Content="Demarrer" Width="86" Padding="4" Margin="0,0,5,6"/>
                        <Button Name="BtnStop" Content="Arreter" Width="86" Padding="4" Margin="0,0,5,6"/>
                        <Button Name="BtnRestart" Content="Redemarrer" Width="86" Padding="4" Margin="0,0,5,6"/>
                        <!-- Deplace depuis l'onglet Parametres (2026-11-02, demande utilisateur) : meme
                             bouton, meme code (jeu + API/plugins + verification du resultat), seul
                             l'emplacement et le libelle changent. -->
                        <Button Name="BtnUpdateServer" Content="Mettre a jour" Width="100" Padding="4" Margin="0,0,5,6" ToolTip="Verifie et installe la mise a jour du jeu, de l'API et des plugins, puis verifie le resultat"/>
                        <Button Name="BtnRefreshStatus" Content="Actualiser" Width="86" Padding="4" Margin="0,0,16,6"/>
                        <TextBlock Text="Preavis (min):" VerticalAlignment="Center" Margin="0,0,0,6"/>
                        <TextBox Name="ShutdownDelayMinutesText" Width="36" Margin="6,0,16,6" Text="5"/>
                        <!-- Actions groupees (tous les serveurs du meme jeu) - meme ligne que les
                             actions individuelles ci-dessus quand la largeur le permet (sinon
                             passe a la ligne suivante, voir WrapPanel ci-dessus). Les 4 actions
                             groupees bout a bout comme UN seul rectangle - coin arrondi code EN
                             DUR sur le 1er et le dernier bouton (voir SegmentButtonStyleFirst/
                             SegmentButtonStyleLast), pas de Border englobant avec ClipToBounds
                             (ne suit pas la forme arrondie, seulement le rectangle englobant). -->
                        <TextBlock Name="BulkActionsGameText" Text="Actions groupees :" FontWeight="Bold" VerticalAlignment="Center" Margin="0,0,8,6"/>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <Button Name="BtnBulkStart" Content="Demarrer tout" Padding="10,5" Style="{StaticResource SegmentButtonStyleFirst}" BorderThickness="1,1,1,1"/>
                            <Button Name="BtnBulkUpdate" Content="Mettre a jour tout" Padding="10,5" Style="{StaticResource SegmentButtonStyle}" BorderThickness="0,1,1,1"/>
                            <Button Name="BtnBulkRestart" Content="Redemarrer tout" Padding="10,5" Style="{StaticResource SegmentButtonStyle}" BorderThickness="0,1,1,1"/>
                            <Button Name="BtnBulkStop" Content="Arreter tout" Padding="10,5" Style="{StaticResource SegmentButtonStyleLast}" BorderThickness="0,1,1,1"/>
                        </StackPanel>
                        <TextBlock Name="BulkActionsStatusText" Text="" Foreground="#9db3a4" VerticalAlignment="Center" Margin="10,0,0,6"/>
                        <!-- Progression visible d'une action groupee en arriere-plan (arret / demarrage / mise a jour) :
                             determinee (x/N serveurs) des que des resultats arrivent, sinon animee. -->
                        <ProgressBar Name="BulkActionsProgress" Width="240" Height="14" Margin="10,0,0,6" Visibility="Collapsed"/>
                    </WrapPanel>
                    <!-- Progression/resultat du bouton "Mettre a jour" (deplace avec lui depuis Parametres). -->
                    <TextBlock Name="UpdateStatusText" Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,-4,0,4"/>
                    <!-- Version publique : barre qui bouge pendant l'installation / mise a jour SteamCMD
                         (animee tant que SteamCMD n'a pas ecrit de pourcentage, puis en %). -->
                    <ProgressBar Name="UpdateProgressBar" Height="8" Margin="0,0,0,10" IsIndeterminate="True" Visibility="Collapsed"/>

                    <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,10" Background="#3a3320">
                        <StackPanel>
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Name="PendingActionText" Text="Aucun arret/redemarrage programme." VerticalAlignment="Center"/>
                                <Button Name="BtnCancelPendingAction" Content="Annuler" Padding="6,4" Margin="20,0,0,0" IsEnabled="False"/>
                            </StackPanel>
                            <!-- Barre animee pendant l'arret/redemarrage d'UN serveur (execute en arriere-plan : la fenetre ne gele plus) -->
                            <ProgressBar Name="PendingActionProgress" Height="12" Margin="0,8,0,0" IsIndeterminate="True" Visibility="Collapsed"/>
                        </StackPanel>
                    </Border>

                    <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,10">
                        <StackPanel Orientation="Horizontal">
                            <CheckBox Name="ScheduledRestartEnabledCheck" Content="Redemarrage quotidien automatique a" VerticalAlignment="Center" Margin="0,0,10,0"/>
                            <TextBox Name="ScheduledRestartTimeText" Width="60" Text="05:00" Margin="0,0,10,0"/>
                            <CheckBox Name="ScheduledRestartUpdateCheck" Content="Maj du jeu (SteamCMD) avant redemarrage" VerticalAlignment="Center" Margin="0,0,10,0"/>
                            <Button Name="BtnSaveScheduledRestart" Content="Enregistrer" Padding="6,4" Margin="0,0,20,0"/>
                            <TextBlock Name="ScheduledRestartStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Border>

                    <StackPanel Orientation="Horizontal" Margin="0,0,0,10">
                        <TextBox Name="QuickMessageBox" Width="420" Padding="4" Text="Message aux joueurs..."/>
                        <Button Name="BtnBroadcastQuick" Content="Annoncer" Width="110" Padding="6" Margin="6,0,0,0"/>
                        <Button Name="BtnSaveWorldQuick" Content="Sauver le monde" Width="140" Padding="6" Margin="6,0,0,0"/>
                        <Border Name="OnlinePlayersBadge" Background="#2f6f42" CornerRadius="12" Padding="10,4" Margin="14,0,0,0" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Name="OnlinePlayersBadgeText" Text="-" FontWeight="Bold" Foreground="White" VerticalAlignment="Center"/>
                                <TextBlock Text=" en ligne" Foreground="White" Margin="3,0,0,0" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                    </StackPanel>

                    <Grid Height="440">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="16"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>

                        <Grid Grid.Column="0">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,4">
                                <TextBlock Text="Journal du serveur" FontWeight="Bold" VerticalAlignment="Center"/>
                                <Button Name="BtnRefreshLog" Content="Actualiser le journal" Padding="4" Margin="10,0,0,0"/>
                            </StackPanel>
                            <TextBox Name="LogViewer" Grid.Row="1" IsReadOnly="True" FontFamily="Consolas" FontSize="12"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                                     TextWrapping="NoWrap" Background="#0d1117" Foreground="#c9d1d9"/>
                        </Grid>

                        <Grid Grid.Column="2" Name="ChatSection">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>
                            <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,4">
                                <TextBlock Text="Chat du serveur" FontWeight="Bold" VerticalAlignment="Center"/>
                                <Button Name="BtnRefreshChat" Content="Actualiser le chat" Padding="4" Margin="10,0,0,0"/>
                            </StackPanel>
                            <TextBox Name="ChatViewer" Grid.Row="1" IsReadOnly="True" FontFamily="Consolas" FontSize="12"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                                     TextWrapping="Wrap" Background="#0d1117" Foreground="#c9d1d9"/>
                            <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,6,0,0">
                                <TextBox Name="ChatSendText" Width="260" Padding="4"/>
                                <Button Name="BtnChatSend" Content="Envoyer au chat" Width="130" Padding="6" Margin="6,0,0,0"/>
                            </StackPanel>
                        </Grid>
                    </Grid>
                </StackPanel>
                </Grid>
                </ScrollViewer>
            </TabItem>

            <!-- ============================= BACKUPS ============================= -->
            <TabItem Header="Sauvegardes">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <TextBlock Grid.Row="0" Name="BackupsSummaryText" Text="0 sauvegarde" Margin="0,0,0,8"/>

                    <WrapPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                        <Button Name="BtnBackupNow" Content="Sauvegarder maintenant" Width="170" Padding="6" Margin="0,0,6,0" Style="{StaticResource PrimaryButtonStyle}"/>
                        <Button Name="BtnRestoreBackup" Content="Restaurer la selection" Width="170" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnDeleteBackup" Content="Supprimer la selection" Width="170" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnClearArkCurrentSave" Content="Vider la carte ARK" Width="150" Padding="6" Margin="0,0,6,0" ToolTip="Arrete le serveur si necessaire, cree une sauvegarde de securite, puis supprime le monde ARK actif." Visibility="Collapsed"/>
                        <Button Name="BtnOpenBackupFolder" Content="Ouvrir le dossier" Width="140" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnVerifyBackups" Content="Verifier l'integrite" Width="150" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnRefreshBackups" Content="Actualiser" Width="110" Padding="6"/>
                    </WrapPanel>

                    <DataGrid Name="BackupsGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                              SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False" Margin="0,0,0,10">
                        <DataGrid.Columns>
                            <DataGridTextColumn Header="Date / Heure" Binding="{Binding Timestamp}" Width="180"/>
                            <DataGridTextColumn Header="Type" Binding="{Binding Trigger}" Width="120"/>
                            <DataGridTextColumn Header="Compresse" Binding="{Binding Compressed}" Width="90"/>
                            <DataGridTextColumn Header="Taille (Mo)" Binding="{Binding SizeMB}" Width="110"/>
                            <DataGridTextColumn Header="Chemin" Binding="{Binding Path}" Width="*"/>
                        </DataGrid.Columns>
                    </DataGrid>

                    <Border Grid.Row="3" BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="12">
                        <StackPanel>
                            <TextBlock Text="Sauvegarde automatique" FontWeight="Bold" Margin="0,0,0,8"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                <CheckBox Name="AutoBackupEnabledCheck" Content="Activer" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <TextBlock Text="Intervalle (minutes):" VerticalAlignment="Center"/>
                                <TextBox Name="AutoBackupIntervalText" Width="60" Margin="6,0,20,0"/>
                                <TextBlock Text="Retention (jours):" VerticalAlignment="Center"/>
                                <TextBox Name="AutoBackupRetentionText" Width="60" Margin="6,0,20,0"/>
                                <Button Name="BtnSaveAutoBackup" Content="Enregistrer" Padding="6,4"/>
                            </StackPanel>
                            <TextBlock Name="AutoBackupTaskStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,4"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                <CheckBox Name="BackupSummaryEnabledCheck" Content="Resume quotidien des sauvegardes (jeu + Discord) a" VerticalAlignment="Center" Margin="0,0,10,0"/>
                                <TextBox Name="BackupSummaryTimeText" Width="60" Text="08:00" Margin="0,0,0,0"/>
                            </StackPanel>
                            <TextBlock Name="BackupSummaryTaskStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,10"/>

                            <TextBlock Text="Compression 7-Zip" FontWeight="Bold" Margin="0,0,0,8"/>
                            <StackPanel Orientation="Horizontal">
                                <CheckBox Name="Compress7ZipEnabledCheck" Content="Compresser les sauvegardes" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <TextBlock Text="7z.exe:" VerticalAlignment="Center"/>
                                <TextBox Name="SevenZipPathText" Width="300" Margin="6,0,6,0"/>
                                <Button Name="BtnBrowseSevenZip" Content="Parcourir" Padding="6,4" Margin="0,0,20,0"/>
                                <Button Name="BtnSaveCompressionSettings" Content="Enregistrer" Padding="6,4"/>
                            </StackPanel>
                        </StackPanel>
                    </Border>
                </Grid>
            </TabItem>

            <!-- ============================= CONFIGURATION ============================= -->
            <TabItem Header="Configuration" Name="TabConfiguration">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <StackPanel Grid.Row="0" Margin="0,0,0,10">
                        <TextBlock Name="ConfigFieldsDriftText" Foreground="#f0c419" TextWrapping="Wrap" Margin="0,0,0,8" Visibility="Collapsed"/>
                        <StackPanel Orientation="Horizontal">
                            <Button Name="BtnSaveConfigFields" Content="Enregistrer" Width="140" Padding="6" Style="{StaticResource PrimaryButtonStyle}"/>
                            <TextBlock Name="ConfigFieldsStatusText" VerticalAlignment="Center" Margin="10,0,0,0" Foreground="#9db3a4"/>
                        </StackPanel>
                    </StackPanel>

                    <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                        <StackPanel>
                            <StackPanel Name="ConfigFieldsHost"/>

                    <Expander Name="LaunchCommandExpander" Header="Ligne de commande de lancement (apercu, lecture seule)" Margin="0,10,0,0" IsExpanded="True">
                        <StackPanel Margin="0,8,0,0">
                            <TextBlock Text="Reconstruite a partir des champs ci-dessus (pas encore enregistree si tu viens d'y toucher). Pour ajouter un argument non liste, utilise le champ 'Arguments de lancement supplementaires' plus haut." Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <TextBox Name="LaunchCommandText" IsReadOnly="True" AcceptsReturn="True" TextWrapping="Wrap" Height="70" FontFamily="Consolas" FontSize="11" Background="#1a1f18"/>
                        </StackPanel>
                    </Expander>

                    <Expander Name="RawConfigExpander" Header="Edition avancee (ligne OptionSettings brute)" Margin="0,10,0,0">
                        <StackPanel Margin="0,8,0,0">
                            <TextBlock Text="Modifie n'importe quel champ, y compris ceux non listes ci-dessus. Redemarrage du serveur requis." Foreground="#9db3a4" Margin="0,0,0,6"/>
                            <TextBox Name="ConfigRawText" AcceptsReturn="True" TextWrapping="Wrap" Height="140" FontFamily="Consolas" FontSize="11"/>
                            <Button Name="BtnSaveRawConfig" Content="Enregistrer (avance)" Width="180" Padding="6" Margin="0,8,0,0" HorizontalAlignment="Left"/>
                        </StackPanel>
                    </Expander>

                    <Expander Name="ArkIniExpander" Header="Configuration complete ARK (GameUserSettings.ini / Game.ini)" Margin="0,10,0,0" IsExpanded="True">
                        <StackPanel Margin="0,8,0,0">
                            <TextBlock Text="Contenu integral des deux fichiers .ini - tous les reglages du jeu, pas seulement ceux listes plus haut. Redemarrage du serveur requis apres enregistrement." Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <!-- Replie par defaut (2026-09-27, demande utilisateur) : l'assistant a lui
                                 seul depassait 500px et forcait a defiler avant d'atteindre les .ini
                                 juste en dessous. Toujours accessible en un clic, mais plus permanent. -->
                            <Expander Header="Assistant Game.ini ARK (stacks, stats, catalogue de reglages)" Margin="0,0,0,10" Padding="8" IsExpanded="False">
                                <StackPanel Margin="0,8,0,0">
                                    <TextBlock Text="Genere les lignes sans devoir retenir les noms internes. Le texte Game.ini ci-dessous est modifie; clique ensuite sur Enregistrer les 2 fichiers pour ecrire sur disque." Foreground="#9db3a4" Margin="0,0,0,8" TextWrapping="Wrap"/>

                                    <TextBlock Text="Stacks d'items absents de Game.ini" FontWeight="Bold" Foreground="#eef2ee" Margin="0,0,0,4"/>
                                    <TextBlock Text="La liste montre seulement les items sans ConfigOverrideItemMaxQuantity dans le Game.ini charge. Cherche ex: sel, salt, bois, wood; une classe de mod peut aussi etre collee dans le champ." Foreground="#9db3a4" Margin="0,0,0,4" TextWrapping="Wrap"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                        <TextBlock Text="Chercher :" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                        <TextBox Name="ArkStackSearchText" Width="320" Padding="4" VerticalContentAlignment="Center" ToolTip="ex: sel, salt, preserving, raw, bois, wood ou PrimalItem..._C"/>
                                    </StackPanel>
                                    <ListBox Name="ArkStackItemList" Height="110" Margin="0,0,0,4" FontFamily="Consolas" FontSize="11" Background="#12180f" Foreground="#eef2ee" BorderBrush="#33413a"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                        <TextBlock Text="Quantite" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                        <TextBox Name="ArkStackQuantityText" Width="80" Text="10000" Margin="0,0,6,0"/>
                                        <Button Name="BtnApplyArkStackOverride" Content="Ajouter/remplacer" Padding="6,4"/>
                                    </StackPanel>
                                    <TextBlock Name="ArkStackStatusText" Foreground="#9db3a4" Margin="0,0,0,8" TextWrapping="Wrap"/>

                                    <TextBlock Text="Multiplicateurs de stats" FontWeight="Bold" Foreground="#eef2ee" Margin="0,0,0,4"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                        <ComboBox Name="ArkStatGroupCombo" Width="370" Margin="0,0,6,0"/>
                                        <ComboBox Name="ArkStatIndexCombo" Width="180" Margin="0,0,6,0"/>
                                        <TextBlock Text="Valeur" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                        <TextBox Name="ArkStatMultiplierText" Width="70" Text="1.0" Margin="0,0,6,0"/>
                                        <Button Name="BtnApplyArkStatMultiplier" Content="Ajouter/remplacer" Padding="6,4"/>
                                    </StackPanel>
                                    <TextBlock Name="ArkStatStatusText" Foreground="#9db3a4" Margin="0,0,0,8" TextWrapping="Wrap"/>
                                    <Popup Name="ArkStatIndexDescriptionPopup" Placement="Bottom" AllowsTransparency="True" PopupAnimation="Fade" StaysOpen="True">
                                        <Border Background="#0f140d" BorderBrush="#7ed957" BorderThickness="1" CornerRadius="6" Padding="10,7" MaxWidth="380">
                                            <TextBlock Name="ArkStatIndexDescriptionText" TextWrapping="Wrap" Foreground="#eef2ee"/>
                                        </Border>
                                    </Popup>

                                    <TextBlock Text="Catalogue complet des reglages ARK" FontWeight="Bold" Foreground="#7ed957" Margin="0,12,0,4"/>
                                    <TextBlock Text="Cherche parmi tous les reglages documentes, meme s'ils ne sont pas encore dans tes fichiers. Le statut indique s'il est deja present; choisis une valeur puis ajoute ou remplace la ligne dans le bon fichier et la bonne section." Foreground="#9db3a4" Margin="0,0,0,4" TextWrapping="Wrap"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                        <TextBlock Text="Chercher :" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                        <TextBox Name="ArkSettingSearchText" Width="420" Padding="4" VerticalContentAlignment="Center" ToolTip="ex: taming, XP, recolte, bebe, structure, PvE ou nom interne du reglage"/>
                                    </StackPanel>
                                    <ListBox Name="ArkSettingList" Height="150" Margin="0,0,0,4" FontFamily="Consolas" FontSize="11" Background="#12180f" Foreground="#eef2ee" BorderBrush="#33413a"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                        <TextBlock Text="Valeur :" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                        <TextBox Name="ArkSettingValueText" Width="180" Padding="4" VerticalContentAlignment="Center" Margin="0,0,6,0"/>
                                        <Button Name="BtnAddArkSetting" Content="Ajouter/remplacer ce reglage" Padding="8,4"/>
                                    </StackPanel>
                                    <TextBlock Name="ArkSettingStatusText" Foreground="#9db3a4" Margin="0,0,0,4" TextWrapping="Wrap"/>
                                </StackPanel>
                            </Expander>
                            <WrapPanel Margin="0,0,0,6">
                                <Button Name="BtnLoadArkIniFiles" Content="Recharger les 2 fichiers" Width="190" Padding="6" Margin="0,0,6,6"/>
                                <Button Name="BtnSaveArkIniFiles" Content="Enregistrer les 2 fichiers" Width="190" Padding="6" Margin="0,0,6,6"/>
                                <Button Name="BtnOpenArkConfigFolder" Content="Ouvrir le dossier de configuration" Width="220" Padding="6" Margin="0,0,6,6"/>
                            </WrapPanel>
                            <!-- Recherche .ini sur SA PROPRE ligne (avant : en bout d'une ligne de ~940px, le champ
                                 passait hors de l'ecran, scroll horizontal desactive -> invisible; signale 2026-09-20). -->
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                <TextBlock Text="Rechercher seulement dans le texte deja present :" FontWeight="Bold" Foreground="#eef2ee" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBox Name="ArkIniSearchBox" Width="260" Padding="4" VerticalContentAlignment="Center" ToolTip="Cherche dans GameUserSettings.ini ET Game.ini (Entree = occurrence suivante)"/>
                                <Button Name="BtnArkIniSearch" Content="Rechercher" Width="110" Padding="6" Margin="6,0,0,0"/>
                                <TextBlock Name="ArkIniSearchStatus" VerticalAlignment="Center" Margin="8,0,0,0" Foreground="#9db3a4"/>
                            </StackPanel>
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="10"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock Text="GameUserSettings.ini" Foreground="#eef2ee" Margin="0,4,0,4"/>
                                    <TextBox Name="ArkGameUserSettingsText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" Height="380" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Game.ini" Foreground="#eef2ee" Margin="0,4,0,4"/>
                                    <TextBox Name="ArkGameIniText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" Height="380" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                            </Grid>
                        </StackPanel>
                    </Expander>

                    <Expander Name="ConanIniExpander" Header="Configuration complete Conan (Engine.ini / Game.ini / ServerSettings.ini)" Margin="0,10,0,0" IsExpanded="True">
                        <StackPanel Margin="0,8,0,0">
                            <TextBlock Text="Contenu integral des trois fichiers .ini Conan - tous les reglages du jeu, pas seulement ceux listes plus haut. Redemarrage du serveur requis apres enregistrement." Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                <Button Name="BtnLoadConanIniFiles" Content="Recharger les 3 fichiers" Width="190" Padding="6" Margin="0,0,6,0"/>
                                <Button Name="BtnSaveConanIniFiles" Content="Enregistrer les 3 fichiers" Width="190" Padding="6"/>
                            </StackPanel>
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="10"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="10"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock Text="Engine.ini" Foreground="#eef2ee" Margin="0,4,0,4"/>
                                    <TextBox Name="ConanEngineIniText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" Height="380" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Game.ini" Foreground="#eef2ee" Margin="0,4,0,4"/>
                                    <TextBox Name="ConanGameIniText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" Height="380" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                                <StackPanel Grid.Column="4">
                                    <TextBlock Text="ServerSettings.ini" Foreground="#eef2ee" Margin="0,4,0,4"/>
                                    <TextBox Name="ConanServerSettingsIniText" AcceptsReturn="True" TextWrapping="NoWrap" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto" Height="380" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                            </Grid>
                        </StackPanel>
                    </Expander>
                        </StackPanel>
                    </ScrollViewer>
                </Grid>
            </TabItem>

            <!-- ============================= ENGRAMMES ARK ============================= -->
            <TabItem Header="Engrammes ARK" Name="TabArkEngrams" Visibility="Collapsed">
                <Grid Margin="12" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="7" Fill="{StaticResource GameThemeBrush}" Opacity="0.12" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <TextBlock Grid.Row="0" Text="Engrammes ARK a desactiver" FontSize="22" FontWeight="Bold" Foreground="#eef2ee" Margin="0,0,0,6"/>
                    <TextBlock Grid.Row="1" Text="Cherche visuellement un engramme disponible, selectionne sa carte, puis desactive-le. La modification est preparee dans Game.ini : retourne ensuite dans Config pour enregistrer les 2 fichiers." Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,0,0,10"/>

                    <WrapPanel Grid.Row="2" Margin="0,0,0,5">
                        <ComboBox Name="ArkEngramCombo" Width="620" IsEditable="True" IsTextSearchEnabled="True" Margin="0,0,8,5" ToolTip="Champ manuel pour une classe de mod EngramEntry_*_C"/>
                        <Button Name="BtnDisableArkEngram" Content="Desactiver" Padding="12,6" Margin="0,0,8,5" Style="{StaticResource PrimaryButtonStyle}"/>
                        <Button Name="BtnRestoreArkEngram" Content="Retirer la restriction" Padding="12,6" Margin="0,0,0,5"/>
                    </WrapPanel>
                    <TextBlock Grid.Row="3" Name="ArkEngramStatusText" Foreground="#9db3a4" Margin="0,0,0,10" TextWrapping="Wrap"/>

                    <StackPanel Grid.Row="4" Orientation="Horizontal" Margin="0,0,0,8">
                        <TextBlock Text="Rechercher dans les 617 engrammes :" FontWeight="Bold" Foreground="#eef2ee" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <TextBox Name="ArkEngramGallerySearch" Width="420" Padding="5" VerticalContentAlignment="Center" ToolTip="Exemples : porte, gateway, tourelle, turret, selle, saddle, tek"/>
                    </StackPanel>

                    <ListBox Grid.Row="5" Name="ArkEngramGallery" Margin="0,0,0,6" Background="#12180f" BorderBrush="#33413a" ScrollViewer.HorizontalScrollBarVisibility="Disabled" ScrollViewer.VerticalScrollBarVisibility="Auto">
                        <ListBox.ItemsPanel>
                            <ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate>
                        </ListBox.ItemsPanel>
                        <ListBox.ItemTemplate>
                            <DataTemplate>
                                <Border Width="150" MinHeight="164" Margin="5" Padding="7" Background="#1a2418" BorderBrush="#33413a" BorderThickness="1" CornerRadius="6" ToolTip="{Binding Display}">
                                    <StackPanel>
                                        <Image Source="{Binding IconUri}" Width="96" Height="96" HorizontalAlignment="Center" Stretch="Uniform"/>
                                        <TextBlock Text="{Binding FriendlyName}" TextWrapping="Wrap" TextAlignment="Center" FontSize="12" FontWeight="Bold" Foreground="#eef2ee" Margin="0,4,0,0"/>
                                        <TextBlock Text="{Binding Subtitle}" TextWrapping="Wrap" TextAlignment="Center" FontSize="10" Foreground="#9db3a4" Margin="0,2,0,0"/>
                                    </StackPanel>
                                </Border>
                            </DataTemplate>
                        </ListBox.ItemTemplate>
                    </ListBox>
                    <TextBlock Grid.Row="6" Name="ArkEngramGalleryStatus" Foreground="#9db3a4" TextWrapping="Wrap"/>
                </Grid>
            </TabItem>

            <!-- ============================= MODS ============================= -->
            <TabItem Header="Mods" Name="TabMods">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <StackPanel Name="PalworldModsSection" Grid.Row="0">
                        <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="12" Margin="0,0,0,10">
                            <StackPanel>
                                <CheckBox Name="ModsEnabledCheck" Content="Activer le support des mods (Steam Workshop)" Margin="0,0,0,8"/>
                                <StackPanel Orientation="Horizontal">
                                    <TextBlock Text="Dossier Workshop:" VerticalAlignment="Center" Width="130"/>
                                    <TextBox Name="WorkshopRootDirText" Width="420"/>
                                    <Button Name="BtnSaveModSettings" Content="Enregistrer" Width="120" Padding="6" Margin="10,0,0,0"/>
                                </StackPanel>
                            </StackPanel>
                        </Border>

                        <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                            <TextBlock Text="Contenu du dossier Mods (installation manuelle: glisser-deposer vos fichiers de mod)" VerticalAlignment="Center" Margin="0,0,10,0"/>
                            <Button Name="BtnOpenModsFolder" Content="Ouvrir le dossier" Padding="6,4" Margin="0,0,6,0"/>
                            <Button Name="BtnDeleteModItem" Content="Supprimer la selection" Padding="6,4" Margin="0,0,6,0"/>
                            <Button Name="BtnRefreshMods" Content="Actualiser" Padding="6,4"/>
                        </StackPanel>

                        <DataGrid Name="ModsGrid" Height="300" AutoGenerateColumns="False" IsReadOnly="True"
                                  SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False">
                            <DataGrid.Columns>
                                <DataGridTextColumn Header="Nom" Binding="{Binding Name}" Width="*"/>
                                <DataGridTextColumn Header="Type" Binding="{Binding TypeLabel}" Width="100"/>
                                <DataGridTextColumn Header="Taille (Ko)" Binding="{Binding SizeKB}" Width="110"/>
                                <DataGridTextColumn Header="Modifie" Binding="{Binding LastModified}" Width="170"/>
                            </DataGrid.Columns>
                        </DataGrid>
                    </StackPanel>

                    <Grid Name="RustModsSection" Grid.Row="0">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="3*"/>
                            <ColumnDefinition Width="12"/>
                            <ColumnDefinition Width="2*"/>
                        </Grid.ColumnDefinitions>

                        <!-- Cote gauche : recherche uMod -->
                        <Grid Grid.Column="0">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>

                            <TextBlock Grid.Row="0" Text="Recherche de plugins Oxide/uMod (Rust uniquement) - installe le fichier .cs directement dans oxide\plugins\" TextWrapping="Wrap" Margin="0,0,0,8"/>

                            <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                                <TextBox Name="RustModSearchText" Width="320" Margin="0,0,10,0"/>
                                <Button Name="BtnSearchRustMods" Content="Rechercher sur uMod" Padding="6,4" Margin="0,0,10,0"/>
                                <TextBlock Name="RustModSearchStatusText" VerticalAlignment="Center" Foreground="#9db3a4"/>
                            </StackPanel>

                            <DataGrid Name="RustModSearchResultsGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                                      SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False"
                                      VerticalScrollBarVisibility="Auto" CanUserResizeColumns="True"
                                      ToolTip="Double-cliquez sur un plugin pour ouvrir sa page umod.org (description complete, commentaires)">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Nom" Binding="{Binding Name}" Width="160"/>
                                    <DataGridTextColumn Header="Auteur" Binding="{Binding Author}" Width="120"/>
                                    <DataGridTextColumn Header="Description" Binding="{Binding Description}" Width="*"/>
                                    <DataGridTextColumn Header="Version" Binding="{Binding LatestVersion}" Width="80"/>
                                    <DataGridTextColumn Header="Telechargements" Binding="{Binding Downloads}" Width="110"/>
                                </DataGrid.Columns>
                            </DataGrid>

                            <StackPanel Grid.Row="3" Orientation="Horizontal" Margin="0,8,0,0">
                                <Button Name="BtnInstallRustModFromSearch" Content="Installer la selection sur ce serveur" Width="260" Padding="6"/>
                                <TextBlock Name="RustModInstallStatusText" VerticalAlignment="Center" Foreground="#9db3a4" Margin="10,0,0,0"/>
                            </StackPanel>
                        </Grid>

                        <!-- Separateur visuel entre les deux colonnes -->
                        <Border Grid.Column="1" BorderBrush="#33413a" BorderThickness="1,0,0,0" Margin="6,0"/>

                        <!-- Cote droit : plugins deja installes sur ce serveur -->
                        <Grid Grid.Column="2">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>

                            <TextBlock Grid.Row="0" Text="Plugins installes sur ce serveur (oxide\plugins)" FontWeight="Bold" Margin="0,0,0,8"/>

                            <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                                <Button Name="BtnRefreshRustPlugins" Content="Actualiser" Padding="6,4" Margin="0,0,6,0"/>
                                <Button Name="BtnOpenOxidePluginsFolder" Content="Ouvrir le dossier" Padding="6,4" Margin="0,0,6,0"/>
                                <Button Name="BtnToggleRustPlugin" Content="Activer / Desactiver" Padding="6,4" Margin="0,0,6,0"/>
                                <Button Name="BtnDeleteRustPlugin" Content="Supprimer" Padding="6,4"/>
                            </StackPanel>

                            <DataGrid Name="RustInstalledPluginsGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                                      SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False"
                                      VerticalScrollBarVisibility="Auto">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Nom" Binding="{Binding Name}" Width="*"/>
                                    <DataGridTextColumn Header="Statut" Binding="{Binding Statut}" Width="90"/>
                                    <DataGridTextColumn Header="Taille (Ko)" Binding="{Binding SizeKB}" Width="90"/>
                                    <DataGridTextColumn Header="Modifie" Binding="{Binding LastModified}" Width="140"/>
                                </DataGrid.Columns>
                            </DataGrid>

                            <Expander Grid.Row="3" Header="Editer la config d'un plugin (oxide\config\*.json)" Margin="0,10,0,0" IsExpanded="False">
                                <StackPanel Margin="0,8,0,0">
                                    <TextBlock Text="Reglages complets du plugin (quantites de loot, vie des structures, etc.). Le fichier n'existe qu'apres au moins un demarrage du serveur avec le plugin actif. Le serveur doit etre ARRETE pour enregistrer - la sauvegarde le verifie et refuse sinon." Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,0,0,8"/>
                                    <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                        <ComboBox Name="RustPluginConfigCombo" Width="220" Margin="0,0,6,0"/>
                                        <Button Name="BtnRefreshRustPluginConfigList" Content="Actualiser la liste" Padding="6,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnLoadRustPluginConfig" Content="Charger" Padding="6,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnSaveRustPluginConfig" Content="Enregistrer (serveur arrete requis)" Padding="6,4"/>
                                    </StackPanel>
                                    <TextBox Name="RustPluginConfigJsonText" AcceptsReturn="True" TextWrapping="NoWrap"
                                              HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Auto"
                                              Height="220" FontFamily="Consolas" FontSize="11"/>
                                </StackPanel>
                            </Expander>
                        </Grid>
                    </Grid>

                    <Grid Name="ArkModsSection" Grid.Row="0">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="3*"/>
                            <ColumnDefinition Width="12"/>
                            <ColumnDefinition Width="2*"/>
                        </Grid.ColumnDefinitions>

                        <!-- Cote gauche : ajout manuel d'un mod CurseForge par ID (pas de recherche integree -
                             l'API de recherche CurseForge exige une cle 3rd-party approuvee manuellement par
                             Overwolf, contrairement a umod.org/Rust - voir BtnBrowseArkCurseForge ci-dessous) -->
                        <Grid Grid.Column="0">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>

                            <TextBlock Grid.Row="0" Text="Trouve un mod sur curseforge.com/ark-survival-ascended/mods, puis colle son ID numerique ici (visible sous 'Project ID' dans la barre laterale de la page du mod). Le nom est auto-repris si GdS l'a deja vu sur une autre map; sinon inscris-le pour eviter un affichage par numero." TextWrapping="Wrap" Margin="0,0,0,8"/>

                            <Button Grid.Row="1" Name="BtnBrowseArkCurseForge" Content="Parcourir CurseForge dans le navigateur" HorizontalAlignment="Left" Padding="6,4" Margin="0,0,0,10"/>

                            <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,0,0,8">
                                <TextBlock Text="ID du mod:" VerticalAlignment="Center" Width="90"/>
                                <TextBox Name="ArkModIdText" Width="140" Margin="0,0,16,0"/>
                                <TextBlock Text="Nom (auto si connu):" VerticalAlignment="Center" Width="130"/>
                                <TextBox Name="ArkModNameText" Width="200"/>
                            </StackPanel>

                            <StackPanel Grid.Row="3" VerticalAlignment="Top" Orientation="Horizontal" Margin="0,0,0,0">
                                <Button Name="BtnInstallArkModById" Content="Installer sur ce serveur" Width="200" Padding="6"/>
                                <TextBlock Name="ArkModInstallStatusText" VerticalAlignment="Center" Foreground="#9db3a4" Margin="10,0,0,0"/>
                            </StackPanel>
                        </Grid>

                        <!-- Separateur visuel entre les deux colonnes -->
                        <Border Grid.Column="1" BorderBrush="#33413a" BorderThickness="1,0,0,0" Margin="6,0"/>

                        <!-- Cote droit : mods deja installes sur ce serveur -->
                        <Grid Grid.Column="2">
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>

                            <TextBlock Grid.Row="0" Text="Mods installes sur ce serveur (champs Mods/Mods desactives)" FontWeight="Bold" Margin="0,0,0,8"/>

                            <WrapPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                                <Button Name="BtnRefreshArkMods" Content="Actualiser" Padding="6,4" Margin="0,0,6,4"/>
                                <Button Name="BtnToggleArkMod" Content="Activer / Desactiver" Padding="6,4" Margin="0,0,6,4"/>
                                <Button Name="BtnDeleteArkMod" Content="Supprimer" Padding="6,4" Margin="0,0,6,4"/>
                                <Button Name="BtnSyncArkMods" Content="Synchroniser vers d'autres serveurs..." Padding="6,4" Margin="0,0,0,4"
                                        ToolTip="Coche des mods de ce serveur et copie-les vers les serveurs ARK de ton choix (ajout seulement)."/>
                            </WrapPanel>

                            <DataGrid Name="ArkInstalledModsGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                                      SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False"
                                      VerticalScrollBarVisibility="Auto"
                                      ToolTip="Double-cliquez pour ouvrir la page CurseForge du mod">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Nom" Binding="{Binding Name}" Width="*"/>
                                    <DataGridTextColumn Header="ID" Binding="{Binding Id}" Width="100"/>
                                    <DataGridTextColumn Header="Statut" Binding="{Binding Statut}" Width="90"/>
                                </DataGrid.Columns>
                            </DataGrid>
                        </Grid>
                    </Grid>
                </Grid>
            </TabItem>

            <!-- ============================= JOUEURS ============================= -->
            <TabItem Header="Joueurs">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <TextBlock Grid.Row="0" Name="PlayersSummaryText" Text="Joueurs en ligne: -" Margin="0,0,0,8"/>

                    <WrapPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                        <Button Name="BtnRefreshPlayers" Content="Actualiser" Width="110" Padding="6" Margin="0,0,6,4"/>
                        <TextBox Name="PlayerKickBanReasonText" Width="260" Margin="0,0,6,4" Text="Raison (optionnel)"/>
                        <Button Name="BtnKickPlayer" Content="Exclure la selection" Width="140" Padding="6" Margin="0,0,6,4"/>
                        <Button Name="BtnBanPlayer" Content="Bannir la selection" Width="140" Padding="6" Margin="0,0,16,4"/>
                        <Button Name="BtnCopyPlayerId" Content="Copier l'ID" Width="100" Padding="6" Margin="0,0,6,4" ToolTip="Copie l'identifiant du joueur selectionne (EOS / Steam)"/>
                        <Button Name="BtnCopyPlayerRow" Content="Copier la ligne" Width="120" Padding="6" Margin="0,0,6,4" ToolTip="Copie toutes les infos du joueur selectionne (colonnes visibles, separees par des tabulations)"/>
                        <Button Name="BtnCopyAllPlayers" Content="Copier la liste" Width="120" Padding="6" Margin="0,0,0,4" ToolTip="Copie tous les joueurs en ligne (colle-les directement dans Excel ou un Bloc-notes)"/>
                    </WrapPanel>

                    <DataGrid Name="PlayersGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                              SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False"
                              HorizontalScrollBarVisibility="Auto">
                        <DataGrid.Resources>
                            <!-- Cellule = TextBox en lecture seule : le texte se selectionne a la souris
                                 (glisser / double-clic) et se copie (Ctrl+C ou clic droit). Style avec cle =
                                 remplace le style global arrondi des TextBox (pas de bordure dans une cellule). -->
                            <Style x:Key="SelectableCellText" TargetType="TextBox">
                                <Setter Property="IsReadOnly" Value="True"/>
                                <Setter Property="BorderThickness" Value="0"/>
                                <Setter Property="Background" Value="Transparent"/>
                                <Setter Property="Foreground" Value="#eef2ee"/>
                                <Setter Property="Padding" Value="0"/>
                                <Setter Property="Margin" Value="4,2"/>
                                <Setter Property="VerticalAlignment" Value="Center"/>
                            </Style>
                        </DataGrid.Resources>
                        <DataGrid.Columns>
                            <DataGridTemplateColumn Header="Nom" SortMemberPath="Name" Width="*">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding Name, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="Niveau" SortMemberPath="Level" Width="70">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding Level, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="Emplacement (X, Y)" SortMemberPath="Location" Width="180">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding Location, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="Ping (ms)" SortMemberPath="Ping" Width="90">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding Ping, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="Steam ID" SortMemberPath="UserId" Width="170">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding UserId, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="ID joueur" SortMemberPath="PlayerId" Width="200">
                                <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource SelectableCellText}" Text="{Binding PlayerId, Mode=OneWay}"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                        </DataGrid.Columns>
                    </DataGrid>
                </Grid>
            </TabItem>

            <!-- ============================= BANNIS ============================= -->
            <TabItem Header="Bannis" Name="TabBannis">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <TextBlock Grid.Row="0" Name="BanListSummaryText" Text="0 joueur banni" Margin="0,0,0,8"/>

                    <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
                        <Button Name="BtnRefreshBanList" Content="Actualiser" Width="110" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnUnbanPlayer" Content="Debannir la selection" Width="160" Padding="6"/>
                    </StackPanel>

                    <DataGrid Name="BanListGrid" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                              SelectionMode="Single" SelectionUnit="FullRow" CanUserAddRows="False">
                        <DataGrid.Columns>
                            <DataGridTextColumn Header="Nom" Binding="{Binding Name}" Width="*"/>
                            <DataGridTextColumn Header="ID joueur" Binding="{Binding PlayerId}" Width="240"/>
                        </DataGrid.Columns>
                    </DataGrid>
                </Grid>
            </TabItem>

            <!-- ============================= API ============================= -->
            <TabItem Header="API / Controle serveur" Name="TabApi">
                <Grid Margin="10" Background="#10140f">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <Rectangle Tag="GdSFond" Grid.RowSpan="20" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,10">
                        <Button Name="BtnApiInfo" Content="Infos serveur" Width="130" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnApiPlayers" Content="Joueurs en ligne" Width="130" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnApiMetrics" Content="Metriques" Width="130" Padding="6" Margin="0,0,6,0"/>
                        <Button Name="BtnApiSaveWorld" Content="Sauver le monde" Width="140" Padding="6"/>
                    </StackPanel>

                    <Border Grid.Row="1" BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,10">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="Annonce:" Width="90" VerticalAlignment="Center"/>
                            <TextBox Name="BroadcastMessageText" Width="480"/>
                            <Button Name="BtnApiBroadcast" Content="Envoyer" Width="110" Padding="6" Margin="10,0,0,0"/>
                        </StackPanel>
                    </Border>

                    <Border Grid.Row="2" BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,10">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="Arret propre:" Width="90" VerticalAlignment="Center"/>
                            <TextBox Name="ShutdownMessageText" Width="330" Text="Le serveur redemarre bientot."/>
                            <TextBlock Text="Delai (s):" VerticalAlignment="Center" Margin="10,0,4,0"/>
                            <TextBox Name="ShutdownWaitSecondsText" Width="60" Text="60"/>
                            <Button Name="BtnApiShutdown" Content="Arreter" Width="110" Padding="6" Margin="10,0,0,0"/>
                        </StackPanel>
                    </Border>

                    <TextBox Name="ApiOutputText" Grid.Row="3" IsReadOnly="True" FontFamily="Consolas" FontSize="12"
                             TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#0d1117" Foreground="#c9d1d9"/>
                </Grid>
            </TabItem>

            <!-- ============================= PARAMETRES ============================= -->
            <TabItem Header="Parametres">
                <ScrollViewer VerticalScrollBarVisibility="Auto">
                    <Grid>
                    <Rectangle Tag="GdSFond" Fill="{StaticResource GameThemeBrush}" Opacity="0.16" IsHitTestVisible="False" Width="640" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,16"/>
                    <StackPanel Margin="10">
                        <TextBlock Name="AdminWarningText" Foreground="#e0a930" Margin="0,0,0,10" TextWrapping="Wrap"/>

                        <!-- Version publique : version installee et mise a jour de GDS Jeux lui-meme. -->
                        <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,14">
                            <StackPanel>
                                <TextBlock Text="GDS Jeux" FontWeight="Bold" Margin="0,0,0,6"/>
                                <StackPanel Orientation="Horizontal">
                                    <TextBlock Name="AppVersionText" Width="210" VerticalAlignment="Center"/>
                                    <Button Name="BtnUpdateApp" Content="Mettre a jour GDS Jeux" Padding="10,4"/>
                                    <Button Name="BtnExportSettings" Content="Exporter les reglages" Padding="10,4" Margin="8,0,0,0"
                                            ToolTip="Copie tes reglages (config.json, servers.json, reglages de chaque serveur, Discord du cluster) dans un fichier .zip. Rien n'est modifie."/>
                                </StackPanel>
                                <TextBlock Name="AppUpdateStatusText" Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,6,0,0"/>
                                <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                                    <TextBlock Text="Langue / Language :" VerticalAlignment="Center" Margin="0,0,8,0"/>
                                    <ComboBox Name="CmbUiLanguage" Width="140">
                                        <ComboBoxItem Content="Français" Tag="fr"/>
                                        <ComboBoxItem Content="English" Tag="en"/>
                                    </ComboBox>
                                </StackPanel>
                                <TextBlock Name="UiLanguageStatusText" Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,4,0,0"/>
                                <!-- Apparence (2026-12-27) : couleurs et image de fond, appliquees tout de suite.
                                     Garde dans ui-settings.json. -->
                                <TextBlock Text="Apparence" FontWeight="Bold" Margin="0,12,0,6"/>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                    <TextBlock Text="Theme :" Width="130" VerticalAlignment="Center"/>
                                    <ComboBox Name="CmbUiTheme" Width="170">
                                        <ComboBoxItem Content="Sombre" Tag="sombre"/>
                                        <ComboBoxItem Content="Clair" Tag="clair"/>
                                    </ComboBox>
                                </StackPanel>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                    <TextBlock Text="Couleur :" Width="130" VerticalAlignment="Center"/>
                                    <ComboBox Name="CmbUiAccent" Width="170"/>
                                    <Border Name="UiAccentSwatch" Width="26" Height="22" CornerRadius="5" Margin="8,0,0,0" BorderBrush="#33413a" BorderThickness="1" Background="#7ed957"/>
                                    <Button Name="BtnUiAccentCustom" Content="Autre couleur..." Padding="10,4" Margin="8,0,0,0"/>
                                </StackPanel>
                                <TextBlock Name="UiThemeStatusText" Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,0,0,8"/>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                    <TextBlock Text="Image de fond :" Width="130" VerticalAlignment="Center"/>
                                    <ComboBox Name="CmbUiBackground" Width="230"/>
                                </StackPanel>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                    <TextBlock Text="Ajustement :" Width="130" VerticalAlignment="Center"/>
                                    <ComboBox Name="CmbUiBackgroundFit" Width="230">
                                        <ComboBoxItem Content="Petite, dans le coin" Tag="coin"/>
                                        <ComboBoxItem Content="Grande, dans le coin" Tag="coin-grand"/>
                                        <ComboBoxItem Content="Remplir tout l'onglet" Tag="remplir"/>
                                        <ComboBoxItem Content="Ajuster a l'onglet" Tag="ajuster"/>
                                        <ComboBoxItem Content="Centree" Tag="centre"/>
                                    </ComboBox>
                                </StackPanel>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                    <TextBlock Text="Visibilite :" Width="130" VerticalAlignment="Center"/>
                                    <Slider Name="SldUiBackgroundOpacity" Width="230" Minimum="0" Maximum="60" TickFrequency="1" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                    <TextBlock Name="UiBackgroundOpacityText" Width="50" Margin="8,0,0,0" VerticalAlignment="Center"/>
                                </StackPanel>
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                                    <Button Name="BtnUiAppearanceReset" Content="Remettre l'apparence d'origine" Padding="10,4"/>
                                </StackPanel>
                                <TextBlock Text="GDS Jeux peut rester ferme : tes serveurs et les automatismes (redemarrages, sauvegardes, annonces) continuent de tourner en taches planifiees Windows. Ouvre GDS Jeux seulement pour regler ou surveiller." Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,8,0,0"/>
                            </StackPanel>
                        </Border>

                        <!-- Demarrage automatique (tous les jeux) et cluster ARK (ARK seulement). Eteints par
                             defaut : rien ne change pour un serveur tant qu'on ne coche ou ne clique rien. -->
                        <Border BorderBrush="#33413a" BorderThickness="1" CornerRadius="10" Padding="10" Margin="0,0,0,14">
                            <StackPanel>
                                <TextBlock Text="Demarrage automatique" FontWeight="Bold" Margin="0,0,0,6"/>
                                <CheckBox Name="ChkProfileAutoStart" Content="Demarrer ce serveur quand GDS Jeux s'ouvre" Margin="0,0,0,4"/>
                                <CheckBox Name="ChkStartWithWindows" Content="Ouvrir GDS Jeux a l'ouverture de la session Windows" Margin="0,0,0,4"/>
                                <StackPanel Orientation="Horizontal" Margin="0,4,0,0">
                                    <Button Name="BtnServiceAccount" Content="Service sous mon compte Windows..." Padding="10,4"/>
                                </StackPanel>
                                <TextBlock Foreground="#9db3a4" TextWrapping="Wrap" Margin="0,6,0,0" Text="Avec un service Windows, le serveur demarre avec l'ordinateur. Pour qu'il voie un dossier de cluster sur un autre PC, le service doit tourner sous ton compte Windows, et ce compte doit avoir un mot de passe. Sans mot de passe : coche les deux cases ci-dessus."/>
                                <StackPanel Name="ArkClusterSection" Margin="0,12,0,0">
                                    <TextBlock Text="Cluster ARK" FontWeight="Bold" Margin="0,0,0,6"/>
                                    <TextBlock Name="ArkClusterStatusText" TextWrapping="Wrap" Margin="0,0,0,6"/>
                                    <WrapPanel Orientation="Horizontal">
                                        <Button Name="BtnArkClusterCreate" Content="Creer un cluster..." Padding="10,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnArkClusterJoin" Content="Rejoindre un cluster..." Padding="10,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnArkClusterShare" Content="Partager le dossier..." Padding="10,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnArkClusterCopyPath" Content="Copier le chemin pour rejoindre" Padding="10,4" Margin="0,0,6,0"
                                                ToolTip="Copie le chemin reseau du dossier du cluster, a coller dans Rejoindre un cluster sur l'autre PC."/>
                                        <Button Name="BtnArkClusterLeave" Content="Quitter le cluster" Padding="10,4" Margin="0,0,6,0"/>
                                        <Button Name="BtnArkClusterUnshare" Content="Arreter le partage" Padding="10,4"
                                                ToolTip="Sur le PC du cluster : retire le partage, le compte reserve au cluster et sa regle de pare-feu. Le dossier et ses fichiers restent."/>
                                    </WrapPanel>
                                </StackPanel>
                            </StackPanel>
                        </Border>

                        <TextBlock Text="Chemins" FontWeight="Bold" Margin="0,0,0,6"/>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <TextBlock Text="Dossier serveur:" Width="210" VerticalAlignment="Center"/>
                            <TextBox Name="ServerDirText" Width="480"/>
                            <Button Name="BtnBrowseServerDir" Content="Parcourir" Padding="6,4" Margin="6,0,0,0"/>
                        </StackPanel>
                        <StackPanel Name="SaveDataDirRow" Orientation="Horizontal" Margin="0,0,0,6">
                            <TextBlock Text="Dossier de sauvegarde monde:" Width="210" VerticalAlignment="Center"/>
                            <TextBox Name="SaveDataDirText" Width="480"/>
                            <Button Name="BtnBrowseSaveDataDir" Content="Parcourir" Padding="6,4" Margin="6,0,0,0"/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <TextBlock Text="Dossier des backups:" Width="210" VerticalAlignment="Center"/>
                            <TextBox Name="BackupDirText" Width="480"/>
                            <Button Name="BtnBrowseBackupDir" Content="Parcourir" Padding="6,4" Margin="6,0,0,0"/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                            <TextBlock Text="steamcmd.exe:" Width="210" VerticalAlignment="Center"/>
                            <TextBox Name="SteamCmdPathText" Width="480"/>
                            <Button Name="BtnBrowseSteamCmd" Content="Parcourir" Padding="6,4" Margin="6,0,0,0"/>
                        </StackPanel>

                        <StackPanel Name="PalworldLaunchArgsSection">
                            <TextBlock Text="Arguments de lancement" FontWeight="Bold" Margin="0,0,0,6"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                                <CheckBox Name="PublicLobbyCheck" Content="-publiclobby" Margin="0,0,20,0"/>
                                <CheckBox Name="UsePerfThreadsCheck" Content="-useperfthreads" Margin="0,0,20,0"/>
                                <CheckBox Name="UseMultithreadCheck" Content="-UseMultithreadForDS" Margin="0,0,20,0"/>
                                <CheckBox Name="NoAsyncLoadingCheck" Content="-NoAsyncLoadingThread" Margin="0,0,20,0"/>
                                <CheckBox Name="EnableLoggingCheck" Content="-logging"/>
                            </StackPanel>
                        </StackPanel>

                        <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                            <TextBlock Text="Delai d'arret propre par defaut (s):" Width="220" VerticalAlignment="Center"/>
                            <TextBox Name="GracefulShutdownSecondsText" Width="60"/>
                        </StackPanel>

                        <Button Name="BtnSaveToolSettings" Content="Enregistrer les parametres" Width="220" Padding="6" HorizontalAlignment="Left" Margin="0,0,0,20"/>

                        <TextBlock Text="Annonces (jeu + Discord)" FontWeight="Bold" Margin="0,0,0,6"/>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <CheckBox Name="AnnounceBackupsCheck" Content="Annoncer les sauvegardes" VerticalAlignment="Center" Margin="0,0,20,0"/>
                            <TextBlock Text="Preavis d'arret/redemarrage par defaut (min):" VerticalAlignment="Center"/>
                            <TextBox Name="ShutdownWarningMinutesText" Width="50" Margin="6,0,0,0"/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <CheckBox Name="DiscordEnabledCheck" Content="Activer les annonces Discord" VerticalAlignment="Center" Margin="0,0,20,0"/>
                            <TextBlock Text="Webhook URL:" VerticalAlignment="Center"/>
                            <TextBox Name="DiscordWebhookUrlText" Width="380" Margin="6,0,0,0"/>
                        </StackPanel>
                        <TextBlock Text="Texte et image des messages Discord (texte vide = texte d'origine)" Foreground="#9db3a4" Margin="0,4,0,6"/>
                        <StackPanel Name="DiscordScopePanel" Orientation="Horizontal" Margin="0,0,0,6">
                            <TextBlock Text="Pour :" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <ComboBox Name="DiscordScopeCombo" Width="330" SelectedIndex="0">
                                <ComboBoxItem Content="Toutes les cartes ARK (message groupe)"/>
                                <ComboBoxItem Content="Ce serveur seulement"/>
                            </ComboBox>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                            <Border Name="DiscordOnlineImageBox" Tag="Online" Width="96" Height="72" Background="#12180f" BorderBrush="#33413a" BorderThickness="1" CornerRadius="4" Cursor="Hand" ToolTip="Cliquer pour choisir une image">
                                <Grid>
                                    <TextBlock Name="DiscordOnlineImageHint" Text="+ Image" Foreground="#9db3a4" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    <Image Name="DiscordOnlineImage" Stretch="Uniform"/>
                                </Grid>
                            </Border>
                            <StackPanel Margin="10,0,10,0">
                                <TextBlock Text="Serveur en ligne" Margin="0,0,0,3"/>
                                <TextBox Name="DiscordOnlineMessageText" Width="430" Height="50" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
                            </StackPanel>
                            <StackPanel VerticalAlignment="Center">
                                <Button Name="BtnDiscordOnlineTest" Tag="Online" Content="Tester" Width="110" Padding="4" Margin="0,0,0,4"/>
                                <Button Name="BtnDiscordOnlineClear" Tag="Online" Content="Retirer l'image" Width="110" Padding="4"/>
                            </StackPanel>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                            <Border Name="DiscordMaintenanceImageBox" Tag="Maintenance" Width="96" Height="72" Background="#12180f" BorderBrush="#33413a" BorderThickness="1" CornerRadius="4" Cursor="Hand" ToolTip="Cliquer pour choisir une image">
                                <Grid>
                                    <TextBlock Name="DiscordMaintenanceImageHint" Text="+ Image" Foreground="#9db3a4" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    <Image Name="DiscordMaintenanceImage" Stretch="Uniform"/>
                                </Grid>
                            </Border>
                            <StackPanel Margin="10,0,10,0">
                                <TextBlock Text="Maintenance (arret / redemarrage en cours)" Margin="0,0,0,3"/>
                                <TextBox Name="DiscordMaintenanceMessageText" Width="430" Height="50" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
                            </StackPanel>
                            <StackPanel VerticalAlignment="Center">
                                <Button Name="BtnDiscordMaintenanceTest" Tag="Maintenance" Content="Tester" Width="110" Padding="4" Margin="0,0,0,4"/>
                                <Button Name="BtnDiscordMaintenanceClear" Tag="Maintenance" Content="Retirer l'image" Width="110" Padding="4"/>
                            </StackPanel>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,20">
                            <Button Name="BtnSaveAnnouncementSettings" Content="Enregistrer" Width="140" Padding="6" Margin="0,0,10,0"/>
                            <Button Name="BtnTestDiscord" Content="Tester Discord" Width="140" Padding="6"/>
                        </StackPanel>

                        <StackPanel Name="PublicIPSection">
                            <TextBlock Text="IP publique automatique (necessaire derriere un routeur/NAT)" FontWeight="Bold" Margin="0,0,0,6"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <CheckBox Name="PublicIPAutoUpdateCheck" Content="Corriger automatiquement PublicIP dans PalWorldSettings.ini" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <TextBlock Text="Verification toutes les (min):" VerticalAlignment="Center"/>
                                <TextBox Name="PublicIPIntervalText" Width="50" Margin="6,0,20,0"/>
                            </StackPanel>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <CheckBox Name="PublicIPNotifyDiscordCheck" Content="Notifier sur Discord en cas de changement" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <Button Name="BtnSavePublicIP" Content="Enregistrer" Padding="6,4" Margin="0,0,10,0"/>
                                <Button Name="BtnCheckPublicIPNow" Content="Verifier maintenant" Padding="6,4"/>
                            </StackPanel>
                            <TextBlock Name="PublicIPStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,20"/>
                        </StackPanel>

                        <StackPanel Name="CheatWatchSection">
                            <TextBlock Text="Alertes triche PalDefender (vers Discord)" FontWeight="Bold" Margin="0,0,0,6"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <CheckBox Name="CheatWatchEnabledCheck" Content="Activer" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <TextBlock Text="Verification toutes les (min):" VerticalAlignment="Center"/>
                                <TextBox Name="CheatWatchIntervalText" Width="50" Margin="6,0,20,0"/>
                                <Button Name="BtnSaveCheatWatch" Content="Enregistrer" Padding="6,4"/>
                            </StackPanel>
                            <TextBlock Name="CheatWatchStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,20"/>
                        </StackPanel>

                        <StackPanel Name="DamageWatchSection">
                            <TextBlock Text="Degats impossibles : avertissement puis exclusion puis ban temporaire (PalDefender)" FontWeight="Bold" Margin="0,0,0,6"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <CheckBox Name="DamageWatchEnabledCheck" Content="Activer" VerticalAlignment="Center" Margin="0,0,20,0"/>
                                <TextBlock Text="Verification toutes les (min):" VerticalAlignment="Center"/>
                                <TextBox Name="DamageWatchIntervalText" Width="50" Margin="6,0,20,0"/>
                                <TextBlock Text="Duree du ban temporaire (min):" VerticalAlignment="Center"/>
                                <TextBox Name="DamageWatchTempBanText" Width="50" Margin="6,0,20,0"/>
                                <Button Name="BtnSaveDamageWatch" Content="Enregistrer" Padding="6,4"/>
                            </StackPanel>
                            <TextBlock Name="DamageWatchStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,20"/>
                        </StackPanel>

                        <TextBlock Text="Anticrash : verifie que le serveur est en ligne et accessible, redemarre sinon" FontWeight="Bold" Margin="0,0,0,6"/>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <CheckBox Name="AntiCrashEnabledCheck" Content="Activer" VerticalAlignment="Center" Margin="0,0,20,0"/>
                            <TextBlock Text="Verification toutes les (min):" VerticalAlignment="Center"/>
                            <TextBox Name="AntiCrashIntervalText" Width="50" Margin="6,0,20,0"/>
                            <TextBlock Text="Echecs consecutifs avant redemarrage:" VerticalAlignment="Center"/>
                            <TextBox Name="AntiCrashThresholdText" Width="50" Margin="6,0,20,0"/>
                            <Button Name="BtnSaveAntiCrash" Content="Enregistrer" Padding="6,4"/>
                        </StackPanel>
                        <TextBlock Name="AntiCrashStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,20"/>

                        <TextBlock Text="Annonces automatiques (site web, rappels, encouragements) diffusees aux joueurs, en rotation" FontWeight="Bold" Margin="0,0,0,6"/>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                            <CheckBox Name="AutoAnnounceEnabledCheck" Content="Activer" VerticalAlignment="Center" Margin="0,0,20,0"/>
                            <TextBlock Text="Toutes les (min):" VerticalAlignment="Center"/>
                            <TextBox Name="AutoAnnounceIntervalText" Width="50" Margin="6,0,20,0"/>
                            <Button Name="BtnSaveAutoAnnounce" Content="Enregistrer" Padding="6,4"/>
                        </StackPanel>
                        <TextBlock Text="Messages (un par ligne, diffuses chacun leur tour) :" Foreground="#9db3a4" Margin="0,0,0,4"/>
                        <TextBox Name="AutoAnnounceMessagesText" Height="90" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Margin="0,0,0,6"/>
                        <TextBlock Name="AutoAnnounceStateText" Text="Tache planifiee: inconnue" Foreground="#9db3a4" Margin="0,0,0,20"/>

                        <StackPanel Name="AsaApiSection" Margin="0,20,0,0">
                            <TextBlock Text="API et plugins (ARK: Survival Ascended uniquement)" FontWeight="Bold" Margin="0,0,0,6"/>
                            <TextBlock Name="AsaApiStatusText" Text="..." Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <CheckBox Name="AsaApiEnabledCheck" Content="Activer l'API sur ce serveur (decochee : demarre sans API ni plugins)" Margin="0,0,0,6"/>
                            <TextBlock Name="AsaApiCacheStatusText" Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <Button Name="BtnAsaApiDisableAll" Content="Desactiver l'API partout" Width="240" Padding="6" Margin="0,0,10,0"/>
                                <Button Name="BtnAsaApiEnableAll" Content="Activer l'API partout" Width="240" Padding="6"/>
                            </StackPanel>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <Button Name="BtnInstallAsaApiFirstTime" Content="Installer l'API sur ce serveur" Width="240" Padding="6" Margin="0,0,10,0"/>
                                <Button Name="BtnInstallArkPlugin" Content="Mise a jour ArkShop..." Width="240" Padding="6"/>
                            </StackPanel>
                        </StackPanel>

                        <StackPanel Name="OxideSection" Margin="0,20,0,0">
                            <TextBlock Text="Oxide et plugins (Rust uniquement)" FontWeight="Bold" Margin="0,0,0,6"/>
                            <TextBlock Name="OxideStatusText" Text="..." Foreground="#9db3a4" Margin="0,0,0,6" TextWrapping="Wrap"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                                <Button Name="BtnInstallOxideFirstTime" Content="Installer Oxide sur ce serveur" Width="240" Padding="6" Margin="0,0,10,0"/>
                                <Button Name="BtnInstallRustPlugin" Content="Installer / MAJ un plugin (.cs ou .zip)..." Width="240" Padding="6"/>
                            </StackPanel>
                        </StackPanel>
                    </StackPanel>
                    </Grid>
                </ScrollViewer>
            </TabItem>

        </TabControl>

        <!-- Superpose au meme Grid que le TabControl (pas un sibling DockPanel) : ancre en haut a
             droite, dans l'espace vide a droite des en-tetes d'onglets (juste apres "Parametres")
             - un TabControl WPF standard n'expose pas de zone d'insertion native DANS sa bande
             d'onglets, ce chevauchement top-right est le moyen le plus simple d'obtenir un bouton
             visuellement "a cote des onglets" sans reecrire son ControlTemplate. Visible seulement
             pour un profil ARK actif (n'importe lequel des 10, pas lie au groupe deploye dans la
             bande de selection de serveurs - voir Update-GameSpecificTabsVisibility), agit sur les
             10 serveurs de prod peu importe lequel est actif. -->
        <Button Name="BtnDeployArkShop" Content="Deployer le shop sur tous les serveurs ARK"
                Padding="10,6" Margin="0,12,20,0" HorizontalAlignment="Right" VerticalAlignment="Top"
                BorderThickness="1" BorderBrush="#4a5a4d" Background="#3a2a1c" Foreground="#f4fff2"
                ToolTip="Arrete tous les serveurs ARK, copie la config de la boutique depuis le profil ArkShopTest, puis les redemarre."
                Visibility="Collapsed"/>
        </Grid>
    </DockPanel>
</Window>
'@

Invoke-GdSLocalizeXaml -Xaml $xaml
# Copie du XAML avant le theme : sert a repeindre la fenetre ouverte quand on change de couleur
# (Parametres > Apparence), sans redemarrer.
$script:GdSMainXamlOriginal = $xaml.Clone()
Invoke-GdSThemeXaml -Xaml $xaml
$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Icone de la fenetre : chemin relatif au dossier de l'application (la version d'origine avait un
# chemin fixe C:\... dans le XAML, qui ne marchait que sur la machine d'origine). Best-effort.
try {
    $iconPath = Join-Path $PSScriptRoot 'assets\gdsjeux-logo.ico'
    if (Test-Path -LiteralPath $iconPath) {
        $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($iconPath, [System.UriKind]::Absolute)))
    }
} catch {}

# Ferme l'ecran de demarrage (voir plus haut) au tout premier rendu REEL de la fenetre principale
# - une seule fois (ContentRendered ne se declenche qu'apres le premier rendu complet, contrairement
# a Loaded qui peut se declencher avant que tout soit visuellement pret). Respecte une duree
# minimale d'affichage (voir $script:SplashShownAt plus haut) - si le chargement a ete plus rapide
# que ca, attend le reste avant de fermer plutot que de faire disparaitre l'image presque
# instantanement. La fenetre principale est deja rendue a ce stade (juste cachee derriere l'ecran
# de demarrage encore topmost) - cette attente ne retarde rien d'autre que la fermeture visuelle.
# 1.2s (reduit de 3.5s le 2026-11-01, demande utilisateur "demarrage lent") : assez pour eviter le
# flash quasi-instantane signale le 2026-08-30, sans ajouter 2-3s d'attente perçue a chaque lancement.
$script:SplashMinDuration = [TimeSpan]::FromSeconds(1.2)
$window.Add_ContentRendered({
    if ($script:SplashWindow) {
        if ($script:SplashShownAt) {
            $remaining = $script:SplashMinDuration - ((Get-Date) - $script:SplashShownAt)
            if ($remaining.TotalMilliseconds -gt 0) { Start-Sleep -Milliseconds ([int]$remaining.TotalMilliseconds) }
        }
        try { $script:SplashWindow.Close() } catch {}
        $script:SplashWindow = $null
    }
})

# Illustrations thematiques par jeu (dinosaure ARK, Pal, barbare Conan, rouille Rust, ferme FS25) -
# demande utilisateur 2026-09-13, purement decoratif (aucune logique metier). DEUX jeux d'images
# distincts suite au retour utilisateur du 2026-09-13 (suite) : le bandeau (large, 21:9, style
# "banner_*.png" sobre/pro pense pour laisser de la place au texte "GDS Jeux" en surimpression) et
# le filigrane de fond des onglets (fichiers "bg_*.png" d'origine, illustration poster complete,
# affichee en petit coin plutot qu'en plein ecran - voir Stretch="Uniform" + taille reduite sur le
# Rectangle cote XAML) sont deux images DIFFERENTES, jamais la meme reutilisee aux deux endroits.
$script:GameBannerAssetMap = @{
    'Palworld'           = 'banner_palworld.png'
    'ArkAscended'        = 'banner_ark.png'
    'ConanExiles'        = 'banner_conan.png'
    'Rust'               = 'banner_rust.png'
    'FarmingSimulator25' = 'banner_farmingsimulator25.png'
}
$script:GameTabBgAssetMap = @{
    'Palworld'           = 'bg_palworld.png'
    'ArkAscended'        = 'bg_ark.png'
    'ConanExiles'        = 'bg_conan.png'
    'Rust'               = 'bg_rust.png'
    'FarmingSimulator25' = 'bg_farmingsimulator25.png'
}

function Get-GdSThemeBitmap {
    <# Charge un bitmap depuis assets\<AssetName>, ou assets\header_bg.png en repli si absent -
       jamais de bandeau/filigrane vide. Renvoie $null seulement si meme le repli est absent. #>
    param([string]$AssetName)
    $assetPath = if ($AssetName) { Join-Path $PSScriptRoot "assets\$AssetName" } else { $null }
    if (-not $assetPath -or -not (Test-Path -LiteralPath $assetPath)) { $assetPath = Join-Path $PSScriptRoot 'assets\header_bg.png' }
    if (-not (Test-Path -LiteralPath $assetPath)) { return $null }

    $bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
    $bitmap.BeginInit()
    $bitmap.UriSource = New-Object System.Uri($assetPath, [System.UriKind]::Absolute)
    $bitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bitmap.EndInit()
    $bitmap
}

function Update-GameThemeAssets {
    <# Recharge le bandeau ET le filigrane de fond des onglets selon le jeu du serveur actif -
       deux images independantes (voir les 2 maps ci-dessus), chacune avec son propre repli sur
       header_bg.png si le jeu actif n'a pas (encore) d'illustration dediee. #>
    $game = try { Get-GdSActiveGameName } catch { $null }

    # Bandeau du haut (a droite de « Nous joindre ») : la banniere GDS Jeux de Martin (2026-12-28),
    # la meme pour tous les jeux. Sans ce fichier, retour a l'image du jeu comme avant.
    $bannerAsset = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'assets\gdsjeux-banniere.jpg')) { 'gdsjeux-banniere.jpg' } elseif ($game) { $script:GameBannerAssetMap[$game] } else { $null }
    $bannerBitmap = Get-GdSThemeBitmap -AssetName $bannerAsset
    $headerBannerImage = $window.FindName('HeaderBannerImage')
    if ($headerBannerImage -and $bannerBitmap) { $headerBannerImage.Source = $bannerBitmap }

    # Image de fond des onglets : Parametres > Apparence (selon le jeu par defaut, une image au
    # choix ou aucune). Un jeu sans illustration a lui (Valheim) n'affiche plus la bande du
    # bandeau ecrasee dans le coin : pas d'image.
    $appearance = Get-GdSAppearanceSettings -Root $PSScriptRoot
    $gameThemeBrush = $window.FindName('GameThemeImageBrush')
    if ($gameThemeBrush) {
        $bgFile = switch ($appearance.Background) {
            'aucune' { $null }
            'auto'   { if ($game) { $script:GameTabBgAssetMap[$game] } else { $null } }
            default  { $appearance.Background }
        }
        $tabBgBitmap = $null
        if ($bgFile -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot "assets\$bgFile"))) { $tabBgBitmap = Get-GdSThemeBitmap -AssetName $bgFile }
        $gameThemeBrush.ImageSource = $tabBgBitmap
    }
    Update-GdSBackgroundLayout -Appearance $appearance
}

function Update-GdSBackgroundLayout {
    <# Place les filigranes des onglets (Tag="GdSFond") selon l'ajustement et la visibilite de
       Parametres > Apparence. Applique tout de suite, sans redemarrer. #>
    param($Appearance = (Get-GdSAppearanceSettings -Root $PSScriptRoot))
    $layout = Get-GdSBackgroundLayout -Fit $Appearance.BackgroundFit
    $brush = $window.FindName('GameThemeImageBrush')
    if ($brush) {
        $brush.Stretch = $layout.Stretch
        $brush.AlignmentX = $layout.AlignmentX
        $brush.AlignmentY = $layout.AlignmentY
    }
    if ($null -eq $script:GdSBackgroundRects) {
        $found = New-Object System.Collections.Generic.List[object]
        $stack = New-Object System.Collections.Generic.Stack[object]
        $stack.Push($window)
        while ($stack.Count -gt 0) {
            $node = $stack.Pop()
            if ($node -is [System.Windows.Shapes.Rectangle] -and [string]$node.Tag -eq 'GdSFond') { $found.Add($node); continue }
            if ($node -is [System.Windows.DependencyObject]) {
                foreach ($child in [System.Windows.LogicalTreeHelper]::GetChildren($node)) {
                    if ($child -is [System.Windows.DependencyObject]) { $stack.Push($child) }
                }
            }
        }
        $script:GdSBackgroundRects = $found.ToArray()
    }
    foreach ($r in @($script:GdSBackgroundRects)) {
        $r.Width = if ($layout.Width) { [double]$layout.Width } else { [double]::NaN }
        $r.Height = if ($layout.Height) { [double]$layout.Height } else { [double]::NaN }
        $r.HorizontalAlignment = $layout.HAlign
        $r.VerticalAlignment = $layout.VAlign
        $r.Margin = $layout.Margin
        $r.Opacity = $Appearance.BackgroundOpacity / 100.0
    }
}

$script:GdSBackgroundRects = $null
Update-GameThemeAssets

function Get-Ctrl([string]$name) { $window.FindName($name) }

# Controles frequemment utilises
$GameGroupsPanel         = Get-Ctrl 'GameGroupsPanel'
$ServerTabsPanel         = Get-Ctrl 'ServerTabsPanel'
$ActiveServerNameText    = Get-Ctrl 'ActiveServerNameText'
$ActiveServerGameText    = Get-Ctrl 'ActiveServerGameText'
$StatusText              = Get-Ctrl 'StatusText'
$TopPlayersCountText     = Get-Ctrl 'TopPlayersCountText'
$PidText                 = Get-Ctrl 'PidText'
$UptimeText               = Get-Ctrl 'UptimeText'
$Cheat24hText             = Get-Ctrl 'Cheat24hText'
$ServiceStateText         = Get-Ctrl 'ServiceStateText'
$BtnCreateService         = Get-Ctrl 'BtnCreateService'
$BtnRemoveService         = Get-Ctrl 'BtnRemoveService'
$DeleteProfilePanel       = Get-Ctrl 'DeleteProfilePanel'
$BtnDeleteProfile         = Get-Ctrl 'BtnDeleteProfile'
$DeleteProfileProgressPanel = Get-Ctrl 'DeleteProfileProgressPanel'
$DeleteProfileProgressBar   = Get-Ctrl 'DeleteProfileProgressBar'
$DeleteProfileProgressText  = Get-Ctrl 'DeleteProfileProgressText'
$BtnReloadProfile         = Get-Ctrl 'BtnReloadProfile'
$BtnStart                = Get-Ctrl 'BtnStart'
$BtnStop                 = Get-Ctrl 'BtnStop'
$BtnRestart              = Get-Ctrl 'BtnRestart'
$BtnRefreshStatus        = Get-Ctrl 'BtnRefreshStatus'
$ShutdownDelayMinutesText = Get-Ctrl 'ShutdownDelayMinutesText'
$BulkActionsGameText      = Get-Ctrl 'BulkActionsGameText'
$BulkActionsStatusText    = Get-Ctrl 'BulkActionsStatusText'
$BtnBulkStart             = Get-Ctrl 'BtnBulkStart'
$BtnBulkUpdate            = Get-Ctrl 'BtnBulkUpdate'
$BtnBulkRestart           = Get-Ctrl 'BtnBulkRestart'
$BtnBulkStop              = Get-Ctrl 'BtnBulkStop'
$PendingActionText        = Get-Ctrl 'PendingActionText'
$PendingActionProgress    = Get-Ctrl 'PendingActionProgress'
$BulkActionsProgress      = Get-Ctrl 'BulkActionsProgress'
$BtnCancelPendingAction   = Get-Ctrl 'BtnCancelPendingAction'
$ScheduledRestartEnabledCheck = Get-Ctrl 'ScheduledRestartEnabledCheck'
$ScheduledRestartTimeText     = Get-Ctrl 'ScheduledRestartTimeText'
$ScheduledRestartUpdateCheck  = Get-Ctrl 'ScheduledRestartUpdateCheck'
$BtnSaveScheduledRestart      = Get-Ctrl 'BtnSaveScheduledRestart'
$ScheduledRestartStateText    = Get-Ctrl 'ScheduledRestartStateText'
$QuickMessageBox         = Get-Ctrl 'QuickMessageBox'
$OnlinePlayersBadgeText  = Get-Ctrl 'OnlinePlayersBadgeText'
$BtnBroadcastQuick       = Get-Ctrl 'BtnBroadcastQuick'
$BtnSaveWorldQuick       = Get-Ctrl 'BtnSaveWorldQuick'
$LogViewer               = Get-Ctrl 'LogViewer'
$BtnRefreshLog           = Get-Ctrl 'BtnRefreshLog'
$ChatSection             = Get-Ctrl 'ChatSection'
$ChatViewer              = Get-Ctrl 'ChatViewer'
$BtnRefreshChat          = Get-Ctrl 'BtnRefreshChat'
$ChatSendText            = Get-Ctrl 'ChatSendText'
$BtnChatSend             = Get-Ctrl 'BtnChatSend'

$BackupsSummaryText      = Get-Ctrl 'BackupsSummaryText'
$BtnBackupNow            = Get-Ctrl 'BtnBackupNow'
$BtnRestoreBackup        = Get-Ctrl 'BtnRestoreBackup'
$BtnDeleteBackup         = Get-Ctrl 'BtnDeleteBackup'
$BtnClearArkCurrentSave  = Get-Ctrl 'BtnClearArkCurrentSave'
$BtnOpenBackupFolder     = Get-Ctrl 'BtnOpenBackupFolder'
$BtnVerifyBackups        = Get-Ctrl 'BtnVerifyBackups'
$BtnRefreshBackups       = Get-Ctrl 'BtnRefreshBackups'
$BackupsGrid             = Get-Ctrl 'BackupsGrid'
$AutoBackupEnabledCheck  = Get-Ctrl 'AutoBackupEnabledCheck'
$AutoBackupIntervalText  = Get-Ctrl 'AutoBackupIntervalText'
$AutoBackupRetentionText = Get-Ctrl 'AutoBackupRetentionText'
$BtnSaveAutoBackup       = Get-Ctrl 'BtnSaveAutoBackup'
$AutoBackupTaskStateText = Get-Ctrl 'AutoBackupTaskStateText'
$BackupSummaryEnabledCheck  = Get-Ctrl 'BackupSummaryEnabledCheck'
$BackupSummaryTimeText      = Get-Ctrl 'BackupSummaryTimeText'
$BackupSummaryTaskStateText = Get-Ctrl 'BackupSummaryTaskStateText'
$Compress7ZipEnabledCheck = Get-Ctrl 'Compress7ZipEnabledCheck'
$SevenZipPathText         = Get-Ctrl 'SevenZipPathText'
$BtnBrowseSevenZip        = Get-Ctrl 'BtnBrowseSevenZip'
$BtnSaveCompressionSettings = Get-Ctrl 'BtnSaveCompressionSettings'

$ConfigFieldsHost        = Get-Ctrl 'ConfigFieldsHost'
$ConfigFieldsDriftText   = Get-Ctrl 'ConfigFieldsDriftText'
$BtnSaveConfigFields     = Get-Ctrl 'BtnSaveConfigFields'
$ConfigFieldsStatusText  = Get-Ctrl 'ConfigFieldsStatusText'

# Construits en code (pas en XAML statique) parce qu'ils doivent s'inserer DANS le GroupBox
# "General" reconstruit dynamiquement par Build-ConfigFields (voir Insert-GdSArkMapRow plus bas) -
# une meme instance WPF re-parentee a chaque reconstruction, pas une ligne XAML figee.
$ArkMapLabel      = New-Object System.Windows.Controls.TextBlock
$ArkMapLabel.Text = (Get-GdST 'Carte')
$ArkMapLabel.Width = 260
$ArkMapLabel.VerticalAlignment = 'Center'

$ArkMapCombo = New-Object System.Windows.Controls.ComboBox
$ArkMapCombo.Width = 220
$ArkMapCombo.IsEditable = $true

$BtnAddArkMap = New-Object System.Windows.Controls.Button
$BtnAddArkMap.Content = (Get-GdST '+ Carte moddee')
$BtnAddArkMap.Padding = '6,2'
$BtnAddArkMap.Margin = '6,0,0,0'

$ArkMapStatusText = New-Object System.Windows.Controls.TextBlock
$ArkMapStatusText.Foreground = (Get-GdSThemeColor '#9db3a4' -Role Foreground)
$ArkMapStatusText.Margin = '10,0,0,0'
$ArkMapStatusText.VerticalAlignment = 'Center'

$script:SuppressArkMapAutoSave = $false

# WrapPanel (et non StackPanel) : en disposition 2 colonnes la ligne Carte est plus etroite que
# label + liste + bouton + statut ; elle passe a la ligne au lieu de couper le bouton/le statut.
$script:ArkMapRow = New-Object System.Windows.Controls.WrapPanel
$script:ArkMapRow.Orientation = 'Horizontal'
$script:ArkMapRow.Margin = '0,3,0,3'
[void]$script:ArkMapRow.Children.Add($ArkMapLabel)
[void]$script:ArkMapRow.Children.Add($ArkMapCombo)
[void]$script:ArkMapRow.Children.Add($BtnAddArkMap)
[void]$script:ArkMapRow.Children.Add($ArkMapStatusText)

$LaunchCommandExpander   = Get-Ctrl 'LaunchCommandExpander'
$LaunchCommandText       = Get-Ctrl 'LaunchCommandText'
$ConfigRawText           = Get-Ctrl 'ConfigRawText'
$BtnSaveRawConfig        = Get-Ctrl 'BtnSaveRawConfig'
$RawConfigExpander       = Get-Ctrl 'RawConfigExpander'
$script:LaunchCommandDefaultParent = $LaunchCommandExpander.Parent
$script:LaunchCommandDefaultIndex = if ($script:LaunchCommandDefaultParent) { $script:LaunchCommandDefaultParent.Children.IndexOf($LaunchCommandExpander) } else { -1 }
$ArkIniExpander          = Get-Ctrl 'ArkIniExpander'
$ArkGameUserSettingsText = Get-Ctrl 'ArkGameUserSettingsText'
$ArkGameIniText          = Get-Ctrl 'ArkGameIniText'
$ArkStackSearchText      = Get-Ctrl 'ArkStackSearchText'
$ArkStackItemList        = Get-Ctrl 'ArkStackItemList'
$ArkStackQuantityText    = Get-Ctrl 'ArkStackQuantityText'
$BtnApplyArkStackOverride = Get-Ctrl 'BtnApplyArkStackOverride'
$ArkStackStatusText      = Get-Ctrl 'ArkStackStatusText'
$ArkEngramCombo          = Get-Ctrl 'ArkEngramCombo'
$BtnDisableArkEngram     = Get-Ctrl 'BtnDisableArkEngram'
$BtnRestoreArkEngram     = Get-Ctrl 'BtnRestoreArkEngram'
$ArkEngramStatusText     = Get-Ctrl 'ArkEngramStatusText'
$ArkEngramGallerySearch  = Get-Ctrl 'ArkEngramGallerySearch'
$ArkEngramGallery        = Get-Ctrl 'ArkEngramGallery'
$ArkEngramGalleryStatus  = Get-Ctrl 'ArkEngramGalleryStatus'
$ArkStatGroupCombo       = Get-Ctrl 'ArkStatGroupCombo'
$ArkStatIndexCombo       = Get-Ctrl 'ArkStatIndexCombo'
$ArkStatMultiplierText   = Get-Ctrl 'ArkStatMultiplierText'
$BtnApplyArkStatMultiplier = Get-Ctrl 'BtnApplyArkStatMultiplier'
$ArkStatStatusText       = Get-Ctrl 'ArkStatStatusText'
$ArkStatIndexDescriptionPopup = Get-Ctrl 'ArkStatIndexDescriptionPopup'
$ArkStatIndexDescriptionText = Get-Ctrl 'ArkStatIndexDescriptionText'
$BtnLoadArkIniFiles      = Get-Ctrl 'BtnLoadArkIniFiles'
$BtnSaveArkIniFiles      = Get-Ctrl 'BtnSaveArkIniFiles'
$BtnOpenArkConfigFolder  = Get-Ctrl 'BtnOpenArkConfigFolder'
$ArkIniSearchBox         = Get-Ctrl 'ArkIniSearchBox'
$BtnArkIniSearch         = Get-Ctrl 'BtnArkIniSearch'
$ArkIniSearchStatus      = Get-Ctrl 'ArkIniSearchStatus'
$ArkSettingSearchText    = Get-Ctrl 'ArkSettingSearchText'
$ArkSettingList          = Get-Ctrl 'ArkSettingList'
$ArkSettingValueText     = Get-Ctrl 'ArkSettingValueText'
$BtnAddArkSetting        = Get-Ctrl 'BtnAddArkSetting'
$ArkSettingStatusText    = Get-Ctrl 'ArkSettingStatusText'
$ConanIniExpander        = Get-Ctrl 'ConanIniExpander'
$ConanEngineIniText      = Get-Ctrl 'ConanEngineIniText'
$ConanGameIniText        = Get-Ctrl 'ConanGameIniText'
$ConanServerSettingsIniText = Get-Ctrl 'ConanServerSettingsIniText'
$BtnLoadConanIniFiles    = Get-Ctrl 'BtnLoadConanIniFiles'
$BtnSaveConanIniFiles    = Get-Ctrl 'BtnSaveConanIniFiles'

$ModsEnabledCheck        = Get-Ctrl 'ModsEnabledCheck'
$WorkshopRootDirText     = Get-Ctrl 'WorkshopRootDirText'
$BtnSaveModSettings      = Get-Ctrl 'BtnSaveModSettings'
$ModsGrid                = Get-Ctrl 'ModsGrid'
$BtnOpenModsFolder       = Get-Ctrl 'BtnOpenModsFolder'
$BtnDeleteModItem        = Get-Ctrl 'BtnDeleteModItem'
$BtnRefreshMods          = Get-Ctrl 'BtnRefreshMods'
$PalworldModsSection     = Get-Ctrl 'PalworldModsSection'
$RustModsSection         = Get-Ctrl 'RustModsSection'
$RustModSearchText           = Get-Ctrl 'RustModSearchText'
$BtnSearchRustMods           = Get-Ctrl 'BtnSearchRustMods'
$RustModSearchStatusText     = Get-Ctrl 'RustModSearchStatusText'
$RustModSearchResultsGrid    = Get-Ctrl 'RustModSearchResultsGrid'
$BtnInstallRustModFromSearch = Get-Ctrl 'BtnInstallRustModFromSearch'
$RustModInstallStatusText    = Get-Ctrl 'RustModInstallStatusText'
$BtnRefreshRustPlugins       = Get-Ctrl 'BtnRefreshRustPlugins'
$BtnOpenOxidePluginsFolder   = Get-Ctrl 'BtnOpenOxidePluginsFolder'
$BtnToggleRustPlugin         = Get-Ctrl 'BtnToggleRustPlugin'
$BtnDeleteRustPlugin         = Get-Ctrl 'BtnDeleteRustPlugin'
$RustPluginConfigCombo       = Get-Ctrl 'RustPluginConfigCombo'
$BtnRefreshRustPluginConfigList = Get-Ctrl 'BtnRefreshRustPluginConfigList'
$BtnLoadRustPluginConfig     = Get-Ctrl 'BtnLoadRustPluginConfig'
$BtnSaveRustPluginConfig     = Get-Ctrl 'BtnSaveRustPluginConfig'
$RustPluginConfigJsonText    = Get-Ctrl 'RustPluginConfigJsonText'
$RustInstalledPluginsGrid    = Get-Ctrl 'RustInstalledPluginsGrid'

$ArkModsSection              = Get-Ctrl 'ArkModsSection'
$BtnBrowseArkCurseForge      = Get-Ctrl 'BtnBrowseArkCurseForge'
$ArkModIdText                = Get-Ctrl 'ArkModIdText'
$ArkModNameText              = Get-Ctrl 'ArkModNameText'
$BtnInstallArkModById        = Get-Ctrl 'BtnInstallArkModById'
$ArkModInstallStatusText     = Get-Ctrl 'ArkModInstallStatusText'
$BtnRefreshArkMods           = Get-Ctrl 'BtnRefreshArkMods'
$BtnToggleArkMod             = Get-Ctrl 'BtnToggleArkMod'
$BtnDeleteArkMod             = Get-Ctrl 'BtnDeleteArkMod'
$BtnSyncArkMods              = Get-Ctrl 'BtnSyncArkMods'
$ArkInstalledModsGrid        = Get-Ctrl 'ArkInstalledModsGrid'

$PlayersSummaryText        = Get-Ctrl 'PlayersSummaryText'
$BtnRefreshPlayers         = Get-Ctrl 'BtnRefreshPlayers'
$PlayerKickBanReasonText   = Get-Ctrl 'PlayerKickBanReasonText'
$BtnKickPlayer             = Get-Ctrl 'BtnKickPlayer'
$BtnBanPlayer              = Get-Ctrl 'BtnBanPlayer'
$BtnCopyPlayerId           = Get-Ctrl 'BtnCopyPlayerId'
$BtnCopyPlayerRow          = Get-Ctrl 'BtnCopyPlayerRow'
$BtnCopyAllPlayers         = Get-Ctrl 'BtnCopyAllPlayers'
$PlayersGrid               = Get-Ctrl 'PlayersGrid'

$BanListSummaryText        = Get-Ctrl 'BanListSummaryText'
$BtnRefreshBanList         = Get-Ctrl 'BtnRefreshBanList'
$BtnUnbanPlayer            = Get-Ctrl 'BtnUnbanPlayer'
$BanListGrid               = Get-Ctrl 'BanListGrid'

$BtnApiInfo              = Get-Ctrl 'BtnApiInfo'
$BtnApiPlayers           = Get-Ctrl 'BtnApiPlayers'
$BtnApiMetrics           = Get-Ctrl 'BtnApiMetrics'
$BtnApiSaveWorld         = Get-Ctrl 'BtnApiSaveWorld'
$BroadcastMessageText    = Get-Ctrl 'BroadcastMessageText'
$BtnApiBroadcast         = Get-Ctrl 'BtnApiBroadcast'
$ShutdownMessageText     = Get-Ctrl 'ShutdownMessageText'
$ShutdownWaitSecondsText = Get-Ctrl 'ShutdownWaitSecondsText'
$BtnApiShutdown          = Get-Ctrl 'BtnApiShutdown'
$ApiOutputText           = Get-Ctrl 'ApiOutputText'

$AdminWarningText            = Get-Ctrl 'AdminWarningText'
$ServerDirText                = Get-Ctrl 'ServerDirText'
$BtnBrowseServerDir           = Get-Ctrl 'BtnBrowseServerDir'
$SaveDataDirRow                = Get-Ctrl 'SaveDataDirRow'
$SaveDataDirText               = Get-Ctrl 'SaveDataDirText'
$BtnBrowseSaveDataDir          = Get-Ctrl 'BtnBrowseSaveDataDir'
$BackupDirText                 = Get-Ctrl 'BackupDirText'
$BtnBrowseBackupDir            = Get-Ctrl 'BtnBrowseBackupDir'
$SteamCmdPathText              = Get-Ctrl 'SteamCmdPathText'
$BtnBrowseSteamCmd             = Get-Ctrl 'BtnBrowseSteamCmd'
$PublicLobbyCheck              = Get-Ctrl 'PublicLobbyCheck'
$UsePerfThreadsCheck           = Get-Ctrl 'UsePerfThreadsCheck'
$UseMultithreadCheck           = Get-Ctrl 'UseMultithreadCheck'
$NoAsyncLoadingCheck           = Get-Ctrl 'NoAsyncLoadingCheck'
$EnableLoggingCheck            = Get-Ctrl 'EnableLoggingCheck'
$GracefulShutdownSecondsText   = Get-Ctrl 'GracefulShutdownSecondsText'
$BtnSaveToolSettings           = Get-Ctrl 'BtnSaveToolSettings'
$AnnounceBackupsCheck          = Get-Ctrl 'AnnounceBackupsCheck'
$ShutdownWarningMinutesText    = Get-Ctrl 'ShutdownWarningMinutesText'
$DiscordEnabledCheck           = Get-Ctrl 'DiscordEnabledCheck'
$DiscordWebhookUrlText         = Get-Ctrl 'DiscordWebhookUrlText'
$BtnSaveAnnouncementSettings   = Get-Ctrl 'BtnSaveAnnouncementSettings'
$BtnTestDiscord                = Get-Ctrl 'BtnTestDiscord'
$DiscordScopePanel = Get-Ctrl 'DiscordScopePanel'
$DiscordScopeCombo = Get-Ctrl 'DiscordScopeCombo'
$DiscordOnlineImageBox = Get-Ctrl 'DiscordOnlineImageBox'
$DiscordOnlineImageHint = Get-Ctrl 'DiscordOnlineImageHint'
$DiscordOnlineImage = Get-Ctrl 'DiscordOnlineImage'
$DiscordOnlineMessageText = Get-Ctrl 'DiscordOnlineMessageText'
$BtnDiscordOnlineTest = Get-Ctrl 'BtnDiscordOnlineTest'
$BtnDiscordOnlineClear = Get-Ctrl 'BtnDiscordOnlineClear'
$DiscordMaintenanceImageBox = Get-Ctrl 'DiscordMaintenanceImageBox'
$DiscordMaintenanceImageHint = Get-Ctrl 'DiscordMaintenanceImageHint'
$DiscordMaintenanceImage = Get-Ctrl 'DiscordMaintenanceImage'
$DiscordMaintenanceMessageText = Get-Ctrl 'DiscordMaintenanceMessageText'
$BtnDiscordMaintenanceTest = Get-Ctrl 'BtnDiscordMaintenanceTest'
$BtnDiscordMaintenanceClear = Get-Ctrl 'BtnDiscordMaintenanceClear'
$PublicIPAutoUpdateCheck       = Get-Ctrl 'PublicIPAutoUpdateCheck'
$PublicIPIntervalText          = Get-Ctrl 'PublicIPIntervalText'
$PublicIPNotifyDiscordCheck    = Get-Ctrl 'PublicIPNotifyDiscordCheck'
$BtnSavePublicIP               = Get-Ctrl 'BtnSavePublicIP'
$BtnCheckPublicIPNow           = Get-Ctrl 'BtnCheckPublicIPNow'
$PublicIPStateText             = Get-Ctrl 'PublicIPStateText'
$PalworldLaunchArgsSection     = Get-Ctrl 'PalworldLaunchArgsSection'
$PublicIPSection               = Get-Ctrl 'PublicIPSection'
$CheatWatchSection             = Get-Ctrl 'CheatWatchSection'
$DamageWatchSection            = Get-Ctrl 'DamageWatchSection'
$CheatWatchEnabledCheck        = Get-Ctrl 'CheatWatchEnabledCheck'
$CheatWatchIntervalText        = Get-Ctrl 'CheatWatchIntervalText'
$BtnSaveCheatWatch             = Get-Ctrl 'BtnSaveCheatWatch'
$CheatWatchStateText           = Get-Ctrl 'CheatWatchStateText'
$DamageWatchEnabledCheck       = Get-Ctrl 'DamageWatchEnabledCheck'
$DamageWatchIntervalText       = Get-Ctrl 'DamageWatchIntervalText'
$DamageWatchTempBanText        = Get-Ctrl 'DamageWatchTempBanText'
$BtnSaveDamageWatch            = Get-Ctrl 'BtnSaveDamageWatch'
$DamageWatchStateText          = Get-Ctrl 'DamageWatchStateText'
$AntiCrashEnabledCheck         = Get-Ctrl 'AntiCrashEnabledCheck'
$AntiCrashIntervalText         = Get-Ctrl 'AntiCrashIntervalText'
$AntiCrashThresholdText        = Get-Ctrl 'AntiCrashThresholdText'
$BtnSaveAntiCrash              = Get-Ctrl 'BtnSaveAntiCrash'
$AntiCrashStateText            = Get-Ctrl 'AntiCrashStateText'
$AutoAnnounceEnabledCheck      = Get-Ctrl 'AutoAnnounceEnabledCheck'
$AutoAnnounceIntervalText      = Get-Ctrl 'AutoAnnounceIntervalText'
$BtnSaveAutoAnnounce           = Get-Ctrl 'BtnSaveAutoAnnounce'
$AutoAnnounceMessagesText      = Get-Ctrl 'AutoAnnounceMessagesText'
$AutoAnnounceStateText         = Get-Ctrl 'AutoAnnounceStateText'
$BtnUpdateServer               = Get-Ctrl 'BtnUpdateServer'
$UpdateStatusText              = Get-Ctrl 'UpdateStatusText'
$UpdateProgressBar             = Get-Ctrl 'UpdateProgressBar'
$AppVersionText                = Get-Ctrl 'AppVersionText'
$BtnUpdateApp                  = Get-Ctrl 'BtnUpdateApp'
$BtnExportSettings             = Get-Ctrl 'BtnExportSettings'
$CmbUiLanguage                 = Get-Ctrl 'CmbUiLanguage'
$UiLanguageStatusText          = Get-Ctrl 'UiLanguageStatusText'
$BtnHelpGuide                  = Get-Ctrl 'BtnHelpGuide'
$ChkProfileAutoStart           = Get-Ctrl 'ChkProfileAutoStart'
$ChkStartWithWindows           = Get-Ctrl 'ChkStartWithWindows'
$BtnServiceAccount             = Get-Ctrl 'BtnServiceAccount'
$ArkClusterSection             = Get-Ctrl 'ArkClusterSection'
$ArkClusterStatusText          = Get-Ctrl 'ArkClusterStatusText'
$BtnArkClusterCreate           = Get-Ctrl 'BtnArkClusterCreate'
$BtnArkClusterJoin             = Get-Ctrl 'BtnArkClusterJoin'
$BtnArkClusterShare            = Get-Ctrl 'BtnArkClusterShare'
$BtnArkClusterCopyPath         = Get-Ctrl 'BtnArkClusterCopyPath'
$BtnArkClusterUnshare          = Get-Ctrl 'BtnArkClusterUnshare'
$BtnArkClusterLeave            = Get-Ctrl 'BtnArkClusterLeave'
$BtnHelpContact                = Get-Ctrl 'BtnHelpContact'
$AppUpdateStatusText           = Get-Ctrl 'AppUpdateStatusText'
$AsaApiSection                 = Get-Ctrl 'AsaApiSection'
$AsaApiStatusText               = Get-Ctrl 'AsaApiStatusText'
$BtnInstallAsaApiFirstTime      = Get-Ctrl 'BtnInstallAsaApiFirstTime'
$AsaApiEnabledCheck             = Get-Ctrl 'AsaApiEnabledCheck'
$AsaApiCacheStatusText          = Get-Ctrl 'AsaApiCacheStatusText'
$BtnAsaApiDisableAll            = Get-Ctrl 'BtnAsaApiDisableAll'
$BtnAsaApiEnableAll             = Get-Ctrl 'BtnAsaApiEnableAll'
$BtnInstallArkPlugin            = Get-Ctrl 'BtnInstallArkPlugin'
$OxideSection                  = Get-Ctrl 'OxideSection'
$OxideStatusText                = Get-Ctrl 'OxideStatusText'
$BtnInstallOxideFirstTime       = Get-Ctrl 'BtnInstallOxideFirstTime'
$BtnInstallRustPlugin           = Get-Ctrl 'BtnInstallRustPlugin'

$GlobalStatusText = Get-Ctrl 'GlobalStatusText'
$GlobalBusyBar    = Get-Ctrl 'GlobalBusyBar'

$MainTabs         = Get-Ctrl 'MainTabs'
$TabConfiguration = Get-Ctrl 'TabConfiguration'
$TabArkEngrams    = Get-Ctrl 'TabArkEngrams'
$TabMods          = Get-Ctrl 'TabMods'
$TabBannis        = Get-Ctrl 'TabBannis'
$TabApi           = Get-Ctrl 'TabApi'
$BtnDeployArkShop = Get-Ctrl 'BtnDeployArkShop'

# ===========================================================================
# Helpers generaux
# ===========================================================================

function Set-GlobalStatus([string]$msg, [bool]$isError = $false) {
    try { $msg = Get-GdST $msg } catch { }
    $GlobalStatusText.Text = "$(Get-Date -Format 'HH:mm:ss')  $msg"
    $GlobalStatusText.Foreground = if ($isError) { (Get-GdSThemeColor 'IndianRed' -Role Foreground) } else { (Get-GdSThemeColor '#9db3a4' -Role Foreground) }
}

function Show-Confirm([string]$msg) {
    $r = $script:GdSMsgBox.Show($msg, 'Confirmation', 'YesNo', 'Warning')
    return ($r -eq 'Yes')
}

function Show-Info([string]$msg) {
    $script:GdSMsgBox.Show($msg, 'GDS Jeux', 'OK', 'Information') | Out-Null
}

function Show-GdSServerPickerDialog {
    <# Case a cocher generique pour restreindre une action groupee (Demarrer/Arreter/Redemarrer/
       Mettre a jour tout) a un sous-ensemble des serveurs proposes - demande utilisateur du
       2026-09-28 ("je veux arreter Island et ArkShop [seulement]"), remplace le tout-ou-rien
       precedent (Show-Confirm listait juste les serveurs sans pouvoir en retirer un seul). Tous
       coches par defaut : ne rien decocher revient exactement au comportement "tout" d'avant.
       -Labels (optionnel) : libelle affiche par nom (ex: avec statut "en marche"), la case renvoie
       toujours le vrai nom (Tag), jamais le libelle decore. Renvoie le sous-ensemble coche
       (string[]), ou un tableau vide si l'utilisateur annule/ferme sans confirmer - jamais $null,
       pour que l'appelant puisse toujours tester .Count sans verifier $null en plus. #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$IntroText,
        [Parameter(Mandatory)][string[]]$Names,
        [string]$ConfirmLabel = 'Confirmer',
        [hashtable]$Labels
    )

    [xml]$dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Choisir les serveurs" Height="480" Width="420"
        WindowStartupLocation="CenterOwner" ResizeMode="CanResizeWithGrip"
        Background="#10140f" FontSize="13">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Name="PickerIntroText" TextWrapping="Wrap" Foreground="#eef2ee" Margin="0,0,0,10"/>
        <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,6">
            <Button Name="BtnPickerAll" Content="Tout cocher" Padding="8,3" Margin="0,0,6,0"/>
            <Button Name="BtnPickerNone" Content="Tout decocher" Padding="8,3"/>
        </StackPanel>
        <Border Grid.Row="2" BorderBrush="#33413a" BorderThickness="1" Background="#1c2620">
            <ScrollViewer VerticalScrollBarVisibility="Auto">
                <StackPanel Name="PickerNamesPanel" Margin="8"/>
            </ScrollViewer>
        </Border>
        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button Name="BtnPickerCancel" Content="Annuler" Padding="10,6" Margin="0,0,10,0"/>
            <Button Name="BtnPickerConfirm" Content="Confirmer" Padding="10,6" FontWeight="Bold" Background="#7ed957" Foreground="#10140f"/>
        </StackPanel>
    </Grid>
</Window>
'@
    Invoke-GdSLocalizeXaml -Xaml $dlgXaml
    Invoke-GdSThemeXaml -Xaml $dlgXaml
    $dlgReader = New-Object System.Xml.XmlNodeReader $dlgXaml
    $dlg = [Windows.Markup.XamlReader]::Load($dlgReader)
    $dlg.Title = Get-GdST $Title
    $dlg.Owner = $window

    $introTextCtrl = $dlg.FindName('PickerIntroText')
    $namesPanel = $dlg.FindName('PickerNamesPanel')
    $btnAll = $dlg.FindName('BtnPickerAll')
    $btnNone = $dlg.FindName('BtnPickerNone')
    $btnCancel = $dlg.FindName('BtnPickerCancel')
    $btnConfirm = $dlg.FindName('BtnPickerConfirm')

    $introTextCtrl.Text = (Get-GdST $IntroText)
    $btnConfirm.Content = (Get-GdST $ConfirmLabel)

    foreach ($n in $Names) {
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = if ($Labels -and $Labels.ContainsKey($n)) { [string](Get-GdST ([string]$Labels[$n])) } else { $n }
        $cb.Tag = $n
        $cb.IsChecked = $true
        $cb.Foreground = (Get-GdSThemeColor '#eef2ee' -Role Foreground)
        $cb.Margin = '0,0,0,4'
        [void]$namesPanel.Children.Add($cb)
    }

    $script:GdSServerPickerResult = @()
    $btnAll.Add_Click({ foreach ($c in $namesPanel.Children) { $c.IsChecked = $true } })
    $btnNone.Add_Click({ foreach ($c in $namesPanel.Children) { $c.IsChecked = $false } })
    $btnCancel.Add_Click({ $script:GdSServerPickerResult = @(); $dlg.Close() })
    $btnConfirm.Add_Click({
        $selected = @($namesPanel.Children | Where-Object { $_.IsChecked } | ForEach-Object { [string]$_.Tag })
        if ($selected.Count -eq 0) { Show-Info 'Coche au moins un serveur.'; return }
        $script:GdSServerPickerResult = $selected
        $dlg.Close()
    })

    [void]$dlg.ShowDialog()
    return @($script:GdSServerPickerResult)
}

function Update-GameSpecificTabsVisibility {
    <# Configuration est desormais pilotee par (Get-GdSGameAdapter).ConfigFields - reste visible
       pour tout jeu ayant un adaptateur (Palworld et ArkAscended). API reste propre au format
       Palworld (API REST) - aucun equivalent generique n'existe encore pour cette fonction
       precise. Bannis, lui, est generique depuis l'ajout de GetBanList/UnbanPlayer aux adaptateurs
       (Palworld : banlist.txt/API REST : ARK : BanList.txt/RCON) - visible pour tout jeu qui
       expose cette capacite, pas fige sur Palworld. Le tableau de bord, les sauvegardes, les
       joueurs et les parametres restent toujours visibles (deja generiques par adaptateur). #>
    $isPalworld = (Get-GdSActiveGameName) -eq 'Palworld'
    $isRustMods = (Get-GdSActiveGameName) -eq 'Rust'
    $isArkMods = (Get-GdSActiveGameName) -eq 'ArkAscended'
    $palworldOnlyVisibility = if ($isPalworld) { 'Visible' } else { 'Collapsed' }
    $TabConfiguration.Visibility = 'Visible'
    $TabArkEngrams.Visibility = if ($isArkMods) { 'Visible' } else { 'Collapsed' }
    # Mods reste visible pour Palworld (Steam Workshop local), Rust (recherche/installation de
    # plugins Oxide/uMod, voir Search-GdSUmodPlugins/Install-GdSUmodPlugin) ET ARK Ascended
    # (installation manuelle par ID CurseForge - pas de recherche integree, l'API de recherche
    # CurseForge exige une cle 3rd-party approuvee manuellement, voir Install-GdSArkMod) - trois
    # sections distinctes dans le meme onglet, jamais affichees ensemble.
    $TabMods.Visibility = if ($isPalworld -or $isRustMods -or $isArkMods) { 'Visible' } else { 'Collapsed' }
    $PalworldModsSection.Visibility = $palworldOnlyVisibility
    $RustModsSection.Visibility = if ($isRustMods) { 'Visible' } else { 'Collapsed' }
    $ArkModsSection.Visibility = if ($isArkMods) { 'Visible' } else { 'Collapsed' }
    $TabBannis.Visibility = if ((Get-GdSGameAdapter).ContainsKey('GetBanList')) { 'Visible' } else { 'Collapsed' }
    $TabApi.Visibility = $palworldOnlyVisibility
    $BtnClearArkCurrentSave.Visibility = if ($isArkMods) { 'Visible' } else { 'Collapsed' }
    # Lie a $script:ExpandedGame (le groupe actuellement AFFICHE dans la bande de selection de
    # serveurs), pas a Get-GdSActiveGameName (le serveur actif) - bug reel corrige (2026-09-14,
    # signale par l'utilisateur) : Expand-GdSGameGroup change quel groupe est affiche SANS changer
    # le serveur actif ni appeler Refresh-AllServerUI (parcourir Palworld/Conan/etc. sans y
    # basculer), donc une visibilite basee sur le serveur actif restait figee sur l'ancien etat -
    # le bouton continuait d'apparaitre sur Palworld/Conan/Rust/FS25 apres avoir regarde un profil
    # ARK. Update-GameSpecificTabsVisibility est maintenant aussi appelee depuis
    # Expand-GdSGameGroup (voir plus bas) pour que ce changement prenne effet immediatement.
    # Version publique : le deploiement de la boutique suppose un profil source nomme 'ArkShopTest'.
    # Sans ce profil, le bouton reste cache (il ne servirait qu'a afficher une erreur).
    $hasArkShopSource = $false
    try { $hasArkShopSource = [bool]((Get-GdSServersRegistry).Servers | Where-Object { $_.Name -eq 'ArkShopTest' } | Select-Object -First 1) } catch {}
    $BtnDeployArkShop.Visibility = if ($script:ExpandedGame -eq 'ArkAscended' -and $hasArkShopSource) { 'Visible' } else { 'Collapsed' }
}

function Update-BulkActionsUI {
    <# Rafraichit le panneau "Actions groupees" du tableau de bord pour le JEU du serveur actif
       (pas le serveur lui-meme) - le perimetre des 4 boutons est toujours "tous les serveurs de
       ce jeu", via Get-GdSServerNamesForGame/Start-Stop-Update-GdSAllServersOfGame (voir
       GdSJeuxCore.psm1) qui ne touchent jamais un serveur d'un AUTRE jeu. Desactive les boutons
       si un seul serveur (ou aucun) existe pour ce jeu - une action groupee n'a de sens qu'a
       partir de 2. #>
    $game = Get-GdSActiveGameName
    $names = @(Get-GdSServerNamesForGame -Game $game)
    $BulkActionsGameText.Text = "$(Get-GdST 'Tous les') $(Get-GdSGameDisplayName -Game $game) ($($names.Count)) :"
    $enabled = $names.Count -ge 2
    $BtnBulkStart.IsEnabled = $enabled
    $BtnBulkUpdate.IsEnabled = $enabled
    $BtnBulkRestart.IsEnabled = $enabled
    $BtnBulkStop.IsEnabled = $enabled
    # Ne pas effacer un decompte d'arret groupe en cours (Step-BulkPendingStops) ni la progression d'une
    # action groupee en arriere-plan juste parce que l'utilisateur a change d'onglet - ni l'un ni l'autre
    # n'est lie au serveur actif.
    $bulkJobRunning = $script:BulkStartJob -or $script:BulkUpdateJob
    if ($script:BulkPendingStops.Count -eq 0 -and -not $bulkJobRunning) { $BulkActionsStatusText.Text = '' }
}

function Invoke-GdSUiRender {
    <# Force un passage de rendu WPF immediat (equivalent Application.DoEvents() pour WPF) -
       sans ca, changer Visibility/Cursor juste avant un appel synchrone bloquant ne s'affiche
       jamais vraiment : le thread UI est deja occupe par cet appel avant que WPF ait eu la main
       pour peindre le changement. Pompe une frame de dispatcher a priorite Background, ce qui
       laisse WPF terminer le rendu en attente avant de rendre la main a l'appelant. #>
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $callback = [System.Windows.Threading.DispatcherOperationCallback]{
        param($f) $f.Continue = $false; $null
    }
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
        [System.Windows.Threading.DispatcherPriority]::Background, $callback, $frame) | Out-Null
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}

function Invoke-Safe([scriptblock]$action, [string]$context) {
    <# Curseur sablier + barre indeterminee visibles pendant TOUTE action passant par ici (quasi
       tous les clics de bouton de l'appli) - feedback demande par l'utilisateur (2026-09-11) :
       sans ca, une action synchrone (ex: Start-GdSServer, creation de sauvegarde) bloque le
       thread UI sans aucun signe visible que l'appli travaille encore, donnant l'impression
       qu'elle a fige. Le rendu est force via Invoke-GdSUiRender juste avant l'action, sinon le
       changement de curseur/visibilite ne s'affiche qu'apres coup (trop tard pour etre utile). #>
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    $GlobalBusyBar.Visibility = 'Visible'
    Invoke-GdSUiRender
    try {
        & $action
    } catch {
        Set-GlobalStatus "Erreur ($context): $($_.Exception.Message)" $true
        Show-Info "Erreur ($context):`n$($_.Exception.Message)"
    } finally {
        $GlobalBusyBar.Visibility = 'Collapsed'
        $window.Cursor = $null
    }
}

$script:BulkStartedAt = Get-Date

function Set-BulkProgress {
    <# Barre de progression des actions groupees en arriere-plan : determinee (Value/Maximum) quand on sait
       combien de serveurs sont faits, sinon animee - toujours visible tant que le Job travaille. #>
    param([bool]$Visible, [int]$Value = -1, [int]$Maximum = 0)
    if (-not $Visible) { $BulkActionsProgress.Visibility = 'Collapsed'; return }
    $BulkActionsProgress.Visibility = 'Visible'
    if ($Value -lt 0 -or $Maximum -le 0) {
        $BulkActionsProgress.IsIndeterminate = $true
    } else {
        $BulkActionsProgress.IsIndeterminate = $false
        $BulkActionsProgress.Maximum = $Maximum
        $BulkActionsProgress.Value = [math]::Min($Value, $Maximum)
    }
}

$script:AllowRealExit = $false
$script:TrayIcon = $null
$script:DisconnectAllJob = $null
$script:BulkStartJob = $null
$script:BulkStartTotal = 0
$script:BulkStartGame = $null

function Show-GdSTrayBalloon {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Text,
        [int]$TimeoutMs = 5000
    )
    if ($script:TrayIcon) {
        try { $Title = Get-GdST $Title; $Text = Get-GdST $Text } catch { }
        $script:TrayIcon.BalloonTipTitle = $Title
        $script:TrayIcon.BalloonTipText = $Text
        $script:TrayIcon.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Info
        $script:TrayIcon.ShowBalloonTip($TimeoutMs)
    }
}

function Restore-GdSMainWindow {
    $window.Show()
    $window.ShowInTaskbar = $true
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    $window.Activate() | Out-Null
}

function Start-GdSDisconnectAllJob {
    <# -NoConfirm : le choix a deja ete confirme ailleurs (fenetre du X, voir Show-GdSCloseChoiceDialog).
       Renvoie $true si le Job a ete lance. #>
    param([switch]$NoConfirm)
    if ($script:DisconnectAllJob -and $script:DisconnectAllJob.State -notin @('Completed', 'Failed', 'Stopped')) {
        Show-GdSTrayBalloon -Title 'GDS Jeux' -Text 'Deconnexion deja en cours.'
        return $false
    }
    if (-not $NoConfirm) {
        $confirm = $script:GdSMsgBox.Show(
            "Arreter tous les serveurs geres par GDS Jeux et mettre leurs automatismes en pause ?`n`n" +
            "Les services restent installes mais passent en demarrage manuel. Rouvrir GDS Jeux ne redemarre rien automatiquement; seul le bouton Demarrer du profil choisi relance ce serveur.",
            'Tout deconnecter les serveurs',
            'YesNo',
            'Warning'
        )
        if ($confirm -ne 'Yes') { return $false }
    }

    $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
    $script:DisconnectAllJob = Start-Job -ScriptBlock {
        param($ModulePath)
        Import-Module $ModulePath -Force -DisableNameChecking
        Stop-GdSAllManagedServers -Graceful -WaitSeconds 30
    } -ArgumentList $modulePath
    Set-GlobalStatus 'Deconnexion de tous les serveurs lancee en arriere-plan...'
    Show-GdSTrayBalloon -Title 'GDS Jeux' -Text 'Deconnexion de tous les serveurs lancee.'
    $true
}

$script:ExitAfterDisconnect = $false

function Show-GdSCloseChoiceDialog {
    <# Fenetre du X (demande utilisateur 2026-11-02 : le X reduisait dans la zone de notification
       comme le "-"). Renvoie 'CloseApp', 'StopAllAndClose' ou 'Cancel' (Echap / fermeture). #>
    $bc = New-Object System.Windows.Media.BrushConverter
    $dlg = New-Object System.Windows.Window
    $dlg.Title = (Get-GdST 'Fermer GDS Jeux')
    $dlg.Owner = $window
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.SizeToContent = 'WidthAndHeight'
    $dlg.ResizeMode = 'NoResize'
    $dlg.ShowInTaskbar = $false
    $dlg.Background = $bc.ConvertFromString((Get-GdSThemeColor '#1c2620' -Role Background))

    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = '20'
    $panel.MaxWidth = 520

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = (Get-GdST 'Que veux-tu faire ?')
    $title.FontSize = 18; $title.FontWeight = 'Bold'
    $title.Foreground = $bc.ConvertFromString((Get-GdSThemeColor '#eef2ee' -Role Foreground))
    $title.Margin = '0,0,0,12'
    [void]$panel.Children.Add($title)

    $busy = @()
    if ($script:BulkStartJob -or $script:BulkUpdateJob) { $busy += (Get-GdST 'une action groupee (demarrage/mise a jour)') }
    if ($script:SingleStopJob) { $busy += (Get-GdST 'un arret/redemarrage') }
    if ($busy.Count -gt 0) {
        $warn = New-Object System.Windows.Controls.TextBlock
        $warn.Text = (Get-GdST "Attention : $($busy -join (Get-GdST ' et ')) est en cours dans GDS Jeux. Fermer l'application l'interrompra.")
        $warn.TextWrapping = 'Wrap'
        $warn.Foreground = $bc.ConvertFromString((Get-GdSThemeColor '#f0ad4e' -Role Foreground))
        $warn.Margin = '0,0,0,12'
        [void]$panel.Children.Add($warn)
    }

    # Objet partage (et pas $script:...) : un .GetNewClosure() ecrit $script:xxx dans son scope
    # prive, pas dans celui du script (piege deja documente dans Expand-GdSGameGroup). Les
    # variables utiles sont passees en parametre pour etre capturees localement par la closure.
    $state = @{ Choice = 'Cancel' }
    $makeButton = {
        param([string]$Text, [string]$Detail, [string]$Choice, [string]$Color, $Dlg, $State, $Bc)
        $bc = $Bc; $dlgRef = $Dlg; $stateRef = $State
        $btn = New-Object System.Windows.Controls.Button
        $btn.HorizontalContentAlignment = 'Left'
        $btn.Padding = '12,8'
        $btn.Margin = '0,0,0,8'
        $btn.Background = $bc.ConvertFromString($Color)
        $btn.Foreground = $bc.ConvertFromString((Get-GdSThemeColor '#eef2ee' -Role Foreground))
        $content = New-Object System.Windows.Controls.StackPanel
        $t1 = New-Object System.Windows.Controls.TextBlock
        $t1.Text = (Get-GdST $Text); $t1.FontWeight = 'Bold'; $t1.FontSize = 14
        $t2 = New-Object System.Windows.Controls.TextBlock
        $t2.Text = (Get-GdST $Detail); $t2.TextWrapping = 'Wrap'; $t2.Opacity = 0.85
        [void]$content.Children.Add($t1); [void]$content.Children.Add($t2)
        $btn.Content = $content
        $btn.Tag = $Choice
        $btn.Add_Click({ param($s) $stateRef.Choice = [string]$s.Tag; $dlgRef.Close() }.GetNewClosure())
        $btn
    }
    [void]$panel.Children.Add((& $makeButton "Fermer l'application seulement" "Les serveurs continuent de tourner, ainsi que leurs taches automatiques (redemarrage quotidien, anticrash, sauvegardes)." 'CloseApp' (Get-GdSThemeColor '#2f6f42' -Role Background) $dlg $state $bc))
    [void]$panel.Children.Add((& $makeButton "Arreter tous les serveurs et fermer" "Arret propre de tous les serveurs (les joueurs seront deconnectes) et pause de leurs automatismes. GDS Jeux se ferme une fois l'arret termine (peut prendre quelques minutes)." 'StopAllAndClose' (Get-GdSThemeColor '#7a2f2f' -Role Background) $dlg $state $bc))
    $cancel = New-Object System.Windows.Controls.Button
    $cancel.Content = (Get-GdST 'Annuler')
    $cancel.Padding = '12,6'
    $cancel.HorizontalAlignment = 'Right'
    # IsCancel : Echap ou ce bouton ferment la fenetre, $state.Choice reste 'Cancel'.
    $cancel.IsCancel = $true
    [void]$panel.Children.Add($cancel)

    $dlg.Content = $panel
    [void]$dlg.ShowDialog()
    $state.Choice
}

function Initialize-GdSTrayIcon {
    if ($script:TrayIcon) { return }

    $iconPath = Join-Path $PSScriptRoot 'assets\gdsjeux-logo.ico'
    $icon = [System.Drawing.SystemIcons]::Application
    if (Test-Path -LiteralPath $iconPath) {
        # Une icone illisible ne doit jamais empecher GDS Jeux de demarrer : icone Windows par defaut.
        try { $icon = New-Object System.Drawing.Icon $iconPath } catch {}
    }

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $openItem = $menu.Items.Add((Get-GdST 'Ouvrir GDS Jeux'))
    $disconnectItem = $menu.Items.Add((Get-GdST 'Tout deconnecter les serveurs'))
    [void]$menu.Items.Add('-')
    $exitItem = $menu.Items.Add((Get-GdST 'Quitter le panneau'))

    $openItem.Add_Click({ $window.Dispatcher.Invoke([action]{ Restore-GdSMainWindow }) })
    $disconnectItem.Add_Click({ $window.Dispatcher.Invoke([action]{ Start-GdSDisconnectAllJob }) })
    $exitItem.Add_Click({
        $window.Dispatcher.Invoke([action]{
            $script:AllowRealExit = $true
            $window.Close()
        })
    })

    $script:TrayIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:TrayIcon.Icon = $icon
    $script:TrayIcon.Text = (Get-GdST 'GDS Jeux - serveurs')
    $script:TrayIcon.Visible = $true
    $script:TrayIcon.ContextMenuStrip = $menu
    $script:TrayIcon.Add_DoubleClick({ $window.Dispatcher.Invoke([action]{ Restore-GdSMainWindow }) })
}

# ===========================================================================
# Tableau de bord
# ===========================================================================

$script:LastLogLength = -1
$script:LastLogPath = $null
$script:LastChatSignature = $null

function Refresh-Dashboard {
    $ActiveServerNameText.Text = Get-GdSActiveServerName
    $activeGameName = Get-GdSActiveGameName
    if ($activeGameName -eq 'ArkAscended') {
        # Version du serveur (ligne "ARK Version" du journal) + statut de mise a jour compare au
        # dernier buildid public Steam (cache rempli en Job, voir $script:SteamBuildJob) -
        # demande utilisateur 2026-09-20. Steam ne publie pas le numero lisible (93.28), donc la
        # comparaison "a jour" se fait sur les buildid.
        $info = try { Get-GdSArkVersionInfo -ServerName (Get-GdSActiveServerName) } catch { $null }
        $versionText = if ($info -and $info.ServerVersion) { "version $($info.ServerVersion)" } else { 'version inconnue (demarre le serveur une fois)' }
        # $verStatus (et PAS $statusText) : PowerShell est insensible a la casse, donc une variable
        # locale $statusText ecraserait le controle global $StatusText (TextBlock du statut serveur),
        # ce qui faisait planter Refresh-Dashboard des que le serveur actif etait ARK.
        $verStatus = 'statut : verification Steam en cours...'
        $statusColor = (Get-GdSThemeColor '#9db3a4' -Role Foreground)
        if ($info -and $info.UpToDate -eq $true) {
            $verStatus = "statut : a jour (build $($info.InstalledBuild))"
            $statusColor = (Get-GdSThemeColor '#7ed957' -Role Foreground)
        } elseif ($info -and $info.UpToDate -eq $false) {
            $verStatus = "statut : MISE A JOUR DISPONIBLE (build $($info.InstalledBuild) -> $($info.LatestBuild))"
            $statusColor = (Get-GdSThemeColor '#f0ad4e' -Role Foreground)
        } elseif ($info -and $info.InstalledBuild -and -not $info.LatestBuild) {
            $verStatus = "statut : build $($info.InstalledBuild) (dernier build Steam pas encore verifie)"
        }
        $ActiveServerGameText.Text = (Get-GdST "(ARK: Survival Ascended - $versionText / $verStatus)")
        $ActiveServerGameText.Foreground = $statusColor
    } else {
        $ActiveServerGameText.Text = "($activeGameName)"
        $ActiveServerGameText.Foreground = (Get-GdSThemeColor '#9db3a4' -Role Foreground)
    }
    $status = Get-GdSServerStatus
    $bc = New-Object System.Windows.Media.BrushConverter
    if ($status.Running) {
        $readyState = Get-GdSServerReadyStateCached -ServerName (Get-GdSActiveServerName)
        if ($readyState -eq 'Ready') {
            $StatusText.Text = (Get-GdST 'EN MARCHE')
            $StatusText.Foreground = (Get-GdSThemeColor 'LightGreen' -Role Foreground)
        } else {
            $StatusText.Text = (Get-GdST 'DEMARRAGE...')
            $StatusText.Foreground = (Get-GdSThemeColor '#f0ad4e' -Role Foreground)
        }
        $PidText.Text = $status.ProcessId
        if ($status.Uptime) {
            $u = $status.Uptime
            $UptimeText.Text = "{0:00}:{1:00}:{2:00}" -f [int]$u.TotalHours, $u.Minutes, $u.Seconds
        }
        $BtnStart.Background = $bc.ConvertFromString((Get-GdSThemeColor '#7ed957' -Role Background))
        $BtnStart.IsEnabled = $false
    } else {
        $StatusText.Text = (Get-GdST 'ARRETE')
        $StatusText.Foreground = (Get-GdSThemeColor 'IndianRed' -Role Foreground)
        $PidText.Text = '-'
        $UptimeText.Text = '-'
        $BtnStart.Background = $bc.ConvertFromString((Get-GdSThemeColor '#d9534f' -Role Background))
        $BtnStart.IsEnabled = $true
    }

    try { $Cheat24hText.Text = [string](Get-PalCheatCount24h) } catch { $Cheat24hText.Text = '-' }

    # Reverrouille/deverrouille le selecteur de carte en direct (tick 3s) si le serveur
    # demarre/s'arrete pendant que l'onglet Configuration est ouvert - Load-ConfigFields seul ne
    # suffirait pas (appelee seulement au changement de profil/sauvegarde, pas a chaque tick).
    if ((Get-GdSActiveGameName) -eq 'ArkAscended') {
        $ArkMapCombo.IsEnabled = -not $status.Running
        $BtnAddArkMap.IsEnabled = -not $status.Running
    }

    $svcInfo = Get-GdSWindowsServiceInfo
    if ($svcInfo.Exists) {
        $ServiceStateText.Text = "$($svcInfo.Status) (demarrage: $($svcInfo.StartType))"
        $BtnCreateService.IsEnabled = $false
        $BtnRemoveService.IsEnabled = $true
    } else {
        $ServiceStateText.Text = (Get-GdST 'Non installe')
        $BtnCreateService.IsEnabled = $true
        $BtnRemoveService.IsEnabled = $false
    }

    $DeleteProfilePanel.Visibility = if ((Get-GdSActiveServerName) -eq 'Principal') { 'Collapsed' } else { 'Visible' }

    # CheatWatch/DamageWatch reposent sur PalDefender (aucun equivalent ARK) - masques hors
    # profil Palworld plutot que de laisser des cases a cocher qui ne feraient rien d'utile.
    $entry = Get-GdSActiveServerEntry
    $activeGame = if ($entry.PSObject.Properties['Game'] -and $entry.Game) { $entry.Game } else { 'Palworld' }
    $palDefenderVisibility = if ($activeGame -eq 'Palworld') { 'Visible' } else { 'Collapsed' }
    # Update-GdSPublicIP ecrit dans PalWorldSettings.ini (Get-PalWorldSettings/
    # Set-PalWorldSettingsValues, tous les deux Palworld-only) - sur un profil ARK, la case
    # "IP publique automatique" activait un appel reseau externe (3 fournisseurs HTTP, jusqu'a
    # 15s) systematiquement voue a l'echec au demarrage du serveur (silencieux, avale par le
    # try/catch de Start-GdSServer) et une erreur confuse "PalWorldSettings.ini introuvable" sur
    # le bouton "Verifier maintenant" - masque ici, meme principe que CheatWatch/DamageWatch.
    $PublicIPSection.Visibility = $palDefenderVisibility
    $CheatWatchSection.Visibility = $palDefenderVisibility
    $DamageWatchSection.Visibility = $palDefenderVisibility
    # "Arguments de lancement" (checkboxes -publiclobby/-useperfthreads/...) consommes par
    # Get-PalServerStartArguments, propre a Palworld - ARK utilise ExtraArgs (onglet
    # Configuration) a la place.
    $PalworldLaunchArgsSection.Visibility = $palDefenderVisibility
    # "Sauver le monde" appelle l'API REST Palworld en dur (aucun adaptateur ARK equivalent -
    # RCON SaveWorld n'est pas encore cable) - masque hors Palworld plutot que de planter.
    $BtnSaveWorldQuick.Visibility = $palDefenderVisibility
    # Visible pour tout jeu dont l'adaptateur sait vraiment lire un chat (voir GetChatMessages
    # dans GameAdapters - Palworld via le journal PalDefender, ARK via RCON GetChat depuis
    # aujourd'hui) plutot que fige sur Palworld uniquement.
    $ChatSection.Visibility = if ((Get-GdSGameAdapter).ContainsKey('GetChatMessages')) { 'Visible' } else { 'Collapsed' }
}

function Refresh-LogViewer {
    $logPath = Get-GdSServerLogPath
    if ($logPath -ne $script:LastLogPath) {
        $script:LastLogPath = $logPath
        $script:LastLogLength = -1
    }
    if (-not (Test-Path $logPath)) {
        $entry = Get-GdSActiveServerEntry
        $activeGame = if ($entry.PSObject.Properties['Game'] -and $entry.Game) { $entry.Game } else { 'Palworld' }
        $hint = if ($activeGame -eq 'Palworld') {
            " Installe/active PalDefender pour un journal exploitable, ou demarre le serveur."
        } else {
            " Demarre le serveur."
        }
        $LogViewer.Text = (Get-GdST "(Aucun journal disponible pour le moment.$hint)`n$logPath")
        return
    }
    try {
        $item = Get-Item -LiteralPath $logPath
        if ($item.Length -eq $script:LastLogLength) { return }
        $script:LastLogLength = $item.Length
        $lines = Get-Content -LiteralPath $logPath -Tail 400 -ErrorAction Stop
        $LogViewer.Text = ($lines -join "`r`n")
        $LogViewer.ScrollToEnd()
    } catch {
        $LogViewer.Text = (Get-GdST "Impossible de lire le journal: $($_.Exception.Message)")
    }
}

function Refresh-ChatUI {
    <# Panneau "Chat du serveur" du Tableau de bord - tableau vide et section masquee (voir
       Refresh-Dashboard) pour un jeu sans GetChatMessages cable (pour l'instant tout sauf
       Palworld). Signature (nombre de messages + dernier message) pour eviter de reconstruire
       le texte et perdre la position de scroll a chaque tick de 3s sans nouveau message.
       TailLines par defaut volontairement petit (300, pas 3000) - le tick de 3s appelle cette
       fonction en continu et le journal PalDefender grossit vite (evenements "command" a chaque
       appel REST de l'appli elle-meme, un par polling du tableau de bord) : retailler et
       reparser 3000 lignes JSON toutes les 3s ralentissait perceptiblement l'appli ("lent entre
       les actions", rapporte 2026-08-29). Un rechargement complet (3000) etait aussi fait une
       fois au demarrage/changement de serveur - retire le 2026-10-12 (meme cout que le probleme
       du 2026-08-29, mais paye en une fois a chaque bascule d'onglet plutot qu'en continu : gros
       delai signale au changement de serveur). Changement de serveur/demarrage utilisent
       maintenant 300 comme le tick ; un rechargement complet (3000) reste possible sur clic
       explicite "Actualiser le chat". #>
    param([int]$TailLines = 300)
    if ($ChatSection.Visibility -ne 'Visible') { return }
    try {
        $messages = @(Get-GdSChatMessages -TailLines $TailLines)
    } catch {
        $ChatViewer.Text = (Get-GdST "Impossible de lire le chat: $($_.Exception.Message)")
        return
    }
    if ($messages.Count -eq 0) {
        $ChatViewer.Text = (Get-GdST "(Aucun message de chat recent.)")
        return
    }
    $last = $messages[-1]
    $signature = "$($messages.Count)|$($last.Time)|$($last.Message)"
    if ($signature -eq $script:LastChatSignature) { return }
    $script:LastChatSignature = $signature
    $lines = $messages | ForEach-Object {
        $guildSuffix = if ($_.Guild) { " [$($_.Guild)]" } else { '' }
        "[$($_.Time)] $($_.Player)$guildSuffix : $($_.Message)"
    }
    $ChatViewer.Text = ($lines -join "`r`n")
    $ChatViewer.ScrollToEnd()
}

$BtnCreateService.Add_Click({
    Invoke-Safe {
        if (-not (Test-GdSAdmin)) {
            throw "Il faut lancer GDS Jeux en tant qu'administrateur pour creer un service Windows."
        }
        if (-not (Show-Confirm "Creer un service Windows pour le serveur $(Get-GdSActiveServerName) ($(Get-GdSActiveGameName)) ?`n`nIl demarrera automatiquement au demarrage de Windows, et sera relance seul en cas d'arret inattendu.")) { return }
        $r = Install-GdSWindowsService
        Set-GlobalStatus $r.Message (-not $r.Success)
        Refresh-Dashboard
    } 'Creation du service'
})

$BtnRemoveService.Add_Click({
    Invoke-Safe {
        if (-not (Test-GdSAdmin)) {
            throw "Il faut lancer GDS Jeux en tant qu'administrateur pour supprimer le service Windows."
        }
        if (-not (Show-Confirm "Supprimer le service Windows ? Le serveur ne demarrera plus automatiquement au boot (tu pourras toujours le demarrer manuellement avec le bouton Demarrer).")) { return }
        $r = Uninstall-GdSWindowsService
        Set-GlobalStatus $r.Message (-not $r.Success)
        Refresh-Dashboard
    } 'Suppression du service'
})

$BtnStart.Add_Click({
    Invoke-Safe {
        $r = Start-GdSServer
        if (-not $r.Success -and [string]$r.Message -like 'Executable introuvable*') {
            Show-Info "Ce serveur n'est pas encore installe : les fichiers du jeu ne sont pas dans son dossier.`n`nClique Mettre a jour dans le Tableau de bord pour l'installer, attends la fin, puis clique Demarrer."
        }
        Set-GlobalStatus $r.Message (-not $r.Success)
        if ($r.Success) { Start-PalOnlineWatch }
        Refresh-Dashboard
    } 'Demarrage'
})

# ---------------------------------------------------------------------------
# Detection "de retour en ligne" (annonce jeu + Discord une fois l'API du
# serveur prete a repondre, non-bloquant : pilote par le timer de rafraichissement)
# ---------------------------------------------------------------------------

$script:AwaitingOnline = $null

function Start-PalOnlineWatch {
    param([int]$TimeoutSeconds = 300)
    # Serveur capture au moment du redemarrage, pas relu au moment de la confirmation - meme
    # principe que Start-PalPendingAction (voir plus bas) : sans ca, changer d'onglet pendant
    # l'attente de confirmation faisait evaluer/annoncer le statut du serveur devenu actif
    # entre-temps, pas celui qu'on vient reellement de redemarrer.
    $script:AwaitingOnline = [PSCustomObject]@{
        Deadline   = (Get-Date).AddSeconds($TimeoutSeconds)
        ServerName = Get-GdSActiveServerName
    }
}

function Step-PalOnlineWatch {
    if (-not $script:AwaitingOnline) { return }
    if ((Get-Date) -gt $script:AwaitingOnline.Deadline) { $script:AwaitingOnline = $null; return }
    $sn = $script:AwaitingOnline.ServerName
    if (-not (Get-GdSServerStatusFor -ServerName $sn).Running) { return }
    # Generique par jeu (adapter.TestResponsive, meme principe que Wait-GdSServerOnlineAndAnnounce)
    # au lieu d'un appel direct a l'API REST Palworld - celle-ci echoue toujours sur un profil ARK,
    # ce qui empechait l'annonce "de retour en ligne" (jeu + Discord) de jamais se declencher.
    $resolved = Get-GdSConfigFor -ServerName $sn
    $adapter = Get-GdSGameAdapterForEntry -Entry $resolved.Entry
    if (-not (& $adapter.TestResponsive $resolved.Config)) { return }
    $online = Get-GdSOnlineAnnouncement -Cfg $resolved.Config
    Send-GdSAnnouncement -Kind Online -Message $online.Message -ImagePath $online.ImagePath -ServerName $sn
    Set-GlobalStatus "Le serveur '$sn' est de retour en ligne."
    $script:AwaitingOnline = $null
}

# ---------------------------------------------------------------------------
# Arret / redemarrage programme, avec annonces (jeu + Discord) a intervalles
# ---------------------------------------------------------------------------

$script:PendingAction = $null

function Update-PendingActionUI {
    if (-not $script:PendingAction) {
        # Un arret en cours en arriere-plan (Start-SingleStopJob) garde son message de progression.
        if ($script:SingleStopJob) { return }
        $PendingActionText.Text = (Get-GdST 'Aucun arret/redemarrage programme.')
        $BtnCancelPendingAction.IsEnabled = $false
        return
    }
    $noun = Get-GdSActionNoun $script:PendingAction.Action
    $remaining = $script:PendingAction.TargetTime - (Get-Date)
    $remSec = [math]::Max(0, [int][math]::Ceiling($remaining.TotalSeconds))
    $mm = [math]::Floor($remSec / 60)
    $ss = $remSec % 60
    # Nom du serveur affiche explicitement : l'action reste liee au serveur ou elle a ete
    # programmee (voir Start-PalPendingAction/Step-PalPendingAction), qui peut differer du
    # serveur actuellement affiche si l'utilisateur a change d'onglet entre-temps.
    $PendingActionText.Text = Get-GdST ("$noun de '$($script:PendingAction.ServerName)' programme dans {0:00}:{1:00}..." -f $mm, $ss)
    $BtnCancelPendingAction.IsEnabled = $true
}

function Start-PalPendingAction {
    param([Parameter(Mandatory)][ValidateSet('Stop','Restart')][string]$Action, [Parameter(Mandatory)][int]$DelayMinutes)
    if ($script:PendingAction) { throw "Une action est deja programmee. Annule-la d'abord." }

    $verb = Get-GdSActionVerb $Action
    if ($DelayMinutes -le 0) {
        Send-GdSAnnouncement -Kind Restart -Message "Le serveur va $verb immediatement."
    } else {
        $unit = if ($DelayMinutes -gt 1) { 'minutes' } else { 'minute' }
        Send-GdSAnnouncement -Kind Restart -Message "Le serveur va $verb dans $DelayMinutes $unit."
    }
    $script:PendingAction = [PSCustomObject]@{
        Action       = $Action
        # Serveur capture AU MOMENT de la programmation, pas relu au moment de l'execution -
        # sans ca, changer d'onglet pendant le compte a rebours (rien ne l'empechait) faisait
        # arreter/redemarrer le serveur devenu actif entre-temps, pas celui vise a l'origine.
        ServerName   = Get-GdSActiveServerName
        TargetTime   = (Get-Date).AddMinutes($DelayMinutes)
        Executing    = $false
    }
    Update-PendingActionUI
}

function Cancel-PalPendingAction {
    if (-not $script:PendingAction) { return }
    # Phrase entiere (et non "$noun programme annule.") pour qu'elle se traduise telle quelle.
    $cancelMsg = if ($script:PendingAction.Action -eq 'Restart') { 'Redemarrage programme annule.' } else { 'Arret programme annule.' }
    $script:PendingAction = $null
    Update-PendingActionUI
    Send-GdSAnnouncement -Kind Restart -Message $cancelMsg
    Set-GlobalStatus $cancelMsg
}

function Step-PalPendingAction {
    <# Appelee a chaque tick du timer : envoie les rappels programmes et execute
       l'action au moment T. #>
    if (-not $script:PendingAction -or $script:PendingAction.Executing) { return }

    $remaining = $script:PendingAction.TargetTime - (Get-Date)
    $remSec = [int][math]::Ceiling($remaining.TotalSeconds)
    $noun = Get-GdSActionNoun $script:PendingAction.Action

    Update-PendingActionUI

    if ($remSec -gt 0) { return }

    $script:PendingAction.Executing = $true
    $sn = $script:PendingAction.ServerName
    # ATTENTION : jamais de variable locale nommee $action ici - Invoke-Safe a un PARAMETRE $action (le bloc a
    # executer) et le bloc ci-dessous, execute dans sa portee, lirait ce parametre a la place de la variable.
    $pendingKind = $script:PendingAction.Action
    # Annonce "en cours", arret gracieux (15 a 65 s pour ARK : sauvegarde du monde puis sortie) et
    # eventuelle relance tournent dans un Job (Invoke-GdSSingleStopRestart) : executes ici, sur le thread de
    # la fenetre, ils la figeaient pendant tout ce temps. -ServerName/$sn = serveur CAPTURE a la
    # programmation (voir Start-PalPendingAction), jamais "le serveur actif" a l'echeance - qui a pu changer
    # si l'utilisateur a clique sur un autre onglet pendant le compte a rebours. Le suivi (barre animee +
    # secondes ecoulees + resultat) est assure par Step-SingleStopJob a chaque tick du minuteur.
    Invoke-Safe { Start-SingleStopJob -ServerName $sn -Action $pendingKind } "$noun programme"
    $script:PendingAction = $null
    Update-PendingActionUI
}

$script:SingleStopJob = $null
$script:SingleStopInfo = $null

function Start-SingleStopJob {
    <# Lance l'arret/redemarrage d'UN serveur en arriere-plan et affiche tout de suite la progression. #>
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][ValidateSet('Stop', 'Restart')][string]$Action
    )
    $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
    $script:SingleStopInfo = [PSCustomObject]@{
        ServerName = $ServerName
        Action     = $Action
        Noun       = (Get-GdSActionNoun $Action)
        StartedAt  = Get-Date
    }
    $script:SingleStopJob = Start-Job -ScriptBlock {
        param($ModulePath, $Name, $Act)
        Import-Module $ModulePath -Force -WarningAction SilentlyContinue -DisableNameChecking
        Invoke-GdSSingleStopRestart -ServerName $Name -Action $Act
    } -ArgumentList $modulePath, $ServerName, $Action
    Show-SingleStopProgress
}

function Show-SingleStopProgress {
    $info = $script:SingleStopInfo
    if (-not $script:SingleStopJob -or -not $info) { return }
    $elapsed = [int]((Get-Date) - $info.StartedAt).TotalSeconds
    $what = if ($info.Action -eq 'Restart') { 'redemarrage' } else { 'arret' }
    $PendingActionText.Text = (Get-GdST "$($info.Noun) de '$($info.ServerName)' en cours : $elapsed s ecoulees (sauvegarde du monde puis $what - souvent 15 a 60 s). GdS reste utilisable.")
    $PendingActionProgress.IsIndeterminate = $true
    $PendingActionProgress.Visibility = 'Visible'
    $BtnCancelPendingAction.IsEnabled = $false
}

function Step-SingleStopJob {
    <# Appelee a chaque tick du minuteur : met a jour la progression, puis relit le resultat du Job une fois
       termine (statut, annonce "de retour en ligne" apres un redemarrage, rafraichissement). #>
    if (-not $script:SingleStopJob) { return }
    if ($script:SingleStopJob.State -notin @('Completed', 'Failed', 'Stopped')) {
        Show-SingleStopProgress
        return
    }
    $info = $script:SingleStopInfo
    $job = $script:SingleStopJob
    $script:SingleStopJob = $null
    $script:SingleStopInfo = $null
    $PendingActionProgress.Visibility = 'Collapsed'
    try {
        $r = @(Receive-Job -Job $job -ErrorAction Stop | Where-Object { $_.PSObject.Properties['Success'] } | Select-Object -Last 1)
        if ($r.Count -eq 0) {
            $reason = if ($job.ChildJobs.Count -gt 0 -and $job.ChildJobs[0].JobStateInfo.Reason) { $job.ChildJobs[0].JobStateInfo.Reason.Message } else { 'aucun resultat renvoye' }
            Set-GlobalStatus "$($info.Noun) de '$($info.ServerName)' : echec ($reason)." $true
        } else {
            Set-GlobalStatus $r[0].Message (-not $r[0].Success)
            # L'annonce "de retour en ligne" ne suit que le serveur ACTIF affiche - ne la declenche que si c'est
            # toujours celui qu'on vient de redemarrer, sinon elle guetterait le mauvais serveur.
            if ($r[0].Success -and $info.Action -eq 'Restart' -and (Get-GdSActiveServerName) -eq $info.ServerName) { Start-PalOnlineWatch }
        }
    } catch {
        Set-GlobalStatus "Erreur $($info.Noun.ToLower()) de '$($info.ServerName)' : $($_.Exception.Message)" $true
    }
    Remove-Job -Job $job -Force
    Update-PendingActionUI
    Update-ServerTabsStatus
    Refresh-Dashboard
}

# Simple tableau (pas de List generique : @($liste) y leve "Les types des arguments ne correspondent pas" en PS 5.1).
$script:AnnounceJobs = @()

function Start-BackgroundAnnouncements {
    <# Annonce (jeu + Discord) sur plusieurs serveurs SANS bloquer la fenetre - voir Send-GdSAnnouncementToServers. #>
    param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][string]$Message)
    $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
    $job = Start-Job -ScriptBlock {
        param($ModulePath, $Names, $Message)
        Import-Module $ModulePath -Force -WarningAction SilentlyContinue -DisableNameChecking
        Send-GdSAnnouncementToServers -Names $Names -Message $Message -Kind Restart
    } -ArgumentList $modulePath, $Names, $Message
    $script:AnnounceJobs += $job
}

function Step-BackgroundAnnouncements {
    <# Libere les Jobs d'annonce termines ; signale (sans bloquer) les serveurs qui n'ont pas recu l'annonce. #>
    $remaining = @()
    foreach ($job in $script:AnnounceJobs) {
        if ($job.State -notin @('Completed', 'Failed', 'Stopped')) { $remaining += $job; continue }
        $failed = @()
        try { $failed = @(Receive-Job -Job $job -ErrorAction Stop | Where-Object { $_.PSObject.Properties['Success'] -and -not $_.Success }) } catch { $null = $_ }
        if ($failed.Count -gt 0) {
            Set-GlobalStatus "Annonce non recue par : $(($failed | ForEach-Object { $_.ServerName }) -join ', ')." $true
        }
        Remove-Job -Job $job -Force
    }
    $script:AnnounceJobs = $remaining
}

# ---------------------------------------------------------------------------
# Arret/redemarrage groupe par jeu, memes "regles normales" que l'action individuelle
# equivalente (preavis, annonce jeu+Discord PAR serveur, arret gracieux via l'API/RCON du jeu
# avant de forcer) - juste appliquee a PLUSIEURS serveurs a la fois plutot qu'au seul serveur
# actif. Un dictionnaire (ServerName -> echeance+action) plutot qu'un seul $script:PendingAction :
# chaque serveur du groupe a sa propre echeance/execution independante, sans jamais passer par
# ActiveServer (meme principe que les fonctions "For" de GdSJeuxCore.psm1 utilisees ici).
# ---------------------------------------------------------------------------

$script:BulkPendingStops = @{}

function Update-BulkPendingStopsUI {
    if ($script:BulkPendingStops.Count -eq 0) { return }
    $now = Get-Date
    $lines = foreach ($name in $script:BulkPendingStops.Keys) {
        $entry = $script:BulkPendingStops[$name]
        $remaining = $entry.TargetTime - $now
        $remSec = [math]::Max(0, [int][math]::Ceiling($remaining.TotalSeconds))
        $verb = if ($entry.Action -eq 'Restart') { 'redemarrage' } else { 'arret' }
        "{0} [{1}] ({2:00}:{3:00})" -f $name, $verb, [math]::Floor($remSec / 60), ($remSec % 60)
    }
    $BulkActionsStatusText.Text = "Programme: " + ($lines -join ', ')
}

function Step-BulkPendingStops {
    <# Appelee a chaque tick du timer (meme principe que Step-PalPendingAction) : execute
       l'arret (ou l'arret puis redemarrage, selon .Action) de chaque serveur du groupe dont
       l'echeance est atteinte. #>
    if ($script:BulkPendingStops.Count -eq 0) { return }
    Update-BulkPendingStopsUI
    $now = Get-Date
    $due = @($script:BulkPendingStops.Keys | Where-Object { $script:BulkPendingStops[$_].TargetTime -le $now })
    if ($due.Count -eq 0) { return }
    # Un seul Job groupe a la fois (meme variable que "Demarrer tout") : on attend qu'il se libere.
    if ($script:BulkStartJob -and $script:BulkStartJob.State -notin @('Completed', 'Failed', 'Stopped')) { return }

    # Arrets gracieux en parallele puis redemarrage en deux vagues + confirmation, dans un Job
    # (voir Invoke-GdSBulkStopRestart) - avant, chaque arret tournait ici sur le thread de la
    # fenetre, un par un : GdS restait fige plusieurs minutes, puis tout redemarrait d'un coup.
    $game = $script:BulkPendingStops[$due[0]].Game
    $sameGame = @($due | Where-Object { $script:BulkPendingStops[$_].Game -eq $game })
    $stopNames = @($sameGame | Where-Object { $script:BulkPendingStops[$_].Action -ne 'Restart' })
    $restartNames = @($sameGame | Where-Object { $script:BulkPendingStops[$_].Action -eq 'Restart' })
    foreach ($name in $sameGame) { $script:BulkPendingStops.Remove($name) }
    Invoke-Safe {
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $script:BulkStartTotal = $restartNames.Count
        $script:BulkStopTotal = $sameGame.Count
        $script:BulkStartGame = $game
        $script:BulkStartJob = Start-Job -ScriptBlock {
            param($ModulePath, $Game, $StopNames, $RestartNames)
            Import-Module $ModulePath -Force -DisableNameChecking
            Invoke-GdSBulkStopRestart -Game $Game -StopNames $StopNames -RestartNames $RestartNames
        } -ArgumentList $modulePath, $game, $stopNames, $restartNames
        $verb = if ($restartNames.Count -gt 0) { 'Redemarrage' } else { 'Arret' }
        $script:BulkStartedAt = Get-Date
        Set-BulkProgress -Visible $true
        $BulkActionsStatusText.Text = (Get-GdST "$verb groupe : arret de $($sameGame.Count) serveur(s) en cours...")
        Set-GlobalStatus "$verb groupe ($game) en arriere-plan : arret de $($sameGame.Count) serveur(s)."
    } 'Action programmee groupe'
    if ($script:BulkPendingStops.Count -gt 0) { Update-BulkPendingStopsUI }
}

function Refresh-ScheduledRestartUI {
    $cfg = Get-GdSConfig
    $ScheduledRestartEnabledCheck.IsChecked = [bool]$cfg.ScheduledRestart.Enabled
    $ScheduledRestartTimeText.Text = $cfg.ScheduledRestart.TimeOfDay
    $updateBeforeRestart = $true
    if ($cfg.ScheduledRestart.PSObject.Properties.Name -contains 'UpdateBeforeRestart') {
        $updateBeforeRestart = [bool]$cfg.ScheduledRestart.UpdateBeforeRestart
    }
    $ScheduledRestartUpdateCheck.IsChecked = $updateBeforeRestart
    $state = Get-GdSScheduledRestartTaskState
    $ScheduledRestartStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$($state.State))))
}

$BtnSaveScheduledRestart.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$ScheduledRestartEnabledCheck.IsChecked
        $time = $ScheduledRestartTimeText.Text.Trim()
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($time, 'HH:mm', $null, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            throw "Heure invalide '$time'. Format attendu: HH:mm (ex. 05:00)."
        }

        $cfg = Get-GdSConfig
        $cfg.ScheduledRestart.Enabled = $enabled
        $cfg.ScheduledRestart.TimeOfDay = $time
        if ($cfg.ScheduledRestart.PSObject.Properties.Name -notcontains 'UpdateBeforeRestart') {
            $cfg.ScheduledRestart | Add-Member -MemberType NoteProperty -Name 'UpdateBeforeRestart' -Value $true
        }
        $cfg.ScheduledRestart.UpdateBeforeRestart = [bool]$ScheduledRestartUpdateCheck.IsChecked
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-GdSScheduledRestartTask -TimeOfDay $time -WarningMinutes $cfg.Announcements.ShutdownWarningMinutes
            Set-GlobalStatus "Redemarrage quotidien programme a $time (preavis $($cfg.Announcements.ShutdownWarningMinutes) min)."
        } else {
            Unregister-GdSScheduledRestartTask
            Set-GlobalStatus 'Redemarrage quotidien automatique desactive.'
        }
        Clear-GdSScheduledTasksCache
        Refresh-ScheduledRestartUI
    } 'Redemarrage quotidien'
})

function Get-PalShutdownDelayMinutes {
    $n = 5
    if (-not [int]::TryParse($ShutdownDelayMinutesText.Text, [ref]$n)) { $n = 5 }
    return [math]::Max(0, $n)
}

$BtnStop.Add_Click({
    if ($script:SingleStopJob) { Show-Info "Un arret/redemarrage est deja en cours sur '$($script:SingleStopInfo.ServerName)' : attends qu'il se termine."; return }
    if ($script:PendingAction) { Show-Info "Une action est deja programmee ($($script:PendingAction.Action)). Annule-la d'abord si tu veux la remplacer."; return }
    $delay = Get-PalShutdownDelayMinutes
    $msg = if ($delay -le 0) { "Arreter le serveur immediatement ?" } else { "Programmer l'arret du serveur dans $delay minute(s) ? Les joueurs seront prevenus dans le jeu et sur Discord." }
    if (-not (Show-Confirm $msg)) { return }
    Invoke-Safe { Start-PalPendingAction -Action Stop -DelayMinutes $delay } 'Programmation arret'
})

$BtnRestart.Add_Click({
    if ($script:SingleStopJob) { Show-Info "Un arret/redemarrage est deja en cours sur '$($script:SingleStopInfo.ServerName)' : attends qu'il se termine."; return }
    if ($script:PendingAction) { Show-Info "Une action est deja programmee ($($script:PendingAction.Action)). Annule-la d'abord si tu veux la remplacer."; return }
    $delay = Get-PalShutdownDelayMinutes
    $msg = if ($delay -le 0) { "Redemarrer le serveur immediatement ?" } else { "Programmer le redemarrage du serveur dans $delay minute(s) ? Les joueurs seront prevenus dans le jeu et sur Discord." }
    if (-not (Show-Confirm $msg)) { return }
    Invoke-Safe { Start-PalPendingAction -Action Restart -DelayMinutes $delay } 'Programmation redemarrage'
})

$BtnCancelPendingAction.Add_Click({ Invoke-Safe { Cancel-PalPendingAction } 'Annulation action programmee' })

$BtnRefreshStatus.Add_Click({ Invoke-Safe { Refresh-Dashboard; Set-GlobalStatus 'Statut actualise.' } 'Statut' })

# ---------------------------------------------------------------------------
# Actions groupees par jeu (Demarrer/Arreter/Mettre a jour tout) - utilisent les variantes
# "For"/"AllServersOfGame" de GdSJeuxCore.psm1, qui ne touchent JAMAIS ActiveServer ni un
# serveur d'un autre jeu (perimetre fige par Get-GdSActiveGameName au moment du clic). Chaque
# bouton confirme d'abord la liste exacte des serveurs vises, pour ne jamais lancer une action
# groupee sur un perimetre plus large que ce que l'utilisateur croit avoir clique.
# ---------------------------------------------------------------------------

$BtnBulkStart.Add_Click({
    Invoke-Safe {
        $game = Get-GdSActiveGameName
        $names = @(Get-GdSServerNamesForGame -Game $game)
        if ($names.Count -eq 0) { Show-Info "Aucun serveur $game a demarrer."; return }
        if ($script:BulkStartJob -and $script:BulkStartJob.State -notin @('Completed', 'Failed', 'Stopped')) {
            Show-Info 'Un demarrage groupe est deja en cours.'
            return
        }
        $selected = @(Show-GdSServerPickerDialog -Title "Demarrer - $game" -IntroText "Coche les serveurs $game a demarrer (tous coches par defaut)." -Names $names -ConfirmLabel 'Demarrer')
        if ($selected.Count -eq 0) { return }
        $waveNote = if ($selected.Count -gt 5) { "Les 5 premiers demarrent tout de suite, les $($selected.Count - 5) autres des que ces 5 premiers repondent (5 min max)." } else { 'Ils demarrent tout de suite.' }
        if (-not (Show-Confirm "Demarrer ces $($selected.Count) serveur(s) $game maintenant ?`n`n$waveNote Ensuite GdS verifie pendant 10 min max qu'ils repondent (sans rien bloquer).`n`n$($selected -join "`n")")) { return }
        # Demarrage en deux vagues + confirmation (voir Start-GdSAllServersOfGame) : jusqu'a ~15 min,
        # donc dans un Job pour ne pas geler la fenetre - resultat relu par le minuteur (BulkStartJob).
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $script:BulkStartTotal = $selected.Count
        $script:BulkStopTotal = 0
        $script:BulkStartGame = $game
        $script:BulkStartJob = Start-Job -ScriptBlock {
            param($ModulePath, $Game, $Names)
            Import-Module $ModulePath -Force -DisableNameChecking
            Start-GdSAllServersOfGame -Game $Game -ServerNames $Names -AnnounceOnline
        } -ArgumentList $modulePath, $game, $selected
        $script:BulkStartedAt = Get-Date
        Set-BulkProgress -Visible $true
        $BulkActionsStatusText.Text = (Get-GdST "Demarrage de $($selected.Count) serveur(s) en cours...")
        Set-GlobalStatus "Demarrage groupe ($game) lance en arriere-plan (5 serveurs, puis les autres des que les 5 premiers repondent, 5 min max)."
    } 'Demarrage groupe'
})

$BtnBulkStop.Add_Click({
    Invoke-Safe {
        $game = Get-GdSActiveGameName
        $names = @(Get-GdSServerNamesForGame -Game $game)
        if ($names.Count -eq 0) { Show-Info "Aucun serveur $game a arreter."; return }

        # Memes "regles normales" que le bouton "Arreter" individuel : meme champ de preavis,
        # meme annonce prealable jeu+Discord, meme arret gracieux (API/RCON avant force) - voir
        # Step-BulkPendingStops. Un serveur deja programme (individuellement via $script:PendingAction
        # s'il est l'actif, ou deja dans $script:BulkPendingStops) n'est jamais reprogramme par-dessus.
        $activeName = Get-GdSActiveServerName
        $alreadyPending = @($names | Where-Object {
            $script:BulkPendingStops.ContainsKey($_) -or ($_ -eq $activeName -and $script:PendingAction)
        })
        $toSchedule = @($names | Where-Object { $_ -notin $alreadyPending })
        if ($toSchedule.Count -eq 0) { Show-Info "Tous les serveurs $game ont deja un arret programme."; return }

        $pickerIntro = "Coche les serveurs $game a arreter (tous coches par defaut)."
        if ($alreadyPending.Count -gt 0) { $pickerIntro += " $($alreadyPending.Count) serveur(s) deja programme(s) ne sont pas proposes ici." }
        $toSchedule = @(Show-GdSServerPickerDialog -Title "Arreter - $game" -IntroText $pickerIntro -Names $toSchedule -ConfirmLabel 'Arreter')
        if ($toSchedule.Count -eq 0) { return }

        $delay = Get-PalShutdownDelayMinutes
        $confirmMsg = if ($delay -le 0) {
            "Arreter ces $($toSchedule.Count) serveur(s) $game immediatement (avec preavis aux joueurs) ?`n`n$($toSchedule -join "`n")"
        } else {
            "Programmer l'arret de ces $($toSchedule.Count) serveur(s) $game dans $delay minute(s) ? Les joueurs de CHAQUE serveur seront prevenus dans le jeu et sur Discord.`n`n$($toSchedule -join "`n")"
        }
        if (-not (Show-Confirm $confirmMsg)) { return }

        $target = (Get-Date).AddMinutes($delay)
        $verbMsg = if ($delay -le 0) { "Le serveur va s'arreter immediatement." } else { "Le serveur va s'arreter dans $delay minute(s)." }
        foreach ($name in $toSchedule) {
            $script:BulkPendingStops[$name] = [PSCustomObject]@{ TargetTime = $target; Game = $game; Action = 'Stop' }
        }
        # Annonces (RCON + Discord par serveur) en arriere-plan : envoyees ici une par une, elles gelaient la fenetre au clic.
        Start-BackgroundAnnouncements -Names $toSchedule -Message $verbMsg
        $skipNote = if ($alreadyPending.Count -gt 0) { " ($($alreadyPending.Count) deja programme(s) ignore(s))" } else { '' }
        Set-GlobalStatus "Arret groupe ($game) programme pour $($toSchedule.Count) serveur(s) dans $delay minute(s)$skipNote."
        Update-BulkPendingStopsUI
    } 'Arret groupe'
})

$BtnBulkRestart.Add_Click({
    Invoke-Safe {
        # Meme mecanisme que BtnBulkStop (preavis, annonce, arret gracieux) mais enchaine sur un
        # redemarrage une fois l'arret reussi - voir Step-BulkPendingStops (.Action = 'Restart').
        $game = Get-GdSActiveGameName
        $names = @(Get-GdSServerNamesForGame -Game $game)
        if ($names.Count -eq 0) { Show-Info "Aucun serveur $game a redemarrer."; return }

        $activeName = Get-GdSActiveServerName
        $alreadyPending = @($names | Where-Object {
            $script:BulkPendingStops.ContainsKey($_) -or ($_ -eq $activeName -and $script:PendingAction)
        })
        $toSchedule = @($names | Where-Object { $_ -notin $alreadyPending })
        if ($toSchedule.Count -eq 0) { Show-Info "Tous les serveurs $game ont deja une action programmee."; return }

        $pickerIntro = "Coche les serveurs $game a redemarrer (tous coches par defaut)."
        if ($alreadyPending.Count -gt 0) { $pickerIntro += " $($alreadyPending.Count) serveur(s) deja programme(s) ne sont pas proposes ici." }
        $toSchedule = @(Show-GdSServerPickerDialog -Title "Redemarrer - $game" -IntroText $pickerIntro -Names $toSchedule -ConfirmLabel 'Redemarrer')
        if ($toSchedule.Count -eq 0) { return }

        $delay = Get-PalShutdownDelayMinutes
        $confirmMsg = if ($delay -le 0) {
            "Redemarrer ces $($toSchedule.Count) serveur(s) $game immediatement (avec preavis aux joueurs) ?`n`n$($toSchedule -join "`n")"
        } else {
            "Programmer le redemarrage de ces $($toSchedule.Count) serveur(s) $game dans $delay minute(s) ? Les joueurs de CHAQUE serveur seront prevenus dans le jeu et sur Discord.`n`n$($toSchedule -join "`n")"
        }
        if (-not (Show-Confirm $confirmMsg)) { return }

        $target = (Get-Date).AddMinutes($delay)
        $verbMsg = if ($delay -le 0) { "Le serveur va redemarrer immediatement." } else { "Le serveur va redemarrer dans $delay minute(s)." }
        foreach ($name in $toSchedule) {
            $script:BulkPendingStops[$name] = [PSCustomObject]@{ TargetTime = $target; Game = $game; Action = 'Restart' }
        }
        Start-BackgroundAnnouncements -Names $toSchedule -Message $verbMsg
        $skipNote = if ($alreadyPending.Count -gt 0) { " ($($alreadyPending.Count) deja programme(s) ignore(s))" } else { '' }
        Set-GlobalStatus "Redemarrage groupe ($game) programme pour $($toSchedule.Count) serveur(s) dans $delay minute(s)$skipNote."
        Update-BulkPendingStopsUI
    } 'Redemarrage groupe'
})

$BtnBulkUpdate.Add_Click({
    Invoke-Safe {
        $game = Get-GdSActiveGameName
        $names = @(Get-GdSServerNamesForGame -Game $game)
        if ($names.Count -eq 0) { Show-Info "Aucun serveur $game a mettre a jour."; return }
        if ($script:BulkUpdateJob -and $script:BulkUpdateJob.State -notin @('Completed', 'Failed', 'Stopped')) {
            Show-Info 'Une mise a jour groupee est deja en cours.'
            return
        }
        # Statut affiche dans le picker (en marche = a arreter d'abord) - le Tag renvoye reste le
        # vrai nom, jamais ce libelle decore (voir Show-GdSServerPickerDialog).
        $updateLabels = @{}
        foreach ($n in $names) {
            $updateLabels[$n] = if ((Get-GdSServerStatusFor -ServerName $n).Running) { "$n  - en marche (a arreter d'abord)" } else { $n }
        }
        $selected = @(Show-GdSServerPickerDialog -Title "Mettre a jour - $game" -IntroText "Coche les serveurs $game a mettre a jour (tous coches par defaut)." -Names $names -Labels $updateLabels -ConfirmLabel 'Mettre a jour')
        if ($selected.Count -eq 0) { return }
        $running = @($selected | Where-Object { (Get-GdSServerStatusFor -ServerName $_).Running })
        if ($running.Count -gt 0) {
            Show-Info "Arrete d'abord ces serveurs $game avant la mise a jour groupee:`n$($running -join "`n")"
            return
        }
        $addonNote = switch ($game) {
            'ArkAscended' { "`n`nL'API (AsaApi) de chaque serveur ou elle est installee sera aussi verifiee/mise a jour." }
            'Palworld'    { "`n`nPalDefender sera aussi verifie/mis a jour la ou il est installe." }
            'Rust'        { "`n`nOxide sera aussi verifie/mis a jour la ou il est installe." }
            default       { '' }
        }
        if ($game -eq 'ArkAscended') { $addonNote += Get-GdSAsaApiPreUpdateWarning -ServerNames $selected }
        if (-not (Show-Confirm "Mettre a jour ces $($selected.Count) serveur(s) $game maintenant ?$addonNote`n`nA la fin, la version installee de chaque serveur est comparee a la derniere version publiee sur Steam.`n`n$($selected -join "`n")")) { return }
        # Complement + SteamCMD + verification finale : plusieurs minutes -> Job, resultat relu par
        # le minuteur (BulkUpdateJob) et affiche serveur par serveur.
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $script:BulkUpdateGame = $game
        $script:BulkUpdateStartedAt = Get-Date
        $script:BulkUpdateJob = Start-Job -ScriptBlock {
            param($ModulePath, $Game, $Names)
            Import-Module $ModulePath -Force -DisableNameChecking
            $global:ProgressPreference = 'SilentlyContinue'
            Update-GdSAllServersOfGameFull -Game $Game -ServerNames $Names
        } -ArgumentList $modulePath, $game, $selected
        $BtnBulkUpdate.IsEnabled = $false
        Set-BulkProgress -Visible $true
        $BulkActionsStatusText.Text = (Get-GdST 'Mise a jour groupee en cours...')
        Set-GlobalStatus "Mise a jour groupee ($game) lancee en arriere-plan (complement + jeu + verification)."
    } 'Mise a jour groupee'
})
$BtnRefreshLog.Add_Click({ Invoke-Safe { $script:LastLogLength = -1; Refresh-LogViewer } 'Journal' })

$BtnRefreshChat.Add_Click({ Invoke-Safe { $script:LastChatSignature = $null; Refresh-ChatUI -TailLines 3000 } 'Chat' })

$BtnChatSend.Add_Click({
    Invoke-Safe {
        $msg = $ChatSendText.Text
        if ([string]::IsNullOrWhiteSpace($msg)) { return }
        # Generique par jeu (adapter.SendIngameMessage) au lieu d'un appel direct a l'API REST
        # Palworld - celle-ci n'existe pas pour ARK, ce bouton ne faisait donc rien d'utile
        # (voire plantait) sur un profil ARK avant l'ajout du chat ARK aujourd'hui.
        Send-GdSIngameAnnounce -Message $msg -Raw
        $ChatSendText.Text = ''
        Set-GlobalStatus 'Message envoye aux joueurs.'
    } 'Envoi message chat'
})

$BtnBroadcastQuick.Add_Click({
    Invoke-Safe {
        # Generique par jeu (meme correctif que BtnChatSend) au lieu d'un appel direct a l'API
        # REST Palworld, qui n'existe pas pour ARK.
        Send-GdSIngameAnnounce -Message $QuickMessageBox.Text -Raw
        Set-GlobalStatus 'Annonce envoyee.'
    } 'Annonce'
})

$BtnSaveWorldQuick.Add_Click({
    Invoke-Safe {
        Invoke-PalApi -Method POST -Endpoint 'save' | Out-Null
        Set-GlobalStatus 'Sauvegarde monde demandee au serveur.'
    } 'Sauvegarde monde'
})

# ===========================================================================
# Sauvegardes
# ===========================================================================

function Refresh-BackupsUI {
    param([switch]$Force)
    $backups = @(Get-GdSBackups -Force:$Force)
    $display = $backups | ForEach-Object {
        [PSCustomObject]@{
            Timestamp  = $_.Timestamp.ToString('yyyy-MM-dd HH:mm:ss')
            Trigger    = $_.Trigger
            Compressed = if ($_.Path -like '*.7z') { 'Oui' } else { 'Non' }
            SizeMB     = $_.SizeMB
            Path       = $_.Path
        }
    }
    $BackupsGrid.ItemsSource = @($display)
    $totalMB = [math]::Round((($backups | Measure-Object SizeMB -Sum).Sum), 1)
    $freeText = ''
    $cfg = Get-GdSConfig
    if ($cfg.BackupDir) {
        $free = Get-GdSBackupDriveFreeBytes -Path $cfg.BackupDir
        if ($null -ne $free) { $freeText = " - Espace libre: $([math]::Round($free/1GB,1)) Go" }
    }
    # Un BackupDir vide ou introuvable renvoie silencieusement 0 sauvegarde (Get-GdSBackupEntryPaths)
    # - sans ce message explicite, ca se lit comme "aucune sauvegarde n'existe" alors que c'est
    # souvent juste que ce profil (ex: un serveur existant ajoute a GdSJeux) n'a pas encore ce champ
    # renseigne dans l'onglet Parametres (aucune convention fixe de chemin - le vrai serveur
    # Palworld de production utilise par exemple un dossier sur un lecteur E: distinct de son
    # dossier d'installation, impossible a deviner automatiquement).
    if (-not $cfg.BackupDir) {
        $BackupsSummaryText.Text = (Get-GdST "Aucun dossier de sauvegardes configure pour ce profil - renseigne-le dans l'onglet Parametres (champ 'Dossier de sauvegardes') pour voir les sauvegardes existantes.")
    } elseif (-not (Test-Path -LiteralPath $cfg.BackupDir)) {
        $BackupsSummaryText.Text = (Get-GdST "Dossier de sauvegardes introuvable: $($cfg.BackupDir) - verifie qu'il existe et que le lecteur est accessible.")
    } else {
        $BackupsSummaryText.Text = "$($backups.Count) sauvegarde(s) - $totalMB Mo au total$freeText"
    }

    $taskState = Get-GdSAutoBackupTaskState
    $AutoBackupTaskStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$($taskState.State))))
}

function Refresh-AutoBackupFields {
    $cfg = Get-GdSConfig
    $AutoBackupEnabledCheck.IsChecked = [bool]$cfg.AutoBackup.Enabled
    $AutoBackupIntervalText.Text = [string]$cfg.AutoBackup.IntervalMinutes
    $AutoBackupRetentionText.Text = [string]$cfg.AutoBackup.RetentionDays
    $Compress7ZipEnabledCheck.IsChecked = [bool]$cfg.Backup7Zip.Enabled
    $SevenZipPathText.Text = $cfg.Backup7Zip.SevenZipPath

    $summaryEnabled = $true
    if ($cfg.AutoBackup.PSObject.Properties.Name -contains 'DailySummaryEnabled') {
        $summaryEnabled = [bool]$cfg.AutoBackup.DailySummaryEnabled
    }
    $summaryTime = if ($cfg.AutoBackup.PSObject.Properties.Name -contains 'DailySummaryTime') { $cfg.AutoBackup.DailySummaryTime } else { '08:00' }
    $BackupSummaryEnabledCheck.IsChecked = $summaryEnabled
    $BackupSummaryTimeText.Text = $summaryTime
    $summaryState = Get-GdSBackupSummaryTaskState
    $BackupSummaryTaskStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$($summaryState.State))))
}

$BtnBackupNow.Add_Click({
    Invoke-Safe {
        Set-GlobalStatus 'Sauvegarde en cours...'
        $r = New-GdSBackup -Trigger Manual
        if ($r.Success) { Set-GlobalStatus "Sauvegarde creee: $($r.Path)" }
        else { Set-GlobalStatus "Sauvegarde creee avec erreurs: $($r.Errors -join '; ')" $true }
        Refresh-BackupsUI -Force
    } 'Sauvegarde manuelle'
})

function Complete-Restore([string]$Path, [switch]$Force) {
    Set-GlobalStatus 'Restauration en cours...'
    $r = Restore-GdSBackup -BackupPath $Path -StopServerIfRunning -Force:$Force
    Set-GlobalStatus "Restauration terminee. Sauvegarde de securite: $($r.SafetyBackupPath)"
    Show-Info "Restauration terminee.`nSauvegarde de securite (etat avant restauration): $($r.SafetyBackupPath)`n`nPense a redemarrer le serveur."
    Refresh-BackupsUI -Force
    Refresh-Dashboard
}

$BtnRestoreBackup.Add_Click({
    $sel = $BackupsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne une sauvegarde dans la liste.'; return }
    $msg = "Restaurer la sauvegarde du $($sel.Timestamp) ?`n`nLe serveur sera arrete si necessaire.`nUne sauvegarde de securite de l'etat actuel sera creee automatiquement avant l'ecrasement."
    if (-not (Show-Confirm $msg)) { return }
    try {
        Complete-Restore -Path $sel.Path
    } catch {
        if ($_.Exception.Message -match 'potentiellement corrompue') {
            if (Show-Confirm "$($_.Exception.Message)`n`nForcer la restauration quand meme ?") {
                Invoke-Safe { Complete-Restore -Path $sel.Path -Force } 'Restauration forcee'
            } else {
                Set-GlobalStatus 'Restauration annulee (sauvegarde suspecte).' $true
            }
        } else {
            Set-GlobalStatus "Erreur (Restauration): $($_.Exception.Message)" $true
            Show-Info "Erreur (Restauration):`n$($_.Exception.Message)"
        }
    }
})

$BtnDeleteBackup.Add_Click({
    $sel = $BackupsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne une sauvegarde dans la liste.'; return }
    if (-not (Show-Confirm "Supprimer definitivement la sauvegarde du $($sel.Timestamp) ?")) { return }
    Invoke-Safe {
        Remove-GdSBackup -BackupPath $sel.Path
        Set-GlobalStatus 'Sauvegarde supprimee.'
        Refresh-BackupsUI -Force
    } 'Suppression backup'
})

$BtnClearArkCurrentSave.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $msg = "Vider la carte ARK active ?`n`n" +
        "Le serveur sera arrete si necessaire. GdS va d'abord creer une sauvegarde de securite, " +
        "puis supprimer le monde actif, les profils joueur et les tribus dans le dossier SavedArks de cette carte.`n`n" +
        "Les backups de l'onglet Sauvegardes ne seront pas supprimes; tu pourras restaurer une sauvegarde apres."
    if (-not (Show-Confirm $msg)) { return }
    Invoke-Safe {
        Set-GlobalStatus 'Vidage de la carte ARK en cours...'
        $r = Clear-GdSArkCurrentSave -StopServerIfRunning
        Set-GlobalStatus "Carte ARK videe. Sauvegarde de securite: $($r.SafetyBackupPath)"
        Show-Info "Carte ARK videe.`nFichiers supprimes: $(@($r.RemovedFiles).Count)`nSauvegarde de securite: $($r.SafetyBackupPath)`n`nTu peux restaurer un backup depuis cette liste, ou redemarrer le serveur pour generer une carte neuve."
        Refresh-BackupsUI -Force
        Refresh-Dashboard
    } 'Vidage carte ARK'
})

$BtnOpenBackupFolder.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $sel = $BackupsGrid.SelectedItem
        $target = if ($sel) { $sel.Path } else { $cfg.BackupDir }
        Start-Process explorer.exe $target
    } 'Ouverture dossier'
})

$BtnRefreshBackups.Add_Click({ Invoke-Safe { Refresh-BackupsUI -Force } 'Actualisation backups' })

$BtnVerifyBackups.Add_Click({
    $sel = $BackupsGrid.SelectedItem
    Invoke-Safe {
        if ($sel) {
            Set-GlobalStatus "Verification de la sauvegarde du $($sel.Timestamp)..."
            $r = Test-GdSBackupIntegrity -BackupPath $sel.Path -Deep
            if ($r.Valid) {
                Set-GlobalStatus 'Sauvegarde verifiee : aucune corruption.'
                Show-Info "Sauvegarde OK, aucune corruption detectee.`n$($sel.Path)"
            } else {
                Set-GlobalStatus 'Sauvegarde verifiee : corruption detectee.' $true
                Show-Info "PROBLEME DETECTE sur cette sauvegarde:`n$($sel.Path)`n`n$($r.Issues -join "`n")"
            }
        } else {
            if (-not (Show-Confirm "Aucune selection : verifier l'integrite de TOUTES les sauvegardes ? Cela peut prendre une minute ou deux.")) { return }
            Set-GlobalStatus 'Verification de toutes les sauvegardes en cours...'
            $results = @(Test-AllGdSBackups)
            $bad = @($results | Where-Object { -not $_.Valid })
            if ($bad.Count -eq 0) {
                Set-GlobalStatus "Verification terminee : $($results.Count) sauvegarde(s) OK, aucune corruption."
                Show-Info "Toutes les sauvegardes ($($results.Count)) sont valides. Aucune corruption detectee."
            } else {
                $logPath = Join-Path $PSScriptRoot "integrity_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
                ($bad | ForEach-Object { "$($_.Path)`r`n  " + (($_.Issues) -join "`r`n  ") }) -join "`r`n`r`n" |
                    Set-Content -LiteralPath $logPath -Encoding UTF8
                Set-GlobalStatus "$($bad.Count)/$($results.Count) sauvegarde(s) corrompue(s) detectee(s)." $true
                Show-Info "$($bad.Count) sauvegarde(s) corrompue(s) sur $($results.Count).`nDetail: $logPath"
                Start-Process notepad.exe $logPath
            }
        }
    } 'Verification integrite'
})

$BtnSaveAutoBackup.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $interval = [int]$AutoBackupIntervalText.Text
        $retention = [int]$AutoBackupRetentionText.Text
        if ($interval -lt 5) { throw "L'intervalle minimum est de 5 minutes." }
        if ($retention -lt 1) { throw "La retention minimum est de 1 jour." }

        $summaryTime = $BackupSummaryTimeText.Text.Trim()
        if ([bool]$BackupSummaryEnabledCheck.IsChecked) {
            try { [datetime]::ParseExact($summaryTime, 'HH:mm', $null) | Out-Null }
            catch { throw "Heure du resume quotidien invalide (format attendu HH:mm, ex: 08:00)." }
        }

        $cfg.AutoBackup.Enabled = [bool]$AutoBackupEnabledCheck.IsChecked
        $cfg.AutoBackup.IntervalMinutes = $interval
        $cfg.AutoBackup.RetentionDays = $retention
        if ($cfg.AutoBackup.PSObject.Properties.Name -notcontains 'DailySummaryEnabled') {
            $cfg.AutoBackup | Add-Member -MemberType NoteProperty -Name 'DailySummaryEnabled' -Value $true
        }
        if ($cfg.AutoBackup.PSObject.Properties.Name -notcontains 'DailySummaryTime') {
            $cfg.AutoBackup | Add-Member -MemberType NoteProperty -Name 'DailySummaryTime' -Value $summaryTime
        }
        $cfg.AutoBackup.DailySummaryEnabled = [bool]$BackupSummaryEnabledCheck.IsChecked
        $cfg.AutoBackup.DailySummaryTime = $summaryTime
        Save-GdSConfig -Config $cfg

        if ($cfg.AutoBackup.Enabled) {
            Register-GdSAutoBackupTask -IntervalMinutes $interval
            Set-GlobalStatus "Sauvegarde automatique activee (toutes les $interval min, retention $retention j)."
        } else {
            Unregister-GdSAutoBackupTask
            Set-GlobalStatus 'Sauvegarde automatique desactivee.'
        }

        if ($cfg.AutoBackup.DailySummaryEnabled) {
            Register-GdSBackupSummaryTask -TimeOfDay $summaryTime
        } else {
            Unregister-GdSBackupSummaryTask
        }

        Clear-GdSScheduledTasksCache
        Refresh-BackupsUI
        Refresh-AutoBackupFields
    } 'Parametres auto-backup'
})

$BtnBrowseSevenZip.Add_Click({
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = '7z.exe|7z.exe'
    if ($d.ShowDialog() -eq 'OK') { $SevenZipPathText.Text = $d.FileName }
})

$BtnSaveCompressionSettings.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $cfg.Backup7Zip.Enabled = [bool]$Compress7ZipEnabledCheck.IsChecked
        $cfg.Backup7Zip.SevenZipPath = $SevenZipPathText.Text
        Save-GdSConfig -Config $cfg
        Set-GlobalStatus 'Parametres de compression enregistres.'
    } 'Parametres compression'
})

# ===========================================================================
# Configuration serveur (pilotee par GameAdapters.<Jeu>.ConfigFields - voir GdSJeuxCore.psm1)
# ===========================================================================

function Build-GdSDynamicFields {
    <# Construit des GroupBox (un par Group) de lignes label+controle dans $TargetPanel, a partir
       d'un array de field-defs au format GameAdapters.<Jeu>.ConfigFields (Key/Label/Type/Group/
       Options). Reutilisee par l'onglet Configuration (Build-ConfigFields) ET l'assistant
       "Nouveau serveur" (Show-NewServerDialog) - meme rendu, une seule implementation. Renvoie
       une hashtable Key -> controle WPF (a passer a Read-GdSDynamicFieldValues plus tard). #>
    param(
        [Parameter(Mandatory)][array]$Fields,
        [Parameter(Mandatory)]$TargetPanel,
        [hashtable]$Prefill = @{}
    )
    $TargetPanel.Children.Clear()
    $controls = @{}

    # Description flottante (demande utilisateur 2026-09-20) : plutot qu'une infobulle sur chaque ligne
    # (survol + place perdue), un seul encart flottant montre la description du champ ACTUELLEMENT
    # selectionne (au focus). Rattache au TargetPanel pour vivre dans le meme arbre visuel que les
    # champs - fonctionne aussi dans l'assistant "Nouveau serveur" qui reutilise cette fonction. Un
    # Popup place dans Children n'occupe aucune place inline (il s'ouvre en surcouche).
    $descPopup = New-Object System.Windows.Controls.Primitives.Popup
    $descPopup.Placement = 'Right'
    $descPopup.AllowsTransparency = $true
    $descPopup.PopupAnimation = 'Fade'
    $descBorder = New-Object System.Windows.Controls.Border
    $descBorder.Background = (Get-GdSThemeColor '#0f140d' -Role Background)
    $descBorder.BorderBrush = (Get-GdSThemeColor '#7ed957' -Role Background)
    $descBorder.BorderThickness = 1
    $descBorder.CornerRadius = 6
    $descBorder.Padding = '10,7'
    $descBorder.MaxWidth = 340
    $descBorder.Margin = '8,0,0,0'
    $descText = New-Object System.Windows.Controls.TextBlock
    $descText.TextWrapping = 'Wrap'
    $descText.Foreground = (Get-GdSThemeColor '#eef2ee' -Role Foreground)
    $descBorder.Child = $descText
    $descPopup.Child = $descBorder
    $TargetPanel.Children.Add($descPopup) | Out-Null

    $groups = [ordered]@{}
    foreach ($f in $Fields) {
        if (-not $groups.Contains($f.Group)) { $groups[$f.Group] = New-Object System.Collections.Generic.List[object] }
        $groups[$f.Group].Add($f)
    }

    foreach ($groupName in $groups.Keys) {
        $box = New-Object System.Windows.Controls.GroupBox
        $box.Header = (Get-GdST ([string]$groupName))
        # Marges/padding resserres (demande utilisateur 2026-09-20 : que la config ARK tienne sans
        # defiler). Ancien : marge 10, padding 8, lignes 3px. Partage avec l'assistant Nouveau serveur.
        $box.Margin = '0,0,0,6'
        $box.Padding = 5

        $panel = New-Object System.Windows.Controls.StackPanel
        $box.Content = $panel

        foreach ($f in $groups[$groupName]) {
            $row = New-Object System.Windows.Controls.StackPanel
            $row.Orientation = 'Horizontal'
            $row.Margin = '0,1,0,1'

            $label = New-Object System.Windows.Controls.TextBlock
            $label.Text = (Get-GdST ([string]$f.Label))
            $label.Width = 260
            $label.VerticalAlignment = 'Center'
            $row.Children.Add($label) | Out-Null

            $prefillVal = $Prefill[$f.Key]
            switch ($f.Type) {
                'Bool' {
                    $ctrl = New-Object System.Windows.Controls.CheckBox
                    $ctrl.VerticalAlignment = 'Center'
                    if ($null -ne $prefillVal) { $ctrl.IsChecked = ($prefillVal -eq 'True') }
                }
                'Enum' {
                    $ctrl = New-Object System.Windows.Controls.ComboBox
                    $ctrl.Width = 220
                    foreach ($opt in $f.Options) { [void]$ctrl.Items.Add($opt) }
                    if ($prefillVal) { $ctrl.SelectedItem = $prefillVal }
                }
                'Multiline' {
                    $ctrl = New-Object System.Windows.Controls.TextBox
                    $ctrl.Width = 320
                    $ctrl.Height = 60
                    $ctrl.AcceptsReturn = $true
                    $ctrl.TextWrapping = 'Wrap'
                    $ctrl.VerticalScrollBarVisibility = 'Auto'
                    $ctrl.FontFamily = 'Consolas'
                    $ctrl.FontSize = 11
                    if ($prefillVal) { $ctrl.Text = [string]$prefillVal }
                }
                default {
                    $ctrl = New-Object System.Windows.Controls.TextBox
                    $ctrl.Width = 320
                    if ($prefillVal) { $ctrl.Text = [string]$prefillVal }
                }
            }
            if ($f.Description) {
                # Description montree dans l'encart flottant quand ce champ prend le focus, cachee quand
                # il le perd. GetNewClosure fige $fdesc et $ctrl de CETTE iteration (sinon toutes les
                # lignes partageraient le dernier champ de la boucle).
                $fdesc = Get-GdST ([string]$f.Description)
                $ctrl.Add_GotFocus({ $descText.Text = $fdesc; $descPopup.PlacementTarget = $ctrl; $descPopup.IsOpen = $true }.GetNewClosure())
                $ctrl.Add_LostFocus({ $descPopup.IsOpen = $false }.GetNewClosure())
            }
            $row.Children.Add($ctrl) | Out-Null
            $panel.Children.Add($row) | Out-Null
            $controls[$f.Key] = $ctrl
        }

        $TargetPanel.Children.Add($box) | Out-Null
    }
    $controls
}

function Read-GdSDynamicFieldValues {
    <# Lit les controles construits par Build-GdSDynamicFields et renvoie une hashtable
       Key -> valeur (string) - avec validation (leve une exception explicite si un champ
       Int/Float n'est pas parseable). Meme logique que l'ancien handler BtnSaveConfig, extraite
       pour etre reutilisee par l'assistant "Nouveau serveur" aussi. #>
    param(
        [Parameter(Mandatory)][array]$Fields,
        [Parameter(Mandatory)][hashtable]$Controls
    )
    $values = @{}
    foreach ($f in $Fields) {
        $ctrl = $Controls[$f.Key]
        switch ($f.Type) {
            'Bool' { $values[$f.Key] = [string][bool]$ctrl.IsChecked }
            'Enum' { $values[$f.Key] = [string]$ctrl.SelectedItem }
            'Int' {
                $n = 0
                if (-not [int]::TryParse($ctrl.Text, [ref]$n)) { throw "Valeur entiere invalide pour '$($f.Label)': $($ctrl.Text)" }
                $values[$f.Key] = [string]$n
            }
            'Float' {
                $n = 0.0
                $text = $ctrl.Text.Trim()
                $numberStyles = [System.Globalization.NumberStyles]::Float
                $currentCulture = [System.Globalization.CultureInfo]::CurrentCulture
                $invariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
                if (-not [double]::TryParse($text, $numberStyles, $currentCulture, [ref]$n) -and
                    -not [double]::TryParse($text, $numberStyles, $invariantCulture, [ref]$n)) {
                    throw "Valeur numerique invalide pour '$($f.Label)': $($ctrl.Text)"
                }
                $values[$f.Key] = $n.ToString('0.######', $invariantCulture)
            }
            default { $values[$f.Key] = $ctrl.Text }
        }
    }
    $values
}

$script:ConfigControls = @{}
$script:ConfigFieldDefs = @()

# Cartes ARK: Survival Ascended reellement en service sur cette machine (identifiants de
# lancement exacts - suffixe _WP, casse verifiee depuis les lignes de commande des process
# reels/SavedArks de chaque serveur du cluster ARK, 2026-09-02 : Island, Ragnarok, aberration,
# extinction, genessis (note: "wp" minuscule chez ce serveur precis, pas "_WP"), center,
# astraeos, lostcolony, Scorch, valguero - 10 cartes, dont LostColony qui est moddee mais deja
# utilisee en prod ici). Liste de confort, pas fermee : le champ reste editable (IsEditable) et
# "+ Carte moddee" permet d'ajouter n'importe quel autre identifiant.
$script:ArkOfficialMaps = @(
    'TheIsland_WP'
    'Ragnarok_WP'
    'Aberration_WP'
    'Extinction_WP'
    'Genesis_wp'
    'TheCenter_WP'
    'Astraeos_WP'
    'LostColony_WP'
    'ScorchedEarth_WP'
    'Valguero_WP'
)

$script:ArkStackableItemCatalog = @(Get-GdSArkStackableItemCatalog)
# Catalogue d'engrammes (617 lignes + chemin d'icone par ligne) : charge paresseusement a la
# premiere ouverture de l'onglet "Engrammes ARK" (voir Initialize-GdSArkEngramGalleryIfNeeded et
# le SelectionChanged de $MainTabs plus bas) plutot qu'ici, au demarrage, pour TOUS les profils -
# meme Palworld/Rust/Conan/FS25 qui ne l'utilisent jamais (demande utilisateur 2026-11-01).
$script:ArkEngramCatalog = @()
$script:ArkEngramGalleryLoaded = $false
$script:ArkStatMultiplierGroups = @(Get-GdSArkStatMultiplierGroups)
$script:ArkStatIndexCatalog = @(Get-GdSArkStatIndexCatalog)
$script:ArkSettingCatalog = @(Get-GdSArkConfigSettingCatalog)

function Enable-GdSComboSearch {
    <# Transforme un ComboBox editable en vraie RECHERCHE : en tapant, la liste se filtre sur le texte
       (sous-chaine, insensible a la casse) au lieu de seulement sauter au prefixe. Le champ reste
       editable pour coller une classe hors catalogue (mods). A appeler apres avoir defini ItemsSource. #>
    param([Parameter(Mandatory)]$Combo)
    if (-not $Combo.ItemsSource) { return }
    $Combo.IsEditable = $true
    $Combo.IsTextSearchEnabled = $false
    $Combo.StaysOpenOnEdit = $true
    $view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($Combo.ItemsSource)
    if ($null -eq $view) { return }
    # Le texte tape est memorise dans $Combo.Tag ; le predicat (closure sur $Combo) filtre dessus.
    $view.Filter = [Predicate[object]]({
        param($item)
        $needle = ([string]$Combo.Tag).Trim()
        if ($needle.Length -eq 0) { return $true }
        return ([string]$item.Display).ToLower().Contains($needle.ToLower())
    }.GetNewClosure())
    $Combo.Add_KeyUp({
        param($s, $e)
        $k = [string]$e.Key
        if ($k -in @('Up', 'Down', 'Enter', 'Return', 'Tab', 'Escape', 'LeftShift', 'RightShift', 'LeftCtrl', 'RightCtrl')) { return }
        $s.Tag = $s.Text
        $v = [System.Windows.Data.CollectionViewSource]::GetDefaultView($s.ItemsSource)
        if ($v) { $v.Refresh() }
        if (-not $s.IsDropDownOpen) { $s.IsDropDownOpen = $true }
    })
}

function Update-GdSArkStackFilter {
    $previousClass = if ($ArkStackItemList.SelectedItem) { [string]$ArkStackItemList.SelectedItem.ClassString } else { '' }
    $q = ([string]$ArkStackSearchText.Text).Trim().ToLowerInvariant()
    $missing = @(Get-GdSArkMissingStackableItemCatalog -GameIniText $ArkGameIniText.Text -Catalog $script:ArkStackableItemCatalog)
    $items = if ($q.Length -gt 0) {
        @($missing | Where-Object { ([string]$_.SearchText).ToLowerInvariant().Contains($q) } | Sort-Object NameFr, ClassString)
    } else {
        @($missing | Select-Object -First 60)
    }
    $ArkStackItemList.ItemsSource = $items

    $selected = $null
    if ($previousClass) { $selected = $items | Where-Object { [string]$_.ClassString -eq $previousClass } | Select-Object -First 1 }
    if (-not $selected -and $items.Count -gt 0) { $selected = $items[0] }
    $ArkStackItemList.SelectedItem = $selected

    if ($missing.Count -eq 0) {
        $ArkStackStatusText.Text = (Get-GdST "Tous les stacks du catalogue sont deja presents dans le Game.ini charge.")
    } elseif ($q.Length -eq 0 -and $missing.Count -gt $items.Count) {
        $ArkStackStatusText.Text = (Get-GdST "$($missing.Count) stacks absents; les 60 premiers sont affiches. Tape pour filtrer (ex: sel/salt).")
    } elseif ($items.Count -eq 0) {
        $ArkStackStatusText.Text = (Get-GdST "Aucun stack absent trouve pour '$($ArkStackSearchText.Text)'. Tu peux coller une classe PrimalItem..._C manuellement.")
    } else {
        $ArkStackStatusText.Text = (Get-GdST "$($items.Count) stack(s) absent(s) affiche(s) sur $($missing.Count).")
    }
}

function Update-GdSArkSettingFilter {
    $previousKey = if ($ArkSettingList.SelectedItem) {
        "$($ArkSettingList.SelectedItem.File):$($ArkSettingList.SelectedItem.Section):$($ArkSettingList.SelectedItem.Key)"
    } else { '' }
    $query = ([string]$ArkSettingSearchText.Text).Trim().ToLowerInvariant()

    # Important : contrairement a la recherche du texte .ini plus bas, cette liste part du
    # catalogue complet. Un reglage deja present reste visible et est seulement marque PRESENT.
    # Chaque texte .ini analyse UNE fois (voir Get-GdSArkIniPresentSettingKeys), plus une fois par
    # reglage du catalogue - meme resultat que Test-GdSArkIniSettingTextPresent.
    $gameKeys = Get-GdSArkIniPresentSettingKeys -Text $ArkGameIniText.Text
    $gusKeys = Get-GdSArkIniPresentSettingKeys -Text $ArkGameUserSettingsText.Text
    $allItems = @($script:ArkSettingCatalog | ForEach-Object {
        $setting = $_
        # Pas de `$x = if (...) { $hashset }` : l'affectation d'un if DEROULE le HashSet en simple
        # tableau, dont .Contains() devient sensible a la casse (serverPVE != ServerPVE) - piege
        # trouve en testant l'equivalence sur les vrais .ini le 2026-11-02.
        $settingId = "$([string]$setting.Section)`n$([string]$setting.Key)"
        if ($setting.File -eq 'Game') { $present = $gameKeys.Contains($settingId) } else { $present = $gusKeys.Contains($settingId) }
        $stateLabel = if ($present) { 'PRESENT' } else { 'A AJOUTER' }
        [PSCustomObject]@{
            Key           = $setting.Key
            File          = $setting.File
            Section       = $setting.Section
            Default       = $setting.Default
            DescFr        = $setting.DescFr
            ValueType     = $setting.ValueType
            Compatibility = $setting.Compatibility
            FileLabel     = $setting.FileLabel
            SearchText    = $setting.SearchText
            IsPresent     = $present
            Display       = "[$stateLabel] $($setting.Display)"
        }
    })
    $items = if ($query) {
        @($allItems | Where-Object {
            ([string]$_.SearchText).ToLowerInvariant().Contains($query) -or
            ([string]$_.Display).ToLowerInvariant().Contains($query)
        })
    } else { $allItems }
    $ArkSettingList.ItemsSource = $items

    $selected = $null
    if ($previousKey) {
        $selected = $items | Where-Object { "$($_.File):$($_.Section):$($_.Key)" -eq $previousKey } | Select-Object -First 1
    }
    if (-not $selected -and $items.Count -gt 0) { $selected = $items[0] }
    $ArkSettingList.SelectedItem = $selected

    if ($items.Count -eq 0) {
        $ArkSettingStatusText.Text = (Get-GdST "Aucun reglage documente trouve pour '$($ArkSettingSearchText.Text)'.")
    } else {
        $presentCount = @($allItems | Where-Object IsPresent).Count
        $ArkSettingStatusText.Text = (Get-GdST "$($items.Count) resultat(s) sur $($allItems.Count) reglages documentes; $presentCount deja present(s) dans les .ini charges.")
    }
}

function Add-GdSArkSettingFromUi {
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $selected = $ArkSettingList.SelectedItem
    if (-not $selected) { throw "Choisis d'abord un reglage dans le catalogue." }
    $value = ([string]$ArkSettingValueText.Text).Trim()
    if (-not $value) { $value = ([string]$selected.Default).Trim() }
    if (-not $value) { throw "Ce reglage n'a pas de valeur par defaut documentee. Saisis la valeur a ajouter." }

    if ($selected.File -eq 'Game') {
        $ArkGameIniText.Text = Set-GdSArkIniSettingText -Text $ArkGameIniText.Text -Section $selected.Section -Key $selected.Key -Value $value
    } else {
        $ArkGameUserSettingsText.Text = Set-GdSArkIniSettingText -Text $ArkGameUserSettingsText.Text -Section $selected.Section -Key $selected.Key -Value $value
    }
    Update-GdSArkSettingFilter
    $compatWarning = if ($selected.Compatibility -eq 'Confirmed') { '' } else { ' Compatibilite ASA indiquee comme non confirmee par la source.' }
    $ArkSettingStatusText.Text = (Get-GdST "Ajoute/remplace : $($selected.Key)=$value dans $($selected.FileLabel), section [$($selected.Section)].$compatWarning Clique Enregistrer les 2 fichiers, puis redemarre le serveur.")
    Set-GlobalStatus "Reglage ARK prepare ($($selected.Key)=$value)."
}

function Update-GdSArkEngramGallery {
    # Affiche tout le catalogue par defaut (2026-09-27, demande utilisateur) ; la recherche ne
    # fait que reduire cette liste deja visible, elle ne la fait plus apparaitre.
    $query = ([string]$ArkEngramGallerySearch.Text).Trim()
    if (-not $query) {
        $ArkEngramGallery.ItemsSource = $script:ArkEngramCatalog
        $ArkEngramGalleryStatus.Text = (Get-GdST "$($script:ArkEngramCatalog.Count) engrammes affiches. Tape pour preciser (ex: porte, gateway, tourelle, turret, selle, saddle, tek).")
        return
    }

    $needle = $query.ToLowerInvariant()
    $visible = @($script:ArkEngramCatalog | Where-Object {
        ([string]$_.SearchText).ToLowerInvariant().Contains($needle)
    })
    $ArkEngramGallery.ItemsSource = $visible
    if ($visible.Count -eq 0) {
        $ArkEngramGalleryStatus.Text = (Get-GdST "Aucun engramme trouve pour '$query'. Tu peux toujours coller une classe EngramEntry_*_C dans le champ manuel ci-dessus.")
    } else {
        $ArkEngramGalleryStatus.Text = (Get-GdST "$($visible.Count) engramme(s) trouve(s) pour '$query'. Selectionne une carte, puis clique Desactiver.")
    }
}

function Initialize-GdSArkEngramGalleryIfNeeded {
    <# Charge le catalogue d'engrammes ARK (CSV + icones, ~617 entrees) et peuple la galerie
       SEULEMENT a la premiere ouverture reelle de l'onglet "Engrammes ARK" (voir le
       SelectionChanged de $MainTabs plus bas) - pas au demarrage, pas pour un profil Palworld/
       Rust/Conan/FS25 qui n'ouvre jamais cet onglet (demande utilisateur 2026-11-01).
       Remplissage de la galerie par lots de 60 via un DispatcherTimer (meme pattern que le timer
       principal plus bas) plutot qu'un seul ItemsSource = 617 cartes d'un coup : le WrapPanel de
       cette ListBox n'est pas virtualise (necessaire pour la disposition en grille), donc WPF
       realise chaque carte (bordure + image 96x96 + 2 textes) de facon synchrone sur le thread
       UI - l'assignation directe gelait l'appli au premier clic sur cet onglet. Le catalogue
       complet reste entierement visible a la fin du remplissage (comportement du 2026-09-27
       inchange) ; seule la vitesse d'affichage change. #>
    if ($script:ArkEngramGalleryLoaded) { return }
    $script:ArkEngramGalleryLoaded = $true

    $script:ArkEngramCatalog = @(Get-GdSArkEngramCatalog)

    $ArkEngramCombo.DisplayMemberPath = 'Display'
    $ArkEngramCombo.SelectedValuePath = 'EngramClass'
    $ArkEngramCombo.ItemsSource = $script:ArkEngramCatalog
    if ($script:ArkEngramCatalog.Count -gt 0) { $ArkEngramCombo.SelectedIndex = 0 }
    $ArkEngramStatusText.Text = (Get-GdST "$($script:ArkEngramCatalog.Count) engrammes - tape pour filtrer la liste (ex: gateway, tek, saddle); une classe EngramEntry_*_C de mod reste acceptee.")
    Enable-GdSComboSearch $ArkEngramCombo

    $script:ArkEngramGalleryCollection = New-Object System.Collections.ObjectModel.ObservableCollection[object]
    $ArkEngramGallery.ItemsSource = $script:ArkEngramGalleryCollection
    $ArkEngramGalleryStatus.Text = (Get-GdST "Chargement de $($script:ArkEngramCatalog.Count) engrammes...")

    $script:ArkEngramGalleryLoadIndex = 0
    $script:ArkEngramGalleryLoadTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ArkEngramGalleryLoadTimer.Interval = [TimeSpan]::FromMilliseconds(1)
    $script:ArkEngramGalleryLoadTimer.Add_Tick({
        $batchEnd = [Math]::Min($script:ArkEngramGalleryLoadIndex + 60, $script:ArkEngramCatalog.Count)
        for ($i = $script:ArkEngramGalleryLoadIndex; $i -lt $batchEnd; $i++) {
            $script:ArkEngramGalleryCollection.Add($script:ArkEngramCatalog[$i])
        }
        $script:ArkEngramGalleryLoadIndex = $batchEnd
        if ($script:ArkEngramGalleryLoadIndex -ge $script:ArkEngramCatalog.Count) {
            $script:ArkEngramGalleryLoadTimer.Stop()
            $script:ArkEngramGalleryLoadTimer = $null
            $ArkEngramGalleryStatus.Text = (Get-GdST "$($script:ArkEngramCatalog.Count) engrammes affiches. Tape pour preciser (ex: porte, gateway, tourelle, turret, selle, saddle, tek).")
        }
    })
    $script:ArkEngramGalleryLoadTimer.Start()
}

function Initialize-GdSArkConfigAssistants {
    $ArkStackItemList.DisplayMemberPath = 'Display'
    $ArkStackItemList.ItemsSource = @()
    $ArkStackSearchText.Add_TextChanged({ Update-GdSArkStackFilter })
    $ArkStackItemList.Add_SelectionChanged({
        $s = $ArkStackItemList.SelectedItem
        if ($s) {
            $defaultText = if ($s.DefaultStack) { " Stack officiel: $($s.DefaultStack)." } else { '' }
            $ArkStackStatusText.Text = "$($s.NameFr) - $($s.ClassString).$(Get-GdST $defaultText)"
        }
    })

    # Catalogue + combo + galerie d'engrammes : voir Initialize-GdSArkEngramGalleryIfNeeded,
    # declenchee seulement a la premiere ouverture reelle de cet onglet (SelectionChanged de
    # $MainTabs, plus bas), pas ici au demarrage - evite de charger/realiser les 617 cartes pour
    # un profil qui ne va peut-etre jamais ouvrir cet onglet (demande utilisateur 2026-11-01).
    $ArkEngramGallerySearch.Add_TextChanged({ Update-GdSArkEngramGallery })
    $ArkEngramGallery.Add_SelectionChanged({
        $selectedEngram = $ArkEngramGallery.SelectedItem
        if ($selectedEngram) {
            $ArkEngramCombo.Tag = ''
            $engramComboView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($ArkEngramCombo.ItemsSource)
            if ($engramComboView) { $engramComboView.Refresh() }
            $ArkEngramCombo.SelectedItem = $selectedEngram
            $ArkEngramCombo.Text = [string]$selectedEngram.Display
            $ArkEngramStatusText.Text = (Get-GdST "Selectionne : $($selectedEngram.FriendlyName) - $($selectedEngram.EngramClass). Clique Desactiver pour preparer Game.ini.")
        }
    })

    $ArkStatGroupCombo.DisplayMemberPath = 'Display'
    $ArkStatGroupCombo.SelectedValuePath = 'Prefix'
    $ArkStatGroupCombo.ItemsSource = $script:ArkStatMultiplierGroups
    if ($script:ArkStatMultiplierGroups.Count -gt 0) { $ArkStatGroupCombo.SelectedIndex = 0 }

    $ArkStatIndexCombo.DisplayMemberPath = 'Display'
    $ArkStatIndexCombo.SelectedValuePath = 'Index'
    $ArkStatIndexCombo.ItemsSource = $script:ArkStatIndexCatalog
    if ($script:ArkStatIndexCatalog.Count -gt 0) { $ArkStatIndexCombo.SelectedIndex = 0 }

    $ArkSettingList.DisplayMemberPath = 'Display'
    $ArkSettingList.ItemsSource = @()
    $ArkSettingSearchText.Add_TextChanged({ Update-GdSArkSettingFilter })
    $ArkSettingList.Add_SelectionChanged({
        $setting = $ArkSettingList.SelectedItem
        if ($setting) {
            $targetText = if ($setting.File -eq 'Game') { $ArkGameIniText.Text } else { $ArkGameUserSettingsText.Text }
            $currentValue = Get-GdSArkIniSettingTextValue -Text $targetText -Section ([string]$setting.Section) -Key ([string]$setting.Key)
            $ArkSettingValueText.Text = if ($null -ne $currentValue) { [string]$currentValue } else { [string]$setting.Default }
            $state = Get-GdST $(if ($setting.IsPresent) { 'deja present; la valeur actuelle est chargee' } else { 'absent; pret a ajouter' })
            $compat = Get-GdST $(if ($setting.Compatibility -eq 'Confirmed') { 'ASA confirme' } else { 'compatibilite ASA non confirmee' })
            $ArkSettingStatusText.Text = "$($setting.Key) [$($setting.FileLabel) / $($setting.Section)] - $state - $compat. $($setting.DescFr)"
        }
    })

    Update-GdSArkStackFilter
    Update-GdSArkSettingFilter
}

function Resolve-GdSArkStackItemClassFromUi {
    $selected = $ArkStackItemList.SelectedItem
    if ($selected -and $selected.PSObject.Properties['ClassString']) { return [string]$selected.ClassString }

    $typed = $ArkStackSearchText.Text.Trim()
    if (-not $typed) { throw "Choisis un item empilable ou colle son ItemClassString." }
    $match = $script:ArkStackableItemCatalog |
        Where-Object { $_.ClassString -eq $typed -or $_.Display -eq $typed -or $_.NameFr -eq $typed -or $_.SearchText -eq $typed } |
        Select-Object -First 1
    if ($match) { return [string]$match.ClassString }
    if ($typed -notmatch '^PrimalItem[A-Za-z0-9_]+_C$') {
        throw "ItemClassString invalide : '$typed'. Exemple valide : PrimalItemResource_ElementShard_C"
    }
    return $typed
}

function Add-GdSArkStackOverrideFromUi {
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $qty = 0
    if (-not [int]::TryParse($ArkStackQuantityText.Text.Trim(), [ref]$qty) -or $qty -le 0) {
        throw "Quantite invalide : $($ArkStackQuantityText.Text)"
    }
    $classString = Resolve-GdSArkStackItemClassFromUi
    $ArkGameIniText.Text = Set-GdSArkStackOverrideText -Text $ArkGameIniText.Text -ItemClassString $classString -MaxItemQuantity $qty
    Update-GdSArkStackFilter
    $ArkStackStatusText.Text = (Get-GdST "Ligne stack ajoutee/remplacee pour $classString -> $qty. Clique Enregistrer les 2 fichiers pour ecrire sur disque.")
    Set-GlobalStatus "Stack ARK prepare dans Game.ini ($classString -> $qty)."
}

function Resolve-GdSArkEngramClassFromUi {
    $selected = $ArkEngramCombo.SelectedItem
    if ($selected -and $selected.PSObject.Properties['EngramClass']) { return [string]$selected.EngramClass }

    $typed = $ArkEngramCombo.Text.Trim()
    if (-not $typed) { throw "Choisis un engramme ou colle sa classe EngramEntry_*_C." }
    $match = $script:ArkEngramCatalog |
        Where-Object { $_.EngramClass -eq $typed -or $_.Display -eq $typed -or $_.Name -eq $typed -or $_.NameFr -eq $typed } |
        Select-Object -First 1
    if ($match) { return [string]$match.EngramClass }
    if ($typed -notmatch '^EngramEntry_[A-Za-z0-9_]+_C$') {
        throw "Classe d'engramme invalide : '$typed'. Exemple valide : EngramEntry_Campfire_C"
    }
    $typed
}

function Disable-GdSArkEngramFromUi {
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    if ($ArkGameIniText.Text -match '(?im)^\s*bAutoUnlockAllEngrams\s*=\s*True\s*$') {
        throw "bAutoUnlockAllEngrams=True ignore les restrictions d'engrammes. Mets-le a False avant de desactiver un engramme."
    }
    $engramClass = Resolve-GdSArkEngramClassFromUi
    $ArkGameIniText.Text = Set-GdSArkEngramHiddenText -Text $ArkGameIniText.Text -EngramClassName $engramClass
    $ArkEngramStatusText.Text = (Get-GdST "Engramme desactive : $engramClass. Clique Enregistrer les 2 fichiers, puis redemarre le serveur.")
    Set-GlobalStatus "Restriction ARK preparee dans Game.ini ($engramClass)."
}

function Restore-GdSArkEngramFromUi {
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $engramClass = Resolve-GdSArkEngramClassFromUi
    $before = [string]$ArkGameIniText.Text
    $after = Remove-GdSArkEngramOverrideText -Text $before -EngramClassName $engramClass
    $ArkGameIniText.Text = $after
    if ($after -eq $before) {
        $ArkEngramStatusText.Text = (Get-GdST "Aucune restriction trouvee pour $engramClass.")
    } else {
        $ArkEngramStatusText.Text = (Get-GdST "Restriction retiree pour $engramClass. Clique Enregistrer les 2 fichiers, puis redemarre le serveur.")
    }
    Set-GlobalStatus "Restriction ARK retiree dans Game.ini ($engramClass)."
}

function Update-GdSArkStatIndexDescription {
    $selected = $ArkStatIndexCombo.SelectedItem
    if (-not $selected) {
        $ArkStatIndexDescriptionText.Text = ''
        return
    }
    $ArkStatIndexDescriptionText.Text = (Get-GdST "Index $($selected.Index) - $($selected.LabelFr) : $($selected.Description)")
}

function Add-GdSArkStatMultiplierFromUi {
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    if (-not $ArkStatGroupCombo.SelectedItem) { throw "Choisis un groupe de multiplicateur." }
    if (-not $ArkStatIndexCombo.SelectedItem) { throw "Choisis une stat." }

    $mult = 0.0
    $text = $ArkStatMultiplierText.Text.Trim()
    $styles = [System.Globalization.NumberStyles]::Float
    $currentCulture = [System.Globalization.CultureInfo]::CurrentCulture
    $invariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
    if (-not [double]::TryParse($text, $styles, $currentCulture, [ref]$mult) -and
        -not [double]::TryParse($text, $styles, $invariantCulture, [ref]$mult)) {
        throw "Valeur de multiplicateur invalide : $text"
    }

    $prefix = [string]$ArkStatGroupCombo.SelectedItem.Prefix
    $index = [int]$ArkStatIndexCombo.SelectedItem.Index
    $label = [string]$ArkStatIndexCombo.SelectedItem.LabelFr
    $ArkGameIniText.Text = Set-GdSArkStatMultiplierText -Text $ArkGameIniText.Text -Prefix $prefix -Index $index -Multiplier $mult
    $ArkStatStatusText.Text = (Get-GdST "Ligne stat ajoutee/remplacee : $prefix[$index] ($label) = $($mult.ToString('0.######', [System.Globalization.CultureInfo]::InvariantCulture)). Clique Enregistrer les 2 fichiers pour ecrire sur disque.")
    Set-GlobalStatus "Multiplicateur ARK prepare dans Game.ini ($label)."
}

Initialize-GdSArkConfigAssistants

# Declenche le chargement paresseux de la galerie d'engrammes (voir
# Initialize-GdSArkEngramGalleryIfNeeded) a la premiere fois que cet onglet precis est selectionne,
# jamais avant - ne reagit a aucun autre onglet, aucune action serveur.
$MainTabs.Add_SelectionChanged({
    if ($MainTabs.SelectedItem -eq $TabArkEngrams) { Initialize-GdSArkEngramGalleryIfNeeded }
})

$ArkStatIndexDescriptionPopup.PlacementTarget = $ArkStatIndexCombo
$ArkStatIndexCombo.Add_SelectionChanged({
    Update-GdSArkStatIndexDescription
    if ($ArkStatIndexCombo.IsKeyboardFocusWithin) { $ArkStatIndexDescriptionPopup.IsOpen = $true }
})
$ArkStatIndexCombo.Add_GotKeyboardFocus({
    Update-GdSArkStatIndexDescription
    $ArkStatIndexDescriptionPopup.IsOpen = $true
})
$ArkStatIndexCombo.Add_LostKeyboardFocus({ $ArkStatIndexDescriptionPopup.IsOpen = $false })

function Build-ConfigFields {
    <# Reconstruit la structure des champs (groupes + controles) a partir de
       (Get-GdSGameAdapter).ConfigFields - differe selon le jeu du serveur ACTIF, donc a rappeler
       a chaque changement de serveur (voir Refresh-AllServerUI), pas seulement au demarrage. #>
    Restore-GdSLaunchCommandPreviewPlacement
    $script:ConfigFieldDefs = @((Get-GdSGameAdapter).ConfigFields)
    $script:ConfigControls = Build-GdSDynamicFields -Fields $script:ConfigFieldDefs -TargetPanel $ConfigFieldsHost
    Set-GdSArkConfigLayout
    Insert-GdSArkMapRow
}

# Groupes de l'onglet Configuration ARK ranges en grille : General | Reseau puis Cluster | Mods, les autres
# groupes (Avance...) en pleine largeur. Sous $script:ArkConfigNarrowWidth px (fenetre etroite : les lignes
# label 260 + champ 320 ne tiendraient plus a deux et le defilement horizontal est desactive ici), tout
# repasse sur une colonne plutot que de couper le texte.
$script:ArkConfigPairs = @(@('General', 'Reseau'), @('Cluster', 'Mods'))
# Ecran reel de cette machine : 1280x720 (session RDP) -> zone utile de l'onglet ~1200 px. En 2 colonnes les
# lignes sont compactees (label 220 + champ 290 = 510 px + cadre ~ 20 px par groupe) : il faut ~1080 px
# de large au total. Seuil de repli 1 colonne a 1100. (Un premier essai avec label 260 + champ 320 exigeait
# 1260 px et ne s'appliquait donc jamais sur cet ecran.)
$script:ArkConfigNarrowWidth = 1100
$script:ArkConfigCompactWidths = @{ Label = 220; Text = 290 }
$script:ArkConfigNormalWidths = @{ Label = 260; Text = 320 }
$script:ArkConfigBoxes = @()
$script:ArkConfigLaunchPreview = $null
# Anti-gel : SizeChanged declenche Update-GdSArkConfigLayout, qui modifie des largeurs -> peut relancer
# une passe de layout -> re-SizeChanged. Sans garde, la fenetre se fige (page morte, impossible a fermer).
# $ArkConfigLayoutBusy bloque toute reentrance ; $ArkConfigLastNarrow evite de retravailler tant que le
# mode colonnes (1 vs 2) n'a pas reellement change.
$script:ArkConfigLayoutBusy = $false
$script:ArkConfigLastNarrow = $null

function Restore-GdSLaunchCommandPreviewPlacement {
    <# L'apercu de ligne de commande est statique dans le XAML, mais ARK le re-parente dans la
       grille de configuration pour le placer a cote du groupe "Avance". Avant de reconstruire les
       champs (ou pour les autres jeux), on le remet a sa place XAML normale pour ne jamais le
       laisser dans une ancienne grille detachee. #>
    if (-not $LaunchCommandExpander -or -not $script:LaunchCommandDefaultParent) { return }
    if ($LaunchCommandExpander.Parent -eq $script:LaunchCommandDefaultParent) { return }
    if ($LaunchCommandExpander.Parent -and $LaunchCommandExpander.Parent.Children) {
        $LaunchCommandExpander.Parent.Children.Remove($LaunchCommandExpander)
    }
    if (-not $LaunchCommandExpander.Parent) {
        $index = $script:LaunchCommandDefaultIndex
        if ($index -lt 0 -or $index -gt $script:LaunchCommandDefaultParent.Children.Count) {
            $index = $script:LaunchCommandDefaultParent.Children.Count
        }
        $script:LaunchCommandDefaultParent.Children.Insert($index, $LaunchCommandExpander)
    }
    $LaunchCommandExpander.Margin = '0,10,0,0'
    $script:ArkConfigLaunchPreview = $null
}

function Set-GdSArkConfigBoxWidths {
    <# Largeurs label/champ des lignes generees par Build-GdSDynamicFields dans un GroupBox. Les libelles
       passent a la ligne (TextWrapping) plutot que d'etre coupes. Ne touche pas aux champs multilignes ni
       a la ligne Carte (WrapPanel, geree a part). #>
    param($Box, [bool]$Compact)
    $w = if ($Compact) { $script:ArkConfigCompactWidths } else { $script:ArkConfigNormalWidths }
    foreach ($row in $Box.Content.Children) {
        if (-not ($row -is [System.Windows.Controls.StackPanel]) -or $row.Children.Count -ne 2) { continue }
        $label = $row.Children[0]; $ctrl = $row.Children[1]
        if (-not ($label -is [System.Windows.Controls.TextBlock])) { continue }
        $label.Width = $w.Label
        $label.TextWrapping = 'Wrap'
        if ($ctrl -is [System.Windows.Controls.TextBox] -and -not $ctrl.AcceptsReturn) { $ctrl.Width = $w.Text }
    }
}

function Get-GdSConfigGroupBox {
    <# GroupBox de champs par son en-tete, meme range dans la grille ARK (Insert-GdSArkMapRow en a besoin). #>
    param([Parameter(Mandatory)][string]$Header)
    $pending = New-Object System.Collections.Generic.Queue[object]
    $pending.Enqueue($ConfigFieldsHost)
    while ($pending.Count -gt 0) {
        $panel = $pending.Dequeue()
        foreach ($child in $panel.Children) {
            if ($child -is [System.Windows.Controls.GroupBox] -and $child.Header -eq $Header) { return $child }
            if ($child -is [System.Windows.Controls.Panel]) { $pending.Enqueue($child) }
        }
    }
    $null
}

function Update-GdSArkConfigLayout {
    param([switch]$Force)
    if ($script:ArkConfigBoxes.Count -eq 0) { return }
    if ($script:ArkConfigLayoutBusy) { return }  # deja en cours : ne pas se rappeler soi-meme (anti-gel)
    $narrow = ($ConfigFieldsHost.ActualWidth -gt 0) -and ($ConfigFieldsHost.ActualWidth -lt $script:ArkConfigNarrowWidth)
    if (-not $Force -and $narrow -eq $script:ArkConfigLastNarrow) { return }  # mode colonnes inchange : rien a faire
    $script:ArkConfigLayoutBusy = $true
    try {
    $row = 0
    $placed = @{}
    if (-not $narrow) {
        foreach ($pair in $script:ArkConfigPairs) {
            $left = $script:ArkConfigBoxes | Where-Object { $_.Header -eq $pair[0] } | Select-Object -First 1
            $right = $script:ArkConfigBoxes | Where-Object { $_.Header -eq $pair[1] } | Select-Object -First 1
            if (-not $left -or -not $right) { continue }
            [System.Windows.Controls.Grid]::SetRow($left, $row);  [System.Windows.Controls.Grid]::SetColumn($left, 0); [System.Windows.Controls.Grid]::SetColumnSpan($left, 1)
            [System.Windows.Controls.Grid]::SetRow($right, $row); [System.Windows.Controls.Grid]::SetColumn($right, 1); [System.Windows.Controls.Grid]::SetColumnSpan($right, 1)
            $left.Margin = '0,0,6,10'
            $right.Margin = '6,0,0,10'
            $placed[$left.Header] = $true; $placed[$right.Header] = $true
            $row++
        }
    }
    if (-not $narrow -and $script:ArkConfigLaunchPreview) {
        $advance = $script:ArkConfigBoxes | Where-Object { $_.Header -eq 'Avance' } | Select-Object -First 1
        if ($advance) {
            [System.Windows.Controls.Grid]::SetRow($advance, $row); [System.Windows.Controls.Grid]::SetColumn($advance, 0); [System.Windows.Controls.Grid]::SetColumnSpan($advance, 1)
            [System.Windows.Controls.Grid]::SetRow($script:ArkConfigLaunchPreview, $row); [System.Windows.Controls.Grid]::SetColumn($script:ArkConfigLaunchPreview, 1); [System.Windows.Controls.Grid]::SetColumnSpan($script:ArkConfigLaunchPreview, 1)
            $advance.Margin = '0,0,6,10'
            $script:ArkConfigLaunchPreview.Margin = '6,0,0,10'
            $placed[$advance.Header] = $true
            $placed['__LaunchCommandPreview'] = $true
            $row++
        }
    }
    foreach ($box in $script:ArkConfigBoxes) {
        if ($placed.ContainsKey($box.Header)) { continue }
        [System.Windows.Controls.Grid]::SetRow($box, $row); [System.Windows.Controls.Grid]::SetColumn($box, 0); [System.Windows.Controls.Grid]::SetColumnSpan($box, 2)
        $box.Margin = '0,0,0,10'
        $row++
    }
    if ($script:ArkConfigLaunchPreview -and -not $placed.ContainsKey('__LaunchCommandPreview')) {
        [System.Windows.Controls.Grid]::SetRow($script:ArkConfigLaunchPreview, $row); [System.Windows.Controls.Grid]::SetColumn($script:ArkConfigLaunchPreview, 0); [System.Windows.Controls.Grid]::SetColumnSpan($script:ArkConfigLaunchPreview, 2)
        $script:ArkConfigLaunchPreview.Margin = '0,0,0,10'
    }
    foreach ($box in $script:ArkConfigBoxes) { Set-GdSArkConfigBoxWidths -Box $box -Compact $placed.ContainsKey($box.Header) }
    # Ligne Carte (dans General) : meme compaction quand General est dans une demi-largeur.
    if ($ArkMapLabel -and $ArkMapCombo) {
        $mapCompact = $placed.ContainsKey('General')
        $ArkMapLabel.Width = if ($mapCompact) { $script:ArkConfigCompactWidths.Label } else { $script:ArkConfigNormalWidths.Label }
        $ArkMapCombo.Width = if ($mapCompact) { 190 } else { 220 }
    }
        $script:ArkConfigLastNarrow = $narrow
    } finally {
        $script:ArkConfigLayoutBusy = $false
    }
}

function Set-GdSArkConfigLayout {
    <# Re-range les GroupBox que Build-GdSDynamicFields vient de creer dans une Grid a 2 colonnes (ARK
       seulement : les autres jeux et l'assistant "Nouveau serveur" gardent leur colonne unique). #>
    $script:ArkConfigBoxes = @()
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $boxes = @($ConfigFieldsHost.Children | Where-Object { $_ -is [System.Windows.Controls.GroupBox] })
    if ($boxes.Count -eq 0) { return }
    $grid = New-Object System.Windows.Controls.Grid
    foreach ($w in 1, 1) {
        $col = New-Object System.Windows.Controls.ColumnDefinition
        $col.Width = New-Object System.Windows.GridLength -ArgumentList $w, ([System.Windows.GridUnitType]::Star)
        $grid.ColumnDefinitions.Add($col)
    }
    foreach ($b in $boxes) { $grid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition -Property @{ Height = [System.Windows.GridLength]::Auto })) }
    $grid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition -Property @{ Height = [System.Windows.GridLength]::Auto }))
    if ($LaunchCommandExpander.Parent -and $LaunchCommandExpander.Parent.Children) {
        $LaunchCommandExpander.Parent.Children.Remove($LaunchCommandExpander)
    }
    $ConfigFieldsHost.Children.Clear()
    foreach ($b in $boxes) { $grid.Children.Add($b) | Out-Null }
    $grid.Children.Add($LaunchCommandExpander) | Out-Null
    $ConfigFieldsHost.Children.Add($grid) | Out-Null
    $script:ArkConfigBoxes = $boxes
    $script:ArkConfigLaunchPreview = $LaunchCommandExpander
    $script:ArkConfigLastNarrow = $null  # boites reconstruites : forcer une application complete
    Update-GdSArkConfigLayout -Force
}

$ConfigFieldsHost.Add_SizeChanged({ Update-GdSArkConfigLayout })

function Insert-GdSArkMapRow {
    <# Insere $script:ArkMapRow (construit une seule fois, voir plus haut) en 1re position du
       GroupBox "General" que Build-GdSDynamicFields vient de reconstruire - jamais visible pour
       un autre jeu (aucun GroupBox "General" n'existe hors ARK, ou le champ Carte n'a simplement
       pas de sens). Doit etre re-parente a CHAQUE reconstruction (Build-GdSDynamicFields cree un
       nouveau GroupBox/StackPanel a chaque appel) : on la detache d'abord de son ancien parent
       (sinon WPF refuse un element deja enfant logique d'un autre), sinon elle reste orpheline
       dans l'ancien arbre jete. #>
    if ($script:ArkMapRow.Parent) { $script:ArkMapRow.Parent.Children.Remove($script:ArkMapRow) }
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $generalBox = Get-GdSConfigGroupBox -Header 'General'
    if ($generalBox -and $generalBox.Content) { $generalBox.Content.Children.Insert(0, $script:ArkMapRow) }
}

function Load-ArkIniFiles {
    <# Contenu integral (pas seulement les champs listes dans ConfigFields) de
       GameUserSettings.ini et Game.ini - "toutes les configurations", rechargeables/
       enregistrables independamment des champs cibles plus haut. Fichier absent = zone vide
       plutot qu'une erreur (profil jamais demarre, le fichier n'existe pas encore). #>
    $cfg = Get-GdSConfig
    $guPath = Get-GdSArkIniPath -Cfg $cfg
    $gamePath = Get-GdSArkGameIniPath -Cfg $cfg
    $ArkGameUserSettingsText.Text = if (Test-Path -LiteralPath $guPath) { Get-Content -LiteralPath $guPath -Raw } else { '' }
    $ArkGameIniText.Text = if (Test-Path -LiteralPath $gamePath) { Get-Content -LiteralPath $gamePath -Raw } else { '' }
    Update-GdSArkStackFilter
    Update-GdSArkSettingFilter
}

function Load-ConanIniFiles {
    <# Conan separe sa configuration en 3 fichiers : Engine.ini (nom/ports), Game.ini
       (MaxPlayers/RCON) et ServerSettings.ini (regles de jeu comme nudite, XP, recolte, etc.).
       Meme comportement que Load-ArkIniFiles : fichier absent = zone vide. #>
    $cfg = Get-GdSConfig
    $enginePath = Get-GdSConanEngineIniPath -Cfg $cfg
    $gamePath = Get-GdSConanGameIniPath -Cfg $cfg
    $settingsPath = Get-GdSConanServerSettingsIniPath -Cfg $cfg
    $ConanEngineIniText.Text = if (Test-Path -LiteralPath $enginePath) { Get-Content -LiteralPath $enginePath -Raw } else { '' }
    $ConanGameIniText.Text = if (Test-Path -LiteralPath $gamePath) { Get-Content -LiteralPath $gamePath -Raw } else { '' }
    $ConanServerSettingsIniText.Text = if (Test-Path -LiteralPath $settingsPath) { Get-Content -LiteralPath $settingsPath -Raw } else { '' }
}

function Save-GdSWholeIniFiles {
    param(
        [Parameter(Mandatory)][array]$Files,
        [Parameter(Mandatory)][string]$StatusMessage
    )
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    foreach ($pair in $Files) {
        $dir = Split-Path -Parent $pair.Path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if (Test-Path -LiteralPath $pair.Path) {
            Copy-Item -LiteralPath $pair.Path -Destination "$($pair.Path).bak_$stamp" -Force
            Remove-GdSRotatedFileBackups -Path $pair.Path -KeepLatest 2 | Out-Null
            $existing = Get-Item -LiteralPath $pair.Path -Force
            if ($existing.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
                Set-ItemProperty -LiteralPath $pair.Path -Name IsReadOnly -Value $false
            }
        }
        Set-Content -LiteralPath $pair.Path -Value $pair.Text -Encoding UTF8 -NoNewline
    }
    Set-GlobalStatus "$StatusMessage (sauvegarde .bak_$stamp, retention 2). Redemarre le serveur pour appliquer les changements."
}

function Load-ConfigFields {
    $isPalworldCfg = (Get-GdSActiveGameName) -eq 'Palworld'
    $isArkCfg = (Get-GdSActiveGameName) -eq 'ArkAscended'
    $isConanCfg = (Get-GdSActiveGameName) -eq 'ConanExiles'
    $RawConfigExpander.Visibility = if ($isPalworldCfg) { 'Visible' } else { 'Collapsed' }
    $ArkIniExpander.Visibility = if ($isArkCfg) { 'Visible' } else { 'Collapsed' }
    $ConanIniExpander.Visibility = if ($isConanCfg) { 'Visible' } else { 'Collapsed' }
    Insert-GdSArkMapRow

    $cfg = Get-GdSConfig
    if ($isArkCfg) {
        $script:SuppressArkMapAutoSave = $true
        $ArkMapCombo.Items.Clear()
        foreach ($m in $script:ArkOfficialMaps) { $ArkMapCombo.Items.Add($m) | Out-Null }
        $ArkMapCombo.Text = if ($cfg.PSObject.Properties['MapName']) { [string]$cfg.MapName } else { '' }
        $ArkMapStatusText.Text = ''
        # Changer de carte pendant que le serveur tourne serait sans effet reel avant un
        # redemarrage complet, et risquerait de faire perdre le fil a l'utilisateur (carte
        # affichee = celle qui va demarrer au prochain lancement, pas celle en cours) - verrouille
        # tant que le serveur n'est pas arrete, comme le reste de "Configuration complete ARK".
        $running = (Get-GdSServerStatus).Running
        $ArkMapCombo.IsEnabled = -not $running
        $BtnAddArkMap.IsEnabled = -not $running
        $script:SuppressArkMapAutoSave = $false
    }
    $current = & (Get-GdSGameAdapter).ReadConfigFields $cfg
    foreach ($f in $script:ConfigFieldDefs) {
        if (-not $current.Contains($f.Key)) { continue }
        $val = $current[$f.Key]
        $ctrl = $script:ConfigControls[$f.Key]
        switch ($f.Type) {
            'Bool' { $ctrl.IsChecked = ($val -eq 'True') }
            'Enum' { $ctrl.SelectedItem = $val }
            default { $ctrl.Text = $val }
        }
    }

    # Bandeau de derive : les champs Port/QueryPort/RCONPort ci-dessus affichent deja la valeur du
    # .ini en priorite (voir ReadConfigFields, ARK) - si elle differe de ce qui est ENREGISTRE dans
    # config.json, le prevenir ici plutot que de laisser une difference invisible. Ne change rien
    # tout seul : juste un avertissement, jusqu'a ce qu'un Enregistrer explicite reconcilie les deux.
    $driftLines = New-Object System.Collections.Generic.List[string]
    if ($isArkCfg) {
        foreach ($key in @('Port', 'QueryPort', 'RCONPort')) {
            if (-not $cfg.PSObject.Properties[$key]) { continue }
            $savedVal = [string]$cfg.$key
            $displayedVal = [string]$current[$key]
            if ($savedVal -and $displayedVal -and $savedVal -ne $displayedVal) {
                $driftLines.Add("$key : le .ini indique $displayedVal (config.json enregistre encore $savedVal)")
            }
        }
    }
    if ($driftLines.Count -gt 0) {
        $ConfigFieldsDriftText.Text = Get-GdST ("Le .ini a ete modifie directement depuis le dernier enregistrement ici :`n" + ($driftLines.ToArray() -join "`n") + "`nClique Enregistrer pour que config.json reflete ces valeurs.")
        $ConfigFieldsDriftText.Visibility = 'Visible'
    } else {
        $ConfigFieldsDriftText.Visibility = 'Collapsed'
    }
    if ($isPalworldCfg) {
        # Serveur neuf pas encore installe : pas de PalWorldSettings.ini a afficher.
        $ConfigRawText.Text = if (Initialize-GdSPalWorldSettingsIni -Cfg $cfg) { Get-PalWorldSettingsRawLine } else { '' }
    }
    if ($isArkCfg) { Load-ArkIniFiles }
    if ($isConanCfg) { Load-ConanIniFiles }

    try {
        $start = & (Get-GdSGameAdapter).GetStartCommand $cfg
        $argsText = if ($start.Arguments -is [string]) { $start.Arguments } else { ($start.Arguments -join ' ') }
        $LaunchCommandText.Text = "$($start.Exe) $argsText"
    } catch {
        $LaunchCommandText.Text = (Get-GdST "(Impossible de reconstruire la ligne de commande: $($_.Exception.Message))")
    }
}

function Save-GdSArkMapSelection {
    <# Sauvegarde automatique (pas de bouton Appliquer separe, demande explicite de
       l'utilisateur) : declenchee par le choix dans la liste (SelectionChanged) ou par l'ajout
       d'une carte moddee. Ne fait rien si le champ est vide, deja a jour, verrouille (serveur en
       marche) ou pendant une repopulation programmatique de Load-ConfigFields (voir
       $script:SuppressArkMapAutoSave - sinon Items.Clear()/Text= plus haut redeclencherait une
       sauvegarde en boucle a chaque rechargement). #>
    if ($script:SuppressArkMapAutoSave) { return }
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $map = $ArkMapCombo.Text.Trim()
    if (-not $map) { return }
    $cfg = Get-GdSConfig
    # MapName finit tel quel dans la ligne de commande de lancement (entre guillemets, voir
    # GetStartCommand) ET dans un Join-Path pour localiser la sauvegarde ARK (voir
    # GetWorldSaveFiles) - un caractere de guillemet casserait la ligne de commande, un separateur
    # de chemin ou ".." pointerait Restore-GdSBackup (qui MIROITE le dossier cible) ailleurs que
    # le vrai dossier de sauvegarde ARK. Le champ etant editable (saisie libre pour les cartes
    # moddees), on valide plutot que de faire confiance a n'importe quelle frappe.
    if ($map -notmatch '^[A-Za-z0-9_]+$') {
        Show-Info "Nom de carte invalide : '$map'`n`nSeuls lettres, chiffres et underscore sont autorises (ex: LostColony_WP)."
        $script:SuppressArkMapAutoSave = $true
        $ArkMapCombo.Text = if ($cfg.PSObject.Properties['MapName']) { [string]$cfg.MapName } else { '' }
        $script:SuppressArkMapAutoSave = $false
        return
    }
    if ((Get-GdSServerStatus).Running) { return }
    if ($cfg.PSObject.Properties['MapName'] -and $cfg.MapName -eq $map) { return }
    if (-not (Show-Confirm "Changer la carte pour '$map' ? Un redemarrage du serveur sera necessaire pour appliquer le changement (les mondes des autres cartes ne sont pas affectes).")) {
        $script:SuppressArkMapAutoSave = $true
        $ArkMapCombo.Text = if ($cfg.PSObject.Properties['MapName']) { [string]$cfg.MapName } else { '' }
        $script:SuppressArkMapAutoSave = $false
        return
    }
    $cfg.MapName = $map
    Save-GdSConfig -Config $cfg
    Set-GlobalStatus "Carte changee pour '$map'. Redemarre le serveur pour appliquer."
    Load-ConfigFields
    $ArkMapStatusText.Text = (Get-GdST "Enregistre le $(Get-Date -Format 'HH:mm:ss')")
}

$ArkMapCombo.Add_SelectionChanged({ Invoke-Safe { Save-GdSArkMapSelection } 'Changement de carte' })

$BtnAddArkMap.Add_Click({
    Invoke-Safe {
        $name = [Microsoft.VisualBasic.Interaction]::InputBox((Get-GdST 'Identifiant exact de la carte moddee (ex: LostColony_WP) :'), (Get-GdST 'Ajouter une carte non officielle'), '')
        $name = $name.Trim()
        if (-not $name) { return }
        if ($ArkMapCombo.Items -notcontains $name) { $ArkMapCombo.Items.Add($name) | Out-Null }
        $ArkMapCombo.Text = $name
        Save-GdSArkMapSelection
    } 'Ajout carte moddee'
})

# Cle de champ port -> protocole reseau (jamais compare TCP/UDP entre eux, voir Test-GdSPortConflict).
# Couvre les 3 jeux : ARK (Port/QueryPort/RCONPort), Palworld (PublicPort/QueryPort/RCONPort/
# RESTAPIPort), Farming Simulator (Port/WebPort).
$script:PortFieldProtocols = @{
    Port = 'UDP'; QueryPort = 'UDP'; RCONPort = 'TCP'
    PublicPort = 'UDP'; RESTAPIPort = 'TCP'; WebPort = 'TCP'
}

# Corrige un vrai bug trouve en audit (2026-09-09) : les champs Port/QueryPort/RCONPort du groupe
# "Reseau" (construits par Build-ConfigFields) n'avaient JAMAIS ete relies a un bouton Enregistrer -
# Read-GdSDynamicFieldValues et WriteConfigFields existaient deja mais n'etaient appeles nulle
# part, donc modifier un port ici ne faisait litteralement rien. Verifie les conflits de port
# CROISES TOUS JEUX avant d'ecrire quoi que ce soit (voir Test-GdSPortConflict).
$BtnSaveConfigFields.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $activeName = Get-GdSActiveServerName
        $values = Read-GdSDynamicFieldValues -Fields $script:ConfigFieldDefs -Controls $script:ConfigControls

        $conflicts = New-Object System.Collections.Generic.List[string]
        foreach ($key in $values.Keys) {
            if (-not $script:PortFieldProtocols.Contains($key)) { continue }
            $portVal = 0
            if (-not [int]::TryParse($values[$key], [ref]$portVal)) { continue }
            $protocol = $script:PortFieldProtocols[$key]
            $hits = Test-GdSPortConflict -Port $portVal -Protocol $protocol -ExcludeProfile $activeName
            foreach ($h in $hits) {
                $conflicts.Add("- $key = $portVal deja utilise par '$($h.Profile)' (champ $($h.Field), $protocol)")
            }
        }
        if ($conflicts.Count -gt 0) {
            Show-Info "Enregistrement annule - port(s) en conflit avec un autre profil :`n`n$($conflicts.ToArray() -join "`n")"
            return
        }

        & (Get-GdSGameAdapter).WriteConfigFields $cfg $values
        $ConfigFieldsStatusText.Text = (Get-GdST "Enregistre le $(Get-Date -Format 'HH:mm:ss')")
        Set-GlobalStatus "Configuration enregistree. Redemarre le serveur pour appliquer les changements."
        Load-ConfigFields
    } 'Enregistrement configuration (Reseau/General)'
})

$BtnSaveRawConfig.Add_Click({
    if (-not (Show-Confirm "Ecraser la ligne de configuration complete avec le texte ci-dessous ?")) { return }
    Invoke-Safe {
        Set-PalWorldSettingsRawLine -Line $ConfigRawText.Text | Out-Null
        Set-GlobalStatus 'Configuration (avancee) enregistree. Redemarre le serveur pour appliquer les changements.'
        Load-ConfigFields
    } 'Enregistrement config avance'
})

$BtnLoadArkIniFiles.Add_Click({ Invoke-Safe { Load-ArkIniFiles } 'Chargement fichiers ini ARK' })

$BtnApplyArkStackOverride.Add_Click({
    Invoke-Safe { Add-GdSArkStackOverrideFromUi } 'Assistant stack ARK'
})
$ArkStackItemList.Add_MouseDoubleClick({ Invoke-Safe { Add-GdSArkStackOverrideFromUi } 'Assistant stack ARK' })

$BtnDisableArkEngram.Add_Click({
    Invoke-Safe { Disable-GdSArkEngramFromUi } 'Desactivation engramme ARK'
})

$BtnRestoreArkEngram.Add_Click({
    Invoke-Safe { Restore-GdSArkEngramFromUi } 'Retrait restriction engramme ARK'
})

$BtnApplyArkStatMultiplier.Add_Click({
    Invoke-Safe { Add-GdSArkStatMultiplierFromUi } 'Assistant stats ARK'
})

$BtnSaveArkIniFiles.Add_Click({
    if (-not (Show-Confirm "Ecraser GameUserSettings.ini et Game.ini avec le texte ci-dessous ? Une sauvegarde horodatee est creee avant. Redemarrage du serveur requis pour appliquer.")) { return }
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $guPath = Get-GdSArkIniPath -Cfg $cfg
        $gamePath = Get-GdSArkGameIniPath -Cfg $cfg
        Save-GdSWholeIniFiles -Files @(
            @{Path=$guPath; Text=$ArkGameUserSettingsText.Text},
            @{Path=$gamePath; Text=$ArkGameIniText.Text}
        ) -StatusMessage 'GameUserSettings.ini et Game.ini enregistres'
        Load-ConfigFields
    } 'Enregistrement fichiers ini ARK'
})

$BtnOpenArkConfigFolder.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $folder = Split-Path -Parent (Get-GdSArkIniPath -Cfg $cfg)
        if (-not (Test-Path -LiteralPath $folder)) { Show-Info "Dossier introuvable (serveur jamais demarre) : $folder"; return }
        Start-Process explorer.exe $folder
    } 'Ouverture dossier de configuration ARK'
})

function Invoke-GdSArkIniSearch {
    <# Recherche le texte saisi dans les deux editeurs .ini (GameUserSettings.ini puis Game.ini).
       Chaque appel va a l'occurrence suivante (cycle) : selection + defilement jusqu'a la ligne. #>
    $term = [string]$ArkIniSearchBox.Text
    if ($term.Length -eq 0) { $ArkIniSearchStatus.Text = ''; return }
    $boxes = @($ArkGameUserSettingsText, $ArkGameIniText)
    $names = @('GameUserSettings.ini', 'Game.ini')
    if ($script:ArkIniSearchTerm -ne $term) { $script:ArkIniSearchTerm = $term; $script:ArkIniSearchBoxIdx = 0; $script:ArkIniSearchFrom = 0 }
    $cmp = [System.StringComparison]::OrdinalIgnoreCase
    # Ordre d'essai : position courante, puis l'autre fichier depuis le debut, puis retour au debut du fichier courant (boucle).
    $tries = @(@{ b = $script:ArkIniSearchBoxIdx; start = $script:ArkIniSearchFrom })
    for ($k = 1; $k -lt $boxes.Count; $k++) { $tries += @{ b = (($script:ArkIniSearchBoxIdx + $k) % $boxes.Count); start = 0 } }
    $tries += @{ b = $script:ArkIniSearchBoxIdx; start = 0 }
    foreach ($t in $tries) {
        $text = [string]$boxes[$t.b].Text
        $s = [int]$t.start; if ($s -gt $text.Length) { $s = 0 }
        $idx = $text.IndexOf($term, $s, $cmp)
        if ($idx -ge 0) {
            $tb = $boxes[$t.b]
            $tb.Focus() | Out-Null
            $tb.Select($idx, $term.Length)
            $line = ($text.Substring(0, $idx) -split "`n").Count
            $tb.ScrollToLine([Math]::Max(0, $line - 1))
            $script:ArkIniSearchBoxIdx = $t.b
            $script:ArkIniSearchFrom = $idx + $term.Length
            $ArkIniSearchStatus.Text = (Get-GdST "Trouve dans $($names[$t.b]) - ligne $line")
            return
        }
    }
    $script:ArkIniSearchBoxIdx = 0; $script:ArkIniSearchFrom = 0
    $ArkIniSearchStatus.Text = (Get-GdST ('Aucun resultat pour "{0}"' -f $term))
}

$BtnArkIniSearch.Add_Click({ Invoke-Safe { Invoke-GdSArkIniSearch } 'Recherche dans les fichiers ini ARK' })
$ArkIniSearchBox.Add_KeyDown({ if ($_.Key -eq 'Return') { $_.Handled = $true; Invoke-Safe { Invoke-GdSArkIniSearch } 'Recherche dans les fichiers ini ARK' } })

$BtnAddArkSetting.Add_Click({ Invoke-Safe { Add-GdSArkSettingFromUi } 'Ajout reglage ARK' })
$ArkSettingList.Add_MouseDoubleClick({ Invoke-Safe { Add-GdSArkSettingFromUi } 'Ajout reglage ARK' })

$BtnLoadConanIniFiles.Add_Click({ Invoke-Safe { Load-ConanIniFiles } 'Chargement fichiers ini Conan' })

$BtnSaveConanIniFiles.Add_Click({
    if (-not (Show-Confirm "Ecraser Engine.ini, Game.ini et ServerSettings.ini avec le texte ci-dessous ? Une sauvegarde horodatee est creee avant. Redemarrage du serveur requis pour appliquer.")) { return }
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $enginePath = Get-GdSConanEngineIniPath -Cfg $cfg
        $gamePath = Get-GdSConanGameIniPath -Cfg $cfg
        $settingsPath = Get-GdSConanServerSettingsIniPath -Cfg $cfg
        Save-GdSWholeIniFiles -Files @(
            @{Path=$enginePath; Text=$ConanEngineIniText.Text},
            @{Path=$gamePath; Text=$ConanGameIniText.Text},
            @{Path=$settingsPath; Text=$ConanServerSettingsIniText.Text}
        ) -StatusMessage 'Engine.ini, Game.ini et ServerSettings.ini enregistres'
        Load-ConfigFields
    } 'Enregistrement fichiers ini Conan'
})

# ===========================================================================
# Mods
# ===========================================================================

function Refresh-ModsUI {
    if ((Get-GdSActiveGameName) -ne 'Palworld') {
        $ModsGrid.ItemsSource = @()
        return
    }
    $m = Get-PalModSettings
    $ModsEnabledCheck.IsChecked = ($m['bGlobalEnableMod'] -eq 'True')
    $WorkshopRootDirText.Text = $m['WorkshopRootDir']

    $items = Get-PalModsFolderItems | ForEach-Object {
        [PSCustomObject]@{
            Name         = $_.Name
            TypeLabel    = if ($_.IsFolder) { 'Dossier' } else { 'Fichier' }
            SizeKB       = $_.SizeKB
            LastModified = $_.LastModified.ToString('yyyy-MM-dd HH:mm')
            FullName     = $_.FullName
        }
    }
    $ModsGrid.ItemsSource = @($items)
}

$BtnSaveModSettings.Add_Click({
    Invoke-Safe {
        Set-PalModSettings -Enabled ([bool]$ModsEnabledCheck.IsChecked) -WorkshopRootDir $WorkshopRootDirText.Text
        Set-GlobalStatus 'Parametres de mods enregistres. Redemarre le serveur pour appliquer.'
        Refresh-ModsUI
    } 'Enregistrement mods'
})

$BtnOpenModsFolder.Add_Click({ Invoke-Safe { Start-Process explorer.exe (Get-GdSConfig).ModsDir } 'Ouverture dossier mods' })

function Refresh-RustPluginsUI {
    <# Equivalent Rust de Refresh-ModsUI (panneau droit de l'onglet Mods, "Plugins installes") -
       liste oxide\plugins\*.cs via Get-GdSRustInstalledPlugins. Vide silencieusement pour tout
       autre jeu, meme motif que Refresh-ModsUI pour Palworld. #>
    if ((Get-GdSActiveGameName) -ne 'Rust') {
        $RustInstalledPluginsGrid.ItemsSource = @()
        return
    }
    $cfg = Get-GdSConfig
    # Assignation directe D'ABORD (jamais un pipe direct sur l'appel de fonction) :
    # Get-GdSRustInstalledPlugins protege son retour avec une virgule unaire, ce qui fait que
    # PIPER directement son appel ("Get-GdSRustInstalledPlugins ... | ForEach-Object {...}") ne
    # fournirait qu'UNE seule iteration avec $_ = le tableau entier, pas un $_ par plugin - meme
    # piege que @() autour de l'appel (voir Get-GdSRustInstalledPlugins et son test). Une fois
    # capture dans une variable normale, la re-piper vers ForEach-Object fonctionne correctement.
    $installed = Get-GdSRustInstalledPlugins -Cfg $cfg
    $items = @($installed | ForEach-Object {
        [PSCustomObject]@{
            Name         = $_.Name
            Statut       = if ($_.Enabled) { 'Actif' } else { 'Desactive' }
            Enabled      = $_.Enabled
            SizeKB       = $_.SizeKB
            LastModified = $_.LastModified.ToString('yyyy-MM-dd HH:mm')
            FullName     = $_.FullName
        }
    })
    $RustInstalledPluginsGrid.ItemsSource = $items
    Refresh-RustPluginConfigListUI
}

function Refresh-RustPluginConfigListUI {
    <# Repeuple le ComboBox de l'editeur de config plugin (oxide\config\*.json) - separe de
       Refresh-RustPluginsUI (qui liste les .cs sous oxide\plugins\) car un plugin desactive garde
       sa config existante consultable/editable meme s'il n'apparait plus comme "actif". #>
    if ((Get-GdSActiveGameName) -ne 'Rust') {
        $RustPluginConfigCombo.ItemsSource = @()
        return
    }
    $cfg = Get-GdSConfig
    $configs = Get-GdSRustPluginConfigFiles -Cfg $cfg
    $previous = $RustPluginConfigCombo.SelectedItem
    $names = @($configs | ForEach-Object { $_.Name } | Sort-Object)
    $RustPluginConfigCombo.ItemsSource = $names
    if ($previous -and ($names -contains $previous)) { $RustPluginConfigCombo.SelectedItem = $previous }
}

$BtnRefreshRustPlugins.Add_Click({ Invoke-Safe { Refresh-RustPluginsUI } 'Actualisation plugins Rust' })

$BtnRefreshRustPluginConfigList.Add_Click({ Invoke-Safe { Refresh-RustPluginConfigListUI } 'Actualisation liste config plugins Rust' })

$BtnLoadRustPluginConfig.Add_Click({
    Invoke-Safe {
        $name = $RustPluginConfigCombo.SelectedItem
        if (-not $name) { Show-Info 'Choisis un plugin dans la liste (Actualiser la liste si elle est vide).'; return }
        $cfg = Get-GdSConfig
        # Assignation directe D'ABORD (jamais un pipe direct sur l'appel de fonction) : meme piege
        # de double-encapsulation que Get-GdSRustInstalledPlugins - Get-GdSRustPluginConfigFiles
        # protege son retour avec une virgule unaire, donc piper directement son appel dans
        # Where-Object livre TOUT le tableau comme $_ (member enumeration sur .Name/.FullName), ce
        # qui chargeait le contenu concatene de TOUS les fichiers de config peu importe le plugin
        # choisi (bug reel 2026-09-13 signale par l'utilisateur : un seul plugin "ouvrait" vraiment).
        $configFiles = Get-GdSRustPluginConfigFiles -Cfg $cfg
        $match = $configFiles | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if (-not $match) { Show-Info "Fichier de config introuvable pour '$name' (actualise la liste)."; return }
        $RustPluginConfigJsonText.Text = Get-Content -LiteralPath $match.FullName -Raw
        Set-GlobalStatus "Config de '$name' chargee depuis oxide\config\$name.json"
    } 'Chargement config plugin Rust'
})

$BtnSaveRustPluginConfig.Add_Click({
    Invoke-Safe {
        $name = $RustPluginConfigCombo.SelectedItem
        if (-not $name) { Show-Info 'Choisis un plugin dans la liste avant d''enregistrer.'; return }

        # Garde-fou explicitement demande par l'utilisateur (2026-09-13) : ecrire la config d'un
        # plugin pendant que le serveur tourne peut etre ecrase au prochain "oxide.save" automatique
        # d'Oxide, ou lu a moitie si le plugin est en train de la relire - on bloque plutot que de
        # laisser un edit silencieusement perdu ou incoherent.
        $activeName = Get-GdSActiveServerName
        $status = Get-GdSServerStatusFor -ServerName $activeName
        if ($status.Running) {
            Show-Info "Le serveur doit etre ARRETE pour modifier la config d'un plugin en toute securite (sinon Oxide peut l'ecraser tout seul). Arrete le serveur (onglet Dashboard) puis reessaie."
            return
        }

        try {
            $RustPluginConfigJsonText.Text | ConvertFrom-Json | Out-Null
        } catch {
            Show-Info "Le contenu n'est pas du JSON valide, rien n'a ete enregistre : $($_.Exception.Message)"
            return
        }

        $cfg = Get-GdSConfig
        # Meme piege de double-encapsulation qu'au chargement (voir BtnLoadRustPluginConfig) :
        # assignation directe D'ABORD, jamais un pipe direct sur l'appel de fonction.
        $configFiles = Get-GdSRustPluginConfigFiles -Cfg $cfg
        $match = $configFiles | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if (-not $match) { Show-Info "Fichier de config introuvable pour '$name' (actualise la liste)."; return }
        if (-not (Show-Confirm "Ecraser la config de '$name' avec le texte ci-dessous ? Une sauvegarde horodatee est creee avant.")) { return }

        Save-GdSWholeIniFiles -Files @(@{ Path = $match.FullName; Text = $RustPluginConfigJsonText.Text }) -StatusMessage "Config de '$name' enregistree"
    } 'Enregistrement config plugin Rust'
})

$BtnOpenOxidePluginsFolder.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $pluginsDir = Join-Path (Get-GdSOxideRootDir -Cfg $cfg) 'oxide\plugins'
        if (-not (Test-Path -LiteralPath $pluginsDir)) { Show-Info "Le dossier oxide\plugins n'existe pas encore (installe/lance d'abord Oxide au moins une fois)."; return }
        Start-Process explorer.exe $pluginsDir
    } 'Ouverture dossier plugins Oxide'
})

$BtnToggleRustPlugin.Add_Click({
    $sel = $RustInstalledPluginsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un plugin dans la liste.'; return }
    $newState = -not $sel.Enabled
    $verbe = if ($newState) { 'activer' } else { 'desactiver' }
    if (-not (Show-Confirm "Voulez-vous $verbe '$($sel.Name)' ? Le serveur devra recharger (oxide.reload) ou redemarrer pour que le changement soit pris en compte.")) { return }
    Invoke-Safe {
        $cfg = Get-GdSConfig
        Set-GdSRustPluginEnabled -Cfg $cfg -Name $sel.Name -Enabled $newState
        Refresh-RustPluginsUI
    } 'Activation/desactivation plugin Rust'
})

$BtnDeleteRustPlugin.Add_Click({
    $sel = $RustInstalledPluginsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un plugin dans la liste.'; return }
    if (-not (Show-Confirm "Supprimer '$($sel.Name)' du dossier oxide\plugins ? Le serveur devra recharger (oxide.reload) ou redemarrer pour que le changement soit pris en compte.")) { return }
    Invoke-Safe {
        Remove-Item -LiteralPath $sel.FullName -Force
        Refresh-RustPluginsUI
        Set-GlobalStatus "Plugin '$($sel.Name)' supprime de oxide\plugins."
    } 'Suppression plugin Rust'
})

function Refresh-ArkModsUI {
    <# Equivalent ARK de Refresh-RustPluginsUI (panneau droit de l'onglet Mods, "Mods installes") -
       liste les IDs CurseForge actifs/desactives via Get-GdSArkInstalledMods. Vide silencieusement
       pour tout autre jeu, meme motif que Refresh-RustPluginsUI pour Rust. #>
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') {
        $ArkInstalledModsGrid.ItemsSource = @()
        return
    }
    $cfg = Get-GdSConfig
    $installed = Get-GdSArkInstalledMods -Cfg $cfg
    $items = @($installed | ForEach-Object {
        [PSCustomObject]@{
            Id      = $_.Id
            Name    = $_.Name
            Statut  = if ($_.Enabled) { 'Actif' } else { 'Desactive' }
            Enabled = $_.Enabled
            Url     = $_.Url
        }
    })
    $ArkInstalledModsGrid.ItemsSource = $items
}

$BtnRefreshArkMods.Add_Click({ Invoke-Safe { Refresh-ArkModsUI } 'Actualisation mods ARK' })

# Pas de recherche integree (contrairement a Rust/umod.org) : l'API de recherche CurseForge
# (/v1/mods/search) exige une cle "3rd party" approuvee manuellement par l'equipe Overwolf
# (formulaire + 48-72h) - une cle auto-generee sur console.curseforge.com renvoie 403 (confirme
# par l'utilisateur le 2026-09-14). On ouvre juste la page de navigation dans le navigateur par
# defaut, l'utilisateur colle ensuite l'ID du mod trouve dans le champ ci-dessous.
$BtnBrowseArkCurseForge.Add_Click({
    Invoke-Safe {
        Start-Process 'https://www.curseforge.com/ark-survival-ascended/mods' | Out-Null
    } 'Ouverture de CurseForge'
})

# Meme comportement que pour les plugins Rust : ouvrir la page du mod deja installe pour le
# retrouver facilement (fonctionne seulement si une Url a ete saisie/memorisee a l'installation).
$ArkInstalledModsGrid.Add_MouseDoubleClick({
    $selected = $ArkInstalledModsGrid.SelectedItem
    if (-not $selected -or -not $selected.Url) { return }
    Invoke-Safe {
        Start-Process $selected.Url | Out-Null
    } 'Ouverture de la page du mod'
})

$BtnInstallArkModById.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    $id = $ArkModIdText.Text.Trim()
    if (-not $id -or $id -notmatch '^\d+$') { Show-Info "Entre l'ID numerique du mod (visible sous 'Project ID' sur sa page CurseForge)."; return }
    $name = $ArkModNameText.Text.Trim()
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $added = Install-GdSArkMod -Cfg $cfg -Id $id -Name $name
        if ($added) {
            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)
            $installedMatch = $installed | Where-Object { [string]$_.Id -eq [string]$id } | Select-Object -First 1
            $displayName = if ($installedMatch -and $installedMatch.Name -and [string]$installedMatch.Name -ne [string]$id) { [string]$installedMatch.Name } elseif ($name) { $name } else { "ID $id (nom pas encore connu)" }
            $ArkModInstallStatusText.Text = "Mod '$displayName' ajoute (ID $id)."
            Set-GlobalStatus "Mod '$displayName' ajoute au champ Mods - sera charge au prochain demarrage du serveur."
            $ArkModIdText.Text = ''
            $ArkModNameText.Text = ''
        } else {
            $ArkModInstallStatusText.Text = (Get-GdST "L'ID $id est deja installe (actif ou desactive).")
        }
        Refresh-ArkModsUI
    } 'Installation mod CurseForge ARK'
})

$BtnToggleArkMod.Add_Click({
    $sel = $ArkInstalledModsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un mod dans la liste.'; return }
    $newState = -not $sel.Enabled
    $verbe = if ($newState) { 'activer' } else { 'desactiver' }
    if (-not (Show-Confirm "Voulez-vous $verbe '$($sel.Name)' ? Le serveur devra redemarrer pour que le changement soit pris en compte.")) { return }
    Invoke-Safe {
        $cfg = Get-GdSConfig
        Set-GdSArkModEnabled -Cfg $cfg -Id $sel.Id -Enabled $newState
        Refresh-ArkModsUI
    } 'Activation/desactivation mod ARK'
})

$BtnDeleteArkMod.Add_Click({
    $sel = $ArkInstalledModsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un mod dans la liste.'; return }
    if (-not (Show-Confirm "Retirer '$($sel.Name)' de ce serveur ? Le serveur devra redemarrer pour que le changement soit pris en compte.")) { return }
    Invoke-Safe {
        $cfg = Get-GdSConfig
        Remove-GdSArkMod -Cfg $cfg -Id $sel.Id
        Refresh-ArkModsUI
        Set-GlobalStatus "Mod '$($sel.Name)' retire de ce serveur."
    } 'Suppression mod ARK'
})

function Show-ArkModSyncDialog {
    <# "Synchroniser vers d'autres serveurs" (onglet Mods ARK) : la SOURCE est le serveur actif ; on coche
       ses mods puis les serveurs ARK cibles. Ajout seulement (voir Sync-GdSArkModsToServers) - rien n'est
       retire d'une cible, et les serveurs deja lances devront redemarrer pour charger les mods. #>
    $sourceName = Get-GdSActiveServerName
    $sourceCfg = Get-GdSConfigFor -ServerName $sourceName
    $mods = @(Get-GdSArkInstalledMods -Cfg $sourceCfg)
    if ($mods.Count -eq 0) { Show-Info "Le serveur '$sourceName' n'a aucun mod a synchroniser."; return }
    $targets = @(Get-GdSArkModsSyncTargets -SourceServer $sourceName)
    if ($targets.Count -eq 0) { Show-Info "Aucun autre serveur ARK Ascended n'est disponible comme cible."; return }

    [xml]$dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Synchroniser les mods vers d'autres serveurs" Height="620" Width="840"
        WindowStartupLocation="CenterOwner" ResizeMode="CanResizeWithGrip"
        Background="#10140f" FontSize="13">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Name="ModSyncIntroText" TextWrapping="Wrap" Foreground="#eef2ee" Margin="0,0,0,10"/>
        <Grid Grid.Row="1">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="16"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <Grid Grid.Column="0">
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Name="ModSyncModsTitle" FontWeight="Bold" Foreground="#7ed957" Margin="0,0,0,6"/>
                <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,6">
                    <Button Name="BtnSyncModsAll" Content="Tout cocher" Padding="8,3" Margin="0,0,6,0"/>
                    <Button Name="BtnSyncModsNone" Content="Tout decocher" Padding="8,3"/>
                </StackPanel>
                <Border Grid.Row="2" BorderBrush="#33413a" BorderThickness="1" Background="#1c2620">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel Name="SyncModsPanel" Margin="8"/>
                    </ScrollViewer>
                </Border>
            </Grid>
            <Grid Grid.Column="2">
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Text="Serveurs cibles" FontWeight="Bold" Foreground="#7ed957" Margin="0,0,0,6"/>
                <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,6">
                    <Button Name="BtnSyncTargetsAll" Content="Tous" Padding="8,3" Margin="0,0,6,0"/>
                    <Button Name="BtnSyncTargetsNone" Content="Aucun" Padding="8,3"/>
                </StackPanel>
                <Border Grid.Row="2" BorderBrush="#33413a" BorderThickness="1" Background="#1c2620">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel Name="SyncTargetsPanel" Margin="8"/>
                    </ScrollViewer>
                </Border>
            </Grid>
        </Grid>
        <CheckBox Grid.Row="2" Name="SyncAlignStateCheck" Foreground="#eef2ee" Margin="0,12,0,0"
                  Content="Aligner aussi l'etat actif / desactive des mods deja presents sur les serveurs cibles"/>
        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button Name="BtnSyncClose" Content="Fermer" Padding="10,6" Margin="0,0,10,0"/>
            <Button Name="BtnSyncRun" Content="Synchroniser" Padding="10,6" FontWeight="Bold" Background="#7ed957" Foreground="#10140f"/>
        </StackPanel>
    </Grid>
</Window>
'@
    Invoke-GdSLocalizeXaml -Xaml $dlgXaml
    Invoke-GdSThemeXaml -Xaml $dlgXaml
    $dlgReader = New-Object System.Xml.XmlNodeReader $dlgXaml
    $dlg = [Windows.Markup.XamlReader]::Load($dlgReader)
    $dlg.Owner = $window

    $introText = $dlg.FindName('ModSyncIntroText')
    $modsTitle = $dlg.FindName('ModSyncModsTitle')
    $modsPanel = $dlg.FindName('SyncModsPanel')
    $targetsPanel = $dlg.FindName('SyncTargetsPanel')
    $alignCheck = $dlg.FindName('SyncAlignStateCheck')
    $btnModsAll = $dlg.FindName('BtnSyncModsAll')
    $btnModsNone = $dlg.FindName('BtnSyncModsNone')
    $btnTargetsAll = $dlg.FindName('BtnSyncTargetsAll')
    $btnTargetsNone = $dlg.FindName('BtnSyncTargetsNone')
    $btnClose = $dlg.FindName('BtnSyncClose')
    $btnRun = $dlg.FindName('BtnSyncRun')

    $introText.Text = (Get-GdST "Source : '$sourceName'. Coche les mods a copier, puis les serveurs qui doivent les recevoir. Ajout seulement : rien n'est retire des serveurs cibles, l'ordre et l'etat (actif / desactive) des mods de la source sont repris. Un serveur deja lance devra redemarrer pour charger les nouveaux mods.")
    $modsTitle.Text = (Get-GdST "Mods de '$sourceName'")

    foreach ($m in $mods) {
        $cb = New-Object System.Windows.Controls.CheckBox
        $label = if ($m.Name -and [string]$m.Name -ne [string]$m.Id) { "$($m.Name)  (ID $($m.Id))" } else { "ID $($m.Id)" }
        if (-not $m.Enabled) { $label += '  - desactive' }
        $cb.Content = $label
        $cb.Tag = [string]$m.Id
        $cb.Foreground = (Get-GdSThemeColor '#eef2ee' -Role Foreground)
        $cb.Margin = '0,0,0,4'
        [void]$modsPanel.Children.Add($cb)
    }
    foreach ($t in $targets) {
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = (Get-GdST $(if ($t.Running) { "$($t.Name)  - en marche (redemarrage requis)" } else { "$($t.Name)  - arrete" }))
        $cb.Tag = [string]$t.Name
        $cb.Foreground = (Get-GdSThemeColor '#eef2ee' -Role Foreground)
        $cb.Margin = '0,0,0,4'
        [void]$targetsPanel.Children.Add($cb)
    }

    $btnModsAll.Add_Click({ foreach ($c in $modsPanel.Children) { $c.IsChecked = $true } })
    $btnModsNone.Add_Click({ foreach ($c in $modsPanel.Children) { $c.IsChecked = $false } })
    $btnTargetsAll.Add_Click({ foreach ($c in $targetsPanel.Children) { $c.IsChecked = $true } })
    $btnTargetsNone.Add_Click({ foreach ($c in $targetsPanel.Children) { $c.IsChecked = $false } })
    $btnClose.Add_Click({ $dlg.Close() })
    $btnRun.Add_Click({
        $ids = @($modsPanel.Children | Where-Object { $_.IsChecked } | ForEach-Object { [string]$_.Tag })
        $names = @($targetsPanel.Children | Where-Object { $_.IsChecked } | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -eq 0) { Show-Info 'Coche au moins un mod a copier.'; return }
        if ($names.Count -eq 0) { Show-Info 'Coche au moins un serveur cible.'; return }
        $liveNames = @($targets | Where-Object { $_.Running -and $names -contains $_.Name } | ForEach-Object { $_.Name })
        $confirmText = "Copier $($ids.Count) mod(s) depuis '$sourceName' vers $($names.Count) serveur(s) ?`n`nCibles : $($names -join ', ')`n`nAjout seulement : rien n'est retire. Chaque profil modifie est sauvegarde (config.json.bak_...)."
        if ($liveNames.Count -gt 0) { $confirmText += "`n`nDeja en marche (a redemarrer ensuite) : $($liveNames -join ', ')." }
        if (-not (Show-Confirm $confirmText)) { return }
        Invoke-Safe {
            $results = @(Sync-GdSArkModsToServers -SourceServer $sourceName -ModIds $ids -TargetServers $names -AlignState:([bool]$alignCheck.IsChecked))
            $lines = foreach ($r in $results) {
                switch ($r.Status) {
                    'Updated' {
                        $parts = @()
                        if (@($r.Added).Count -gt 0) { $parts += "$(@($r.Added).Count) ajoute(s)" }
                        if (@($r.StateChanged).Count -gt 0) { $parts += "$(@($r.StateChanged).Count) etat(s) aligne(s)" }
                        if (@($r.AlreadyPresent).Count -gt 0) { $parts += "$(@($r.AlreadyPresent).Count) deja present(s)" }
                        "OK  $($r.ServerName) : $($parts -join ', ') - $($r.Message)"
                    }
                    'Unchanged' { "=   $($r.ServerName) : deja a jour ($(@($r.AlreadyPresent).Count) mod(s) deja present(s))." }
                    'Skipped'   { "-   $($r.ServerName) : ignore - $($r.Message)" }
                    default     { "ERREUR  $($r.ServerName) : $($r.Message)" }
                }
            }
            $updated = @($results | Where-Object { $_.Status -eq 'Updated' }).Count
            $failed = @($results | Where-Object { $_.Status -eq 'Error' }).Count
            Set-GlobalStatus "Synchro des mods : $updated serveur(s) modifie(s), $failed erreur(s)." ($failed -gt 0)
            Show-Info ("Synchronisation terminee :`n`n" + ($lines -join "`n"))
            $dlg.Close()
        } 'Synchronisation des mods ARK'
    })

    [void]$dlg.ShowDialog()
    Refresh-ArkModsUI
}

$BtnSyncArkMods.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    # Pas d'Invoke-Safe autour de la fenetre modale : il laisserait le curseur "sablier" et la barre
    # d'activite affiches pendant toute la duree du dialogue (la synchro elle-meme passe par Invoke-Safe).
    try {
        Show-ArkModSyncDialog
    } catch {
        Set-GlobalStatus "Erreur (Synchronisation des mods ARK): $($_.Exception.Message)" $true
        Show-Info "Erreur (Synchronisation des mods ARK):`n$($_.Exception.Message)"
    }
})

$BtnDeleteModItem.Add_Click({
    $sel = $ModsGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un element dans la liste.'; return }
    if (-not (Show-Confirm "Supprimer '$($sel.Name)' du dossier Mods ?")) { return }
    Invoke-Safe {
        Remove-Item -LiteralPath $sel.FullName -Recurse -Force
        Refresh-ModsUI
        Set-GlobalStatus 'Element supprime du dossier Mods.'
    } 'Suppression mod'
})

$BtnRefreshMods.Add_Click({ Invoke-Safe { Refresh-ModsUI } 'Actualisation mods' })

# ===========================================================================
# Joueurs
# ===========================================================================

function Set-PlayersColumn {
    <# Largeur en pixels (-Width), ou automatique selon le contenu ET l'en-tete (-Width 0), et visibilite.
       Les largeurs fixes d'avant coupaient le texte des colonnes ARK (EOS = 32 caracteres, IP + heure...). #>
    param([int]$Index, [string]$Header, [double]$Width, [bool]$Visible = $true)
    $col = $PlayersGrid.Columns[$Index]
    $col.Header = (Get-GdST $Header)
    $col.Width = if ($Width -gt 0) { New-Object System.Windows.Controls.DataGridLength -ArgumentList $Width } else { [System.Windows.Controls.DataGridLength]::Auto }
    $col.Visibility = if ($Visible) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
}

function Update-PlayersColumnsUI {
    $game = Get-GdSActiveGameName
    if (-not $PlayersGrid -or $PlayersGrid.Columns.Count -lt 6) { return }
    if ($game -eq 'Palworld') {
        Set-PlayersColumn -Index 1 -Header 'Niveau' -Width 70
        Set-PlayersColumn -Index 2 -Header 'Emplacement (X, Y)' -Width 180
        Set-PlayersColumn -Index 3 -Header 'Ping (ms)' -Width 90
        Set-PlayersColumn -Index 4 -Header 'Steam ID' -Width 170
        Set-PlayersColumn -Index 5 -Header 'ID joueur' -Width 200
    } elseif ($game -eq 'ArkAscended') {
        # 'Personnage' (lu seulement dans les lignes de chat, donc vide pour qui n'a pas parle) et
        # 'Plateforme' (toujours 'None' sur ASA/EOS) n'apportaient rien : retires de la vue.
        Set-PlayersColumn -Index 1 -Header 'Personnage' -Width 70 -Visible $false
        Set-PlayersColumn -Index 2 -Header 'IP' -Width 0
        Set-PlayersColumn -Index 3 -Header 'Derniere activite (UTC)' -Width 0
        Set-PlayersColumn -Index 4 -Header 'EOS ID' -Width 0
        Set-PlayersColumn -Index 5 -Header 'Profil save' -Width 0
    } else {
        Set-PlayersColumn -Index 1 -Header 'Info 1' -Width 70
        Set-PlayersColumn -Index 2 -Header 'Info 2' -Width 180
        Set-PlayersColumn -Index 3 -Header 'Info 3' -Width 90
        Set-PlayersColumn -Index 4 -Header 'ID connexion' -Width 170
        Set-PlayersColumn -Index 5 -Header 'ID joueur' -Width 200
    }
}

function Get-PlayerDisplayValue {
    param($Player, [string[]]$Names, [string]$Default = '-')
    foreach ($name in $Names) {
        if ($Player.PSObject.Properties[$name] -and -not [string]::IsNullOrWhiteSpace([string]$Player.$name)) {
            return [string]$Player.$name
        }
    }
    $Default
}

function Refresh-PlayersUI {
    Update-PlayersColumnsUI
    # Palworld : API REST, plus riche (niveau/position/ping en plus du nom/ID) - conservee telle
    # quelle. Tout autre jeu (ARK...) : passe par l'adaptateur generique (Get-GdSServerPlayers),
    # puis affiche les champs enrichis que l'adaptateur sait fournir (ARK : logs connexion/chat et
    # presence du .arkprofile), tout en gardant UserId comme identifiant kick/ban.
    if ((Get-GdSActiveGameName) -eq 'Palworld') {
        try {
            # Serveur arrete : pas d'appel reseau du tout (meme garde que Get-GdSServerPlayers
            # pour les autres jeux, jamais applique ici avant le 2026-10-12 - trouve en auditant
            # le delai signale au changement de serveur. Un process Palworld "zombie" - port
            # ouvert mais ne repondant pas - reste possible et paiera le TimeoutSec ci-dessous,
            # mais le cas le plus courant (serveur simplement arrete) ne paie plus rien).
            if (-not (Get-GdSServerStatus).Running) { throw 'Serveur arrete.' }
            # -TimeoutSec court : c'est LE chemin reellement sonde a chaque tick du minuteur (3s)
            # pour Palworld (contrairement a GameAdapters.Palworld.GetPlayers, deja raccourci le
            # 2026-08-30 mais jamais appele ici - trouve en reaudit du meme jour). Sans ca, le
            # delai par defaut de Invoke-PalApi (15s) s'appliquait toujours sur ce chemin precis.
            $resp = Invoke-PalApi -Endpoint 'players' -TimeoutSec 5
        } catch {
            $PlayersGrid.ItemsSource = @()
            $PlayersSummaryText.Text = (Get-GdST "Joueurs en ligne: - (API indisponible: $($_.Exception.Message))")
            $OnlinePlayersBadgeText.Text = '-'
            $TopPlayersCountText.Text = '-'
            return
        }
        $display = @($resp.players) | ForEach-Object {
            [PSCustomObject]@{
                Name     = $_.name
                Level    = $_.level
                Location = "{0:0}, {1:0}" -f [double]$_.location_x, [double]$_.location_y
                Ping     = [math]::Round([double]$_.ping)
                UserId   = $_.userId
                PlayerId = $_.playerId
            }
        }
    } else {
        try {
            $players = @(Get-GdSServerPlayers)
        } catch {
            $PlayersGrid.ItemsSource = @()
            $PlayersSummaryText.Text = (Get-GdST "Joueurs en ligne: - ($($_.Exception.Message))")
            $OnlinePlayersBadgeText.Text = '-'
            $TopPlayersCountText.Text = '-'
            return
        }
        if ((Get-GdSActiveGameName) -eq 'ArkAscended') {
            # Vue ARK : Nom / IP / derniere activite (heure UTC du log, reformatee) / EOS ID / profil save.
            # Une colonne = une info, pour que 'Copier la ligne' donne un resultat propre.
            $display = $players | ForEach-Object {
                $lastSeen = Get-PlayerDisplayValue -Player $_ -Names @('LastSeen') -Default '-'
                if ($lastSeen -match '^(\d{4})\.(\d{2})\.(\d{2})_(\d{2})\.(\d{2})\.(\d{2})$') {
                    $lastSeen = "{0}-{1}-{2} {3}:{4}:{5}" -f $Matches[1], $Matches[2], $Matches[3], $Matches[4], $Matches[5], $Matches[6]
                }
                [PSCustomObject]@{
                    Name     = Get-PlayerDisplayValue -Player $_ -Names @('Name')
                    Level    = ''
                    Location = Get-PlayerDisplayValue -Player $_ -Names @('IpAddress')
                    Ping     = $lastSeen
                    UserId   = Get-PlayerDisplayValue -Player $_ -Names @('UserId')
                    # Vrai nom du fichier profil (<EOS>.arkprofile), facile a chercher sur le disque.
                    PlayerId = Get-PlayerDisplayValue -Player $_ -Names @('ProfileId', 'PlayerId')
                }
            }
        } else {
            $display = $players | ForEach-Object {
                $lastSeen = Get-PlayerDisplayValue -Player $_ -Names @('LastSeen') -Default ''
                $ip = Get-PlayerDisplayValue -Player $_ -Names @('IpAddress') -Default ''
                $location = if ($ip -and $lastSeen) { "$ip / $lastSeen" } elseif ($ip) { $ip } elseif ($lastSeen) { $lastSeen } else { Get-PlayerDisplayValue -Player $_ -Names @('Location') }
                [PSCustomObject]@{
                    Name     = Get-PlayerDisplayValue -Player $_ -Names @('Name')
                    Level    = Get-PlayerDisplayValue -Player $_ -Names @('Character', 'Level')
                    Location = $location
                    Ping     = Get-PlayerDisplayValue -Player $_ -Names @('Platform', 'Ping')
                    UserId   = Get-PlayerDisplayValue -Player $_ -Names @('UserId')
                    PlayerId = Get-PlayerDisplayValue -Player $_ -Names @('ProfileId', 'PlayerId')
                }
            }
        }
    }
    # Le rafraichissement automatique remplace ItemsSource, ce qui efface la selection : on la retrouve
    # par identifiant, sinon impossible de copier/exclure un joueur avant le prochain tick.
    $previousUserId = if ($PlayersGrid.SelectedItem) { [string]$PlayersGrid.SelectedItem.UserId } else { '' }
    $PlayersGrid.ItemsSource = @($display)
    if ($previousUserId) {
        $stillThere = @($display) | Where-Object { [string]$_.UserId -eq $previousUserId } | Select-Object -First 1
        if ($stillThere) { $PlayersGrid.SelectedItem = $stillThere }
    }
    $displayCount = @($display).Count
    if ((Get-GdSActiveGameName) -ne 'Palworld') {
        $countFromAdapter = Get-GdSServerPlayerCount
        if ($null -ne $countFromAdapter) { $displayCount = [int]$countFromAdapter }
    }
    $PlayersSummaryText.Text = (Get-GdST "Joueurs en ligne: $displayCount")
    $OnlinePlayersBadgeText.Text = [string]$displayCount
    $TopPlayersCountText.Text = [string]$displayCount
}

function Test-PlayersAutoRefreshEnabled {
    <# Conan bannit temporairement les connexions RCON trop rapprochees ("karma system").
       Le bouton Actualiser reste disponible; seul le polling automatique de 3s est coupe. #>
    (Get-GdSActiveGameName) -ne 'ConanExiles'
}

function Get-PalKickBanReason {
    $t = $PlayerKickBanReasonText.Text
    if ([string]::IsNullOrWhiteSpace($t) -or $t -eq 'Raison (optionnel)') { return '' }
    return $t
}

$BtnRefreshPlayers.Add_Click({ Invoke-Safe { Refresh-PlayersUI } 'Actualisation joueurs' })

function ConvertTo-PlayersClipboardText {
    <# Texte tabule (en-tetes + lignes) des colonnes VISIBLES de la grille : se colle proprement dans Excel,
       Discord ou un Bloc-notes. Les tabulations/retours a la ligne dans une valeur sont remplaces par un espace. #>
    param($Items)
    $cols = @($PlayersGrid.Columns | Where-Object { $_.Visibility -eq [System.Windows.Visibility]::Visible })
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add((($cols | ForEach-Object { [string]$_.Header }) -join "`t"))
    foreach ($item in @($Items)) {
        $cells = foreach ($col in $cols) {
            # Colonnes modele (TextBox selectionnable) : le champ lie est declare dans SortMemberPath.
            $prop = $col.SortMemberPath
            ([string]$item.$prop) -replace "[\t\r\n]+", ' '
        }
        $lines.Add(($cells -join "`t"))
    }
    $lines -join "`r`n"
}

# Un TextBox dans une cellule garde le clic pour lui (placer le curseur / selectionner le texte) : la ligne
# n'etait donc plus selectionnee, et Exclure/Bannir/Copier ne voyaient plus de joueur. On selectionne la
# ligne au passage, SANS marquer l'evenement comme traite, pour que le texte reste selectionnable.
$PlayersGrid.AddHandler(
    [System.Windows.UIElement]::PreviewMouseLeftButtonDownEvent,
    [System.Windows.Input.MouseButtonEventHandler]{
        param($gridSource, $e)
        try {
            $node = $e.OriginalSource -as [System.Windows.DependencyObject]
            while ($node -and -not ($node -is [System.Windows.Controls.DataGridRow])) {
                $node = if ($node -is [System.Windows.Media.Visual]) {
                    [System.Windows.Media.VisualTreeHelper]::GetParent($node)
                } else {
                    [System.Windows.LogicalTreeHelper]::GetParent($node)
                }
            }
            if ($node) { $node.IsSelected = $true }
        } catch {}
    }
)

$BtnCopyPlayerId.Add_Click({
    $sel = $PlayersGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un joueur dans la liste.'; return }
    Invoke-Safe {
        [System.Windows.Clipboard]::SetText([string]$sel.UserId)
        Set-GlobalStatus "ID copie dans le presse-papiers : $($sel.UserId) ($($sel.Name))."
    } 'Copie ID joueur'
})

$BtnCopyPlayerRow.Add_Click({
    $sel = $PlayersGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un joueur dans la liste.'; return }
    Invoke-Safe {
        [System.Windows.Clipboard]::SetText((ConvertTo-PlayersClipboardText -Items @($sel)))
        Set-GlobalStatus "Infos de '$($sel.Name)' copiees dans le presse-papiers."
    } 'Copie ligne joueur'
})

$BtnCopyAllPlayers.Add_Click({
    $items = @($PlayersGrid.ItemsSource)
    if ($items.Count -eq 0) { Show-Info 'Aucun joueur a copier (liste vide).'; return }
    Invoke-Safe {
        [System.Windows.Clipboard]::SetText((ConvertTo-PlayersClipboardText -Items $items))
        Set-GlobalStatus "$($items.Count) joueur(s) copie(s) dans le presse-papiers."
    } 'Copie liste joueurs'
})

$BtnKickPlayer.Add_Click({
    $sel = $PlayersGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un joueur dans la liste.'; return }
    if (-not (Show-Confirm "Exclure le joueur '$($sel.Name)' ?")) { return }
    Invoke-Safe {
        Invoke-GdSKickPlayer -UserId $sel.UserId -Message (Get-PalKickBanReason) | Out-Null
        Set-GlobalStatus "Joueur '$($sel.Name)' exclu."
        Refresh-PlayersUI
    } 'Exclusion joueur'
})

$BtnBanPlayer.Add_Click({
    $sel = $PlayersGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un joueur dans la liste.'; return }
    if (-not (Show-Confirm "Bannir definitivement le joueur '$($sel.Name)' ?")) { return }
    Invoke-Safe {
        Invoke-GdSBanPlayer -UserId $sel.UserId -Message (Get-PalKickBanReason) | Out-Null
        Set-GlobalStatus "Joueur '$($sel.Name)' banni."
        Refresh-PlayersUI
        Refresh-BanListUI
    } 'Bannissement joueur'
})

# ===========================================================================
# Bannis
# ===========================================================================

function Refresh-BanListUI {
    <# Generique par jeu (Get-GdSBanList/adapter.GetBanList) plutot que fige sur Palworld -
       meme principe que ChatSection/GetChatMessages : Palworld et ARK ont chacun leur propre
       mecanisme de bannissement (API REST / RCON+BanList.txt), l'adaptateur absorbe la
       difference. #>
    $bans = @(Get-GdSBanList)
    $BanListGrid.ItemsSource = @($bans)
    $BanListSummaryText.Text = "$($bans.Count) joueur(s) banni(s)"
}

$BtnRefreshBanList.Add_Click({ Invoke-Safe { Refresh-BanListUI } 'Actualisation bannis' })

$BtnUnbanPlayer.Add_Click({
    $sel = $BanListGrid.SelectedItem
    if (-not $sel) { Show-Info 'Selectionne un joueur banni dans la liste.'; return }
    if (-not (Show-Confirm "Debannir le joueur '$($sel.Name)' ?")) { return }
    Invoke-Safe {
        if (-not (Invoke-GdSUnbanPlayer -PlayerId $sel.PlayerId)) { throw 'Le serveur a refuse la demande de debannissement.' }
        Set-GlobalStatus "Joueur '$($sel.Name)' debanni."
        Refresh-BanListUI
    } 'Debannir joueur'
})

# ===========================================================================
# API
# ===========================================================================

function Write-ApiOutput([string]$title, $data) {
    $title = Get-GdST $title
    $json = if ($data -is [string]) { $data } else { $data | ConvertTo-Json -Depth 6 }
    $ApiOutputText.Text = "== $title == ($(Get-Date -Format 'HH:mm:ss'))`r`n$json`r`n`r`n" + $ApiOutputText.Text
}

$BtnApiInfo.Add_Click({ Invoke-Safe { Write-ApiOutput 'Infos serveur' (Invoke-PalApi -Endpoint 'info') } 'API infos' })
$BtnApiPlayers.Add_Click({ Invoke-Safe { Write-ApiOutput 'Joueurs' (Invoke-PalApi -Endpoint 'players') } 'API joueurs' })
$BtnApiMetrics.Add_Click({ Invoke-Safe { Write-ApiOutput 'Metriques' (Invoke-PalApi -Endpoint 'metrics') } 'API metriques' })
$BtnApiSaveWorld.Add_Click({ Invoke-Safe { Invoke-PalApi -Method POST -Endpoint 'save' | Out-Null; Write-ApiOutput 'Sauvegarde monde' 'OK'; Set-GlobalStatus 'Sauvegarde monde demandee.' } 'API sauvegarde' })

$BtnApiBroadcast.Add_Click({
    Invoke-Safe {
        Invoke-PalApi -Method POST -Endpoint 'announce' -Body @{ message = $BroadcastMessageText.Text } | Out-Null
        Write-ApiOutput 'Annonce' 'Envoyee'
        Set-GlobalStatus 'Annonce envoyee.'
    } 'API announce'
})

$BtnApiShutdown.Add_Click({
    $wait = 60
    [int]::TryParse($ShutdownWaitSecondsText.Text, [ref]$wait) | Out-Null
    if (-not (Show-Confirm "Demander au serveur de s'arreter dans $wait secondes avec le message affiche ?")) { return }
    Invoke-Safe {
        Invoke-PalApi -Method POST -Endpoint 'shutdown' -Body @{ waittime = $wait; message = $ShutdownMessageText.Text } | Out-Null
        Write-ApiOutput 'Arret programme' "Dans $wait s"
        Set-GlobalStatus "Arret du serveur programme dans $wait secondes."
    } 'API shutdown'
})

# ===========================================================================
# Parametres de l'outil
# ===========================================================================

$script:AsaApiCacheRows = @()

function Update-AsaApiCacheStatusText {
    # Lit le dernier resultat du Job de verification, sans disque ni reseau.
    $active = Get-GdSActiveServerName
    $row = @($script:AsaApiCacheRows | Where-Object { $_.ServerName -eq $active }) | Select-Object -First 1
    $AsaApiCacheStatusText.Text = if (-not $row) {
        'Compatibilite avec le build installe : verification en attente.'
    } elseif ($row.CachePublished -eq $true) {
        "Compatibilite avec le build installe : fichier de l'API publie, l'API peut demarrer."
    } elseif ($row.CachePublished -eq $false) {
        if ($row.ApiEnabled) {
            "Compatibilite avec le build installe : fichier de l'API PAS ENCORE publie. Ce serveur ne demarrera pas avec l'API - decoche la case pour le lancer sans elle."
        } else {
            "Compatibilite avec le build installe : fichier de l'API pas encore publie. GDS Jeux previendra sur Discord des sa publication."
        }
    } else {
        'Compatibilite avec le build installe : impossible a verifier pour le moment.'
    }
    $AsaApiCacheStatusText.Text = Get-GdST $AsaApiCacheStatusText.Text
}

$script:DiscordStyleUi = @{
    Online      = @{ Box = $DiscordOnlineImageBox; Hint = $DiscordOnlineImageHint; Image = $DiscordOnlineImage; Text = $DiscordOnlineMessageText; Path = '' }
    Maintenance = @{ Box = $DiscordMaintenanceImageBox; Hint = $DiscordMaintenanceImageHint; Image = $DiscordMaintenanceImage; Text = $DiscordMaintenanceMessageText; Path = '' }
}

function Test-GdSDiscordClusterScope {
    <# Vrai si les champs texte/image concernent le message groupe ARK et non le profil ouvert. #>
    ($DiscordScopePanel.Visibility -eq 'Visible') -and ($DiscordScopeCombo.SelectedIndex -eq 0)
}

function Set-GdSDiscordPreview {
    param([Parameter(Mandatory)][string]$Kind, [string]$Path)
    $ui = $script:DiscordStyleUi[$Kind]
    # Meme image que le profil precedent (cas des cartes ARK) : rien a relire, changer d'onglet reste rapide.
    if ($ui.Path -eq $Path -and ($ui.Image.Source -or -not $Path)) { return }
    $ui.Path = $Path
    $ui.Image.Source = $null
    $ui.Hint.Text = (Get-GdST '+ Image')
    $ui.Box.ToolTip = if ($Path) { $Path } else { 'Cliquer pour choisir une image' }
    if (-not $Path) { return }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.UriSource = New-Object System.Uri($Path, [System.UriKind]::Absolute)
        $bmp.DecodePixelWidth = 192
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.EndInit()
        $ui.Image.Source = $bmp
        $ui.Hint.Text = ''
    } catch { $ui.Hint.Text = (Get-GdST 'Introuvable') }
}

function Update-GdSDiscordStyleUI {
    param($Cfg = (Get-GdSConfig))
    $cluster = if ((Get-GdSActiveGameName) -eq 'ArkAscended') { Get-GdSArkClusterDiscordConfig } else { $null }
    $DiscordScopePanel.Visibility = if ($cluster) { 'Visible' } else { 'Collapsed' }
    $source = if (Test-GdSDiscordClusterScope) { $cluster } else { $Cfg.Discord }
    foreach ($kind in @('Online', 'Maintenance')) {
        $script:DiscordStyleUi[$kind].Text.Text = [string]$source."${kind}Message"
        Set-GdSDiscordPreview -Kind $kind -Path ([string]$source."${kind}ImagePath")
    }
}

function Get-GdSDiscordStyleFromUI {
    @{
        OnlineMessage        = $DiscordOnlineMessageText.Text.Trim()
        OnlineImagePath      = $script:DiscordStyleUi.Online.Path
        MaintenanceMessage   = $DiscordMaintenanceMessageText.Text.Trim()
        MaintenanceImagePath = $script:DiscordStyleUi.Maintenance.Path
    }
}

function Load-ToolSettings {
    $cfg = Get-GdSConfig

    $isArk = (Get-GdSActiveGameName) -eq 'ArkAscended'
    $isRust = (Get-GdSActiveGameName) -eq 'Rust'
    $AsaApiSection.Visibility = if ($isArk) { 'Visible' } else { 'Collapsed' }
    $OxideSection.Visibility = if ($isRust) { 'Visible' } else { 'Collapsed' }
    # SaveDataDir est propre au format Palworld (voir BtnSaveToolSettings.Add_Click juste plus
    # bas : jamais ecrit pour un autre jeu) - ARK retrouve toujours son dossier de sauvegarde via
    # ServerDir+MapName (voir GetWorldSaveFiles), ce champ y est donc inerte. Masque plutot que
    # laisse affiche/modifiable pour rien sur un profil ARK.
    $SaveDataDirRow.Visibility = if ($isArk) { 'Collapsed' } else { 'Visible' }
    if ($isArk) {
        $AsaApiEnabledCheck.Visibility = if (Test-GdSAsaApiInstalled -Cfg $cfg) { 'Visible' } else { 'Collapsed' }
        $AsaApiEnabledCheck.IsChecked = -not [bool]$cfg.AsaApiDisabled
        Update-AsaApiCacheStatusText
        if ((Test-GdSAsaApiInstalled -Cfg $cfg) -and $cfg.AsaApiDisabled) {
            $AsaApiStatusText.Text = (Get-GdST "API installee mais DESACTIVEE : ce serveur demarre sans API ni plugins (boutique incluse), et les mises a jour automatiques ne touchent plus l'API.")
            $BtnInstallAsaApiFirstTime.IsEnabled = $true
            $BtnInstallAsaApiFirstTime.Content = (Get-GdST "Mettre a jour l'API partout")
        } elseif (Test-GdSAsaApiInstalled -Cfg $cfg) {
            $ver = Get-GdSAsaApiInstalledVersion -Cfg $cfg
            $verText = if ($ver) { $ver } else { 'inconnue - installee avant ce suivi ou jamais mise a jour via GDS Jeux' }
            $AsaApiStatusText.Text = (Get-GdST "API installee (version $verText). Verifiee/mise a jour automatiquement avec le bouton 'Verifier / installer la mise a jour' ci-dessus, ou sur toutes les cartes d'un coup avec le bouton ci-contre.")
            $BtnInstallAsaApiFirstTime.IsEnabled = $true
            $BtnInstallAsaApiFirstTime.Content = (Get-GdST "Mettre a jour l'API partout")
        } else {
            $AsaApiStatusText.Text = (Get-GdST "API (AsaApiLoader.exe) non installee sur ce serveur - il demarre en mode natif, sans plugins.")
            $BtnInstallAsaApiFirstTime.IsEnabled = $true
            $BtnInstallAsaApiFirstTime.Content = (Get-GdST "Installer l'API sur ce serveur")
        }
    }

    if ($isRust) {
        if (Test-GdSOxideInstalled -Cfg $cfg) {
            $ver = Get-GdSOxideInstalledVersion -Cfg $cfg
            $verText = if ($ver) { $ver } else { 'inconnue - installee avant ce suivi ou jamais mise a jour via GDS Jeux' }
            $OxideStatusText.Text = (Get-GdST "Oxide installe (version $verText). Verifie/mis a jour automatiquement avec le bouton 'Verifier / installer la mise a jour' ci-dessus, ou directement avec le bouton ci-contre.")
            $BtnInstallOxideFirstTime.IsEnabled = $true
            $BtnInstallOxideFirstTime.Content = (Get-GdST "Verifier / mettre a jour Oxide")
        } else {
            $OxideStatusText.Text = (Get-GdST "Oxide non installe sur ce serveur - il demarre en mode natif, sans plugins.")
            $BtnInstallOxideFirstTime.IsEnabled = $true
            $BtnInstallOxideFirstTime.Content = (Get-GdST "Installer Oxide sur ce serveur")
        }
    }

    $ServerDirText.Text = $cfg.ServerDir
    # [string](...) et non une simple affectation : SaveDataDir n'existe pas du tout sur un profil
    # ARK (proprement absent, voir New-GdSServerProfile et BtnSaveToolSettings.Add_Click) - $null
    # ferait planter TextBox.Text (n'accepte pas null), meme avec la ligne masquee pour ARK
    # (Load-ToolSettings s'execute quand meme et alimente ce TextBox existant).
    $SaveDataDirText.Text = [string]$cfg.SaveDataDir
    $BackupDirText.Text = $cfg.BackupDir
    $SteamCmdPathText.Text = $cfg.SteamCmdPath
    $PublicLobbyCheck.IsChecked = [bool]$cfg.LaunchArgs.PublicLobby
    $UsePerfThreadsCheck.IsChecked = [bool]$cfg.LaunchArgs.UsePerfThreads
    $UseMultithreadCheck.IsChecked = [bool]$cfg.LaunchArgs.UseMultithreadForDS
    $NoAsyncLoadingCheck.IsChecked = [bool]$cfg.LaunchArgs.NoAsyncLoadingThread
    $EnableLoggingCheck.IsChecked = [bool]$cfg.LaunchArgs.EnableLogging
    $GracefulShutdownSecondsText.Text = [string]$cfg.GracefulShutdownSeconds
    $AnnounceBackupsCheck.IsChecked = [bool]$cfg.Announcements.AnnounceBackups
    $ShutdownWarningMinutesText.Text = [string]$cfg.Announcements.ShutdownWarningMinutes
    $DiscordEnabledCheck.IsChecked = [bool]$cfg.Discord.Enabled
    $DiscordWebhookUrlText.Text = $cfg.Discord.WebhookUrl
    Update-GdSDiscordStyleUI -Cfg $cfg
    $ShutdownDelayMinutesText.Text = [string]$cfg.Announcements.ShutdownWarningMinutes
    $PublicIPAutoUpdateCheck.IsChecked = [bool]$cfg.PublicIP.AutoUpdate
    $PublicIPIntervalText.Text = [string]$cfg.PublicIP.CheckIntervalMinutes
    $PublicIPNotifyDiscordCheck.IsChecked = [bool]$cfg.PublicIP.NotifyDiscord
    $PublicIPStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSPublicIPTaskState).State))))
    $CheatWatchEnabledCheck.IsChecked = [bool]$cfg.CheatWatch.Enabled
    $CheatWatchIntervalText.Text = [string]$cfg.CheatWatch.IntervalMinutes
    $CheatWatchStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-PalCheatWatchTaskState).State))))
    $DamageWatchEnabledCheck.IsChecked = [bool]$cfg.DamageWatch.Enabled
    $DamageWatchIntervalText.Text = [string]$cfg.DamageWatch.IntervalMinutes
    $DamageWatchTempBanText.Text = [string]$cfg.DamageWatch.TempBanMinutes
    $DamageWatchStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-PalDamageWatchTaskState).State))))
    $AntiCrashEnabledCheck.IsChecked = [bool]$cfg.AntiCrash.Enabled
    $AntiCrashIntervalText.Text = [string]$cfg.AntiCrash.IntervalMinutes
    $AntiCrashThresholdText.Text = [string]$cfg.AntiCrash.ConsecutiveFailuresBeforeRestart
    $AntiCrashStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSAntiCrashTaskState).State))))
    $AutoAnnounceEnabledCheck.IsChecked = [bool]$cfg.AutoAnnounce.Enabled
    $AutoAnnounceIntervalText.Text = [string]$cfg.AutoAnnounce.IntervalMinutes
    $AutoAnnounceMessagesText.Text = ((@($cfg.AutoAnnounce.Messages)) -join "`r`n")
    $AutoAnnounceStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSAutoAnnounceTaskState).State))))

    if (Test-GdSAdmin) {
        $AdminWarningText.Text = (Get-GdST "Session administrateur detectee - la tache planifiee de sauvegarde automatique peut etre creee.")
    } else {
        $AdminWarningText.Text = (Get-GdST "Attention: GDS Jeux n'est pas lance en administrateur. La creation/modification de la tache planifiee de sauvegarde automatique peut echouer. Relance 'Launch GdS Jeux.bat' avec 'Executer en tant qu'administrateur' si besoin.")
    }
}

$BtnBrowseServerDir.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.SelectedPath = $ServerDirText.Text
    if ($d.ShowDialog() -eq 'OK') { $ServerDirText.Text = $d.SelectedPath }
})
$BtnBrowseSaveDataDir.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.SelectedPath = $SaveDataDirText.Text
    if ($d.ShowDialog() -eq 'OK') { $SaveDataDirText.Text = $d.SelectedPath }
})
$BtnBrowseBackupDir.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.SelectedPath = $BackupDirText.Text
    if ($d.ShowDialog() -eq 'OK') { $BackupDirText.Text = $d.SelectedPath }
})
$BtnBrowseSteamCmd.Add_Click({
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = 'steamcmd.exe|steamcmd.exe'
    if ($d.ShowDialog() -eq 'OK') { $SteamCmdPathText.Text = $d.FileName }
})

$BtnSaveToolSettings.Add_Click({
    Invoke-Safe {
        if ([string]::IsNullOrWhiteSpace($ServerDirText.Text)) {
            Set-GlobalStatus 'Le dossier du serveur (ServerDir) ne peut pas etre vide.' $true
            return
        }
        $cfg = Get-GdSConfig
        $cfg.ServerDir = $ServerDirText.Text
        $cfg.BackupDir = $BackupDirText.Text
        $cfg.SteamCmdPath = $SteamCmdPathText.Text
        # SaveDataDir et LaunchArgs.* sont propres au format Palworld (LaunchArgs = arguments de
        # ligne de commande de PalServer.exe) - un profil d'un autre jeu n'a pas ces proprietes du
        # tout (LaunchArgs y vaut $null), et y ECRIRE plutot que juste les lire ferait planter
        # (impossible de definir une propriete sur une expression Null).
        if ((Get-GdSActiveGameName) -eq 'Palworld') {
            $cfg.SaveDataDir = $SaveDataDirText.Text
            $cfg.LaunchArgs.PublicLobby = [bool]$PublicLobbyCheck.IsChecked
            $cfg.LaunchArgs.UsePerfThreads = [bool]$UsePerfThreadsCheck.IsChecked
            $cfg.LaunchArgs.UseMultithreadForDS = [bool]$UseMultithreadCheck.IsChecked
            $cfg.LaunchArgs.NoAsyncLoadingThread = [bool]$NoAsyncLoadingCheck.IsChecked
            $cfg.LaunchArgs.EnableLogging = [bool]$EnableLoggingCheck.IsChecked
        }
        $sec = 60
        [int]::TryParse($GracefulShutdownSecondsText.Text, [ref]$sec) | Out-Null
        $cfg.GracefulShutdownSeconds = $sec
        Save-GdSConfig -Config $cfg
        Set-GlobalStatus 'Parametres enregistres.'
    } 'Enregistrement parametres'
})

$BtnSaveAnnouncementSettings.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        $cfg.Announcements.AnnounceBackups = [bool]$AnnounceBackupsCheck.IsChecked
        $mins = 5
        [int]::TryParse($ShutdownWarningMinutesText.Text, [ref]$mins) | Out-Null
        $cfg.Announcements.ShutdownWarningMinutes = [math]::Max(0, $mins)
        $cfg.Discord.Enabled = [bool]$DiscordEnabledCheck.IsChecked
        $cfg.Discord.WebhookUrl = $DiscordWebhookUrlText.Text
        $style = Get-GdSDiscordStyleFromUI
        if (Test-GdSDiscordClusterScope) { Save-GdSArkClusterDiscordStyle -Style $style } else { Set-GdSDiscordStyle -Discord $cfg.Discord -Style $style }
        Save-GdSConfig -Config $cfg
        $ShutdownDelayMinutesText.Text = [string]$cfg.Announcements.ShutdownWarningMinutes
        Set-GlobalStatus 'Parametres d''annonces enregistres.'
    } 'Enregistrement annonces'
})

$DiscordScopeCombo.Add_SelectionChanged({ Invoke-Safe { Update-GdSDiscordStyleUI } 'Messages Discord' })

foreach ($box in @($DiscordOnlineImageBox, $DiscordMaintenanceImageBox)) {
    $box.Add_MouseLeftButtonUp({
        $d = New-Object System.Windows.Forms.OpenFileDialog
        $d.Filter = 'Images (*.png;*.jpg;*.jpeg)|*.png;*.jpg;*.jpeg'
        if ($d.ShowDialog() -eq 'OK') {
            Set-GdSDiscordPreview -Kind $this.Tag -Path $d.FileName
            Set-GlobalStatus "Image choisie - clique sur Enregistrer pour la garder."
        }
    })
}
foreach ($btn in @($BtnDiscordOnlineClear, $BtnDiscordMaintenanceClear)) {
    $btn.Add_Click({
        Set-GdSDiscordPreview -Kind $this.Tag -Path ''
        Set-GlobalStatus "Image retiree - clique sur Enregistrer pour confirmer."
    })
}
foreach ($btn in @($BtnDiscordOnlineTest, $BtnDiscordMaintenanceTest)) {
    $btn.Add_Click({
        $kind = [string]$this.Tag
        Invoke-Safe {
            $ui = $script:DiscordStyleUi[$kind]
            $text = $ui.Text.Text.Trim()
            if (-not $text) { $text = if ($kind -eq 'Online') { 'Le serveur est de retour en ligne.' } else { 'Maintenance en cours.' } }
            if (Test-GdSDiscordClusterScope) {
                Send-GdSArkClusterDiscordMessage -Kind Test -Message "[TEST] $text" -ImagePath $ui.Path
            } else {
                $cfg = Get-GdSConfig
                if (-not $cfg.Discord.Enabled -or -not $cfg.Discord.WebhookUrl) { throw "Active les annonces Discord, renseigne le webhook et clique sur Enregistrer avant de tester." }
                Send-GdSDiscordMessage -Kind Test -Message "[TEST] $text" -ImagePath $ui.Path
            }
            Set-GlobalStatus 'Message de test envoye sur Discord (verifie le salon).'
        } 'Test Discord'
    })
}

$BtnTestDiscord.Add_Click({
    Invoke-Safe {
        $cfg = Get-GdSConfig
        if ([string]::IsNullOrWhiteSpace($DiscordWebhookUrlText.Text)) { throw "Renseigne d'abord une URL de webhook Discord." }
        if (-not [bool]$DiscordEnabledCheck.IsChecked) { throw "Active la case 'Activer les annonces Discord' avant de tester." }
        $cfg.Discord.Enabled = $true
        $cfg.Discord.WebhookUrl = $DiscordWebhookUrlText.Text
        Save-GdSConfig -Config $cfg
        Send-GdSDiscordMessage -Kind Test -Message "La connexion Discord fonctionne."
        Set-GlobalStatus 'Message de test envoye sur Discord (verifie le salon).'
    } 'Test Discord'
})

$BtnSavePublicIP.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$PublicIPAutoUpdateCheck.IsChecked
        $interval = 15
        if (-not [int]::TryParse($PublicIPIntervalText.Text, [ref]$interval) -or $interval -lt 1) {
            throw "Intervalle invalide. Utilise un nombre entier de minutes (minimum 1)."
        }

        $cfg = Get-GdSConfig
        $cfg.PublicIP.AutoUpdate = $enabled
        $cfg.PublicIP.CheckIntervalMinutes = $interval
        $cfg.PublicIP.NotifyDiscord = [bool]$PublicIPNotifyDiscordCheck.IsChecked
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-GdSPublicIPCheckTask -IntervalMinutes $interval
            Set-GlobalStatus "IP publique automatique activee (verification toutes les $interval min)."
        } else {
            Unregister-GdSPublicIPCheckTask
            Set-GlobalStatus 'IP publique automatique desactivee.'
        }
        Clear-GdSScheduledTasksCache
        $PublicIPStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSPublicIPTaskState).State))))
    } 'IP publique automatique'
})

$BtnCheckPublicIPNow.Add_Click({
    Invoke-Safe {
        $result = Update-GdSPublicIP
        if (-not $result.Success) { throw $result.Message }
        Set-GlobalStatus $result.Message
    } 'Verification IP publique'
})

$BtnSaveCheatWatch.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$CheatWatchEnabledCheck.IsChecked
        $interval = 1
        if (-not [int]::TryParse($CheatWatchIntervalText.Text, [ref]$interval) -or $interval -lt 1) {
            throw "Intervalle invalide. Utilise un nombre entier de minutes (minimum 1)."
        }

        $cfg = Get-GdSConfig
        $cfg.CheatWatch.Enabled = $enabled
        $cfg.CheatWatch.IntervalMinutes = $interval
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-PalCheatWatchTask -IntervalMinutes $interval
            Set-GlobalStatus "Alertes triche PalDefender activees (verification toutes les $interval min)."
        } else {
            Unregister-PalCheatWatchTask
            Set-GlobalStatus 'Alertes triche PalDefender desactivees.'
        }
        Clear-GdSScheduledTasksCache
        $CheatWatchStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-PalCheatWatchTaskState).State))))
    } 'Alertes triche'
})

$BtnSaveDamageWatch.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$DamageWatchEnabledCheck.IsChecked
        $interval = 1
        if (-not [int]::TryParse($DamageWatchIntervalText.Text, [ref]$interval) -or $interval -lt 1) {
            throw "Intervalle invalide. Utilise un nombre entier de minutes (minimum 1)."
        }
        $tempBan = 15
        if (-not [int]::TryParse($DamageWatchTempBanText.Text, [ref]$tempBan) -or $tempBan -lt 1) {
            throw "Duree de ban temporaire invalide. Utilise un nombre entier de minutes (minimum 1)."
        }

        $cfg = Get-GdSConfig
        $cfg.DamageWatch.Enabled = $enabled
        $cfg.DamageWatch.IntervalMinutes = $interval
        $cfg.DamageWatch.TempBanMinutes = $tempBan
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-PalDamageWatchTask -IntervalMinutes $interval
            Set-GlobalStatus "Surveillance des degats impossibles activee (verification toutes les $interval min)."
        } else {
            Unregister-PalDamageWatchTask
            Set-GlobalStatus 'Surveillance des degats impossibles desactivee.'
        }
        Clear-GdSScheduledTasksCache
        $DamageWatchStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-PalDamageWatchTaskState).State))))
    } 'Degats impossibles'
})

$BtnSaveAntiCrash.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$AntiCrashEnabledCheck.IsChecked
        $interval = 2
        if (-not [int]::TryParse($AntiCrashIntervalText.Text, [ref]$interval) -or $interval -lt 1) {
            throw "Intervalle invalide. Utilise un nombre entier de minutes (minimum 1)."
        }
        $threshold = 3
        if (-not [int]::TryParse($AntiCrashThresholdText.Text, [ref]$threshold) -or $threshold -lt 1) {
            throw "Nombre d'echecs consecutifs invalide. Utilise un nombre entier (minimum 1)."
        }

        $cfg = Get-GdSConfig
        $cfg.AntiCrash.Enabled = $enabled
        $cfg.AntiCrash.IntervalMinutes = $interval
        $cfg.AntiCrash.ConsecutiveFailuresBeforeRestart = $threshold
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-GdSAntiCrashTask -IntervalMinutes $interval
            Set-GlobalStatus "Anticrash active (verification toutes les $interval min, redemarrage apres $threshold echec(s) consecutif(s))."
        } else {
            Unregister-GdSAntiCrashTask
            Set-GlobalStatus 'Anticrash desactive.'
        }
        Clear-GdSScheduledTasksCache
        $AntiCrashStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSAntiCrashTaskState).State))))
    } 'Anticrash'
})

$BtnSaveAutoAnnounce.Add_Click({
    Invoke-Safe {
        $enabled = [bool]$AutoAnnounceEnabledCheck.IsChecked
        $interval = 60
        if (-not [int]::TryParse($AutoAnnounceIntervalText.Text, [ref]$interval) -or $interval -lt 1) {
            throw "Intervalle invalide. Utilise un nombre entier de minutes (minimum 1)."
        }
        $messages = @($AutoAnnounceMessagesText.Text -split "`r?`n" | Where-Object { $_ -and $_.Trim() -ne '' })
        if ($enabled -and $messages.Count -eq 0) {
            throw "Ajoute au moins un message avant d'activer les annonces automatiques."
        }

        $cfg = Get-GdSConfig
        $cfg.AutoAnnounce.Enabled = $enabled
        $cfg.AutoAnnounce.IntervalMinutes = $interval
        $cfg.AutoAnnounce.Messages = $messages
        Save-GdSConfig -Config $cfg

        if ($enabled) {
            Register-GdSAutoAnnounceTask -IntervalMinutes $interval
            Set-GlobalStatus "Annonces automatiques activees (toutes les $interval min, $($messages.Count) message(s))."
        } else {
            Unregister-GdSAutoAnnounceTask
            Set-GlobalStatus 'Annonces automatiques desactivees.'
        }
        Clear-GdSScheduledTasksCache
        $AutoAnnounceStateText.Text = ((Get-GdST 'Tache planifiee Windows:') + ' ' + (Get-GdST ([string]$((Get-GdSAutoAnnounceTaskState).State))))
    } 'Annonces automatiques'
})

# AsaApi (verification GitHub + telechargement d'un zip ~28 Mo) est trop lent pour tourner sur le
# thread UI (WPF a un seul thread) - execute en Job PowerShell arriere-plan (nouveau processus,
# ne partage pas $script:ActiveServerName - on lui passe donc le chemin ABSOLU du config.json a
# utiliser plutot que de le laisser re-resoudre le "serveur actif", pour ne jamais se tromper de
# profil ni interferer avec un changement de serveur fait dans l'UI pendant que le Job tourne).
# Corrige un vrai gel de l'interface signale par l'utilisateur (2026-08-28) : le premier essai
# faisait l'appel reseau directement dans le gestionnaire de clic.
$script:AsaApiJobScriptBlock = {
    param($ModulePath, $ConfigPath, [bool]$FirstInstall)
    Import-Module $ModulePath -Force -DisableNameChecking
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    # Sans ca, chaque telechargement empile ~4000 evenements de progression que Receive-Job rejoue
    # sur le thread UI : 23 s de gel mesurees par telechargement (2026-11-08).
    $global:ProgressPreference = 'SilentlyContinue'
    if ($FirstInstall) { Install-GdSAsaApiUpdate -Cfg $cfg -FirstInstall } else { Install-GdSAsaApiUpdate -Cfg $cfg }
}

# Meme raisonnement que AsaApiJobScriptBlock ci-dessus (Job = process separe, pas de gel UI) -
# ajoute suite a l'incident reel du 2026-09-08 (PalDefender 1.8.3 incompatible apres une mise a
# jour du jeu, plantait le serveur a chaque connexion de joueur).
$script:PalDefenderJobScriptBlock = {
    param($ModulePath, $ConfigPath)
    Import-Module $ModulePath -Force -DisableNameChecking
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    $global:ProgressPreference = 'SilentlyContinue'
    Install-GdSPalDefenderUpdate -Cfg $cfg
}

# Meme raisonnement que AsaApiJobScriptBlock (Job = process separe, pas de gel UI ; telechargement
# GitHub potentiellement lent).
$script:OxideJobScriptBlock = {
    param($ModulePath, $ConfigPath, [bool]$FirstInstall)
    Import-Module $ModulePath -Force -DisableNameChecking
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    $global:ProgressPreference = 'SilentlyContinue'
    if ($FirstInstall) { Install-GdSOxideUpdate -Cfg $cfg -FirstInstall } else { Install-GdSOxideUpdate -Cfg $cfg }
}

# Meme raisonnement (Job = process separe, pas de gel UI) - arreter/redemarrer 10 serveurs ARK un
# par un (jusqu'a 60s d'attente chacun) peut prendre plusieurs minutes, inacceptable de bloquer le
# thread UI WPF pendant tout ce temps. Voir Deploy-GdSArkShopToAllMaps (GdSJeuxCore.psm1).
$script:ArkShopDeployJobScriptBlock = {
    param($ModulePath)
    Import-Module $ModulePath -Force -DisableNameChecking
    Deploy-GdSArkShopToAllMaps
}

$script:UpdateProcess = $null
$script:AsaApiUpdateJob = $null
$script:PalDefenderUpdateJob = $null
$script:OxideUpdateJob = $null
$BtnUpdateServer.Add_Click({
    $status = Get-GdSServerStatus
    if ($status.Running) { Show-Info 'Arrete le serveur avant de lancer la mise a jour.'; return }
    $cfg = Get-GdSConfig
    # AsaApi est un mecanisme de mise a jour distinct du jeu (zip GitHub, pas SteamCMD) - voir
    # Install-GdSAsaApiUpdate. Fusionne ici avec le bouton du jeu SANS jamais l'installer tout
    # seul (Test-GdSAsaApiInstalled) : un serveur ARK sans API reste sans API tant que
    # l'utilisateur ne clique pas explicitement sur "Installer l'API sur ce serveur". Meme
    # principe pour Oxide (Rust).
    $asaApiPresent = ((Get-GdSActiveGameName) -eq 'ArkAscended') -and (Test-GdSAsaApiEnabled -Cfg $cfg)
    $palDefenderPresent = ((Get-GdSActiveGameName) -eq 'Palworld') -and (Test-GdSPalDefenderInstalled -Cfg $cfg)
    $oxidePresent = ((Get-GdSActiveGameName) -eq 'Rust') -and (Test-GdSOxideInstalled -Cfg $cfg)
    $confirmMsg = "Lancer la mise a jour SteamCMD (verification/installation) ? Cela peut prendre plusieurs minutes."
    if ($asaApiPresent) { $confirmMsg += "`n`nL'API installee sur ce serveur sera aussi verifiee/mise a jour en arriere-plan avant le lancement de SteamCMD." }
    if ($palDefenderPresent) { $confirmMsg += "`n`nPalDefender (anti-triche) installe sur ce serveur sera aussi verifie/mis a jour en arriere-plan avant le lancement de SteamCMD - evite le plantage a la connexion vecu le 2026-09-08." }
    if ($oxidePresent) { $confirmMsg += "`n`nOxide installe sur ce serveur sera aussi verifie/mis a jour en arriere-plan avant le lancement de SteamCMD." }
    if ($asaApiPresent) { $confirmMsg += Get-GdSAsaApiPreUpdateWarning -ServerNames @(Get-GdSActiveServerName) }
    if (-not (Show-Confirm $confirmMsg)) { return }
    Invoke-Safe {
        $BtnUpdateServer.IsEnabled = $false
        if ($asaApiPresent) {
            $UpdateStatusText.Text = (Get-GdST 'Verification de l''API en arriere-plan...')
            $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
            $configPath = Get-GdSActiveServerConfigPath
            $script:AsaApiUpdateJob = Start-Job -ScriptBlock $script:AsaApiJobScriptBlock -ArgumentList $modulePath, $configPath, $false
        } elseif ($palDefenderPresent) {
            $UpdateStatusText.Text = (Get-GdST 'Verification de PalDefender en arriere-plan...')
            $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
            $configPath = Get-GdSActiveServerConfigPath
            $script:PalDefenderUpdateJob = Start-Job -ScriptBlock $script:PalDefenderJobScriptBlock -ArgumentList $modulePath, $configPath
        } elseif ($oxidePresent) {
            $UpdateStatusText.Text = (Get-GdST 'Verification d''Oxide en arriere-plan...')
            $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
            $configPath = Get-GdSActiveServerConfigPath
            $script:OxideUpdateJob = Start-Job -ScriptBlock $script:OxideJobScriptBlock -ArgumentList $modulePath, $configPath, $false
        } else {
            $script:UpdateProcess = Start-GdSServerUpdate -Validate
            $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu en cours (SteamCMD)...')
        }
    } 'Lancement mise a jour'
})

$AsaApiEnabledCheck.Add_Click({
    # Add_Click plutot que Checked/Unchecked : ne se declenche que sur un vrai clic, jamais quand
    # Load-ToolSettings positionne la case en changeant de serveur.
    Invoke-Safe {
        $enabled = [bool]$AsaApiEnabledCheck.IsChecked
        Set-GdSAsaApiEnabledFor -ServerName (Get-GdSActiveServerName) -Enabled $enabled
        Load-ToolSettings
        $state = if ($enabled) { 'activee' } else { 'desactivee' }
        Set-GlobalStatus "API $state pour ce serveur - prend effet au prochain demarrage."
    } 'Activation/desactivation API'
})

function Set-AsaApiEverywhereFromGui([bool]$enabled) {
    $verb = if ($enabled) { 'Activer' } else { 'Desactiver' }
    $impact = if ($enabled) { '' } else { "`n`nSans API, les plugins et la boutique ne fonctionnent plus sur ces cartes." }
    if (-not (Show-Confirm "$verb l'API sur toutes les cartes ARK ou elle est installee (hors profils exclus des actions groupees) ? Le changement s'applique au prochain demarrage de chaque carte.$impact")) { return }
    Invoke-Safe {
        $changed = @(Set-GdSAsaApiEnabledForGame -Enabled $enabled)
        Load-ToolSettings
        Set-GlobalStatus "API - $verb partout : $($changed.Count) carte(s) modifiee(s), effet au prochain demarrage."
    } 'Activation/desactivation API partout'
}
$BtnAsaApiDisableAll.Add_Click({ Set-AsaApiEverywhereFromGui $false })
$BtnAsaApiEnableAll.Add_Click({ Set-AsaApiEverywhereFromGui $true })

$script:AsaApiFirstInstallJob = $null
$script:AsaApiAllUpdateJob = $null
$BtnInstallAsaApiFirstTime.Add_Click({
    <# Meme bouton pour les deux cas (installation initiale ET mise a jour d'une API deja
       presente) - demande explicite de l'utilisateur : avant, une fois l'API installee, ce
       bouton restait desactive et la seule facon de la mettre a jour etait le bouton general
       "Verifier / installer la mise a jour" (qui enchaine aussi une mise a jour SteamCMD du
       jeu, pas toujours voulue rien que pour l'API). #>
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    if ($script:AsaApiFirstInstallJob -or $script:AsaApiAllUpdateJob) { Show-Info 'Une installation/mise a jour de l''API est deja en cours.'; return }
    $cfg = Get-GdSConfig
    $firstInstall = -not (Test-GdSAsaApiInstalled -Cfg $cfg)
    if (-not $firstInstall) {
        # Mise a jour : toutes les cartes, peu importe l'onglet d'ou vient le clic.
        if (-not (Show-Confirm "Verifier/installer la derniere version de l'API sur TOUTES les cartes ARK ou elle est installee ?`n`nLes cartes allumees sont sautees et listees a la fin : arrete-les d'abord pour les inclure.")) { return }
        Invoke-Safe {
            $AsaApiStatusText.Text = (Get-GdST 'Mise a jour de l''API sur toutes les cartes en arriere-plan...')
            $BtnInstallAsaApiFirstTime.IsEnabled = $false
            $script:AsaApiAllUpdateJob = Start-Job -ScriptBlock {
                param($ModulePath, $ActiveName)
                Import-Module $ModulePath -Force -DisableNameChecking
                $global:ProgressPreference = 'SilentlyContinue'
                Update-GdSAsaApiForGame -IncludeServerName $ActiveName
            } -ArgumentList (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'), (Get-GdSActiveServerName)
        } 'Mise a jour API sur toutes les cartes'
        return
    }
    if ((Get-GdSServerStatus).Running) { Show-Info 'Arrete le serveur avant d''installer l''API.'; return }
    $confirmMsg = "Installer l'API (loader de plugins) sur ce serveur ARK ? Le serveur demarrera ensuite via AsaApiLoader.exe au lieu de l'executable natif."
    if (-not (Show-Confirm $confirmMsg)) { return }
    Invoke-Safe {
        $AsaApiStatusText.Text = (Get-GdST $(if ($firstInstall) { 'Installation de l''API en arriere-plan...' } else { 'Verification de l''API en arriere-plan...' }))
        $BtnInstallAsaApiFirstTime.IsEnabled = $false
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $configPath = Get-GdSActiveServerConfigPath
        $script:AsaApiFirstInstallJob = Start-Job -ScriptBlock $script:AsaApiJobScriptBlock -ArgumentList $modulePath, $configPath, $firstInstall
    } 'Installation/mise a jour API'
})

$script:ArkShopDeployJob = $null
function Start-GdSArkShopDeployFromGui {
    <# Declenche depuis $BtnDeployArkShop (superpose au coin haut-droit du TabControl principal,
       voir XAML - visible pour n'importe quel profil ARK actif, pas lie au groupe deploye dans la
       bande de selection de serveurs). Un seul deploiement a la fois - le bouton est desactive
       pendant qu'un Job tourne (voir le poll dans $timer.Add_Tick). #>
    if ($script:ArkShopDeployJob) { Show-Info 'Un deploiement de la boutique est deja en cours.'; return }
    $confirmMsg = "Deployer la boutique (ArkShopTest) sur tous les serveurs ARK ?`n`n" +
        "Les serveurs vont s'ARRETER (les joueurs connectes seront deconnectes), la configuration " +
        "de la boutique sera copiee, puis les serveurs redemarreront automatiquement. " +
        "Si un seul serveur echoue a s'arreter, l'operation entiere est annulee (rien n'est modifie)." +
        "`n`nCa peut prendre plusieurs minutes."
    if (-not (Show-Confirm $confirmMsg)) { return }
    Invoke-Safe {
        Set-GlobalStatus 'Deploiement de la boutique sur les serveurs ARK en cours (arret en cours)...'
        $BtnDeployArkShop.IsEnabled = $false
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $script:ArkShopDeployJob = Start-Job -ScriptBlock $script:ArkShopDeployJobScriptBlock -ArgumentList $modulePath
    } 'Deploiement boutique ARK'
}

$BtnDeployArkShop.Add_Click({ Start-GdSArkShopDeployFromGui })

$script:ArkPluginAllUpdateJob = $null
$BtnInstallArkPlugin.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'ArkAscended') { return }
    if ($script:ArkPluginAllUpdateJob) { Show-Info 'Une mise a jour ArkShop est deja en cours.'; return }
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = (Get-GdST 'Tous les fichiers (*.*)|*.*')
    $d.Multiselect = $true
    $d.Title = (Get-GdST 'Choisir les fichiers de la mise a jour ArkShop')
    if ($d.ShowDialog() -ne 'OK') { return }
    $filePaths = @($d.FileNames)
    $fileList = ($filePaths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join "`n"
    if (-not (Show-Confirm "Copier ces fichiers dans ArkApi\Plugins\ArkShop sur TOUTES les cartes ARK ?`n`n$fileList`n`nLes config.json et les bases de donnees deja presents ne sont pas remplaces. Les cartes allumees sont sautees et listees a la fin : arrete-les d'abord pour les inclure.")) { return }
    Invoke-Safe {
        Set-GlobalStatus 'Mise a jour ArkShop sur toutes les cartes en arriere-plan...'
        $BtnInstallArkPlugin.IsEnabled = $false
        $script:ArkPluginAllUpdateJob = Start-Job -ScriptBlock {
            param($ModulePath, $FilePaths, $ActiveName)
            Import-Module $ModulePath -Force -DisableNameChecking
            $global:ProgressPreference = 'SilentlyContinue'
            Update-GdSArkShopFilesForGame -FilePaths $FilePaths -IncludeServerName $ActiveName
        } -ArgumentList (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'), $filePaths, (Get-GdSActiveServerName)
    } 'Mise a jour ArkShop sur toutes les cartes'
})

$script:OxideFirstInstallJob = $null
$BtnInstallOxideFirstTime.Add_Click({
    <# Meme bouton pour les deux cas (installation initiale ET mise a jour d'Oxide deja present) -
       meme raisonnement que BtnInstallAsaApiFirstTime cote ARK. #>
    if ((Get-GdSActiveGameName) -ne 'Rust') { return }
    if ((Get-GdSServerStatus).Running) { Show-Info 'Arrete le serveur avant d''installer/mettre a jour Oxide.'; return }
    $cfg = Get-GdSConfig
    $firstInstall = -not (Test-GdSOxideInstalled -Cfg $cfg)
    $confirmMsg = if ($firstInstall) {
        "Installer Oxide (loader de plugins) sur ce serveur Rust ?"
    } else {
        "Verifier/installer la derniere version d'Oxide sur ce serveur ?"
    }
    if (-not (Show-Confirm $confirmMsg)) { return }
    Invoke-Safe {
        $OxideStatusText.Text = (Get-GdST $(if ($firstInstall) { 'Installation d''Oxide en arriere-plan...' } else { 'Verification d''Oxide en arriere-plan...' }))
        $BtnInstallOxideFirstTime.IsEnabled = $false
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $configPath = Get-GdSActiveServerConfigPath
        $script:OxideFirstInstallJob = Start-Job -ScriptBlock $script:OxideJobScriptBlock -ArgumentList $modulePath, $configPath, $firstInstall
    } 'Installation/mise a jour Oxide'
})

$BtnInstallRustPlugin.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'Rust') { return }
    if ((Get-GdSServerStatus).Running) { Show-Info 'Arrete le serveur avant d''installer/mettre a jour un plugin.'; return }
    $cfg = Get-GdSConfig
    if (-not (Test-GdSOxideInstalled -Cfg $cfg)) { Show-Info "Installe d'abord Oxide (bouton 'Installer Oxide sur ce serveur' ci-dessus) avant d'ajouter un plugin."; return }
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = (Get-GdST 'Plugin Oxide (*.cs;*.zip)|*.cs;*.zip')
    $d.Title = (Get-GdST "Choisir le fichier .cs (ou zip) du plugin Oxide a installer/mettre a jour")
    if ($d.ShowDialog() -ne 'OK') { return }
    Invoke-Safe {
        $pluginName = Install-GdSRustPlugin -Cfg $cfg -Path $d.FileName
        Set-GlobalStatus "Plugin '$pluginName' installe/mis a jour (config/donnees existantes preservees)."
        Refresh-RustPluginsUI
    } 'Installation plugin Rust'
})

# Recherche uMod (onglet Mods, section Rust) - requete reseau legere (JSON, quelques centaines de
# Ko max) donc lancee directement dans le gestionnaire de clic, contrairement au telechargement
# Oxide/AsaApi (zips volumineux) qui tourne en Job. Voir Search-GdSUmodPlugins : passe uniquement
# par les endpoints /plugins/search.json et /plugins/<slug>.json d'umod.org (verifies sans
# challenge Cloudflare le 2026-09-13), jamais les pages HTML (bloquees par Cloudflare, y compris
# depuis ce serveur - meme limitation que dans l'environnement de dev).
$BtnSearchRustMods.Add_Click({
    $query = $RustModSearchText.Text.Trim()
    if (-not $query) { Show-Info 'Entre un mot-cle a rechercher (ex: backpack, kits, economie).'; return }
    Invoke-Safe {
        $RustModSearchStatusText.Text = (Get-GdST 'Recherche en cours...')
        $BtnSearchRustMods.IsEnabled = $false
        try {
            $search = Search-GdSUmodPlugins -Query $query -Game 'rust'
            $RustModSearchResultsGrid.ItemsSource = $search.Results
            $pagesInfo = if ($search.FetchedPages -lt $search.LastPage) { " ($($search.FetchedPages)/$($search.LastPage) pages chargees - affine ta recherche pour voir le reste)" } else { '' }
            $RustModSearchStatusText.Text = (Get-GdST "$($search.Total) resultat(s) trouve(s) sur umod.org - $($search.Results.Count) affiche(s)$pagesInfo.")
        } finally {
            $BtnSearchRustMods.IsEnabled = $true
        }
    } 'Recherche de plugins uMod'
})

# Double-clic sur une ligne de resultat = ouvrir sa page umod.org dans le navigateur par defaut
# (Start-Process resout le protocole https vers le navigateur systeme, aucune dependance
# supplementaire) - pratique pour lire la description complete/les commentaires avant d'installer,
# sans quitter GdSJeux. Un simple clic reste reserve a la selection (bouton "Installer").
$RustModSearchResultsGrid.Add_MouseDoubleClick({
    $selected = $RustModSearchResultsGrid.SelectedItem
    if (-not $selected -or -not $selected.Url) { return }
    Invoke-Safe {
        Start-Process $selected.Url | Out-Null
    } 'Ouverture de la page du plugin'
})

$BtnInstallRustModFromSearch.Add_Click({
    if ((Get-GdSActiveGameName) -ne 'Rust') { return }
    $selected = $RustModSearchResultsGrid.SelectedItem
    if (-not $selected) { Show-Info 'Selectionne un plugin dans les resultats de recherche ci-dessus.'; return }
    if ((Get-GdSServerStatus).Running) { Show-Info 'Arrete le serveur avant d''installer/mettre a jour un plugin.'; return }
    $cfg = Get-GdSConfig
    if (-not (Test-GdSOxideInstalled -Cfg $cfg)) { Show-Info "Installe d'abord Oxide (onglet Parametres, section Oxide et plugins) avant d'ajouter un plugin."; return }
    if (-not (Show-Confirm "Installer/mettre a jour le plugin '$($selected.Name)' (par $($selected.Author)) sur ce serveur ?")) { return }
    Invoke-Safe {
        $RustModInstallStatusText.Text = (Get-GdST "Installation de '$($selected.Name)' en cours...")
        $BtnInstallRustModFromSearch.IsEnabled = $false
        try {
            $pluginName = Install-GdSUmodPlugin -Cfg $cfg -Slug $selected.Slug
            $RustModInstallStatusText.Text = (Get-GdST "Plugin '$pluginName' installe/mis a jour avec succes.")
            Set-GlobalStatus "Plugin '$pluginName' installe/mis a jour depuis umod.org (config/donnees existantes preservees)."
            Refresh-RustPluginsUI
        } finally {
            $BtnInstallRustModFromSearch.IsEnabled = $true
        }
    } 'Installation plugin depuis uMod'
})

# ===========================================================================
# Timer de rafraichissement
# ===========================================================================

$script:SteamBuildJob = $null
$script:SteamBuildLastAttempt = [datetime]::MinValue
$script:SteamBuildJobScriptBlock = {
    param($ModulePath, $SteamCmdPath, $AppId)
    Import-Module $ModulePath -Force -WarningAction SilentlyContinue -DisableNameChecking
    Update-GdSSteamLatestBuildCache -SteamCmdPath $SteamCmdPath -AppId $AppId
}

$script:AsaApiCacheJob = $null
$script:AsaApiCacheNextCheck = Get-Date

function Step-AsaApiCacheWatch {
    # Empreinte + reseau : toujours dans un Job, au plus une verification toutes les 10 min.
    if ($script:AsaApiCacheJob) {
        if ($script:AsaApiCacheJob.State -notin @('Completed', 'Failed', 'Stopped')) { return }
        try {
            $watch = Receive-Job -Job $script:AsaApiCacheJob -ErrorAction Stop | Select-Object -Last 1
            if ($watch) {
                $script:AsaApiCacheRows = @($watch.Rows)
                if ((Get-GdSActiveGameName) -eq 'ArkAscended') { Update-AsaApiCacheStatusText }
                if ($watch.NewlyPublished) {
                    Set-GlobalStatus "Le fichier de l'API ARK est publie pour le build installe - tu peux reactiver l'API."
                    Show-GdSTrayBalloon -Title 'GDS Jeux' -Text "Le fichier de l'API ARK est publie pour le build installe."
                }
            }
        } catch {}
        Remove-Job -Job $script:AsaApiCacheJob -Force
        $script:AsaApiCacheJob = $null
    }
    if ((Get-Date) -lt $script:AsaApiCacheNextCheck) { return }
    $script:AsaApiCacheNextCheck = (Get-Date).AddMinutes(10)
    $script:AsaApiCacheJob = Start-Job -ScriptBlock {
        param($ModulePath)
        Import-Module $ModulePath -Force -DisableNameChecking
        Invoke-GdSAsaApiCacheWatch
    } -ArgumentList (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1')
}

$script:TimerTickCount = 0
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(3)
$timer.Add_Tick({
    try {
        $script:TimerTickCount++
        Refresh-Dashboard
        # Les trois appels ci-dessous peuvent chacun faire du disque/RCON/WMI. Les lancer tous les
        # 3 secondes sur le thread WPF donnait des micro-freezes perceptibles quand plusieurs profils
        # ARK existent. Les boutons "Actualiser" restent instantanes; ici on ne reduit que le polling.
        if ($script:TimerTickCount % 3 -eq 1) { Update-ServerTabsStatus }
        Refresh-LogViewer
        if ($script:TimerTickCount % 5 -eq 1) { Refresh-ChatUI }
        Step-PalPendingAction
        Step-SingleStopJob
        Step-BulkPendingStops
        Step-BackgroundAnnouncements
        Step-PalOnlineWatch
        Step-AsaApiCacheWatch
        # Bulle "joueurs en ligne" pres du message rapide - seulement si le serveur tourne,
        # sinon Invoke-PalApi echouerait a chaque tick (3s) pour rien.
        $timerActiveStatus = Get-GdSServerStatus
        if (($script:TimerTickCount % 5 -eq 1) -and $timerActiveStatus.Running -and (Test-PlayersAutoRefreshEnabled)) {
            Refresh-PlayersUI
        } elseif (-not $timerActiveStatus.Running) {
            $OnlinePlayersBadgeText.Text = '-'
            $TopPlayersCountText.Text = '-'
        }
        # Get-GdSBackups fait un Get-ChildItem -Recurse par sauvegarde (465 en prod sur
        # MonServeurPalworld) - refaire ce scan complet toutes les 3s ralentissait l'appli pour rien
        # (les sauvegardes ne changent pas seconde par seconde). Toutes les 10 ticks (~30s)
        # suffit ; toute action qui cree/supprime/restaure une sauvegarde appelle deja
        # Refresh-BackupsUI directement, donc ce throttle ne retarde jamais un retour visuel
        # apres une vraie action de l'utilisateur.
        if ($script:TimerTickCount % 10 -eq 1) { Refresh-BackupsUI }

        # Dernier buildid public Steam pour l'en-tete ARK du tableau de bord (voir Refresh-Dashboard) :
        # requete SteamCMD lente (plusieurs secondes) -> Job, jamais sur le thread UI. Au plus une
        # tentative toutes les 10 min, et seulement si le cache a plus de 30 min ou n'existe pas.
        if ($script:SteamBuildJob -and $script:SteamBuildJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try { Receive-Job -Job $script:SteamBuildJob -ErrorAction Stop | Out-Null } catch {}
            Remove-Job -Job $script:SteamBuildJob -Force
            $script:SteamBuildJob = $null
        }
        if (-not $script:SteamBuildJob -and (Get-GdSActiveGameName) -eq 'ArkAscended' -and ((Get-Date) - $script:SteamBuildLastAttempt).TotalMinutes -ge 10) {
            $steamAppId = [string](Get-GdSGameAdapter).SteamAppId
            $steamCache = Get-GdSSteamLatestBuildCached -AppId $steamAppId
            $cacheStale = (-not $steamCache) -or (((Get-Date) - [datetime]$steamCache.CheckedAt).TotalMinutes -ge 30)
            $steamCmd = (Get-GdSConfig).SteamCmdPath
            if ($cacheStale -and $steamCmd -and (Test-Path -LiteralPath $steamCmd)) {
                $script:SteamBuildLastAttempt = Get-Date
                $script:SteamBuildJob = Start-Job -ScriptBlock $script:SteamBuildJobScriptBlock -ArgumentList (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'), $steamCmd, $steamAppId
            }
        }

        if ($script:AsaApiUpdateJob -and $script:AsaApiUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $asaResult = Receive-Job -Job $script:AsaApiUpdateJob -ErrorAction Stop
                if ($asaResult.Updated) { Set-GlobalStatus "API mise a jour vers la version $($asaResult.Version)." }
                else { Set-GlobalStatus "API deja a jour (version $($asaResult.Version))." }
            } catch {
                Set-GlobalStatus "Erreur verification API (mise a jour du jeu lancee quand meme): $($_.Exception.Message)" $true
            }
            Remove-Job -Job $script:AsaApiUpdateJob -Force
            $script:AsaApiUpdateJob = $null
            Load-ToolSettings
            # Enchaine sur la mise a jour du jeu (SteamCMD) - c'est la 2e moitie du clic sur
            # "Verifier / installer la mise a jour" (voir BtnUpdateServer.Add_Click), differee
            # jusqu'ici pour ne jamais lancer les deux mises a jour en parallele. Dans son propre
            # try/catch (et non celui, muet, de tout le tick) pour que Start-GdSServerUpdate
            # (ex: steamcmd.exe introuvable) reactive le bouton et affiche l'erreur au lieu de le
            # laisser desactive indefiniment sans explication.
            try {
                $script:UpdateProcess = Start-GdSServerUpdate -Validate
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu en cours (SteamCMD)...')
            } catch {
                Set-GlobalStatus "Erreur lancement mise a jour du jeu: $($_.Exception.Message)" $true
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu non lancee (voir statut).')
                $BtnUpdateServer.IsEnabled = $true
            }
        }

        if ($script:PalDefenderUpdateJob -and $script:PalDefenderUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $pdResult = Receive-Job -Job $script:PalDefenderUpdateJob -ErrorAction Stop
                if ($pdResult.Updated) { Set-GlobalStatus "PalDefender mis a jour vers la version $($pdResult.Version)." }
                else { Set-GlobalStatus "PalDefender deja a jour (version $($pdResult.Version))." }
            } catch {
                Set-GlobalStatus "Erreur verification PalDefender (mise a jour du jeu lancee quand meme): $($_.Exception.Message)" $true
            }
            Remove-Job -Job $script:PalDefenderUpdateJob -Force
            $script:PalDefenderUpdateJob = $null
            try {
                $script:UpdateProcess = Start-GdSServerUpdate -Validate
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu en cours (SteamCMD)...')
            } catch {
                Set-GlobalStatus "Erreur lancement mise a jour du jeu: $($_.Exception.Message)" $true
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu non lancee (voir statut).')
                $BtnUpdateServer.IsEnabled = $true
            }
        }

        if ($script:AsaApiFirstInstallJob -and $script:AsaApiFirstInstallJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $result = Receive-Job -Job $script:AsaApiFirstInstallJob -ErrorAction Stop
                if ($result.Updated) { Set-GlobalStatus "API installee/mise a jour vers la version $($result.Version)." }
                else { Set-GlobalStatus "API deja a jour (version $($result.Version))." }
            } catch {
                Set-GlobalStatus "Erreur installation/mise a jour API: $($_.Exception.Message)" $true
            }
            Remove-Job -Job $script:AsaApiFirstInstallJob -Force
            $script:AsaApiFirstInstallJob = $null
            Load-ToolSettings
        }

        if ($script:AsaApiAllUpdateJob -and $script:AsaApiAllUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
            $job = $script:AsaApiAllUpdateJob
            # Remis a zero avant la fenetre modale : le minuteur continue pendant qu'elle est ouverte.
            $script:AsaApiAllUpdateJob = $null
            $report = try {
                $labels = @{ MiseAJour = 'mise a jour'; DejaAJour = 'deja a jour'; Allumee = 'SAUTEE (allumee)'; Erreur = 'ERREUR' }
                $rows = @(Receive-Job -Job $job -ErrorAction Stop)
                Set-GlobalStatus "API : $(@($rows | Where-Object { $_.Status -eq 'MiseAJour' }).Count) carte(s) mise(s) a jour, $(@($rows | Where-Object { $_.Status -in @('Allumee', 'Erreur') }).Count) non traitee(s)."
                ($rows | ForEach-Object { "$($_.ServerName) : $($labels[[string]$_.Status]) $($_.Version) $($_.Message)".TrimEnd() }) -join "`n"
            } catch {
                Set-GlobalStatus "Erreur mise a jour API: $($_.Exception.Message)" $true
                $null
            }
            Remove-Job -Job $job -Force
            Load-ToolSettings
            if ($report) { Show-Info "Mise a jour de l'API :`n`n$report" }
        }

        if ($script:ArkPluginAllUpdateJob -and $script:ArkPluginAllUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
            $job = $script:ArkPluginAllUpdateJob
            # Remis a zero avant la fenetre modale : le minuteur continue pendant qu'elle est ouverte.
            $script:ArkPluginAllUpdateJob = $null
            $BtnInstallArkPlugin.IsEnabled = $true
            $report = try {
                $labels = @{ Installe = (Get-GdST 'mise a jour'); Allumee = (Get-GdST 'SAUTEE (allumee)'); SansArkShop = (Get-GdST 'SAUTEE (pas de dossier ArkShop)'); Erreur = (Get-GdST 'ERREUR') }
                $rows = @(Receive-Job -Job $job -ErrorAction Stop)
                Set-GlobalStatus "ArkShop : $(@($rows | Where-Object { $_.Status -eq 'Installe' }).Count) carte(s) mise(s) a jour, $(@($rows | Where-Object { $_.Status -ne 'Installe' }).Count) non traitee(s)."
                ($rows | ForEach-Object {
                    $detail = if ($_.Status -eq 'Installe') { "- $($_.Copied) fichier(s) copie(s)" } else { '' }
                    $kept = if (@($_.Preserved).Count -gt 0) { "- conserve : $(@($_.Preserved) -join ', ')" } else { '' }
                    "$($_.ServerName) : $($labels[[string]$_.Status]) $detail $kept $($_.Message)".Trim()
                }) -join "`n"
            } catch {
                Set-GlobalStatus "Erreur mise a jour ArkShop: $($_.Exception.Message)" $true
                $null
            }
            Remove-Job -Job $job -Force
            if ($report) { Show-Info "Mise a jour ArkShop :`n`n$report" }
        }

        if ($script:OxideUpdateJob -and $script:OxideUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $oxideResult = Receive-Job -Job $script:OxideUpdateJob -ErrorAction Stop
                if ($oxideResult.Updated) { Set-GlobalStatus "Oxide mis a jour vers la version $($oxideResult.Version)." }
                else { Set-GlobalStatus "Oxide deja a jour (version $($oxideResult.Version))." }
            } catch {
                Set-GlobalStatus "Erreur verification Oxide (mise a jour du jeu lancee quand meme): $($_.Exception.Message)" $true
            }
            Remove-Job -Job $script:OxideUpdateJob -Force
            $script:OxideUpdateJob = $null
            Load-ToolSettings
            # Meme enchainement differe que pour AsaApiUpdateJob ci-dessus - 2e moitie du clic sur
            # "Verifier / installer la mise a jour" pour un profil Rust avec Oxide deja installe.
            try {
                $script:UpdateProcess = Start-GdSServerUpdate -Validate
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu en cours (SteamCMD)...')
            } catch {
                Set-GlobalStatus "Erreur lancement mise a jour du jeu: $($_.Exception.Message)" $true
                $UpdateStatusText.Text = (Get-GdST 'Mise a jour du jeu non lancee (voir statut).')
                $BtnUpdateServer.IsEnabled = $true
            }
        }

        if ($script:OxideFirstInstallJob -and $script:OxideFirstInstallJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $oxideInstallResult = Receive-Job -Job $script:OxideFirstInstallJob -ErrorAction Stop
                if ($oxideInstallResult.Updated) { Set-GlobalStatus "Oxide installe/mis a jour vers la version $($oxideInstallResult.Version)." }
                else { Set-GlobalStatus "Oxide deja a jour (version $($oxideInstallResult.Version))." }
            } catch {
                Set-GlobalStatus "Erreur installation/mise a jour Oxide: $($_.Exception.Message)" $true
            }
            Remove-Job -Job $script:OxideFirstInstallJob -Force
            $script:OxideFirstInstallJob = $null
            Load-ToolSettings
        }

        if ($script:ArkShopDeployJob -and $script:ArkShopDeployJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $deployResult = Receive-Job -Job $script:ArkShopDeployJob -ErrorAction Stop
                $detail = ($deployResult.Servers | ForEach-Object {
                    $state = Get-GdST $(if ($_.SyncSuccess -and $_.StartSuccess) { 'OK' } elseif (-not $_.StopSuccess) { 'pas arrete' } elseif (-not $_.SyncSuccess) { 'copie echouee' } else { 'redemarrage echoue' })
                    "$($_.ServerName): $state"
                }) -join "`n"
                Set-GlobalStatus $deployResult.Message $(-not $deployResult.Success)
                Show-Info "$($deployResult.Message)`n`n$detail"
            } catch {
                Set-GlobalStatus "Erreur deploiement boutique ARK: $($_.Exception.Message)" $true
                Show-Info "Erreur pendant le deploiement de la boutique sur les serveurs ARK:`n$($_.Exception.Message)"
            }
            Remove-Job -Job $script:ArkShopDeployJob -Force
            $script:ArkShopDeployJob = $null
            $BtnDeployArkShop.IsEnabled = $true
            Build-ServerTabs
            Refresh-AllServerUI
        }

        if ($script:DeleteProfileJob) {
            # Progress records du Job lus en direct, pas seulement a la fin (voir Invoke-GdS7Zip/
            # Remove-GdSServerProfileAndArchive dans le module) - c'est ce qui alimente la barre
            # de progression pendant que la compression 7z tourne encore en arriere-plan.
            $progressRecords = $script:DeleteProfileJob.ChildJobs[0].Progress
            if ($progressRecords.Count -gt 0) {
                $last = $progressRecords[$progressRecords.Count - 1]
                if ($last.RecordType -ne 'Completed') {
                    $DeleteProfileProgressBar.Value = $last.PercentComplete
                    $DeleteProfileProgressText.Text = (Get-GdST "Suppression de '$($script:DeleteProfileName)' : $($last.StatusDescription)")
                }
            }
            if ($script:DeleteProfileJob.State -in @('Completed', 'Failed', 'Stopped')) {
                try {
                    $result = Receive-Job -Job $script:DeleteProfileJob -ErrorAction Stop
                    Build-ServerTabs
                    Refresh-AllServerUI
                    Set-GlobalStatus $result.Message $(-not $result.Success)
                    Show-Info $result.Message
                } catch {
                    Set-GlobalStatus "Erreur suppression '$($script:DeleteProfileName)': $($_.Exception.Message)" $true
                    Show-Info "Erreur suppression '$($script:DeleteProfileName)':`n$($_.Exception.Message)"
                }
                Remove-Job -Job $script:DeleteProfileJob -Force
                $script:DeleteProfileJob = $null
                $script:DeleteProfileName = $null
                $ServerTabsPanel.IsEnabled = $true
                $BtnDeleteProfile.IsEnabled = $true
                $DeleteProfileProgressPanel.Visibility = 'Collapsed'
            }
        }

        if ($script:DisconnectAllJob -and $script:DisconnectAllJob.State -in @('Completed', 'Failed', 'Stopped')) {
            try {
                $results = @(Receive-Job -Job $script:DisconnectAllJob -ErrorAction Stop)
                $ok = @($results | Where-Object { $_.StopSuccess }).Count
                $total = $results.Count
                $taskCount = 0
                foreach ($r in $results) { $taskCount += @($r.TasksDisabled).Count }
                Set-GlobalStatus "Deconnexion terminee: $ok/$total serveurs arretes ou deja arretes, $taskCount taches mises en pause."
                Show-GdSTrayBalloon -Title 'GDS Jeux' -Text "Deconnexion terminee: $ok/$total serveurs arretes ou deja arretes."
                Build-ServerTabs
                Refresh-AllServerUI
            } catch {
                Set-GlobalStatus "Erreur deconnexion globale: $($_.Exception.Message)" $true
                Show-GdSTrayBalloon -Title 'GDS Jeux' -Text "Erreur deconnexion globale: $($_.Exception.Message)"
            }
            Remove-Job -Job $script:DisconnectAllJob -Force
            $script:DisconnectAllJob = $null
            if ($script:ExitAfterDisconnect) {
                # Choix "Arreter tous les serveurs et fermer" du X : arret termine, on ferme.
                $script:AllowRealExit = $true
                $window.Close()
                return
            }
        }

        if ($script:BulkStartJob) {
            if ($script:BulkStartJob.State -in @('Completed', 'Failed', 'Stopped')) {
                try {
                    $all = @(Receive-Job -Job $script:BulkStartJob -ErrorAction Stop)
                    $stops = @($all | Where-Object { $_.Phase -eq 'Stop' })
                    $results = @($all | Where-Object { $_.Phase -eq 'Start' })
                    $confirms = @($all | Where-Object { $_.Phase -eq 'Confirm' })
                    $ok = @($results | Where-Object Success).Count
                    $ready = @($confirms | Where-Object Ready).Count
                    $stopFailed = @($stops | Where-Object { -not $_.Success })
                    $failed = @($results | Where-Object { -not $_.Success })
                    $notReady = @($confirms | Where-Object { -not $_.Ready })
                    if ($script:BulkStartTotal -gt 0) {
                        $BulkActionsStatusText.Text = "$ok/$($script:BulkStartTotal) demarre(s), $ready confirme(s)."
                        Set-GlobalStatus "Demarrage groupe ($($script:BulkStartGame)): $ok/$($script:BulkStartTotal) lance(s), $ready repondent." (($ready -ne $script:BulkStartTotal) -or $stopFailed.Count -gt 0)
                    } else {
                        $stopOk = $stops.Count - $stopFailed.Count
                        $BulkActionsStatusText.Text = "$stopOk/$($stops.Count) arrete(s)."
                        Set-GlobalStatus "Arret groupe ($($script:BulkStartGame)): $stopOk/$($stops.Count) arrete(s)." ($stopFailed.Count -gt 0)
                    }
                    if ($stopFailed.Count -gt 0 -or $failed.Count -gt 0 -or $notReady.Count -gt 0) {
                        $msg = ''
                        if ($stopFailed.Count -gt 0) { $msg += "Echecs d'arret (pas relances):`n" + (($stopFailed | ForEach-Object { "$($_.ServerName): $($_.Message)" }) -join "`n") + "`n`n" }
                        if ($failed.Count -gt 0) { $msg += "Echecs de demarrage:`n" + (($failed | ForEach-Object { "$($_.ServerName): $($_.Message)" }) -join "`n") + "`n`n" }
                        if ($notReady.Count -gt 0) { $msg += "Pas encore confirmes (toujours en marche, a surveiller):`n" + (($notReady | ForEach-Object { "$($_.ServerName): $($_.Message)" }) -join "`n") }
                        Show-Info $msg.Trim()
                    } elseif ($script:BulkStartTotal -gt 0) {
                        Show-GdSTrayBalloon -Title 'GDS Jeux' -Text "Demarrage groupe termine: $ok/$($script:BulkStartTotal) serveurs repondent."
                    } else {
                        Show-GdSTrayBalloon -Title 'GDS Jeux' -Text "Arret groupe termine: $($stops.Count) serveur(s) arrete(s)."
                    }
                } catch {
                    Set-GlobalStatus "Erreur demarrage groupe: $($_.Exception.Message)" $true
                }
                Remove-Job -Job $script:BulkStartJob -Force
                $script:BulkStartJob = $null
                Set-BulkProgress -Visible $false
                Update-ServerTabsStatus
                Refresh-Dashboard
            } else {
                # Progression : les resultats deja emis (un par serveur demarre) sans vider le Job.
                $sofar = @(Receive-Job -Job $script:BulkStartJob -Keep -ErrorAction SilentlyContinue)
                $done = @($sofar | Where-Object { $_.Phase -eq 'Start' }).Count
                $stoppedSoFar = @($sofar | Where-Object { $_.Phase -eq 'Stop' }).Count
                $groupElapsed = [int]((Get-Date) - $script:BulkStartedAt).TotalSeconds
                if ($script:BulkStopTotal -gt 0 -and $stoppedSoFar -lt $script:BulkStopTotal) {
                    # Les arrets tournent en parallele (un Job par serveur) : la barre reste animee tant qu'aucun n'est
                    # termine, puis avance de serveur en serveur.
                    $BulkActionsStatusText.Text = (Get-GdST "Arret en cours : $stoppedSoFar/$($script:BulkStopTotal) arrete(s) - $groupElapsed s (sauvegarde du monde, souvent 15 a 60 s). GdS reste utilisable.")
                    if ($stoppedSoFar -gt 0) { Set-BulkProgress -Visible $true -Value $stoppedSoFar -Maximum $script:BulkStopTotal } else { Set-BulkProgress -Visible $true }
                } elseif ($done -lt $script:BulkStartTotal) {
                    $BulkActionsStatusText.Text = (Get-GdST "Demarrage : $done/$($script:BulkStartTotal) lance(s) - $groupElapsed s (vague suivante des que la premiere repond, 5 min max)...")
                    Set-BulkProgress -Visible $true -Value $done -Maximum $script:BulkStartTotal
                } else {
                    $BulkActionsStatusText.Text = (Get-GdST "$done/$($script:BulkStartTotal) lance(s) - verification qu'ils repondent (10 min max) - $groupElapsed s...")
                    Set-BulkProgress -Visible $true
                }
            }
        }

        if ($script:BulkUpdateJob) {
            if ($script:BulkUpdateJob.State -in @('Completed', 'Failed', 'Stopped')) {
                try {
                    $results = @(Receive-Job -Job $script:BulkUpdateJob -ErrorAction Stop)
                    $ok = @($results | Where-Object { $_.Success }).Count
                    $lines = foreach ($r in $results) {
                        $mark = if ($r.Success) { 'OK   ' } else { 'ECHEC' }
                        $parts = @("jeu: $($r.GameMessage)")
                        if ($r.AddonName) { $parts += "$($r.AddonName): $($r.AddonMessage)" }
                        if ($r.InstalledBuild) { $parts += "build $($r.InstalledBuild)" }
                        if ($r.ApiCacheMissing) { $parts += "ATTENTION: API pas encore prete pour ce build, le serveur ne demarrera pas avec elle" }
                        "$mark  $($r.ServerName) - $($parts -join ' | ')"
                    }
                    $latest = @($results | Where-Object { $_.LatestBuild } | Select-Object -First 1)
                    $latestLine = if ($latest.Count -gt 0) { "Derniere version Steam: build $($latest[0].LatestBuild)" } else { 'Derniere version Steam: non verifiable pour le moment.' }
                    $summary = "Mise a jour groupee ($($script:BulkUpdateGame)): $ok/$($results.Count) reussie(s)."
                    $BulkActionsStatusText.Text = "$ok/$($results.Count) a jour."
                    Set-GlobalStatus $summary ($ok -ne $results.Count)
                    Show-Info "$summary`n$latestLine`n`n$($lines -join "`n")"
                } catch {
                    $BulkActionsStatusText.Text = (Get-GdST 'Mise a jour groupee en erreur.')
                    Set-GlobalStatus "Erreur mise a jour groupee: $($_.Exception.Message)" $true
                    Show-Info "Erreur pendant la mise a jour groupee:`n$($_.Exception.Message)"
                }
                Remove-Job -Job $script:BulkUpdateJob -Force
                $script:BulkUpdateJob = $null
                Set-BulkProgress -Visible $false
                $BtnBulkUpdate.IsEnabled = $true
                $script:AsaApiCacheNextCheck = Get-Date
                Update-ServerTabsStatus
                Refresh-Dashboard
            } else {
                $elapsed = [int]((Get-Date) - $script:BulkUpdateStartedAt).TotalMinutes
                $BulkActionsStatusText.Text = (Get-GdST "Mise a jour groupee en cours... ($elapsed min)")
                Set-BulkProgress -Visible $true
            }
        }

        # Version publique : signe d'activite pendant l'installation / mise a jour SteamCMD - barre
        # animee, pourcentage et etape lus dans update.log quand SteamCMD les ecrit, et duree.
        if ($script:UpdateProcess -and -not $script:UpdateProcess.HasExited) {
            try {
                if ($script:UpdateProgressPid -ne $script:UpdateProcess.Id) {
                    $script:UpdateProgressPid = $script:UpdateProcess.Id
                    $script:UpdateProgressBase = ([string]$UpdateStatusText.Text) -replace '\.+$', ''
                    $script:UpdateProgressStart = Get-Date
                    $script:UpdateProgressTick = 0
                }
                $script:UpdateProgressTick++
                $frames = @([char]0x25D0, [char]0x25D3, [char]0x25D1, [char]0x25D2)
                $spin = $frames[$script:UpdateProgressTick % $frames.Count]
                $minutes = [int][Math]::Floor(((Get-Date) - $script:UpdateProgressStart).TotalMinutes)
                $progress = $null
                if ($script:UpdateProcess.PSObject.Properties['GdSLogFile']) {
                    $progress = Get-GdSSteamCmdProgress -LogFile $script:UpdateProcess.GdSLogFile
                }
                $UpdateProgressBar.Visibility = 'Visible'
                if ($progress) {
                    $UpdateProgressBar.IsIndeterminate = $false
                    $UpdateProgressBar.Value = [Math]::Min(100, [Math]::Max(0, $progress.Percent))
                    $pct = $progress.Percent.ToString('0.0', [System.Globalization.CultureInfo]::GetCultureInfo('fr-CA'))
                    $UpdateStatusText.Text = (Get-GdST "$($script:UpdateProgressBase) $spin  $pct % ($($progress.Phase)) - depuis $minutes min")
                } else {
                    $UpdateProgressBar.IsIndeterminate = $true
                    $UpdateStatusText.Text = (Get-GdST "$($script:UpdateProgressBase) $spin  SteamCMD travaille - depuis $minutes min")
                }
            } catch {}
        }

        if ($script:UpdateProcess -and $script:UpdateProcess.HasExited) {
            $UpdateProgressBar.Visibility = 'Collapsed'
            $script:UpdateProgressPid = $null
            $exit = $null
            if ($script:UpdateProcess.PSObject.Properties['GdSVerifiedUpdate']) {
                try { $exit = $script:UpdateProcess.ExitCode } catch {}
            }
            # Version publique : SteamCMD direct ne donne pas de code fiable - verifie qu'il a bien
            # depose des fichiers du jeu (sinon un serveur neuf restait vide sans message clair).
            $filesOk = $true
            if ($null -eq $exit -and $script:UpdateProcess.PSObject.Properties['GdSServerDir']) {
                try { $filesOk = Test-GdSServerFilesPresent -ServerDir $script:UpdateProcess.GdSServerDir } catch {}
            }
            # Premiere installation sur un PC neuf : SteamCMD echoue souvent au tout premier
            # telechargement puis reussit au suivant (vu a l'essai). Nouvel essai automatique,
            # jusqu'a 3 essais en tout, seulement si le serveur actif est toujours le meme.
            $retried = $false
            if (-not $filesOk) {
                $attempt = if ($script:UpdateProcess.PSObject.Properties['GdSAttempt']) { [int]$script:UpdateProcess.GdSAttempt } else { 1 }
                $sameServer = $false
                try { $sameServer = ([string](Get-GdSConfig).ServerDir -eq [string]$script:UpdateProcess.GdSServerDir) } catch {}
                if ($attempt -lt 3 -and $sameServer) {
                    try {
                        if ($script:UpdateProcess.PSObject.Properties['GdSLogFile'] -and (Test-Path -LiteralPath $script:UpdateProcess.GdSLogFile)) {
                            Copy-Item -LiteralPath $script:UpdateProcess.GdSLogFile -Destination ($script:UpdateProcess.GdSLogFile -replace '\.log$', "-essai$attempt.log") -Force
                        }
                        $retry = Start-GdSServerUpdate
                        $retry | Add-Member -NotePropertyName GdSAttempt -NotePropertyValue ($attempt + 1) -Force
                        $UpdateStatusText.Text = (Get-GdST "Installation en cours (SteamCMD) - nouvel essai automatique $($attempt + 1) sur 3...")
                        $script:UpdateProcess = $retry
                        $retried = $true
                    } catch {}
                }
            }
            if ($retried) { return }
            $UpdateStatusText.Text = if ($null -ne $exit -and $exit -ne 0) {
                "ECHEC de la mise a jour (code $exit) - voir update.log ($(Get-Date -Format 'HH:mm:ss'))."
            } elseif (-not $filesOk) {
                "ECHEC de l'installation : aucun fichier du jeu telecharge - clique Mettre a jour pour reessayer ($(Get-Date -Format 'HH:mm:ss'))."
            } else {
                "Mise a jour terminee ($(Get-Date -Format 'HH:mm:ss'))."
            }
            $UpdateStatusText.Text = Get-GdST $UpdateStatusText.Text
            if (-not $filesOk) {
                Set-GlobalStatus "L'installation n'a telecharge aucun fichier du jeu. Clique Mettre a jour (Tableau de bord) pour reessayer ; le detail est dans update.log." $true
            }
            $BtnUpdateServer.IsEnabled = $true
            $script:UpdateProcess = $null
        }
    } catch {}
})
$timer.Start()

# ===========================================================================
# Multi-serveurs : selecteur + bascule + assistant de creation
# ===========================================================================

function Refresh-AllServerUI {
    <#
      Recharge TOUT ce qui depend du serveur actif - la meme sequence qu'au demarrage, reutilisee
      telle quelle apres un changement de serveur (Set-GdSActiveServer) ou une creation de profil.
      Build-ConfigFields EN FAIT PARTIE ici (contrairement a avant l'adaptateur de champs par jeu) :
      la structure des champs vient maintenant de (Get-GdSGameAdapter).ConfigFields, qui differe
      d'un jeu a l'autre - donc a reconstruire a chaque fois que le serveur actif change de jeu.
    #>
    # Chaque etape est chronometree (Measure-GdSUiStep) et le detail est ecrit dans
    # gdsjeux-perf.log quand le total depasse 700 ms - lenteur au changement d'onglet signalee le
    # 2026-11-02 : on veut savoir QUELLE etape coute, mesure dans la vraie fenetre plutot que
    # devinee (les fonctions WPF ne se mesurent pas hors de l'appli).
    $script:UiStepTimings = New-Object System.Collections.Generic.List[string]
    $totalSw = [Diagnostics.Stopwatch]::StartNew()
    # Portee de rafraichissement (module) : config.json et liste des processus lus une fois pour
    # tout le rechargement au lieu d'a chaque etape (voir Enter-GdSRefreshScope, 2026-12-16).
    # Indicateur "occupe" affiche UNE fois pour tout le rechargement (et un seul rendu force), au
    # lieu des 12 Invoke-Safe d'avant : chacun forcait un rendu qui pompait le dispatcher, si bien
    # que tout travail en attente (rendu de grilles, minuteurs, resultats de Jobs) s'executait au
    # milieu et etait compte dans l'etape en cours (pics de 3 a 10 s dans gdsjeux-perf.log, ex.
    # "Bannis" a 3.3 s pour lire un petit BanList.txt), et chacun refermait la barre d'activite
    # des la 1re etape. Les erreurs restent signalees de la meme facon (Invoke-GdSUiStepSafe).
    $wasBusy = $GlobalBusyBar.Visibility -eq 'Visible'
    if (-not $wasBusy) {
        $window.Cursor = [System.Windows.Input.Cursors]::Wait
        $GlobalBusyBar.Visibility = 'Visible'
        Invoke-GdSUiRender
    }
    Enter-GdSRefreshScope
    try {
        Measure-GdSUiStep 'Visibilite onglets' { Update-GameSpecificTabsVisibility }
        Measure-GdSUiStep 'Illustration' { Invoke-GdSUiStepSafe { Update-GameThemeAssets } 'Illustration thematique' }
        Measure-GdSUiStep 'Actions groupees' { Invoke-GdSUiStepSafe { Update-BulkActionsUI } 'Actions groupees' }
        Measure-GdSUiStep 'Build-ConfigFields' { Invoke-GdSUiStepSafe { Build-ConfigFields } 'Construction des champs de configuration' }
        Measure-GdSUiStep 'Load-ConfigFields' { Invoke-GdSUiStepSafe { Load-ConfigFields } 'Chargement config' }
        Measure-GdSUiStep 'Mods' { Invoke-GdSUiStepSafe { Refresh-ModsUI } 'Chargement mods' }
        Measure-GdSUiStep 'Plugins Rust' { Invoke-GdSUiStepSafe { Refresh-RustPluginsUI } 'Chargement plugins Rust' }
        Measure-GdSUiStep 'Mods ARK' { Invoke-GdSUiStepSafe { Refresh-ArkModsUI } 'Chargement mods ARK' }
        Measure-GdSUiStep 'Joueurs' { Invoke-GdSUiStepSafe { Refresh-PlayersUI } 'Chargement joueurs' }
        Measure-GdSUiStep 'Bannis' { Invoke-GdSUiStepSafe { Refresh-BanListUI } 'Chargement bannis' }
        Measure-GdSUiStep 'Backups' { Invoke-GdSUiStepSafe { Refresh-BackupsUI; Refresh-AutoBackupFields } 'Chargement backups' }
        Measure-GdSUiStep 'Redemarrage quotidien' { Invoke-GdSUiStepSafe { Refresh-ScheduledRestartUI } 'Chargement redemarrage quotidien' }
        Measure-GdSUiStep 'Parametres' { Invoke-GdSUiStepSafe { Load-ToolSettings } 'Chargement parametres' }
        Measure-GdSUiStep 'Cluster et demarrage auto' { Invoke-GdSUiStepSafe { Refresh-ClusterAndAutoStartUI } 'Cluster et demarrage automatique' }
        Measure-GdSUiStep 'Tableau de bord' { Refresh-Dashboard }
        Measure-GdSUiStep 'Journal' { Refresh-LogViewer }
        Measure-GdSUiStep 'Chat' { Refresh-ChatUI }
        Measure-GdSUiStep 'Action programmee' { Update-PendingActionUI }
    } finally {
        Exit-GdSRefreshScope
        if (-not $wasBusy) {
            $GlobalBusyBar.Visibility = 'Collapsed'
            $window.Cursor = $null
        }
    }
    $totalSw.Stop()
    if ($totalSw.ElapsedMilliseconds -ge 700) {
        try {
            "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Refresh-AllServerUI '$(Get-GdSActiveServerName)' : $($totalSw.ElapsedMilliseconds) ms - $($script:UiStepTimings -join ' | ')" |
                Out-File (Join-Path $PSScriptRoot 'gdsjeux-perf.log') -Append -Encoding UTF8
        } catch {}
    }
}

function Invoke-GdSUiStepSafe([scriptblock]$action, [string]$context) {
    <# Variante d'Invoke-Safe pour les etapes de Refresh-AllServerUI : meme traitement d'erreur
       (statut en rouge + fenetre d'information), mais SANS curseur/barre/rendu force a chaque
       etape - Refresh-AllServerUI les gere une seule fois pour tout le rechargement. #>
    try {
        & $action
    } catch {
        Set-GlobalStatus "Erreur ($context): $($_.Exception.Message)" $true
        Show-Info "Erreur ($context):`n$($_.Exception.Message)"
    }
}

function Measure-GdSUiStep {
    <# Execute une etape de Refresh-AllServerUI et note sa duree dans $script:UiStepTimings.
       Les erreurs ne sont PAS avalees ici (meme comportement qu'avant l'ajout du chrono). #>
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][scriptblock]$Step)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { & $Step } finally {
        $sw.Stop()
        # $null -ne (et pas un simple if) : une List vide vaut $false en PowerShell, donc rien
        # n'etait jamais ajoute (journal perf vide, constate le 2026-11-02).
        if ($null -ne $script:UiStepTimings) { $script:UiStepTimings.Add("${Label}=$($sw.ElapsedMilliseconds)") }
    }
}

function Switch-PalActiveServerFromTab {
    <# Appele par le clic sur un onglet de serveur. #>
    <# Lenteur signalee 2026-11-02 : l'onglet ne s'allumait en vert qu'APRES tout le
       rechargement (Refresh-AllServerUI, plusieurs centaines de ms a quelques secondes), car WPF
       ne peint rien tant que le thread UI est occupe. Maintenant : surbrillance seule (quasi
       gratuite) + rendu force AVANT le rechargement, donc retour visuel immediat. Les pastilles
       d'etat ne sont plus recalculees ici (le changement d'onglet ne change l'etat d'aucun
       serveur, le minuteur s'en charge) - c'etait environ 1 s de lectures pour 14 profils.
       Invoke-GdSUiRender pompe le dispatcher : un 2e clic d'onglet peut donc arriver pendant le
       rechargement - il change seulement le serveur actif et la surbrillance, et la boucle
       ci-dessous recharge une fois de plus pour le dernier onglet clique. Un compteur de
       generation (et pas une comparaison de nom) detecte aussi un aller-retour A -> B -> A
       pendant le rechargement, qui aurait laisse des panneaux remplis avec B.
       Pendant le rechargement, le contenu (MainTabs) ne recoit plus les clics : sinon un
       "Enregistrer" clique a ce moment ecrirait les valeurs encore affichees de l'ANCIEN serveur
       dans le NOUVEAU serveur actif (Save-GdSConfig vise toujours le serveur actif). La bande
       d'onglets, elle, reste cliquable. #>
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -eq (Get-GdSActiveServerName)) { return }
    Invoke-Safe {
        Set-GdSActiveServer -Name $Name
        $script:TabSwitchGeneration++
        Update-ServerTabsHighlight
        Set-GlobalStatus "Chargement de '$Name'..."
        if ($script:TabSwitchInProgress) { return }
        $script:TabSwitchInProgress = $true
        $MainTabs.IsHitTestVisible = $false
        # Minuteur de 3 s en pause : chaque Invoke-Safe pompe le dispatcher, donc un tick pouvait
        # s'executer AU MILIEU du rechargement (pics de 0.7-1.3 s sur des etapes quasi vides dans
        # gdsjeux-perf.log, 2026-11-02). Il reprend dans le finally.
        $timerWasRunning = $timer.IsEnabled
        $timer.Stop()
        try {
            Invoke-GdSUiRender
            do {
                $generation = $script:TabSwitchGeneration
                Refresh-AllServerUI
            } while ($script:TabSwitchGeneration -ne $generation)
        } finally {
            $script:TabSwitchInProgress = $false
            $MainTabs.IsHitTestVisible = $true
            if ($timerWasRunning) { $timer.Start() }
        }
        Set-GlobalStatus "Serveur actif : $(Get-GdSActiveServerName)"
    } 'Changement de serveur'
}

$script:TabSwitchGeneration = 0
$script:TabSwitchInProgress = $false

function Update-ServerTabsHighlight {
    <# Surbrillance verte de l'onglet actif uniquement (aucune lecture d'etat serveur). #>
    if (-not $script:ServerTabButtons) { return }
    $activeName = Get-GdSActiveServerName
    $bc = New-Object System.Windows.Media.BrushConverter
    $selectedBrush = $bc.ConvertFromString((Get-GdSThemeColor '#2f6f42' -Role Background))
    $normalBrush = $bc.ConvertFromString((Get-GdSThemeColor '#1c2620' -Role Background))
    foreach ($name in $script:ServerTabButtons.Keys) {
        $script:ServerTabButtons[$name].Background = if ($name -eq $activeName) { $selectedBrush } else { $normalBrush }
    }
}

$script:ReadyStateCache = @{}

function Get-GdSServerReadyStateCached {
    <#
      Meme resultat que Get-GdSServerReadyStateFor (module), avec une mise en cache PAR PID
      cote GUI : une fois un serveur confirme 'Ready', on ne re-scanne plus son journal a chaque
      tick (3s) tant que le meme processus tourne - seul le court intervalle "Starting" (pendant
      le vrai demarrage du jeu, jusqu'a 1-5 min pour ARK) paie le cout d'un Select-String par
      tick. Meme logique de throttle que Refresh-BackupsUI/Refresh-ChatUI (voir CHANGELOG
      2026-08-29) : eviter un travail repete sur un etat qui, une fois atteint, ne change plus
      tant que le processus ne redemarre pas (PID different = cache invalide, re-verifie).
    #>
    param([Parameter(Mandatory)][string]$ServerName)
    $status = Get-GdSServerStatusFor -ServerName $ServerName
    if (-not $status.Running) { $script:ReadyStateCache.Remove($ServerName); return 'Stopped' }
    $cached = $script:ReadyStateCache[$ServerName]
    if ($cached -and $cached.ProcessId -eq $status.ProcessId -and $cached.State -eq 'Ready') { return 'Ready' }
    $state = Get-GdSServerReadyStateFor -ServerName $ServerName
    if ($state -eq 'Ready') { $script:ReadyStateCache[$ServerName] = @{ ProcessId = $status.ProcessId; State = 'Ready' } }
    $state
}

function Get-GdSReadyStateColor {
    param([Parameter(Mandatory)][string]$State)
    switch ($State) {
        'Ready'    { 'LightGreen' }
        'Starting' { '#f0ad4e' }
        default    { '#d9534f' }
    }
}

function Set-GdSStatusDotState {
    <# Colore une pastille de statut ET lui donne un halo lumineux assorti (DropShadowEffect,
       meme teinte que le remplissage) - touche "voyant lumineux de console" plutot qu'un simple
       rond plat, plus lisible d'un coup d'oeil pour l'usage reel de ces pastilles (etat en
       direct d'un serveur/groupe). Reutilise le meme objet Effect d'un appel a l'autre (cree une
       seule fois par pastille, seule sa couleur est mise a jour ensuite) - pas de recreation
       d'objet a chaque tick du minuteur (3s). #>
    param([Parameter(Mandatory)]$Dot, [Parameter(Mandatory)][string]$State)
    $colorText = Get-GdSReadyStateColor $State
    $Dot.Fill = $colorText
    if (-not ($Dot.Effect -is [System.Windows.Media.Effects.DropShadowEffect])) {
        $glow = New-Object System.Windows.Media.Effects.DropShadowEffect
        $glow.BlurRadius = 8
        $glow.ShadowDepth = 0
        $glow.Opacity = 0.85
        $Dot.Effect = $glow
    }
    $Dot.Effect.Color = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($colorText).Color
}

function Get-GdSAggregateReadyState {
    <# Etat "resume" d'un groupe de serveurs (pour la pastille de jeu) : vert si au moins un est
       confirme pret, sinon jaune si au moins un est en cours de demarrage, sinon rouge. #>
    param([string[]]$ServerNames)
    if (-not $ServerNames -or $ServerNames.Count -eq 0) { return 'Stopped' }
    $states = @($ServerNames | ForEach-Object { Get-GdSServerReadyStateCached -ServerName $_ })
    if ($states -contains 'Ready') { return 'Ready' }
    if ($states -contains 'Starting') { return 'Starting' }
    'Stopped'
}

function Update-ServerTabsStatus {
    <# Met a jour, SANS reconstruire les onglets : la pastille de chaque serveur (rouge=arrete,
       jaune=processus lance mais pas encore confirme pret, vert=confirme pret - voir
       Get-GdSServerReadyStateCached/Get-GdSServerReadyStateFor, sans jamais changer le serveur
       actif), la pastille agregee de chaque groupe de jeu, et la mise en surbrillance de
       l'onglet actif. Appelee au changement de serveur et a chaque tick du minuteur (3s). #>
    # Etat lu UNE fois par serveur pour tout l'appel (2026-11-02) : avant, chaque serveur etait
    # lu deux fois (pastille de groupe PUIS pastille d'onglet), soit environ 1 s par appel pour
    # 14 profils.
    $states = @{}
    $getState = { param($n) if (-not $states.ContainsKey($n)) { $states[$n] = Get-GdSServerReadyStateCached -ServerName $n }; $states[$n] }
    if ($script:GameGroupDots) {
        foreach ($gameName in $script:GameGroupDots.Keys) {
            $groupStates = @($script:GameGroupNames[$gameName] | ForEach-Object { & $getState $_ })
            $aggregate = if ($groupStates -contains 'Ready') { 'Ready' } elseif ($groupStates -contains 'Starting') { 'Starting' } else { 'Stopped' }
            Set-GdSStatusDotState -Dot $script:GameGroupDots[$gameName] -State $aggregate
        }
    }
    if (-not $script:ServerTabButtons) { return }
    Update-ServerTabsHighlight
    foreach ($name in $script:ServerTabButtons.Keys) {
        $dot = $script:ServerTabDots[$name]
        if ($dot) {
            Set-GdSStatusDotState -Dot $dot -State (& $getState $name)
        }
    }
}

function Expand-GdSGameGroup {
    <#
      Bascule le groupe de jeu deploye dans la bande d'onglets et reconstruit. Existe comme
      fonction NOMMEE plutot qu'un simple bloc inline dans le gestionnaire de clic : un
      scriptblock imbrique dans une closure (.GetNewClosure(), voir le clic des pastilles de jeu
      dans Build-ServerTabs) ecrit `$script:xxx = ...` dans le scope PRIVE de la closure, pas
      dans le vrai scope du script - bug reel trouve en testant en conditions reelles (2026-08-30,
      signale par l'utilisateur : cliquer sur "Palworld" ne cachait jamais les serveurs ARK,
      confirme par test isole : la valeur ne changeait jamais malgre la capture correcte de
      $gameName). Une fonction normale, elle, resout toujours $script: vers le vrai scope du
      script peu importe qui l'appelle - meme principe deja utilise par Close-GdSProfile/
      Switch-PalActiveServerFromTab pour la meme raison.
    #>
    param([Parameter(Mandatory)][string]$Game)
    $script:ExpandedGame = $Game
    Build-ServerTabs
    # Ne change jamais le serveur actif (deliberement, voir docstring) donc pas de
    # Refresh-AllServerUI complet ici - seule la visibilite de $BtnDeployArkShop depend de
    # $script:ExpandedGame plutot que du serveur actif (voir Update-GameSpecificTabsVisibility),
    # elle doit etre reevaluee des qu'on regarde un autre groupe, meme sans y basculer.
    Update-GameSpecificTabsVisibility
}

function Get-GdSGameIconPath {
    <# Chemin absolu (file://) de l'icone assets\icon-<jeu>.png pour la pastille de jeu (voir
       Build-ServerTabs) - $null si aucune icone connue pour ce jeu ou si le fichier a disparu,
       jamais une exception (purement cosmetique, ne doit jamais empecher la bande d'onglets de
       se construire). #>
    param([Parameter(Mandatory)][string]$Game)
    $fileName = switch ($Game) {
        'Palworld'     { 'icon-palworld.png' }
        'ArkAscended'  { 'icon-ark.png' }
        default        { $null }
    }
    if (-not $fileName) { return $null }
    $path = Join-Path $PSScriptRoot "assets\$fileName"
    if (Test-Path -LiteralPath $path) { return $path }
    $null
}

function Get-GdSGameDisplayName {
    param([Parameter(Mandatory)][string]$Game)
    switch ($Game) {
        'ArkAscended'        { 'ARK: Survival Ascended' }
        'FarmingSimulator25' { 'Farming Simulator 25' }
        'ConanExiles'        { 'Conan Exiles' }
        default              { $Game }
    }
}

function Build-ServerTabs {
    <#
      Reconstruit entierement la bande d'onglets, sur 2 rangees pour economiser l'espace quand
      plusieurs serveurs partagent le meme jeu (pense pour le jour ou les 10 vrais serveurs ARK
      de production rejoindront GdSJeux, voir CHANGELOG 2026-08-29) :
      - GameGroupsPanel : une "pastille de jeu" par jeu deja installe (nom + compteur + pastille
        agregee), cliquable, puis un "+" pour creer/installer un jeu depuis la liste complete.
      - ServerTabsPanel : les onglets serveur (pastille + nom + "x" pour fermer) + le "+" de la
        categorie ouverte, mais SEULEMENT ceux du jeu actuellement deploye ($script:ExpandedGame) -
        un seul groupe visible a la fois (accordeon), largeur constante peu importe le nombre total
        de serveurs.
      Chaque onglet/pastille est un simple Button (coherent avec le reste du fichier qui
      manipule les proprietes des controles directement plutot que via des styles/triggers XAML,
      pas de TabControl/RadioButton WPF). Appelee au demarrage et apres ajout/suppression/
      fermeture d'un profil.
    #>
    $registry = Get-GdSServersRegistry
    # Un profil "ferme" (Closed=true, voir Set-GdSProfileClosed) n'apparait plus ici du tout -
    # invisible/introuvable dans la GUI (ni dans sa pastille de jeu, ni dans les onglets), donc
    # plus demarrable, tant qu'il n'est pas rouvert via le bouton "Recharger profils" du Tableau
    # de bord. Reste intact dans servers.json (config/dossier/taches planifiees), rien n'est
    # supprime.
    $groupOrder = New-Object System.Collections.Generic.List[string]
    $groupNames = @{}
    foreach ($s in ($registry.Servers | Where-Object { -not $_.Closed })) {
        $g = if ($s.PSObject.Properties['Game'] -and $s.Game) { $s.Game } else { 'Palworld' }
        if (-not $groupNames.ContainsKey($g)) { $groupNames[$g] = New-Object System.Collections.Generic.List[string]; $groupOrder.Add($g) }
        $groupNames[$g].Add($s.Name)
    }
    $script:GameGroupNames = $groupNames

    if ($groupOrder.Count -eq 0) {
        $script:ExpandedGame = $null
    } elseif (-not $script:ExpandedGame -or -not $groupOrder.Contains($script:ExpandedGame)) {
        # Par defaut, deploie le groupe du serveur actif - retombe sur le 1er groupe si le
        # serveur actif est introuvable/ferme. Ne change PAS un choix deja fait par l'utilisateur
        # (parcourir un autre groupe que celui de l'actif reste possible sans se faire recoller
        # dessus a chaque reconstruction).
        $activeGame = try { Get-GdSActiveGameName } catch { $null }
        $script:ExpandedGame = if ($activeGame -and $groupOrder.Contains($activeGame)) { $activeGame } else { $groupOrder[0] }
    }

    # --- Rangee 1 : une pastille par jeu ---
    $GameGroupsPanel.Children.Clear()
    $script:GameGroupDots = @{}
    $expandedBrush  = (New-Object System.Windows.Media.BrushConverter).ConvertFromString((Get-GdSThemeColor '#2f6f42' -Role Background))
    $collapsedBrush = (New-Object System.Windows.Media.BrushConverter).ConvertFromString((Get-GdSThemeColor '#1c2620' -Role Background))

    $newServerFromTabs = {
        param([string]$FixedGame)

        $result = if ($FixedGame) { Show-NewServerDialog -Game $FixedGame } else { Show-NewServerDialog }
        if ($result.Reopen) {
            Invoke-Safe {
                $reopenName = Show-ReopenProfileDialog -Game $FixedGame
                if ($reopenName) { Open-GdSClosedProfile -Name $reopenName }
            } 'Reprise du profil'
            return
        }
        if (-not $result.Created) { return }
        Invoke-Safe { Start-GdSNewServerInstall -Name $result.Name } 'Nouveau serveur'
    }

    foreach ($gameName in $groupOrder) {
        $names = $groupNames[$gameName]

        $groupDot = New-Object System.Windows.Shapes.Ellipse
        $groupDot.Width = 9; $groupDot.Height = 9
        Set-GdSStatusDotState -Dot $groupDot -State (Get-GdSAggregateReadyState -ServerNames $names)
        $groupDot.VerticalAlignment = 'Center'
        $groupDot.Margin = '0,0,6,0'

        $groupLabel = New-Object System.Windows.Controls.TextBlock
        $groupLabel.Text = "$(Get-GdSGameDisplayName -Game $gameName) ($($names.Count))"
        $groupLabel.Foreground = (Get-GdSThemeColor '#f4fff2' -Role Foreground)
        $groupLabel.FontSize = 14
        $groupLabel.FontWeight = 'SemiBold'
        $groupLabel.VerticalAlignment = 'Center'

        $groupContent = New-Object System.Windows.Controls.StackPanel
        $groupContent.Orientation = 'Horizontal'
        # Icone par jeu (assets\icon-<jeu>.png, voir Get-GdSGameIconPath) - purement cosmetique,
        # silencieusement absente si le fichier ne s'y trouve pas plutot que de faire planter la
        # bande d'onglets (icone facultative, jamais critique au fonctionnement).
        $iconPath = Get-GdSGameIconPath -Game $gameName
        if ($iconPath) {
            $groupIcon = New-Object System.Windows.Controls.Image
            $groupIcon.Width = 18; $groupIcon.Height = 18
            $groupIcon.Margin = '0,0,6,0'
            $groupIcon.Source = New-Object System.Windows.Media.Imaging.BitmapImage (New-Object System.Uri($iconPath, [System.UriKind]::Absolute))
            [void]$groupContent.Children.Add($groupIcon)
        }
        [void]$groupContent.Children.Add($groupDot)
        [void]$groupContent.Children.Add($groupLabel)

        $groupBtn = New-Object System.Windows.Controls.Button
        $groupBtn.Content = $groupContent
        $groupBtn.Padding = '10,6'
        $groupBtn.MinWidth = 136
        $groupBtn.Margin = '0,0,8,6'
        $groupBtn.BorderThickness = 1
        $groupBtn.BorderBrush = (Get-GdSThemeColor '#4a5a4d' -Role Background)
        $groupBtn.Background = if ($gameName -eq $script:ExpandedGame) { $expandedBrush } else { $collapsedBrush }
        $groupBtn.Foreground = (Get-GdSThemeColor '#f4fff2' -Role Foreground)
        $groupBtn.ToolTip = "$(Get-GdSGameDisplayName -Game $gameName) : $($names.Count) serveur(s)"
        $groupBtn.Add_Click({ Invoke-Safe { Expand-GdSGameGroup -Game $gameName } 'Changement de groupe' }.GetNewClosure())

        $script:GameGroupDots[$gameName] = $groupDot
        [void]$GameGroupsPanel.Children.Add($groupBtn)
    }

    $addGameBtn = New-Object System.Windows.Controls.Button
    $addGameBtn.Content = '+'
    $addGameBtn.Padding = '10,6'
    $addGameBtn.Margin = '0,0,6,0'
    $addGameBtn.FontWeight = 'Bold'
    $addGameBtn.BorderThickness = 0
    $addGameBtn.Background = (Get-GdSThemeColor '#1c2620' -Role Background)
    $addGameBtn.Foreground = (Get-GdSThemeColor 'White' -Role Foreground)
    $addGameBtn.ToolTip = (Get-GdST 'Nouvelle categorie / nouveau serveur')
    $addGameBtn.Add_Click({ Invoke-Safe { & $newServerFromTabs $null } 'Nouvelle categorie' }.GetNewClosure())
    [void]$GameGroupsPanel.Children.Add($addGameBtn)

    # --- Rangee 2 : les onglets serveur du seul groupe deploye ---
    $ServerTabsPanel.Children.Clear()
    $script:ServerTabButtons = @{}
    $script:ServerTabDots = @{}

    $expandedNames = if ($script:ExpandedGame -and $groupNames.ContainsKey($script:ExpandedGame)) { $groupNames[$script:ExpandedGame] } else { @() }
    foreach ($serverName in $expandedNames) {
        $dot = New-Object System.Windows.Shapes.Ellipse
        $dot.Width = 9; $dot.Height = 9
        $dot.Fill = 'Gray'
        $dot.VerticalAlignment = 'Center'
        $dot.Margin = '0,0,6,0'

        $label = New-Object System.Windows.Controls.TextBlock
        $label.Text = $serverName
        $label.Foreground = (Get-GdSThemeColor 'White' -Role Foreground)
        $label.VerticalAlignment = 'Center'

        # Bouton "x" imbrique dans le contenu de l'onglet - un clic dessus ne remonte pas
        # declencher le Click de $tabBtn (comportement standard WPF pour un bouton imbrique dans
        # un autre), donc fermer un onglet ne bascule jamais accidentellement le serveur actif
        # dessus avant de le fermer.
        $closeBtn = New-Object System.Windows.Controls.Button
        $closeBtn.Content = 'x'
        $closeBtn.Padding = '4,0'
        $closeBtn.Margin = '8,0,0,0'
        $closeBtn.BorderThickness = 0
        $closeBtn.Background = 'Transparent'
        $closeBtn.Foreground = (Get-GdSThemeColor '#9db3a4' -Role Foreground)
        $closeBtn.ToolTip = (Get-GdST 'Fermer ce profil (le masquer des onglets)')
        $closeBtn.Add_Click({ Invoke-Safe { Close-GdSProfile -Name $serverName } 'Fermeture du profil' }.GetNewClosure())

        $content = New-Object System.Windows.Controls.StackPanel
        $content.Orientation = 'Horizontal'
        [void]$content.Children.Add($dot)
        [void]$content.Children.Add($label)
        [void]$content.Children.Add($closeBtn)

        $tabBtn = New-Object System.Windows.Controls.Button
        $tabBtn.Content = $content
        $tabBtn.Padding = '10,6'
        $tabBtn.Margin = '0,0,4,0'
        $tabBtn.BorderThickness = 0
        $tabBtn.Background = (Get-GdSThemeColor '#1c2620' -Role Background)

        $script:ServerTabButtons[$serverName] = $tabBtn
        $script:ServerTabDots[$serverName] = $dot

        $tabBtn.Add_Click({ Switch-PalActiveServerFromTab -Name $serverName }.GetNewClosure())
        [void]$ServerTabsPanel.Children.Add($tabBtn)
    }

    if ($script:ExpandedGame) {
        $addBtn = New-Object System.Windows.Controls.Button
        $addBtn.Content = '+'
        $addBtn.Padding = '10,6'
        $addBtn.FontWeight = 'Bold'
        $addBtn.Background = (Get-GdSThemeColor '#1c2620' -Role Background)
        $addBtn.Foreground = (Get-GdSThemeColor 'White' -Role Foreground)
        $addBtn.ToolTip = (Get-GdST "Nouveau serveur $(Get-GdSGameDisplayName -Game $script:ExpandedGame)")
        $addBtn.Add_Click({ Invoke-Safe { & $newServerFromTabs $script:ExpandedGame } 'Nouveau serveur' }.GetNewClosure())
        [void]$ServerTabsPanel.Children.Add($addBtn)
    }

    Update-ServerTabsStatus
}

function Close-GdSProfile {
    <# Ferme un profil (Closed=true, voir Set-GdSProfileClosed) - appele par le "x" de chaque
       onglet dans Build-ServerTabs. Bascule le serveur actif vers un autre profil ouvert
       UNIQUEMENT si c'est le profil actif qu'on ferme (fermer un onglet en arriere-plan ne
       touche pas au serveur actif). Refuse si c'est le dernier profil ouvert. #>
    param([Parameter(Mandatory)][string]$Name)
    $registry = Get-GdSServersRegistry
    $openOthers = @($registry.Servers | Where-Object { $_.Name -ne $Name -and -not $_.Closed })
    if ($openOthers.Count -eq 0) {
        Show-Info "Impossible de fermer '$Name' : il faut garder au moins un profil ouvert. Ouvre ou cree un autre profil d'abord."
        return
    }
    if (-not (Show-Confirm "Fermer le profil '$Name' ?`n`nIl disparaitra de la bande d'onglets et ne pourra plus etre demarre depuis GDS Jeux tant qu'il n'est pas rouvert (bouton 'Recharger profils'). Rien n'est supprime : config, dossier et taches planifiees restent intacts.")) { return }

    Set-GdSProfileClosed -Name $Name -Closed $true
    if ((Get-GdSActiveServerName) -eq $Name) {
        $fallback = $openOthers | Where-Object { $_.IsDefault } | Select-Object -First 1
        if (-not $fallback) { $fallback = $openOthers[0] }
        Set-GdSActiveServer -Name $fallback.Name
        Refresh-AllServerUI
    }
    Build-ServerTabs
    Set-GlobalStatus "Profil '$Name' ferme."
}

function Get-GdSClosedProfiles {
    <# Profils fermes (Closed=true) du registre, filtres sur un jeu si -Game est donne
       (un profil sans champ Game est un Palworld, meme convention que Build-ServerTabs). #>
    param([string]$Game)
    # Pas de virgule unaire ici : les appelants enveloppent deja dans @(...) (sinon double tableau).
    $registry = Get-GdSServersRegistry
    @($registry.Servers | Where-Object {
        $_.Closed -and (-not $Game -or $(if ($_.PSObject.Properties['Game'] -and $_.Game) { $_.Game } else { 'Palworld' }) -eq $Game)
    })
}

function Show-ReopenProfileDialog {
    <# Liste les profils fermes (Closed=true dans servers.json, invisibles dans la bande
       d'onglets - voir Build-ServerTabs) et permet d'en choisir un a rouvrir. Seule facon de
       retrouver un profil ferme depuis la GUI. Retourne le nom choisi, ou $null si annule/aucun
       profil ferme. #>
    param([string]$Game)
    $closed = @(Get-GdSClosedProfiles -Game $Game)
    if ($closed.Count -eq 0) {
        Show-Info "Aucun profil ferme pour le moment."
        return $null
    }

    [xml]$dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Recharger un profil" Height="280" Width="380"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#10140f" FontSize="13">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Text="Profils fermes :" Foreground="#eef2ee" Margin="0,0,0,8"/>
        <ListBox Grid.Row="1" Name="ClosedProfilesList" Background="#1c2620" Foreground="#eef2ee"/>
        <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button Name="BtnCancelReopen" Content="Fermer" Padding="10,6" Margin="0,0,10,0"/>
            <Button Name="BtnReopenSelected" Content="Recharger" Padding="10,6"/>
        </StackPanel>
    </Grid>
</Window>
'@
    Invoke-GdSLocalizeXaml -Xaml $dlgXaml
    Invoke-GdSThemeXaml -Xaml $dlgXaml
    $dlgReader = New-Object System.Xml.XmlNodeReader $dlgXaml
    $dlg = [Windows.Markup.XamlReader]::Load($dlgReader)
    $dlg.Owner = $window

    $list = $dlg.FindName('ClosedProfilesList')
    foreach ($s in $closed) { [void]$list.Items.Add($s.Name) }
    $list.SelectedIndex = 0
    $btnCancel = $dlg.FindName('BtnCancelReopen')
    $btnReopen = $dlg.FindName('BtnReopenSelected')

    $script:ReopenSelectedName = $null
    $btnCancel.Add_Click({ $dlg.DialogResult = $false; $dlg.Close() })
    $btnReopen.Add_Click({
        if (-not $list.SelectedItem) { return }
        $script:ReopenSelectedName = [string]$list.SelectedItem
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    $result = $dlg.ShowDialog()
    if ($result -eq $true) { return $script:ReopenSelectedName }
    return $null
}

function Start-GdSNewServerInstall {
    <# Suite commune a la creation d'un serveur (bouton "+" et premier lancement d'une installation
       neuve) : le rend actif, reconstruit les onglets puis lance son installation SteamCMD. #>
    param([Parameter(Mandatory)][string]$Name)
    Set-GdSActiveServer -Name $Name
    # Deploie le groupe du jeu nouvellement cree AVANT de reconstruire les onglets,
    # sinon le nouvel onglet pourrait rester cache derriere un autre groupe deja deploye.
    $script:ExpandedGame = Get-GdSActiveGameName
    Build-ServerTabs
    Refresh-AllServerUI

    # Le profil doit s'installer tout seul via SteamCMD des sa creation, sans etape
    # manuelle supplementaire. SteamCmdPath est propre a la machine (pas au jeu) : on
    # prefere l'heriter d'un profil du MEME jeu, puis de n'importe quel profil connu si
    # c'est la premiere installation d'une nouvelle categorie (ex. FS25).
    $game = Get-GdSActiveGameName
    $cfg = Get-GdSConfig
    if (-not $cfg.SteamCmdPath -or -not (Test-Path -LiteralPath $cfg.SteamCmdPath)) {
        $registry = Get-GdSServersRegistry
        $inheritedPath = $null
        foreach ($preferSameGame in @($true, $false)) {
            foreach ($entry in $registry.Servers) {
                if ($entry.Name -eq $Name) { continue }
                $entryGame = if ($entry.PSObject.Properties['Game'] -and $entry.Game) { $entry.Game } else { 'Palworld' }
                if ($preferSameGame -and $entryGame -ne $game) { continue }
                $siblingConfigPath = if ([System.IO.Path]::IsPathRooted($entry.ConfigPath)) { $entry.ConfigPath } else { Join-Path $PSScriptRoot $entry.ConfigPath }
                if (-not (Test-Path -LiteralPath $siblingConfigPath)) { continue }
                $siblingCfg = Get-Content -LiteralPath $siblingConfigPath -Raw | ConvertFrom-Json
                if ($siblingCfg.SteamCmdPath -and (Test-Path -LiteralPath $siblingCfg.SteamCmdPath)) {
                    $inheritedPath = $siblingCfg.SteamCmdPath
                    break
                }
            }
            if ($inheritedPath) { break }
        }
        if ($inheritedPath) {
            $cfg.SteamCmdPath = $inheritedPath
            Save-GdSConfig -Config $cfg
            $SteamCmdPathText.Text = $inheritedPath
        }
    }

    if ($cfg.SteamCmdPath -and (Test-Path -LiteralPath $cfg.SteamCmdPath)) {
        $script:UpdateProcess = Start-GdSServerUpdate
        $BtnUpdateServer.IsEnabled = $false
        if ($game -eq 'FarmingSimulator25') {
            $UpdateStatusText.Text = (Get-GdST 'Installation FS25 en cours (SteamCMD - connexion Steam possible)...')
            Set-GlobalStatus "Serveur '$($Name)' cree - SteamCMD peut demander le mot de passe/Steam Guard dans sa propre fenetre."
        } else {
            $UpdateStatusText.Text = (Get-GdST 'Installation en cours (SteamCMD)...')
            Set-GlobalStatus "Serveur '$($Name)' cree - installation SteamCMD de $game en cours (progression sous le bouton Mettre a jour du Tableau de bord)."
        }
    } else {
        Set-GlobalStatus "Serveur '$($Name)' cree, mais aucun steamcmd.exe connu pour $game - renseigne-le dans l'onglet Parametres puis clique Mettre a jour (Tableau de bord)."
    }
}

function Show-NewServerDialog {
    <# Fenetre modale de creation : jeu + nom + dossier d'installation, avec les options minimales
       seulement quand un jeu en a besoin avant son installation (FS25 : profil, compte Steam,
       port web, slot). La liste de jeux vient de Get-GdSKnownGameNames pour rester alignee avec
       les adaptateurs installables (ConanExiles inclus).

       -Game reste supporte pour les appels internes futurs qui veulent figer le choix, mais le
       bouton "+" principal laisse volontairement choisir le jeu. #>
    param([string]$Game)

    [xml]$dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Nouveau serveur" Height="540" Width="560"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#10140f" FontSize="13">
    <Window.Resources>
        <!-- Meme langage visuel que la fenetre principale - une fenetre modale chargee separement
             (XamlReader.Load sur sa propre racine <Window>) n'herite d'AUCUN style de $window,
             meme avec Owner defini (ownership = position/modalite, pas de partage de ressources). -->
        <Style TargetType="TextBlock">
            <Setter Property="Foreground" Value="#eef2ee"/>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="4"/>
            <Setter Property="CaretBrush" Value="#7ed957"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8">
                            <ScrollViewer x:Name="PART_ContentHost" Margin="6,2"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBox">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#33413a"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="8,5"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="28"/>
                            </Grid.ColumnDefinitions>
                            <Border Name="MainBorder" Grid.ColumnSpan="2" Background="{TemplateBinding Background}"
                                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                                    CornerRadius="8"/>
                            <ContentPresenter Name="ContentSite" Grid.Column="0" IsHitTestVisible="False"
                                               Margin="{TemplateBinding Padding}" VerticalAlignment="Center" HorizontalAlignment="Left"
                                               Content="{TemplateBinding SelectionBoxItem}"
                                               ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                               ContentTemplateSelector="{TemplateBinding ItemTemplateSelector}"/>
                            <ToggleButton Name="ToggleBtn" Grid.Column="1" Focusable="False" ClickMode="Press"
                                          Background="Transparent" BorderThickness="0"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="{TemplateBinding Background}"/>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <TextBlock Grid.Column="1" Text="&#9662;" Foreground="#7ed957" FontSize="11"
                                       HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                            <Popup Name="PART_Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                                   AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                                <Border Background="#1c2420" BorderBrush="#33413a" BorderThickness="1" CornerRadius="8"
                                        MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}"
                                        MaxHeight="240" Margin="0,2,0,0">
                                    <ScrollViewer Margin="3" SnapsToDevicePixels="True">
                                        <ItemsPresenter/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="MainBorder" Property="BorderBrush" Value="#5a6b5c"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="MainBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBoxItem">
            <Setter Property="Background" Value="#1c2420"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBoxItem">
                        <Border Name="ItemBorder" Background="{TemplateBinding Background}" CornerRadius="6" Margin="2,1">
                            <ContentPresenter Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ItemBorder" Property="Background" Value="#2f6f42"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="ItemBorder" Property="Background" Value="#243128"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="Button">
            <Setter Property="Background" Value="#1b2118"/>
            <Setter Property="Foreground" Value="#eef2ee"/>
            <Setter Property="BorderBrush" Value="#3d4a3f"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="8">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#243128"/>
                                <Setter TargetName="BtnBorder" Property="BorderBrush" Value="#5a6b5c"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="PrimaryButtonStyle" TargetType="Button">
            <Setter Property="Background" Value="#7ed957"/>
            <Setter Property="Foreground" Value="#12180f"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Name="BtnBorder" Background="{TemplateBinding Background}" CornerRadius="8">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                               Margin="{TemplateBinding Padding}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="BtnBorder" Property="Background" Value="#5cb33a"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Name="NewServerGameLabel" Text="Jeu :" Foreground="#eef2ee" Margin="0,0,0,4"/>
        <ComboBox Grid.Row="1" Name="NewServerGameCombo" Margin="0,0,0,12" SelectedIndex="0"/>
        <TextBlock Grid.Row="1" Name="NewServerGameFixedText" Foreground="#7ed957" FontWeight="Bold" Margin="0,0,0,12" Visibility="Collapsed"/>
        <TextBlock Grid.Row="2" Text="Nom du serveur (lettres/chiffres/tirets, sans espace) :" Foreground="#eef2ee" Margin="0,0,0,4"/>
        <TextBox Grid.Row="3" Name="NewServerNameText" Margin="0,0,0,12"/>
        <TextBlock Grid.Row="4" Text="Dossier d'installation du serveur (existant ou nouveau) :" Foreground="#eef2ee" Margin="0,0,0,4"/>
        <DockPanel Grid.Row="5" LastChildFill="True">
            <Button Name="BtnBrowseDir" Content="Parcourir..." DockPanel.Dock="Right" Padding="8,4" Margin="8,0,0,0"/>
            <TextBox Name="NewServerDirText"/>
        </DockPanel>
        <StackPanel Grid.Row="6" Name="NewServerFsOptionsPanel" Visibility="Collapsed" Margin="0,4,0,0">
            <TextBlock Text="Options Farming Simulator 25" FontWeight="Bold" Foreground="#7ed957" Margin="0,0,0,8"/>
            <TextBlock Text="Dossier profil FS25 (config, sauvegardes, mods) :" Foreground="#eef2ee" Margin="0,0,0,4"/>
            <DockPanel LastChildFill="True" Margin="0,0,0,10">
                <Button Name="BtnBrowseFsProfileDir" Content="Parcourir..." DockPanel.Dock="Right" Padding="8,4" Margin="8,0,0,0"/>
                <TextBox Name="NewServerFsProfileDirText"/>
            </DockPanel>
            <TextBlock Text="Compte Steam de la licence serveur (jamais le mot de passe) :" Foreground="#eef2ee" Margin="0,0,0,4"/>
            <TextBox Name="NewServerFsSteamUserText" Margin="0,0,0,10"/>
            <UniformGrid Columns="2" Margin="0,0,0,10">
                <StackPanel Margin="0,0,8,0">
                    <TextBlock Text="Carte (MapUS / MapEU / MapAS ou mod)" Margin="0,0,0,4"/>
                    <TextBox Name="NewServerFsMapText" Text="MapUS"/>
                </StackPanel>
                <StackPanel Margin="8,0,0,0">
                    <TextBlock Text="Slot sauvegarde (1-20)" Margin="0,0,0,4"/>
                    <TextBox Name="NewServerFsSaveSlotText" Text="1"/>
                </StackPanel>
                <StackPanel Margin="0,8,8,0">
                    <TextBlock Text="Port jeu" Margin="0,0,0,4"/>
                    <TextBox Name="NewServerFsPortText" Text="10823"/>
                </StackPanel>
                <StackPanel Margin="8,8,0,0">
                    <TextBlock Text="Port panneau web" Margin="0,0,0,4"/>
                    <TextBox Name="NewServerFsWebPortText" Text="8080"/>
                </StackPanel>
                <StackPanel Margin="0,8,8,0">
                    <TextBlock Text="Joueurs max" Margin="0,0,0,4"/>
                    <TextBox Name="NewServerFsMaxPlayersText" Text="8"/>
                </StackPanel>
            </UniformGrid>
            <TextBlock Text="Au premier lancement SteamCMD peut demander le mot de passe/Steam Guard dans sa propre fenetre. GDS Jeux ne le stocke pas." Foreground="#9db3a4" TextWrapping="Wrap"/>
        </StackPanel>
        <DockPanel Grid.Row="7" LastChildFill="False" Margin="0,20,0,0">
            <Button Name="BtnReopenClosedProfile" Content="Reprendre un profil ferme..." Padding="10,6" DockPanel.Dock="Left"
                    ToolTip="Rouvrir un profil ferme (rien n'a ete supprime) au lieu d'en creer un nouveau"/>
            <Button Name="BtnCreateNewServer" Content="Creer et installer" Padding="10,6" DockPanel.Dock="Right" Style="{StaticResource PrimaryButtonStyle}"/>
            <Button Name="BtnCancelNewServer" Content="Annuler" Padding="10,6" Margin="0,0,10,0" DockPanel.Dock="Right"/>
        </DockPanel>
    </Grid>
</Window>
'@
    Invoke-GdSLocalizeXaml -Xaml $dlgXaml
    Invoke-GdSThemeXaml -Xaml $dlgXaml
    $dlgReader = New-Object System.Xml.XmlNodeReader $dlgXaml
    $dlg = [Windows.Markup.XamlReader]::Load($dlgReader)
    # Au premier lancement, la fenetre principale n'est pas encore affichee : WPF refuse alors
    # de la donner comme proprietaire. La fenetre de creation est simplement centree a l'ecran.
    try { $dlg.Owner = $window } catch { $dlg.WindowStartupLocation = 'CenterScreen' }

    $gameLabel = $dlg.FindName('NewServerGameLabel')
    $gameCombo = $dlg.FindName('NewServerGameCombo')
    $gameFixedText = $dlg.FindName('NewServerGameFixedText')
    $nameBox = $dlg.FindName('NewServerNameText')
    $dirBox = $dlg.FindName('NewServerDirText')
    $fsPanel = $dlg.FindName('NewServerFsOptionsPanel')
    $fsProfileDirBox = $dlg.FindName('NewServerFsProfileDirText')
    $fsSteamUserBox = $dlg.FindName('NewServerFsSteamUserText')
    $fsMapBox = $dlg.FindName('NewServerFsMapText')
    $fsSaveSlotBox = $dlg.FindName('NewServerFsSaveSlotText')
    $fsPortBox = $dlg.FindName('NewServerFsPortText')
    $fsWebPortBox = $dlg.FindName('NewServerFsWebPortText')
    $fsMaxPlayersBox = $dlg.FindName('NewServerFsMaxPlayersText')
    $btnBrowse = $dlg.FindName('BtnBrowseDir')
    $btnBrowseFsProfile = $dlg.FindName('BtnBrowseFsProfileDir')
    $btnCancel = $dlg.FindName('BtnCancelNewServer')
    $btnCreate = $dlg.FindName('BtnCreateNewServer')
    $btnReopenClosed = $dlg.FindName('BtnReopenClosedProfile')

    # "Reprendre un profil ferme" : visible seulement s'il en existe (du meme jeu si -Game est
    # fige). Ferme cette fenetre avec Reopen=true ; l'appelant ouvre alors la liste des profils fermes.
    $script:NewServerReopenRequested = $false
    if (@(Get-GdSClosedProfiles -Game $Game).Count -eq 0) { $btnReopenClosed.Visibility = 'Collapsed' }
    $btnReopenClosed.Add_Click({
        $script:NewServerReopenRequested = $true
        $dlg.DialogResult = $false
        $dlg.Close()
    })

    $gameNames = @{}
    $gameCombo.Items.Clear()
    foreach ($knownGame in @(Get-GdSKnownGameNames)) {
        $displayName = Get-GdSGameDisplayName -Game $knownGame
        $gameNames[$knownGame] = $displayName

        $item = New-Object System.Windows.Controls.ComboBoxItem
        $item.Content = $displayName
        $item.Tag = $knownGame
        [void]$gameCombo.Items.Add($item)
    }
    if ($gameCombo.Items.Count -gt 0) { $gameCombo.SelectedIndex = 0 }

    function Get-SelectedNewServerGame {
        if ($Game) { return $Game }
        return $gameCombo.SelectedItem.Tag
    }
    function Update-NewServerGameOptions {
        $selectedGame = Get-SelectedNewServerGame
        $fsPanel.Visibility = if ($selectedGame -eq 'FarmingSimulator25') { 'Visible' } else { 'Collapsed' }
    }
    if ($Game) {
        $gameCombo.Visibility = 'Collapsed'
        $gameLabel.Text = (Get-GdST 'Jeu :')
        $gameFixedText.Text = if ($gameNames.ContainsKey($Game)) { $gameNames[$Game] } else { $Game }
        $gameFixedText.Visibility = 'Visible'
    }
    $gameCombo.Add_SelectionChanged({ Update-NewServerGameOptions })
    Update-NewServerGameOptions

    $btnBrowse.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $dirBox.Text = $fbd.SelectedPath
            if ((Get-SelectedNewServerGame) -eq 'FarmingSimulator25' -and -not $fsProfileDirBox.Text.Trim()) {
                $fsProfileDirBox.Text = Join-Path (Split-Path -Parent $fbd.SelectedPath) "$($nameBox.Text.Trim())-profile"
            }
        }
    })
    $btnBrowseFsProfile.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $fsProfileDirBox.Text = $fbd.SelectedPath
        }
    })
    $btnCancel.Add_Click({ $dlg.DialogResult = $false; $dlg.Close() })
    $btnCreate.Add_Click({
        Invoke-Safe {
            $selectedGame = Get-SelectedNewServerGame
            $name = $nameBox.Text.Trim()
            $dir = $dirBox.Text.Trim()
            if (-not $name) { throw "Entre un nom de serveur." }
            if (-not $dir) { throw "Choisis un dossier d'installation." }
            $fieldValues = @{}
            if ($selectedGame -eq 'FarmingSimulator25') {
                if (-not $fsProfileDirBox.Text.Trim()) { throw "Choisis un dossier profil FS25." }
                if (-not $fsSteamUserBox.Text.Trim()) { throw "Entre le nom du compte Steam qui possede la licence serveur FS25." }
                $slot = 1
                if (-not [int]::TryParse($fsSaveSlotBox.Text, [ref]$slot) -or $slot -lt 1 -or $slot -gt 20) { throw "Slot sauvegarde FS25 invalide (1-20)." }
                $port = 10823
                if (-not [int]::TryParse($fsPortBox.Text, [ref]$port) -or $port -lt 1 -or $port -gt 65535) { throw "Port jeu FS25 invalide." }
                $webPort = 8080
                if (-not [int]::TryParse($fsWebPortBox.Text, [ref]$webPort) -or $webPort -lt 1 -or $webPort -gt 65535) { throw "Port panneau web FS25 invalide." }
                $maxPlayers = 8
                if (-not [int]::TryParse($fsMaxPlayersBox.Text, [ref]$maxPlayers) -or $maxPlayers -lt 1 -or $maxPlayers -gt 32) { throw "Joueurs max FS25 invalide." }
                $map = $fsMapBox.Text.Trim()
                if (-not $map -or $map -notmatch '^[A-Za-z0-9_]+$') { throw "Nom de carte FS25 invalide. Utilise lettres/chiffres/underscore seulement." }
                $fieldValues = @{
                    ProfileDir    = $fsProfileDirBox.Text.Trim()
                    SteamUsername = $fsSteamUserBox.Text.Trim()
                    ServerName    = $name
                    MapID         = $map
                    SavegameIndex = $slot
                    Port          = $port
                    WebPort       = $webPort
                    MaxPlayers    = $maxPlayers
                }
            }
            New-GdSServerProfile -Name $name -ServerDir $dir -Game $selectedGame -FieldValues $fieldValues | Out-Null
            $dlg.DialogResult = $true
            $dlg.Close()
        } 'Creation du serveur'
    })

    $result = $dlg.ShowDialog()
    [PSCustomObject]@{ Created = ($result -eq $true); Name = $nameBox.Text.Trim(); Reopen = [bool]$script:NewServerReopenRequested }
}

function Open-GdSClosedProfile {
    <# Rouvre un profil ferme et le rend actif - partage par "Recharger profils" (Tableau de bord)
       et "Reprendre un profil ferme..." (fenetre Nouveau serveur). #>
    param([Parameter(Mandatory)][string]$Name)
    Set-GdSProfileClosed -Name $Name -Closed $false
    Set-GdSActiveServer -Name $Name
    $script:ExpandedGame = Get-GdSActiveGameName
    Build-ServerTabs
    Refresh-AllServerUI
    Set-GlobalStatus "Profil '$Name' recharge et actif."
}

$BtnReloadProfile.Add_Click({
    Invoke-Safe {
        $name = Show-ReopenProfileDialog
        if (-not $name) { return }
        Open-GdSClosedProfile -Name $name
    } 'Rechargement du profil'
})

$script:DeleteProfileJob = $null
$script:DeleteProfileName = $null
$BtnDeleteProfile.Add_Click({
    Invoke-Safe {
        $activeName = Get-GdSActiveServerName
        $registry = Get-GdSServersRegistry
        $activeEntry = $registry.Servers | Where-Object { $_.Name -eq $activeName } | Select-Object -First 1
        if ($activeEntry.IsDefault) { throw "Le serveur par defaut ('$activeName') ne peut pas etre supprime." }

        # Bascule vers un AUTRE serveur enregistre avant de supprimer celui-ci (obligatoire,
        # Remove-GdSServerProfileAndArchive refuse de retirer le serveur actif) - vers le serveur
        # par defaut s'il y en a un, sinon n'importe quel autre profil restant. Ne suppose plus un
        # nom fixe 'Principal' : un environnement de test peut ne pas en avoir (cause exacte d'un
        # echec ici auparavant : "Serveur 'Principal' introuvable dans servers.json").
        $fallback = $registry.Servers | Where-Object { $_.Name -ne $activeName -and $_.IsDefault } | Select-Object -First 1
        if (-not $fallback) { $fallback = $registry.Servers | Where-Object { $_.Name -ne $activeName } | Select-Object -First 1 }
        if (-not $fallback) { throw "Aucun autre serveur enregistre vers lequel basculer avant la suppression." }

        $confirmMsg = "Ceci va DEFINITIVEMENT :`n`n" +
            "- Arreter et desinstaller le service Windows et toutes les taches planifiees de '$activeName'`n" +
            "- Compresser (7z) tout le dossier d'installation de '$activeName' dans servers_archive`n" +
            "- Supprimer le dossier original UNE FOIS l'archive verifiee`n" +
            "- Retirer '$activeName' de la liste des serveurs`n`n" +
            "Cette action n'est pas facilement reversible et peut prendre plusieurs minutes (compression) - la fenetre reste utilisable pendant ce temps. Continuer ?"
        if (-not (Show-Confirm $confirmMsg)) { return }

        Set-GdSActiveServer -Name $fallback.Name
        $script:ExpandedGame = Get-GdSActiveGameName
        Build-ServerTabs
        Refresh-AllServerUI

        # Compression potentiellement longue (dossier de plusieurs Go) - en Job PowerShell
        # arriere-plan (meme pattern deja utilise pour la mise a jour AsaApi, voir
        # $script:AsaApiUpdateJob plus bas) pour ne jamais geler l'interface WPF (un seul thread).
        # Corrige un gel signale par l'utilisateur (2026-08-29) : Remove-GdSServerProfileAndArchive
        # tournait avant directement, de facon synchrone, dans ce gestionnaire de clic.
        $script:DeleteProfileName = $activeName
        $ServerTabsPanel.IsEnabled = $false
        $BtnDeleteProfile.IsEnabled = $false
        $DeleteProfileProgressPanel.Visibility = 'Visible'
        $DeleteProfileProgressBar.Value = 0
        $DeleteProfileProgressText.Text = (Get-GdST "Suppression de '$activeName' : demarrage...")
        $modulePath = Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1'
        $script:DeleteProfileJob = Start-Job -ScriptBlock {
            param($ModulePath, $Name)
            Import-Module $ModulePath -Force -DisableNameChecking
            Remove-GdSServerProfileAndArchive -Name $Name
        } -ArgumentList $modulePath, $activeName
        Set-GlobalStatus "Suppression de '$activeName' lancee en arriere-plan..."
    } 'Suppression du serveur'
})

# ===========================================================================
# Version publique : mise a jour de GDS Jeux lui-meme (bouton dans Parametres)
# ===========================================================================

function Restart-GdSApplication {
    <# Relance GDS Jeux (lanceur silencieux) quelques secondes apres sa fermeture, puis ferme
       vraiment cette fenetre. Les serveurs de jeu continuent de tourner. #>
    $vbs = Join-Path $PSScriptRoot 'Launch GdS Jeux (silencieux).vbs'
    $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
    Start-Process -FilePath $cmd -ArgumentList ('/c timeout /t 4 /nobreak >nul & start "" wscript.exe "' + $vbs + '"') -WindowStyle Hidden
    $script:AllowRealExit = $true
    $window.Close()
}

$BtnHelpGuide.Add_Click({
    Invoke-Safe {
        $links = Get-GdSHelpLinks -Root $PSScriptRoot
        if (-not $links.GuideFound) { throw "Guide introuvable dans le dossier docs de GDS Jeux." }
        if ($links.GuidePath -like '*.md') { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $links.GuidePath + '"') }
        else { Start-Process -FilePath $links.GuidePath }
    } 'Guide'
})

$BtnHelpContact.Add_Click({
    Invoke-Safe { Start-Process -FilePath (Get-GdSHelpLinks -Root $PSScriptRoot).ContactUrl } 'Nous joindre'
})


# ---------------------------------------------------------------------------------------------
# Demarrage automatique et cluster ARK (version publique). Tout est eteint par defaut.
# ---------------------------------------------------------------------------------------------
$script:LoadingClusterUI = $false
$script:GdSClusterAccountNameUi = 'gdsjeux-cluster'

function Refresh-ClusterAndAutoStartUI {
    $script:LoadingClusterUI = $true
    try {
        $name = Get-GdSActiveServerName
        $cfg = (Get-GdSConfigFor -ServerName $name).Config
        $ChkProfileAutoStart.IsChecked = (Test-GdSProfileAutoStart -Config $cfg)
        $ChkStartWithWindows.IsChecked = (Test-GdSStartWithWindows)
        $isArk = (Get-GdSActiveGameName) -eq 'ArkAscended'
        $ArkClusterSection.Visibility = if ($isArk) { 'Visible' } else { 'Collapsed' }
        if ($isArk) { $ArkClusterStatusText.Text = Get-GdST (Get-GdSArkClusterStatusFor -ServerName $name) }
    } finally { $script:LoadingClusterUI = $false }
}

$ChkProfileAutoStart.Add_Click({
    if ($script:LoadingClusterUI) { return }
    Invoke-Safe {
        Set-GdSProfileAutoStart -ServerName (Get-GdSActiveServerName) -Enabled ([bool]$ChkProfileAutoStart.IsChecked)
        Set-GlobalStatus $(if ($ChkProfileAutoStart.IsChecked) { 'Enregistre : ce serveur demarrera a la prochaine ouverture de GDS Jeux. Rien n est demarre maintenant.' } else { 'Demarrage automatique retire pour ce serveur. Rien n est arrete.' })
    } 'Demarrage automatique'
})

$ChkStartWithWindows.Add_Click({
    if ($script:LoadingClusterUI) { return }
    Invoke-Safe {
        Set-GdSStartWithWindows -Enabled ([bool]$ChkStartWithWindows.IsChecked) | Out-Null
        Set-GlobalStatus $(if ($ChkStartWithWindows.IsChecked) { 'GDS Jeux s ouvrira a l ouverture de la session Windows.' } else { 'GDS Jeux ne s ouvrira plus tout seul.' })
    } 'Ouverture avec Windows'
})

$BtnServiceAccount.Add_Click({
    Invoke-Safe {
        $msg = "Le service Windows de ce serveur va tourner sous ton compte Windows, pour qu'il voie le dossier du cluster d'un autre PC des que l'ordinateur est allume.`n`nWindows va te demander ton mot de passe. GDS Jeux le donne a Windows pour le service et ne le garde pas."
        if (-not (Show-Confirm $msg)) { return }
        $cred = Get-Credential -UserName "$env:USERDOMAIN\$env:USERNAME" -Message (Get-GdST 'Mot de passe de ton compte Windows, pour le service du serveur')
        if (-not $cred) { return }
        Set-GlobalStatus (Set-GdSServiceAccountFor -ServerName (Get-GdSActiveServerName) -Credential $cred)
    } 'Compte du service'
})

function Show-GdSClusterJoinPathsDialog {
    <# Fenetre « Chemin pour rejoindre » : un bouton Copier par chemin reseau, pour le coller dans
       Rejoindre un cluster sur l'autre PC sans rien ecrire a la main (demande du 2026-12-25). #>
    param([Parameter(Mandatory)][string[]]$Paths)
    $dlg = New-Object System.Windows.Window
    $dlg.Title = (Get-GdST 'Cluster ARK - chemin pour rejoindre')
    $dlg.SizeToContent = 'WidthAndHeight'
    $dlg.WindowStartupLocation = 'CenterOwner'
    try { $dlg.Owner = $window } catch {}
    $dlg.ResizeMode = 'NoResize'
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = '14'
    $intro = New-Object System.Windows.Controls.TextBlock
    $intro.Text = (Get-GdST "Clique sur Copier, puis colle le chemin dans Rejoindre un cluster sur l'autre PC.`nMeme reseau : le chemin avec le nom du PC. A travers un VPN (WireGuard) : celui avec l'adresse IP du VPN.")
    $intro.TextWrapping = 'Wrap'
    $intro.MaxWidth = 520
    $intro.Margin = '0,0,0,10'
    [void]$panel.Children.Add($intro)
    $status = New-Object System.Windows.Controls.TextBlock
    foreach ($p in $Paths) {
        $row = New-Object System.Windows.Controls.StackPanel
        $row.Orientation = 'Horizontal'
        $row.Margin = '0,0,0,6'
        $box = New-Object System.Windows.Controls.TextBox
        # La cle (mot de passe du compte reserve) n'est jamais affichee : seulement copiee.
        $cut = $p.IndexOf('#cle=')
        $box.Text = if ($cut -ge 0) { $p.Substring(0, $cut) + (Get-GdST '   (+ cle)') } else { $p }
        $box.IsReadOnly = $true
        $box.Width = 340
        $box.Margin = '0,0,8,0'
        [void]$row.Children.Add($box)
        $btn = New-Object System.Windows.Controls.Button
        $btn.Content = (Get-GdST 'Copier')
        $btn.Padding = '10,2'
        $btn.Tag = $p
        $btn.Add_Click({
            param($src, $evt)
            [System.Windows.Clipboard]::SetText([string]$src.Tag)
            $shown = [string]$src.Tag
            $cut = $shown.IndexOf('#cle=')
            if ($cut -ge 0) { $shown = $shown.Substring(0, $cut) + (Get-GdST ' (avec sa cle)') }
            $status.Text = (Get-GdST "Copie : $shown")
        }.GetNewClosure())
        [void]$row.Children.Add($btn)
        [void]$panel.Children.Add($row)
    }
    $status.Margin = '0,4,0,8'
    [void]$panel.Children.Add($status)
    $close = New-Object System.Windows.Controls.Button
    $close.Content = (Get-GdST 'Fermer')
    $close.Padding = '14,3'
    $close.HorizontalAlignment = 'Right'
    $close.IsCancel = $true
    [void]$panel.Children.Add($close)
    $dlg.Content = $panel
    [void]$dlg.ShowDialog()
}

function Show-GdSActiveClusterJoinPaths {
    <# Pour le profil actif : chemins a copier, ou message clair s'il n'y en a pas encore. #>
    $cfg = (Get-GdSConfigFor -ServerName (Get-GdSActiveServerName)).Config
    $folder = if ($cfg.PSObject.Properties['ClusterDirOverride']) { [string]$cfg.ClusterDirOverride } else { '' }
    if (-not $folder) { throw "Ce serveur n'est relie a aucun cluster. Clique d'abord sur Creer un cluster ou Rejoindre un cluster." }
    $paths = @(Get-GdSArkClusterJoinPaths -Folder $folder)
    if ($paths.Count -eq 0) {
        throw "Le dossier du cluster ($folder) n'est pas encore partage sur le reseau. Clique d'abord sur Partager le dossier (GDS Jeux lance en administrateur)."
    }
    Show-GdSClusterJoinPathsDialog -Paths $paths
}

$BtnArkClusterCreate.Add_Click({
    Invoke-Safe {
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = (Get-GdST 'Dossier du cluster sur CE PC (il sera partage avec les autres GDS Jeux)')
        $fbd.SelectedPath = Join-Path $PSScriptRoot 'cluster-ark'
        if ($fbd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $folder = $fbd.SelectedPath
        $bridge = New-GdSArkCluster -Folder $folder
        Add-GdSArkProfileToCluster -ServerName (Get-GdSActiveServerName) -Folder $folder | Out-Null
        Refresh-ClusterAndAutoStartUI
        Load-ConfigFields
        $script:GdSMsgBox.Show("Cluster cree (ID $($bridge.ClusterId)) et ce serveur y est relie.`n`nPour les autres PC : clique sur Partager le dossier, puis sur Copier le chemin pour rejoindre, et colle-le dans Rejoindre un cluster sur l'autre GDS Jeux.", 'Cluster ARK', 'OK', 'Information') | Out-Null
    } 'Creer un cluster'
})

$BtnArkClusterJoin.Add_Click({
    Invoke-Safe {
        $clip = ''
        try { if ([System.Windows.Clipboard]::ContainsText()) { $clip = [System.Windows.Clipboard]::GetText() } } catch {}
        $default = Get-GdSArkClusterJoinDefault -ClipboardText $clip -ServerName (Get-GdSActiveServerName)
        $path = [Microsoft.VisualBasic.Interaction]::InputBox((Get-GdST "Chemin du dossier du cluster.`n`nSur le premier PC : son dossier local.`nSur un autre PC : colle le chemin copie avec Copier le chemin pour rejoindre (ex. \\192.168.1.20\cluster-ark)."), (Get-GdST 'Rejoindre un cluster ARK'), $default)
        if ([string]::IsNullOrWhiteSpace($path)) { return }
        $bridge = Join-GdSArkClusterFromText -ServerName (Get-GdSActiveServerName) -Text $path.Trim()
        Refresh-ClusterAndAutoStartUI
        Load-ConfigFields
        Set-GlobalStatus "Serveur relie au cluster $($bridge.ClusterId). Redemarre-le pour que ca compte."
    } 'Rejoindre un cluster'
})

$BtnArkClusterShare.Add_Click({
    Invoke-Safe {
        $cfg = (Get-GdSConfigFor -ServerName (Get-GdSActiveServerName)).Config
        $folder = [string]$cfg.ClusterDirOverride
        if (-not $folder -or $folder.StartsWith('\\')) { throw "Partager le dossier se fait sur le premier PC, celui qui a le dossier du cluster." }
        $msg = "Partager le dossier $folder sur le reseau, nomme cluster-ark ?`n`n" +
            "GDS Jeux cree un compte Windows reserve au cluster ($($script:GdSClusterAccountNameUi)) avec un long mot de passe au hasard que personne ne voit ni ne tape. " +
            "Ce compte ne peut ouvrir aucune session (ni a l'ecran, ni en bureau a distance) et touche seulement au dossier du cluster.`n`n" +
            "Il faut GDS Jeux lance en administrateur. Arreter le partage retire tout."
        if (-not (Show-Confirm $msg)) { return }
        $allowed = [Microsoft.VisualBasic.Interaction]::InputBox((Get-GdST "Depuis quelles adresses l'autre PC peut-il joindre le partage ?`n`nAdresse de l'autre PC (ex. 192.168.1.25) ou son reseau (ex. 192.168.1.0/24), reseau local ou VPN, separes par des virgules.`n`nPar defaut : les reseaux prives seulement (jamais Internet)."), (Get-GdST 'Partager le dossier du cluster'), '192.168.0.0/16,10.0.0.0/8,172.16.0.0/12')
        if ([string]::IsNullOrWhiteSpace($allowed)) { return }
        $r = New-GdSArkClusterShareAccess -Folder $folder -AllowedAddresses $allowed.Trim() -ShareName 'cluster-ark'
        Set-GlobalStatus 'Dossier du cluster partage.'
        Show-GdSClusterJoinPathsDialog -Paths @($r.Paths)
    } 'Partager le dossier du cluster'
})

$BtnArkClusterCopyPath.Add_Click({
    Invoke-Safe { Show-GdSActiveClusterJoinPaths } 'Copier le chemin pour rejoindre'
})

$BtnArkClusterUnshare.Add_Click({
    Invoke-Safe {
        $msg = "Arreter le partage du dossier du cluster sur ce PC ?`n`nGDS Jeux retire le partage, le compte reserve au cluster et sa regle de pare-feu. Le dossier et ses fichiers restent. Les autres PC ne pourront plus le joindre."
        if (-not (Show-Confirm $msg)) { return }
        Remove-GdSArkClusterShareAccess
        Set-GlobalStatus 'Partage du cluster arrete : compte reserve, partage et regle retires.'
    } 'Arreter le partage du cluster'
})

$BtnArkClusterLeave.Add_Click({
    Invoke-Safe {
        if (-not (Show-Confirm "Retirer ce serveur du cluster ? Le dossier du cluster et les autres serveurs ne sont pas touches.")) { return }
        $before = [string](Get-GdSConfigFor -ServerName (Get-GdSActiveServerName)).Config.ClusterDirOverride
        Remove-GdSArkProfileFromCluster -ServerName (Get-GdSActiveServerName)
        try { Remove-GdSClusterCredentialIfUnused -Folder $before | Out-Null } catch {}
        Refresh-ClusterAndAutoStartUI
        Load-ConfigFields
        Set-GlobalStatus 'Serveur retire du cluster. Redemarre-le pour que ca compte.'
    } 'Quitter le cluster'
})

# Au lancement de GDS Jeux : demarre les serveurs marques "demarrer quand GDS Jeux s'ouvre".
# Reessaie pendant environ 5 minutes, le temps que le reseau, le VPN et le PC du cluster repondent.
# La liste est relevee UNE fois, ici, a l'ouverture : cocher la case ensuite enregistre seulement
# le reglage pour la prochaine ouverture et ne demarre rien sur-le-champ (signale le 2026-12-25).
$script:AutoStartAtOpen = @()
try { $script:AutoStartAtOpen = @(Get-GdSAutoStartServerNames) } catch { $script:AutoStartAtOpen = @() }
$script:AutoStartTries = 0
$script:AutoStartTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:AutoStartTimer.Interval = [TimeSpan]::FromSeconds(30)
$script:AutoStartTimer.Add_Tick({
    $script:AutoStartTries++
    $pending = @()
    if ($script:AutoStartAtOpen.Count -eq 0) { $script:AutoStartTimer.Stop(); return }
    try { $pending = @(Get-GdSAutoStartServerNames -Among $script:AutoStartAtOpen) } catch { $pending = @() }
    $left = @()
    foreach ($n in $pending) {
        try {
            if ((Get-GdSServerStatusFor -ServerName $n).Running) { continue }
            $r = Start-GdSServerFor -ServerName $n
            if ($r.Success) { Set-GlobalStatus "Demarrage automatique : $n demarre." } else { $left += "$n ($($r.Message))" }
        } catch { $left += "$n ($($_.Exception.Message))" }
    }
    if ($left.Count -eq 0 -or $script:AutoStartTries -ge 10) {
        $script:AutoStartTimer.Stop()
        if ($left.Count -gt 0) { Set-GlobalStatus ("Demarrage automatique impossible : " + ($left -join ' ; ')) $true }
    }
})
if ($script:AutoStartAtOpen.Count -gt 0) { $script:AutoStartTimer.Start() }

# Langue de la fenetre : enregistree dans ui-settings.json, appliquee au prochain demarrage.
$CmbUiLanguage.SelectedIndex = $(if ($script:GdSUiLanguage -eq 'en') { 1 } else { 0 })
$CmbUiLanguage.Add_SelectionChanged({
    Invoke-Safe {
        $item = $CmbUiLanguage.SelectedItem
        if ($null -eq $item) { return }
        $lang = [string]$item.Tag
        if ($lang -eq (Get-GdSUiLanguage -Root $PSScriptRoot)) { $UiLanguageStatusText.Text = ''; return }
        Set-GdSUiLanguage -Language $lang -Root $PSScriptRoot
        $UiLanguageStatusText.Text = 'Redemarre GDS Jeux pour changer la langue. / Restart GDS Jeux to change the language.'
    }
})

# Apparence : couleurs, image de fond, ajustement et visibilite, enregistres dans ui-settings.json
# et appliques tout de suite a la fenetre ouverte.
$CmbUiTheme                = Get-Ctrl 'CmbUiTheme'
$CmbUiAccent               = Get-Ctrl 'CmbUiAccent'
$UiAccentSwatch            = Get-Ctrl 'UiAccentSwatch'
$BtnUiAccentCustom         = Get-Ctrl 'BtnUiAccentCustom'
$UiThemeStatusText         = Get-Ctrl 'UiThemeStatusText'
$CmbUiBackground           = Get-Ctrl 'CmbUiBackground'
$CmbUiBackgroundFit        = Get-Ctrl 'CmbUiBackgroundFit'
$SldUiBackgroundOpacity    = Get-Ctrl 'SldUiBackgroundOpacity'
$UiBackgroundOpacityText   = Get-Ctrl 'UiBackgroundOpacityText'
$BtnUiAppearanceReset      = Get-Ctrl 'BtnUiAppearanceReset'
$script:GdSAppearanceLoading = $false
function Update-GdSThemeRestartNotice {
    <# Applique tout de suite le theme et la couleur choisis a la fenetre ouverte (2026-12-28 :
       plus besoin de redemarrer). Les fenetres qui s'ouvrent ensuite prennent aussi la palette. #>
    $now = Get-GdSAppearanceSettings -Root $PSScriptRoot
    $current = Get-GdSActiveThemePalette
    $target = Get-GdSThemePalette -Theme $now.Theme -Accent $now.Accent
    if ($null -eq $current -or $current.Theme -ne $target.Theme -or $current.Accent -ne $target.Accent) {
        try {
            [void](Update-GdSWindowTheme -Window $window -OriginalXaml $script:GdSMainXamlOriginal -From $current -To $target)
            $UiThemeStatusText.Text = ''
            # Les parties dessinees par le code reprennent la nouvelle palette tout de suite.
            try { Update-ServerTabsStatus } catch {}
        } catch {
            $UiThemeStatusText.Text = (Get-GdST 'Redemarre GDS Jeux pour voir les nouvelles couleurs.')
            Set-GlobalStatus ("Couleurs : " + $_.Exception.Message) $true
        }
    }
    try { $UiAccentSwatch.Background = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($target.Shades.Main) } catch {}
}

function Initialize-GdSAppearanceControls {
    <# Remplit les choix de Parametres > Apparence depuis ui-settings.json. #>
    $script:GdSAppearanceLoading = $true
    try {
        $a = Get-GdSAppearanceSettings -Root $PSScriptRoot
        $CmbUiTheme.SelectedIndex = $(if ($a.Theme -eq 'clair') { 1 } else { 0 })

        $CmbUiAccent.Items.Clear()
        $match = $null
        foreach ($p in @(Get-GdSAccentPresets)) {
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = (Get-GdST $p.Name); $item.Tag = $p.Hex
            [void]$CmbUiAccent.Items.Add($item)
            if ($p.Hex -eq $a.Accent) { $match = $item }
        }
        if (-not $match) {
            $match = New-Object System.Windows.Controls.ComboBoxItem
            $match.Content = ((Get-GdST 'Personnalisee') + ' ' + $a.Accent); $match.Tag = $a.Accent
            [void]$CmbUiAccent.Items.Add($match)
        }
        $CmbUiAccent.SelectedItem = $match

        $CmbUiBackground.Items.Clear()
        $choices = @([PSCustomObject]@{ File = 'auto'; Name = (Get-GdST 'Selon le jeu du serveur') })
        $choices += @(Get-GdSBackgroundImageChoices -Root $PSScriptRoot)
        $choices += [PSCustomObject]@{ File = 'aucune'; Name = (Get-GdST 'Aucune image') }
        foreach ($c in $choices) {
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = $c.Name; $item.Tag = $c.File
            [void]$CmbUiBackground.Items.Add($item)
            if ($c.File -eq $a.Background) { $CmbUiBackground.SelectedItem = $item }
        }

        foreach ($item in $CmbUiBackgroundFit.Items) { if ([string]$item.Tag -eq $a.BackgroundFit) { $CmbUiBackgroundFit.SelectedItem = $item } }
        $SldUiBackgroundOpacity.Value = $a.BackgroundOpacity
        $UiBackgroundOpacityText.Text = "$($a.BackgroundOpacity) %"
    } finally { $script:GdSAppearanceLoading = $false }
    Update-GdSThemeRestartNotice
}

Initialize-GdSAppearanceControls

$CmbUiTheme.Add_SelectionChanged({
    Invoke-Safe {
        if ($script:GdSAppearanceLoading -or $null -eq $CmbUiTheme.SelectedItem) { return }
        Set-GdSUiSettingValue -Name 'Theme' -Value ([string]$CmbUiTheme.SelectedItem.Tag) -Root $PSScriptRoot
        Update-GdSThemeRestartNotice
    } 'Theme'
})
$CmbUiAccent.Add_SelectionChanged({
    Invoke-Safe {
        if ($script:GdSAppearanceLoading -or $null -eq $CmbUiAccent.SelectedItem) { return }
        Set-GdSUiSettingValue -Name 'AccentColor' -Value ([string]$CmbUiAccent.SelectedItem.Tag) -Root $PSScriptRoot
        Update-GdSThemeRestartNotice
    } 'Couleur'
})
$BtnUiAccentCustom.Add_Click({
    Invoke-Safe {
        $dlg = New-Object System.Windows.Forms.ColorDialog
        $dlg.FullOpen = $true
        $cur = (Get-GdSAppearanceSettings -Root $PSScriptRoot).Accent
        $dlg.Color = [System.Drawing.ColorTranslator]::FromHtml($cur)
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $hex = ('#{0:x2}{1:x2}{2:x2}' -f $dlg.Color.R, $dlg.Color.G, $dlg.Color.B)
        Set-GdSUiSettingValue -Name 'AccentColor' -Value $hex -Root $PSScriptRoot
        Initialize-GdSAppearanceControls
    } 'Autre couleur'
})
$CmbUiBackground.Add_SelectionChanged({
    Invoke-Safe {
        if ($script:GdSAppearanceLoading -or $null -eq $CmbUiBackground.SelectedItem) { return }
        Set-GdSUiSettingValue -Name 'Background' -Value ([string]$CmbUiBackground.SelectedItem.Tag) -Root $PSScriptRoot
        Update-GameThemeAssets
    } 'Image de fond'
})
$CmbUiBackgroundFit.Add_SelectionChanged({
    Invoke-Safe {
        if ($script:GdSAppearanceLoading -or $null -eq $CmbUiBackgroundFit.SelectedItem) { return }
        Set-GdSUiSettingValue -Name 'BackgroundFit' -Value ([string]$CmbUiBackgroundFit.SelectedItem.Tag) -Root $PSScriptRoot
        Update-GdSBackgroundLayout
    } 'Ajustement de l image'
})
$SldUiBackgroundOpacity.Add_ValueChanged({
    # Sans Invoke-Safe (sablier) : appele a chaque cran pendant qu'on glisse.
    if ($script:GdSAppearanceLoading) { return }
    try {
        $v = [int]$SldUiBackgroundOpacity.Value
        $UiBackgroundOpacityText.Text = "$v %"
        Set-GdSUiSettingValue -Name 'BackgroundOpacity' -Value $v -Root $PSScriptRoot
        Update-GdSBackgroundLayout
    } catch { Set-GlobalStatus ("Visibilite de l'image : " + $_.Exception.Message) $true }
})
$BtnUiAppearanceReset.Add_Click({
    Invoke-Safe {
        foreach ($k in @(@('Theme', 'sombre'), @('AccentColor', '#7ed957'), @('Background', 'auto'), @('BackgroundFit', 'coin'), @('BackgroundOpacity', 16))) {
            Set-GdSUiSettingValue -Name $k[0] -Value $k[1] -Root $PSScriptRoot
        }
        Initialize-GdSAppearanceControls
        Update-GameThemeAssets
    } 'Apparence d origine'
})

$BtnExportSettings.Add_Click({
    Invoke-Safe {
        $dlg = New-Object Microsoft.Win32.SaveFileDialog
        $dlg.Title = (Get-GdST 'Exporter les reglages de GDS Jeux')
        $dlg.Filter = (Get-GdST 'Archive zip (*.zip)|*.zip')
        $dlg.FileName = 'GDS-reglages-{0}.zip' -f (Get-Date -Format 'yyyy-MM-dd_HHmm')
        if (-not $dlg.ShowDialog()) { return }
        $res = Export-GdSSettings -Destination $dlg.FileName
        $AppUpdateStatusText.Text = (Get-GdST ('Reglages exportes : {0} fichiers dans {1}' -f $res.Count, $res.Path))
        Show-Info ("Tes reglages sont copies dans :`n$($res.Path)`n`n$($res.Count) fichiers. Rien n'a ete modifie.`n`n" +
            "Ce fichier contient tes webhooks Discord et tes mots de passe de serveurs : garde-le en lieu sur et ne le partage pas.")
    } 'Exporter les reglages'
})

$BtnUpdateApp.Add_Click({
    Invoke-Safe {
        $AppUpdateStatusText.Text = (Get-GdST 'Verification de la derniere version...')
        Invoke-GdSUiRender
        $check = Get-GdSUpdateCheck
        if ($check.State -ne 'Available') {
            $AppUpdateStatusText.Text = $check.Message
            return
        }
        $r = $check.Release
        $AppUpdateStatusText.Text = $check.Message
        $question = "Nouvelle version de GDS Jeux : $($r.Version) (tu as la version $($check.Installed)).`n`n" +
            "Tes reglages, tes serveurs et tes sauvegardes ne sont pas touches, et tes serveurs de jeu continuent de tourner. " +
            "GDS Jeux va redemarrer tout seul a la fin.`n`nInstaller maintenant ?"
        if (-not (Show-Confirm $question)) { return }
        $AppUpdateStatusText.Text = (Get-GdST "Telechargement et installation de la version $($r.Version)...")
        Invoke-GdSUiRender
        $res = Invoke-GdSSelfUpdate -Release $r
        if (-not $res.Success) {
            $AppUpdateStatusText.Text = (Get-GdST "La mise a jour n'a pas pu etre installee, rien n'a change : $($res.Message)")
            return
        }
        Show-Info "La version $($r.Version) de GDS Jeux est installee. GDS Jeux va redemarrer."
        Restart-GdSApplication
    } 'Mise a jour de GDS Jeux'
})

# ===========================================================================
# Initialisation
# ===========================================================================

# Version visible : titre de la fenetre et onglet Parametres.
try {
    $installedVersion = Get-GdSInstalledVersion
    $window.Title = (Get-GdST "GDS Jeux $installedVersion - Gestionnaire de serveurs de jeu")
    $AppVersionText.Text = (Get-GdST "Version installee : $installedVersion")
} catch {}

# Version publique : une installation neuve n'a encore aucun serveur. On fait creer le premier
# avant d'afficher la fenetre principale (qui suppose toujours au moins un profil).
$firstServerName = $null
if (-not (Test-GdSHasUsableProfile)) {
    if ($script:SplashWindow) {
        try { $script:SplashWindow.Close() } catch {}
        $script:SplashWindow = $null
    }
    while (-not $firstServerName) {
        $script:GdSMsgBox.Show(
            "Tu n'as pas encore de serveur dans GDS Jeux.`n`nChoisis le jeu, donne un nom a ton serveur et un dossier ou l'installer.",
            'GDS Jeux - premier serveur', 'OK', 'Information') | Out-Null
        $first = Show-NewServerDialog
        if ($first.Created -and (Test-GdSHasUsableProfile)) {
            $firstServerName = $first.Name
        } else {
            $again = $script:GdSMsgBox.Show(
                "GDS Jeux a besoin d'au moins un serveur pour s'ouvrir.`n`nVeux-tu en creer un maintenant ?",
                'GDS Jeux - premier serveur', 'YesNo', 'Question')
            if ($again -ne 'Yes') { exit 0 }
        }
    }
}

if ($firstServerName) {
    Invoke-Safe { Start-GdSNewServerInstall -Name $firstServerName } 'Nouveau serveur'
} else {
    Build-ServerTabs
    Refresh-AllServerUI
}
Initialize-GdSTrayIcon

# Prechauffage de la liste des sauvegardes de TOUS les profils, dans un Job (processus separe,
# n'ecrit jamais servers.json) : sans ca, la 1re visite d'un gros serveur apres le lancement payait
# 2 a 2.7 s rien que pour les sauvegardes (mesure 2026-11-02). Resultat importe dans le cache du
# module des que le Job termine (voir Import-GdSBackupsListCache). Meilleur effort : un echec ne
# change rien, l'appli retombe simplement sur le calcul normal au premier clic.
try {
    $script:BackupPrewarmJob = Start-Job -ScriptBlock {
        param($ModulePath)
        Import-Module $ModulePath -Force -DisableNameChecking
        Get-GdSBackupRowsForPrewarm
    } -ArgumentList (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1')
    $script:BackupPrewarmTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:BackupPrewarmTimer.Interval = [TimeSpan]::FromSeconds(2)
    $script:BackupPrewarmTimer.Add_Tick({
        $job = $script:BackupPrewarmJob
        if (-not $job) { $script:BackupPrewarmTimer.Stop(); return }
        if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { return }
        $script:BackupPrewarmTimer.Stop()
        $script:BackupPrewarmJob = $null
        try {
            if ($job.State -eq 'Completed') {
                foreach ($item in @(Receive-Job -Job $job -ErrorAction SilentlyContinue)) {
                    if ($item -and $item.ServerName) { Import-GdSBackupsListCache -ServerName $item.ServerName -Rows @($item.Rows) }
                }
            }
        } catch {}
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    })
    $script:BackupPrewarmTimer.Start()
} catch {}

$window.Add_StateChanged({
    if ($window.WindowState -eq 'Minimized') {
        $window.Hide()
        $window.ShowInTaskbar = $false
        Show-GdSTrayBalloon -Title 'GDS Jeux' -Text 'GDS Jeux est minimise. Les serveurs et automatismes continuent.'
    }
})
$window.Add_Closing({
    param($closingSender, [System.ComponentModel.CancelEventArgs]$closeArgs)
    [void]$closingSender
    if (-not $script:AllowRealExit) {
        # X (demande 2026-11-02) : choix explicite au lieu de reduire dans la zone de notification
        # (le "-" le fait deja). L'arret de tous les serveurs tourne dans un Job, qui mourrait avec
        # l'application : la fenetre reste donc ouverte jusqu'a la fin de l'arret, puis se ferme
        # seule (voir la reception de DisconnectAllJob dans le minuteur).
        $closeArgs.Cancel = $true
        if ($script:ExitAfterDisconnect) {
            $script:GdSMsgBox.Show("Arret de tous les serveurs en cours - GDS Jeux se fermera tout seul a la fin.", 'GDS Jeux', 'OK', 'Information') | Out-Null
            return
        }
        switch (Show-GdSCloseChoiceDialog) {
            'CloseApp' {
                $script:AllowRealExit = $true
                # Fermeture differee : pas de Close() pendant le traitement de Closing lui-meme.
                $window.Dispatcher.BeginInvoke([action]{ $window.Close() }) | Out-Null
            }
            'StopAllAndClose' {
                if (Start-GdSDisconnectAllJob -NoConfirm) {
                    $script:ExitAfterDisconnect = $true
                    $MainTabs.IsEnabled = $false
                    $ServerTabsPanel.IsEnabled = $false
                    $GameGroupsPanel.IsEnabled = $false
                    Set-GlobalStatus "Arret de tous les serveurs en cours... GDS Jeux se fermera tout seul a la fin."
                }
            }
        }
        return
    }
    $timer.Stop()
    if ($script:TrayIcon) {
        $script:TrayIcon.Visible = $false
        $script:TrayIcon.Dispose()
        $script:TrayIcon = $null
    }
})
# IMPORTANT : Show() + Application.Run(), jamais ShowDialog(). Window.Hide() sur une fenetre
# affichee via ShowDialog() termine silencieusement sa boucle modale : ShowDialog() RETOURNE des
# le premier Hide() (minimiser dans le tray en fait un), le script continue jusqu'a sa derniere
# ligne et le processus se termine - sans exception, sans entree Journal des evenements, sans rien
# dans stdout/stderr (bug reel trouve le 2026-09-05 : minimiser GdSJeux tuait le processus en
# quelques secondes, laissant une icone "fantome" dans la zone de notification que Windows retire
# des qu'on la survole - exactement le symptome signale). Show() + Application.Run() est le
# pattern WPF standard pour une fenetre principale non-modale qui doit survivre a Hide().
if (-not [System.Windows.Application]::Current) { [void](New-Object System.Windows.Application) }
[System.Windows.Application]::Current.Run($window) | Out-Null
