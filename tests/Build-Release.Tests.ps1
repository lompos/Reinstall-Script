# Pester 3 - Tests fuer tools\Build-Release.ps1
$repoRoot = Split-Path -Parent $PSScriptRoot
$script   = Join-Path $repoRoot 'tools\Build-Release.ps1'
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-ReleaseFixture {
    param([string]$Root)
    foreach ($d in 'lib','tests','docs','tools','.github\workflows','logs') {
        New-Item -ItemType Directory -Path (Join-Path $Root $d) -Force | Out-Null
    }
    $bom = New-Object Text.UTF8Encoding $true
    [IO.File]::WriteAllText((Join-Path $Root 'Install.ps1'), "# dummy`r`n", $bom)
    # Start.bat bewusst mit LF (wie nach einem git-Checkout ohne eol=crlf)
    [IO.File]::WriteAllText((Join-Path $Root 'Start.bat'), "@echo off`necho hi`n", (New-Object Text.UTF8Encoding $false))
    [IO.File]::WriteAllText((Join-Path $Root 'LIESMICH.txt'), "Zeile 1`nZeile 2`n", $bom)
    [IO.File]::WriteAllText((Join-Path $Root 'lib\Engine.ps1'), "# engine`r`n", $bom)
    [IO.File]::WriteAllText((Join-Path $Root 'lib\Common.ps1'), "# common`r`n", $bom)
    [IO.File]::WriteAllText((Join-Path $Root 'tests\x.Tests.ps1'), "# t`r`n", $bom)
    [IO.File]::WriteAllText((Join-Path $Root 'docs\x.md'), "doc`r`n")
    [IO.File]::WriteAllText((Join-Path $Root 'tools\x.ps1'), "# tool`r`n", $bom)
    [IO.File]::WriteAllText((Join-Path $Root '.github\workflows\x.yml'), "a: b`n")
    [IO.File]::WriteAllText((Join-Path $Root 'logs\x.log'), "log`n")
    Copy-Item -LiteralPath (Join-Path $repoRoot 'programme.txt') -Destination (Join-Path $Root 'programme.txt')
}

function Get-ZipEntryBytes {
    param([string]$Zip, [string]$Name)
    $za = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $e = $za.GetEntry($Name)
        if (-not $e) { return $null }
        $s = $e.Open(); $ms = New-Object IO.MemoryStream
        $s.CopyTo($ms); $s.Dispose()
        return ,$ms.ToArray()
    } finally { $za.Dispose() }
}

function Get-Sha256 {
    param([byte[]]$Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)) } finally { $sha.Dispose() }
}

Describe 'Build-Release' {
    $fx  = Join-Path $TestDrive 'fixture'
    $out = Join-Path $TestDrive 'out'
    New-ReleaseFixture -Root $fx
    $zip = & $script -Version 9.9.9 -OutDir $out -SourceDir $fx

    $names = @()
    if ($zip -and (Test-Path -LiteralPath $zip)) {
        $za = [IO.Compression.ZipFile]::OpenRead($zip)
        $names = @($za.Entries | ForEach-Object { $_.FullName })
        $za.Dispose()
    }

    It 'liefert den Pfad der ZIP und die Datei existiert' {
        $zip | Should Be (Join-Path $out 'Reinstall-Script-9.9.9.zip')
        Test-Path -LiteralPath $zip | Should Be $true
    }
    It 'alle Eintraege beginnen mit Reinstall-Script/' {
        $names.Count | Should BeGreaterThan 0
        @($names | Where-Object { -not $_.StartsWith('Reinstall-Script/') }).Count | Should Be 0
    }
    It 'verwendet keine Backslashes in Eintragsnamen' {
        @($names | Where-Object { $_.Contains('\') }).Count | Should Be 0
    }
    foreach ($n in 'Start.bat','Install.ps1','programme.txt','LIESMICH.txt','VERSION.txt','lib/Engine.ps1','lib/Common.ps1') {
        It "enthaelt $n" {
            ($names -contains "Reinstall-Script/$n") | Should Be $true
        }
    }
    foreach ($n in 'tests/','docs/','.github/','tools/','logs/') {
        It "enthaelt keinen Eintrag mit $n" {
            @($names | Where-Object { $_.Contains($n) }).Count | Should Be 0
        }
    }
    It 'Start.bat enthaelt CRLF und kein einzelnes LF' {
        $b = Get-ZipEntryBytes $zip 'Reinstall-Script/Start.bat'
        $t = [Text.Encoding]::ASCII.GetString($b)
        $t.Contains("`r`n") | Should Be $true
        $t.Replace("`r`n", '').Contains("`n") | Should Be $false
    }
    It 'LIESMICH.txt hat CRLF und behaelt das BOM' {
        $b = Get-ZipEntryBytes $zip 'Reinstall-Script/LIESMICH.txt'
        $t = [Text.Encoding]::UTF8.GetString($b)
        $t.Contains("`r`n") | Should Be $true
        $t.Replace("`r`n", '').Contains("`n") | Should Be $false
        $b[0] | Should Be 0xEF; $b[1] | Should Be 0xBB; $b[2] | Should Be 0xBF
    }
    It 'programme.txt ist byte-genau identisch (SHA256)' {
        $b = Get-ZipEntryBytes $zip 'Reinstall-Script/programme.txt'
        $real = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'programme.txt'))
        (Get-Sha256 $b) | Should Be (Get-Sha256 $real)
    }
    It '.ps1-Dateien sind byte-genau kopiert (BOM bleibt)' {
        $b = Get-ZipEntryBytes $zip 'Reinstall-Script/lib/Engine.ps1'
        $src = [IO.File]::ReadAllBytes((Join-Path $fx 'lib\Engine.ps1'))
        (Get-Sha256 $b) | Should Be (Get-Sha256 $src)
    }
    It 'VERSION.txt enthaelt die Versionsnummer' {
        $b = Get-ZipEntryBytes $zip 'Reinstall-Script/VERSION.txt'
        [Text.Encoding]::UTF8.GetString($b).Trim() | Should Be '9.9.9'
    }
    It 'bricht mit klarer Meldung ab, wenn eine Pflichtdatei fehlt' {
        $fx2 = Join-Path $TestDrive 'fixture2'
        New-ReleaseFixture -Root $fx2
        Remove-Item -LiteralPath (Join-Path $fx2 'Install.ps1')
        $msg = ''
        try { & $script -Version 9.9.8 -OutDir (Join-Path $TestDrive 'out2') -SourceDir $fx2 } catch { $msg = $_.Exception.Message }
        $msg | Should Match 'Install\.ps1'
        Test-Path -LiteralPath (Join-Path $TestDrive 'out2\Reinstall-Script-9.9.8.zip') | Should Be $false
    }
    It 'ueberschreibt eine vorhandene ZIP' {
        $again = & $script -Version 9.9.9 -OutDir $out -SourceDir $fx
        $again | Should Be $zip
    }
}
