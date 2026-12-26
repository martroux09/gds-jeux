$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:StyleRoot = Join-Path ([System.IO.Path]::GetTempPath()) "GdSDiscordStyle_$([guid]::NewGuid().ToString('N'))"
$global:StylePath = Join-Path $global:StyleRoot 'ark-cluster-discord.json'
New-Item -ItemType Directory -Path $global:StyleRoot -Force | Out-Null

Describe 'Texte et image des messages Discord' {
    InModuleScope GdSJeuxCore {
        $style = [PSCustomObject]@{ OnlineMessage = 'Venez jouer $1 !'; MaintenanceMessage = 'Pause' }

        It 'remplace seulement les textes en ligne et maintenance' {
            Convert-GdSDiscordMessage -Message 'Le serveur est de retour en ligne !' -Discord $style | Should Be 'Venez jouer $1 !'
            Convert-GdSDiscordMessage -Message 'Les 10 serveurs ARK sont de retour en ligne !' -Discord $style | Should Be 'Venez jouer $1 !'
            Convert-GdSDiscordMessage -Message 'Redemarrage du serveur en cours...' -Discord $style | Should Be 'Pause'
            Convert-GdSDiscordMessage -Message 'Mise a jour et redemarrage des serveurs ARK en cours...' -Discord $style | Should Be 'Pause'
        }

        It "garde l'avertissement API et les autres messages" {
            Convert-GdSDiscordMessage -Message "Le serveur est de retour en ligne ! L'API est en panne." -Discord $style | Should Be "Venez jouer `$1 ! L'API est en panne."
            foreach ($m in 'Le serveur va redemarrer dans 5 minutes.', '8/10 serveurs ARK sont en ligne', 'Anticrash : probleme detecte (x) - redemarrage automatique en cours...') {
                Convert-GdSDiscordMessage -Message $m -Discord $style | Should Be $m
            }
        }

        It "garde le texte d'origine sans reglage (anciens profils)" {
            Convert-GdSDiscordMessage -Message 'Arret du serveur en cours...' -Discord ([PSCustomObject]@{ Enabled = $true }) | Should Be 'Arret du serveur en cours...'
            Convert-GdSDiscordMessage -Message 'Arret du serveur en cours...' -Discord $null | Should Be 'Arret du serveur en cours...'
        }

        It 'enregistre le style du cluster sans toucher au webhook' {
            Mock -CommandName Get-GdSArkClusterDiscordConfigPath -MockWith { $global:StylePath }
            '{ "WebhookUrl": "https://discord.example/x", "OnlineImagePath": "a.png" }' | Set-Content -LiteralPath $global:StylePath -Encoding UTF8
            Save-GdSArkClusterDiscordStyle -Style @{ OnlineMessage = 'Allo'; OnlineImagePath = 'b.png' }
            $saved = Get-GdSArkClusterDiscordConfig
            $saved.WebhookUrl | Should Be 'https://discord.example/x'
            $saved.OnlineMessage | Should Be 'Allo'
            $saved.OnlineImagePath | Should Be 'b.png'
            Test-Path -LiteralPath "$($global:StylePath).bak" | Should Be $true
        }
    }
}

Remove-Item -LiteralPath $global:StyleRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name StyleRoot, StylePath -Scope Global -ErrorAction SilentlyContinue
