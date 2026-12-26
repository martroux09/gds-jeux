<#
  Cluster ARK entre deux PC sans mot de passe Windows a taper : compte reserve au cluster.

  1) Tests purs (toujours) : cle collee avec le chemin, adresses du pare-feu, mot de passe
     aleatoire, Rejoindre avec ou sans cle, chemins copies avec la cle.
  2) Essai reel (seulement sur la machine jetable de GitHub Actions, en administrateur) : cree
     vraiment le compte, le partage et la regle sur un dossier temporaire, verifie que le compte
     ne peut ouvrir aucune session, puis « Arreter le partage » et verifie que tout est parti.
     Jamais lance sur un vrai PC (variable GITHUB_ACTIONS absente).
  Pester 3.4 : syntaxe `Should Be` ; etat partage avec les mocks par $global:GdSTest_*.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force -DisableNameChecking

Describe 'Cluster : cle collee avec le chemin' {
    It 'aller-retour : le chemin et la cle reviennent intacts' {
        $key = ConvertTo-GdSClusterJoinKey -User 'PC1\gdsjeux-cluster' -Secret 'Abc123xyz'
        $p = ConvertFrom-GdSArkClusterJoinText -Text "  \\10.0.0.5\cluster-ark\#cle=$key  "
        $p.Folder | Should Be '\\10.0.0.5\cluster-ark'
        $p.User | Should Be 'PC1\gdsjeux-cluster'
        $p.Secret | Should Be 'Abc123xyz'
    }
    It 'sans cle : chemin tel quel, aucun identifiant' {
        $p = ConvertFrom-GdSArkClusterJoinText -Text 'D:\cluster-ark'
        $p.Folder | Should Be 'D:\cluster-ark'
        $p.User | Should Be ''
    }
    It 'cle abimee : message clair' {
        { ConvertFrom-GdSArkClusterJoinText -Text '\\10.0.0.5\cluster-ark#cle=pas-du-base64!!' } | Should Throw
    }
}

Describe 'Cluster : adresses permises par le pare-feu' {
    It 'accepte une adresse, un reseau ou une liste' {
        Test-GdSClusterAddressList -Text '192.168.1.25' | Should Be $true
        Test-GdSClusterAddressList -Text '192.168.0.0/16,10.0.0.0/8,172.16.0.0/12' | Should Be $true
    }
    It 'refuse le vide, Any et Internet entier' {
        Test-GdSClusterAddressList -Text '' | Should Be $false
        Test-GdSClusterAddressList -Text 'Any' | Should Be $false
        Test-GdSClusterAddressList -Text '0.0.0.0/0' | Should Be $false
        Test-GdSClusterAddressList -Text '10.0.0.0/4' | Should Be $false
    }
}

Describe 'Cluster : mot de passe du compte reserve' {
    It '32 caracteres, majuscules, minuscules et chiffres, jamais deux fois le meme' {
        $a = New-GdSClusterSecret
        $b = New-GdSClusterSecret
        $a.Length | Should Be 32
        ($a -cmatch '[A-Z]' -and $a -cmatch '[a-z]' -and $a -match '[0-9]') | Should Be $true
        ($a -ceq $b) | Should Be $false
    }
}

Describe 'Cluster : Rejoindre avec ou sans cle' {
    $global:GdSTest_CredCalls = New-Object System.Collections.Generic.List[string]
    Mock -CommandName Set-GdSClusterCredential -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_CredCalls.Add("$Folder|$User|$Secret"); 'h' }
    Mock -CommandName Add-GdSArkProfileToCluster -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ ClusterId = 'gdstest'; Folder = $Folder } }

    It 'avec cle : enregistre la cle puis rejoint le chemin SANS la cle' {
        $global:GdSTest_CredCalls.Clear()
        $key = ConvertTo-GdSClusterJoinKey -User 'PC1\gdsjeux-cluster' -Secret 'S3cretABC'
        $b = Join-GdSArkClusterFromText -ServerName 'Island' -Text "\\10.0.0.5\cluster-ark#cle=$key"
        $b.Folder | Should Be '\\10.0.0.5\cluster-ark'
        $global:GdSTest_CredCalls.Count | Should Be 1
        $global:GdSTest_CredCalls[0] | Should Be '\\10.0.0.5\cluster-ark|PC1\gdsjeux-cluster|S3cretABC'
    }
    It 'sans cle : rien n est enregistre' {
        $global:GdSTest_CredCalls.Clear()
        $null = Join-GdSArkClusterFromText -ServerName 'Island' -Text 'D:\cluster-ark'
        $global:GdSTest_CredCalls.Count | Should Be 0
    }
    It 'cle avec un dossier local : refuse' {
        $key = ConvertTo-GdSClusterJoinKey -User 'PC1\gdsjeux-cluster' -Secret 'S3cretABC'
        { Join-GdSArkClusterFromText -ServerName 'Island' -Text "D:\cluster-ark#cle=$key" } | Should Throw
    }
    Remove-Variable -Name GdSTest_CredCalls -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Cluster : chemins copies avec la cle' {
    $global:GdSTest_Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSKey_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $global:GdSTest_Dir -Force | Out-Null
    Mock -CommandName Get-GdSLocalIPv4Addresses -ModuleName GdSJeuxCore -MockWith { @('10.0.0.5') }
    Mock -CommandName Get-SmbShare -ModuleName GdSJeuxCore -MockWith { @([PSCustomObject]@{ Name = 'cluster-ark'; Path = $global:GdSTest_Dir }) }
    Mock -CommandName Get-GdSClusterShareState -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ ShareName = 'cluster-ark'; Computer = 'PC1'; Account = 'gdsjeux-cluster'; Secret = 'chiffre' } }
    Mock -CommandName Get-GdSClusterShareSecret -ModuleName GdSJeuxCore -MockWith { 'S3cretABC' }

    It 'chaque chemin porte la cle, qui redonne le bon compte' {
        $p = @(Get-GdSArkClusterJoinPaths -Folder $global:GdSTest_Dir)
        $p.Count | Should Be 2
        ($p[1] -like '\\10.0.0.5\cluster-ark#cle=*') | Should Be $true
        $parsed = ConvertFrom-GdSArkClusterJoinText -Text $p[1]
        $parsed.User | Should Be 'PC1\gdsjeux-cluster'
        $parsed.Secret | Should Be 'S3cretABC'
    }
    It 'le champ Rejoindre accepte un chemin avec cle copie' {
        $p = @(Get-GdSArkClusterJoinPaths -Folder $global:GdSTest_Dir)
        Get-GdSArkClusterJoinDefault -ClipboardText $p[1] | Should Be $p[1]
    }
    Remove-Item -LiteralPath $global:GdSTest_Dir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name GdSTest_Dir -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Cluster : nom du compte retrouve par son SID' {
    It 'donne le nom exact « PC\\compte » que Windows connait, dans la langue de Windows' {
        $n = Get-GdSClusterAccountNtName -Sid 'S-1-5-32-544'
        ($n -like '*\*') | Should Be $true
    }
    It 'SID inconnu : rien, sans planter' {
        Get-GdSClusterAccountNtName -Sid 'S-1-5-21-1-2-3-999999' | Should BeNullOrEmpty
    }
}

Describe 'Cluster : fichier de la cle protege' {
    It 'cluster-share.json est protege contre une mise a jour et ignore par Git' {
        Test-GdSUpdateProtectedPath -RelativePath 'cluster-share.json' | Should Be $true
        ((Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.gitignore')) -contains 'cluster-share.json') | Should Be $true
    }
}

$isCiAdmin = ($env:GITHUB_ACTIONS -eq 'true') -and (Test-GdSAdmin)
if ($isCiAdmin) {
    Describe 'Cluster : essai reel du compte reserve (machine jetable GitHub seulement)' {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSShareRoot_" + [guid]::NewGuid().ToString('N'))
        $folder = Join-Path $root 'cluster-ark'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        'fichier joueur' | Set-Content -LiteralPath (Join-Path $folder 'joueur-test') -Encoding ASCII
        # Reproduit le cas de la production (2026-12-25) : un ancien partage du meme nom porte un
        # droit vers un compte qui n'existe plus -> Windows repondait « Le mappage entre le nom de
        # compte et l'ID de securite n'a pas ete effectue ».
        $oldPw = ConvertTo-GdSSecureText -Text ('Aa1' + (New-GdSClusterSecret))
        $null = New-LocalUser -Name 'gdstest-ancien' -Password $oldPw -ErrorAction Stop
        New-SmbShare -Name 'gdstest-cluster' -Path $folder -ChangeAccess "$env:COMPUTERNAME\gdstest-ancien" -ErrorAction Stop | Out-Null
        Remove-LocalUser -Name 'gdstest-ancien'
        $res = New-GdSArkClusterShareAccess -Folder $folder -AllowedAddresses '127.0.0.1' -ShareName 'gdstest-cluster' -Root $root
        $user = Get-LocalUser -Name 'gdsjeux-cluster' -ErrorAction SilentlyContinue

        It 'cree le compte reserve, marque par GDS Jeux, membre d aucun groupe' {
            $user | Should Not BeNullOrEmpty
            $user.Description | Should Be 'GdS Jeux - cluster ARK, partage seulement'
            @(Get-LocalGroupMember -SID 'S-1-5-32-545' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*\gdsjeux-cluster' }).Count | Should Be 0
            @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*\gdsjeux-cluster' }).Count | Should Be 0
        }
        It 'refuse toute ouverture de session (ecran, bureau a distance, tache, service)' {
            $rights = [GdSClusterNative]::GetRights((Get-GdSClusterAccountSidBytes -Sid $user.SID))
            foreach ($r in @('SeDenyInteractiveLogonRight', 'SeDenyRemoteInteractiveLogonRight', 'SeDenyBatchLogonRight', 'SeDenyServiceLogonRight')) {
                ($rights -contains $r) | Should Be $true
            }
        }
        It 'partage seulement pour ce compte, regle limitee aux adresses choisies' {
            $acc = @(Get-SmbShareAccess -Name 'gdstest-cluster' | Where-Object { $_.AccountName -like '*\gdsjeux-cluster' })
            $acc.Count | Should Be 1
            [string]$acc[0].AccessRight | Should Be 'Change'
            $f = Get-NetFirewallRule -Name 'GdSJeux-ClusterArk-SMB' | Get-NetFirewallAddressFilter
            @($f.RemoteAddress) -join ',' | Should Be '127.0.0.1'
        }
        It 'mot de passe garde chiffre, jamais en clair' {
            $raw = Get-Content -LiteralPath (Join-Path $root 'cluster-share.json') -Raw
            $secret = Get-GdSClusterShareSecret -State (Get-GdSClusterShareState -Root $root)
            $secret.Length | Should Be 32
            $raw.Contains($secret) | Should Be $false
        }
        It 'chemins copies avec la cle, qui donnent acces au dossier par le reseau' {
            $p = @($res.Paths) | Where-Object { $_ -like '\\127.0.0.1\*' -or $_ -like "\\$env:COMPUTERNAME\*" } | Select-Object -First 1
            $p | Should Not BeNullOrEmpty
            $parsed = ConvertFrom-GdSArkClusterJoinText -Text $p
            $cred = New-Object System.Management.Automation.PSCredential ($parsed.User, (ConvertTo-GdSSecureText -Text $parsed.Secret))
            $drive = New-PSDrive -Name GdSClTest -PSProvider FileSystem -Root $parsed.Folder -Credential $cred -ErrorAction Stop
            try {
                # La lettre GdSClTest: ouvre la connexion avec la cle ; on ecrit ensuite par le
                # chemin reseau complet (PS 5.1 resout mal -LiteralPath sur une lettre reseau).
                Test-Path -LiteralPath (Join-Path $parsed.Folder 'joueur-test') | Should Be $true
                'ecrit par le reseau' | Set-Content -LiteralPath (Join-Path $parsed.Folder 'ecriture-test') -Encoding ASCII
                Test-Path -LiteralPath (Join-Path $folder 'ecriture-test') | Should Be $true
            } finally { Remove-PSDrive -Name GdSClTest -Force -ErrorAction SilentlyContinue }
        }
        It 'le compte ne peut pas ouvrir de session pour lancer un programme' {
            $secret = Get-GdSClusterShareSecret -State (Get-GdSClusterShareState -Root $root)
            $cred = New-Object System.Management.Automation.PSCredential ("$env:COMPUTERNAME\gdsjeux-cluster", (ConvertTo-GdSSecureText -Text $secret))
            { Start-Process -FilePath 'cmd.exe' -ArgumentList '/c exit 0' -Credential $cred -WindowStyle Hidden -Wait -ErrorAction Stop } | Should Throw
        }
        It 'cle de l autre PC : enregistree puis retiree, seulement la notre' {
            $null = Set-GdSClusterCredential -Folder '\\gdstest-hote\cluster-ark' -User 'gdstest-hote\gdsjeux-cluster' -Secret 'S3cretABC'
            [GdSClusterNative]::ReadCredentialComment('gdstest-hote') | Should Be 'GDS Jeux - cluster ARK'
            Remove-GdSClusterCredential -HostName 'gdstest-hote' | Should Be $true
            [GdSClusterNative]::ReadCredentialComment('gdstest-hote') | Should BeNullOrEmpty
        }
        It 'Arreter le partage : compte, acces, regle et cle retires ; partage d avant, dossier et fichiers gardes' {
            Remove-GdSArkClusterShareAccess -Root $root
            Get-LocalUser -Name 'gdsjeux-cluster' -ErrorAction SilentlyContinue | Should BeNullOrEmpty
            # Le partage existait avant GDS Jeux : il reste, mais le compte reserve n'y a plus acces.
            Get-SmbShare -Name 'gdstest-cluster' -ErrorAction SilentlyContinue | Should Not BeNullOrEmpty
            @(Get-SmbShareAccess -Name 'gdstest-cluster' | Where-Object { $_.AccountName -like '*\gdsjeux-cluster' }).Count | Should Be 0
            Remove-SmbShare -Name 'gdstest-cluster' -Force
            Get-NetFirewallRule -Name 'GdSJeux-ClusterArk-SMB' -ErrorAction SilentlyContinue | Should BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $root 'cluster-share.json') | Should Be $false
            Test-Path -LiteralPath (Join-Path $folder 'joueur-test') | Should Be $true
        }
        try { Remove-GdSArkClusterShareAccess -Root $root } catch {}
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
