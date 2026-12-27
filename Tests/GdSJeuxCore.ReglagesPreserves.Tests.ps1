<#
  Tests Pester - un seul GdS Jeux (production + version publique), 2026-12-25.

  Condition de Martin : la nouvelle version ne doit JAMAIS defaire ni reecrire un reglage deja en
  place (config.json, servers.json, servers\<profil>\config.json, ark-cluster-discord.json). Les
  nouvelles options s'ajoutent seulement si on les choisit, avec leur valeur par defaut quand
  elles sont absentes.

  Ces tests le verifient sur une COPIE DE STRUCTURE de ses fichiers, faite dans un dossier
  temporaire : memes noms de fichiers et memes sortes de champs, mais valeurs inventees (aucun vrai
  webhook, mot de passe ni chemin de production dans le depot). On compare l'empreinte SHA-256 de
  chaque fichier avant et apres.

  Couvre aussi la nouvelle mise a jour Git (jamais reset --hard, refus sans rien toucher s'il y a
  des changements locaux) et le bouton « Exporter les reglages ».
  Pester 3.4 : syntaxe `Should Be` ; etat partage avec les mocks par $global:GdSTest_*.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

function New-GdSTestProductionCopy {
    <# Dossier temporaire qui imite une installation de production (structure seulement). #>
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSProdCopy_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'servers\Island') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'servers\ArkShopTest') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'Modules') -Force | Out-Null
    @'
{
  "SteamCmdPath": "D:\\exemple\\steamcmd\\steamcmd.exe",
  "Backup7Zip": { "Enabled": true, "SevenZipPath": "C:\\Program Files\\7-Zip\\7z.exe" },
  "DiscordWebhookUrl": "https://exemple.invalid/webhook-factice",
  "ChampInconnuDeLaProduction": { "Garde": "moi", "Liste": [1, 2, 3] }
}
'@ | Set-Content -LiteralPath (Join-Path $root 'config.json') -Encoding UTF8
    @'
{
  "Servers": [
    { "Name": "Island", "ConfigPath": "servers\\Island\\config.json", "Game": "ArkAscended", "IsDefault": true },
    { "Name": "ArkShopTest", "ConfigPath": "servers\\ArkShopTest\\config.json", "Game": "ArkAscended" }
  ],
  "ActiveServer": "Island"
}
'@ | Set-Content -LiteralPath (Join-Path $root 'servers.json') -Encoding UTF8
    @'
{
  "ServerDir": "D:\\exemple\\Island",
  "RawCommandLine": "TheIsland_WP?listen?SessionName=Exemple -clusterid=exemple",
  "AdminPassword": "mot-de-passe-factice",
  "Discord": { "WebhookUrl": "https://exemple.invalid/webhook-factice-2", "Events": { "Start": true } }
}
'@ | Set-Content -LiteralPath (Join-Path $root 'servers\Island\config.json') -Encoding UTF8
    '{ "ServerDir": "D:\\exemple\\ArkShopTest" }' | Set-Content -LiteralPath (Join-Path $root 'servers\ArkShopTest\config.json') -Encoding UTF8
    '{ "WebhookUrl": "https://exemple.invalid/cluster-factice", "MessageId": "123" }' | Set-Content -LiteralPath (Join-Path $root 'ark-cluster-discord.json') -Encoding UTF8
    '{ "Version": "exemple" }' | Set-Content -LiteralPath (Join-Path $root 'config.json.example') -Encoding UTF8
    return $root
}

function Get-GdSTestHashes {
    param([string]$Root)
    $h = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File)) {
        $h[$f.FullName.Substring($Root.Length)] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return $h
}

function Assert-GdSTestUnchanged {
    param([hashtable]$Before, [hashtable]$After)
    foreach ($k in $Before.Keys) {
        $After.ContainsKey($k) | Should Be $true
        $After[$k] | Should Be $Before[$k]
    }
}

Describe 'Reglages de production : jamais reecrits par la nouvelle version' {
    $global:GdSTest_Root = New-GdSTestProductionCopy
    Mock -CommandName Get-GdSRepoRoot -ModuleName GdSJeuxCore -MockWith { $global:GdSTest_Root }
    $before = Get-GdSTestHashes -Root $global:GdSTest_Root

    It 'premier demarrage : ne fait rien quand config.json existe deja' {
        (Initialize-GdSFirstRun).IsFirstRun | Should Be $false
        Assert-GdSTestUnchanged -Before $before -After (Get-GdSTestHashes -Root $global:GdSTest_Root)
    }

    It 'nom de communaute absent : valeur par defaut, sans ecrire dans config.json' {
        Get-GdSCommunityName -Root $global:GdSTest_Root | Should Be ''
        Get-GdSBrandedText -Root $global:GdSTest_Root -Text 'GDS Jeux - Cluster ARK' | Should Be 'GDS Jeux - Cluster ARK'
        Get-GdSBrandedText -Root $global:GdSTest_Root -Text 'Palworld Dedicated Server' -Style Parentheses | Should Be 'Palworld Dedicated Server (GDS Jeux)'
        Assert-GdSTestUnchanged -Before $before -After (Get-GdSTestHashes -Root $global:GdSTest_Root)
    }

    It 'verification de mise a jour (sans Git) : ne touche a aucun reglage' {
        Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { throw 'hors ligne (test)' }
        $null = Get-GdSUpdateCheck -Root $global:GdSTest_Root
        Assert-GdSTestUnchanged -Before $before -After (Get-GdSTestHashes -Root $global:GdSTest_Root)
    }

    It 'tous les fichiers de reglages sont proteges contre une mise a jour' {
        foreach ($rel in @('config.json', 'servers.json', 'ark-cluster-discord.json', 'servers\Island\config.json', 'servers\ArkShopTest\config.json')) {
            Test-GdSUpdateProtectedPath -RelativePath $rel | Should Be $true
        }
    }

    It 'Git ne suit pas les reglages (une mise a jour Git ne peut pas les toucher)' {
        $ignore = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.gitignore')
        foreach ($line in @('config.json', 'servers.json', 'servers/', 'ark-cluster-discord.json')) {
            ($ignore -contains $line) | Should Be $true
        }
    }

    It 'Exporter les reglages : copie tout, sans modifier les originaux' {
        $zip = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSExport_" + [guid]::NewGuid().ToString('N') + '.zip')
        $res = Export-GdSSettings -Root $global:GdSTest_Root -Destination $zip
        $res.Count | Should Be 5
        Test-Path -LiteralPath $zip | Should Be $true
        $out = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSExportX_" + [guid]::NewGuid().ToString('N'))
        Expand-Archive -LiteralPath $zip -DestinationPath $out
        Test-Path -LiteralPath (Join-Path $out 'servers\Island\config.json') | Should Be $true
        (Get-FileHash (Join-Path $out 'config.json')).Hash | Should Be (Get-FileHash (Join-Path $global:GdSTest_Root 'config.json')).Hash
        Assert-GdSTestUnchanged -Before $before -After (Get-GdSTestHashes -Root $global:GdSTest_Root)
        Remove-Item -LiteralPath $zip, $out -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'nom de communaute present : lu tel quel, jamais modifie' {
        $p = Join-Path $global:GdSTest_Root 'config.json'
        $cfg = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName CommunityName -NotePropertyValue 'MaCommunaute'
        $cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $p -Encoding UTF8
        $h = (Get-FileHash -LiteralPath $p).Hash
        Get-GdSBrandedText -Root $global:GdSTest_Root -Text 'GDS Jeux - Cluster ARK' | Should Be 'GDS Jeux - Cluster ARK MaCommunaute'
        Get-GdSBrandedText -Root $global:GdSTest_Root -Text 'Palworld Dedicated Server' -Style Parentheses | Should Be 'Palworld Dedicated Server (MaCommunaute)'
        (Get-FileHash -LiteralPath $p).Hash | Should Be $h
    }

    Remove-Item -LiteralPath $global:GdSTest_Root -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name GdSTest_Root -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Mise a jour Git sans perte (remplace git reset --hard origin/main)' {
    $global:GdSTest_GitCalls = New-Object System.Collections.Generic.List[string]
    $global:GdSTest_Git = @{}
    Mock -CommandName Write-GdSUpdateLog -ModuleName GdSJeuxCore -MockWith { }
    Mock -CommandName Invoke-GdSGit -ModuleName GdSJeuxCore -MockWith {
        $key = ($Arguments -join ' ')
        $global:GdSTest_GitCalls.Add($key)
        foreach ($k in $global:GdSTest_Git.Keys) {
            if ($key -like "$k*") { return $global:GdSTest_Git[$k] }
        }
        return [PSCustomObject]@{ Code = 0; Output = '' }
    }
    $release = [PSCustomObject]@{ Kind = 'Git'; Version = 'gds-unifie @ 1234567'; Branch = 'gds-unifie'; Remote = 'origin'; RemoteSha = ('b' * 40); LocalSha = ('a' * 40) }

    function Set-GitAnswers {
        param([hashtable]$Answers)
        $global:GdSTest_GitCalls.Clear()
        $global:GdSTest_Git = @{
            'symbolic-ref' = [PSCustomObject]@{ Code = 0; Output = 'gds-unifie' }
            'rev-parse'    = [PSCustomObject]@{ Code = 0; Output = ('a' * 40) }
        }
        foreach ($k in $Answers.Keys) { $global:GdSTest_Git[$k] = $Answers[$k] }
    }

    It 'fichiers du programme modifies a la main : refuse, ne telecharge et ne fusionne rien' {
        Set-GitAnswers @{ 'status' = [PSCustomObject]@{ Code = 0; Output = ' M GdSJeux.ps1' } }
        $r = Invoke-GdSGitSelfUpdate -Release $release -Root 'C:\exemple'
        $r.Success | Should Be $false
        @($global:GdSTest_GitCalls | Where-Object { $_ -like 'merge*' -or $_ -like 'fetch*' -or $_ -like 'reset*' }).Count | Should Be 0
    }

    It 'commits locaux absents de GitHub : refuse sans fusionner' {
        Set-GitAnswers @{ 'merge-base' = [PSCustomObject]@{ Code = 1; Output = '' } }
        $r = Invoke-GdSGitSelfUpdate -Release $release -Root 'C:\exemple'
        $r.Success | Should Be $false
        @($global:GdSTest_GitCalls | Where-Object { $_ -like 'merge --ff-only*' }).Count | Should Be 0
    }

    It 'autre branche active que celle verifiee : refuse' {
        Set-GitAnswers @{ 'symbolic-ref' = [PSCustomObject]@{ Code = 0; Output = 'main' } }
        (Invoke-GdSGitSelfUpdate -Release $release -Root 'C:\exemple').Success | Should Be $false
        @($global:GdSTest_GitCalls | Where-Object { $_ -like 'fetch*' }).Count | Should Be 0
    }

    It 'cas normal : avance en fast-forward seulement, jamais reset --hard' {
        Set-GitAnswers @{}
        (Invoke-GdSGitSelfUpdate -Release $release -Root 'C:\exemple').Success | Should Be $true
        @($global:GdSTest_GitCalls | Where-Object { $_ -eq 'merge --ff-only origin/gds-unifie' }).Count | Should Be 1
        @($global:GdSTest_GitCalls | Where-Object { $_ -like 'reset*' }).Count | Should Be 0
    }

    It 'branche locale qui suit une autre branche (public-main -> main) : avance sur celle-ci' {
        Set-GitAnswers @{ 'symbolic-ref' = [PSCustomObject]@{ Code = 0; Output = 'public-main' } }
        $rel = [PSCustomObject]@{ Kind = 'Git'; Version = 'public-main @ 1234567'; Branch = 'public-main'; RemoteBranch = 'main'; Remote = 'public'; RemoteSha = ('b' * 40); LocalSha = ('a' * 40) }
        (Invoke-GdSGitSelfUpdate -Release $rel -Root 'C:\exemple').Success | Should Be $true
        @($global:GdSTest_GitCalls | Where-Object { $_ -eq 'fetch public main' }).Count | Should Be 1
        @($global:GdSTest_GitCalls | Where-Object { $_ -eq 'merge --ff-only public/main' }).Count | Should Be 1
    }

    It 'verification : lit la branche suivie sur GitHub (branch.<nom>.merge)' {
        Set-GitAnswers @{
            'symbolic-ref' = [PSCustomObject]@{ Code = 0; Output = 'public-main' }
            'config --get branch.public-main.remote' = [PSCustomObject]@{ Code = 0; Output = 'public' }
            'config --get branch.public-main.merge' = [PSCustomObject]@{ Code = 0; Output = 'refs/heads/main' }
        }
        Mock -CommandName Get-GdSGitRemoteHead -ModuleName GdSJeuxCore -MockWith { 'b' * 40 } -ParameterFilter { $Branch -eq 'main' -and $Remote -eq 'public' }
        $c = Get-GdSGitUpdateCheck -Root 'C:\exemple'
        $c.State | Should Be 'Available'
        $c.Release.RemoteBranch | Should Be 'main'
        $c.Release.Branch | Should Be 'public-main'
    }

    It 'echec du telechargement : rien d''autre n''est fait' {
        Set-GitAnswers @{ 'fetch' = [PSCustomObject]@{ Code = 128; Output = 'fatal: test' } }
        (Invoke-GdSGitSelfUpdate -Release $release -Root 'C:\exemple').Success | Should Be $false
        @($global:GdSTest_GitCalls | Where-Object { $_ -like 'merge*' }).Count | Should Be 0
    }

    It 'verification : suit la branche active, a jour quand GitHub a le meme commit' {
        Set-GitAnswers @{ 'config' = [PSCustomObject]@{ Code = 0; Output = 'origin' } }
        Mock -CommandName Get-GdSGitRemoteHead -ModuleName GdSJeuxCore -MockWith { 'a' * 40 }
        (Get-GdSGitUpdateCheck -Root 'C:\exemple').State | Should Be 'UpToDate'
    }

    It 'verification : nouvelle version sur la branche active' {
        Set-GitAnswers @{ 'config' = [PSCustomObject]@{ Code = 0; Output = 'origin' } }
        Mock -CommandName Get-GdSGitRemoteHead -ModuleName GdSJeuxCore -MockWith { 'b' * 40 }
        $c = Get-GdSGitUpdateCheck -Root 'C:\exemple'
        $c.State | Should Be 'Available'
        $c.Release.Kind | Should Be 'Git'
        $c.Release.Branch | Should Be 'gds-unifie'
    }

    It 'branche sans suivi sur GitHub : desactive, sans rien faire' {
        Set-GitAnswers @{ 'config' = [PSCustomObject]@{ Code = 1; Output = '' } }
        (Get-GdSGitUpdateCheck -Root 'C:\exemple').State | Should Be 'Disabled'
    }

    Remove-Variable -Name GdSTest_GitCalls, GdSTest_Git -Scope Global -ErrorAction SilentlyContinue
}
