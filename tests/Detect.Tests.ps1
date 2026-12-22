# Detect.Tests.ps1 - Pester 3.4
. "$PSScriptRoot\..\lib\Detect.ps1"

function New-TestInventory {
    [pscustomobject]@{
        WingetIds = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
        ArpNames  = @('7-Zip 26.05 (x64)', 'Discord')
        AppxNames = @('Microsoft.PowerToys')
        ChocoIds  = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
    }
}

Describe 'Test-ProgramInstalled' {
    $inv = New-TestInventory
    [void]$inv.WingetIds.Add('Valve.Steam'); [void]$inv.ChocoIds.Add('vlc')

    It 'findet per winget-ID (Gross/klein egal)' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='valve.steam';Name='Steam'}) -Inventory $inv | Should Be 'winget'
    }
    It 'findet per Registry-Name' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='Discord.Discord';Name='Discord'}) -Inventory $inv | Should Be 'registry'
    }
    It 'findet per Registry-Praefix (7-Zip)' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='7zip.7zip';Name='7-Zip'}) -Inventory $inv | Should Be 'registry'
    }
    It 'findet per Appx-Name' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='Microsoft.PowerToys';Name='Microsoft.PowerToys'}) -Inventory $inv | Should Be 'appx'
    }
    It 'findet per choco' {
        Test-ProgramInstalled -Program ([pscustomobject]@{ChocoId='vlc';Name='VLC'}) -Inventory $inv | Should Be 'choco'
    }
    It 'ignoriert zu kurze Namen' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='7-'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'meldet nicht installiert' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='Foo.Bar';Name='Foo'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'behandelt Wildcard-Zeichen im Namen als Text' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Disc*'}) -Inventory $inv | Should BeNullOrEmpty
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='[Dd]iscord'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'verträgt ein leeres Inventar' {
        $empty = [pscustomobject]@{ WingetIds=(New-Object 'Collections.Generic.HashSet[string]'); ArpNames=@(); AppxNames=@(); ChocoIds=(New-Object 'Collections.Generic.HashSet[string]') }
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='A.B';Name='Discord'}) -Inventory $empty | Should BeNullOrEmpty
    }
}

Describe 'Get-ProgramCoreName' {
    It 'entfernt eine abschliessende Klammer und alles nach " – " bzw. " - "' {
        Get-ProgramCoreName -Name 'VALORANT (EU) – bringt Riot Client + Vanguard mit' | Should Be 'VALORANT'
        Get-ProgramCoreName -Name 'VALORANT (EU)' | Should Be 'VALORANT'
        Get-ProgramCoreName -Name 'Foo Bar - Zusatz' | Should Be 'Foo Bar'
        Get-ProgramCoreName -Name 'Foo Bar – Zusatz (x64)' | Should Be 'Foo Bar'
    }
    It 'laesst Namen ohne Klammer/Trennzeichen unveraendert (auch 7-Zip)' {
        Get-ProgramCoreName -Name '7-Zip' | Should Be '7-Zip'
        Get-ProgramCoreName -Name 'Visual Studio Code' | Should Be 'Visual Studio Code'
    }
    It 'entfernt nur eine abschliessende Klammer, nicht eine mittendrin' {
        Get-ProgramCoreName -Name 'Foo (Beta) Studio' | Should Be 'Foo (Beta) Studio'
    }
    It 'liefert leer fuer leere Eingabe' {
        Get-ProgramCoreName -Name '' | Should BeNullOrEmpty
        Get-ProgramCoreName -Name $null | Should BeNullOrEmpty
    }
}

Describe 'Test-ProgramInstalled: nur ganze Wörter' {
    $none = New-Object 'Collections.Generic.HashSet[string]'
    $inv = [pscustomobject]@{ WingetIds = $none; ChocoIds = $none; ArpNames = @('SteamVR', 'Discordia 2', 'Python 3.12.4 (64-bit)', 'Notepad++ (64-bit x64)'); AppxNames = @('SpotifyAB.SpotifyMusic') }
    It 'ein längeres Wort ist ein anderes Programm' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Steam'}) -Inventory $inv | Should BeNullOrEmpty
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Discord'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'Version oder Zusatz dahinter ist dasselbe Programm' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Python 3.12'}) -Inventory $inv | Should Be 'registry'
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Notepad++'}) -Inventory $inv | Should Be 'registry'
    }
    It 'Paketnamen aus dem Store haben keine Wortgrenzen' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Spotify'}) -Inventory $inv | Should Be 'appx'
    }
}

Describe 'Test-ProgramInstalled: Kernname (Klammer/Kommentar im Namen)' {
    $inv = [pscustomobject]@{
        WingetIds = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
        ArpNames  = @('VALORANT', 'Riot Client', 'Foo')
        AppxNames = @('Contoso.Widgets')
        ChocoIds  = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
    }
    It 'findet VALORANT (EU) – Kommentar ueber den Kernnamen VALORANT' {
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='RiotGames.Valorant.EU';Name='VALORANT (EU) – bringt Riot Client + Vanguard mit'}) -Inventory $inv | Should Be 'registry'
        Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='RiotGames.Valorant.EU';Name='VALORANT (EU)'}) -Inventory $inv | Should Be 'registry'
    }
    It 'findet auch ueber Appx-Namen' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Contoso.Widgets (Store) - Zusatz'}) -Inventory $inv | Should Be 'appx'
    }
    It 'ignoriert Kernnamen unter 4 Zeichen' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Foo (Beta)'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'behandelt Wildcards im Kernnamen als Text' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='VALOR* (EU)'}) -Inventory $inv | Should BeNullOrEmpty
    }
    It 'findet nichts, wenn weder Name noch Kernname passen' {
        Test-ProgramInstalled -Program ([pscustomobject]@{Name='Unbekannt (EU) – irgendwas'}) -Inventory $inv | Should BeNullOrEmpty
    }
}

Describe 'Get-InstalledInventory' {
    It 'liefert ohne winget/choco leere Mengen statt Fehler' {
        $inv = Get-InstalledInventory -WingetPath $null -ChocoPath $null
        $inv.WingetIds.Count | Should Be 0
        $inv.ChocoIds.Count | Should Be 0
        $inv.ArpNames.Count | Should BeGreaterThan 0
    }
    It 'liefert leere Mengen bei nicht existierenden Pfaden' {
        $inv = Get-InstalledInventory -WingetPath 'C:\gibt\es\nicht\winget.exe' -ChocoPath 'C:\gibt\es\nicht\choco.exe'
        $inv.WingetIds.Count | Should Be 0
        $inv.ChocoIds.Count | Should Be 0
    }
    It 'WingetIds ist case-insensitive' {
        $inv = Get-InstalledInventory -WingetPath $null -ChocoPath $null
        [void]$inv.WingetIds.Add('Abc.Def')
        $inv.WingetIds.Contains('abc.def') | Should Be $true
    }
}

Describe 'Test-InstallerBusy' {
    function Start-DetachedPing([string]$ExeName) {
        # Per WMI gestartet: Elternprozess ist NICHT dieser Test-Prozess
        $dir = Join-Path $env:TEMP ('dt_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $exe = Join-Path $dir $ExeName
        Copy-Item "$env:WINDIR\System32\PING.EXE" $exe
        $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = "`"$exe`" -n 40 127.0.0.1" }
        Start-Sleep -Milliseconds 600
        [pscustomobject]@{ Dir = $dir; ProcessId = [int]$r.ProcessId }
    }
    function Stop-DetachedPing($h) {
        try { Stop-Process -Id $h.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Milliseconds 300
        Remove-Item $h.Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'liefert einen String oder $null und wirft nicht' {
        $r = Test-InstallerBusy
        ($null -eq $r -or $r -is [string]) | Should Be $true
    }
    It 'meldet Windows Installer belegt, wenn der Mutex existiert' {
        $m = New-Object Threading.Mutex($false, 'Global\_MSIExecute')
        try {
            Test-InstallerBusy | Should Be 'Windows Installer belegt'
        } finally { $m.Dispose() }
    }
    It 'findet laufenden Prozess *setup* (case-insensitive)' {
        $h = Start-DetachedPing 'MySETUPtest.exe'
        try {
            @(Get-InstallerProcessName) -contains 'MySETUPtest' | Should Be $true
        } finally { Stop-DetachedPing $h }
    }
    It 'findet laufenden Prozess *install*' {
        $h = Start-DetachedPing 'Foo_InStAlLer.exe'
        try {
            @(Get-InstallerProcessName) -contains 'Foo_InStAlLer' | Should Be $true
        } finally { Stop-DetachedPing $h }
    }
    It 'ignoriert Kindprozesse der eigenen Sitzung' {
        $dir = Join-Path $env:TEMP ('dt_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $exe = Join-Path $dir 'ChildInstallTest.exe'
        Copy-Item "$env:WINDIR\System32\PING.EXE" $exe
        $p = Start-Process -FilePath $exe -ArgumentList '-n 40 127.0.0.1' -PassThru -WindowStyle Hidden
        try {
            Start-Sleep -Milliseconds 600
            @(Get-InstallerProcessName) -contains 'ChildInstallTest' | Should Be $false
        } finally {
            try { $p.Kill() } catch {}
            Start-Sleep -Milliseconds 300
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-InstallerProcessName: eigene Prozesse' {
    It 'winget und Setup unterhalb des eigenen Prozesses zaehlen nicht (auch Enkel), fremde schon' {
        Mock Get-CimInstance { @(
            [pscustomobject]@{ ProcessId = 900010; ParentProcessId = $PID; Name = 'winget.exe' }
            [pscustomobject]@{ ProcessId = 900011; ParentProcessId = 900010; Name = 'VendorSetup.exe' }
            [pscustomobject]@{ ProcessId = 900012; ParentProcessId = 4; Name = 'choco.exe' }
        ) }
        @(Get-InstallerProcessName) -join ',' | Should Be 'choco'
    }
    It 'nur ein Schnappschuss: ein gerade erst gestartetes eigenes winget gilt nie als fremd' {
        # Real passiert (GitHub-Lauf 51110108210): Elternliste gelesen, dann startete ein Pool-Worker winget -> 10 s Wartezeit
        Mock Get-CimInstance { @([pscustomobject]@{ ProcessId = 4; ParentProcessId = 0; Name = 'System' }) }
        Mock Get-Process { @([pscustomobject]@{ Id = 900020; ProcessName = 'winget' }) }
        @(Get-InstallerProcessName).Count | Should Be 0
    }
    It 'Prozessliste nicht lesbar -> nichts melden statt eigene Prozesse fuer fremde zu halten' {
        Mock Get-CimInstance { throw 'WMI kaputt' }
        Mock Get-Process { @([pscustomobject]@{ Id = 900020; ProcessName = 'winget' }) }
        @(Get-InstallerProcessName).Count | Should Be 0
    }
}

Describe 'Test-InstallerBusy -Ignore' {
    It 'ueberspringt genannte Prozesse, meldet aber andere' {
        Mock Get-InstallerProcessName { @('ResidentSetup', 'AndererInstaller') }
        Test-InstallerBusy | Should Be 'ResidentSetup'
        Test-InstallerBusy -Ignore @('residentsetup') | Should Be 'AndererInstaller'
        Test-InstallerBusy -Ignore @('ResidentSetup', 'AndererInstaller') | Should BeNullOrEmpty
    }
    It 'gilt auch fuer den Windows-Installer-Mutex' {
        Mock Get-InstallerProcessName { @() }
        $m = New-Object Threading.Mutex($false, 'Global\_MSIExecute')
        try {
            Test-InstallerBusy | Should Be 'Windows Installer belegt'
            Test-InstallerBusy -Ignore @('Windows Installer belegt') | Should BeNullOrEmpty
        } finally { $m.Dispose() }
    }
}

Describe 'Get-InstalledInventory Timeout' {
    It 'bricht ein haengendes winget nach ToolTimeoutSec ab und liefert leere Menge' {
        $fake = Join-Path $TestDrive 'winget.cmd'
        Set-Content -LiteralPath $fake -Value "@echo off`r`nping -n 30 127.0.0.1 >nul" -Encoding Ascii
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $inv = Get-InstalledInventory -WingetPath $fake -ChocoPath $null -ToolTimeoutSec 2
        $sw.Stop()
        $inv.WingetIds.Count | Should Be 0
        $sw.Elapsed.TotalSeconds | Should BeLessThan 20
        # Prozessbaum wurde beendet: kein ping aus dem Fake-Skript uebrig
        Start-Sleep -Milliseconds 500
        @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -like '*-n 30 127.0.0.1*' }).Count | Should Be 0
    }
    It 'bricht ein haengendes choco ab und liefert leere Menge' {
        $fake = Join-Path $TestDrive 'choco.cmd'
        Set-Content -LiteralPath $fake -Value "@echo off`r`nping -n 30 127.0.0.1 >nul" -Encoding Ascii
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $inv = Get-InstalledInventory -WingetPath $null -ChocoPath $fake -ToolTimeoutSec 2
        $sw.Stop()
        $inv.ChocoIds.Count | Should Be 0
        $sw.Elapsed.TotalSeconds | Should BeLessThan 25
    }
    It 'liest choco-Ausgabe (name|version) bei normalem Lauf' {
        $fake = Join-Path $TestDrive 'choco_ok.cmd'
        Set-Content -LiteralPath $fake -Value "@echo off`r`nif ""%1""==""--version"" (echo 2.2.0) else (echo vlc^|3.0.0& echo git^|2.40)" -Encoding Ascii
        $inv = Get-InstalledInventory -WingetPath $null -ChocoPath $fake -ToolTimeoutSec 20
        $inv.ChocoIds.Contains('VLC') | Should Be $true
        $inv.ChocoIds.Contains('git') | Should Be $true
    }
}

Describe 'Get-InstallerProcessName Ignorierliste' {
    function New-FakeProc([int]$Id, [string]$Name) { [pscustomobject]@{ Id = $Id; ProcessName = $Name } }
    It 'ignoriert residente Systemprozesse (TrustedInstaller, TiWorker, InstallAgent, InstallAgentUserBroker)' {
        $procs = @(
            (New-FakeProc 900001 'TrustedInstaller'), (New-FakeProc 900002 'tiworker'),
            (New-FakeProc 900003 'InstallAgent'), (New-FakeProc 900004 'InstallAgentUserBroker')
        )
        @(Get-InstallerProcessName -Process $procs).Count | Should Be 0
    }
    It 'meldet echte Installer neben ignorierten' {
        $procs = @((New-FakeProc 900001 'TrustedInstaller'), (New-FakeProc 900005 'VendorSetup'), (New-FakeProc 900006 'WINGET'))
        $names = @(Get-InstallerProcessName -Process $procs)
        $names -contains 'VendorSetup' | Should Be $true
        $names -contains 'WINGET' | Should Be $true
        $names -contains 'TrustedInstaller' | Should Be $false
    }
}
