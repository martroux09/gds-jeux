<#
  Run-Tests.ps1 - Tache unique de verification du projet GdSJeux.

  Fait tourner, dans l'ordre :
    1. PSScriptAnalyzer (lint statique) sur GdSJeux.ps1, Modules\, Invoke-*.ps1 et Tests\
    2. Toute la suite Pester du dossier Tests\

  Renvoie un code de sortie non nul si le lint remonte une ERREUR (les Warning n'echouent pas
  par defaut - passer -FailOnWarning pour les rendre bloquants) OU si au moins un test echoue.
  Concu pour un double usage : lancement manuel avant un commit, et etape de CI (voir
  .github\workflows\ci.yml).

  Pester est charge en version EXACTE 3.4.0. C'est indispensable sur les runners GitHub, qui ont
  aussi Pester 5 preinstalle : un Import-Module sans -RequiredVersion recharge sinon la version la
  plus recente et change les regles de portee/decouverte de toute la suite.

  Aucune I/O sur un vrai serveur/service/tache : les tests s'executent au niveau module dans des
  dossiers temporaires jetables (voir l'en-tete de chaque fichier de Tests\).

  Exemples :
    .\Run-Tests.ps1                  # lint + tests, echoue seulement sur erreur de lint ou test rouge
    .\Run-Tests.ps1 -FailOnWarning   # rend aussi les warnings de lint bloquants
    .\Run-Tests.ps1 -SkipLint        # tests seulement
    .\Run-Tests.ps1 -LintTests       # inclut aussi Tests\ dans PSScriptAnalyzer
#>
[CmdletBinding()]
param(
    [switch]$SkipLint,
    [switch]$SkipTests,
    [switch]$FailOnWarning,
    [switch]$LintTests
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$failures = 0

function Write-Section($text) {
    Write-Host ''
    Write-Host ("=== {0} ===" -f $text) -ForegroundColor Cyan
}

# --- 1. Analyse statique (PSScriptAnalyzer) ---------------------------------
if (-not $SkipLint) {
    Write-Section 'PSScriptAnalyzer (lint statique)'
    if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
        Write-Host "PSScriptAnalyzer absent - lint saute. (Install-Module PSScriptAnalyzer -Scope CurrentUser)" -ForegroundColor Yellow
    } else {
        Import-Module PSScriptAnalyzer -ErrorAction Stop
        $targets = @(
            (Join-Path $root 'GdSJeux.ps1'),
            (Join-Path $root 'Modules')
        ) + @(Get-ChildItem -LiteralPath $root -Filter 'Invoke-*.ps1' -File | ForEach-Object { $_.FullName })
        if ($LintTests) {
            $targets += (Join-Path $root 'Tests')
        }
        $analyzerSettings = Join-Path $root 'PSScriptAnalyzerSettings.psd1'

        $results = @()
        foreach ($t in $targets) {
            if (Test-Path -LiteralPath $t) {
                $analyzerArgs = @{
                    Path        = $t
                    Recurse     = $true
                    ErrorAction = 'SilentlyContinue'
                }
                if (Test-Path -LiteralPath $analyzerSettings) {
                    $analyzerArgs.Settings = $analyzerSettings
                }
                $results += Invoke-ScriptAnalyzer @analyzerArgs
            }
        }

        $errors   = @($results | Where-Object { $_.Severity -eq 'Error' })
        $warnings = @($results | Where-Object { $_.Severity -eq 'Warning' })

        if ($results.Count -eq 0) {
            Write-Host 'Aucun probleme signale.' -ForegroundColor Green
        } else {
            $results | Sort-Object Severity, ScriptName, Line |
                Select-Object Severity, ScriptName, Line, RuleName, Message |
                Format-Table -AutoSize | Out-String | Write-Host
        }
        Write-Host ("Lint: {0} erreur(s), {1} avertissement(s)." -f $errors.Count, $warnings.Count)

        if ($errors.Count -gt 0) { $failures++ }
        if ($FailOnWarning -and $warnings.Count -gt 0) { $failures++ }
    }
}

# --- 2. Tests Pester --------------------------------------------------------
if (-not $SkipTests) {
    Write-Section 'Pester (tests unitaires niveau module)'
    $requiredPesterVersion = [version]'3.4.0'
    $matchingPester = @(Get-Module -ListAvailable Pester | Where-Object { $_.Version -eq $requiredPesterVersion })
    if ($matchingPester.Count -eq 0) {
        Write-Host "Pester $requiredPesterVersion absent - tests sautes. (Install-Module Pester -RequiredVersion $requiredPesterVersion -Scope CurrentUser)" -ForegroundColor Yellow
        $failures++
    } else {
        # Retire toute version deja chargee (notamment Pester 5 sur GitHub Actions), puis importe
        # explicitement la version dont la syntaxe et les regles de portee correspondent aux tests.
        Get-Module -Name Pester | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module Pester -RequiredVersion $requiredPesterVersion -Force -ErrorAction Stop
        Write-Host ("Pester utilise: {0}" -f (Get-Module -Name Pester | Select-Object -First 1 -ExpandProperty Version))
        $testsDir = Join-Path $root 'Tests'
        $result = Invoke-Pester -Path $testsDir -PassThru
        if ($result.FailedCount -gt 0) {
            Write-Host ("Tests: {0} echec(s) sur {1}." -f $result.FailedCount, $result.TotalCount) -ForegroundColor Red
            $failures++
        } else {
            Write-Host ("Tests: {0}/{1} verts." -f $result.PassedCount, $result.TotalCount) -ForegroundColor Green
        }
    }
}

# --- Bilan ------------------------------------------------------------------
Write-Section 'Bilan'
if ($failures -eq 0) {
    Write-Host 'OK - tout est vert.' -ForegroundColor Green
    exit 0
} else {
    Write-Host ("ECHEC - {0} etape(s) en erreur." -f $failures) -ForegroundColor Red
    exit 1
}
