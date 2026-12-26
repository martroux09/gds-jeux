#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-DamageWatch[-<Serveur>]".
# Repere les tentatives de degats depassant les seuils PalDefender et applique l'escalade :
# 1re fois = avertissement dans le jeu, 2e fois = exclusion, 3e fois = bannissement temporaire.
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'damagewatch.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $count = Watch-PalDamageExploits
    if ($count -gt 0) { Write-Log "$count action(s) d'escalade traitee(s)." }
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
