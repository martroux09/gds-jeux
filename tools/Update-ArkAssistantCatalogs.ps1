[CmdletBinding()]
param(
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\assets'),
    [switch]$SkipEngramEnrichment
)

$ErrorActionPreference = 'Stop'

function Get-WikiRawPage {
    param([Parameter(Mandatory)][string]$Page)

    $encodedPage = [Uri]::EscapeDataString($Page).Replace('%2F', '/')
    $uri = "https://ark.wiki.gg/wiki/${encodedPage}?action=raw"
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $uri -TimeoutSec 45 -Headers @{
                'User-Agent' = 'GdSJeux-ArkCatalogUpdater/1.0 (local admin tool)'
            }
            Start-Sleep -Milliseconds 250
            return $response.Content
        } catch {
            $statusCode = 0
            if ($_.Exception.Response) { $statusCode = [int]$_.Exception.Response.StatusCode }
            if ($statusCode -ne 429 -or $attempt -eq 4) { throw }
            Start-Sleep -Seconds ([Math]::Pow(2, $attempt))
        }
    }
}

function Convert-WikiLabel {
    param([AllowEmptyString()][string]$Value)

    $label = $Value.Trim()
    $itemLink = [regex]::Match($label, '^\{\{ItemLink\|([^|}]+)')
    if ($itemLink.Success) { return $itemLink.Groups[1].Value.Trim() }
    $wikiLink = [regex]::Match($label, '^\[\[[^|\]]+\|([^\]]+)\]\]$')
    if ($wikiLink.Success) { return $wikiLink.Groups[1].Value.Trim() }
    $simpleLink = [regex]::Match($label, '^\[\[([^\]]+)\]\]$')
    if ($simpleLink.Success) { return $simpleLink.Groups[1].Value.Trim() }
    $label
}

function Invoke-WikiApi {
    param([Parameter(Mandatory)][hashtable]$Parameters)

    $pairs = foreach ($key in $Parameters.Keys) {
        '{0}={1}' -f [Uri]::EscapeDataString([string]$key), [Uri]::EscapeDataString([string]$Parameters[$key])
    }
    $uri = 'https://ark.wiki.gg/api.php?' + ($pairs -join '&')
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $response = Invoke-RestMethod -Uri $uri -TimeoutSec 45 -Headers @{
                'User-Agent' = 'GdSJeux-ArkCatalogUpdater/1.1 (local admin tool)'
            }
            Start-Sleep -Milliseconds 150
            return $response
        } catch {
            $statusCode = 0
            if ($_.Exception.Response) { $statusCode = [int]$_.Exception.Response.StatusCode }
            if ($statusCode -ne 429 -or $attempt -eq 5) { throw }
            Start-Sleep -Seconds ([Math]::Pow(2, $attempt))
        }
    }
}

$itemPages = @(
    'Resources', 'Tools', 'Armor', 'Saddles', 'Structures', 'Vehicles', 'Dye',
    'Consumables', 'Recipes', 'Eggs', 'Farming', 'Seeds', 'Weapons', 'Ammunition',
    'Skins', 'Chibi Pets', 'Artifacts', 'Trophy', 'Unobtainable'
)

$itemsByClass = @{}
$unparsedItemRows = New-Object System.Collections.Generic.List[string]
foreach ($page in $itemPages) {
    $raw = Get-WikiRawPage -Page "Item_IDs/$page"
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -notmatch '^\{\{Id item\|') { continue }
        $match = [regex]::Match(
            $line,
            '^\{\{Id item\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|}]*)\|([^|}]*)'
        )
        if (-not $match.Success) {
            $unparsedItemRows.Add("$page :: $line")
            continue
        }

        $stackText = $match.Groups[3].Value.Trim()
        $stackMatch = [regex]::Match($stackText, '^(\d+)')
        if (-not $stackMatch.Success) { continue }
        $stackSize = [int]$stackMatch.Groups[1].Value
        $classString = $match.Groups[5].Value.Trim()
        if (-not $classString) {
            $blueprintPath = $match.Groups[6].Value.Trim()
            $leafMatch = [regex]::Match($blueprintPath, '(PrimalItem[A-Za-z0-9_]+)$')
            if ($leafMatch.Success) { $classString = $leafMatch.Groups[1].Value + '_C' }
        }
        if ($stackSize -le 1 -or $classString -notmatch '^PrimalItem[A-Za-z0-9_]+_C$') { continue }

        $candidate = [PSCustomObject][ordered]@{
            Name          = (Convert-WikiLabel $match.Groups[1].Value)
            Category      = $match.Groups[2].Value.Trim()
            DefaultStack  = $stackSize
            ClassString   = $classString
            SourcePage    = "Item IDs/$page"
        }
        if (-not $itemsByClass.ContainsKey($classString)) { $itemsByClass[$classString] = $candidate }
    }
}

$engramRaw = Get-WikiRawPage -Page 'Engram_class_names'
$engramsByClass = @{}
foreach ($line in ($engramRaw -split "`r?`n")) {
    $match = [regex]::Match(
        $line,
        '^\|\s*(.*?)\s*\|\|\s*(EngramEntry_[A-Za-z0-9_]+_C)\s*\|\|\s*([^|]*)\|\|\s*([^|]*)\|\|\s*([^|]*)'
    )
    if (-not $match.Success) { continue }

    $classString = $match.Groups[2].Value.Trim()
    $candidate = [PSCustomObject][ordered]@{
        Name           = (Convert-WikiLabel $match.Groups[1].Value)
        NameFr         = ''
        EngramClass    = $classString
        EngramIndex    = $match.Groups[3].Value.Trim()
        EngramPoints   = $match.Groups[4].Value.Trim()
        RequiredLevel  = $match.Groups[5].Value.Trim()
        ImageName      = ''
        IconFile       = ''
        SourcePage     = 'Engram class names'
    }
    if (-not $engramsByClass.ContainsKey($classString)) { $engramsByClass[$classString] = $candidate }
}

if ($itemsByClass.Count -lt 300) {
    throw "Catalogue d'items anormalement petit ($($itemsByClass.Count)); mise a jour refusee."
}
if ($engramsByClass.Count -lt 400) {
    throw "Catalogue d'engrammes anormalement petit ($($engramsByClass.Count)); mise a jour refusee."
}

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}

if (-not $SkipEngramEnrichment) {
    Write-Host "Enrichissement des $($engramsByClass.Count) engrammes (noms FR + icones locales)..."
    $engramsByName = @{}
    foreach ($entry in $engramsByClass.Values) {
        $engramsByName[[string]$entry.Name] = $entry
    }

    # L'API MediaWiki accepte plusieurs pages par requete : beaucoup moins agressif que 617 pages HTML.
    $names = @($engramsByName.Keys | Sort-Object)
    for ($offset = 0; $offset -lt $names.Count; $offset += 40) {
        $last = [Math]::Min($offset + 39, $names.Count - 1)
        $batch = @($names[$offset..$last])
        $result = Invoke-WikiApi -Parameters @{
            action = 'query'; format = 'json'; formatversion = '2'; redirects = '1'
            prop = 'revisions'; rvprop = 'content'; rvslots = 'main'; titles = ($batch -join '|')
        }
        $redirects = @{}
        foreach ($redirect in @($result.query.redirects)) { $redirects[[string]$redirect.to] = [string]$redirect.from }
        foreach ($page in @($result.query.pages)) {
            if ($page.missing) { continue }
            $lookupName = if ($engramsByName.ContainsKey([string]$page.title)) {
                [string]$page.title
            } elseif ($redirects.ContainsKey([string]$page.title) -and $engramsByName.ContainsKey($redirects[[string]$page.title])) {
                $redirects[[string]$page.title]
            } else { '' }
            if (-not $lookupName) { continue }
            $content = [string]$page.revisions[0].slots.main.content
            $fr = [regex]::Match($content, '(?im)^\[\[fr:([^\]|#]+)')
            if ($fr.Success) { $engramsByName[$lookupName].NameFr = $fr.Groups[1].Value.Trim() }
            $image = [regex]::Match($content, '(?im)^\s*\|\s*image\s*=\s*([^\r\n|]+)')
            if ($image.Success) { $engramsByName[$lookupName].ImageName = $image.Groups[1].Value.Trim() }
        }
    }

    $imageNames = @($engramsByClass.Values | ForEach-Object ImageName | Where-Object { $_ } | Sort-Object -Unique)
    $thumbByImage = @{}
    for ($offset = 0; $offset -lt $imageNames.Count; $offset += 40) {
        $last = [Math]::Min($offset + 39, $imageNames.Count - 1)
        $batch = @($imageNames[$offset..$last])
        $result = Invoke-WikiApi -Parameters @{
            action = 'query'; format = 'json'; formatversion = '2'; prop = 'imageinfo'
            iiprop = 'url'; iiurlwidth = '96'; titles = (($batch | ForEach-Object { "File:$_" }) -join '|')
        }
        foreach ($page in @($result.query.pages)) {
            if ($page.missing -or -not $page.imageinfo) { continue }
            $imageName = ([string]$page.title) -replace '^File:', ''
            $thumbByImage[$imageName.ToLowerInvariant()] = [string]$page.imageinfo[0].thumburl
        }
    }

    $iconDirectory = Join-Path $OutputDirectory 'ark-engram-icons'
    if (-not (Test-Path -LiteralPath $iconDirectory)) {
        New-Item -ItemType Directory -Path $iconDirectory -Force | Out-Null
    }
    $downloaded = 0
    foreach ($entry in @($engramsByClass.Values | Sort-Object Name)) {
        $imageKey = ([string]$entry.ImageName).ToLowerInvariant()
        if (-not $imageKey -or -not $thumbByImage.ContainsKey($imageKey)) { continue }
        $fileName = "$($entry.EngramClass).png"
        $iconPath = Join-Path $iconDirectory $fileName
        if (-not (Test-Path -LiteralPath $iconPath)) {
            for ($attempt = 1; $attempt -le 4; $attempt++) {
                try {
                    Invoke-WebRequest -UseBasicParsing -Uri $thumbByImage[$imageKey] -OutFile $iconPath -TimeoutSec 45 -Headers @{
                        'User-Agent' = 'GdSJeux-ArkCatalogUpdater/1.1 (local admin tool)'
                    }
                    break
                } catch {
                    if ($attempt -eq 4) { Write-Warning "Icone non telechargee pour $($entry.Name): $($_.Exception.Message)"; break }
                    Start-Sleep -Seconds ([Math]::Pow(2, $attempt))
                }
            }
        }
        if (Test-Path -LiteralPath $iconPath) {
            $entry.IconFile = "ark-engram-icons/$fileName"
            $downloaded++
        }
        if (($downloaded % 50) -eq 0 -and $downloaded -gt 0) { Write-Host "  $downloaded icones disponibles..." }
    }
    Write-Host "Icones d'engrammes : $downloaded / $($engramsByClass.Count)"
}

$itemPath = Join-Path $OutputDirectory 'ark-stackable-items.csv'
$engramPath = Join-Path $OutputDirectory 'ark-engram-entries.csv'

$itemsByClass.Values |
    Sort-Object Category, Name, ClassString |
    Export-Csv -LiteralPath $itemPath -NoTypeInformation -Encoding UTF8
$engramsByClass.Values |
    Sort-Object Name, EngramClass |
    Export-Csv -LiteralPath $engramPath -NoTypeInformation -Encoding UTF8

Write-Host "Items empilables : $($itemsByClass.Count) -> $itemPath"
Write-Host "Engrammes        : $($engramsByClass.Count) -> $engramPath"
if ($unparsedItemRows.Count -gt 0) {
    Write-Warning "$($unparsedItemRows.Count) ligne(s) Item IDs non reconnue(s); elles n'ont pas ete importees."
    $unparsedItemRows | ForEach-Object { Write-Verbose $_ }
}
