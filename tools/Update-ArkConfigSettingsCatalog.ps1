[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $PSScriptRoot '..\assets\ark-config-settings.csv')
)

$ErrorActionPreference = 'Stop'

function Invoke-ArkWikiApi {
    param([Parameter(Mandatory)][hashtable]$Parameters)

    $pairs = foreach ($key in $Parameters.Keys) {
        '{0}={1}' -f [Uri]::EscapeDataString([string]$key), [Uri]::EscapeDataString([string]$Parameters[$key])
    }
    $uri = 'https://ark.wiki.gg/api.php?' + ($pairs -join '&')
    Invoke-RestMethod -Uri $uri -TimeoutSec 60 -Headers @{
        'User-Agent' = 'GdSJeux-ArkConfigCatalogUpdater/1.0 (local admin tool)'
    }
}

function ConvertFrom-ArkWikiText {
    param([AllowEmptyString()][string]$Text)

    $value = [string]$Text
    $value = $value -replace '<br\s*/?>', ' '
    $value = $value -replace '</?code>', ''
    $value = $value -replace '\{\{=\}\}', '='
    $value = [regex]::Replace($value, '\[\[[^|\]]+\|([^\]]+)\]\]', '$1')
    $value = [regex]::Replace($value, '\[\[([^\]]+)\]\]', '$1')
    $value = [regex]::Replace($value, '\{\{ItemLink\|([^|}]+)(?:\|[^}]*)?\}\}', '$1')
    $value = $value -replace "''+", ''
    $value = $value -replace '<[^>]+>', ' '
    $value = $value -replace '\{\{[^{}]+\}\}', ' '
    $value = [System.Net.WebUtility]::HtmlDecode($value)
    ($value -replace '\s+', ' ').Trim()
}

function Get-ArkWikiTemplateField {
    param(
        [Parameter(Mandatory)][string]$Block,
        [Parameter(Mandatory)][string]$Name
    )

    $match = [regex]::Match($Block, '(?im)^\|[ \t]*' + [regex]::Escape($Name) + '[ \t]*=[ \t]*(.*?)[ \t]*$')
    if ($match.Success) { return $match.Groups[1].Value.Trim() }
    ''
}

function Get-ArkWikiTemplateDescription {
    param([Parameter(Mandatory)][string]$Block)

    $description = Get-ArkWikiTemplateField -Block $Block -Name 'info'
    if ($description) { return ConvertFrom-ArkWikiText $description }

    # Certaines lignes anciennes utilisent un parametre positionnel au lieu de "info =".
    foreach ($line in ($Block -split "`r?`n")) {
        if ($line -match '^\|[ \t]+(?![A-Za-z][A-Za-z0-9_]*[ \t]*=)(.+)$') {
            $candidate = ConvertFrom-ArkWikiText $Matches[1]
            if ($candidate) { return $candidate }
        }
    }
    ''
}

$response = Invoke-ArkWikiApi -Parameters @{
    action = 'parse'
    page = 'Server configuration'
    prop = 'wikitext'
    format = 'json'
    formatversion = '2'
}
$wikiText = [string]$response.parse.wikitext
if ($wikiText.Length -lt 100000) {
    throw "Page de configuration ARK anormalement courte ($($wikiText.Length) caracteres); mise a jour refusee."
}

$rows = New-Object System.Collections.Generic.List[object]
$lines = @($wikiText -split "`r?`n")
$file = ''
$section = ''

for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($line -match '^===[ \t]*GameUserSettings\.ini[ \t]*===') {
        $file = 'GameUserSettings'
        $section = ''
        continue
    }
    if ($line -match '^===[ \t]*Game\.ini[ \t]*===') {
        $file = 'Game'
        $section = '/Script/ShooterGame.ShooterGameMode'
        continue
    }
    if ($line -match '^==[ \t]*DynamicConfig') {
        $file = ''
        $section = ''
        continue
    }
    if ($line -match '^====[ \t]*(\[[^]]+\])[ \t]*====') {
        $headingSection = $Matches[1].Trim('[', ']')
        if ($file -eq 'GameUserSettings' -or $headingSection -eq 'ModInstaller') {
            $section = $headingSection
        }
        continue
    }
    if (-not $file -or -not $section -or $line -notmatch '^\{\{Server config variable') { continue }

    # Les templates contiennent eux-memes d'autres {{templates}} : compter les accolades permet
    # d'extraire le bloc complet sans casser au premier }} interne.
    $blockLines = New-Object System.Collections.Generic.List[string]
    $depth = 0
    do {
        $current = $lines[$i]
        $blockLines.Add($current)
        $depth += ([regex]::Matches($current, '\{\{')).Count
        $depth -= ([regex]::Matches($current, '\}\}')).Count
        $i++
    } while ($i -lt $lines.Count -and $depth -gt 0)
    $i--

    $block = $blockLines -join "`n"
    $key = Get-ArkWikiTemplateField -Block $block -Name 'name'
    $asa = Get-ArkWikiTemplateField -Block $block -Name 'inASA'
    if ($asa -eq 'Tes') { $asa = 'Yes' } # coquille historique de la page source
    if ($key -notmatch '^[A-Za-z][A-Za-z0-9_]*$' -or $asa -eq 'No' -or -not $asa) { continue }

    $rows.Add([PSCustomObject][ordered]@{
        Key           = $key
        File          = $file
        Section       = $section
        Default       = ConvertFrom-ArkWikiText (Get-ArkWikiTemplateField -Block $block -Name 'default')
        ValueType     = ConvertFrom-ArkWikiText (Get-ArkWikiTemplateField -Block $block -Name 'type')
        Compatibility = if ($asa -eq 'Yes') { 'Confirmed' } else { 'Unknown' }
        Description   = Get-ArkWikiTemplateDescription -Block $block
        SourcePage    = 'Server configuration'
    })
}

$duplicates = @($rows | Group-Object File, Section, Key | Where-Object Count -gt 1)
if ($duplicates.Count -gt 0) {
    throw "Catalogue de reglages ARK en double ($($duplicates.Count) cible(s)); mise a jour refusee."
}
$confirmedCount = @($rows | Where-Object Compatibility -eq 'Confirmed').Count
if ($rows.Count -lt 300 -or $confirmedCount -lt 180) {
    throw "Catalogue de reglages ARK anormalement petit ($($rows.Count), dont $confirmedCount confirmes ASA); mise a jour refusee."
}

$parent = Split-Path -Parent $OutputPath
if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
$rows |
    Sort-Object File, Section, Key |
    Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "Reglages ARK : $($rows.Count), dont $confirmedCount confirmes ASA -> $OutputPath"
