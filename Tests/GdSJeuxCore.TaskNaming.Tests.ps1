<#
  Noms des taches planifiees par jeu (2026-12-25, demande de Martin).

  Regle prouvee ici :
    - profil EXISTANT (sans champ TaskNaming) : sa tache historique PalworldManager-* est trouvee
      et gardee sous ce nom, jamais renommee ni recreee;
    - NOUVEAU profil (cree apres cette version) : GdSJeux-<Jeu>-<Famille>-<Profil>;
    - desactiver un automatisme retire la tache sous ses deux noms possibles;
    - enregistrer sous le nom par jeu retire une ancienne tache historique du meme profil (sinon
      le travail se ferait en double), et ne touche a rien pour un profil historique.
  Aucune vraie tache planifiee : Get-ScheduledTask et Unregister-ScheduledTask sont simules.
  Pester 3.4 : syntaxe `Should Be` ; etat partage avec les mocks par $global:GdSTest_*.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -DisableNameChecking

Describe 'Taches planifiees : nom du jeu pour les nouveaux profils, nom historique garde' {
    $global:GdSTest_Registry = [PSCustomObject]@{ ActiveServer = 'Island'; Servers = @(
            [PSCustomObject]@{ Name = 'Principal'; ConfigPath = 'config.json'; IsDefault = $true },
            [PSCustomObject]@{ Name = 'Island'; ConfigPath = 'servers\Island\config.json'; Game = 'ArkAscended' },
            [PSCustomObject]@{ Name = 'Ferme'; ConfigPath = 'servers\Ferme\config.json'; Game = 'FarmingSimulator25'; TaskNaming = 'Game' },
            [PSCustomObject]@{ Name = 'Ancien'; ConfigPath = 'servers\Ancien\config.json'; Game = 'Rust' }
        )
    }
    $global:GdSTest_Tasks = @('PalworldManager-AntiCrash-Island', 'PalworldManager-AntiCrash', 'PalworldManager-AntiCrash-Ferme')
    $global:GdSTest_Removed = New-Object System.Collections.Generic.List[string]
    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Registry }
    Mock -CommandName Get-ScheduledTask -ModuleName GdSJeuxCore -MockWith {
        $names = @($TaskName)
        foreach ($t in $global:GdSTest_Tasks) {
            foreach ($n in $names) { if ($t -like $n) { [PSCustomObject]@{ TaskName = $t }; break } }
        }
    }
    Mock -CommandName Unregister-ScheduledTask -ModuleName GdSJeuxCore -MockWith { foreach ($n in @($TaskName)) { $global:GdSTest_Removed.Add([string]$n) } }

    It 'profil existant avec sa tache historique : meme nom qu avant' {
        Clear-GdSScheduledTasksCache
        Get-GdSTaskNameFor -ServerName 'Island' -Family 'AntiCrash' | Should Be 'PalworldManager-AntiCrash-Island'
        Get-GdSTaskNameFor -ServerName 'Principal' -Family 'AntiCrash' | Should Be 'PalworldManager-AntiCrash'
    }

    It 'nouveau profil : nom du jeu' {
        Clear-GdSScheduledTasksCache
        Get-GdSTaskNameFor -ServerName 'Ferme' -Family 'AutoBackup' | Should Be 'GdSJeux-FarmingSimulator25-AutoBackup-Ferme'
    }

    It 'profil existant sans tache : nom historique dans la production' {
        Clear-GdSScheduledTasksCache
        $saved = & (Get-Module GdSJeuxCore) { $script:GdSTaskNamingDefault }
        try {
            & (Get-Module GdSJeuxCore) { $script:GdSTaskNamingDefault = 'Legacy' }
            Get-GdSTaskNameFor -ServerName 'Ancien' -Family 'CheatWatch' | Should Be 'PalworldManager-CheatWatch-Ancien'
            & (Get-Module GdSJeuxCore) { $script:GdSTaskNamingDefault = 'Game' }
            Get-GdSTaskNameFor -ServerName 'Ancien' -Family 'CheatWatch' | Should Be 'GdSJeux-Rust-CheatWatch-Ancien'
            # ... mais une tache historique deja la est toujours reprise telle quelle.
            Get-GdSTaskNameFor -ServerName 'Island' -Family 'AntiCrash' | Should Be 'PalworldManager-AntiCrash-Island'
        } finally {
            & (Get-Module GdSJeuxCore) { param($v) $script:GdSTaskNamingDefault = $v } $saved
        }
    }

    It 'profil sans marque dont la tache porte deja le nom du jeu : ce nom' {
        $global:GdSTest_Tasks = @('GdSJeux-Rust-AntiCrash-Ancien')
        Clear-GdSScheduledTasksCache
        Get-GdSTaskNameFor -ServerName 'Ancien' -Family 'AntiCrash' | Should Be 'GdSJeux-Rust-AntiCrash-Ancien'
    }

    It 'desactiver : retire la tache sous ses deux noms' {
        $global:GdSTest_Tasks = @('PalworldManager-AntiCrash-Ancien', 'GdSJeux-Rust-AntiCrash-Ancien')
        $global:GdSTest_Removed.Clear()
        Remove-GdSTaskAllNamesFor -ServerName 'Ancien' -Family 'AntiCrash'
        ($global:GdSTest_Removed -contains 'PalworldManager-AntiCrash-Ancien') | Should Be $true
        ($global:GdSTest_Removed -contains 'GdSJeux-Rust-AntiCrash-Ancien') | Should Be $true
    }

    It 'nouveau profil : un reste historique du meme nom est retire apres enregistrement' {
        $global:GdSTest_Tasks = @('PalworldManager-AntiCrash-Ferme', 'GdSJeux-FarmingSimulator25-AntiCrash-Ferme')
        $global:GdSTest_Removed.Clear()
        Clear-GdSScheduledTasksCache
        Remove-GdSTaskOrphanLegacyFor -ServerName 'Ferme' -Family 'AntiCrash'
        @($global:GdSTest_Removed) -join ',' | Should Be 'PalworldManager-AntiCrash-Ferme'
    }

    It 'profil historique : rien n est retire apres enregistrement' {
        $global:GdSTest_Tasks = @('PalworldManager-AntiCrash-Island')
        $global:GdSTest_Removed.Clear()
        Clear-GdSScheduledTasksCache
        Remove-GdSTaskOrphanLegacyFor -ServerName 'Island' -Family 'AntiCrash'
        $global:GdSTest_Removed.Count | Should Be 0
    }

    Clear-GdSScheduledTasksCache
    Remove-Variable -Name GdSTest_Registry, GdSTest_Tasks, GdSTest_Removed -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Nouveau profil : marque pour le nom du jeu' {
    It 'la creation d un profil ajoute TaskNaming = Game dans sa ligne de servers.json' {
        # New-GdSServerProfile a besoin du vrai config.json de l'installation : on ne le lance pas
        # ici (jamais toucher aux vrais reglages), on verifie la ligne qui ajoute le profil.
        $def = (Get-Command New-GdSServerProfile).Definition
        $def.Contains('Game = $Game; Sandbox = $isSandbox; TaskNaming = ''Game'' }') | Should Be $true
    }
}
