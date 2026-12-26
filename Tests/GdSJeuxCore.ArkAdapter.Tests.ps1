<#
  Tests Pester - Phase 1 : adaptateur ARK Ascended, invariant RCON du pre-seed.

  Regle a ne JAMAIS regresser (AGENTS.md + doc officielle ARK) : ServerAdminPassword et la config
  RCON (RCONEnabled/RCONPort) ne sont lus de facon fiable QUE dans GameUserSettings.ini,
  [ServerSettings] - jamais en argument de ligne de commande (il n'existe pas de flag -RCONPort=
  cote ASA). GetStartCommand doit donc, pour un profil neuf reconstruit a partir de champs :
    - PRE-SEMER le .ini (ServerAdminPassword, RCONEnabled, RCONPort) s'ils y sont absents ;
    - ne JAMAIS ecraser une valeur deja presente dans le .ini (config manuelle prioritaire) ;
    - ne JAMAIS faire figurer le mot de passe admin dans la ligne de commande.
  Et en mode RawCommandLine (rejeu d'une commande capturee), ne rien pre-semer du tout.

  Isolation : le .ini vise est redirige vers un fichier temporaire jetable via le champ
  SettingsIniPath du cfg (Get-GdSArkIniPath le respecte). Aucun vrai serveur/fichier ARK touche.
  L'executable n'a pas besoin d'exister (GetStartCommand ne fait que construire son chemin).

  Pester 3.4 : InModuleScope sans arguments -> le cfg de test passe par $global:ArkCfg ; le bloc
  renvoie le resultat de GetStartCommand pour l'assertion cote test.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:ArkTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxArkTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ArkTestRoot -Force | Out-Null

function New-ArkCfg {
    param(
        [string]$IniName = ("gus_" + [guid]::NewGuid().ToString('N') + ".ini"),
        [string]$MapName = 'TheIsland',
        [int]$RCONPort = 27020,
        [string]$AdminPassword = 'MotDePasseAdmin_SUPERSECRET',
        [string]$RawCommandLine,
        [switch]$NoMap
    )
    $cfg = [ordered]@{
        ServerDir      = (Join-Path $global:ArkTestRoot 'install')
        SettingsIniPath = (Join-Path $global:ArkTestRoot $IniName)
        Port           = 7777
        QueryPort      = 27015
        RCONPort       = $RCONPort
        AdminPassword  = $AdminPassword
    }
    if (-not $NoMap) { $cfg.MapName = $MapName }
    if ($RawCommandLine) { $cfg.RawCommandLine = $RawCommandLine }
    $global:ArkCfg = [PSCustomObject]$cfg
    $global:ArkCfg
}

function Invoke-ArkStartCommand {
    InModuleScope GdSJeuxCore {
        & $script:GameAdapters.ArkAscended.GetStartCommand $global:ArkCfg
    }
}

Describe 'GdSJeuxCore - adaptateur ARK : pre-seed RCON dans le .ini' {

    Context 'Profil neuf reconstruit a partir de champs' {

        It "ecrit ServerAdminPassword, RCONEnabled, RCONPort et le log chat dans le .ini (pas en ligne de commande)" {
            $cfg = New-ArkCfg -AdminPassword 'pw_secret_123' -RCONPort 27045
            $result = Invoke-ArkStartCommand

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ServerAdminPassword' | Should Be 'pw_secret_123'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'RCONEnabled' | Should Be 'True'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'RCONPort' | Should Be '27045'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'LogChatMessages' | Should Be 'True'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ChatLogFlushIntervalSeconds' | Should Be '5'
        }

        It "ne fait JAMAIS figurer le mot de passe admin dans la ligne de commande" {
            $cfg = New-ArkCfg -AdminPassword 'pw_never_in_cmdline'
            $result = Invoke-ArkStartCommand

            $argStr = ($result.Arguments -join ' ')
            $argStr | Should Not Match 'pw_never_in_cmdline'
            $argStr | Should Not Match 'ServerAdminPassword'
        }

        It "produit bien les arguments attendus (carte + ports)" {
            $cfg = New-ArkCfg -MapName 'Ragnarok'
            $result = Invoke-ArkStartCommand

            $argStr = ($result.Arguments -join ' ')
            $argStr | Should Match 'Ragnarok'
            $argStr | Should Match '-port=7777'
            $argStr | Should Match '-queryport=27015'
        }
    }

    Context 'Respect de la config manuelle existante' {

        It "n'ECRASE PAS un ServerAdminPassword deja present dans le .ini" {
            $cfg = New-ArkCfg -AdminPassword 'nouveau_pass_ignore'
            # Pre-ecrit une valeur "manuelle" AVANT l'appel.
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'ServerSettings' -Key 'ServerAdminPassword' -Value 'pass_manuel_existant'

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ServerAdminPassword' | Should Be 'pass_manuel_existant'
        }

        It "n'ECRASE PAS un RCONPort deja present dans le .ini" {
            $cfg = New-ArkCfg -RCONPort 27099
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'ServerSettings' -Key 'RCONPort' -Value '27000'

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'RCONPort' | Should Be '27000'
        }

        It "garde un flush chat manuel deja plus court" {
            $cfg = New-ArkCfg
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'ServerSettings' -Key 'ChatLogFlushIntervalSeconds' -Value '2'

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'LogChatMessages' | Should Be 'True'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ChatLogFlushIntervalSeconds' | Should Be '2'
        }

        It "reapplique les reglages .ini declares dans ArkPreStartIniSettings avant le demarrage" {
            $cfg = New-ArkCfg
            $cfg | Add-Member -NotePropertyName ArkPreStartIniSettings -NotePropertyValue @(
                [PSCustomObject]@{ File = 'GameUserSettings'; Section = 'SuperSpyglassPlus'; Key = 'DisableNightVision'; Value = 'true' },
                [PSCustomObject]@{ File = 'GameUserSettings'; Section = 'SuperSpyglassPlus'; Key = 'DisablePredatorVision'; Value = 'true' },
                [PSCustomObject]@{ File = 'GameUserSettings'; Section = 'SuperSpyglassPlus'; Key = 'DisableOutlineMode'; Value = 'true' }
            )
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'SuperSpyglassPlus' -Key 'DisableNightVision' -Value 'false'
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'SuperSpyglassPlus' -Key 'DisablePredatorVision' -Value 'false'
            Set-GdSIniKeyValue -Path $cfg.SettingsIniPath -Section 'SuperSpyglassPlus' -Key 'DisableOutlineMode' -Value 'false'

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'DisableNightVision' | Should Be 'true'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'DisablePredatorVision' | Should Be 'true'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'DisableOutlineMode' | Should Be 'true'
        }
    }

    Context 'Mode RawCommandLine (rejeu d une commande capturee)' {

        It "renvoie la ligne capturee telle quelle et ne pre-seme PAS le .ini" {
            $cfg = New-ArkCfg -RawCommandLine 'TheIsland?SessionName="Prod" -port=7777 -RCONPort=27020'
            $result = Invoke-ArkStartCommand

            $result.Arguments | Should Be 'TheIsland?SessionName="Prod" -port=7777 -RCONPort=27020'
            # Aucun pre-seed : le .ini ne doit pas avoir ete cree.
            (Test-Path -LiteralPath $cfg.SettingsIniPath) | Should Be $false
        }
    }

    Context 'Garde-fou champ manquant' {

        It "leve une exception si MapName est absent (et pas de RawCommandLine)" {
            New-ArkCfg -NoMap | Out-Null
            { Invoke-ArkStartCommand } | Should Throw
        }
    }
}

Describe 'GdSJeuxCore - mods CurseForge ARK (installation manuelle par ID/activation)' {

    <# Pas de recherche integree (contrairement a Rust/umod.org) : l'API de recherche CurseForge
       (/v1/mods/search) exige une cle "3rd party" approuvee manuellement par l'equipe Overwolf
       (formulaire + 48-72h, voir support.curseforge.com) - une cle "CurseForge for Studios"
       auto-generee sur console.curseforge.com renvoie 403 (confirme par l'utilisateur le
       2026-09-14). L'utilisateur trouve le mod lui-meme sur curseforge.com et colle son ID
       numerique dans GdS - voir Install-GdSArkMod ci-dessous, deja suffisant pour ce flux. #>

    # Garde-fou obligatoire (incident reel 2026-09-11 sur le serveur "Island") : jamais de test qui
    # touche a Save-GdSConfig sans le mocker - Save-GdSConfig ecrit sur le profil ACTIF reel (voir
    # Get-GdSActiveServerConfigPath), pas sur un fichier de test.
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }

    function New-ArkModsCfg {
        $dir = Join-Path $global:ArkTestRoot ("mods_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [PSCustomObject]@{ ServerDir = $dir; Mods = @(); DisabledMods = @() }
    }

    Context 'Install-GdSArkMod / Get-GdSArkInstalledMods' {
        It "ajoute l'ID au champ Mods (actif) et memorise Nom/Url dans le cache local" {
            $cfg = New-ArkModsCfg
            $added = Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Super Structures' -Url 'https://www.curseforge.com/ark-survival-ascended/mods/super-structures'
            $added | Should Be $true
            $cfg.Mods | Should Be @('930879')

            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)
            $installed.Count | Should Be 1
            $installed[0].Name | Should Be 'Super Structures'
            $installed[0].Enabled | Should Be $true
        }

        It "ne duplique pas un ID deja installe (actif ou desactive)" {
            $cfg = New-ArkModsCfg
            Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Mod A' | Out-Null
            $secondAttempt = Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Mod A (encore)'
            $secondAttempt | Should Be $false
            @($cfg.Mods).Count | Should Be 1
        }

        It "affiche l'ID brut comme Nom si aucune entree cache n'existe (ID ajoute a la main)" {
            $cfg = New-ArkModsCfg
            $cfg.Mods = @('999999')
            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)
            $installed[0].Name | Should Be '999999'
        }

        It "renvoie un objet par mod pour alimenter correctement la grille UI" {
            $cfg = New-ArkModsCfg
            $cfg.Mods = @('935408', '928501')
            Save-GdSArkModsCache -Cfg $cfg -Cache @{
                '935408' = @{ Name = 'Der Dino Finder'; Url = '' }
                '928501' = @{ Name = 'Solo Farm Mod'; Url = '' }
            }

            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)

            $installed.Count | Should Be 2
            @($installed | Select-Object -ExpandProperty Id) | Should Be @('935408', '928501')
            @($installed | Select-Object -ExpandProperty Name) | Should Be @('Der Dino Finder', 'Solo Farm Mod')
        }

        It "lit les noms et URLs depuis le library.json local des mods deja telecharges" {
            $cfg = New-ArkModsCfg
            $cfg.Mods = @('935408')
            $libraryDir = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\ShooterGame\ModsUserData\83374'
            New-Item -ItemType Directory -Path $libraryDir -Force | Out-Null
            @{
                installedMods = @(
                    @{
                        details = @{
                            iD = 935408
                            name = 'Der Dino Finder'
                            links = @{ websiteUrl = 'https://www.curseforge.com/ark-survival-ascended/mods/der-dino-finder' }
                        }
                    }
                )
            } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $libraryDir 'library.json') -Encoding UTF8

            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)

            $installed[0].Name | Should Be 'Der Dino Finder'
            $installed[0].Url | Should Be 'https://www.curseforge.com/ark-survival-ascended/mods/der-dino-finder'
        }

        It "prefere le library.json quand le cache local ne contient que l'ID comme nom" {
            $cfg = New-ArkModsCfg
            $cfg.Mods = @('928708')
            Save-GdSArkModsCache -Cfg $cfg -Cache @{ '928708' = @{ Name = '928708'; Url = '' } }
            $libraryDir = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\ShooterGame\ModsUserData\83374'
            New-Item -ItemType Directory -Path $libraryDir -Force | Out-Null
            @{
                installedMods = @(
                    @{
                        details = @{
                            iD = 928708
                            name = 'Level Testing Mod'
                            links = @{ websiteUrl = 'https://www.curseforge.com/ark-survival-ascended/mods/level-testing-mod' }
                        }
                    }
                )
            } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $libraryDir 'library.json') -Encoding UTF8

            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)

            $installed[0].Name | Should Be 'Level Testing Mod'
            $installed[0].Url | Should Be 'https://www.curseforge.com/ark-survival-ascended/mods/level-testing-mod'
        }

        It "auto-reprend le nom du library.json quand on installe par ID sans saisir de nom" {
            $cfg = New-ArkModsCfg
            $libraryDir = Join-Path $cfg.ServerDir 'ShooterGame\Binaries\Win64\ShooterGame\ModsUserData\83374'
            New-Item -ItemType Directory -Path $libraryDir -Force | Out-Null
            @{
                installedMods = @(
                    @{
                        details = @{
                            iD = 940022
                            name = 'Pull It!'
                            links = @{ websiteUrl = 'https://www.curseforge.com/ark-survival-ascended/mods/pull-it' }
                        }
                    }
                )
            } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $libraryDir 'library.json') -Encoding UTF8

            $added = Install-GdSArkMod -Cfg $cfg -Id '940022'

            $added | Should Be $true
            $cache = Get-GdSArkModsCache -Cfg $cfg
            $cache['940022'].Name | Should Be 'Pull It!'
            $cache['940022'].Url | Should Be 'https://www.curseforge.com/ark-survival-ascended/mods/pull-it'
        }

        It "n'ecrit pas le numero comme nom dans le cache si le mod est encore inconnu" {
            $cfg = New-ArkModsCfg

            $added = Install-GdSArkMod -Cfg $cfg -Id '123456789'

            $added | Should Be $true
            $cachePath = Get-GdSArkModsCachePath -Cfg $cfg
            Test-Path -LiteralPath $cachePath | Should Be $false
            $installed = @(Get-GdSArkInstalledMods -Cfg $cfg)
            $installed[0].Name | Should Be '123456789'
        }
    }

    Context 'Set-GdSArkModEnabled' {
        It "deplace un ID de Mods (actif) vers DisabledMods quand on le desactive" {
            $cfg = New-ArkModsCfg
            Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Mod A' | Out-Null

            Set-GdSArkModEnabled -Cfg $cfg -Id '930879' -Enabled $false

            $cfg.Mods | Should BeNullOrEmpty
            $cfg.DisabledMods | Should Be @('930879')
        }

        It "deplace un ID de DisabledMods vers Mods quand on le reactive" {
            $cfg = New-ArkModsCfg
            Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Mod A' | Out-Null
            Set-GdSArkModEnabled -Cfg $cfg -Id '930879' -Enabled $false

            Set-GdSArkModEnabled -Cfg $cfg -Id '930879' -Enabled $true

            $cfg.Mods | Should Be @('930879')
            $cfg.DisabledMods | Should BeNullOrEmpty
        }
    }

    Context 'Remove-GdSArkMod' {
        It "retire l'ID des deux listes et du cache" {
            $cfg = New-ArkModsCfg
            Install-GdSArkMod -Cfg $cfg -Id '930879' -Name 'Mod A' | Out-Null

            Remove-GdSArkMod -Cfg $cfg -Id '930879'

            $cfg.Mods | Should BeNullOrEmpty
            $cfg.DisabledMods | Should BeNullOrEmpty
            @(Get-GdSArkInstalledMods -Cfg $cfg).Count | Should Be 0
        }
    }

    Context 'GetStartCommand - mirroir ActiveMods dans le .ini' {
        It "ecrit ActiveMods sous [ServerSettings] a partir du champ Mods" {
            $cfg = New-ArkCfg
            $cfg | Add-Member -NotePropertyName Mods -NotePropertyValue @('930879', '12345') -Force

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ActiveMods' | Should Be '930879,12345'
        }

        It "ecrit SessionName et MaxPlayers dans les sections .ini lues par ARK" {
            $cfg = New-ArkCfg
            $cfg | Add-Member -NotePropertyName SessionName -NotePropertyValue 'MonServeur,CLUSTER,SHOP Test' -Force
            $cfg | Add-Member -NotePropertyName MaxPlayers -NotePropertyValue 42 -Force

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'SessionName' | Should Be 'MonServeur,CLUSTER,SHOP Test'
            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'MaxPlayers' | Should Be '42'
        }

        It "ecrit ActiveMods vide quand aucun mod n'est actif" {
            $cfg = New-ArkCfg

            Invoke-ArkStartCommand | Out-Null

            Read-GdSIniKeyValue -Path $cfg.SettingsIniPath -Key 'ActiveMods' | Should Be ''
        }
    }
}

Describe 'GdSJeuxCore - assistant Game.ini ARK (stacks et stats)' {

    Context 'ConfigOverrideItemMaxQuantity' {
        It "ajoute une regle de stack dans la section ShooterGameMode si elle n'existe pas" {
            $text = "[/Script/ShooterGame.ShooterGameMode]`r`nPerLevelStatsMultiplier_Player[0]=5.0"

            $updated = Set-GdSArkStackOverrideText -Text $text -ItemClassString 'PrimalItemResource_ElementShard_C' -MaxItemQuantity 10000

            $updated | Should Match 'ConfigOverrideItemMaxQuantity=\(ItemClassString="PrimalItemResource_ElementShard_C",Quantity=\(MaxItemQuantity=10000,bIgnoreMultiplier=True\)\)'
            ($updated -split "`r?`n")[0] | Should Be '[/Script/ShooterGame.ShooterGameMode]'
        }

        It "remplace la regle existante du meme item au lieu de la dupliquer" {
            $text = @(
                '[/Script/ShooterGame.ShooterGameMode]'
                'ConfigOverrideItemMaxQuantity=(ItemClassString="PrimalItemResource_Wood_C",Quantity=(MaxItemQuantity=1000,bIgnoreMultiplier=True))'
                'ConfigOverrideItemMaxQuantity=(ItemClassString="PrimalItemResource_Stone_C",Quantity=(MaxItemQuantity=1000,bIgnoreMultiplier=True))'
            ) -join "`r`n"

            $updated = Set-GdSArkStackOverrideText -Text $text -ItemClassString 'PrimalItemResource_Wood_C' -MaxItemQuantity 10000

            ([regex]::Matches($updated, 'PrimalItemResource_Wood_C')).Count | Should Be 1
            $updated | Should Match 'PrimalItemResource_Wood_C",Quantity=\(MaxItemQuantity=10000,bIgnoreMultiplier=True\)'
            $updated | Should Match 'PrimalItemResource_Stone_C'
        }
    }

    Context 'PerLevelStatsMultiplier' {
        It "ajoute un multiplicateur de stat avec index lisible" {
            $updated = Set-GdSArkStatMultiplierText -Text '' -Prefix 'PerLevelStatsMultiplier_Player' -Index 10 -Multiplier 3.0

            $updated | Should Match '\[/Script/ShooterGame\.ShooterGameMode\]'
            $updated | Should Match 'PerLevelStatsMultiplier_Player\[10\]=3'
        }

        It "remplace une stat existante sans toucher aux autres index" {
            $text = @(
                '[/Script/ShooterGame.ShooterGameMode]'
                'PerLevelStatsMultiplier_DinoTamed_Add[7]=30.0'
                'PerLevelStatsMultiplier_DinoTamed_Add[8]=1.0'
            ) -join "`r`n"

            $updated = Set-GdSArkStatMultiplierText -Text $text -Prefix 'PerLevelStatsMultiplier_DinoTamed_Add' -Index 8 -Multiplier 1.35

            ([regex]::Matches($updated, 'PerLevelStatsMultiplier_DinoTamed_Add\[8\]')).Count | Should Be 1
            $updated | Should Match 'PerLevelStatsMultiplier_DinoTamed_Add\[8\]=1.35'
            $updated | Should Match 'PerLevelStatsMultiplier_DinoTamed_Add\[7\]=30.0'
        }
    }

    Context 'Catalogues d aide' {
        It "charge le catalogue etendu des objets empilables et l'index de resistance" {
            $items = @(Get-GdSArkStackableItemCatalog)
            @($items | Where-Object { $_.ClassString -eq 'PrimalItemResource_ElementShard_C' }).Count | Should Be 1
            $items.Count | Should BeGreaterThan 700

            $stats = @(Get-GdSArkStatIndexCatalog)
            ($stats | Where-Object { $_.Index -eq 10 }).LabelFr | Should Be 'Resistance'
        }

        It "rend les sels cherchables en francais et en anglais dans le catalogue de stacks" {
            $items = @(Get-GdSArkStackableItemCatalog)
            $rawSalt = $items | Where-Object { $_.ClassString -eq 'PrimalItemResource_RawSalt_C' } | Select-Object -First 1
            $preservingSalt = $items | Where-Object { $_.ClassString -eq 'PrimalItemResource_PreservingSalt_C' } | Select-Object -First 1

            $rawSalt.NameFr | Should Be 'Sel brut'
            $rawSalt.SearchText | Should Match 'Raw Salt'
            $rawSalt.SearchText | Should Match 'Sel brut'
            $preservingSalt.NameFr | Should Be 'Sel de conservation'
            $preservingSalt.SearchText | Should Match 'Preserving Salt'
            $preservingSalt.SearchText | Should Match 'Sel de conservation'
        }

        It "charge plus de 600 classes d'engrammes sans doublon" {
            $engrams = @(Get-GdSArkEngramCatalog)
            $engrams.Count | Should BeGreaterThan 600
            @($engrams | Where-Object { $_.EngramClass -eq 'EngramEntry_Campfire_C' }).Count | Should Be 1
            @($engrams.EngramClass | Group-Object | Where-Object Count -gt 1).Count | Should Be 0
        }

        It "expose les noms francais, le texte de recherche et une icone locale pour la galerie" {
            $engrams = @(Get-GdSArkEngramCatalog)
            $door = $engrams | Where-Object { $_.EngramClass -eq 'EngramEntry_AdobeDoor_C' } | Select-Object -First 1

            $door.NameFr | Should Be 'Porte en argile'
            $door.SearchText | Should Match 'Porte en argile'
            $door.SearchText | Should Match 'Adobe Door'
            (Test-Path -LiteralPath $door.IconPath) | Should Be $true
            $door.IconPath | Should Be ([IO.Path]::GetFullPath($door.IconPath))

            Add-Type -AssemblyName PresentationFramework
            $image = New-Object System.Windows.Controls.Image
            $image.DataContext = $door
            [void]$image.SetBinding(
                [System.Windows.Controls.Image]::SourceProperty,
                (New-Object System.Windows.Data.Binding 'IconUri')
            )
            $image.Dispatcher.Invoke(
                [action]{},
                [System.Windows.Threading.DispatcherPriority]::DataBind
            )
            ($null -ne $image.Source) | Should Be $true
            $image.Source.PixelWidth | Should BeGreaterThan 0
        }

        It "propose des reglages absents des ini pour les deux fichiers ARK" {
            $settings = @(Get-GdSArkConfigSettingCatalog)

            $settings.Count | Should BeGreaterThan 300
            @($settings | Where-Object { $_.Compatibility -eq 'Confirmed' }).Count | Should BeGreaterThan 180
            @($settings | Where-Object { $_.File -eq 'Game' }).Count | Should BeGreaterThan 100
            @($settings | Where-Object { $_.File -eq 'GameUserSettings' }).Count | Should BeGreaterThan 200
            @($settings | Where-Object { $_.Key -eq 'BabyMatureSpeedMultiplier' -and $_.File -eq 'Game' }).Count | Should Be 1
            @($settings | Where-Object { $_.Key -eq 'TamingSpeedMultiplier' -and $_.File -eq 'GameUserSettings' }).Count | Should Be 1
            @($settings | Where-Object { $_.Section -eq 'SessionSettings' }).Count | Should BeGreaterThan 0
            @($settings | Where-Object { $_.Key -eq 'TamingSpeedMultiplier' }).SearchText | Should Match 'apprivoisement'
        }

        It "filtre les stacks et reglages deja presents dans les textes ini charges" {
            $gameIni = @(
                '[/Script/ShooterGame.ShooterGameMode]'
                'ConfigOverrideItemMaxQuantity=(ItemClassString="PrimalItemResource_RawSalt_C",Quantity=(MaxItemQuantity=10000,bIgnoreMultiplier=True))'
                'BabyMatureSpeedMultiplier=10.0'
            ) -join "`r`n"
            $gameUserSettings = @(
                '[ServerSettings]'
                'TamingSpeedMultiplier=10.0'
            ) -join "`r`n"

            $missingStacks = @(Get-GdSArkMissingStackableItemCatalog -GameIniText $gameIni)
            @($missingStacks | Where-Object { $_.ClassString -eq 'PrimalItemResource_RawSalt_C' }).Count | Should Be 0
            @($missingStacks | Where-Object { $_.ClassString -eq 'PrimalItemResource_PreservingSalt_C' }).Count | Should Be 1

            $missingSettings = @(Get-GdSArkMissingConfigSettingCatalog -GameUserSettingsText $gameUserSettings -GameIniText $gameIni)
            @($missingSettings | Where-Object { $_.Key -eq 'TamingSpeedMultiplier' -and $_.File -eq 'GameUserSettings' }).Count | Should Be 0
            @($missingSettings | Where-Object { $_.Key -eq 'BabyMatureSpeedMultiplier' -and $_.File -eq 'Game' }).Count | Should Be 0
            @($missingSettings | Where-Object { $_.Key -eq 'EggHatchSpeedMultiplier' -and $_.File -eq 'Game' }).Count | Should Be 1
        }

        It "lit la valeur actuelle d'un reglage simple dans la bonne section" {
            $text = @(
                '[OtherSection]'
                'TamingSpeedMultiplier=2.0'
                '[ServerSettings]'
                'TamingSpeedMultiplier = 15.5'
            ) -join "`r`n"

            (Get-GdSArkIniSettingTextValue -Text $text -Section 'ServerSettings' -Key 'TamingSpeedMultiplier') | Should Be '15.5'
            (Get-GdSArkIniSettingTextValue -Text $text -Section 'ServerSettings' -Key 'MissingSetting') | Should BeNullOrEmpty
        }
    }

    Context 'OverrideNamedEngramEntries' {
        It "desactive un engramme dans la section ShooterGameMode" {
            $updated = Set-GdSArkEngramHiddenText -Text '' -EngramClassName 'EngramEntry_Campfire_C'

            $updated | Should Match '\[/Script/ShooterGame\.ShooterGameMode\]'
            $updated | Should Match 'OverrideNamedEngramEntries=\(EngramClassName="EngramEntry_Campfire_C",EngramHidden=True\)'
        }

        It "remplace une restriction existante sans la dupliquer" {
            $text = @(
                '[/Script/ShooterGame.ShooterGameMode]'
                'OverrideNamedEngramEntries=(EngramClassName="EngramEntry_Campfire_C",EngramHidden=False,EngramPointsCost=3)'
            ) -join "`r`n"

            $updated = Set-GdSArkEngramHiddenText -Text $text -EngramClassName 'EngramEntry_Campfire_C'

            ([regex]::Matches($updated, 'EngramEntry_Campfire_C')).Count | Should Be 1
            $updated | Should Match 'EngramHidden=True'
        }

        It "retire seulement la restriction de l'engramme choisi" {
            $text = @(
                '[/Script/ShooterGame.ShooterGameMode]'
                'OverrideNamedEngramEntries=(EngramClassName="EngramEntry_Campfire_C",EngramHidden=True)'
                'OverrideNamedEngramEntries=(EngramClassName="EngramEntry_StoneHatchet_C",EngramHidden=True)'
            ) -join "`r`n"

            $updated = Remove-GdSArkEngramOverrideText -Text $text -EngramClassName 'EngramEntry_Campfire_C'

            $updated | Should Not Match 'EngramEntry_Campfire_C'
            $updated | Should Match 'EngramEntry_StoneHatchet_C'
        }
    }
}

# Nettoyage
Remove-Item -LiteralPath $global:ArkTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name ArkTestRoot, ArkCfg -Scope Global -ErrorAction SilentlyContinue
