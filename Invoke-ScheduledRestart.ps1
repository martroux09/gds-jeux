#Requires -Version 5.1
# Appele par la tache planifiee Windows "PalworldManager-ScheduledRestart[-<Serveur>]".
# Annonce le redemarrage (jeu + Discord) avec un compte a rebours, puis redemarre le serveur.
# Ne fait rien si le serveur n'est pas demarre.
param([string]$ServerName)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking
if ($ServerName) { Set-GdSActiveServerInProcess -Name $ServerName }

$logFile = Get-GdSServerDataPath -FileName 'scheduledrestart.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    if (-not (Get-GdSServerStatus).Running) {
        Write-Log "Serveur deja arrete, redemarrage programme ignore."
        return
    }

    # Pose le verrou AVANT de commencer (voir Test-GdSScheduledRestartInProgress) - retire dans
    # le bloc finally ci-dessous, meme en cas d'erreur, pour que l'anticrash ne reste jamais
    # bloque plus longtemps que le vrai redemarrage.
    New-Item -ItemType File -Path (Get-GdSScheduledRestartLockPath) -Force | Out-Null

    $cfg = Get-GdSConfig
    $delay = [math]::Max(0, [int]$cfg.Announcements.ShutdownWarningMinutes)
    $update = $true
    if ($cfg.ScheduledRestart.PSObject.Properties.Name -contains 'UpdateBeforeRestart') {
        $update = [bool]$cfg.ScheduledRestart.UpdateBeforeRestart
    }
    Write-Log "Redemarrage programme declenche (preavis $delay min, maj SteamCMD: $update)."
    $result = Invoke-GdSCountdownAction -Action Restart -DelayMinutes $delay -Update:$update

    # UpdateInfo (voir Restart-GdSServer) : journalise le vrai resultat des verifications de mise
    # a jour au lieu de laisser "Redemarrage programme termine" comme seule ligne, qui masquait
    # jusqu'ici un echec silencieux (ex: SteamCmdPath vide) derriere une apparence de succes.
    if ($result -and $result.PSObject.Properties.Name -contains 'UpdateInfo') {
        $u = $result.UpdateInfo
        if ($u.GameUpdateAttempted) {
            if ($u.GameUpdateError) { Write-Log "Mise a jour jeu (SteamCMD): ECHEC - $($u.GameUpdateError)" }
            else { Write-Log "Mise a jour jeu (SteamCMD): OK." }
        }
        if ($u.ApiUpdateAttempted) {
            if ($u.ApiUpdateError) { Write-Log "Mise a jour API: ECHEC - $($u.ApiUpdateError)" }
            elseif ($u.ApiUpdateResult.Updated) { Write-Log "Mise a jour API: mise a jour vers la version $($u.ApiUpdateResult.Version)." }
            else { Write-Log "Mise a jour API: deja a jour (version $($u.ApiUpdateResult.Version))." }
        }
    } elseif ($result) {
        # Pas d'UpdateInfo : Restart-GdSServer s'est arrete avant la mise a jour (arret echoue).
        # Avant 2026-12-14 rien n'etait ecrit et seul "termine" apparaissait (center ce jour-la).
        Write-Log "ECHEC: redemarrage abandonne avant la mise a jour - $($result.Message)"
    }
    if ($result -and $result.PSObject.Properties['Online']) { Write-Log "Serveur en ligne apres le redemarrage: $($result.Online)." }

    # Nouveaux essais (mise a jour + redemarrage) si quelque chose a rate, annonces sur Discord.
    $recovery = Invoke-GdSScheduledRestartRecovery -FirstResult $result -Update:$update -Log { param($m) Write-Log $m }
    if ($recovery.Attempts -gt 1 -or -not $recovery.Recovered -or $recovery.ApiAutoDisabled) {
        Write-Log "Bilan: reussi=$($recovery.Recovered), essais=$($recovery.Attempts), API desactivee par GdS=$($recovery.ApiAutoDisabled)."
    }

    Write-Log "Redemarrage programme termine."
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath (Get-GdSScheduledRestartLockPath) -Force -ErrorAction SilentlyContinue
}
