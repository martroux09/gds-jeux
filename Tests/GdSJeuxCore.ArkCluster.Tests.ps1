<#
  Cluster ARK de la version publique : creer / rejoindre / quitter, verification avant demarrage,
  demarrage automatique sans service, compte du service. Tout se passe dans un dossier temporaire
  jetable : aucun vrai serveur, service ni partage n'est touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -DisableNameChecking

$global:ClusterTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxCluster_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ClusterTestRoot -Force | Out-Null

function New-ClusterTestRegistry {
    <# Registre de test : un profil ARK (ArkA), un profil ARK avec ligne de commande capturee
       (ArkProd) et un profil Palworld (Pal). #>
    $servers = @()
    foreach ($p in @(
            @{ Name = 'ArkA'; Game = 'ArkAscended'; Cfg = @{ ServerDir = 'C:\X'; ClusterId = ''; ClusterDirOverride = ''; ServiceName = 'GdSArk_ArkA' } },
            @{ Name = 'ArkProd'; Game = 'ArkAscended'; Cfg = @{ ServerDir = 'C:\Y'; ClusterId = ''; ClusterDirOverride = ''; RawCommandLine = 'TheIsland_WP -clusterid=prod'; ServiceName = 'GdSArk_ArkProd' } },
            @{ Name = 'Pal'; Game = 'Palworld'; Cfg = @{ ServerDir = 'C:\Z'; ServiceName = 'PalworldServer_Pal' } })) {
        $path = Join-Path $global:ClusterTestRoot "$($p.Name).json"
        [PSCustomObject]$p.Cfg | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
        $servers += [PSCustomObject]@{ Name = $p.Name; Game = $p.Game; ConfigPath = $path; IsDefault = $false }
    }
    $global:ClusterRegPath = Join-Path $global:ClusterTestRoot 'servers.json'
    [PSCustomObject]@{ Servers = $servers; ActiveServer = 'ArkA' } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $global:ClusterRegPath -Encoding UTF8
    InModuleScope GdSJeuxCore {
        $script:ServersRegistryPath = $global:ClusterRegPath
        $script:ActiveServerName = $null
        $script:ActiveServerNameIsPinned = $false
    }
}

function Get-ClusterTestConfig([string]$Name) {
    Get-Content -LiteralPath (Join-Path $global:ClusterTestRoot "$Name.json") -Raw | ConvertFrom-Json
}

Describe 'Cluster ARK : le pont' {
    It 'cree le dossier et un identifiant valide' {
        $dir = Join-Path $global:ClusterTestRoot 'pont1'
        $b = New-GdSArkCluster -Folder $dir -Name 'Test'
        Test-GdSArkClusterIdFormat -ClusterId $b.ClusterId | Should Be $true
        (Get-GdSArkClusterBridge -Folder $dir).ClusterId | Should Be $b.ClusterId
    }
    It 'refuse de recreer un cluster dans le meme dossier (l ID ne change jamais)' {
        $dir = Join-Path $global:ClusterTestRoot 'pont2'
        New-GdSArkCluster -Folder $dir | Out-Null
        { New-GdSArkCluster -Folder $dir } | Should Throw
    }
    It 'un dossier sans pont n est pas un cluster' {
        $dir = Join-Path $global:ClusterTestRoot 'vide'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        { Get-GdSArkClusterBridge -Folder $dir } | Should Throw
        { Get-GdSArkClusterBridge -Folder (Join-Path $global:ClusterTestRoot 'absent') } | Should Throw
    }
    It 'teste si le dossier repond et accepte l ecriture' {
        (Test-GdSArkClusterFolder -Folder $global:ClusterTestRoot).Ok | Should Be $true
        (Test-GdSArkClusterFolder -Folder (Join-Path $global:ClusterTestRoot 'absent')).Ok | Should Be $false
    }
}

Describe 'Cluster ARK : rejoindre et quitter' {
    New-ClusterTestRegistry
    $dir = Join-Path $global:ClusterTestRoot 'cluster-ark'
    $bridge = New-GdSArkCluster -Folder $dir

    It 'relie un profil ARK : ID et dossier lus dans le pont' {
        Add-GdSArkProfileToCluster -ServerName 'ArkA' -Folder $dir | Out-Null
        $cfg = Get-ClusterTestConfig 'ArkA'
        $cfg.ClusterId | Should Be $bridge.ClusterId
        $cfg.ClusterDirOverride | Should Be $dir
    }
    It 'ne touche jamais un profil qui rejoue sa ligne de commande capturee' {
        { Add-GdSArkProfileToCluster -ServerName 'ArkProd' -Folder $dir } | Should Throw
        (Get-ClusterTestConfig 'ArkProd').ClusterDirOverride | Should Be ''
    }
    It 'refuse un serveur qui n est pas ARK' {
        { Add-GdSArkProfileToCluster -ServerName 'Pal' -Folder $dir } | Should Throw
    }
    It 'quitter le cluster vide les deux champs sans toucher au dossier' {
        Remove-GdSArkProfileFromCluster -ServerName 'ArkA'
        $cfg = Get-ClusterTestConfig 'ArkA'
        $cfg.ClusterId | Should Be ''
        $cfg.ClusterDirOverride | Should Be ''
        Test-Path -LiteralPath (Join-Path $dir 'gdsjeux-cluster.json') | Should Be $true
    }
}

Describe 'Cluster ARK : verification avant demarrage' {
    $dir = Join-Path $global:ClusterTestRoot 'verif'
    $bridge = New-GdSArkCluster -Folder $dir
    It 'rien a signaler sans cluster, et pour un autre jeu' {
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ClusterId = ''; ClusterDirOverride = '' }) | Should Be $null
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ServerDir = 'C:\Pal' }) | Should Be $null
    }
    It 'rien a signaler pour une ligne de commande capturee' {
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ClusterId = 'x'; ClusterDirOverride = 'Z:\absent'; RawCommandLine = 'abc' }) | Should Be $null
    }
    It 'bloque si le dossier du cluster ne repond pas' {
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ClusterId = 'x'; ClusterDirOverride = (Join-Path $global:ClusterTestRoot 'absent') }) | Should Not BeNullOrEmpty
    }
    It 'bloque si l ID ne correspond pas au pont' {
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ClusterId = 'autre123'; ClusterDirOverride = $dir }) | Should Not BeNullOrEmpty
    }
    It 'laisse passer un cluster joignable avec le bon ID' {
        Get-GdSArkClusterStartProblem -Cfg ([PSCustomObject]@{ ClusterId = $bridge.ClusterId; ClusterDirOverride = $dir }) | Should Be $null
    }
    It 'Start-GdSServerFor ne demarre rien si le dossier ne repond pas' {
        New-ClusterTestRegistry
        $cfgPath = Join-Path $global:ClusterTestRoot 'ArkA.json'
        [PSCustomObject]@{ ServerDir = 'C:\X'; ClusterId = 'abc123'; ClusterDirOverride = (Join-Path $global:ClusterTestRoot 'absent'); ServiceName = 'GdSArk_ArkA' } | ConvertTo-Json | Set-Content -LiteralPath $cfgPath -Encoding UTF8
        Mock -CommandName Get-GdSServerStatusFor -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $false } }
        Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith { throw 'ne doit pas etre appele' }
        $r = Start-GdSServerFor -ServerName 'ArkA'
        $r.Success | Should Be $false
        $r.Message -match 'cluster' | Should Be $true
        Assert-MockCalled -CommandName Start-Process -ModuleName GdSJeuxCore -Times 0
    }
}

Describe 'Demarrage automatique sans service' {
    It 'cree et retire le raccourci de demarrage de session' {
        $startup = Join-Path $global:ClusterTestRoot 'Demarrage'
        Set-GdSStartWithWindows -Enabled $true -StartupFolder $startup | Should Be $true
        Test-GdSStartWithWindows -StartupFolder $startup | Should Be $true
        Set-GdSStartWithWindows -Enabled $false -StartupFolder $startup | Should Be $false
        Test-GdSStartWithWindows -StartupFolder $startup | Should Be $false
    }
    It 'eteint par defaut, puis liste seulement les serveurs coches' {
        New-ClusterTestRegistry
        @(Get-GdSAutoStartServerNames).Count | Should Be 0
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $true
        $names = @(Get-GdSAutoStartServerNames)
        $names.Count | Should Be 1
        $names[0] | Should Be 'ArkA'
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $false
        @(Get-GdSAutoStartServerNames).Count | Should Be 0
    }
}

Describe 'Cocher la case ne demarre rien sur-le-champ' {
    It 'un serveur coche apres l ouverture de GDS Jeux attend la prochaine ouverture' {
        New-ClusterTestRegistry
        $atOpen = @(Get-GdSAutoStartServerNames)
        $atOpen.Count | Should Be 0
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $true
        @(Get-GdSAutoStartServerNames -Among $atOpen).Count | Should Be 0
        @(Get-GdSAutoStartServerNames).Count | Should Be 1
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $false
    }
    It 'un serveur decoche apres l ouverture n est plus demarre' {
        New-ClusterTestRegistry
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $true
        $atOpen = @(Get-GdSAutoStartServerNames)
        Set-GdSProfileAutoStart -ServerName 'ArkA' -Enabled $false
        @(Get-GdSAutoStartServerNames -Among $atOpen).Count | Should Be 0
    }
    It 'la fenetre releve la liste une seule fois, a l ouverture' {
        $gui = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\GdSJeux.ps1') -Raw -Encoding UTF8
        $gui -match 'Get-GdSAutoStartServerNames -Among \$script:AutoStartAtOpen' | Should Be $true
        $gui -match '\$ChkProfileAutoStart\.Add_Click\(\{[^}]*Start-GdSServer' | Should Be $false
        $gui -match '\$ChkStartWithWindows\.Add_Click\(\{[^}]*Start-Process' | Should Be $false
    }
}

Describe 'Service sous le compte Windows' {
    It 'refuse clairement un compte sans mot de passe' {
        $cred = New-Object System.Management.Automation.PSCredential('Martin', (New-Object System.Security.SecureString))
        { Set-GdSServiceAccountFor -ServerName 'ArkA' -Credential $cred } | Should Throw
        try { Set-GdSServiceAccountFor -ServerName 'ArkA' -Credential $cred } catch { $_.Exception.Message -match 'mot de passe' | Should Be $true }
    }
    It 'nom de partage : lettres, chiffres, - et _ seulement' {
        Test-GdSArkClusterShareName -ShareName 'cluster-ark' | Should Be $true
        Test-GdSArkClusterShareName -ShareName 'mauvais nom' | Should Be $false
    }
}

Remove-Item -LiteralPath $global:ClusterTestRoot -Recurse -Force -ErrorAction SilentlyContinue

Describe 'Cluster ARK : chemin pour rejoindre (copier / pre-remplir)' {
    $global:GdSTest_ClusterDir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSClusterJoin_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $global:GdSTest_ClusterDir -Force | Out-Null
    Mock -CommandName Get-GdSLocalIPv4Addresses -ModuleName GdSJeuxCore -MockWith { @('192.168.1.20', '10.0.0.5') }

    It 'dossier local partage : nom du PC puis chaque adresse IP' {
        Mock -CommandName Get-SmbShare -ModuleName GdSJeuxCore -MockWith {
            @([PSCustomObject]@{ Name = 'ADMIN$'; Path = 'C:\Windows' },
              [PSCustomObject]@{ Name = 'cluster-ark'; Path = $global:GdSTest_ClusterDir })
        }
        $p = @(Get-GdSArkClusterJoinPaths -Folder $global:GdSTest_ClusterDir)
        $p.Count | Should Be 3
        $p[0] | Should Be "\\$env:COMPUTERNAME\cluster-ark"
        $p[1] | Should Be '\\192.168.1.20\cluster-ark'
        $p[2] | Should Be '\\10.0.0.5\cluster-ark'
    }

    It 'dossier local pas encore partage : aucun chemin' {
        Mock -CommandName Get-SmbShare -ModuleName GdSJeuxCore -MockWith { @() }
        @(Get-GdSArkClusterJoinPaths -Folder $global:GdSTest_ClusterDir).Count | Should Be 0
    }

    It 'dossier deja reseau : ce chemin tel quel' {
        @(Get-GdSArkClusterJoinPaths -Folder '\\192.168.1.20\cluster-ark\')[0] | Should Be '\\192.168.1.20\cluster-ark'
    }

    It 'pre-remplissage : chemin reseau copie dans le presse-papiers' {
        Get-GdSArkClusterJoinDefault -ClipboardText "  \\192.168.1.20\cluster-ark  " | Should Be '\\192.168.1.20\cluster-ark'
    }

    It 'pre-remplissage : sinon le dossier de cluster d un profil de ce PC' {
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Servers = @([PSCustomObject]@{ Name = 'Island' }, [PSCustomObject]@{ Name = 'Center' }) }
        }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            if ($ServerName -eq 'Center') { [PSCustomObject]@{ Config = [PSCustomObject]@{ ClusterDirOverride = 'D:\cluster-ark' } } }
            else { [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = 'D:\Island' } } }
        }
        Get-GdSArkClusterJoinDefault -ClipboardText 'du texte qui n est pas un chemin' -ServerName 'Island' | Should Be 'D:\cluster-ark'
    }

    It 'pre-remplissage : vide quand rien n est connu' {
        Mock -CommandName Get-GdSServersRegistry -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Servers = @() } }
        Get-GdSArkClusterJoinDefault -ClipboardText '' | Should Be ''
    }

    Remove-Item -LiteralPath $global:GdSTest_ClusterDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name GdSTest_ClusterDir -Scope Global -ErrorAction SilentlyContinue
}
