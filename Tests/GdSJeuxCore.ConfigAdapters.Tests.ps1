<#
  Tests Pester - Phase 1 : aller-retour ReadConfigFields / WriteConfigFields des adaptateurs.

  Les deux jeux n'ont pas le meme stockage :
    - Palworld lit/ecrit OptionSettings dans PalWorldSettings.ini en preservant les guillemets.
    - ARK lit/ecrit l'objet config.json (mocke ici), convertit ports/tableaux, puis miroir RCON et
      mot de passe dans GameUserSettings.ini si ce fichier existe deja.

  Isolation : tous les .ini sont temporaires. Get-GdSConfig est redirige vers le cfg de test et
  Save-GdSConfig est mocke ; aucun profil reel, servers.json ou serveur de jeu n'est touche.

  Pester 3.4 : InModuleScope sans arguments, donc les entrees passent par $global:* ; syntaxe
  Should Be / Should Match (jamais Should -Be).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$global:AdapterTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxAdapterTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $global:AdapterTestRoot -Force | Out-Null

function Invoke-AdapterReadConfigFields {
    param([Parameter(Mandatory)][string]$Game)
    $global:AdapterGame = $Game
    InModuleScope GdSJeuxCore {
        $adapter = $script:GameAdapters[$global:AdapterGame]
        & $adapter.ReadConfigFields $global:AdapterCfg
    }
}

function Invoke-AdapterWriteConfigFields {
    param([Parameter(Mandatory)][string]$Game, [Parameter(Mandatory)][hashtable]$Values)
    $global:AdapterGame = $Game
    $global:AdapterValues = $Values
    InModuleScope GdSJeuxCore {
        $adapter = $script:GameAdapters[$global:AdapterGame]
        & $adapter.WriteConfigFields $global:AdapterCfg $global:AdapterValues
    }
}

Describe 'GdSJeuxCore - round-trip des adaptateurs de configuration' {

    Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:AdapterCfg }
    Mock -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -MockWith { param($Config) }

    Context 'Palworld - PalWorldSettings.ini' {

        It 'lit toutes les valeurs OptionSettings sans perdre les virgules entre guillemets' {
            $ini = Join-Path $global:AdapterTestRoot 'Pal_Read.ini'
            @'
[/Script/Pal.PalGameWorldSettings]
OptionSettings=(ServerName="Avant, avec virgule",PublicPort=8211,bIsPvP=False,Difficulty=Normal)
'@ | Set-Content -LiteralPath $ini -Encoding UTF8 -NoNewline
            $global:AdapterCfg = [PSCustomObject]@{ SettingsIniPath = $ini }

            $values = Invoke-AdapterReadConfigFields -Game 'Palworld'

            $values['ServerName'] | Should Be 'Avant, avec virgule'
            $values['PublicPort'] | Should Be '8211'
            $values['bIsPvP'] | Should Be 'False'
            $values['Difficulty'] | Should Be 'Normal'
        }

        It 'ecrit puis relit les champs en preservant guillemets, cles non modifiees et backup' {
            $ini = Join-Path $global:AdapterTestRoot 'Pal_RoundTrip.ini'
            @'
[/Script/Pal.PalGameWorldSettings]
OptionSettings=(ServerName="Avant",ServerDescription="Garder, intact",PublicPort=8211,bIsPvP=False,Difficulty=Normal)
'@ | Set-Content -LiteralPath $ini -Encoding UTF8 -NoNewline
            $global:AdapterCfg = [PSCustomObject]@{ SettingsIniPath = $ini }

            Invoke-AdapterWriteConfigFields -Game 'Palworld' -Values @{
                ServerName = 'Apres, avec virgule'
                PublicPort = '9021'
                bIsPvP     = 'True'
                Difficulty = 'Hard'
            } | Out-Null
            $after = Invoke-AdapterReadConfigFields -Game 'Palworld'
            $raw = Get-Content -LiteralPath $ini -Raw

            $after['ServerName'] | Should Be 'Apres, avec virgule'
            $after['PublicPort'] | Should Be '9021'
            $after['bIsPvP'] | Should Be 'True'
            $after['Difficulty'] | Should Be 'Hard'
            $after['ServerDescription'] | Should Be 'Garder, intact'
            $raw | Should Match 'ServerName="Apres, avec virgule"'
            $raw | Should Match 'PublicPort=9021'
            @((Get-ChildItem -LiteralPath $global:AdapterTestRoot -Filter 'Pal_RoundTrip.ini.bak_*')).Count | Should Be 1
        }
    }

    Context 'ARK Ascended - config objet + miroir GameUserSettings.ini' {

        It 'serialise les tableaux Mods et ExtraArgs dans les champs editables' {
            $global:AdapterCfg = [PSCustomObject]@{
                MapName      = 'TheIsland_WP'
                SessionName  = 'MonServeur Test'
                Port         = 7777
                QueryPort    = 27015
                RCONPort     = 27020
                MaxPlayers   = 70
                Mods         = @('111', '222')
                ExtraArgs    = @('-NoBattlEye', '-servergamelog')
            }

            $values = Invoke-AdapterReadConfigFields -Game 'ArkAscended'

            $values['MapName'] | Should Be 'TheIsland_WP'
            $values['Port'] | Should Be '7777'
            $values['Mods'] | Should Be '111,222'
            $values['ExtraArgs'] | Should Be "-NoBattlEye`n-servergamelog"
            $values['ClusterId'] | Should Be ''
        }

        It 'ecrit puis relit types/tableaux et synchronise le miroir ARK dans le .ini temp' {
            $ini = Join-Path $global:AdapterTestRoot 'Ark_RoundTrip.ini'
            "[ServerSettings]`r`n[SessionSettings]`r`nSessionName=Temp" | Set-Content -LiteralPath $ini -Encoding UTF8
            $global:AdapterCfg = [PSCustomObject]@{
                MapName        = 'TheIsland_WP'
                SessionName    = 'Avant'
                AdminPassword  = 'ancien'
                Culture        = 'fr'
                Port           = 7777
                QueryPort      = 27015
                RCONPort       = 27020
                MaxPlayers     = 70
                ClusterId      = ''
                ClusterDirOverride = ''
                Mods           = @()
                ExtraArgs      = @()
                SettingsIniPath = $ini
            }

            Invoke-AdapterWriteConfigFields -Game 'ArkAscended' -Values @{
                MapName       = 'Ragnarok_WP'
                SessionName   = 'Apres'
                AdminPassword = 'secret_temp_123'
                Port          = '8777'
                QueryPort     = '28015'
                RCONPort      = '28020'
                MaxPlayers    = '42'
                ClusterId     = 'MonClusterArk'
                Mods          = ' 111, 222, ,333 '
                ExtraArgs     = " -NoBattlEye `r`n `r`n -servergamelog "
            } | Out-Null
            $after = Invoke-AdapterReadConfigFields -Game 'ArkAscended'

            $after['MapName'] | Should Be 'Ragnarok_WP'
            $after['SessionName'] | Should Be 'Apres'
            $after['Port'] | Should Be '8777'
            $after['QueryPort'] | Should Be '28015'
            $after['RCONPort'] | Should Be '28020'
            $after['MaxPlayers'] | Should Be '42'
            $after['ClusterId'] | Should Be 'MonClusterArk'
            $after['Mods'] | Should Be '111,222,333'
            $after['ExtraArgs'] | Should Be "-NoBattlEye`n-servergamelog"
            $global:AdapterCfg.Port.GetType().FullName | Should Be 'System.Int32'
            Read-GdSIniKeyValue -Path $ini -Key 'ServerAdminPassword' | Should Be 'secret_temp_123'
            Read-GdSIniKeyValue -Path $ini -Key 'RCONEnabled' | Should Be 'True'
            Read-GdSIniKeyValue -Path $ini -Key 'RCONPort' | Should Be '28020'
            Read-GdSIniKeyValue -Path $ini -Key 'SessionName' | Should Be 'Apres'
            Read-GdSIniKeyValue -Path $ini -Key 'MaxPlayers' | Should Be '42'
            Read-GdSIniKeyValue -Path $ini -Key 'ActiveMods' | Should Be '111,222,333'
            Assert-MockCalled -CommandName Save-GdSConfig -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        }
    }
}

Remove-Item -LiteralPath $global:AdapterTestRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Variable -Name AdapterTestRoot, AdapterCfg, AdapterGame, AdapterValues -Scope Global -ErrorAction SilentlyContinue
