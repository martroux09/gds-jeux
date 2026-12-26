<#
  Tests Pester - Phase 1 (filet de regression sur invariants critiques documentes dans AGENTS.md).

  Couvre deux garde-fous "a ne jamais regresser" :

  1. Get-GdSActiveServerEntry - le garde-fou anti-crash du DEMARRAGE de l'appli. Si ActiveServer
     pointe vers un profil absent du registre OU dont le config.json a disparu du disque (dossier
     supprime manuellement en dehors de GDS Jeux), il DOIT se rabattre sur un autre profil valide
     (par defaut si possible) et corriger ActiveServer - au lieu de faire planter tout le lancement.
     Bug reel a l'origine de ce garde-fou : 2026-08-29 (voir commentaires dans le module).

  2. Test-GdSBackupFolderMarker - decide si un dossier "est" une sauvegarde valide (contient au
     moins un fichier principal du jeu). Fonction pure, testee directement.

  Isolation : aucun vrai servers.json ni vrai serveur touche. Chaque test ecrit un registre et des
  config.json BIDONS dans un dossier temporaire jetable, puis pointe $script:ServersRegistryPath du
  module (via InModuleScope) dessus. Le cache $script:ActiveServerName est remis a $null avant
  chaque appel pour forcer la relecture du registre de test. Dossier temp nettoye a la fin.

  Pester 3.4 : syntaxe `Should Be` / `Should Throw`. InModuleScope ne recoit pas d'arguments en
  3.4 -> les entrees passent par $global:* (meme pattern que GdSJeuxCore.For.Tests.ps1), et le
  bloc InModuleScope renvoie son resultat pour l'assertion cote test.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:RegTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxRegistryTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:RegTestRoot -Force | Out-Null

function New-RegEntry {
    <# Cree un VRAI config.json bidon (juste pour que Test-Path reussisse) et renvoie une entree
       de registre avec ConfigPath ABSOLU (Test-GdSProfileConfigExists teste ce chemin tel quel).
       -NoFile : entree dont le config.json n'existe PAS sur disque (simule un dossier supprime). #>
    param([Parameter(Mandatory)][string]$Name, [string]$Game = 'Palworld', [switch]$IsDefault, [switch]$NoFile)
    $dir = Join-Path $global:RegTestRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'config.json'
    if (-not $NoFile) { '{}' | Set-Content -LiteralPath $path -Encoding UTF8 }
    [PSCustomObject]@{ Name = $Name; ConfigPath = $path; IsDefault = [bool]$IsDefault; Game = $Game }
}

function Set-TestRegistryFile {
    <# Ecrit un registre de test (servers.json bidon) et memorise son chemin dans un global lu par
       le bloc InModuleScope. #>
    param([Parameter(Mandatory)][array]$Servers, [Parameter(Mandatory)][string]$ActiveServer)
    $global:RegPath = Join-Path $global:RegTestRoot ("servers_" + [guid]::NewGuid().ToString('N') + ".json")
    [PSCustomObject]@{ Servers = @($Servers); ActiveServer = $ActiveServer } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $global:RegPath -Encoding UTF8
}

function Invoke-ActiveServerEntry {
    <# Pointe le module sur le registre de test, vide le cache, appelle le garde-fou et renvoie
       l'entree resolue - le tout dans le scope du module. #>
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:RegPath
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
        Get-GdSActiveServerEntry
    }
}

function Set-TestPinnedServerInProcess {
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:RegPath
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
        Set-GdSActiveServerInProcess -Name $global:RegPinnedName
    }
}

function Invoke-TestPinnedConfigRead {
    InModuleScope GdSJeuxCore {
        Get-GdSConfig
    }
}

function Invoke-TestSaveConfigFor {
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:RegPath
        Save-GdSConfigFor -ServerName $global:RegSaveTarget -Config $global:RegSaveConfig
    }
}

Describe 'GdSJeuxCore - garde-fou du serveur actif et detection de sauvegarde' {

    Context 'Get-GdSActiveServerEntry - cas nominal' {

        It "renvoie l'entree active telle quelle quand son config.json existe" {
            $a = New-RegEntry -Name 'Actif' -Game 'ArkAscended'
            $b = New-RegEntry -Name 'Autre' -IsDefault
            Set-TestRegistryFile -Servers @($a, $b) -ActiveServer 'Actif'

            $entry = Invoke-ActiveServerEntry

            $entry.Name | Should Be 'Actif'
        }

        It "ne modifie PAS ActiveServer quand l'entree active est deja valide" {
            $a = New-RegEntry -Name 'DejaBon' -Game 'ArkAscended'
            Set-TestRegistryFile -Servers @($a) -ActiveServer 'DejaBon'

            Invoke-ActiveServerEntry | Out-Null

            $after = (Get-Content -LiteralPath $global:RegPath -Raw | ConvertFrom-Json).ActiveServer
            $after | Should Be 'DejaBon'
        }
    }

    Context 'Get-GdSActiveServerEntry - garde-fou (fallback anti-crash)' {

        It "REGRESSION : se rabat sur un profil valide quand ActiveServer pointe un nom ABSENT du registre" {
            $ok = New-RegEntry -Name 'Valide' -IsDefault
            Set-TestRegistryFile -Servers @($ok) -ActiveServer 'NexistePlus'

            $entry = Invoke-ActiveServerEntry

            $entry.Name | Should Be 'Valide'
        }

        It "REGRESSION 2026-08-29 : se rabat quand le config.json de l'entree active a DISPARU du disque" {
            $ghost = New-RegEntry -Name 'DossierSupprime' -NoFile
            $ok = New-RegEntry -Name 'Rescousse' -IsDefault
            Set-TestRegistryFile -Servers @($ghost, $ok) -ActiveServer 'DossierSupprime'

            $entry = Invoke-ActiveServerEntry

            $entry.Name | Should Be 'Rescousse'
        }

        It "corrige ActiveServer dans servers.json apres un fallback" {
            $ghost = New-RegEntry -Name 'Fantome' -NoFile
            $ok = New-RegEntry -Name 'Repli' -IsDefault
            Set-TestRegistryFile -Servers @($ghost, $ok) -ActiveServer 'Fantome'

            Invoke-ActiveServerEntry | Out-Null

            $after = (Get-Content -LiteralPath $global:RegPath -Raw | ConvertFrom-Json).ActiveServer
            $after | Should Be 'Repli'
        }

        It "prefere le profil IsDefault comme cible de repli quand plusieurs profils valides existent" {
            $ghost = New-RegEntry -Name 'Casse' -NoFile
            $plain = New-RegEntry -Name 'Ordinaire'
            $def = New-RegEntry -Name 'ParDefaut' -IsDefault
            Set-TestRegistryFile -Servers @($ghost, $plain, $def) -ActiveServer 'Casse'

            $entry = Invoke-ActiveServerEntry

            $entry.Name | Should Be 'ParDefaut'
        }

        It "leve une exception explicite quand AUCUN profil n'a de configuration valide" {
            $ghost1 = New-RegEntry -Name 'Mort1' -NoFile
            $ghost2 = New-RegEntry -Name 'Mort2' -NoFile
            Set-TestRegistryFile -Servers @($ghost1, $ghost2) -ActiveServer 'Mort1'

            { Invoke-ActiveServerEntry } | Should Throw
        }
    }

    Context 'Set-GdSActiveServerInProcess - cible stricte sans fallback' {

        It "REGRESSION : echoue ferme si le config epingle disparait apres selection" {
            $active = New-RegEntry -Name 'ActifValide' -IsDefault
            $target = New-RegEntry -Name 'CibleTache'
            Set-TestRegistryFile -Servers @($active, $target) -ActiveServer 'ActifValide'
            $global:RegPinnedName = 'CibleTache'

            Set-TestPinnedServerInProcess
            $registryBefore = Get-Content -LiteralPath $global:RegPath -Raw
            Remove-Item -LiteralPath $target.ConfigPath -Force

            { Invoke-TestPinnedConfigRead } | Should Throw
            (Get-Content -LiteralPath $global:RegPath -Raw) | Should Be $registryBefore
        }

        It "refuse immediatement d epingler une entree dont le config est deja absent" {
            $active = New-RegEntry -Name 'ActifValide2' -IsDefault
            $ghost = New-RegEntry -Name 'CibleAbsente' -NoFile
            Set-TestRegistryFile -Servers @($active, $ghost) -ActiveServer 'ActifValide2'
            $global:RegPinnedName = 'CibleAbsente'
            $registryBefore = Get-Content -LiteralPath $global:RegPath -Raw

            { Set-TestPinnedServerInProcess } | Should Throw
            (Get-Content -LiteralPath $global:RegPath -Raw) | Should Be $registryBefore
        }
    }

    Context 'Save-GdSConfigFor - persistance ciblee' {

        It "ecrit uniquement le config du profil nomme sans toucher au profil actif" {
            $active = New-RegEntry -Name 'ActifSauvegarde' -IsDefault
            $target = New-RegEntry -Name 'CibleSauvegarde'
            Set-TestRegistryFile -Servers @($active, $target) -ActiveServer 'ActifSauvegarde'
            $activeBefore = Get-Content -LiteralPath $active.ConfigPath -Raw
            $registryBefore = Get-Content -LiteralPath $global:RegPath -Raw
            $global:RegSaveTarget = 'CibleSauvegarde'
            $global:RegSaveConfig = [PSCustomObject]@{ Marker = 'uniquement-cible'; SaveDataDir = 'sandbox' }

            Invoke-TestSaveConfigFor

            (Get-Content -LiteralPath $active.ConfigPath -Raw) | Should Be $activeBefore
            (Get-Content -LiteralPath $target.ConfigPath -Raw | ConvertFrom-Json).Marker | Should Be 'uniquement-cible'
            (Get-Content -LiteralPath $global:RegPath -Raw) | Should Be $registryBefore
        }
    }

    Context 'Test-GdSBackupFolderMarker' {

        It "true quand un fichier principal du jeu est present dans le dossier" {
            $dir = Join-Path $global:RegTestRoot 'BkOk'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            '' | Set-Content -LiteralPath (Join-Path $dir 'Level.sav') -Encoding UTF8

            Test-GdSBackupFolderMarker -FolderPath $dir -MainFiles @('Level.sav') | Should Be $true
        }

        It "false quand aucun des fichiers principaux n'est present (dossier quelconque)" {
            $dir = Join-Path $global:RegTestRoot 'BkVide'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            'coucou' | Set-Content -LiteralPath (Join-Path $dir 'autre.txt') -Encoding UTF8

            Test-GdSBackupFolderMarker -FolderPath $dir -MainFiles @('Level.sav', 'TheIsland.ark') | Should Be $false
        }

        It "true des qu'AU MOINS UN des plusieurs fichiers principaux existe (ARK)" {
            $dir = Join-Path $global:RegTestRoot 'BkArk'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            '' | Set-Content -LiteralPath (Join-Path $dir 'TheIsland.ark') -Encoding UTF8

            Test-GdSBackupFolderMarker -FolderPath $dir -MainFiles @('Level.sav', 'TheIsland.ark') | Should Be $true
        }
    }
}

# Nettoyage - dossier temporaire + globals de test jamais laisses apres le passage de la suite.
Remove-Item -LiteralPath $global:RegTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name RegTestRoot, RegPath, RegPinnedName, RegSaveTarget, RegSaveConfig -Scope Global -ErrorAction SilentlyContinue
