<#
  Mise a jour SteamCMD d'UN serveur, lancee en processus separe par Start-GdSSteamCmdAppUpdate
  (GdSJeuxCore.psm1). Code de sortie 0 = OK, 1 = echec (lu par Restart-GdSServer).

  Deux modes :
  - Direct (pas de -CacheDir) : SteamCMD installe/met a jour directement dans TargetDir.
  - Cache (-CacheDir) : utilise quand plusieurs profils du meme jeu partagent le meme steamcmd.exe
    (ex: les 10 cartes ARK). SteamCMD met a jour UNE seule copie du jeu (le cache), puis robocopy
    copie seulement les fichiers modifies du cache vers TargetDir. La mise a jour n'est donc
    telechargee qu'une fois pour tous les serveurs, au lieu d'une fois par serveur.

  Un mutex machine (un par steamcmd.exe) garantit qu'un seul SteamCMD tourne a la fois sur la
  meme installation : les 10 redemarrages programmes de 04:55 partent en meme temps, le premier
  met le cache a jour, les suivants voient que le cache vient d'etre verifie (< FreshMinutes) et
  passent directement a la copie.

  Bug reel a l'origine de ce script (2026-09-25) : chaque carte ARK avait son steamcmd DANS son
  propre ServerDir (ServerDir\steamcmd\steamcmd.exe). SteamCMD refuse alors force_install_dir
  ("Please set the game install path to something other than the Steam install folder") et
  installe le jeu dans son propre dossier : ~11.7 Go telecharges par carte pour rien, serveurs
  jamais mis a jour, et le journal disait quand meme "OK". Ce script verifie donc la vraie sortie
  de SteamCMD au lieu de supposer le succes.
#>
param(
    [Parameter(Mandatory)][string]$SteamCmdPath,
    [Parameter(Mandatory)][string]$AppId,
    [Parameter(Mandatory)][string]$TargetDir,
    [Parameter(Mandatory)][string]$LogFile,
    [string]$CacheDir,
    [switch]$Validate,
    [int]$FreshMinutes = 15,
    [int]$MutexTimeoutMinutes = 45
)

$ErrorActionPreference = 'Stop'

function Write-UpdateLog {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Get-FullPathNormalized {
    param([string]$Path)
    [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
}

function Invoke-SteamCmd {
    param([string]$InstallDir, [switch]$ForceValidate)
    # +app_info_update 1 : rafraichit les infos de l'app avant la mise a jour (evite de partir
    # d'infos Steam perimees en cache local).
    $steamArgs = @('+force_install_dir', "`"$InstallDir`"", '+login', 'anonymous', '+app_info_update', '1', '+app_update', $AppId)
    if ($Validate -or $ForceValidate) { $steamArgs += 'validate' }
    $steamArgs += '+quit'
    Write-UpdateLog "SteamCMD: $SteamCmdPath $($steamArgs -join ' ')"
    Push-Location (Split-Path -LiteralPath $SteamCmdPath)
    # 'Continue' : sous PS 5.1, une ligne stderr d'un exe natif redirigee par 2>&1 devient une
    # ErrorRecord, qui serait terminante avec le 'Stop' global de ce script.
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $SteamCmdPath @steamArgs 2>&1 | ForEach-Object { [string]$_ }
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    $out | Add-Content -LiteralPath $LogFile -Encoding UTF8
    $text = $out -join "`n"

    if ($text -match 'Please set the game install path to something other than the Steam install folder') {
        return "SteamCMD a refuse le dossier d'installation (steamcmd.exe ne doit pas etre dans le dossier du serveur)."
    }
    if ($text -match 'Error!\s*(.+)') { return "SteamCMD: Error! $($Matches[1].Trim())" }
    if ($text -notmatch "Success! App '$AppId'") { return "SteamCMD n'a pas confirme le succes (code $code)." }
    return $null
}

function Test-OldManifestDenied {
    <# Vrai incident 2026-09-25 (nouvelle build ARK 25535041) : SteamCMD demande a Steam l'ANCIEN
       manifeste (celui de la version installee, pour calculer un delta) et Steam le refuse
       ("Failed to get manifest request code, 'Access Denied'" dans content_log.txt), d'ou
       "Error! App '<id>' state is 0x6 after update job". Ni un nouvel essai ni 'validate' ne
       suffisent : il faut retirer l'appmanifest pour que SteamCMD reparte des fichiers presents. #>
    param([string]$ErrorText, [datetime]$Since)
    if ($ErrorText -match 'state is 0x6') { return $true }
    $contentLog = Join-Path (Split-Path -LiteralPath $SteamCmdPath) 'logs\content_log.txt'
    if (-not (Test-Path -LiteralPath $contentLog)) { return $false }
    foreach ($line in (Get-Content -LiteralPath $contentLog -Tail 200)) {
        if ($line -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]' -and [datetime]$Matches[1] -ge $Since.AddSeconds(-2) -and
            $line -match "App: $AppId,.*Access Denied") { return $true }
    }
    $false
}

function Invoke-SteamCmdWithRecovery {
    param([string]$InstallDir)
    $started = Get-Date
    $err = Invoke-SteamCmd -InstallDir $InstallDir
    if ($err -and $err -match 'Missing configuration') {
        # Vu a l'essai Valheim (2026-12-27, Windows neuf) : SteamCMD tout juste installe repond
        # parfois "Missing configuration" a la premiere installation d'une app gratuite, puis
        # reussit au lancement suivant (ses infos d'app sont alors chargees). Un seul nouvel essai.
        Write-UpdateLog "SteamCMD : Missing configuration - nouvel essai dans 10 s."
        Start-Sleep -Seconds 10
        $started = Get-Date
        $err = Invoke-SteamCmd -InstallDir $InstallDir
    }
    if (-not $err -or -not (Test-OldManifestDenied -ErrorText $err -Since $started)) { return $err }

    $acf = Join-Path $InstallDir "steamapps\appmanifest_$AppId.acf"
    if (-not (Test-Path -LiteralPath $acf)) { return $err }
    $bak = "$acf.bak_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Write-UpdateLog "Steam refuse l'ancien manifeste (Access Denied / state 0x6) - appmanifest mis de cote ($bak), nouvel essai avec verification des fichiers."
    Move-Item -LiteralPath $acf -Destination $bak -Force
    $err2 = Invoke-SteamCmd -InstallDir $InstallDir -ForceValidate
    if ($err2 -and -not (Test-Path -LiteralPath $acf)) {
        # Echec aussi apres recuperation : remettre l'appmanifest d'origine pour ne pas laisser
        # une installation "inconnue" de SteamCMD.
        Move-Item -LiteralPath $bak -Destination $acf -Force
    }
    if ($err2) { return "$err2 (apres recuperation automatique)" }
    Write-UpdateLog "Recuperation automatique reussie."
    $null
}

function Get-InstalledBuildId {
    param([string]$Dir)
    $acf = Join-Path $Dir "steamapps\appmanifest_$AppId.acf"
    if (-not (Test-Path -LiteralPath $acf)) { return $null }
    $m = [regex]::Match((Get-Content -LiteralPath $acf -Raw), '"buildid"\s+"(\d+)"')
    if ($m.Success) { $m.Groups[1].Value } else { $null }
}

try {
    Set-Content -LiteralPath $LogFile -Value "=== Mise a jour SteamCMD - App $AppId ===" -Encoding UTF8
    if (-not (Test-Path -LiteralPath $SteamCmdPath)) { throw "steamcmd.exe introuvable: $SteamCmdPath" }

    $steamDir = Get-FullPathNormalized (Split-Path -LiteralPath $SteamCmdPath)
    $target = Get-FullPathNormalized $TargetDir
    if ($steamDir -eq $target -or $steamDir.StartsWith("$target\", [StringComparison]::OrdinalIgnoreCase)) {
        throw "steamcmd.exe ($steamDir) est dans le dossier du serveur ($target) - SteamCMD refuserait d'y installer le jeu. Utilise un steamcmd partage hors des dossiers serveurs."
    }

    $installDir = if ($CacheDir) { Get-FullPathNormalized $CacheDir } else { $target }
    if ($CacheDir) {
        if ($installDir -eq $target -or $installDir.StartsWith("$target\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Le cache ($installDir) ne peut pas etre dans le dossier du serveur ($target)."
        }
        Write-UpdateLog "Mode cache partage: $installDir -> $target"
    } else {
        Write-UpdateLog "Mode direct: $target"
    }
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null

    # Un seul SteamCMD a la fois par installation de steamcmd.exe.
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($steamDir.ToLowerInvariant())) | ForEach-Object { $_.ToString('x2') })
    $mutex = New-Object System.Threading.Mutex($false, "Global\GdSJeux-SteamCmd-$hash")
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne([TimeSpan]::FromMinutes($MutexTimeoutMinutes)) }
        catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "Un autre SteamCMD utilise encore $steamDir depuis plus de $MutexTimeoutMinutes min." }

        $markerPath = Join-Path $installDir '.gdsjeux-cache.json'
        $skip = $false
        if ($CacheDir -and (Test-Path -LiteralPath $markerPath)) {
            try {
                $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
                if ($marker.LastSuccess) {
                    $age = (Get-Date) - [datetime]::Parse($marker.LastSuccess)
                    if ($age.TotalMinutes -lt $FreshMinutes -and ($marker.Validated -or -not $Validate)) {
                        Write-UpdateLog ("Cache deja verifie il y a {0:N0} min - pas de nouveau telechargement." -f $age.TotalMinutes)
                        $skip = $true
                    }
                }
                # Echec tout recent (meme apres recuperation) : les autres serveurs du lot echouent
                # tout de suite avec le meme message au lieu de relancer SteamCMD 10 fois de suite.
                if (-not $skip -and $marker.PSObject.Properties['LastFailure'] -and $marker.LastFailure) {
                    $failAge = (Get-Date) - [datetime]::Parse($marker.LastFailure)
                    if ($failAge.TotalMinutes -lt 5) { throw "Echec du cache il y a moins de 5 min: $($marker.FailureMessage)" }
                }
            } catch {
                if ($_.Exception.Message -like 'Echec du cache*') { throw }
                $skip = $false
            }
        }

        if (-not $skip) {
            $err = Invoke-SteamCmdWithRecovery -InstallDir $installDir
            if ($err) {
                if ($CacheDir) {
                    [PSCustomObject]@{ LastSuccess = $null; Validated = $false; LastFailure = (Get-Date).ToString('o'); FailureMessage = $err } |
                        ConvertTo-Json | Set-Content -LiteralPath $markerPath -Encoding UTF8
                }
                throw $err
            }
            if ($CacheDir) {
                [PSCustomObject]@{ LastSuccess = (Get-Date).ToString('o'); Validated = [bool]$Validate; BuildId = (Get-InstalledBuildId -Dir $installDir) } |
                    ConvertTo-Json | Set-Content -LiteralPath $markerPath -Encoding UTF8
            }
        }
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }

    if ($CacheDir) {
        # Sans /MIR ni /PURGE : les fichiers propres au serveur (Saved, AsaApi, plugins, mods)
        # n'existent pas dans le cache et ne sont donc jamais supprimes ni touches.
        $rcArgs = @($installDir, $target, '/E', '/R:3', '/W:5', '/NP', '/NDL', '/NJH',
            '/XF', '.gdsjeux-cache.json',
            '/XD', (Join-Path $installDir 'steamapps\downloading'), (Join-Path $installDir 'steamapps\temp'), (Join-Path $installDir 'steamapps\shadercache'))
        Write-UpdateLog "Copie du cache vers le serveur (seulement les fichiers modifies)..."
        $ErrorActionPreference = 'Continue'
        $rcOut = & robocopy.exe @rcArgs 2>&1 | ForEach-Object { [string]$_ }
        $rc = $LASTEXITCODE
        $rcOut | Add-Content -LiteralPath $LogFile -Encoding UTF8
        if ($rc -ge 8) { throw "robocopy a echoue (code $rc) - voir les lignes ci-dessus." }
        Write-UpdateLog "Copie terminee (robocopy code $rc)."
        # Verification : le serveur doit maintenant avoir exactement la build du cache.
        $cacheBuild = Get-InstalledBuildId -Dir $installDir
        $targetBuild = Get-InstalledBuildId -Dir $target
        if ($cacheBuild -and $targetBuild -ne $cacheBuild) {
            throw "Build du serveur ($targetBuild) differente du cache ($cacheBuild) apres la copie."
        }
    }

    Write-UpdateLog "Build installee: $(Get-InstalledBuildId -Dir $target)"
    Write-UpdateLog "Success! Mise a jour terminee."
    exit 0
} catch {
    try { Write-UpdateLog "ECHEC: $($_.Exception.Message)" } catch {}
    exit 1
}
