<#
  Tests Pester - version publique : comparaison de versions, choix de la mise a jour a proposer
  (sans reseau) et protection des fichiers propres a chaque installation.

  Fonctions pures uniquement : aucun telechargement, aucun fichier reel touche.
  Pester 3.4 : syntaxe `Should Be`.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function New-TestRelease {
    param(
        [string]$Tag = 'v1.1.0',
        [string[]]$AssetNames = @('GdSJeux-Windows-1.1.0.zip', 'GdSJeux-Windows-1.1.0.zip.sha256'),
        [string]$UrlBase = 'https://github.com/exemple/gds-jeux/releases/download/v1.1.0/',
        [bool]$Prerelease = $false
    )
    $assets = @()
    foreach ($n in $AssetNames) {
        $assets += [PSCustomObject]@{ name = $n; browser_download_url = "$UrlBase$n" }
    }
    [PSCustomObject]@{
        tag_name   = $Tag
        draft      = $false
        prerelease = $Prerelease
        body       = 'Notes'
        html_url   = 'https://github.com/exemple/gds-jeux/releases/tag/v1.1.0'
        assets     = $assets
    }
}

Describe 'Test-GdSVersionNewer' {
    It 'reconnait une version plus recente, avec ou sans v' {
        Test-GdSVersionNewer -Candidate 'v1.1.0' -Current '1.0.0' | Should Be $true
        Test-GdSVersionNewer -Candidate '1.0.10' -Current '1.0.9' | Should Be $true
    }
    It 'refuse une version egale ou plus ancienne' {
        Test-GdSVersionNewer -Candidate 'v1.0.0' -Current '1.0.0' | Should Be $false
        Test-GdSVersionNewer -Candidate '0.9.9' -Current '1.0.0' | Should Be $false
    }
    It 'refuse une etiquette qui n est pas une version' {
        Test-GdSVersionNewer -Candidate 'derniere' -Current '1.0.0' | Should Be $false
        Test-GdSVersionNewer -Candidate '' -Current '1.0.0' | Should Be $false
    }
    It 'considere une version locale illisible comme 0.0' {
        Test-GdSVersionNewer -Candidate '1.0.0' -Current 'abc' | Should Be $true
    }
}

Describe 'Select-GdSReleaseUpdate' {
    It 'propose une version plus recente avec son zip et son empreinte' {
        $u = Select-GdSReleaseUpdate -Release (New-TestRelease) -InstalledVersion '1.0.0'
        $u.Version | Should Be '1.1.0'
        $u.ZipName | Should Be 'GdSJeux-Windows-1.1.0.zip'
        $u.ShaUrl | Should Be 'https://github.com/exemple/gds-jeux/releases/download/v1.1.0/GdSJeux-Windows-1.1.0.zip.sha256'
    }
    It 'ne propose rien si deja a jour' {
        Select-GdSReleaseUpdate -Release (New-TestRelease) -InstalledVersion '1.1.0' | Should Be $null
    }
    It 'ne propose rien sans fichier d empreinte .sha256' {
        $r = New-TestRelease -AssetNames @('GdSJeux-Windows-1.1.0.zip')
        Select-GdSReleaseUpdate -Release $r -InstalledVersion '1.0.0' | Should Be $null
    }
    It 'ne propose pas une pre-version' {
        Select-GdSReleaseUpdate -Release (New-TestRelease -Prerelease $true) -InstalledVersion '1.0.0' | Should Be $null
    }
    It 'refuse un telechargement hors de github.com' {
        $r = New-TestRelease -UrlBase 'https://exemple.invalid/'
        Select-GdSReleaseUpdate -Release $r -InstalledVersion '1.0.0' | Should Be $null
    }
}

Describe 'Test-GdSUpdateProtectedPath' {
    It 'protege les reglages et profils de l installation' {
        Test-GdSUpdateProtectedPath -RelativePath 'config.json' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'servers.json' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'servers\MonArk\config.json' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'backups/MonArk/a.zip' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'steamcmd\steamcmd.exe' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'gdsjeux-crash.log' | Should Be $true
        Test-GdSUpdateProtectedPath -RelativePath 'update-settings.json' | Should Be $true
    }
    It 'laisse remplacer les fichiers du programme' {
        Test-GdSUpdateProtectedPath -RelativePath 'GdSJeux.ps1' | Should Be $false
        Test-GdSUpdateProtectedPath -RelativePath 'Modules\GdSJeuxCore.psm1' | Should Be $false
        Test-GdSUpdateProtectedPath -RelativePath 'config.json.example' | Should Be $false
        Test-GdSUpdateProtectedPath -RelativePath 'VERSION' | Should Be $false
    }
}

# --- Installation neuve : aucun profil cree automatiquement -------------------------------------
$global:PubRegRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPublicRegTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:PubRegRoot -Force | Out-Null

function Invoke-PubRegistry {
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:PubRegPath
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
        Get-GdSServersRegistry
    }
}

function Invoke-PubHasProfile {
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:PubRegPath
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
        Test-GdSHasUsableProfile
    }
}

Describe 'Installation neuve sans profil' {
    It 'cree un registre VIDE (pas de profil Palworld Principal) quand servers.json est absent' {
        $global:PubRegPath = Join-Path $global:PubRegRoot 'absent-servers.json'
        $reg = Invoke-PubRegistry
        @($reg.Servers).Count | Should Be 0
        $reg.ActiveServer | Should Be ''
        Test-Path -LiteralPath $global:PubRegPath | Should Be $true
    }
    It 'Test-GdSHasUsableProfile est faux sans aucun profil' {
        $global:PubRegPath = Join-Path $global:PubRegRoot 'vide-servers.json'
        Invoke-PubHasProfile | Should Be $false
    }
    It 'Test-GdSHasUsableProfile est faux si le seul profil n a plus son config.json' {
        $global:PubRegPath = Join-Path $global:PubRegRoot 'fantome-servers.json'
        [PSCustomObject]@{
            Servers      = @([PSCustomObject]@{ Name = 'Fantome'; ConfigPath = (Join-Path $global:PubRegRoot 'nexistepas\config.json'); IsDefault = $false; Game = 'Palworld' })
            ActiveServer = 'Fantome'
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $global:PubRegPath -Encoding UTF8
        Invoke-PubHasProfile | Should Be $false
    }
    It 'Test-GdSHasUsableProfile est vrai des qu un profil a son config.json' {
        $dir = Join-Path $global:PubRegRoot 'MonServeur'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $cfgPath = Join-Path $dir 'config.json'
        '{}' | Set-Content -LiteralPath $cfgPath -Encoding UTF8
        $global:PubRegPath = Join-Path $global:PubRegRoot 'ok-servers.json'
        [PSCustomObject]@{
            Servers      = @([PSCustomObject]@{ Name = 'MonServeur'; ConfigPath = $cfgPath; IsDefault = $false; Game = 'Palworld' })
            ActiveServer = 'MonServeur'
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $global:PubRegPath -Encoding UTF8
        Invoke-PubHasProfile | Should Be $true
    }
}

Remove-Item -LiteralPath $global:PubRegRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name PubRegRoot, PubRegPath -Scope Global -ErrorAction SilentlyContinue

# --- Serveur Palworld neuf : PalWorldSettings.ini absent avant l'installation ------------------
Describe 'Palworld neuf sans PalWorldSettings.ini' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPalIni_" + [guid]::NewGuid().ToString('N'))
    $iniRel = 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'

    It 'ReadConfigFields renvoie des champs vides au lieu d une erreur avant l installation' {
        $dir = Join-Path $root 'avant'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $cfg = [PSCustomObject]@{ ServerDir = $dir; SettingsIniPath = (Join-Path $dir $iniRel) }
        $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Name = 'Test'; Game = 'Palworld' })
        $values = & $adapter.ReadConfigFields $cfg
        $values.Count | Should Be 0
        Test-Path -LiteralPath $cfg.SettingsIniPath | Should Be $false
    }

    It 'cree PalWorldSettings.ini depuis DefaultPalWorldSettings.ini une fois le serveur installe' {
        $dir = Join-Path $root 'apres'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        "[/Script/Pal.PalGameWorldSettings]`r`nOptionSettings=(ServerName=""Mon serveur"",PublicPort=8211)" |
            Set-Content -LiteralPath (Join-Path $dir 'DefaultPalWorldSettings.ini') -Encoding UTF8
        $cfg = [PSCustomObject]@{ ServerDir = $dir; SettingsIniPath = (Join-Path $dir $iniRel) }
        $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Name = 'Test'; Game = 'Palworld' })
        $values = & $adapter.ReadConfigFields $cfg
        Test-Path -LiteralPath $cfg.SettingsIniPath | Should Be $true
        $values['ServerName'] | Should Be 'Mon serveur'
    }

    It 'ne remplace jamais un PalWorldSettings.ini existant' {
        $dir = Join-Path $root 'existant'
        $ini = Join-Path $dir $iniRel
        New-Item -ItemType Directory -Path (Split-Path -Parent $ini) -Force | Out-Null
        "OptionSettings=(ServerName=""Le mien"")" | Set-Content -LiteralPath $ini -Encoding UTF8
        "OptionSettings=(ServerName=""Modele"")" | Set-Content -LiteralPath (Join-Path $dir 'DefaultPalWorldSettings.ini') -Encoding UTF8
        $cfg = [PSCustomObject]@{ ServerDir = $dir; SettingsIniPath = $ini }
        Initialize-GdSPalWorldSettingsIni -Cfg $cfg | Should Be $true
        (Get-Content -LiteralPath $ini -Raw) -match 'Le mien' | Should Be $true
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Test-GdSServerFilesPresent' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxFiles_" + [guid]::NewGuid().ToString('N'))
    It 'faux pour un dossier absent ou vide' {
        Test-GdSServerFilesPresent -ServerDir (Join-Path $root 'absent') | Should Be $false
        $vide = Join-Path $root 'vide'
        New-Item -ItemType Directory -Path $vide -Force | Out-Null
        Test-GdSServerFilesPresent -ServerDir $vide | Should Be $false
    }
    It 'faux si SteamCMD n a laisse que le dossier steamapps (telechargement rate)' {
        $d = Join-Path $root 'rate'
        New-Item -ItemType Directory -Path (Join-Path $d 'steamapps') -Force | Out-Null
        Test-GdSServerFilesPresent -ServerDir $d | Should Be $false
    }
    It 'vrai des que des fichiers du jeu sont la' {
        $d = Join-Path $root 'ok'
        New-Item -ItemType Directory -Path (Join-Path $d 'steamapps') -Force | Out-Null
        '' | Set-Content -LiteralPath (Join-Path $d 'PalServer.exe')
        Test-GdSServerFilesPresent -ServerDir $d | Should Be $true
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'New-GdSDesktopShortcut' {
    It 'cree le raccourci GDS Jeux vers le lanceur silencieux, avec l icone' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxLnk_" + [guid]::NewGuid().ToString('N'))
        $lnk = New-GdSDesktopShortcut -Folder $dir
        Test-Path -LiteralPath $lnk | Should Be $true
        $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
        $sc.Arguments -like '*Launch GdS Jeux (silencieux).vbs*' | Should Be $true
        $sc.IconLocation -like '*gdsjeux-logo.ico*' | Should Be $true
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Repair-GdSDesktopShortcut' {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxLnkFix_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $shell = New-Object -ComObject WScript.Shell
    It 'ne cree pas de raccourci s il n y en a pas' {
        Repair-GdSDesktopShortcut -Folder $dir | Should Be $false
        Test-Path -LiteralPath (Join-Path $dir 'GDS Jeux.lnk') | Should Be $false
    }
    It 'remplace l ancienne icone, une seule fois' {
        $lnk = New-GdSDesktopShortcut -Folder $dir
        $sc = $shell.CreateShortcut($lnk)
        $sc.IconLocation = 'C:\Ancien\assets\gdsjeux_icon.ico'
        $sc.Save()
        Repair-GdSDesktopShortcut -Folder $dir | Should Be $true
        $shell.CreateShortcut($lnk).IconLocation -like '*gdsjeux-logo.ico*' | Should Be $true
        Repair-GdSDesktopShortcut -Folder $dir | Should Be $false
    }
    It 'ne touche pas au raccourci d une autre installation' {
        $lnk = New-GdSDesktopShortcut -Folder $dir
        $sc = $shell.CreateShortcut($lnk)
        $sc.Arguments = '"C:\Autre\Launch GdS Jeux (silencieux).vbs"'
        $sc.IconLocation = 'C:\Autre\assets\gdsjeux_icon.ico'
        $sc.Save()
        Repair-GdSDesktopShortcut -Folder $dir | Should Be $false
        $shell.CreateShortcut($lnk).IconLocation -like '*Autre*' | Should Be $true
    }
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-GdSSteamCmdProgress' {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxProg_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    It 'renvoie $null sans journal ou sans ligne de progression' {
        Get-GdSSteamCmdProgress -LogFile (Join-Path $dir 'absent.log') | Should Be $null
        $f = Join-Path $dir 'debut.log'
        "Redirecting stderr to 'logs\stderr.txt'`r`nLoading Steam API...OK" | Set-Content -LiteralPath $f -Encoding ASCII
        Get-GdSSteamCmdProgress -LogFile $f | Should Be $null
    }
    It 'lit la DERNIERE progression et son etape' {
        $f = Join-Path $dir 'progression.log'
        @(
            ' Update state (0x3) reconfiguring, progress: 0.00 (0 / 0)',
            ' Update state (0x61) downloading, progress: 12.50 (100 / 800)',
            ' Update state (0x61) downloading, progress: 42.37 (339 / 800)'
        ) | Set-Content -LiteralPath $f -Encoding ASCII
        $p = Get-GdSSteamCmdProgress -LogFile $f
        $p.Percent | Should Be 42.37
        $p.Phase | Should Be 'telechargement'
    }
    It 'reconnait la verification' {
        $f = Join-Path $dir 'verif.log'
        ' Update state (0x5) verifying install, progress: 88.10 (1 / 2)' | Set-Content -LiteralPath $f -Encoding ASCII
        (Get-GdSSteamCmdProgress -LogFile $f).Phase | Should Be 'verification'
    }
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-GdSUpdateCheck (bouton Mettre a jour GDS Jeux)' {
    $base = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxCheck_" + [guid]::NewGuid().ToString('N'))

    function New-CheckRoot {
        param([string]$Name, [string]$Repository = 'exemple/gds-jeux', [switch]$WithGit)
        $r = Join-Path $base $Name
        New-Item -ItemType Directory -Path $r -Force | Out-Null
        '1.0.0' | Set-Content -LiteralPath (Join-Path $r 'VERSION') -Encoding ASCII
        ('{ "Repository": "' + $Repository + '", "AssetPattern": "GdSJeux-Windows-*.zip" }') | Set-Content -LiteralPath (Join-Path $r 'update.json') -Encoding ASCII
        if ($WithGit) { New-Item -ItemType Directory -Path (Join-Path $r '.git') -Force | Out-Null }
        $r
    }

    It 'dossier de developpement (Git) : ne verifie rien' {
        $r = New-CheckRoot -Name 'git' -WithGit
        (Get-GdSUpdateCheck -Root $r).State | Should Be 'DevClone'
    }

    It 'sans depot indique : desactive' {
        $r = New-CheckRoot -Name 'sansdepot' -Repository ''
        (Get-GdSUpdateCheck -Root $r).State | Should Be 'Disabled'
    }

    It 'depot prive ou sans version (404) : message clair, sans planter' {
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { throw 'Le serveur distant a retourne une erreur : (404) Introuvable.' }
        $r = New-CheckRoot -Name 'prive'
        $c = Get-GdSUpdateCheck -Root $r
        $c.State | Should Be 'Unreachable'
        $c.Message -like '*exemple/gds-jeux*' | Should Be $true
    }

    It 'hors ligne : message clair, sans planter' {
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { throw 'Impossible de se connecter au serveur distant.' }
        $r = New-CheckRoot -Name 'horsligne'
        (Get-GdSUpdateCheck -Root $r).State | Should Be 'Error'
    }

    It 'nouvelle version publiee : disponible, avec la version' {
        $global:CheckRelease = New-TestRelease -Tag 'v1.1.0'
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { $global:CheckRelease }
        $r = New-CheckRoot -Name 'dispo'
        $c = Get-GdSUpdateCheck -Root $r
        $c.State | Should Be 'Available'
        $c.Release.Version | Should Be '1.1.0'
        $c.Installed | Should Be '1.0.0'
    }

    It 'deja a jour' {
        $global:CheckRelease = New-TestRelease -Tag 'v1.0.0' -AssetNames @('GdSJeux-Windows-1.0.0.zip', 'GdSJeux-Windows-1.0.0.zip.sha256')
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { $global:CheckRelease }
        $r = New-CheckRoot -Name 'ajour'
        (Get-GdSUpdateCheck -Root $r).State | Should Be 'UpToDate'
    }

    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name CheckRelease -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Palworld : PalWorldSettings.ini vide cree par le jeu' {
    It 'remplace un .ini sans ligne OptionSettings par le modele, en gardant une copie' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPalVide_" + [guid]::NewGuid().ToString('N'))
        $ini = Join-Path $dir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
        New-Item -ItemType Directory -Path (Split-Path -Parent $ini) -Force | Out-Null
        '' | Set-Content -LiteralPath $ini -Encoding ASCII
        "[/Script/Pal.PalGameWorldSettings]`r`nOptionSettings=(ServerName=""Modele"")" | Set-Content -LiteralPath (Join-Path $dir 'DefaultPalWorldSettings.ini') -Encoding UTF8
        $cfg = [PSCustomObject]@{ ServerDir = $dir; SettingsIniPath = $ini }
        Initialize-GdSPalWorldSettingsIni -Cfg $cfg | Should Be $true
        (Get-Content -LiteralPath $ini -Raw) -match 'OptionSettings=' | Should Be $true
        @(Get-ChildItem -LiteralPath (Split-Path -Parent $ini) -Filter 'PalWorldSettings.ini.bak_*').Count | Should Be 1
        $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Name = 'Test'; Game = 'Palworld' })
        (& $adapter.ReadConfigFields $cfg)['ServerName'] | Should Be 'Modele'
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'sans modele, un .ini vide donne des champs vides au lieu d une erreur' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxPalVide2_" + [guid]::NewGuid().ToString('N'))
        $ini = Join-Path $dir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
        New-Item -ItemType Directory -Path (Split-Path -Parent $ini) -Force | Out-Null
        '' | Set-Content -LiteralPath $ini -Encoding ASCII
        $cfg = [PSCustomObject]@{ ServerDir = $dir; SettingsIniPath = $ini }
        $adapter = Get-GdSGameAdapterForEntry -Entry ([PSCustomObject]@{ Name = 'Test'; Game = 'Palworld' })
        (& $adapter.ReadConfigFields $cfg).Count | Should Be 0
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Bascule entre profils de jeux differents' {
    It 'chaque profil garde son propre dossier, et Palworld s ouvre meme avec un .ini vide' {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxBascule_" + [guid]::NewGuid().ToString('N'))
        $palDir = Join-Path $root 'Nouveau dossier'
        $conanDir = Join-Path $root 'Conan'
        $palIni = Join-Path $palDir 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
        New-Item -ItemType Directory -Path (Split-Path -Parent $palIni) -Force | Out-Null
        New-Item -ItemType Directory -Path $conanDir -Force | Out-Null
        '' | Set-Content -LiteralPath $palIni -Encoding ASCII
        $palCfgPath = Join-Path $root 'Test1.json'
        $conanCfgPath = Join-Path $root 'Conan1.json'
        [PSCustomObject]@{ ServerDir = $palDir; SettingsIniPath = $palIni } | ConvertTo-Json | Set-Content -LiteralPath $palCfgPath -Encoding UTF8
        [PSCustomObject]@{ ServerDir = $conanDir } | ConvertTo-Json | Set-Content -LiteralPath $conanCfgPath -Encoding UTF8
        $global:BasculeReg = Join-Path $root 'servers.json'
        [PSCustomObject]@{
            Servers = @(
                [PSCustomObject]@{ Name = 'Conan1'; Game = 'ConanExiles'; ConfigPath = $conanCfgPath; IsDefault = $true },
                [PSCustomObject]@{ Name = 'Test1'; Game = 'Palworld'; ConfigPath = $palCfgPath; IsDefault = $false }
            )
            ActiveServer = 'Conan1'
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $global:BasculeReg -Encoding UTF8

        $dirs = InModuleScope GdSJeuxCore {
            $oldReg = $script:ServersRegistryPath
            $script:ServersRegistryPath = $global:BasculeReg
            $script:ActiveServerName = $null
            $script:ActiveServerNameIsPinned = $false
            $out = @()
            foreach ($name in @('Conan1', 'Test1', 'Conan1', 'Test1')) {
                Set-GdSActiveServer -Name $name
                $cfg = Get-GdSConfig
                $entry = Get-GdSActiveServerEntry
                $adapter = Get-GdSGameAdapterForEntry -Entry $entry
                if ($entry.Game -eq 'Palworld') { & $adapter.ReadConfigFields $cfg | Out-Null }
                $out += "$name|$($cfg.ServerDir)"
            }
            $script:ServersRegistryPath = $oldReg
            $script:ActiveServerName = $null
            $out
        }

        $dirs[0] | Should Be "Conan1|$conanDir"
        $dirs[1] | Should Be "Test1|$palDir"
        $dirs[2] | Should Be "Conan1|$conanDir"
        $dirs[3] | Should Be "Test1|$palDir"
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Boutons Guide et Nous joindre' {
    It 'le guide livre est trouve, en page web, avec le lien Discord' {
        $links = Get-GdSHelpLinks
        $links.GuideFound | Should Be $true
        $links.GuidePath -like '*GUIDE.html' | Should Be $true
        $links.ContactUrl | Should Be 'https://discord.gg/XmEFgNcSGw'
        (Get-Content -LiteralPath $links.GuidePath -Raw -Encoding UTF8) -match 'discord\.gg/XmEFgNcSGw' | Should Be $true
    }
    It 'en anglais, ouvre le guide anglais (et le francais si l''anglais manque)' {
        $links = Get-GdSHelpLinks -Language 'en'
        $links.GuidePath -like '*GUIDE.en.html' | Should Be $true
        $links.GuideFound | Should Be $true
        (Get-GdSHelpLinks -Language 'fr').GuidePath -like '*GUIDE.html' | Should Be $true
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxAideEn_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'docs') -Force | Out-Null
        '# Guide' | Set-Content -LiteralPath (Join-Path $root 'docs\GUIDE.md') -Encoding UTF8
        (Get-GdSHelpLinks -Root $root -Language 'en').GuidePath -like '*GUIDE.md' | Should Be $true
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'sans page web, se rabat sur GUIDE.md' {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxAide_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'docs') -Force | Out-Null
        '# Guide' | Set-Content -LiteralPath (Join-Path $root 'docs\GUIDE.md') -Encoding UTF8
        $links = Get-GdSHelpLinks -Root $root
        $links.GuidePath -like '*GUIDE.md' | Should Be $true
        $links.GuideFound | Should Be $true
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'la fenetre a les deux boutons' {
        $xaml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\GdSJeux.ps1') -Raw -Encoding UTF8
        $xaml -match 'Name="BtnHelpGuide"' | Should Be $true
        $xaml -match 'Name="BtnHelpContact" Content="Nous joindre"' | Should Be $true
    }
}

Describe 'Guide en anglais' {
    It 'la page anglaise existe, avec le lien Discord, et les deux pages se repondent' {
        $docs = Join-Path $PSScriptRoot '..\docs'
        $fr = Get-Content -LiteralPath (Join-Path $docs 'GUIDE.html') -Raw -Encoding UTF8
        $en = Get-Content -LiteralPath (Join-Path $docs 'GUIDE.en.html') -Raw -Encoding UTF8
        $en -match 'discord\.gg/XmEFgNcSGw' | Should Be $true
        $fr -match 'href="GUIDE\.en\.html"' | Should Be $true
        $en -match 'href="GUIDE\.html"' | Should Be $true
    }
}
