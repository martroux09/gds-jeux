<#
  Surveillance du fichier cache d'AsaApi : aucun acces reseau, aucun vrai profil, aucun vrai Discord
  (tout est simule) ; le fichier d'etat est redirige vers un dossier temporaire.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - fichier cache AsaApi' {
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }
    Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) }
    Mock -CommandName Send-GdSArkClusterDiscordMessage -ModuleName GdSJeuxCore -MockWith { param($Message, $Kind) }

    BeforeAll {
        $global:CacheState = Join-Path ([System.IO.Path]::GetTempPath()) "GdSApiCache_$([guid]::NewGuid().ToString('N')).json"
    }
    AfterAll { Remove-Item -LiteralPath $global:CacheState -Force -ErrorAction SilentlyContinue }

    Mock -CommandName Get-GdSAsaApiCacheStatePath -ModuleName GdSJeuxCore -MockWith { $global:CacheState }

    Context 'Test-GdSAsaApiCachePublished' {
        It 'trouve le fichier si une adresse repond 200' {
            Mock -CommandName Get-GdSHttpStatus -ModuleName GdSJeuxCore -MockWith { if ($Url -like 'https://b/*') { 200 } else { 404 } }
            Test-GdSAsaApiCachePublished -Hash 'abc' -Urls 'https://a/', 'https://b/' | Should Be $true
        }
        It 'conclut a l absence seulement si toutes repondent 404' {
            Mock -CommandName Get-GdSHttpStatus -ModuleName GdSJeuxCore -MockWith { 404 }
            Test-GdSAsaApiCachePublished -Hash 'abc' -Urls 'https://a/', 'https://b/' | Should Be $false
        }
        It 'ne conclut rien sur une panne reseau' {
            Mock -CommandName Get-GdSHttpStatus -ModuleName GdSJeuxCore -MockWith { if ($Url -like 'https://a/*') { 404 } else { $null } }
            Test-GdSAsaApiCachePublished -Hash 'abc' -Urls 'https://a/', 'https://b/' | Should BeNullOrEmpty
        }
    }

    Context 'Invoke-GdSAsaApiCacheWatch' {
        BeforeEach { Remove-Item -LiteralPath $global:CacheState -Force -ErrorAction SilentlyContinue }

        It 'previent une seule fois, apres avoir vu le fichier absent, et nomme les cartes a reactiver' {
            Mock -CommandName Get-GdSAsaApiCacheReport -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ ServerName = 'A'; Hash = 'h1'; ApiEnabled = $false; CachePublished = $false }
            }
            (Invoke-GdSAsaApiCacheWatch).NewlyPublished | Should Be $false

            Mock -CommandName Get-GdSAsaApiCacheReport -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ ServerName = 'A'; Hash = 'h1'; ApiEnabled = $false; CachePublished = $true }
            }
            (Invoke-GdSAsaApiCacheWatch).NewlyPublished | Should Be $true
            (Invoke-GdSAsaApiCacheWatch).NewlyPublished | Should Be $false
            Assert-MockCalled -CommandName Send-GdSArkClusterDiscordMessage -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*reactiver*A*' }
        }

        It 'ne previent pas pour un fichier deja present a la premiere verification' {
            Mock -CommandName Get-GdSAsaApiCacheReport -ModuleName GdSJeuxCore -MockWith {
                [PSCustomObject]@{ ServerName = 'A'; Hash = 'h2'; ApiEnabled = $true; CachePublished = $true }
            }
            (Invoke-GdSAsaApiCacheWatch).NewlyPublished | Should Be $false
            Assert-MockCalled -CommandName Send-GdSArkClusterDiscordMessage -ModuleName GdSJeuxCore -Times 0 -Scope It
        }
    }

    Context 'Annonce en ligne sans API' {
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Config = [PSCustomObject]@{ AsaApiDisabled = ($ServerName -like 'Off*') }; Entry = $null }
        }

        It 'garde le message et l image habituels si l API est active partout' {
            $a = Get-GdSArkClusterOnlineAnnouncement -OnlineNames 'On1', 'On2' -TotalCount 2 -ImagePath 'img.png'
            $a.Message | Should Be 'Les 2 serveurs ARK sont de retour en ligne !'
            $a.ImagePath | Should Be 'img.png'
        }

        It 'signale l API et change l image si elle est desactivee partout, sans nommer de serveur' {
            $a = Get-GdSArkClusterOnlineAnnouncement -OnlineNames 'Off1', 'Off2' -TotalCount 2 -ImagePath 'img.png'
            $a.Message | Should Match "L'API n'est pas fonctionnelle pour le moment"
            $a.Message | Should Not Match 'Off1'
            $a.ImagePath | Should Match 'serveur_en_ligne_sans_api\.jpg$'
        }

        It 'indique le nombre de serveurs si seule une partie est sans API' {
            (Get-GdSArkClusterOnlineAnnouncement -OnlineNames 'Off1', 'On1' -TotalCount 2 -ImagePath 'img.png').Message | Should Match 'sur 1 de ces serveurs'
        }

        It 'signale l API desactivee pour un serveur seul' {
            $cfg = [PSCustomObject]@{ AsaApiDisabled = $true; Discord = [PSCustomObject]@{ OnlineImagePath = 'img.png' } }
            $a = Get-GdSOnlineAnnouncement -Cfg $cfg
            $a.Message | Should Match "L'API n'est pas fonctionnelle"
            $a.ImagePath | Should Match 'serveur_en_ligne_sans_api\.jpg$'
        }

        It 'ne change rien pour un serveur seul sans le champ' {
            $cfg = [PSCustomObject]@{ Discord = [PSCustomObject]@{ OnlineImagePath = 'img.png' } }
            $a = Get-GdSOnlineAnnouncement -Cfg $cfg
            $a.Message | Should Be 'Le serveur est de retour en ligne !'
            $a.ImagePath | Should Be 'img.png'
        }
    }

    Context 'Journal des envois Discord rates' {
        It 'note l echec sans jamais ecrire l URL du webhook et ne fait pas echouer l appelant' {
            $global:DiscordLog = Join-Path ([System.IO.Path]::GetTempPath()) "GdSDiscordLog_$([guid]::NewGuid().ToString('N')).log"
            Mock -CommandName Get-GdSDiscordFailureLogPath -ModuleName GdSJeuxCore -MockWith { $global:DiscordLog }
            Mock -CommandName Invoke-RestMethod -ModuleName GdSJeuxCore -MockWith { throw 'refus de https://discord.example/api/webhooks/SECRET' }

            Send-GdSDiscordWebhookEmbed -WebhookUrl 'https://discord.example/api/webhooks/SECRET' -Embed @{ title = 't' }

            $text = Get-Content -LiteralPath $global:DiscordLog -Raw
            Remove-Item -LiteralPath $global:DiscordLog -Force
            $text | Should Match 'refus de \[url\]'
            $text | Should Not Match 'SECRET'
        }
    }

    Context 'Actions groupees et avertissement' {
        Mock -CommandName Get-GdSServerNamesForGame -ModuleName GdSJeuxCore -MockWith { 'Avec', 'Sans' }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Config = [PSCustomObject]@{ ServerDir = $ServerName }; Entry = $null }
        }
        Mock -CommandName Test-GdSAsaApiInstalled -ModuleName GdSJeuxCore -MockWith { $Cfg.ServerDir -eq 'Avec' }

        It 'ne modifie que les cartes ou l API est installee' {
            @(Set-GdSAsaApiEnabledForGame -Enabled $false) -join ',' | Should Be 'Avec'
            Assert-MockCalled -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $ServerName -eq 'Avec' -and $Config.AsaApiDisabled -eq $true }
        }

        It 'avertit seulement si Steam annonce un autre build' {
            Mock -CommandName Get-GdSSteamLatestBuildCached -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ BuildId = '200' } }
            Mock -CommandName Get-GdSInstalledBuildIdFor -ModuleName GdSJeuxCore -MockWith { '100' }
            Get-GdSAsaApiPreUpdateWarning -ServerNames 'Avec' | Should Match 'ATTENTION'
            Mock -CommandName Get-GdSInstalledBuildIdFor -ModuleName GdSJeuxCore -MockWith { '200' }
            Get-GdSAsaApiPreUpdateWarning -ServerNames 'Avec' | Should Be ''
        }
    }
}
