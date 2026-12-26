<#
  Tests Pester - annonce Discord GROUPEE du cluster ARK (Get/Send-GdSArkClusterDiscordMessage,
  Get-GdSArkClusterDiscordConfig, Test-GdSArkServerResponsive), ajoutee le 2026-09-07 : un seul
  message Discord par etape (preavis/mise a jour/retour en ligne) pour les 10 maps, au lieu d'un
  message par serveur.

  Isolation : Get-GdSArkClusterDiscordConfigPath est mockee vers un fichier temporaire jetable -
  jamais le vrai ark-cluster-discord.json du depot. Send-GdSDiscordWebhookEmbed (la fonction qui
  ferait le vrai appel HTTP) est systematiquement mockee : aucun webhook Discord reel n'est jamais
  appele par ces tests. Meme convention Pester 3.4 que les autres fichiers de ce dossier :
  Mock -ModuleName n'a aucune fermeture sur les variables du fichier de test, seules les $global:*
  traversent.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:ArkClusterTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxArkClusterTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:ArkClusterTestRoot -Force | Out-Null
$global:ArkClusterConfigPath = Join-Path $global:ArkClusterTestRoot 'ark-cluster-discord.json'

Describe 'GdSJeuxCore - annonce groupee du cluster ARK (2026-09-07)' {

    Mock -CommandName Get-GdSArkClusterDiscordConfigPath -ModuleName GdSJeuxCore -MockWith { $global:ArkClusterConfigPath }

    BeforeEach {
        Remove-Item -LiteralPath $global:ArkClusterConfigPath -ErrorAction SilentlyContinue
        $global:ArkClusterWebhookCalls = @()
    }

    Context 'Get-GdSArkClusterDiscordConfig' {
        It "renvoie null si ark-cluster-discord.json n'existe pas" {
            Get-GdSArkClusterDiscordConfig | Should Be $null
        }

        It "renvoie null si le fichier existe mais contient du JSON invalide" {
            'ceci n''est pas du json' | Set-Content -LiteralPath $global:ArkClusterConfigPath -Encoding UTF8
            Get-GdSArkClusterDiscordConfig | Should Be $null
        }

        It 'lit WebhookUrl/OnlineImagePath/MaintenanceImagePath quand le fichier est valide' {
            @{ WebhookUrl = 'https://discord.example/webhook'; OnlineImagePath = 'C:\online.png'; MaintenanceImagePath = 'C:\maint.png' } |
                ConvertTo-Json | Set-Content -LiteralPath $global:ArkClusterConfigPath -Encoding UTF8

            $result = Get-GdSArkClusterDiscordConfig

            $result.WebhookUrl | Should Be 'https://discord.example/webhook'
            $result.OnlineImagePath | Should Be 'C:\online.png'
            $result.MaintenanceImagePath | Should Be 'C:\maint.png'
        }
    }

    Context 'Send-GdSArkClusterDiscordMessage' {

        Mock -CommandName Send-GdSDiscordWebhookEmbed -ModuleName GdSJeuxCore -MockWith {
            param($WebhookUrl, $Embed, $ImagePath, $Username)
            $global:ArkClusterWebhookCalls += [PSCustomObject]@{ WebhookUrl = $WebhookUrl; Embed = $Embed; ImagePath = $ImagePath }
        }

        It "ne fait rien (aucun appel webhook) si ark-cluster-discord.json n'existe pas" {
            Send-GdSArkClusterDiscordMessage -Kind Online -Message 'Test'

            Assert-MockCalled -CommandName Send-GdSDiscordWebhookEmbed -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "ne fait rien si WebhookUrl est vide dans la config" {
            @{ WebhookUrl = ''; OnlineImagePath = ''; MaintenanceImagePath = '' } | ConvertTo-Json | Set-Content -LiteralPath $global:ArkClusterConfigPath -Encoding UTF8

            Send-GdSArkClusterDiscordMessage -Kind Online -Message 'Test'

            Assert-MockCalled -CommandName Send-GdSDiscordWebhookEmbed -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        }

        It "poste UN SEUL message avec le webhook, l'image et le theme corrects quand la config est valide" {
            @{ WebhookUrl = 'https://discord.example/cluster'; OnlineImagePath = 'C:\online.png'; MaintenanceImagePath = 'C:\maint.png' } |
                ConvertTo-Json | Set-Content -LiteralPath $global:ArkClusterConfigPath -Encoding UTF8

            Send-GdSArkClusterDiscordMessage -Kind Online -Message 'Les serveurs ARK sont de retour en ligne !' -ImagePath 'C:\online.png'

            @($global:ArkClusterWebhookCalls).Count | Should Be 1
            $global:ArkClusterWebhookCalls[0].WebhookUrl | Should Be 'https://discord.example/cluster'
            $global:ArkClusterWebhookCalls[0].ImagePath | Should Be 'C:\online.png'
            $global:ArkClusterWebhookCalls[0].Embed.description | Should Be 'Les serveurs ARK sont de retour en ligne !'
            $global:ArkClusterWebhookCalls[0].Embed.footer.text | Should Be 'GDS Jeux - Cluster ARK'
        }
    }

    Context 'Test-GdSArkServerResponsive' {

        BeforeEach {
            $global:ArkClusterFakeCfg = [PSCustomObject]@{
                ServerDir     = Join-Path $global:ArkClusterTestRoot 'nexistepas'
                RCONPort      = 27099
                AdminPassword = 'secret_test'
            }
        }

        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith {
            [PSCustomObject]@{ Config = $global:ArkClusterFakeCfg; Entry = [PSCustomObject]@{ Name = 'FauxServeur'; Game = 'ArkAscended' } }
        }

        It 'renvoie true quand RCON repond' {
            Mock -CommandName Invoke-GdSRcon -ModuleName GdSJeuxCore -MockWith { 'No Players Connected' }

            Test-GdSArkServerResponsive -ServerName 'FauxServeur' | Should Be $true
        }

        It 'renvoie false (jamais une exception) quand RCON echoue' {
            Mock -CommandName Invoke-GdSRcon -ModuleName GdSJeuxCore -MockWith { throw 'RCON injoignable' }

            { Test-GdSArkServerResponsive -ServerName 'FauxServeur' } | Should Not Throw
            Test-GdSArkServerResponsive -ServerName 'FauxServeur' | Should Be $false
        }
    }
}

Remove-Item -LiteralPath $global:ArkClusterTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name ArkClusterTestRoot, ArkClusterConfigPath, ArkClusterWebhookCalls, ArkClusterFakeCfg -Scope Global -ErrorAction SilentlyContinue
