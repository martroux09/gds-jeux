<#
  Tests Pester - synchro des mods ARK entre serveurs (onglet Mods : "Synchroniser vers d'autres serveurs").

  Regles a ne JAMAIS regresser :
    - ajout SEULEMENT : rien n'est jamais retire d'un serveur cible ;
    - un mod deja present (actif OU desactive) n'est jamais duplique ; son etat n'est aligne que sur demande ;
    - un mod ajoute prend l'etat qu'il a sur la source, a la fin de la liste, dans l'ordre de la source ;
    - chaque profil modifie est sauvegarde (config.json.bak_*) puis ecrit PAR NOM (Save-GdSConfigFor),
      jamais via le serveur actif ; un profil deja a jour n'est ni sauvegarde ni reecrit ;
    - l'echec d'une cible n'arrete pas les autres.

  Isolation : registre, profils et ecriture sont MOCKES / redirige vers un dossier temporaire jetable.
  Aucun vrai profil serveur (servers.json, servers\*\config.json) n'est lu ni ecrit.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:ModSyncRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxModSync_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ModSyncRoot -Force | Out-Null

Describe 'GdSJeuxCore - Get-GdSArkModsSyncPlan (logique pure)' {

    $src = @(
        [PSCustomObject]@{ Id = '100'; Enabled = $true },
        [PSCustomObject]@{ Id = '200'; Enabled = $false },
        [PSCustomObject]@{ Id = '300'; Enabled = $true }
    )

    It "ajoute les mods manquants a la fin, dans l'ordre de la source, avec leur etat d'origine" {
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @('900') -TargetDisabledMods @('800')
        @($plan.Mods) | Should Be @('900', '100', '300')
        @($plan.DisabledMods) | Should Be @('800', '200')
        @($plan.Added) | Should Be @('100', '200', '300')
        $plan.Changed | Should Be $true
    }

    It "ne duplique jamais un mod deja present (actif ou desactive) et ne retire rien" {
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @('100', '900') -TargetDisabledMods @('200')
        @($plan.Added) | Should Be @('300')
        @($plan.AlreadyPresent) | Should Be @('100', '200')
        @($plan.Mods) | Should Be @('100', '900', '300')
        @($plan.DisabledMods) | Should Be @('200')
    }

    It "laisse l'etat des mods deja presents tel quel sans -AlignState" {
        # 100 est actif sur la source mais desactive sur la cible ; 200 l'inverse.
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @('200', '300') -TargetDisabledMods @('100')
        @($plan.StateChanged).Count | Should Be 0
        $plan.Changed | Should Be $false
        @($plan.Mods) | Should Be @('200', '300')
        @($plan.DisabledMods) | Should Be @('100')
    }

    It "aligne l'etat des mods deja presents avec -AlignState" {
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @('200', '300') -TargetDisabledMods @('100') -AlignState
        @($plan.StateChanged) | Should Be @('100', '200')
        $plan.Changed | Should Be $true
        @($plan.Mods) | Should Be @('300', '100')
        @($plan.DisabledMods) | Should Be @('200')
    }

    It "ne signale aucun changement quand la cible a deja tout" {
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @('100', '300') -TargetDisabledMods @('200')
        $plan.Changed | Should Be $false
        @($plan.Added).Count | Should Be 0
    }

    It "accepte des listes cible vides" {
        $plan = Get-GdSArkModsSyncPlan -SourceMods $src -TargetMods @() -TargetDisabledMods @()
        @($plan.Mods) | Should Be @('100', '300')
        @($plan.DisabledMods) | Should Be @('200')
    }
}

Describe 'GdSJeuxCore - Get-GdSArkModsSyncTargets' {

    It "ne propose que les serveurs ARK Ascended ouverts, hors source et hors bac a sable" {
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Servers = @(
                [PSCustomObject]@{ Name = 'Island'; Game = 'ArkAscended' },
                [PSCustomObject]@{ Name = 'Scorch'; Game = 'ArkAscended' },
                [PSCustomObject]@{ Name = 'Vieux'; Game = 'ArkAscended'; Closed = $true },
                [PSCustomObject]@{ Name = 'Bac'; Game = 'ArkAscended'; Sandbox = $true },
                [PSCustomObject]@{ Name = 'Pal'; Game = 'Palworld' },
                [PSCustomObject]@{ Name = 'Rust1'; Game = 'Rust' }
            ) }
        }
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            [PSCustomObject]@{ Running = ($ServerName -eq 'Scorch') }
        }

        $targets = @(Get-GdSArkModsSyncTargets -SourceServer 'Island')

        @($targets | ForEach-Object { $_.Name }) | Should Be @('Scorch')
        $targets[0].Running | Should Be $true
    }
}

Describe 'GdSJeuxCore - Sync-GdSArkModsToServers (execution sur profils simules)' {

    # Garde-fous : aucune ecriture sur un vrai profil, ni sur le serveur actif.
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Servers = @() } }

    function New-SimProfile {
        param([string]$Name, [string[]]$Mods = @(), [string[]]$Disabled = @(), [string]$Game = 'ArkAscended')
        $dir = Join-Path $global:ModSyncRoot ("srv_" + $Name)
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $cfgFile = Join-Path $dir 'config.json'
        $cfg = [PSCustomObject]@{ ServerDir = $dir; Mods = $Mods; DisabledMods = $Disabled }
        $cfg | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cfgFile -Encoding UTF8
        [PSCustomObject]@{
            Config = $cfg
            Entry  = [PSCustomObject]@{ Name = $Name; Game = $Game; ConfigPath = $cfgFile }
        }
    }

    function Install-SimProfiles {
        param([hashtable]$Profiles)
        $global:ModSyncProfiles = $Profiles
        $global:ModSyncSaved = @{}
        $global:ModSyncRunning = @{}
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            if (-not $global:ModSyncProfiles.ContainsKey($ServerName)) { throw "Aucun profil nomme '$ServerName'." }
            $global:ModSyncProfiles[$ServerName]
        }
        Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName, $Config)
            $global:ModSyncSaved[$ServerName] = $Config
        }
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            [PSCustomObject]@{ Running = [bool]$global:ModSyncRunning[$ServerName] }
        }
    }

    It "copie les mods choisis vers les cibles, sauvegarde le profil et l'ecrit par nom" {
        Install-SimProfiles @{
            Src  = (New-SimProfile -Name 'Src'  -Mods @('100', '300') -Disabled @('200'))
            Tgt1 = (New-SimProfile -Name 'Tgt1' -Mods @('900'))
            Tgt2 = (New-SimProfile -Name 'Tgt2' -Mods @('100', '200', '300'))
        }

        $r = @(Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('100', '200') -TargetServers @('Tgt1', 'Tgt2'))

        $r.Count | Should Be 2
        $t1 = $r | Where-Object { $_.ServerName -eq 'Tgt1' }
        $t1.Status | Should Be 'Updated'
        @($t1.Added) | Should Be @('100', '200')
        @($global:ModSyncSaved['Tgt1'].Mods) | Should Be @('900', '100')
        @($global:ModSyncSaved['Tgt1'].DisabledMods) | Should Be @('200')
        # sauvegarde horodatee a cote du profil modifie
        @(Get-ChildItem -LiteralPath (Split-Path $global:ModSyncProfiles['Tgt1'].Entry.ConfigPath) -Filter 'config.json.bak_*').Count | Should Be 1

        $t2 = $r | Where-Object { $_.ServerName -eq 'Tgt2' }
        $t2.Status | Should Be 'Unchanged'
        $global:ModSyncSaved.ContainsKey('Tgt2') | Should Be $false
        @(Get-ChildItem -LiteralPath (Split-Path $global:ModSyncProfiles['Tgt2'].Entry.ConfigPath) -Filter 'config.json.bak_*').Count | Should Be 0
        $global:ModSyncSaved.ContainsKey('Src') | Should Be $false
    }

    It "signale qu'un serveur en cours d'execution doit redemarrer" {
        Install-SimProfiles @{
            Src  = (New-SimProfile -Name 'Src2'  -Mods @('100'))
            Live = (New-SimProfile -Name 'Live2' -Mods @())
        }
        $global:ModSyncRunning['Live'] = $true

        $r = @(Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('100') -TargetServers @('Live'))

        $r[0].Status | Should Be 'Updated'
        $r[0].Running | Should Be $true
        $r[0].RestartRequired | Should Be $true
    }

    It "saute la source, un profil non ARK et continue apres l'echec d'une cible" {
        Install-SimProfiles @{
            Src  = (New-SimProfile -Name 'Src3' -Mods @('100'))
            Pal  = (New-SimProfile -Name 'Pal3' -Game 'Palworld')
            Ok   = (New-SimProfile -Name 'Ok3')
        }

        $r = @(Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('100') -TargetServers @('Src', 'Pal', 'Fantome', 'Ok'))

        ($r | Where-Object { $_.ServerName -eq 'Src' }).Status | Should Be 'Skipped'
        ($r | Where-Object { $_.ServerName -eq 'Pal' }).Status | Should Be 'Skipped'
        $ghost = $r | Where-Object { $_.ServerName -eq 'Fantome' }
        $ghost.Status | Should Be 'Error'
        $ghost.Message | Should Match 'Fantome'
        ($r | Where-Object { $_.ServerName -eq 'Ok' }).Status | Should Be 'Updated'
        $global:ModSyncSaved.ContainsKey('Pal') | Should Be $false
    }

    It "refuse un mod qui n'est pas sur le serveur source, sans rien ecrire" {
        Install-SimProfiles @{
            Src = (New-SimProfile -Name 'Src4' -Mods @('100'))
            Tgt = (New-SimProfile -Name 'Tgt4')
        }
        { Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('999') -TargetServers @('Tgt') } | Should Throw
        $global:ModSyncSaved.Count | Should Be 0
    }

    It "refuse une source qui n'est pas un serveur ARK Ascended" {
        Install-SimProfiles @{
            Src = (New-SimProfile -Name 'Src5' -Mods @('100') -Game 'Palworld')
            Tgt = (New-SimProfile -Name 'Tgt5')
        }
        { Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('100') -TargetServers @('Tgt') } | Should Throw
    }

    It "reprend le nom du mod dans le cache de la cible quand la source le connait" {
        Install-SimProfiles @{
            Src = (New-SimProfile -Name 'Src6' -Mods @('100'))
            Tgt = (New-SimProfile -Name 'Tgt6')
        }
        Save-GdSArkModsCache -Cfg $global:ModSyncProfiles['Src'] -Cache @{ '100' = @{ Name = 'Super Mod'; Url = 'https://example.test/super' } }

        Sync-GdSArkModsToServers -SourceServer 'Src' -ModIds @('100') -TargetServers @('Tgt') | Out-Null

        $cache = Get-GdSArkModsCache -Cfg $global:ModSyncProfiles['Tgt']
        $cache['100'].Name | Should Be 'Super Mod'
    }
}
