<#
  Tests Pester - optimisations du changement d'onglet serveur (2026-11-02). Chaque version rapide
  doit donner EXACTEMENT le meme resultat que l'ancienne regle, qui reste la reference :
  - Get-GdSArkIniPresentSettingKeys  <-> Test-GdSArkIniSettingTextPresent (reglage par reglage)
  - Get-GdSArkMissingStackableItemCatalog (lecture unique) <-> Test-GdSArkStackOverrideTextPresent
  - Get-GdSArkModsConfigObject : renvoie la config sans rien lire sur disque
  - Get-GdSBackupsUncached -PreviousRows : reprend les lignes terminees, relit les recentes

  Fonctions pures ou fichiers temporaires jetables uniquement - aucune ecriture de config (rien
  n'atteint Save-GdSConfig).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -WarningAction SilentlyContinue

Describe 'GdSJeuxCore - Get-GdSArkIniPresentSettingKeys (meme regle que Test-GdSArkIniSettingTextPresent)' {

    $cases = @(
        @{ Name = 'cle simple';                         Text = "[ServerSettings]`r`nServerPVE=True" },
        @{ Name = 'casse differente (serverPVE)';       Text = "[serversettings]`r`n  serverPVE = False" },
        @{ Name = 'cle avant la section';               Text = "ServerPVE=True`r`n[ServerSettings]`r`nAutre=1" },
        @{ Name = '2e bloc de la section ignore';       Text = "[ServerSettings]`r`nAutre=1`r`n[Startup]`r`n[ServerSettings]`r`nServerPVE=True" },
        @{ Name = 'en-tete repete consecutif';          Text = "[ServerSettings]`r`n[ServerSettings]`r`nServerPVE=True" },
        @{ Name = 'en-tete avec commentaire';           Text = "[ServerSettings] ;x`r`nServerPVE=True" },
        @{ Name = 'tableau Cle[0]= non compte';         Text = "[ServerSettings]`r`nServerPVE[0]=1" },
        @{ Name = 'ligne [ malformee termine le bloc';  Text = "[ServerSettings]`r`n[oups`r`nServerPVE=True" },
        @{ Name = 'texte vide';                         Text = '' }
    )

    foreach ($case in $cases) {
        It "donne le meme resultat que l'ancienne regle : $($case.Name)" {
            $set = Get-GdSArkIniPresentSettingKeys -Text $case.Text
            foreach ($key in @('ServerPVE', 'Autre')) {
                $expected = Test-GdSArkIniSettingTextPresent -Text $case.Text -Section 'ServerSettings' -Key $key
                $set.Contains("ServerSettings`n$key") | Should Be $expected
            }
        }
    }

    It "renvoie un HashSet insensible a la casse (pas un tableau deroule)" {
        $set = Get-GdSArkIniPresentSettingKeys -Text "[ServerSettings]`r`nserverPVE=False"
        $set.GetType().Name | Should Be 'HashSet`1'
        $set.Contains("SERVERSETTINGS`nServerPVE") | Should Be $true
    }
}

Describe 'GdSJeuxCore - Get-GdSArkMissingStackableItemCatalog (lecture unique de Game.ini)' {

    $catalog = @(
        [PSCustomObject]@{ ClassString = 'PrimalItemResource_Stone_C' },
        [PSCustomObject]@{ ClassString = 'PrimalItemResource_Wood_C' },
        [PSCustomObject]@{ ClassString = 'PrimalItemResource_Thatch_C' },
        [PSCustomObject]@{ Autre = 'sans ClassString' }
    )

    It "retire les elements deja surcharges (casse differente, espaces en debut de ligne) et garde les autres" {
        $ini = "[/script/shootergame.shootergamemode]`r`n  ConfigOverrideItemMaxQuantity=(ItemClassString=`"primalitemresource_stone_c`",Quantity=(MaxItemQuantity=1000))`r`nx ConfigOverrideItemMaxQuantity=(ItemClassString=`"PrimalItemResource_Wood_C`")"
        $missing = @(Get-GdSArkMissingStackableItemCatalog -GameIniText $ini -Catalog $catalog | ForEach-Object { $_.ClassString })
        $expected = @($catalog | Where-Object { $_.PSObject.Properties['ClassString'] -and -not (Test-GdSArkStackOverrideTextPresent -Text $ini -ItemClassString $_.ClassString) } | ForEach-Object { $_.ClassString })
        ($missing -join '|') | Should Be ($expected -join '|')
        ($missing -join '|') | Should Be 'PrimalItemResource_Wood_C|PrimalItemResource_Thatch_C'
    }

    It "texte vide : tout le catalogue (avec ClassString) est absent" {
        @(Get-GdSArkMissingStackableItemCatalog -GameIniText '' -Catalog $catalog).Count | Should Be 3
    }
}

Describe 'GdSJeuxCore - Get-GdSArkModsConfigObject' {

    It "renvoie la config telle quelle, ou .Config d'un resultat Get-GdSConfigFor" {
        $cfg = [PSCustomObject]@{ ServerDir = 'C:\inexistant\srv' }
        (Get-GdSArkModsConfigObject -Cfg $cfg).ServerDir | Should Be 'C:\inexistant\srv'
        $wrapped = [PSCustomObject]@{ Config = $cfg; Entry = [PSCustomObject]@{ Name = 'x' } }
        (Get-GdSArkModsConfigObject -Cfg $wrapped).ServerDir | Should Be 'C:\inexistant\srv'
        Get-GdSArkModsCachePath -Cfg $wrapped | Should Be 'C:\inexistant\srv\gds_arkmods_cache.json'
    }
}

Describe 'GdSJeuxCore - Get-GdSBackupsUncached -PreviousRows' {

    $global:TabPerfTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSTabPerfTests_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $global:TabPerfTestRoot -Force | Out-Null

    It "reprend une ligne de plus de 5 min sans relire le disque, et relit une ligne recente" {
        $global:TabPerfOld = Join-Path $global:TabPerfTestRoot 'ancienne.7z'
        $global:TabPerfNew = Join-Path $global:TabPerfTestRoot 'recente.7z'
        Set-Content -LiteralPath $global:TabPerfNew -Value ('x' * 2048) -Encoding ascii
        # L'ancienne n'existe meme pas sur disque : si elle etait relue, Get-Item echouerait.
        $global:TabPerfPrevious = @{
            $global:TabPerfOld = [PSCustomObject]@{ Path = $global:TabPerfOld; Timestamp = (Get-Date).AddHours(-2); Trigger = 'Auto'; SizeMB = 12.5 }
            $global:TabPerfNew = [PSCustomObject]@{ Path = $global:TabPerfNew; Timestamp = (Get-Date).AddMinutes(-1); Trigger = 'Perimee'; SizeMB = 999 }
        }
        # Pester 3.4 : InModuleScope n'accepte pas d'arguments - passage par $global:.
        $rows = @(InModuleScope GdSJeuxCore { Get-GdSBackupsUncached -EntryPaths @($global:TabPerfOld, $global:TabPerfNew) -PreviousRows $global:TabPerfPrevious })
        $rows.Count | Should Be 2
        ($rows | Where-Object { $_.Path -eq $global:TabPerfOld }).SizeMB | Should Be 12.5
        $recent = $rows | Where-Object { $_.Path -eq $global:TabPerfNew }
        $recent.SizeMB | Should Not Be 999
        $recent.Trigger | Should Be 'Legacy'
    }

    It "Import-GdSBackupsListCache : cache marque expire, puis lignes reprises au prochain Get-GdSBackups" {
        $global:TabPerfImportRows = @([PSCustomObject]@{ Path = $global:TabPerfOld; Timestamp = (Get-Date).AddHours(-3); Trigger = 'Auto'; SizeMB = 7 })
        $state = InModuleScope GdSJeuxCore {
            $script:GdSBackupsListCache.Remove('ProfilTestPrechauffe')
            Import-GdSBackupsListCache -ServerName 'ProfilTestPrechauffe' -Rows $global:TabPerfImportRows
            $first = $script:GdSBackupsListCache['ProfilTestPrechauffe']
            # 2e import : ne doit pas ecraser un cache deja present
            Import-GdSBackupsListCache -ServerName 'ProfilTestPrechauffe' -Rows @()
            $second = $script:GdSBackupsListCache['ProfilTestPrechauffe']
            $script:GdSBackupsListCache.Remove('ProfilTestPrechauffe')
            @{ At = $first.At; Count = @($first.Result).Count; Size = $first.Result[0].SizeMB; SameAfterSecond = [object]::ReferenceEquals($first, $second) }
        }
        $state.At | Should Be ([datetime]::MinValue)
        $state.Count | Should Be 1
        $state.Size | Should Be 7
        $state.SameAfterSecond | Should Be $true
    }

    Remove-Item -LiteralPath $global:TabPerfTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'GdSJeuxCore - portee de rafraichissement UI (Enter/Exit-GdSRefreshScope, 2026-12-16)' {

    # Vrai config.json dans un dossier temporaire jetable ; la resolution du serveur actif est
    # mockee : aucun vrai servers.json ni vrai profil n'est lu ou ecrit.
    $global:ScopeTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSScopeTests_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $global:ScopeTestDir -Force | Out-Null
    $global:ScopeTestCfg = Join-Path $global:ScopeTestDir 'config.json'

    Mock -CommandName Get-GdSActiveServerConfigPath -ModuleName GdSJeuxCore -MockWith { $global:ScopeTestCfg }
    Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'ProfilPorteeTest' }

    It "hors portee : relit le fichier a chaque appel (comportement inchange)" {
        Set-Content -LiteralPath $global:ScopeTestCfg -Value '{"Nom":"un"}' -Encoding utf8
        (Get-GdSConfig).Nom | Should Be 'un'
        Set-Content -LiteralPath $global:ScopeTestCfg -Value '{"Nom":"deux"}' -Encoding utf8
        (Get-GdSConfig).Nom | Should Be 'deux'
        Assert-MockCalled -CommandName Get-GdSActiveServerConfigPath -ModuleName GdSJeuxCore -Exactly -Times 2 -Scope It
    }

    It "en portee : chemin resolu une seule fois, objet neuf a chaque appel, relu apres la sortie" {
        Set-Content -LiteralPath $global:ScopeTestCfg -Value '{"Nom":"un"}' -Encoding utf8
        Enter-GdSRefreshScope
        try {
            $a = Get-GdSConfig
            $a.Nom = 'modifie en memoire'
            (Get-GdSConfig).Nom | Should Be 'un'
            Set-Content -LiteralPath $global:ScopeTestCfg -Value '{"Nom":"change sur disque"}' -Encoding utf8
            (Get-GdSConfig).Nom | Should Be 'un'
        } finally {
            Exit-GdSRefreshScope
        }
        Assert-MockCalled -CommandName Get-GdSActiveServerConfigPath -ModuleName GdSJeuxCore -Exactly -Times 1 -Scope It
        (Get-GdSConfig).Nom | Should Be 'change sur disque'
    }

    It "en portee : Save-GdSConfig invalide le texte garde" {
        Set-Content -LiteralPath $global:ScopeTestCfg -Value '{"Nom":"un"}' -Encoding utf8
        Enter-GdSRefreshScope
        try {
            $cfg = Get-GdSConfig
            $cfg.Nom = 'enregistre'
            Save-GdSConfig -Config $cfg
            (Get-GdSConfig).Nom | Should Be 'enregistre'
        } finally {
            Exit-GdSRefreshScope
        }
    }

    It "portees imbriquees : le cache vit jusqu'a la sortie de la plus externe" {
        Enter-GdSRefreshScope
        Enter-GdSRefreshScope
        Exit-GdSRefreshScope
        $depth = InModuleScope GdSJeuxCore { $script:GdSRefreshScopeDepth }
        Exit-GdSRefreshScope
        $depth | Should Be 1
        InModuleScope GdSJeuxCore { $script:GdSRefreshScopeDepth } | Should Be 0
        # Une sortie de trop ne rend jamais la profondeur negative.
        Exit-GdSRefreshScope
        InModuleScope GdSJeuxCore { $script:GdSRefreshScopeDepth } | Should Be 0
    }

    It "liste des processus : reutilisee en portee au-dela de 500 ms, fraiche apres Clear ou hors portee" {
        Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Name = 'x.exe'; ExecutablePath = 'C:\x\x.exe' } }
        $calls = InModuleScope GdSJeuxCore {
            $script:ProcessSnapshotCache = $null
            Enter-GdSRefreshScope
            try {
                $script:GdSRefreshScopeStartedAt = (Get-Date).AddSeconds(-10)
                $null = Get-GdSAllProcessesSnapshot                         # 1 : premiere lecture
                $script:ProcessSnapshotCacheTime = (Get-Date).AddSeconds(-2)
                $null = Get-GdSAllProcessesSnapshot                         # reutilisee (portee)
                Clear-GdSProcessSnapshotCache
                $null = Get-GdSAllProcessesSnapshot                         # 2 : Clear force du frais
            } finally {
                Exit-GdSRefreshScope
            }
            $script:ProcessSnapshotCacheTime = (Get-Date).AddSeconds(-2)
            $null = Get-GdSAllProcessesSnapshot                             # 3 : hors portee, > 500 ms
            $script:ProcessSnapshotCache = $null
        }
        Assert-MockCalled -CommandName Get-CimInstance -ModuleName GdSJeuxCore -Exactly -Times 3 -Scope It
    }

    It "liste des processus : un instantane anterieur a l'ouverture de la portee n'est pas reutilise" {
        Mock -CommandName Get-CimInstance -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Name = 'x.exe'; ExecutablePath = 'C:\x\x.exe' } }
        InModuleScope GdSJeuxCore {
            $script:ProcessSnapshotCache = @([PSCustomObject]@{ Name = 'ancien.exe' })
            $script:ProcessSnapshotCacheTime = (Get-Date).AddSeconds(-5)
            Enter-GdSRefreshScope
            try { $null = Get-GdSAllProcessesSnapshot } finally { Exit-GdSRefreshScope }
            $script:ProcessSnapshotCache = $null
        }
        Assert-MockCalled -CommandName Get-CimInstance -ModuleName GdSJeuxCore -Exactly -Times 1 -Scope It
    }

    Remove-Item -LiteralPath $global:ScopeTestDir -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'GdSJeuxCore - Read-GdSJsonFileCached' {

    $global:TabPerfJsonDir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJsonCacheTests_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $global:TabPerfJsonDir -Force | Out-Null

    It "relit le fichier quand il change, renvoie `$null s'il est absent ou vide" {
        $path = Join-Path $global:TabPerfJsonDir 'a.json'
        (Read-GdSJsonFileCached -Path $path) | Should BeNullOrEmpty
        Set-Content -LiteralPath $path -Value '{"Nom":"un"}' -Encoding utf8
        (Read-GdSJsonFileCached -Path $path).Nom | Should Be 'un'
        (Read-GdSJsonFileCached -Path $path).Nom | Should Be 'un'
        Set-Content -LiteralPath $path -Value '{"Nom":"deux, plus long"}' -Encoding utf8
        (Get-Item -LiteralPath $path).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(1)
        (Read-GdSJsonFileCached -Path $path).Nom | Should Be 'deux, plus long'
        Set-Content -LiteralPath $path -Value '' -Encoding ascii
        (Read-GdSJsonFileCached -Path $path) | Should BeNullOrEmpty
        Remove-Item -LiteralPath $path -Force
        (Read-GdSJsonFileCached -Path $path) | Should BeNullOrEmpty
    }

    Remove-Item -LiteralPath $global:TabPerfJsonDir -Recurse -Force -ErrorAction SilentlyContinue
}
