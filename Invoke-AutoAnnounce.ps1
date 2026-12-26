#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-AutoAnnounce[-<Serveur>]".
# Diffuse le prochain message configure (site web, rappels, encouragements) aux joueurs
# connectes, en rotation (voir Invoke-GdSAutoAnnounce).
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'autoannounce.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $result = Invoke-GdSAutoAnnounce
    if ($result.Sent) {
        Write-Log "Annonce envoyee: $($result.Message)"
    } else {
        Write-Log "Annonce non envoyee: $($result.Reason)"
    }
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
