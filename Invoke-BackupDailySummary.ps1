#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-BackupSummary[-<Serveur>]".
# Envoie un resume unique (jeu + Discord) confirmant que les sauvegardes automatiques des
# dernieres 24h se sont bien deroulees - remplace les annonces individuelles a chaque sauvegarde.
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'backupsummary.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    Send-GdSBackupDailySummary
    Write-Log "Resume quotidien envoye."
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
