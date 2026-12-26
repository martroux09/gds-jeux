#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-CheatWatch[-<Serveur>]".
# Repere les nouvelles lignes du journal PalDefender indiquant une triche detectee et les
# transfere sur Discord (best-effort, PalDefender n'a pas d'integration Discord native).
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'cheatwatch.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $count = Watch-PalDefenderCheats
    if ($count -gt 0) { Write-Log "$count alerte(s) de triche envoyee(s) sur Discord." }
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
