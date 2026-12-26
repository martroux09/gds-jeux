#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-AntiCrash[-<Serveur>]".
# Verifie que le serveur est en ligne ET accessible (processus + API REST), et le
# redemarre automatiquement apres plusieurs echecs consecutifs (voir Watch-GdSAntiCrash).
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'anticrash.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    # API ARK bloquee sur un fichier cache non publie -> demarrage sans l'API ; fichier publie ->
    # API reactivee avec redemarrage annonce (voir Invoke-GdSAsaApiAutoFix).
    $apiFix = $null
    try { $apiFix = Invoke-GdSAsaApiAutoFix } catch { Write-Log "ERREUR API auto: $($_.Exception.Message)" }
    if ($apiFix) {
        Write-Log $apiFix
        return
    }

    $result = Watch-GdSAntiCrash
    if ($result.Action -eq 'Skipped') {
        Write-Log "Verification ignoree : $($result.Reason)"
    } elseif ($result.Action -eq 'Waiting') {
        Write-Log "Echec detecte ($($result.Failures)/$($result.Threshold)) : $($result.Reason)"
    } elseif ($result.Action -eq 'Restarted') {
        Write-Log "REDEMARRAGE AUTOMATIQUE declenche. Cause: $($result.Reason)"
        Write-GdSIncidentLog -Message "Anticrash : redemarrage automatique. Cause : $($result.Reason)"
    }
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
