<#
  Tests Pester - Phase 1 (backups) : creation, integrite et politique de retention.

  Invariant testes (logique de retention, sans toucher a un vrai fichier de sauvegarde) :
    - Les $MinKeep sauvegardes les PLUS RECENTES sont TOUJOURS conservees, meme si elles sont
      plus vieilles que la fenetre de retention (filet de securite : ne jamais se retrouver sans
      aucune sauvegarde a cause de l'age).
    - Parmi les autres (au-dela des $MinKeep plus recentes), seules celles plus vieilles que
      $RetentionDays sont supprimees.

  Get-GdSBackups renvoie deja les entrees triees par Timestamp DECROISSANT (plus recent d'abord) -
  les jeux de test respectent cet ordre. Get-GdSConfig, Get-GdSBackups et Remove-GdSBackup sont
  mockees : aucune vraie sauvegarde, aucun vrai BackupDir n'est lu ou supprime. On verifie
  precisement QUELLES entrees recoivent Remove-GdSBackup (via Assert-MockCalled -ParameterFilter).

  Pester 3.4 : Mock uniquement dans un Describe ; le jeu de donnees renvoye par le mock de
  Get-GdSBackups passe par $global:BkList (le scriptblock -MockWith s'execute dans le scope du
  module sans closure sur les variables locales du test - voir note detaillee dans
  GdSJeuxCore.For.Tests.ps1). BackupDir mocke a $null pour court-circuiter la passe de nettoyage
  des dossiers "jour" vides (hors sujet ici).

  Les tests lourds de New-GdSBackup/Test-GdSBackupIntegrity utilisent uniquement $TestDrive :
  faux dossier source, faux BackupDir et dossier de travail temporaire. Get-GdSConfig,
  Get-GdSGameAdapter, l'espace disque et l'etat serveur sont mockes. La copie du fichier principal,
  le manifeste et le SHA-256 restent reels afin de tester la chaine utile de bout en bout, sans
  lire un profil reel, servers.json ou un dossier de serveur.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function New-Bk {
    <# Fabrique une entree de sauvegarde comme en produirait Get-GdSBackups. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$AgeDays)
    [PSCustomObject]@{
        Path      = $Path
        Timestamp = (Get-Date).AddDays(-1 * $AgeDays)
        Trigger   = 'Auto'
        SizeMB    = 1
    }
}

function Initialize-HeavyBackupCase {
    <# Prepare un mini monde jetable et l'adaptateur qui le decrit. Les objets passent par
       $global: car les MockWith -ModuleName de Pester 3.4 n'ont pas de closure sur le test. #>
    param([Parameter(Mandatory)][string]$Root)

    $sourceDir = Join-Path $Root 'source-world'
    $backupDir = Join-Path $Root 'backups'
    New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    'GDS_VALID_WORLD_PAYLOAD_v1' | Set-Content -LiteralPath (Join-Path $sourceDir 'World.sav') -Encoding UTF8

    $global:HeavyBkCfg = [PSCustomObject]@{
        TestSourceDir = $sourceDir
        BackupDir     = $backupDir
        Backup7Zip    = [PSCustomObject]@{ Enabled = $false; SevenZipPath = $null }
        Announcements = [PSCustomObject]@{ AnnounceBackups = $false }
    }
    $global:HeavyBkAdapterCallCount = 0
    $global:HeavyBkAdapter = @{
        GetWorldSaveFiles = {
            param($cfg)
            $global:HeavyBkAdapterCallCount++
            [PSCustomObject]@{
                SourceDir        = $cfg.TestSourceDir
                MainFiles        = @('World.sav')
                PlayerFilesDir   = $null
                PlayerFilesFilter = @('*.sav')
            }
        }
        # La corruption testee plus bas reste structurellement valide : seul le hash doit la
        # detecter, ce qui distingue bien le controle SHA-256 du validateur de format.
        TestSaveFileValid = {
            param($path)
            (Test-Path -LiteralPath $path -PathType Leaf) -and ((Get-Item -LiteralPath $path).Length -gt 0)
        }
    }
    $global:HeavyBkUseTempWork = $false
    $global:HeavyBkTempWorkPath = $null
}

function New-HeavyBackupTempWorkingCopy {
    <# Simule le dossier extrait d'une archive par Get-GdSBackupWorkingFolder. #>
    param(
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string]$Root
    )

    $work = Join-Path $Root 'temporary-extracted-work'
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $BackupPath 'World.sav') -Destination (Join-Path $work 'World.sav') -Force
    $global:HeavyBkTempWorkPath = $work
    $global:HeavyBkUseTempWork = $true
    $work
}

Describe 'GdSJeuxCore - New-GdSBackup et Test-GdSBackupIntegrity' {

    Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:HeavyBkCfg }
    Mock -CommandName Get-GdSGameAdapter -ModuleName GdSJeuxCore -MockWith { $global:HeavyBkAdapter }
    Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'HeavyBackupTest' }
    Mock -CommandName Get-GdSBackupDriveFreeBytes -ModuleName GdSJeuxCore -MockWith { param($Path) 5GB }
    Mock -CommandName Get-GdSServerStatus -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $true } }
    Mock -CommandName Get-GdSBackupWorkingFolder -ModuleName GdSJeuxCore -MockWith {
        param($EntryPath)
        if ($global:HeavyBkUseTempWork) {
            return [PSCustomObject]@{ Path = $global:HeavyBkTempWorkPath; IsTemp = $true }
        }
        [PSCustomObject]@{ Path = $EntryPath; IsTemp = $false }
    }

    BeforeEach {
        $global:HeavyBkCaseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $global:HeavyBkCaseRoot -Force | Out-Null
        Initialize-HeavyBackupCase -Root $global:HeavyBkCaseRoot
    }

    It "cree la sauvegarde via l'adaptateur avec manifeste et hash SHA-256 reels" {
        $result = New-GdSBackup -Trigger Auto

        $result.Success | Should Be $true
        (Test-Path -LiteralPath $result.Path -PathType Container) | Should Be $true
        $global:HeavyBkAdapterCallCount | Should Be 1
        Assert-MockCalled -CommandName Get-GdSGameAdapter -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It

        $sourceFile = Join-Path $global:HeavyBkCfg.TestSourceDir 'World.sav'
        $backupFile = Join-Path $result.Path 'World.sav'
        (Test-Path -LiteralPath $backupFile -PathType Leaf) | Should Be $true

        $manifestPath = Get-GdSBackupManifestPath -EntryPath $result.Path
        (Test-Path -LiteralPath $manifestPath -PathType Leaf) | Should Be $true
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $recordedHash = $manifest.MainFileHashes.PSObject.Properties['World.sav'].Value
        $sourceHash = (Get-FileHash -LiteralPath $sourceFile -Algorithm SHA256).Hash
        $backupHash = (Get-FileHash -LiteralPath $backupFile -Algorithm SHA256).Hash

        $manifest.Trigger | Should Be 'Auto'
        $manifest.ServerWasRunning | Should Be $true
        $manifest.PlayersFileCount | Should Be 0
        $backupHash | Should Be $sourceHash
        $recordedHash | Should Be $backupHash
    }

    It "valide une sauvegarde intacte depuis un dossier de travail temporaire et le nettoie" {
        $created = New-GdSBackup -Trigger Auto
        $work = New-HeavyBackupTempWorkingCopy -BackupPath $created.Path -Root $global:HeavyBkCaseRoot

        $integrity = Test-GdSBackupIntegrity -BackupPath $created.Path -Deep

        $integrity.Valid | Should Be $true
        @($integrity.Issues).Count | Should Be 0
        (Test-Path -LiteralPath $work) | Should Be $false
        Assert-MockCalled -CommandName Get-GdSBackupWorkingFolder -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }

    It "detecte par le hash une corruption survenue apres creation du manifeste" {
        $created = New-GdSBackup -Trigger Auto
        $work = New-HeavyBackupTempWorkingCopy -BackupPath $created.Path -Root $global:HeavyBkCaseRoot
        Add-Content -LiteralPath (Join-Path $work 'World.sav') -Value 'CORRUPTION_APRES_MANIFESTE' -Encoding UTF8

        $integrity = Test-GdSBackupIntegrity -BackupPath $created.Path

        $integrity.Valid | Should Be $false
        @($integrity.Issues).Count | Should Be 1
        ($integrity.Issues -join ' ') | Should Match 'hash different de celui enregistre'
        ($integrity.Issues -join ' ') | Should Not Match 'invalide/tronque'
        (Test-Path -LiteralPath $work) | Should Be $false
    }
}

Describe 'GdSJeuxCore - Remove-ExpiredGdSBackups (politique de retention)' {

    Mock -CommandName Get-GdSConfig   -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BackupDir = $null } }
    Mock -CommandName Get-GdSBackups  -ModuleName GdSJeuxCore -MockWith { $global:BkList }
    Mock -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -MockWith { param($BackupPath) }

    It "supprime les entrees plus vieilles que la retention AU-DELA des MinKeep plus recentes" {
        # Ordre decroissant (plus recent d'abord), comme Get-GdSBackups :
        # 0j, 1j, 2j gardees par MinKeep=3 ; puis 5j (< 7j -> garde), 10j et 20j (> 7j -> supprime).
        $global:BkList = @(
            (New-Bk -Path 'B_0j'  -AgeDays 0),
            (New-Bk -Path 'B_1j'  -AgeDays 1),
            (New-Bk -Path 'B_2j'  -AgeDays 2),
            (New-Bk -Path 'B_5j'  -AgeDays 5),
            (New-Bk -Path 'B_10j' -AgeDays 10),
            (New-Bk -Path 'B_20j' -AgeDays 20)
        )

        Remove-ExpiredGdSBackups -RetentionDays 7 -MinKeep 3

        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $BackupPath -eq 'B_10j' }
        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $BackupPath -eq 'B_20j' }
        # Conservees : les 3 plus recentes (MinKeep) + la 5j (dans la fenetre de retention).
        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It -ParameterFilter { $BackupPath -eq 'B_0j' }
        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It -ParameterFilter { $BackupPath -eq 'B_5j' }
    }

    It "ne supprime RIEN quand MinKeep couvre toutes les sauvegardes, meme tres vieilles" {
        $global:BkList = @(
            (New-Bk -Path 'V1' -AgeDays 30),
            (New-Bk -Path 'V2' -AgeDays 40),
            (New-Bk -Path 'V3' -AgeDays 50)
        )

        Remove-ExpiredGdSBackups -RetentionDays 7 -MinKeep 3

        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It "ne supprime RIEN quand il y a moins de sauvegardes que MinKeep" {
        $global:BkList = @(
            (New-Bk -Path 'S1' -AgeDays 100),
            (New-Bk -Path 'S2' -AgeDays 200)
        )

        Remove-ExpiredGdSBackups -RetentionDays 7 -MinKeep 3

        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It "supprime toutes les entrees anciennes au-dela de MinKeep quand elles depassent la retention" {
        $global:BkList = @(
            (New-Bk -Path 'R0' -AgeDays 0),
            (New-Bk -Path 'R1' -AgeDays 8),
            (New-Bk -Path 'R2' -AgeDays 9),
            (New-Bk -Path 'R3' -AgeDays 10)
        )

        Remove-ExpiredGdSBackups -RetentionDays 7 -MinKeep 1

        # MinKeep=1 garde R0 ; R1/R2/R3 (>7j) sont toutes supprimees.
        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 3 -Exactly -Scope It
        Assert-MockCalled -CommandName Remove-GdSBackup -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It -ParameterFilter { $BackupPath -eq 'R0' }
    }
}

Remove-Variable -Name BkList -Scope Global -ErrorAction SilentlyContinue
Remove-Variable -Name HeavyBkCfg,HeavyBkAdapter,HeavyBkAdapterCallCount,HeavyBkUseTempWork,HeavyBkTempWorkPath,HeavyBkCaseRoot -Scope Global -ErrorAction SilentlyContinue
