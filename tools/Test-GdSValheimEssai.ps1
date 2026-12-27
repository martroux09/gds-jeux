<#
  Essai reel de l'adaptateur Valheim sur un Windows jetable (runner GitHub) : copie de GDS Jeux
  dans un dossier temporaire (comme une installation neuve), SteamCMD, creation du serveur
  Valheim dans dev-sandbox (prive, sans automatisme), installation, demarrage, attente de l'etat
  "pret", arret propre par Ctrl+C, verification du monde sauvegarde, sauvegarde GDS Jeux, puis
  second demarrage sur le meme monde. Ne s'utilise PAS sur un vrai ordinateur : il telecharge
  environ 1 Go et cree des fichiers dans le dossier temporaire.
#>
param([string]$WorkRoot = (Join-Path ([System.IO.Path]::GetTempPath()) 'gds-valheim-essai'))

$ErrorActionPreference = 'Stop'
function Step([string]$Text) { Write-Host ''; Write-Host "=== $Text ===" -ForegroundColor Cyan }
function Show-LogTail([string]$Path, [int]$Lines = 60) {
    if (Test-Path -LiteralPath $Path) {
        Write-Host "--- $Path (fin) ---"
        Get-Content -LiteralPath $Path -Tail $Lines | ForEach-Object { Write-Host "    $_" }
    } else { Write-Host "(journal absent : $Path)" }
}

$repo = Split-Path -Parent $PSScriptRoot
Step 'Copie de GDS Jeux (installation neuve)'
if (Test-Path -LiteralPath $WorkRoot) { Remove-Item -LiteralPath $WorkRoot -Recurse -Force }
$app = Join-Path $WorkRoot 'GdSJeux'
New-Item -ItemType Directory -Path $app -Force | Out-Null
Get-ChildItem -LiteralPath $repo -Force | Where-Object { $_.Name -notin @('.git', 'linux') } | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $app -Recurse -Force
}
Import-Module (Join-Path $app 'Modules\GdSJeuxCore.psm1') -Force -WarningAction SilentlyContinue
$first = Initialize-GdSFirstRun
Write-Host "Premier demarrage : $($first.IsFirstRun)"

Step 'SteamCMD'
$steamCmd = Install-GdSSteamCmd
Write-Host "SteamCMD : $steamCmd"

Step 'Creation du serveur Valheim (dev-sandbox)'
$name = 'Valheim1'
$serverDir = Join-Path $app "dev-sandbox\$name"
$created = New-GdSServerProfile -Name $name -ServerDir $serverDir -Game 'Valheim'
Write-Host $created.Message
$cfg = (Get-GdSConfigFor -ServerName $name).Config
$cfg.SteamCmdPath = $steamCmd
$cfg.BackupDir = Join-Path $WorkRoot 'sauvegardes'
Save-GdSConfigFor -ServerName $name -Config $cfg
Write-Host "Port $($cfg.Port), monde $($cfg.WorldName), public $($cfg.Public), sandbox $($cfg.Sandbox), mot de passe de $(([string]$cfg.ServerPassword).Length) caracteres"
if ($cfg.Public) { throw 'Un serveur dev-sandbox doit rester prive (-public 0).' }
$allPorts = Get-GdSAllKnownPorts
$ports = @($allPorts | Where-Object { $_.Profile -eq $name } | ForEach-Object { "$($_.Field)=$($_.ConfigValue)" })
Write-Host "Ports recenses : $($ports -join ', ')"

Step 'Installation (SteamCMD, app 896660)'
# Meme regle que la fenetre de GDS Jeux : sur un PC neuf, SteamCMD echoue souvent au tout premier
# telechargement puis reussit au suivant - jusqu'a 3 essais en tout.
$exe = Join-Path $serverDir 'valheim_server.exe'
for ($attempt = 1; $attempt -le 3 -and -not (Test-Path -LiteralPath $exe); $attempt++) {
    if ($attempt -gt 1) { Write-Host "Nouvel essai automatique $attempt sur 3 (comme la fenetre de GDS Jeux)" }
    $proc = Start-GdSServerUpdateFor -ServerName $name
    if (-not $proc.WaitForExit(45 * 60 * 1000)) { throw 'SteamCMD trop long (45 min).' }
}
if (-not (Test-Path -LiteralPath $exe)) {
    Show-LogTail (Get-GdSServerDataPathFor -ServerName $name -FileName 'update.log')
    throw "valheim_server.exe absent apres l'installation."
}
$size = (Get-ChildItem -LiteralPath $serverDir -Recurse -File | Measure-Object Length -Sum).Sum
Write-Host ("Installe : {0:N0} Mo" -f ($size / 1MB))

function Wait-Ready([int]$Minutes) {
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) {
        $state = Get-GdSServerReadyStateFor -ServerName $name
        if ($state -eq 'Ready') { return $true }
        if ($state -eq 'Stopped') { return $false }
        Start-Sleep -Seconds 5
    }
    $false
}

$adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Game = 'Valheim' })
$logPath = Join-Path $serverDir 'valheim_server.log'
$worldDir = Join-Path $serverDir "saves\worlds_local\$($cfg.WorldName)"
function Get-WorldNumber {
    $n = @(Get-ChildItem -LiteralPath $worldDir -Filter '_main.*.db2' -File -ErrorAction SilentlyContinue | ForEach-Object { if ($_.Name -match '^_main\.(\d+)\.db2$') { [int]$Matches[1] } })
    if ($n.Count) { ($n | Measure-Object -Maximum).Maximum } else { 0 }
}

Step 'Demarrage'
$start = Start-GdSServerFor -ServerName $name
Write-Host $start.Message
if (-not $start.Success) { throw 'Demarrage refuse.' }
$ready = Wait-Ready 8
$cfg = (Get-GdSConfigFor -ServerName $name).Config
Write-Host "Pret : $ready"
# Reponse brute de la requete Steam, avant toute autre requete (pour lire le nombre de joueurs)
$udp = New-Object System.Net.Sockets.UdpClient
$udp.Client.ReceiveTimeout = 2000
try {
    $ep = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse('127.0.0.1')), ([int]$cfg.Port + 1)
    $base = New-Object byte[] 25
    [Array]::Copy([byte[]](0xFF, 0xFF, 0xFF, 0xFF, 0x54), 0, $base, 0, 5)
    [Array]::Copy([System.Text.Encoding]::ASCII.GetBytes("Source Engine Query`0"), 0, $base, 5, 20)
    $q = $base
    for ($k = 0; $k -lt 3; $k++) {
        [void]$udp.Send($q, $q.Length, $ep)
        $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
        $raw = $udp.Receive([ref]$remote)
        Write-Host ("    reponse {0} octets : {1}" -f $raw.Length, (($raw | Select-Object -First 64 | ForEach-Object { $_.ToString('X2') }) -join ' '))
        if ($raw.Length -ge 9 -and $raw[4] -eq 0x41) {
            $q = New-Object byte[] 29
            [Array]::Copy($base, 0, $q, 0, 25)
            [Array]::Copy($raw, 5, $q, 25, 4)
            continue
        }
        break
    }
} catch { Write-Host "    pas de reponse brute : $($_.Exception.Message)" } finally { $udp.Close() }
Write-Host "Ligne 'Game server connected' dans le journal : $([bool](Select-String -LiteralPath $logPath -Pattern 'Game server connected' -SimpleMatch -Quiet -ErrorAction SilentlyContinue))"
Write-Host "Repond (requete Steam ou journal) : $(& $adapter.TestResponsive $cfg)"
Start-Sleep -Seconds 30
Write-Host "Requete Steam seule 30 s plus tard : port $([int]$cfg.Port + 1) : $(Test-GdSUdpA2SInfoResponse -Port ([int]$cfg.Port + 1)) / port de jeu $($cfg.Port) : $(Test-GdSUdpA2SInfoResponse -Port ([int]$cfg.Port))"
Get-NetUDPEndpoint -OwningProcess (@(Get-Process valheim_server -ErrorAction SilentlyContinue).Id) -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    UDP ecoute : $($_.LocalAddress):$($_.LocalPort)" }
Start-Sleep -Seconds 5
$players = try { & $adapter.GetPlayerCount $cfg } catch { "inconnu ($($_.Exception.Message))" }
Write-Host "Joueurs : $players"
$info = Get-GdSUdpA2SInfo -Port ([int]$cfg.Port + 1)
if ($info) { Write-Host "Nom annonce : $($info.Name) ($($info.Players)/$($info.MaxPlayers))" }
Show-LogTail $logPath 80
if (-not $ready) { throw "Le serveur n'est pas pret apres 8 minutes." }

Step 'Arret propre (Ctrl+C)'
$stop = Stop-GdSServerFor -ServerName $name -Graceful -WaitSeconds 60
Write-Host $stop.Message
Show-LogTail $logPath 25
if ($stop.Message -ne 'Serveur arrete proprement (API).') { throw "L'arret n'a pas ete propre : $($stop.Message)" }
Get-ChildItem -LiteralPath (Join-Path $serverDir 'saves') -Recurse -Force | ForEach-Object { Write-Host ("    {0} ({1} octets)" -f $_.FullName.Substring($serverDir.Length), $(if ($_.PSIsContainer) { '-' } else { $_.Length })) }
$save = & $adapter.GetWorldSaveFiles $cfg
foreach ($f in @($save.MainFiles)) {
    $path = Join-Path $save.SourceDir $f
    if (-not (Test-Path -LiteralPath $path) -or (Get-Item -LiteralPath $path).Length -le 0) { throw "Monde non sauvegarde : $path" }
    Write-Host ("Monde sauvegarde : {0} ({1:N0} octets)" -f $f, (Get-Item -LiteralPath $path).Length)
}
$firstNumber = Get-WorldNumber

Step 'Sauvegarde GDS Jeux'
Set-GdSActiveServer -Name $name
Initialize-GdSLanguage -Root $app -Language 'fr' | Out-Null
$backup = New-GdSBackup -Trigger Manual
Write-Host "Sauvegarde : $($backup.Success) - $($backup.Path)"
if (-not $backup.Success) { $backup | Format-List | Out-String | Write-Host; throw 'Sauvegarde en echec.' }

Step 'Second demarrage sur le meme monde'
$start = Start-GdSServerFor -ServerName $name
if (-not $start.Success) { throw "Second demarrage refuse : $($start.Message)" }
if (-not (Wait-Ready 8)) { Show-LogTail $logPath 60; throw "Pas pret au second demarrage." }
Select-String -LiteralPath $logPath -Pattern 'Load world', 'missing', 'Loading' -SimpleMatch | Select-Object -First 8 | ForEach-Object { Write-Host "    $($_.Line)" }
$stop = Stop-GdSServerFor -ServerName $name -Graceful -WaitSeconds 60
Write-Host $stop.Message
if ($stop.Message -ne 'Serveur arrete proprement (API).') { throw "Second arret pas propre : $($stop.Message)" }
$secondNumber = Get-WorldNumber
$saveLine = @(Select-String -LiteralPath $logPath -Pattern 'Save number (\d+)' | Select-Object -Last 1)
Write-Host "Numero de sauvegarde du jeu : $firstNumber puis $secondNumber ($($saveLine.Line))"
if ($secondNumber -le $firstNumber) { throw 'Le second arret aurait du ecrire une sauvegarde plus recente du meme monde.' }
Get-ChildItem -LiteralPath $worldDir -File | ForEach-Object { Write-Host "    $($_.Name) ($($_.Length) octets)" }

Step 'Retour a la premiere sauvegarde GDS Jeux'
$restore = Restore-GdSBackup -BackupPath $backup.Path
Write-Host "Restauration : $($restore.Success)"
Get-ChildItem -LiteralPath $worldDir -File | ForEach-Object { Write-Host "    $($_.Name) ($($_.Length) octets)" }
if ((Get-WorldNumber) -ne $firstNumber) { throw "Apres restauration, le monde devrait etre la sauvegarde $firstNumber (trouve $(Get-WorldNumber))." }
$start = Start-GdSServerFor -ServerName $name
if (-not $start.Success -or -not (Wait-Ready 8)) { Show-LogTail $logPath 60; throw 'Pas pret apres la restauration.' }
$stop = Stop-GdSServerFor -ServerName $name -Graceful -WaitSeconds 60
Write-Host $stop.Message
Write-Host "Apres la restauration, le jeu a ecrit la sauvegarde $(Get-WorldNumber) (restauree : $firstNumber)"

Step 'ESSAI VALHEIM WINDOWS REUSSI'
