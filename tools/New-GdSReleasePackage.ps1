#Requires -Version 5.1
<#
  Fabrique le paquet a distribuer pour Windows : dist\GdSJeux-Windows-<version>.zip et son
  empreinte de controle dist\GdSJeux-Windows-<version>.zip.sha256 (utilisee par la mise a jour
  automatique pour refuser un fichier abime ou modifie).

  Ne met dans le zip QUE le programme : jamais config.json, servers.json, servers\, sauvegardes ni
  journaux (ce sont les donnees propres a chaque installation).

  Usage : .\tools\New-GdSReleasePackage.ps1            (sortie dans .\dist)
#>
[CmdletBinding()]
param(
    [string]$OutputDir
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $OutputDir) { $OutputDir = Join-Path $root 'dist' }

$version = (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "VERSION invalide : '$version' (attendu : 1.2.3)" }

$name = "GdSJeux-Windows-$version"
$staging = Join-Path $OutputDir $name
$zip = Join-Path $OutputDir "$name.zip"
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
New-Item -ItemType Directory -Path $staging -Force | Out-Null

$items = @(
    'GdSJeux.ps1', 'Modules', 'assets', 'tools', 'lang',
    'Launch GdS Jeux.bat', 'Launch GdS Jeux (silencieux).vbs',
    'config.json.example', 'servers.json.example', 'update.json', 'VERSION',
    'LICENSE', 'README.md', 'CHANGELOG.md', 'docs'
)
foreach ($i in $items) {
    $src = Join-Path $root $i
    if (-not (Test-Path -LiteralPath $src)) { throw "Fichier attendu introuvable : $i" }
    Copy-Item -LiteralPath $src -Destination (Join-Path $staging $i) -Recurse -Force
}
foreach ($f in (Get-ChildItem -LiteralPath $root -Filter 'Invoke-*.ps1' -File)) {
    Copy-Item -LiteralPath $f.FullName -Destination $staging -Force
}
# Le paquet n'a pas besoin de ce script lui-meme.
Remove-Item -LiteralPath (Join-Path $staging 'tools\New-GdSReleasePackage.ps1') -Force -ErrorAction SilentlyContinue

# Garde-fou : aucune donnee propre a une installation ne doit partir dans le zip.
$forbidden = @('config.json', 'servers.json', 'update-settings.json', 'ark-cluster-discord.json')
foreach ($f in $forbidden) {
    if (Test-Path -LiteralPath (Join-Path $staging $f)) { throw "$f ne doit pas etre dans le paquet." }
}
foreach ($d in @('servers', 'servers_archive', 'backups', 'dev-sandbox', 'steamcmd', 'update-backups')) {
    if (Test-Path -LiteralPath (Join-Path $staging $d)) { throw "Le dossier $d ne doit pas etre dans le paquet." }
}
# Filtre par nom (pas -Include) : avec -LiteralPath, Windows PowerShell 5.1 ignore -Include et
# renvoyait TOUS les fichiers, ce qui faisait echouer chaque publication.
$stray = @(Get-ChildItem -LiteralPath $staging -Recurse -File | Where-Object { $_.Name -like '*.log' -or $_.Name -like '*.bak_*' })
if ($stray.Count -gt 0) {
    $list = ($stray | ForEach-Object { $_.FullName.Substring($staging.Length + 1) }) -join ', '
    throw "Des journaux ou des .bak_ se sont glisses dans le paquet : $list"
}

Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zip -CompressionLevel Optimal
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
Set-Content -LiteralPath "$zip.sha256" -Value "$hash  $name.zip" -Encoding ASCII
Remove-Item -LiteralPath $staging -Recurse -Force

Write-Host "Paquet pret : $zip"
Write-Host "Empreinte   : $hash"
