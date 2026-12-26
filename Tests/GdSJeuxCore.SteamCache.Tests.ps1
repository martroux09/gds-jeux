<#
  Tests Pester - SteamCMD partage + cache de mise a jour par jeu (2026-09-25).

  Incident a l'origine : chaque carte ARK avait son steamcmd.exe DANS son ServerDir. SteamCMD
  installait alors le jeu dans son propre dossier (~11.7 Go par carte), les serveurs n'etaient
  jamais mis a jour et le journal disait "OK". Ces tests couvrent :
  - le garde-fou "steamcmd dans le dossier du serveur" ;
  - le choix du mode cache (>= 2 profils du meme jeu sur le meme steamcmd) ;
  - le vrai script tools\Invoke-GdSSteamUpdate.ps1, avec un faux steamcmd (.cmd) et des dossiers
    temporaires : copie cache -> serveur, preservation des fichiers propres au serveur, echec
    SteamCMD detecte, cache "frais" non retelecharge ;
  - Restart-GdSServer qui remonte un code de sortie non nul en GameUpdateError.
  Aucun vrai serveur ni vrai SteamCMD n'est touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force
$global:SteamCacheHelper = Join-Path $PSScriptRoot '..\tools\Invoke-GdSSteamUpdate.ps1'

function New-FakeSteamCmd {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Output)
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $path = Join-Path $Dir 'steamcmd.cmd'
    "@echo off`r`necho $Output`r`n" | Set-Content -LiteralPath $path -Encoding ASCII
    $path
}

function Invoke-SteamUpdateHelper {
    param([string]$SteamCmd, [string]$Target, [string]$Log, [string]$Cache)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $global:SteamCacheHelper,
        '-SteamCmdPath', $SteamCmd, '-AppId', '999001', '-TargetDir', $Target, '-LogFile', $Log)
    if ($Cache) { $argList += @('-CacheDir', $Cache) }
    & powershell.exe @argList | Out-Null
    $LASTEXITCODE
}

Describe 'GdSJeuxCore - chemins steamcmd / cache' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    It 'place le cache a cote du dossier de steamcmd, par App ID' {
        Get-GdSSteamCacheDir -SteamCmdPath 'C:\Server\GdSJeux-steam\steamcmd\steamcmd.exe' -AppId '2430930' |
            Should Be 'C:\Server\GdSJeux-steam\cache\2430930'
    }

    It 'Test-GdSPathInside detecte un sous-dossier ou le meme dossier, pas un voisin' {
        Test-GdSPathInside -Path 'C:\Server\Island\steamcmd' -Parent 'C:\Server\Island' | Should Be $true
        Test-GdSPathInside -Path 'C:\Server\island' -Parent 'C:\Server\Island\' | Should Be $true
        Test-GdSPathInside -Path 'C:\Server\Island2\steamcmd' -Parent 'C:\Server\Island' | Should Be $false
    }
}

Describe 'GdSJeuxCore - Start-GdSSteamCmdAppUpdate (garde-fou + mode cache)' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $global:SteamCache_Steam = Join-Path $root 'shared\steamcmd\steamcmd.exe'
        New-Item -ItemType Directory -Path (Split-Path $global:SteamCache_Steam) -Force | Out-Null
        New-Item -ItemType File -Path $global:SteamCache_Steam -Force | Out-Null

        $servers = @()
        foreach ($n in 'MapA', 'MapB') {
            $cfgPath = Join-Path $root "$n.json"
            [PSCustomObject]@{ ServerDir = (Join-Path $root "srv\$n"); SteamCmdPath = $global:SteamCache_Steam } |
                ConvertTo-Json | Set-Content -LiteralPath $cfgPath -Encoding UTF8
            $servers += [PSCustomObject]@{ Name = $n; ConfigPath = $cfgPath; IsDefault = $false; Game = 'ArkAscended' }
        }
        $global:SteamCache_Registry = [PSCustomObject]@{ ActiveServer = 'MapA'; Servers = $servers }
        $global:SteamCache_Root = $root
        $global:SteamCache_Calls = @()
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { $global:SteamCache_Registry }
        Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith {
            param($FilePath, $ArgumentList)
            $global:SteamCache_Calls += [PSCustomObject]@{ FilePath = $FilePath; ArgumentList = [string]$ArgumentList }
            [PSCustomObject]@{ Id = 1 }
        }
    }

    It 'refuse, en mode partage, un steamcmd.exe place dans le dossier du serveur (incident 2026-09-25)' {
        $inside = Join-Path $global:SteamCache_Root 'srv\MapA\steamcmd\steamcmd.exe'
        foreach ($s in $global:SteamCache_Registry.Servers) {
            $c = Get-Content -LiteralPath $s.ConfigPath -Raw | ConvertFrom-Json
            $c.SteamCmdPath = $inside
            $c | ConvertTo-Json | Set-Content -LiteralPath $s.ConfigPath -Encoding UTF8
        }
        $cfg = [PSCustomObject]@{ ServerDir = (Join-Path $global:SteamCache_Root 'srv\MapA'); SteamCmdPath = $inside }
        { Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId '2430930' -LogFile (Join-Path $TestDrive 'u.log') } | Should Throw 'dans le dossier du serveur'
        Assert-MockCalled -CommandName Start-Process -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'garde le SteamCMD direct d avant pour un jeu a un seul serveur (Palworld: steamcmd dans son dossier)' {
        $cfg = [PSCustomObject]@{ ServerDir = 'C:\Server\Palworld'; SteamCmdPath = 'C:\Server\Palworld\steamcmd.exe' }
        $p = Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId '2394010' -LogFile (Join-Path $TestDrive 'u.log')

        $global:SteamCache_Calls[0].FilePath | Should Be 'C:\Server\Palworld\steamcmd.exe'
        $global:SteamCache_Calls[0].ArgumentList | Should Match 'app_update 2394010'
        $p.PSObject.Properties['GdSVerifiedUpdate'] | Should Be $null
    }

    It 'passe par le cache partage quand 2 profils du meme jeu utilisent le meme steamcmd' {
        $cfg = [PSCustomObject]@{ ServerDir = (Join-Path $global:SteamCache_Root 'srv\MapA'); SteamCmdPath = $global:SteamCache_Steam }
        Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId '2430930' -LogFile (Join-Path $TestDrive 'u.log') | Out-Null

        $call = $global:SteamCache_Calls[0]
        $call.FilePath | Should Be 'powershell.exe'
        $call.ArgumentList | Should Match 'Invoke-GdSSteamUpdate\.ps1'
        $expectedCache = Join-Path $global:SteamCache_Root 'shared\cache\2430930'
        $call.ArgumentList | Should Match ('-CacheDir "' + [regex]::Escape($expectedCache) + '"')
    }

    It 'ne compte pas un profil qui utilise un autre steamcmd (retour au SteamCMD direct)' {
        $other = $global:SteamCache_Registry.Servers[1].ConfigPath
        [PSCustomObject]@{ ServerDir = 'X:\ailleurs'; SteamCmdPath = 'X:\autre\steamcmd.exe' } |
            ConvertTo-Json | Set-Content -LiteralPath $other -Encoding UTF8
        $cfg = [PSCustomObject]@{ ServerDir = (Join-Path $global:SteamCache_Root 'srv\MapA'); SteamCmdPath = $global:SteamCache_Steam }
        Start-GdSSteamCmdAppUpdate -Cfg $cfg -AppId '2430930' -LogFile (Join-Path $TestDrive 'u.log') | Out-Null

        $global:SteamCache_Calls[0].FilePath | Should Be $global:SteamCache_Steam
    }
}

Describe 'tools\Invoke-GdSSteamUpdate.ps1 (vrai script, faux steamcmd)' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $global:SU_Target = Join-Path $root 'server'
        $global:SU_Cache = Join-Path $root 'shared\cache\999001'
        $global:SU_Log = Join-Path $root 'update.log'
        $global:SU_SteamDir = Join-Path $root 'shared\steamcmd'
        New-Item -ItemType Directory -Path (Join-Path $global:SU_Target 'Saved') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $global:SU_Cache 'Binaries') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $global:SU_Cache 'steamapps') -Force | Out-Null
        'NOUVEAU' | Set-Content -LiteralPath (Join-Path $global:SU_Cache 'Binaries\Game.exe') -Encoding ASCII
        '"buildid" "2"' | Set-Content -LiteralPath (Join-Path $global:SU_Cache 'steamapps\appmanifest_999001.acf') -Encoding ASCII
        New-Item -ItemType Directory -Path (Join-Path $global:SU_Target 'Binaries') -Force | Out-Null
        'ANCIEN' | Set-Content -LiteralPath (Join-Path $global:SU_Target 'Binaries\Game.exe') -Encoding ASCII
        'MONDE' | Set-Content -LiteralPath (Join-Path $global:SU_Target 'Saved\world.ark') -Encoding ASCII
        'PLUGIN' | Set-Content -LiteralPath (Join-Path $global:SU_Target 'Binaries\AsaApiLoader.exe') -Encoding ASCII
    }

    It 'met a jour le cache puis copie seulement vers le serveur, sans toucher ses fichiers propres' {
        $steam = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Success! App '999001' fully installed."
        $code = Invoke-SteamUpdateHelper -SteamCmd $steam -Target $global:SU_Target -Log $global:SU_Log -Cache $global:SU_Cache

        $code | Should Be 0
        (Get-Content -LiteralPath (Join-Path $global:SU_Target 'Binaries\Game.exe')) | Should Be 'NOUVEAU'
        Test-Path -LiteralPath (Join-Path $global:SU_Target 'steamapps\appmanifest_999001.acf') | Should Be $true
        (Get-Content -LiteralPath (Join-Path $global:SU_Target 'Saved\world.ark')) | Should Be 'MONDE'
        (Get-Content -LiteralPath (Join-Path $global:SU_Target 'Binaries\AsaApiLoader.exe')) | Should Be 'PLUGIN'
        Test-Path -LiteralPath (Join-Path $global:SU_Target '.gdsjeux-cache.json') | Should Be $false
        Test-Path -LiteralPath (Join-Path $global:SU_Cache '.gdsjeux-cache.json') | Should Be $true
    }

    It 'echoue (code 1) et ne copie rien quand SteamCMD rapporte une erreur' {
        $steam = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Error! App '999001' state is 0x6 after update job."
        $code = Invoke-SteamUpdateHelper -SteamCmd $steam -Target $global:SU_Target -Log $global:SU_Log -Cache $global:SU_Cache

        $code | Should Be 1
        (Get-Content -LiteralPath (Join-Path $global:SU_Target 'Binaries\Game.exe')) | Should Be 'ANCIEN'
        (Get-Content -LiteralPath $global:SU_Log -Raw) | Should Match 'ECHEC'
        # Recuperation tentee puis annulee : l'appmanifest d'origine est remis en place.
        (Get-Content -LiteralPath (Join-Path $global:SU_Cache 'steamapps\appmanifest_999001.acf') -Raw) | Should Match '"2"'
    }

    It 'recupere seul le cas "ancien manifeste refuse" (state 0x6) : appmanifest mis de cote puis validate (incident 2026-09-25)' {
        New-Item -ItemType Directory -Path $global:SU_SteamDir -Force | Out-Null
        $steam = Join-Path $global:SU_SteamDir 'steamcmd.cmd'
        # Faux SteamCMD : echoue tant que l'ancien appmanifest est la ; sinon ecrit la nouvelle build.
        @(
            '@echo off',
            'if exist "%~2\steamapps\appmanifest_999001.acf" (',
            '  echo Error! App ''999001'' state is 0x6 after update job.',
            '  exit /b 8',
            ')',
            'echo "buildid" "3"> "%~2\steamapps\appmanifest_999001.acf"',
            'echo Success! App ''999001'' fully installed.'
        ) -join "`r`n" | Set-Content -LiteralPath $steam -Encoding ASCII
        $code = Invoke-SteamUpdateHelper -SteamCmd $steam -Target $global:SU_Target -Log $global:SU_Log -Cache $global:SU_Cache

        $code | Should Be 0
        $log = Get-Content -LiteralPath $global:SU_Log -Raw
        $log | Should Match 'Recuperation automatique reussie'
        $log | Should Match 'Build installee: 3'
        (Get-Content -LiteralPath (Join-Path $global:SU_Target 'steamapps\appmanifest_999001.acf') -Raw) | Should Match '"3"'
        @(Get-ChildItem -LiteralPath (Join-Path $global:SU_Cache 'steamapps') -Filter 'appmanifest_999001.acf.bak_*').Count | Should Be 1
    }

    It 'apres un echec tout recent du cache, les serveurs suivants echouent tout de suite sans relancer SteamCMD' {
        $bad = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Error! App '999001' state is 0x2 after update job."
        Invoke-SteamUpdateHelper -SteamCmd $bad -Target $global:SU_Target -Log $global:SU_Log -Cache $global:SU_Cache | Should Be 1

        $ok = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Success! App '999001' fully installed."
        $log2 = Join-Path (Split-Path $global:SU_Log) 'update2.log'
        $code = Invoke-SteamUpdateHelper -SteamCmd $ok -Target $global:SU_Target -Log $log2 -Cache $global:SU_Cache

        $code | Should Be 1
        (Get-Content -LiteralPath $log2 -Raw) | Should Match 'Echec du cache il y a moins de 5 min'
    }

    It 'echoue quand SteamCMD refuse le dossier d installation (message de l incident)' {
        $steam = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Please set the game install path to something other than the Steam install folder"
        $code = Invoke-SteamUpdateHelper -SteamCmd $steam -Target $global:SU_Target -Log $global:SU_Log

        $code | Should Be 1
    }

    It 'ne relance pas SteamCMD si le cache vient d etre verifie (redemarrages simultanes)' {
        $ok = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Success! App '999001' fully installed."
        Invoke-SteamUpdateHelper -SteamCmd $ok -Target $global:SU_Target -Log $global:SU_Log -Cache $global:SU_Cache | Should Be 0

        # Le 2e serveur : un SteamCMD qui echouerait prouve qu'il n'est pas relance.
        $bad = New-FakeSteamCmd -Dir $global:SU_SteamDir -Output "Error! ne devrait pas etre appele"
        $target2 = Join-Path (Split-Path $global:SU_Target) 'server2'
        $code = Invoke-SteamUpdateHelper -SteamCmd $bad -Target $target2 -Log $global:SU_Log -Cache $global:SU_Cache

        $code | Should Be 0
        (Get-Content -LiteralPath (Join-Path $target2 'Binaries\Game.exe')) | Should Be 'NOUVEAU'
        (Get-Content -LiteralPath $global:SU_Log -Raw) | Should Match 'Cache deja verifie'
    }

    It 'refuse un steamcmd place dans le dossier du serveur' {
        $steam = New-FakeSteamCmd -Dir (Join-Path $global:SU_Target 'steamcmd') -Output "Success! App '999001' fully installed."
        $code = Invoke-SteamUpdateHelper -SteamCmd $steam -Target $global:SU_Target -Log $global:SU_Log

        $code | Should Be 1
    }
}

Describe 'GdSJeuxCore - Restart-GdSServer lit le code de sortie de la mise a jour' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Stop-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true } }
    Mock -CommandName Start-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true; Message = 'demarre' } }
    Mock -CommandName Start-Sleep -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ ServerDir = 'X:\server' } }
    Mock -CommandName Get-GdSActiveGameName -ModuleName GdSJeuxCore -MockWith { 'Palworld' }

    It 'renseigne GameUpdateError quand la mise a jour en cache partage sort avec un code non nul' {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith {
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 3' -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
            $p
        }
        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.Success | Should Be $true
        $r.UpdateInfo.GameUpdateError | Should Match 'code 3'
    }

    It 'ignore le code de sortie d un SteamCMD direct (jeu a un seul serveur, comportement d avant)' {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith {
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 7' -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p
        }
        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.UpdateInfo.GameUpdateError | Should Be $null
    }

    It 'laisse GameUpdateError vide quand la mise a jour reussit (code 0)' {
        Mock -CommandName Start-GdSServerUpdate -ModuleName GdSJeuxCore -MockWith {
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 0' -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
            $p
        }
        $r = Restart-GdSServer -Graceful -WaitSeconds 10 -Update

        $r.UpdateInfo.GameUpdateError | Should Be $null
    }
}

Describe 'GdSJeuxCore - Update-GdSAllServersOfGameFull (Mettre a jour tout complet)' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    BeforeEach {
        $global:FU_Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($n in 'MapA', 'MapB') {
            New-Item -ItemType Directory -Path (Join-Path $global:FU_Root "$n\steamapps") -Force | Out-Null
            '"buildid" "500"' | Set-Content -LiteralPath (Join-Path $global:FU_Root "$n\steamapps\appmanifest_2430930.acf") -Encoding ASCII
        }
        Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { @('MapA', 'MapB') }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            [PSCustomObject]@{
                Config = [PSCustomObject]@{ ServerDir = (Join-Path $global:FU_Root $ServerName); SteamCmdPath = 'X:\steamcmd.exe' }
                Entry  = [PSCustomObject]@{ Name = $ServerName; Game = 'ArkAscended' }
            }
        }
        Mock -CommandName Get-GdSGameAdapterForEntry -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ SteamAppId = '2430930' } }
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $false } }
        Mock -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -MockWith { $true }
        Mock -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Updated = $true; Skipped = $false; Version = '2.05' } }
        Mock -CommandName Get-GdSServerDataPathFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName, $FileName)
            Join-Path $global:FU_Root "$ServerName-update.log"
        }
        Mock -CommandName Update-GdSSteamLatestBuildCache -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BuildId = '500' } }
    }

    It 'met a jour l API de chaque serveur, attend le vrai resultat SteamCMD et compare la build a Steam' {
        Mock -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -MockWith {
            param($ServerName)
            $code = if ($ServerName -eq 'MapB') { 1 } else { 0 }
            if ($code -ne 0) { '2026-09-25 16:36:23  ECHEC: SteamCMD: Error! App state is 0x6' | Set-Content -LiteralPath (Join-Path $global:FU_Root "$ServerName-update.log") }
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList "/c exit $code" -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
            $p
        }
        $r = @(Update-GdSAllServersOfGameFull -Game 'ArkAscended')

        $r.Count | Should Be 2
        Assert-MockCalled -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -Times 2 -Exactly -Scope It
        $a = $r | Where-Object ServerName -eq 'MapA'
        $b = $r | Where-Object ServerName -eq 'MapB'
        $a.Success | Should Be $true
        $a.AddonMessage | Should Match '2\.05'
        $a.UpToDate | Should Be $true
        $b.Success | Should Be $false
        $b.GameMessage | Should Match 'state is 0x6'
    }

    It 'signale un serveur dont la build installee ne correspond pas a la derniere build Steam' {
        Mock -CommandName Update-GdSSteamLatestBuildCache -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BuildId = '600' } }
        Mock -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -MockWith {
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 0' -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
            $p
        }
        $r = @(Update-GdSAllServersOfGameFull -Game 'ArkAscended')

        @($r | Where-Object { $_.Success }).Count | Should Be 0
        $r[0].GameMessage | Should Match 'Steam publie 600'
    }

    It 'ne lance rien sur un serveur encore en marche' {
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $true } }
        Mock -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -MockWith { throw 'ne devrait pas etre appele' }
        $r = @(Update-GdSAllServersOfGameFull -Game 'ArkAscended')

        Assert-MockCalled -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        Assert-MockCalled -CommandName Install-GdSAsaApiUpdate -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        $r[0].GameMessage | Should Match 'en marche'
    }

    It '-ServerNames limite aux serveurs demandes de ce jeu (choix dans le picker GUI)' {
        Mock -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -MockWith {
            $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 0' -WindowStyle Hidden -PassThru
            $null = $p.Handle
            $p | Add-Member -NotePropertyName GdSVerifiedUpdate -NotePropertyValue $true -Force
            $p
        }
        $r = @(Update-GdSAllServersOfGameFull -Game 'ArkAscended' -ServerNames @('MapB', 'Z'))

        # 'Z' n'est pas un serveur de ce jeu (mock Get-GdSServerNamesForGame ne renvoie que MapA/MapB) :
        # jamais mis a jour, meme demande explicitement - meme garde-fou que Start-GdSAllServersOfGame.
        $r.Count | Should Be 1
        $r[0].ServerName | Should Be 'MapB'
        Assert-MockCalled -CommandName Start-GdSServerUpdateFor -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }
}

Remove-Variable -Name FU_Root -Scope Global -ErrorAction SilentlyContinue
Remove-Variable -Name SteamCacheHelper,SteamCache_Steam,SteamCache_Registry,SteamCache_Root,SteamCache_Calls,SU_Target,SU_Cache,SU_Log,SU_SteamDir -Scope Global -ErrorAction SilentlyContinue
