<#
.SYNOPSIS
    Baut Reinstall-Script-<Version>.zip fuer ein GitHub-Release.
.DESCRIPTION
    Die ZIP enthaelt genau einen Ordner "Reinstall-Script\" mit Start.bat, Install.ps1,
    programme.txt, LIESMICH.txt, VERSION.txt und lib\*.ps1. tests, docs, tools, .github,
    .git* und logs gehoeren nicht dazu.
    programme.txt wird byte-genau kopiert (Standardliste des Release).
    Start.bat und LIESMICH.txt werden mit CRLF-Zeilenenden verpackt (cmd.exe braucht CRLF).
    Eintragsnamen verwenden Schraegstriche (System.IO.Compression statt Compress-Archive).
    Rueckgabe: Pfad der ZIP.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [string]$SourceDir
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not $SourceDir) { $SourceDir = Split-Path -Parent $PSScriptRoot }
if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    throw "Quellordner nicht gefunden: $SourceDir"
}
$SourceDir = (Resolve-Path -LiteralPath $SourceDir).ProviderPath

$rootName = 'Reinstall-Script'

# Pflichtdateien pruefen (vor dem Anlegen der ZIP)
$required = @('Start.bat', 'Install.ps1', 'programme.txt', 'LIESMICH.txt', 'lib\Engine.ps1')
$missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $SourceDir $_) -PathType Leaf) })
if ($missing.Count -gt 0) {
    throw ("Release kann nicht gebaut werden, Pflichtdatei(en) fehlen in '{0}': {1}" -f $SourceDir, ($missing -join ', '))
}

function ConvertTo-CrLfBytes {
    param([byte[]]$Bytes)
    $ms = New-Object IO.MemoryStream
    $prev = -1
    foreach ($b in $Bytes) {
        if ($b -eq 10 -and $prev -ne 13) { $ms.WriteByte(13) }
        $ms.WriteByte($b)
        $prev = $b
    }
    return ,$ms.ToArray()
}

# Liste der Eintraege: Name in der ZIP -> Bytes
$items = New-Object System.Collections.Specialized.OrderedDictionary
foreach ($f in 'Start.bat', 'LIESMICH.txt') {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $SourceDir $f))
    $items["$rootName/$f"] = ConvertTo-CrLfBytes $bytes
}
foreach ($f in 'Install.ps1', 'programme.txt') {
    $items["$rootName/$f"] = [IO.File]::ReadAllBytes((Join-Path $SourceDir $f))
}
Get-ChildItem -LiteralPath (Join-Path $SourceDir 'lib') -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object {
    $items["$rootName/lib/$($_.Name)"] = [IO.File]::ReadAllBytes($_.FullName)
}
$items["$rootName/VERSION.txt"] = [Text.Encoding]::ASCII.GetBytes($Version + "`r`n")

# ZIP schreiben
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$zipPath = Join-Path (Resolve-Path -LiteralPath $OutDir).ProviderPath "$rootName-$Version.zip"
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }

$za = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($name in $items.Keys) {
        $entry = $za.CreateEntry($name, [IO.Compression.CompressionLevel]::Optimal)
        $s = $entry.Open()
        try {
            $data = [byte[]]$items[$name]
            $s.Write($data, 0, $data.Length)
        } finally { $s.Dispose() }
    }
} finally { $za.Dispose() }

$zipPath
