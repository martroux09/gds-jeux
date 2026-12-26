#Requires -Version 5.1
<#
  Annonce Discord GROUPEE pour le cluster ARK (les 10 maps) - UN SEUL message par etape
  (preavis, mise a jour, retour en ligne) au lieu d'un message par serveur. Appelee par la tache
  planifiee Windows "GdSArkCluster-Status", programmee comme Invoke-ScheduledRestart.ps1
  ($TimeOfDay - $WarningMinutes) pour rester synchronisee avec le redemarrage programme individuel
  de chaque map (toutes a la meme heure - voir memoire 2026-09-07).

  Silencieux (aucun message Discord) si ark-cluster-discord.json est absent ou incomplet - ne
  bloque jamais le redemarrage individuel de chaque profil, qui continue comme avant.
#>
param(
    [int]$WarningMinutes = 5,
    [int]$OnlineWaitMinutes = 35
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\GdSJeuxCore.psm1') -Force -DisableNameChecking

$logFile = Join-Path $PSScriptRoot 'ark-cluster-status.log'
function Write-Log($msg) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Add-Content -LiteralPath $logFile -Encoding UTF8
}

try {
    $clusterCfg = Get-GdSArkClusterDiscordConfig
    if (-not $clusterCfg -or [string]::IsNullOrWhiteSpace($clusterCfg.WebhookUrl)) {
        Write-Log 'ark-cluster-discord.json absent ou sans WebhookUrl - rien a faire.'
        exit
    }

    # Get-GdSServerNamesForGame exclut deja Closed=true ET Sandbox=true (voir GdSJeuxCore.psm1) -
    # reutilise la meme regle que "Demarrer/Arreter/Mettre a jour tout" au lieu de re-interroger le
    # registre a la main, pour qu''un profil de test (ex: ArkShopTest) ne soit JAMAIS compte ni
    # nomme dans l''annonce Discord groupee des "10 serveurs de prod" - bug reel corrige 2026-09-11.
    $arkNames = @(Get-GdSServerNamesForGame -Game 'ArkAscended')

    if ($arkNames.Count -eq 0) {
        Write-Log 'Aucun profil ARK actif dans le registre - rien a faire.'
        exit
    }

    $unit = if ($WarningMinutes -gt 1) { 'minutes' } else { 'minute' }
    Send-GdSArkClusterDiscordMessage -Kind Restart -Message "Les $($arkNames.Count) serveurs ARK vont redemarrer dans $WarningMinutes $unit pour maintenance."
    Write-Log "Annonce preavis envoyee ($($arkNames.Count) serveurs : $($arkNames -join ', '))."

    Start-Sleep -Seconds ($WarningMinutes * 60)

    Send-GdSArkClusterDiscordMessage -Kind Restart -Message 'Mise a jour et redemarrage des serveurs ARK en cours...' -ImagePath $clusterCfg.MaintenanceImagePath
    Write-Log 'Annonce mise a jour envoyee.'

    # Sonde RCON (pas juste "le processus existe") pour n'annoncer le retour en ligne qu'une fois
    # les serveurs vraiment rejoignables - meme principe que Wait-GdSServerOnlineAndAnnounce, mais
    # pour les 10 profils a la fois plutot qu'un seul.
    #
    # Fenetre elargie 15 -> 35 min (2026-09-11, demande utilisateur apres analyse reelle du log) :
    # les 10 profils ne terminent leur relance (SteamCMD + processus lance) que vers ~12 min apres
    # le declenchement, et le chargement complet du monde ARK prend du temps en plus par-dessus -
    # sous contention (10 mondes qui chargent en meme temps), 15 min au total n'a JAMAIS suffi,
    # confirme par le log reel : 8/10, 6/10, 9/11, 7/10 sur 4 jours consecutifs, toujours coupe
    # pile a la limite des 15 min. Ce n'etait donc pas des serveurs "figes", juste une fenetre
    # d'attente trop courte pour 10 redemarrages simultanes.
    $deadline = (Get-Date).AddMinutes($OnlineWaitMinutes)
    $onlineNames = @()
    do {
        Start-Sleep -Seconds 20
        $onlineNames = @($arkNames | Where-Object { Test-GdSArkServerResponsive -ServerName $_ })
    } while ($onlineNames.Count -lt $arkNames.Count -and (Get-Date) -lt $deadline)

    $offlineNames = @($arkNames | Where-Object { $_ -notin $onlineNames })

    # Message Discord distinct selon le resultat reel, au lieu d'annoncer "de retour en ligne !"
    # pour un compte partiel comme si c'etait un succes complet (bug reel corrige 2026-09-11 - le
    # message etait toujours le meme peu importe si la limite d'attente avait ete atteinte ou non).
    # Toujours sans nommer de serveur individuel (demande 2026-09-11) - les noms restent dans CE
    # log local (jamais public) pour le diagnostic.
    $announcement = Get-GdSArkClusterOnlineAnnouncement -OnlineNames $onlineNames -TotalCount $arkNames.Count -ImagePath $clusterCfg.OnlineImagePath
    Send-GdSArkClusterDiscordMessage -Kind Online -Message $announcement.Message -ImagePath $announcement.ImagePath
    $offlineSuffix = if ($offlineNames.Count -gt 0) { " - en attente: $($offlineNames -join ', ')" } else { '' }
    Write-Log "Annonce retour en ligne envoyee ($($onlineNames.Count)/$($arkNames.Count))$offlineSuffix."
} catch {
    Write-Log "ERREUR: $($_.Exception.Message)"
}
