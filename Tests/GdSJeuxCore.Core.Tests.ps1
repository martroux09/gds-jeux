<#
  Tests Pester pour les fonctions "coeur" PURES de GdSJeuxCore.psm1 - celles qui ne dependent
  ni d'un vrai serveur, ni d'un process, ni du registre servers.json, et se testent donc sans
  aucun mock : parsing de la ligne OptionSettings de Palworld, lecture/ecriture de cles dans un
  .ini standard (ARK GameUserSettings.ini), et les libelles d'action (verbe/nom).

  Complement de GdSJeuxCore.For.Tests.ps1 (qui couvre, lui, la famille "For" parallel-safe avec
  des mocks du registre et des process). Ici : aucune I/O reelle sauf des fichiers .ini dans un
  dossier temporaire jetable, nettoye a la fin du fichier. Aucun vrai serveur, service, process
  ou tache planifiee n'est touche.

  Ecrits pour Pester 3.4 (seule version installee) : syntaxe `Should Be` / `Should Throw` /
  `Should Not BeNullOrEmpty` (pas la syntaxe chainee `Should -Be`).
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

$script:CoreTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GdSJeuxCoreTests_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:CoreTestRoot -Force | Out-Null

Describe 'GdSJeuxCore - fonctions coeur pures' {

    Context 'Split-PalOptionSettings' {

        It "coupe sur les virgules de premier niveau" {
            $parts = @(Split-PalOptionSettings -Inner 'a=1,b=2,c=3')
            $parts.Count | Should Be 3
        }

        It "ne coupe PAS sur une virgule a l'interieur de guillemets (nom de serveur avec virgule)" {
            $parts = @(Split-PalOptionSettings -Inner 'ServerName="Mon Serveur, cool",bIsPvP=False')
            $parts.Count | Should Be 2
            $parts[0] | Should Be 'ServerName="Mon Serveur, cool"'
        }

        It "ne coupe PAS sur une virgule a l'interieur de parentheses imbriquees" {
            $parts = @(Split-PalOptionSettings -Inner 'Rates=(A=1,B=2),Flag=True')
            $parts.Count | Should Be 2
            $parts[0] | Should Be 'Rates=(A=1,B=2)'
        }
    }

    Context 'ConvertFrom-PalOptionSettings' {

        It "leve une exception sur une ligne au format inattendu" {
            { ConvertFrom-PalOptionSettings -Line 'nimportequoi=1' } | Should Throw
        }

        It "parse cle/valeur, distingue les valeurs entre guillemets, et gere une virgule quotee" {
            $line = 'OptionSettings=(Difficulty=None,DayTimeSpeedRate=1.000000,ServerName="Mon Serveur, cool",ServerPassword="",bIsPvP=False)'
            $r = ConvertFrom-PalOptionSettings -Line $line

            $r.Keys.Count | Should Be 5
            $r['Difficulty'].Value | Should Be 'None'
            $r['Difficulty'].Quoted | Should Be $false
            $r['ServerName'].Value | Should Be 'Mon Serveur, cool'
            $r['ServerName'].Quoted | Should Be $true
            $r['ServerPassword'].Value | Should Be ''
            $r['ServerPassword'].Quoted | Should Be $true
            $r['bIsPvP'].Value | Should Be 'False'
        }
    }

    Context 'ConvertTo-PalOptionSettings (aller-retour)' {

        It "re-serialise en preservant valeurs et guillemets (round-trip semantique)" {
            $line = 'OptionSettings=(Difficulty=None,ServerName="Mon Serveur, cool",ServerPassword="",bIsPvP=False)'
            $parsed = ConvertFrom-PalOptionSettings -Line $line
            $rebuilt = ConvertTo-PalOptionSettings -Fields $parsed
            $reparsed = ConvertFrom-PalOptionSettings -Line $rebuilt

            $rebuilt | Should Match '^OptionSettings=\('
            $reparsed['ServerName'].Value | Should Be 'Mon Serveur, cool'
            $reparsed['ServerName'].Quoted | Should Be $true
            $reparsed['Difficulty'].Value | Should Be 'None'
            $reparsed['Difficulty'].Quoted | Should Be $false
            $reparsed['bIsPvP'].Value | Should Be 'False'
        }
    }

    Context 'Read-GdSIniKeyValue / Set-GdSIniKeyValue' {

        It "renvoie null pour un fichier inexistant" {
            $missing = Join-Path $script:CoreTestRoot 'nexistepas.ini'
            Read-GdSIniKeyValue -Path $missing -Key 'ServerAdminPassword' | Should Be $null
        }

        It "ecrit puis relit une cle (cree fichier + section au besoin)" {
            $ini = Join-Path $script:CoreTestRoot 'gus_write.ini'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'ServerAdminPassword' -Value 'secret123'
            (Test-Path -LiteralPath $ini) | Should Be $true
            Read-GdSIniKeyValue -Path $ini -Key 'ServerAdminPassword' | Should Be 'secret123'
        }

        It "met a jour une cle existante sans la dupliquer" {
            $ini = Join-Path $script:CoreTestRoot 'gus_update.ini'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'RCONPort' -Value '27020'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'RCONPort' -Value '27025'

            Read-GdSIniKeyValue -Path $ini -Key 'RCONPort' | Should Be '27025'
            $occurrences = @(Get-Content -LiteralPath $ini | Where-Object { $_ -match '^RCONPort=' })
            $occurrences.Count | Should Be 1
        }

        It "relit une valeur complete qui contient des virgules" {
            $ini = Join-Path $script:CoreTestRoot 'gus_commas.ini'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'ActiveMods' -Value '935408,939055,928501'
            Set-GdSIniKeyValue -Path $ini -Section 'SessionSettings' -Key 'SessionName' -Value 'MonServeur,CLUSTER,SHOP Island'

            Read-GdSIniKeyValue -Path $ini -Key 'ActiveMods' | Should Be '935408,939055,928501'
            Read-GdSIniKeyValue -Path $ini -Key 'SessionName' | Should Be 'MonServeur,CLUSTER,SHOP Island'
        }

        It "renvoie null pour une cle absente d'un fichier existant" {
            $ini = Join-Path $script:CoreTestRoot 'gus_absent.ini'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'RCONEnabled' -Value 'True'
            Read-GdSIniKeyValue -Path $ini -Key 'CleQuiNexistePas' | Should Be $null
        }

        It "ecrit meme si le .ini est en lecture seule (garde-fou incident Island 2026-09-05)" {
            $ini = Join-Path $script:CoreTestRoot 'gus_readonly.ini'
            Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'RCONPort' -Value '27020'
            Set-ItemProperty -LiteralPath $ini -Name IsReadOnly -Value $true
            (Get-Item -LiteralPath $ini -Force).IsReadOnly | Should Be $true

            # Sans le garde-fou, Set-Content leverait "acces refuse" sur un fichier ReadOnly et
            # bloquerait tout demarrage/relance anti-crash (cause reelle de l'incident Island).
            { Set-GdSIniKeyValue -Path $ini -Section 'ServerSettings' -Key 'RCONPort' -Value '27099' } | Should Not Throw
            Read-GdSIniKeyValue -Path $ini -Key 'RCONPort' | Should Be '27099'
            (Get-Item -LiteralPath $ini -Force).IsReadOnly | Should Be $false
        }
    }

    Context 'Rotation des sauvegardes .bak_*' {

        It "garde seulement les N backups les plus recents sans supprimer le fichier actif" {
            $ini = Join-Path $script:CoreTestRoot 'rotation.ini'
            'actif' | Set-Content -LiteralPath $ini -Encoding UTF8

            foreach ($stamp in @('20260918_010000', '20260918_020000', '20260918_030000', '20260918_040000')) {
                "backup $stamp" | Set-Content -LiteralPath "$ini.bak_$stamp" -Encoding UTF8
            }

            $removed = @(Remove-GdSRotatedFileBackups -Path $ini -KeepLatest 2)
            $kept = @(Get-GdSRotatedFileBackups -Path $ini)

            (Test-Path -LiteralPath $ini) | Should Be $true
            $removed.Count | Should Be 2
            $kept.Count | Should Be 2
            $kept[0].Name | Should Be 'rotation.ini.bak_20260918_040000'
            $kept[1].Name | Should Be 'rotation.ini.bak_20260918_030000'
            (Test-Path -LiteralPath "$ini.bak_20260918_010000") | Should Be $false
            (Test-Path -LiteralPath "$ini.bak_20260918_020000") | Should Be $false
        }
    }

    Context 'Get-GdSActionVerb / Get-GdSActionNoun' {

        It "verbe et nom pour Restart" {
            Get-GdSActionVerb -Action 'Restart' | Should Be 'redemarrer'
            Get-GdSActionNoun -Action 'Restart' | Should Be 'Redemarrage'
        }

        It "verbe et nom pour Stop" {
            Get-GdSActionVerb -Action 'Stop' | Should Be "s'arreter"
            Get-GdSActionNoun -Action 'Stop' | Should Be 'Arret'
        }

        It "rejette une action hors du jeu de valeurs autorise" {
            { Get-GdSActionVerb -Action 'Nawak' } | Should Throw
        }
    }
}

# Nettoyage - dossier temporaire jamais laisse apres le passage de la suite.
Remove-Item -LiteralPath $script:CoreTestRoot -Recurse -Force -ErrorAction SilentlyContinue
