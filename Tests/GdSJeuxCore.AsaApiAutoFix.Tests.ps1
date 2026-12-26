<#
  Tests Pester - API ARK desactivee/reactivee automatiquement (demande utilisateur 2026-12-14).

  - Carte bloquee sur un fichier cache non publie -> API desactivee ('cache'), redemarrage sans l'API.
  - Fichier publie -> API reactivee + redemarrage avec preavis (processus Invoke-ScheduledRestart.ps1).
  - Une desactivation 'echec' (ou manuelle) n'est jamais reactivee automatiquement.

  Isolation : config, statut, reseau, Discord, Restart-GdSServer et Start-Process sont MOCKES ; les
  journaux de l'API sont dans un dossier temporaire jetable - aucun vrai serveur touche.
#>

$modulePath = Join-Path $PSScriptRoot '..\Modules\GdSJeuxCore.psm1'
Import-Module $modulePath -Force

Describe 'GdSJeuxCore - Set-GdSAsaApiAutoDisabledFor / Set-GdSAsaApiEnabledFor' {
    BeforeEach {
        $global:AfCfg = [PSCustomObject]@{ ServerDir = 'X' }
        Mock -CommandName Get-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName) [PSCustomObject]@{ Config = $global:AfCfg; Entry = $null } }
        Mock -CommandName Save-GdSConfigFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Config) $global:AfCfg = $Config }
    }

    It 'marque la raison et le hash, puis un choix manuel efface le marquage' {
        Set-GdSAsaApiAutoDisabledFor -ServerName 'center' -Reason cache -Hash 'abc'
        $global:AfCfg.AsaApiDisabled | Should Be $true
        $global:AfCfg.AsaApiAutoDisabledReason | Should Be 'cache'
        $global:AfCfg.AsaApiAutoDisabledHash | Should Be 'abc'
        Set-GdSAsaApiEnabledFor -ServerName 'center' -Enabled $true
        $global:AfCfg.AsaApiDisabled | Should Be $false
        $global:AfCfg.PSObject.Properties['AsaApiAutoDisabledReason'] | Should BeNullOrEmpty
        $global:AfCfg.PSObject.Properties['AsaApiAutoDisabledHash'] | Should BeNullOrEmpty
    }
}

Describe 'GdSJeuxCore - Get-GdSAsaApiStuckCacheHash' {
    BeforeEach {
        $global:AfBin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $global:AfBin 'logs') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $global:AfBin 'ArkAscendedServer.exe') -Value 'exe'
        $global:AfPublished = $false
        Mock -CommandName Test-GdSAsaApiEnabled -ModuleName GdSJeuxCore -MockWith { param($Cfg) $true }
        Mock -CommandName Get-GdSAsaApiBinDir -ModuleName GdSJeuxCore -MockWith { param($Cfg) $global:AfBin }
        Mock -CommandName Get-GdSAsaApiCacheUrls -ModuleName GdSJeuxCore -MockWith { param($Cfg) 'https://cdn.example/cache/' }
        Mock -CommandName Test-GdSAsaApiCachePublished -ModuleName GdSJeuxCore -MockWith { param($Hash, $Urls) $global:AfPublished }
    }

    It 'renvoie le hash quand le journal montre la boucle de nouvel essai et que le fichier est absent' {
        Set-Content -LiteralPath (Join-Path $global:AfBin 'logs\ArkApi_1.log') -Value '[API][warning] Cache archive x.zip is unavailable or invalid. Retrying in 53 seconds.'
        Get-GdSAsaApiStuckCacheHash -Cfg ([PSCustomObject]@{}) | Should Match '^[0-9a-f]{64}$'
    }

    It "ne conclut rien si le fichier est publie ou si le reseau ne repond pas" {
        Set-Content -LiteralPath (Join-Path $global:AfBin 'logs\ArkApi_1.log') -Value 'no verified cache matches this executable'
        $global:AfPublished = $true
        Get-GdSAsaApiStuckCacheHash -Cfg ([PSCustomObject]@{}) | Should BeNullOrEmpty
        $global:AfPublished = $null
        Get-GdSAsaApiStuckCacheHash -Cfg ([PSCustomObject]@{}) | Should BeNullOrEmpty
    }

    It "ignore un journal normal (API chargee)" {
        Set-Content -LiteralPath (Join-Path $global:AfBin 'logs\ArkApi_1.log') -Value 'API was successfully loaded'
        Get-GdSAsaApiStuckCacheHash -Cfg ([PSCustomObject]@{}) | Should BeNullOrEmpty
    }
}

Describe 'GdSJeuxCore - Invoke-GdSAsaApiAutoFix (anticrash)' {
    BeforeEach {
        $global:AfCfg = [PSCustomObject]@{ ServerDir = 'X' }
        $global:AfStuck = $null
        $global:AfPublished = $true
        $global:AfDiscord = New-Object System.Collections.Generic.List[string]
        $global:AfData = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $global:AfData -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $global:AfData 'ArkAscendedServer.exe') -Value 'exe'
        Mock -CommandName Get-GdSActiveServerName -ModuleName GdSJeuxCore -MockWith { 'center' }
        Mock -CommandName Get-GdSActiveGameName -ModuleName GdSJeuxCore -MockWith { 'ArkAscended' }
        Mock -CommandName Test-GdSScheduledRestartInProgress -ModuleName GdSJeuxCore -MockWith { $false }
        Mock -CommandName Get-GdSServerStatus -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Running = $true } }
        Mock -CommandName Get-GdSConfig -ModuleName GdSJeuxCore -MockWith { $global:AfCfg }
        Mock -CommandName Get-GdSAsaApiStuckCacheHash -ModuleName GdSJeuxCore -MockWith { param($Cfg) $global:AfStuck }
        Mock -CommandName Set-GdSAsaApiAutoDisabledFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Reason, $Hash) }
        Mock -CommandName Set-GdSAsaApiEnabledFor -ModuleName GdSJeuxCore -MockWith { param($ServerName, $Enabled) }
        Mock -CommandName Send-GdSDiscordMessage -ModuleName GdSJeuxCore -MockWith { param($Message, $Kind) $global:AfDiscord.Add($Message) }
        Mock -CommandName Write-GdSIncidentLog -ModuleName GdSJeuxCore -MockWith { param($Message, $ServerName) }
        Mock -CommandName Restart-GdSServer -ModuleName GdSJeuxCore -MockWith { [PSCustomObject]@{ Success = $true; Message = 'ok' } }
        Mock -CommandName Start-Process -ModuleName GdSJeuxCore -MockWith { }
        Mock -CommandName Get-GdSServerDataPath -ModuleName GdSJeuxCore -MockWith { param($FileName) Join-Path $global:AfData $FileName }
        Mock -CommandName Get-GdSAsaApiBinDir -ModuleName GdSJeuxCore -MockWith { param($Cfg) $global:AfData }
        Mock -CommandName Get-GdSAsaApiCacheUrls -ModuleName GdSJeuxCore -MockWith { param($Cfg) 'https://cdn.example/cache/' }
        Mock -CommandName Test-GdSAsaApiCachePublished -ModuleName GdSJeuxCore -MockWith { param($Hash, $Urls) $global:AfPublished }
    }

    It "carte bloquee : desactive l'API ('cache'), le dit sur Discord et relance sans l'API" {
        $global:AfStuck = 'abc'
        Invoke-GdSAsaApiAutoFix | Should Match 'API desactivee'
        Assert-MockCalled Set-GdSAsaApiAutoDisabledFor -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Reason -eq 'cache' -and $Hash -eq 'abc' }
        Assert-MockCalled Restart-GdSServer -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
        $global:AfDiscord[0] | Should Match 'SANS l.API'
    }

    It "fichier publie apres une desactivation 'cache' : reactive l'API et lance le redemarrage avec preavis" {
        $global:AfCfg = [PSCustomObject]@{ AsaApiDisabled = $true; AsaApiAutoDisabledReason = 'cache' }
        Invoke-GdSAsaApiAutoFix | Should Match 'API reactivee'
        Assert-MockCalled Set-GdSAsaApiEnabledFor -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { $Enabled -eq $true }
        Assert-MockCalled Start-Process -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It -ParameterFilter { ($ArgumentList -join ' ') -match 'Invoke-ScheduledRestart\.ps1.*center' }
        $global:AfDiscord[0] | Should Match 'reactive l.API.*preavis'
    }

    It "ne verifie le reseau qu'une fois toutes les 10 min" {
        $global:AfCfg = [PSCustomObject]@{ AsaApiDisabled = $true; AsaApiAutoDisabledReason = 'cache' }
        $global:AfPublished = $false
        Invoke-GdSAsaApiAutoFix | Should BeNullOrEmpty
        Invoke-GdSAsaApiAutoFix | Should BeNullOrEmpty
        Assert-MockCalled Test-GdSAsaApiCachePublished -ModuleName GdSJeuxCore -Times 1 -Exactly -Scope It
    }

    It "ne reactive jamais une API desactivee pour 'echec' ou a la main" {
        $global:AfCfg = [PSCustomObject]@{ AsaApiDisabled = $true; AsaApiAutoDisabledReason = 'echec' }
        Invoke-GdSAsaApiAutoFix | Should BeNullOrEmpty
        $global:AfCfg = [PSCustomObject]@{ AsaApiDisabled = $true }
        Invoke-GdSAsaApiAutoFix | Should BeNullOrEmpty
        Assert-MockCalled Set-GdSAsaApiEnabledFor -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
        Assert-MockCalled Start-Process -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }

    It 'ne fait rien pendant un redemarrage programme (il gere lui-meme)' {
        $global:AfStuck = 'abc'
        Mock -CommandName Test-GdSScheduledRestartInProgress -ModuleName GdSJeuxCore -MockWith { $true }
        Invoke-GdSAsaApiAutoFix | Should BeNullOrEmpty
        Assert-MockCalled Restart-GdSServer -ModuleName GdSJeuxCore -Times 0 -Exactly -Scope It
    }
}

Describe 'GdSJeuxCore - Write-GdSIncidentLog (surveil-serveurs.log)' {
    It 'ajoute une ligne datee avec le nom de la carte, sans effacer les precedentes' {
        $global:IncPath = Join-Path $TestDrive 'surveil-serveurs.log'
        Mock -CommandName Get-GdSIncidentLogPath -ModuleName GdSJeuxCore -MockWith { $global:IncPath }
        Write-GdSIncidentLog -Message 'premiere panne' -ServerName 'Island'
        Write-GdSIncidentLog -Message 'deuxieme panne' -ServerName 'center'
        $lines = @(Get-Content -LiteralPath $global:IncPath)
        $lines.Count | Should Be 2
        $lines[0] | Should Match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}  \[Island\]  premiere panne$'
        $lines[1] | Should Match '\[center\]  deuxieme panne$'
    }
}
