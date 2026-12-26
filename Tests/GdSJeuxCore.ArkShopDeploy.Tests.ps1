<#
  Tests Pester - deploiement du catalogue boutique (ArkShopTest) sur les 10 maps ARK de prod.

  Demande utilisateur (2026-09-14) : arreter les 10 maps, copier le config.json d'ArkShopTest vers
  chacune, puis les redemarrer - et si UNE map echoue a s'arreter, annuler completement (relancer
  celles deja arretees, ne toucher AUCUN fichier). Perimetre de la copie elargi le 2026-09-29 :
  d'abord ShopItems seul, puis Kits et les points par temps de jeu, puis enfin l'integralite du
  fichier (voir Sync-GdSArkShopToMap).

  Sync-GdSArkShopToMap / Get-GdSArkShopConfigPath / Backup-GdSArkShopConfig sont testes contre de
  vrais fichiers temporaires (logique pure, aucun risque). Deploy-GdSArkShopToAllMaps orchestre
  Stop-GdSServerFor/Start-GdSServerFor/Get-GdSServerNamesForGame/Get-GdSServersRegistry/
  Get-GdSConfigFor - tous mockes ici pour verifier les DEUX chemins critiques (succes complet, et
  annulation sur echec d'arret) sans jamais toucher un vrai processus.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:ArkShopTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSArkShopTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ArkShopTestRoot -Force | Out-Null

function New-ArkShopConfigFile {
    param([string]$Dir, [hashtable]$ShopItems = @{ i1 = @{ price = 10 } }, [hashtable]$ExtraKeys = @{ Currency = 'Points' })
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $obj = [ordered]@{}
    foreach ($k in $ExtraKeys.Keys) { $obj[$k] = $ExtraKeys[$k] }
    $obj['ShopItems'] = $ShopItems
    $path = Join-Path $Dir 'config.json'
    ($obj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $path -Encoding utf8
    $path
}

Describe 'GdSJeuxCore - Get-GdSArkShopConfigPath / Backup-GdSArkShopConfig' {
    It "construit le chemin standard sous ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop\config.json" {
        Get-GdSArkShopConfigPath -ServerDir 'C:\Server\center\center' | Should Be 'C:\Server\center\center\ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop\config.json'
    }

    It "cree une copie horodatee dans config-backups a cote du fichier" {
        $dir = Join-Path $global:ArkShopTestRoot ("backup_" + [guid]::NewGuid().ToString('N'))
        $configPath = New-ArkShopConfigFile -Dir $dir

        $backupPath = Backup-GdSArkShopConfig -ConfigPath $configPath

        Split-Path -Parent $backupPath | Should Be (Join-Path $dir 'config-backups')
        (Get-Content -LiteralPath $backupPath -Raw) | Should Be (Get-Content -LiteralPath $configPath -Raw)
    }
}

Describe 'GdSJeuxCore - Sync-GdSArkShopToMap' {
    # Perimetre elargi le 2026-09-29 : remplacement complet du fichier (plus une fusion champ par
    # champ) - verifie empiriquement que rien dans config.json n'est reellement propre a une map
    # (voir le commentaire de la fonction). Un champ present UNIQUEMENT sur la cible (MapName) doit
    # donc disparaitre, pas etre preserve.
    It "remplace entierement le contenu de la cible par celui de la source, y compris les champs propres a l'ancienne cible" {
        $sourceDir = Join-Path $global:ArkShopTestRoot ("src_" + [guid]::NewGuid().ToString('N'))
        $targetDir = Join-Path $global:ArkShopTestRoot ("tgt_" + [guid]::NewGuid().ToString('N'))
        $sourcePath = New-ArkShopConfigFile -Dir $sourceDir -ShopItems @{ nouveau = @{ price = 99 } } -ExtraKeys @{ Currency = 'Points' }
        $targetPath = New-ArkShopConfigFile -Dir $targetDir -ShopItems @{ ancien = @{ price = 5 } } -ExtraKeys @{ Currency = 'Points'; MapName = 'center' }

        Sync-GdSArkShopToMap -SourceConfigPath $sourcePath -TargetConfigPath $targetPath

        $result = Get-Content -LiteralPath $targetPath -Raw | ConvertFrom-Json
        $result.ShopItems.PSObject.Properties.Name | Should Be 'nouveau'
        $result.ShopItems.nouveau.price | Should Be 99
        $result.PSObject.Properties['MapName'] | Should Be $null
        (Get-Content -LiteralPath $targetPath -Raw) | Should Be (Get-Content -LiteralPath $sourcePath -Raw)
    }

    It "sauvegarde la cible avant de l'ecraser" {
        $sourceDir = Join-Path $global:ArkShopTestRoot ("src_" + [guid]::NewGuid().ToString('N'))
        $targetDir = Join-Path $global:ArkShopTestRoot ("tgt_" + [guid]::NewGuid().ToString('N'))
        $sourcePath = New-ArkShopConfigFile -Dir $sourceDir
        $targetPath = New-ArkShopConfigFile -Dir $targetDir

        Sync-GdSArkShopToMap -SourceConfigPath $sourcePath -TargetConfigPath $targetPath

        (Get-ChildItem (Join-Path $targetDir 'config-backups') -Filter '*.json').Count | Should Be 1
    }

    It "leve une exception explicite si le fichier source (ArkShopTest) est introuvable" {
        $targetDir = Join-Path $global:ArkShopTestRoot ("tgt_" + [guid]::NewGuid().ToString('N'))
        $targetPath = New-ArkShopConfigFile -Dir $targetDir
        { Sync-GdSArkShopToMap -SourceConfigPath 'C:\introuvable\config.json' -TargetConfigPath $targetPath } | Should Throw
    }

    It "leve une exception explicite si le fichier cible (map) est introuvable" {
        $sourceDir = Join-Path $global:ArkShopTestRoot ("src_" + [guid]::NewGuid().ToString('N'))
        $sourcePath = New-ArkShopConfigFile -Dir $sourceDir
        { Sync-GdSArkShopToMap -SourceConfigPath $sourcePath -TargetConfigPath 'C:\introuvable\config.json' } | Should Throw
    }

    It "leve une exception explicite et n'ecrit rien si le fichier source contient un JSON invalide" {
        $sourceDir = Join-Path $global:ArkShopTestRoot ("srcbad_" + [guid]::NewGuid().ToString('N'))
        $targetDir = Join-Path $global:ArkShopTestRoot ("tgtbad_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
        $sourcePath = Join-Path $sourceDir 'config.json'
        Set-Content -LiteralPath $sourcePath -Value '{ ceci n est pas du json' -Encoding utf8
        $targetPath = New-ArkShopConfigFile -Dir $targetDir -ShopItems @{ ancien = @{ price = 1 } }
        $before = Get-Content -LiteralPath $targetPath -Raw

        { Sync-GdSArkShopToMap -SourceConfigPath $sourcePath -TargetConfigPath $targetPath } | Should Throw

        (Get-Content -LiteralPath $targetPath -Raw) | Should Be $before
    }

    It "copie aussi Kits et les points par temps de jeu (Default/Premiums/Admins) au complet" {
        $sourceDir = Join-Path $global:ArkShopTestRoot ("srcfull_" + [guid]::NewGuid().ToString('N'))
        $targetDir = Join-Path $global:ArkShopTestRoot ("tgtfull_" + [guid]::NewGuid().ToString('N'))
        $sourceObj = [ordered]@{
            ShopItems = @{ i1 = @{ price = 10 } }
            Kits      = @{ outils = @{ DefaultAmount = 4 } }
            General   = [ordered]@{
                Enabled           = $true
                TimedPointsReward = [ordered]@{
                    Enabled      = $true
                    Interval     = 5
                    StackRewards = $false
                    Groups       = [ordered]@{
                        Default  = @{ Amount = 5 }
                        Premiums = @{ Amount = 15 }
                        Admins   = @{ Amount = 25 }
                    }
                }
            }
        }
        New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
        $sourcePath = Join-Path $sourceDir 'config.json'
        ($sourceObj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $sourcePath -Encoding utf8
        $targetPath = New-ArkShopConfigFile -Dir $targetDir -ShopItems @{ ancien = @{ price = 1 } }

        Sync-GdSArkShopToMap -SourceConfigPath $sourcePath -TargetConfigPath $targetPath

        $result = Get-Content -LiteralPath $targetPath -Raw | ConvertFrom-Json
        $result.Kits.outils.DefaultAmount | Should Be 4
        $result.General.TimedPointsReward.Groups.Default.Amount | Should Be 5
        $result.General.TimedPointsReward.Groups.Premiums.Amount | Should Be 15
        $result.General.TimedPointsReward.Groups.Admins.Amount | Should Be 25
        $result.General.TimedPointsReward.Interval | Should Be 5
    }
}

Describe 'GdSJeuxCore - Deploy-GdSArkShopToAllMaps (orchestration mockee)' {

    # $global:ArkShopMapNames / $global:ArkShopTestServerDir plutot que des parametres de fonction
    # d'aide ou des variables $script: : un scriptblock -MockWith de Pester s'execute dans le
    # contexte du MODULE cible (GdSJeuxCore), pas dans la portee du fichier de test - $script:
    # a l'interieur du mock pointait donc vers la portee du module, pas celle du test (bug reel
    # rencontre en ecrivant ce test - $script:ArkShopTestServerDir revenait vide dans le mock).
    # Seule une variable $global: est lue correctement des deux cotes.
    It "arrete puis redemarre les 10 maps et copie ShopItems sur chacune quand tout reussit" {
        $global:ArkShopMapNames = 1..10 | ForEach-Object { "map$_" }
        $global:ArkShopTestServerDir = Join-Path $global:ArkShopTestRoot ("shoptest_" + [guid]::NewGuid().ToString('N'))
        New-ArkShopConfigFile -Dir (Join-Path $global:ArkShopTestServerDir 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop') -ShopItems @{ nouveau = @{ price = 42 } } | Out-Null
        foreach ($m in $global:ArkShopMapNames) {
            New-ArkShopConfigFile -Dir (Join-Path (Join-Path $global:ArkShopTestRoot $m) 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop') -ShopItems @{ ancien = @{ price = 1 } } | Out-Null
        }

        Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { param($Game) $global:ArkShopMapNames }
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Servers = @([PSCustomObject]@{ Name = 'ArkShopTest' }) }
        }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            $dir = if ($ServerName -eq 'ArkShopTest') { $global:ArkShopTestServerDir } else { Join-Path $global:ArkShopTestRoot $ServerName }
            [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $dir } }
        }
        Mock -CommandName Suspend-GdSAutomationTasksFor -ModuleName GdSJeuxCore -MockWith { @() }
        Mock -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, [switch]$Graceful, $WaitSeconds, $Message) [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'arrete' } }
        Mock -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'demarre' } }

        $result = Deploy-GdSArkShopToAllMaps

        $result.Success | Should Be $true
        $result.Servers.Count | Should Be 10
        ($result.Servers | Where-Object { -not $_.SyncSuccess }).Count | Should Be 0
        Assert-MockCalled -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -Times 10 -Exactly
        Assert-MockCalled -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -Times 10 -Exactly

        # Verifie reellement le contenu copie sur une map au hasard.
        $checkPath = Join-Path (Join-Path $global:ArkShopTestRoot 'map5') 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop\config.json'
        $checked = Get-Content -LiteralPath $checkPath -Raw | ConvertFrom-Json
        $checked.ShopItems.PSObject.Properties.Name | Should Be 'nouveau'
    }

    It "annule tout (relance les deja-arretees, ne copie rien) si une map echoue a s'arreter" {
        $global:ArkShopMapNames = @('mapA', 'mapB', 'mapC')
        $global:ArkShopTestServerDir = Join-Path $global:ArkShopTestRoot ("shoptest_" + [guid]::NewGuid().ToString('N'))
        New-ArkShopConfigFile -Dir (Join-Path $global:ArkShopTestServerDir 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop') -ShopItems @{ nouveau = @{ price = 42 } } | Out-Null
        $originalContents = @{}
        foreach ($m in $global:ArkShopMapNames) {
            $p = New-ArkShopConfigFile -Dir (Join-Path (Join-Path $global:ArkShopTestRoot $m) 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop') -ShopItems @{ ancien = @{ price = 1 } }
            $originalContents[$m] = Get-Content -LiteralPath $p -Raw
        }

        Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { param($Game) $global:ArkShopMapNames }
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Servers = @([PSCustomObject]@{ Name = 'ArkShopTest' }) }
        }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            $dir = if ($ServerName -eq 'ArkShopTest') { $global:ArkShopTestServerDir } else { Join-Path $global:ArkShopTestRoot $ServerName }
            [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $dir } }
        }
        Mock -CommandName Suspend-GdSAutomationTasksFor -ModuleName GdSJeuxCore -MockWith { @() }
        # mapA et mapB s'arretent, mapC echoue - la boucle doit s'arreter la et ne jamais atteindre
        # un eventuel 4e serveur.
        Mock -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName, [switch]$Graceful, $WaitSeconds, $Message)
            if ($ServerName -eq 'mapC') { [PSCustomObject]@{ ServerName = $ServerName; Success = $false; Message = 'bloque' } }
            else { [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'arrete' } }
        }
        Mock -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ ServerName = $ServerName; Success = $true; Message = 'demarre' } }

        $result = Deploy-GdSArkShopToAllMaps

        $result.Success | Should Be $false
        # Comptages par ParameterFilter plutot qu'un total agrege : Assert-MockCalled cumule les
        # appels de TOUS les It precedents du meme Describe en Pester 3.4 (meme piege deja rencontre
        # et documente ailleurs dans ce projet), un total exact serait pollue par le test precedent.
        Assert-MockCalled -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapA' } -Times 1 -Exactly
        Assert-MockCalled -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapB' } -Times 1 -Exactly
        Assert-MockCalled -CommandName Stop-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapC' } -Times 1 -Exactly
        Assert-MockCalled -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapA' } -Times 1 -Exactly
        Assert-MockCalled -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapB' } -Times 1 -Exactly
        Assert-MockCalled -CommandName Start-GdSServerFor -ModuleName GdSJeuxCore -ParameterFilter { $ServerName -eq 'mapC' } -Times 0 -Exactly

        # Aucun config.json de map ne doit avoir change.
        foreach ($m in $global:ArkShopMapNames) {
            $p = Join-Path (Join-Path $global:ArkShopTestRoot $m) 'ShooterGame\Binaries\Win64\ArkApi\Plugins\ArkShop\config.json'
            (Get-Content -LiteralPath $p -Raw) | Should Be $originalContents[$m]
        }
    }
}

# Nettoyage
Remove-Item -LiteralPath $global:ArkShopTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name ArkShopTestRoot -Scope Global -ErrorAction SilentlyContinue
Remove-Variable -Name ArkShopMapNames, ArkShopTestServerDir -Scope Script -ErrorAction SilentlyContinue

