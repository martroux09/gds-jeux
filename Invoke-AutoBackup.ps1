#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-AutoBackup[-<Serveur>]".
# Cree une sauvegarde et purge les sauvegardes plus vieilles que la retention configuree.
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'autobackup.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $invokeResult = Invoke-GdSAutoBackup
    $result = $invokeResult.Backup
    if ($result.Success) {
        Write-Log "Backup OK -> $($result.Path)"
    } else {
        Write-Log "Backup avec erreurs -> $($result.Path) : $($result.Errors -join '; ')"
    }

    Write-Log "Purge des sauvegardes de plus de $($invokeResult.RetentionDays) jours effectuee."
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
