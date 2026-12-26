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

    It 'chaque texte de lang\en.json existe dans GdSJeux.ps1, le module ou une tache planifiee' {
        $script = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'GdSJeux.ps1'), [System.Text.Encoding]::UTF8) +
            [System.IO.File]::ReadAllText((Join-Path $repoRoot 'Modules\GdSJeuxCore.psm1'), [System.Text.Encoding]::UTF8)
        # Les taches planifiees (Invoke-*.ps1) envoient aussi des messages aux joueurs et sur Discord.
        foreach ($f in (Get-ChildItem -LiteralPath $repoRoot -Filter 'Invoke-*.ps1' -File)) {
            $script += [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
        }
        $json = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'lang\en.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $orphans = @()
        foreach ($p in $json.PSObject.Properties) {
            # texte a trous : on cherche le debut fixe (avant le premier {0} ou saut de ligne)
            $probe = (($p.Name -split "`n")[0] -split '\{\d\}')[0]
            if ($probe.Trim().Length -lt 4) { continue }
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

    It 'traduit les messages a trous, en plusieurs lignes et les mots en minuscule' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        Get-GdST "Le serveur 'Ark1' est de retour en ligne." | Should Be "The server 'Ark1' is back online."
        Get-GdST "Erreur (Creation du serveur):`nAcces refuse" | Should Be "Error (Server creation):`nAcces refuse"
        Get-GdST "Voulez-vous desactiver 'Kits' ? Le serveur devra redemarrer pour que le changement soit pris en compte." |
            Should Be "Do you want to turn off 'Kits'? The server will need to restart for the change to take effect."
        $multi = Get-GdST "Vider la carte ARK active ?`n`nTexte inconnu"
        $multi | Should Be "Wipe the active ARK map?`n`nTexte inconnu"
        Get-GdST 'Nom-Serveur-1' | Should Be 'Nom-Serveur-1'
    }

    It 'traduit les questions, les erreurs et les textes d''etat de la fenetre' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        Get-GdST "Programmer l'arret de ces 2 serveur(s) Rust dans 5 minute(s) ? Les joueurs de CHAQUE serveur seront prevenus dans le jeu et sur Discord.`n`nA`nB" |
            Should Be "Schedule the stop of these 2 Rust server(s) in 5 minute(s)? Players on EACH server will be warned in game and on Discord.`n`nA`nB"
        Get-GdST 'Fermer l''application seulement' | Should Be 'Close the app only'
        Get-GdST "Erreur (Actualisation backups):`nService Windows supprime." | Should Be "Error (Refreshing backups):`nWindows service removed."
        Get-GdST 'Cluster 123 - dossier D:\cluster (joignable).' | Should Be 'Cluster 123 - folder D:\cluster (reachable).'
        Get-GdST 'Joueurs en ligne: 4' | Should Be 'Players online: 4'
        Get-GdST "Suppression de 'Ark1' : Arret du serveur..." | Should Be "Deleting 'Ark1': Stopping the server..."
        (Get-GdST "Ceci va DEFINITIVEMENT :`n`n- Arreter et desinstaller le service Windows et toutes les taches planifiees de 'A'").StartsWith('This will PERMANENTLY:') | Should Be $true
        Get-GdST "Tu n'as pas encore de serveur dans GDS Jeux.`n`nChoisis le jeu, donne un nom a ton serveur et un dossier ou l'installer." |
            Should Be "You don't have a server in GDS Jeux yet.`n`nPick the game, give your server a name and a folder to install it in."
    }

    It 'traduit les messages aux joueurs et sur Discord' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        Get-GdST 'Le serveur va redemarrer dans 5 minutes.' | Should Be 'The server will restart in 5 minutes.'
        Get-GdST "Le serveur va s'arreter immediatement." | Should Be 'The server will shut down now.'
        Get-GdST "Le serveur est de retour en ligne ! L'API n'est pas fonctionnelle pour le moment : plugins et boutique indisponibles." |
            Should Be 'The server is back online! The API is not working right now: plugins and shop unavailable.'
        Get-GdST "Ark1 : erreur au redemarrage - demarrage echoue (Le serveur tourne deja.). Nouvel essai (2/3) dans 6 min (mise a jour puis redemarrage)." |
            Should Be 'Ark1: restart error - start failed (The server is already running.). New try (2/3) in 6 min (update then restart).'
        Get-GdST 'Redemarrage du serveur en cours...' | Should Be 'Server restart in progress...'
    }

    It 'les listes ARK montrent les noms anglais officiels en anglais, sans changer les classes' {
        Initialize-GdSLanguage -Root $root -Language 'en' | Out-Null
        $ingot = @(Get-GdSArkStackableItemCatalog | Where-Object { $_.ClassString -eq 'PrimalItemResource_MetalIngot_C' })[0]
        $ingot.NameFr | Should Be 'Metal Ingot'
        $ingot.Category | Should Be 'Resource'
        @(Get-GdSArkStatIndexCatalog)[0].LabelFr | Should Be 'Health'
        Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
        $ingotFr = @(Get-GdSArkStackableItemCatalog | Where-Object { $_.ClassString -eq 'PrimalItemResource_MetalIngot_C' })[0]
        $ingotFr.NameFr | Should Be 'Lingot de metal'
        $ingotFr.Category | Should Be 'Ressource'
    }

    It 'en francais, les messages a trous restent identiques' {
        Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
        Get-GdST "Le serveur 'Ark1' est de retour en ligne." | Should Be "Le serveur 'Ark1' est de retour en ligne."
    }

    It 'chaque texte a trous garde ses {0} {1} en anglais' {
        $json = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'lang\en.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $bad = @()
        foreach ($p in $json.PSObject.Properties) {
            $a = @([regex]::Matches($p.Name, '\{\d\}') | ForEach-Object { $_.Value } | Sort-Object) -join ','
            $b = @([regex]::Matches([string]$p.Value, '\{\d\}') | ForEach-Object { $_.Value } | Sort-Object) -join ','
            if ($a -ne $b) { $bad += $p.Name }
        }
        ($bad -join ' | ') | Should Be ''
    }

    Initialize-GdSLanguage -Root $root -Language 'fr' | Out-Null
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
