#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-PublicIPCheck[-<Serveur>]".
# Verifie si l'IP publique de la machine a change et met a jour PalWorldSettings.ini si besoin.
# Le changement ne prend effet qu'au prochain demarrage/redemarrage du serveur.
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'publicip.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $result = Update-GdSPublicIP
    Write-Log $result.Message
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
