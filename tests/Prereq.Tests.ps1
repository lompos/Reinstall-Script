# Prereq.Tests.ps1 - Pester 3.4
# Tests aendern nie den Systemzustand: alles Systemnahe wird gemockt, Initialize-* laufen nur mit -DryRun oder mit Mocks.
. "$PSScriptRoot\..\lib\Common.ps1"
. "$PSScriptRoot\..\lib\ProgramList.ps1"
. "$PSScriptRoot\..\lib\Prereq.ps1"
# Methods.ps1 (Task 4) liefert Get-WingetVersion / Test-WingetSupportsDownload / Invoke-FileDownload.
$script:HasMethods = Test-Path -LiteralPath "$PSScriptRoot\..\lib\Methods.ps1"
if ($script:HasMethods) { . "$PSScriptRoot\..\lib\Methods.ps1" }

Describe 'New-PrereqItem' {
    It 'hat die Form eines Programm-Items' {
        $i = New-PrereqItem -Name 'Test'
        $i.Name | Should Be 'Test'
        $i.Status | Should Be 'Wartend'
        $i.Progress | Should Be 0
        $i.Method | Should Be ''
        $i.Attempt | Should Be 1
        $i.MaxAttempts | Should Be 1
        $i.Critical | Should Be $false
        ($i -is [hashtable]) | Should Be $true
    }
}

Describe 'Get-PendingRebootReasons' {
    It 'meldet CBS RebootPending' {
        Mock Test-Path { $Path -like '*Component Based Servicing\RebootPending' }
        Mock Get-ItemProperty { $null }
        (Get-PendingRebootReasons) -join ';' | Should Match 'Component Based Servicing'
    }
    It 'meldet nichts auf sauberem System' {
        Mock Test-Path { $false }; Mock Get-ItemProperty { $null }
        @(Get-PendingRebootReasons).Count | Should Be 0
    }
    It 'meldet Windows Update RebootRequired' {
        Mock Test-Path { $Path -like '*Auto Update\RebootRequired' }
        Mock Get-ItemProperty { $null }
        (Get-PendingRebootReasons) -join ';' | Should Match 'RebootRequired'
    }
    It 'meldet PendingFileRenameOperations' {
        Mock Test-Path { $false }
        Mock Get-ItemProperty {
            if ($Name -eq 'PendingFileRenameOperations') { [pscustomobject]@{ PendingFileRenameOperations = @('\??\C:\a', '') } } else { $null }
        }
        (Get-PendingRebootReasons) -join ';' | Should Match 'PendingFileRenameOperations'
    }
    It 'meldet abweichenden ComputerName' {
        Mock Test-Path { $false }
        Mock Get-ItemProperty {
            if ($Path -like '*ActiveComputerName') { [pscustomobject]@{ ComputerName = 'ALT' } }
            elseif ($Path -like '*ComputerName') { [pscustomobject]@{ ComputerName = 'NEU' } }
            else { $null }
        }
        (Get-PendingRebootReasons) -join ';' | Should Match 'ComputerName'
    }
}

Describe 'Test-PendingReboot' {
    It 'ist nur eine Warnung, nie kritisch' {
        Mock Get-PendingRebootReasons { @('Component Based Servicing\RebootPending') }
        $i = Test-PendingReboot
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Manuell nötig'
        $i.Message | Should Match 'Installationen laufen weiter'
    }
    It 'ist ok ohne Gruende' {
        Mock Get-PendingRebootReasons { @() }
        $i = Test-PendingReboot
        $i.Status | Should Be 'Erfolgreich'
        $i.Critical | Should Be $false
    }
}

Describe 'Get-RuntimePrograms' {
    It 'zieht Laufzeiten aus der Liste und aus needs' {
        $p = @([pscustomobject]@{Key='valve.steam';WingetId='Valve.Steam';Needs=@()},
               [pscustomobject]@{Key='microsoft.vcredist.2015+.x64';WingetId='Microsoft.VCRedist.2015+.x64';Needs=@()},
               [pscustomobject]@{Key='x';WingetId='X.Y';Needs=@('dotnet8','vcredist')})
        $r = @(Get-RuntimePrograms -Programs $p)
        ($r | ForEach-Object WingetId) -join ',' | Should Be 'Microsoft.VCRedist.2015+.x64,Microsoft.DotNet.DesktopRuntime.8'
    }
    It 'erkennt alle Laufzeit-Muster' {
        $ids = 'Microsoft.VCRedist.2013.x86','Microsoft.DotNet.Runtime.6','EclipseAdoptium.Temurin.21.JDK','Oracle.JavaRuntimeEnvironment','Microsoft.XNARedist','Microsoft.VSTOR','Microsoft.DirectX'
        $p = @($ids | ForEach-Object { [pscustomobject]@{Key=$_.ToLower();WingetId=$_;Needs=@()} })
        @(Get-RuntimePrograms -Programs $p).Count | Should Be 7
    }
    It 'liefert needs-Programme als vollstaendige Programmobjekte (dotnet9, java)' {
        $p = @([pscustomobject]@{Key='a';WingetId='A.B';Needs=@('dotnet9','java','unbekannt')})
        $r = @(Get-RuntimePrograms -Programs $p)
        ($r | ForEach-Object WingetId) -join ',' | Should Be 'Microsoft.DotNet.DesktopRuntime.9,EclipseAdoptium.Temurin.21.JRE'
        $r[0].Key | Should Be 'microsoft.dotnet.desktopruntime.9'
        $r[0].Name | Should Not BeNullOrEmpty
    }
    It 'liefert nichts ohne Laufzeiten' {
        $p = @([pscustomobject]@{Key='a';WingetId='A.B';Needs=@()})
        @(Get-RuntimePrograms -Programs $p).Count | Should Be 0
    }
    It 'verdoppelt nichts, wenn die Laufzeit schon in der Liste steht' {
        $p = @([pscustomobject]@{Key='microsoft.dotnet.desktopruntime.8';WingetId='Microsoft.DotNet.DesktopRuntime.8';Needs=@()},
               [pscustomobject]@{Key='a';WingetId='A.B';Needs=@('dotnet8')})
        @(Get-RuntimePrograms -Programs $p).Count | Should Be 1
    }
}

Describe 'Test-FreeSpace' {
    It 'kritisch unter CriticalGB' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 1GB } }
        (Test-FreeSpace -MinGB 10 -CriticalGB 3).Critical | Should Be $true
    }
    It 'Warnung zwischen CriticalGB und MinGB' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 5GB } }
        $i = Test-FreeSpace -MinGB 10 -CriticalGB 3
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Manuell nötig'
    }
    It 'ok ab MinGB' {
        Mock Get-PSDrive { [pscustomobject]@{ Free = 50GB } }
        $i = Test-FreeSpace -MinGB 10 -CriticalGB 3
        $i.Status | Should Be 'Erfolgreich'
        $i.Critical | Should Be $false
    }
}

Describe 'Get-SystemArchitecture' {
    $oldW = $env:PROCESSOR_ARCHITEW6432; $oldA = $env:PROCESSOR_ARCHITECTURE
    It 'bevorzugt PROCESSOR_ARCHITEW6432 (32-Bit-Prozess auf 64-Bit-Windows)' {
        try { $env:PROCESSOR_ARCHITEW6432 = 'AMD64'; $env:PROCESSOR_ARCHITECTURE = 'x86'; Get-SystemArchitecture | Should Be 'x64' }
        finally { $env:PROCESSOR_ARCHITEW6432 = $oldW; $env:PROCESSOR_ARCHITECTURE = $oldA }
    }
    It 'erkennt ARM64' {
        try { $env:PROCESSOR_ARCHITEW6432 = $null; $env:PROCESSOR_ARCHITECTURE = 'ARM64'; Get-SystemArchitecture | Should Be 'ARM64' }
        finally { $env:PROCESSOR_ARCHITEW6432 = $oldW; $env:PROCESSOR_ARCHITECTURE = $oldA }
    }
    It 'erkennt x86' {
        try { $env:PROCESSOR_ARCHITEW6432 = $null; $env:PROCESSOR_ARCHITECTURE = 'x86'; Get-SystemArchitecture | Should Be 'x86' }
        finally { $env:PROCESSOR_ARCHITEW6432 = $oldW; $env:PROCESSOR_ARCHITECTURE = $oldA }
    }
}

Describe 'Test-SystemRequirements' {
    It 'ok: aktuelle Version, x64, Admin' {
        Mock Get-OsBuild { 22631 }; Mock Get-SystemArchitecture { 'x64' }; Mock Test-IsAdmin { $true }
        $i = Test-SystemRequirements
        $i.Status | Should Be 'Erfolgreich'
        $i.Critical | Should Be $false
    }
    It 'kritisch ohne Administratorrechte' {
        Mock Get-OsBuild { 22631 }; Mock Get-SystemArchitecture { 'x64' }; Mock Test-IsAdmin { $false }
        $i = Test-SystemRequirements
        $i.Critical | Should Be $true
        $i.Status | Should Be 'Fehlgeschlagen'
    }
    It 'Build < 17763 ist nur Warnung: nur Choco/Direkt' {
        Mock Get-OsBuild { 17134 }; Mock Get-SystemArchitecture { 'x64' }; Mock Test-IsAdmin { $true }
        $i = Test-SystemRequirements
        $i.Critical | Should Be $false
        $i.Message | Should Match 'Choco/Direkt'
        $i.Status | Should Be 'Manuell nötig'
    }
    It 'x86 ist nur Warnung' {
        Mock Get-OsBuild { 22631 }; Mock Get-SystemArchitecture { 'x86' }; Mock Test-IsAdmin { $true }
        $i = Test-SystemRequirements
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Manuell nötig'
        $i.Message | Should Match 'x86'
    }
}

Describe 'Test-InternetConnection' {
    It 'ok, wenn die erste Adresse antwortet' {
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 200; Date = $null; Error = '' } }
        $i = Test-InternetConnection -TimeoutSec 3
        $i.Status | Should Be 'Erfolgreich'
        $i.Critical | Should Be $false
    }
    It 'faellt auf die zweite Adresse zurueck' {
        Mock Invoke-HttpProbe { if ($Url -like '*google*') { @{ Ok = $false; Error = 'x' } } else { @{ Ok = $true; StatusCode = 204 } } }
        (Test-InternetConnection -TimeoutSec 3).Status | Should Be 'Erfolgreich'
        Assert-MockCalled Invoke-HttpProbe -Exactly 2 -Scope It
    }
    It 'kurzer Aussetzer (WLAN noch nicht verbunden): spaeterer Durchgang zaehlt' {
        $global:PrereqTestCalls = 0
        Mock Wait-MainTick { $false }
        Mock Invoke-HttpProbe { $global:PrereqTestCalls++; @{ Ok = ($global:PrereqTestCalls -gt 4); StatusCode = 200; Date = $null; Error = '' } }
        (Test-InternetConnection -TimeoutSec 3).Status | Should Be 'Erfolgreich'
        $global:PrereqTestCalls | Should Be 5
        Remove-Variable PrereqTestCalls -Scope Global
    }
    It 'kritisch, wenn beides scheitert' {
        Mock Wait-MainTick { $false }
        Mock Invoke-HttpProbe { @{ Ok = $false; StatusCode = 0; Date = $null; Error = 'Timeout' } }
        $i = Test-InternetConnection -TimeoutSec 3
        $i.Critical | Should Be $true
        $i.Status | Should Be 'Fehlgeschlagen'
        $i.Message | Should Be 'Keine Internetverbindung – Netzwerkkabel/WLAN prüfen, dann erneut starten'
    }
    It 'reicht den Timeout an die Probe weiter' {
        Mock Invoke-HttpProbe { @{ Ok = $true } }
        [void](Test-InternetConnection -TimeoutSec 7)
        Assert-MockCalled Invoke-HttpProbe -ParameterFilter { $TimeoutSec -eq 7 } -Scope It
    }
}

Describe 'Invoke-PowerShellScript' {
    It 'Fehler aus dem Unterprozess: Exit 1, im Protokoll steht der Klartext' {
        $r = Invoke-PowerShellScript -Script "'vorher'; throw 'Kaputt <hier>'" -TimeoutSec 60
        $r.ExitCode | Should Be 1
        $text = Format-ToolOutput $r.Output
        $text | Should Match '^vorher \| Kaputt <hier>'
        $text | Should Not Match 'CLIXML|<Objs|_x000'
    }
}

Describe 'Invoke-HttpProbe' {
    function Start-SilentServer {
        # Server, der nie antwortet. Belegt gerade ein anderes Programm den Port, den nächsten versuchen.
        param([int]$Port = (20000 + (Get-Random -Maximum 20000)))
        for ($i = 0; ; $i++) {
            $url = 'http://localhost:{0}/' -f ($Port + $i)
            $l = New-Object System.Net.HttpListener
            $l.Prefixes.Add($url)
            try { $l.Start(); return @{ Listener = $l; Url = $url } } catch { $l.Close(); if ($i -ge 20) { throw } }
        }
    }
    It 'nicht aufloesbarer Host: Ok=false mit Fehlertext, kein Wurf' {
        $r = Invoke-HttpProbe -Url 'https://nonexistent.invalid/' -TimeoutSec 5
        $r.Ok | Should Be $false
        $r.Error | Should Not BeNullOrEmpty
    }
    It 'haengender Server: hartes Timeout' {
        $server = Start-SilentServer
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-HttpProbe -Url $server.Url -TimeoutSec 1
            $sw.Stop()
            $r.Ok | Should Be $false
            $r.Error | Should Be 'Timeout'
            ($sw.Elapsed.TotalSeconds -lt 5) | Should Be $true
        } finally { $server.Listener.Close() }
    }
    It 'haengender Server: die Anzeige laeuft weiter, Strg+C wirkt sofort' {
        $server = Start-SilentServer
        $script:ticks = 0
        $Script:MainTick = { $script:ticks++; $script:ticks -ge 3 }
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-HttpProbe -Url $server.Url -TimeoutSec 8
            $r.Ok | Should Be $false
            $r.Error | Should Be 'Abgebrochen'
            $script:ticks | Should Be 3
            ($sw.Elapsed.TotalSeconds -lt 4) | Should Be $true
        } finally { $Script:MainTick = $null; $server.Listener.Close() }
    }
}

Describe 'Strg+C waehrend der Internetpruefung' {
    Mock Invoke-HttpProbe { @{ Ok = $false; StatusCode = 0; Date = $null; Error = 'Abgebrochen'; TlsError = $false } }
    It 'hoert sofort auf und behauptet nicht, es gebe kein Internet' {
        $i = Test-InternetConnection
        $i.Message | Should Be 'Abgebrochen'
        $i.Critical | Should Be $false
        Assert-MockCalled Invoke-HttpProbe -Exactly 1 -Scope It
    }
}

Describe 'Enable-Tls12' {
    It 'setzt TLS 1.2 fuer diesen Prozess' {
        $old = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls
            Enable-Tls12
            ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) | Should Be ([int][Net.SecurityProtocolType]::Tls12)
        } finally { [Net.ServicePointManager]::SecurityProtocol = $old }
    }
}

Describe 'Sync-SystemTime' {
    Mock Set-SystemUtcTime { throw 'im Test wird die Uhr nie gestellt' }
    It 'ok bei kleiner Abweichung, ohne w32tm' {
        Mock Get-RemoteUtcTime { [DateTime]::UtcNow.AddSeconds(20) }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $i = Sync-SystemTime
        $i.Status | Should Be 'Erfolgreich'
        Assert-MockCalled Invoke-ProcessWithTimeout -Exactly 0 -Scope It
    }
    It 'DryRun: grosse Abweichung wird nur gemeldet' {
        Mock Get-RemoteUtcTime { [DateTime]::UtcNow.AddHours(2) }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        Mock Start-Service { throw 'darf nicht laufen' }
        $i = Sync-SystemTime -DryRun
        $i.Status | Should Be 'Geplant (DryRun)'
        $i.Message | Should Match 'würde'
        Assert-MockCalled Invoke-ProcessWithTimeout -Exactly 0 -Scope It
    }
    It 'synchronisiert bei grosser Abweichung und prueft erneut' {
        $global:PrereqTestCalls = 0
        Mock Get-RemoteUtcTime { $global:PrereqTestCalls++; if ($global:PrereqTestCalls -le 1) { [DateTime]::UtcNow.AddHours(2) } else { [DateTime]::UtcNow } }
        Mock Start-Service { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $i = Sync-SystemTime
        $i.Status | Should Be 'Erfolgreich'
        Assert-MockCalled Invoke-ProcessWithTimeout -ParameterFilter { $Arguments -like '*manualpeerlist:time.windows.com*' } -Scope It
        Assert-MockCalled Invoke-ProcessWithTimeout -ParameterFilter { $Arguments -like '*resync*' } -Scope It
        Remove-Variable PrereqTestCalls -Scope Global
    }
    It 'Warnung statt Abbruch, wenn die Zeit nicht pruefbar ist' {
        Mock Get-RemoteUtcTime { $null }
        $i = Sync-SystemTime
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Manuell nötig'
    }
    It 'stellt die Uhr selbst, wenn der Zeitdienst nichts bewirkt' {
        $global:PrereqTestSet = $null
        Mock Get-RemoteUtcTime { if ($global:PrereqTestSet) { [DateTime]::UtcNow } else { [DateTime]::UtcNow.AddDays(3) } }
        Mock Start-Service { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = 'no time data was available' } }
        Mock Set-SystemUtcTime { $global:PrereqTestSet = $UtcTime }
        $i = Sync-SystemTime
        $i.Status | Should Be 'Erfolgreich'
        [math]::Abs(($global:PrereqTestSet - [DateTime]::UtcNow.AddDays(3)).TotalSeconds) | Should BeLessThan 30
        Remove-Variable PrereqTestSet -Scope Global
    }
    It 'stellt die Uhr nie auf eine unglaubwuerdige Zeit (Server mit falscher Uhr)' {
        Mock Get-RemoteUtcTime { [DateTime]'2001-01-01' }
        Mock Start-Service { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $i = Sync-SystemTime
        $i.Status | Should Be 'Manuell nötig'
        Assert-MockCalled Set-SystemUtcTime -Exactly 0 -Scope It
    }
    It 'Warnung, wenn die Abweichung bleibt' {
        Mock Get-RemoteUtcTime { [DateTime]::UtcNow.AddHours(2) }
        Mock Start-Service { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $i = Sync-SystemTime
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Manuell nötig'
        Assert-MockCalled Set-SystemUtcTime -Exactly 1 -Scope It
    }
}

Describe 'Test-Helpers' {
    It 'ok, wenn alles da ist' {
        Mock Test-Path { $true }; Mock Get-Command { [pscustomobject]@{ Name = 'x' } }
        (Test-Helpers).Status | Should Be 'Erfolgreich'
    }
    It 'Warnung, wenn etwas fehlt' {
        Mock Test-Path { $false }; Mock Get-Command { $null }
        $i = Test-Helpers
        $i.Status | Should Be 'Manuell nötig'
        $i.Critical | Should Be $false
        $i.Message | Should Match 'schtasks'
    }
}

Describe 'Initialize-Winget -DryRun' {
    It 'installiert im DryRun nichts' {
        Mock Get-Command { $null }; Mock Add-AppxPackage { throw 'darf nicht laufen' }; Mock Install-Module { throw 'darf nicht laufen' }
        Mock Test-Path { $false }; Mock Get-AppxPackage { $null }
        $r = Initialize-Winget -DryRun
        $r.Path | Should BeNullOrEmpty
        $r.Item.Message | Should Match 'würde'
        $r.Item.Status | Should Be 'Geplant (DryRun)'
    }
    It 'startet im DryRun keinen Prozess und laedt nichts' {
        Mock Get-Command { $null }; Mock Test-Path { $false }; Mock Get-AppxPackage { $null }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Winget -DryRun
        Assert-MockCalled Invoke-ProcessWithTimeout -Exactly 0 -Scope It
    }
}

Describe 'Initialize-Winget mit vorhandenem winget (braucht Methods.ps1)' {
    It 'findet winget, nutzt den vollen Pfad und aendert im DryRun nichts' -Skip:(-not $script:HasMethods) {
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\fake\winget.exe' } }
        Mock Get-WingetVersion { [version]'1.30.320' }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Winget -DryRun
        $r.Path | Should Be 'C:\fake\winget.exe'
        $r.Version | Should Be ([version]'1.30.320')
        $r.Item.Status | Should Be 'Erfolgreich'
        $r.Item.Message | Should Match '1\.30'
    }
    It 'aktualisiert die Quellen (Timeout 120 s), wenn nicht DryRun' -Skip:(-not $script:HasMethods) {
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\fake\winget.exe' } }
        Mock Get-WingetVersion { [version]'1.30.320' }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $r = Initialize-Winget
        Assert-MockCalled Invoke-ProcessWithTimeout -ParameterFilter { $Arguments -eq 'source update --disable-interactivity' -and $TimeoutSec -eq 120 } -Scope It
        $r.Path | Should Be 'C:\fake\winget.exe'
    }
    It 'altes winget (< 1.8): DryRun meldet "würde aktualisieren", behaelt den Pfad' -Skip:(-not $script:HasMethods) {
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\fake\winget.exe' } }
        Mock Get-WingetVersion { [version]'1.7.0' }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Winget -DryRun
        $r.Path | Should Be 'C:\fake\winget.exe'
        $r.Item.Status | Should Be 'Geplant (DryRun)'
        $r.Item.Message | Should Match 'würde'
    }
}

Describe 'Initialize-Winget: Fix-Runde 1' {
    It 'Weg 1 mit Exit 0, aber kein winget gefunden: Weg 2 (Appx) laeuft' {
        Mock Find-WorkingWinget { $null }
        Mock Register-WingetPackage { $false }
        Mock Install-WingetViaModule { $true }
        Mock Install-WingetViaAppx { $true }
        Mock Add-WindowsAppsToPath { }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Winget
        Assert-MockCalled Install-WingetViaModule -Exactly 1 -Scope It
        Assert-MockCalled Install-WingetViaAppx -Exactly 1 -Scope It
        $r.Path | Should BeNullOrEmpty
        $r.Item.Status | Should Be 'Manuell nötig'
        $r.Item.Message | Should Match 'Choco/Direkt'
    }
    It 'Weg 1 liefert ein nutzbares winget: Weg 2 laeuft nicht' -Skip:(-not $script:HasMethods) {
        # vor der Einrichtung und nach dem Registrieren (Weg 0): nichts; nach Weg 1: gefunden
        $global:PrereqFindCalls = 0
        Mock Find-WorkingWinget { $global:PrereqFindCalls++; if ($global:PrereqFindCalls -le 2) { $null } else { @{ Path = 'C:\fake\winget.exe'; Version = [version]'1.30.320' } } }
        Mock Register-WingetPackage { $false }
        Mock Install-WingetViaModule { $true }
        Mock Install-WingetViaAppx { $true }
        Mock Add-WindowsAppsToPath { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $r = Initialize-Winget
        Assert-MockCalled Install-WingetViaModule -Exactly 1 -Scope It
        Assert-MockCalled Install-WingetViaAppx -Exactly 0 -Scope It
        $r.Path | Should Be 'C:\fake\winget.exe'
        Remove-Variable PrereqFindCalls -Scope Global
    }
    It 'App Installer vorhanden, aber fuer den Benutzer nicht registriert: Registrieren genuegt, nichts wird geladen' -Skip:(-not $script:HasMethods) {
        $global:PrereqRegistered = $false
        Mock Find-WorkingWinget { if ($global:PrereqRegistered) { @{ Path = 'C:\fake\winget.exe'; Version = [version]'1.30.320' } } else { $null } }
        Mock Register-WingetPackage { $global:PrereqRegistered = $true; $true }
        Mock Install-WingetViaModule { $true }
        Mock Install-WingetViaAppx { $true }
        Mock Add-WindowsAppsToPath { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $r = Initialize-Winget
        Assert-MockCalled Install-WingetViaModule -Exactly 0 -Scope It
        Assert-MockCalled Install-WingetViaAppx -Exactly 0 -Scope It
        $r.Path | Should Be 'C:\fake\winget.exe'
        $r.Item.Status | Should Be 'Erfolgreich'
        Remove-Variable PrereqRegistered -Scope Global
    }
    It 'wirft nie: unerwarteter Fehler wird zur Warnung' {
        Mock Find-WorkingWinget { throw 'boom' }
        $r = Initialize-Winget
        $r.Path | Should BeNullOrEmpty
        $r.Item.Status | Should Be 'Manuell nötig'
        $r.Item.Message | Should Match 'boom'
    }
    It 'altes winget bleibt nutzbar und bekommt trotzdem das Quellen-Update' -Skip:(-not $script:HasMethods) {
        Mock Find-WorkingWinget { @{ Path = 'C:\fake\winget.exe'; Version = [version]'1.7.0' } }
        Mock Install-WingetViaModule { $false }
        Mock Install-WingetViaAppx { $false }
        Mock Add-WindowsAppsToPath { }
        Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        $r = Initialize-Winget
        $r.Path | Should Be 'C:\fake\winget.exe'
        $r.Item.Status | Should Be 'Manuell nötig'
        Assert-MockCalled Invoke-ProcessWithTimeout -ParameterFilter { $Arguments -eq 'source update --disable-interactivity' } -Scope It
    }
}

Describe 'Initialize-Winget: liefert die Paketquelle wirklich Daten?' {
    # nachgebautes winget: merkt sich alle Aufrufe; 'show' antwortet, solange die Quelle defekt ist, mit 0x8A15000F
    $script:WgCalls = New-Object System.Collections.ArrayList
    $script:WgBroken = $false; $script:WgResetHelps = $true; $script:WgShowExit = 0
    BeforeEach { $script:WgCalls.Clear(); $script:WgBroken = $false; $script:WgResetHelps = $true; $script:WgShowExit = 0 }
    Mock Find-WorkingWinget { @{ Path = 'C:\fake\winget.exe'; Version = [version]'1.30.320' } }
    Mock Add-WindowsAppsToPath { }
    Mock Invoke-ProcessWithTimeout {
        [void]$script:WgCalls.Add($Arguments)
        if ($Arguments -like 'source reset*' -and $script:WgResetHelps) { $script:WgBroken = $false }
        if ($Arguments -like 'show *') { return @{ ExitCode = $(if ($script:WgBroken) { -1978335217 } else { $script:WgShowExit }); TimedOut = $false; Output = '' } }
        @{ ExitCode = 0; TimedOut = $false; Output = 'Cancelled' }   # 'source update' meldet auch bei defekter Quelle Exit 0
    }

    It 'Quelle ok: eine Abfrage, kein Zuruecksetzen' -Skip:(-not $script:HasMethods) {
        $r = Initialize-Winget
        $r.Item.Status | Should Be 'Erfolgreich'
        @($script:WgCalls | Where-Object { $_ -like 'show * --source winget *' }).Count | Should Be 1
        @($script:WgCalls | Where-Object { $_ -like 'source reset*' }).Count | Should Be 0
    }
    It '"kein Paket gefunden" heisst: die Quelle hat Daten' -Skip:(-not $script:HasMethods) {
        $script:WgShowExit = -1978335212
        (Initialize-Winget).Item.Status | Should Be 'Erfolgreich'
        @($script:WgCalls | Where-Object { $_ -like 'source reset*' }).Count | Should Be 0
    }
    It 'Quelle defekt, obwohl "source update" Exit 0 meldet: alle Quellen zuruecksetzen, neu laden, erneut pruefen' -Skip:(-not $script:HasMethods) {
        $script:WgBroken = $true
        $r = Initialize-Winget
        $r.Item.Status | Should Be 'Erfolgreich'
        # nie mit --name: danach fehlt die Quelle ganz (auf einem GitHub-Runner nachgestellt)
        @($script:WgCalls | Where-Object { $_ -eq 'source reset --force --disable-interactivity' }).Count | Should Be 1
        @($script:WgCalls | Where-Object { $_ -like 'source update*' }).Count | Should Be 2
        @($script:WgCalls | Where-Object { $_ -like 'show *' }).Count | Should Be 2
    }
    It 'Quelle bleibt defekt: Warnung mit Grund, winget wird je Programm trotzdem versucht' -Skip:(-not $script:HasMethods) {
        $script:WgBroken = $true; $script:WgResetHelps = $false
        $r = Initialize-Winget
        $r.Item.Status | Should Be 'Manuell nötig'
        $r.Item.Message | Should Match 'Paketquelle'
        $r.Item.Critical | Should Be $false
        $r.Path | Should Be 'C:\fake\winget.exe'
    }
    It 'DryRun: nur Hinweis, weder Update noch Zuruecksetzen' -Skip:(-not $script:HasMethods) {
        $script:WgBroken = $true
        [void](Initialize-Winget -DryRun)
        @($script:WgCalls | Where-Object { $_ -like 'source *' }).Count | Should Be 0
    }
}

Describe 'Register-WingetPackage' {
    It 'registriert den vorhandenen App Installer ueber den Familiennamen (offizieller Weg)' {
        Mock Invoke-PowerShellScript { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
        Register-WingetPackage | Should Be $true
        Assert-MockCalled Invoke-PowerShellScript -Exactly 1 -Scope It -ParameterFilter {
            $Script -like '*Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe*'
        }
    }
    It 'kein App Installer da (Fehler) oder Zeitueberschreitung -> $false' {
        Mock Invoke-PowerShellScript { @{ ExitCode = 1; TimedOut = $false; Output = 'nicht gefunden' } }
        Register-WingetPackage | Should Be $false
        Mock Invoke-PowerShellScript { @{ ExitCode = -1; TimedOut = $true; Output = '' } }
        Register-WingetPackage | Should Be $false
    }
}

Describe 'Install-WingetViaAppx (Weg 2: App Installer samt Abhaengigkeiten aus der winget-Veroeffentlichung)' {
    # nachgebaute Abhaengigkeiten-ZIP: je Architektur ein Ordner, wie in DesktopAppInstaller_Dependencies.zip
    function New-FakeDependencyZip([string]$Destination) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $src = Join-Path $TestDrive ('dep-' + [guid]::NewGuid().ToString('N'))
        foreach ($a in 'x64', 'x86', 'arm64') {
            New-Item -ItemType Directory -Path (Join-Path $src $a) -Force | Out-Null
            foreach ($n in 'Microsoft.VCLibs.140.00', 'Microsoft.VCLibs.140.00.UWPDesktop', 'Microsoft.WindowsAppRuntime.1.8') {
                Set-Content -LiteralPath (Join-Path $src "$a\${n}_1.0_$a.appx") -Value 'x'
            }
        }
        if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
        [IO.Compression.ZipFile]::CreateFromDirectory($src, $Destination)
    }
    $script:Urls = New-Object System.Collections.ArrayList
    $script:Timeouts = New-Object System.Collections.ArrayList
    $script:AppxScripts = New-Object System.Collections.ArrayList
    BeforeEach { $script:Urls.Clear(); $script:Timeouts.Clear(); $script:AppxScripts.Clear(); $script:FailUrl = '' }
    Mock Get-SystemArchitecture { 'x64' }
    Mock Get-WingetLicenseUrl { 'https://github.com/microsoft/winget-cli/releases/download/v1.30.320/abc_License1.xml' }
    Mock Invoke-FileDownload {
        [void]$script:Urls.Add($Url); [void]$script:Timeouts.Add($TimeoutSec)
        if ($script:FailUrl -and $Url -like $script:FailUrl) { return @{ Ok = $false; Reason = 'offline' } }
        if ($Url -like '*.zip') { New-FakeDependencyZip $Destination } else { Set-Content -LiteralPath $Destination -Value 'x' }
        @{ Ok = $true; Reason = '' }
    }
    Mock Invoke-PowerShellScript { [void]$script:AppxScripts.Add($Script); @{ ExitCode = 0; TimedOut = $false; Output = '' } }

    It 'laedt App Installer und Abhaengigkeiten derselben Veroeffentlichung, kein UI.Xaml' {
        Install-WingetViaAppx | Should Be $true
        ($script:Urls -like '*github.com/microsoft/winget-cli/releases/latest/download/DesktopAppInstaller_Dependencies.zip').Count | Should Be 1
        ($script:Urls -like '*github.com/microsoft/winget-cli/releases/latest/download/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle').Count | Should Be 1
        ($script:Urls -like '*UI.Xaml*').Count | Should Be 0
    }
    It 'laesst grossen Downloads genug Zeit (zusammen ueber 300 MB)' {
        [void](Install-WingetViaAppx)
        @($script:Timeouts | Where-Object { $_ -lt 1800 }).Count | Should Be 1   # nur die kleine Lizenzdatei
    }
    It 'installiert mit allen Abhaengigkeiten der eigenen Architektur und der Lizenz' {
        [void](Install-WingetViaAppx)
        $s = $script:AppxScripts -join "`n"
        $s | Should Match 'Add-AppxPackage'
        $s | Should Match 'Add-AppxProvisionedPackage'
        foreach ($n in 'Microsoft.VCLibs.140.00_1.0_x64.appx', 'Microsoft.VCLibs.140.00.UWPDesktop_1.0_x64.appx', 'Microsoft.WindowsAppRuntime.1.8_1.0_x64.appx', 'License1.xml') {
            $s | Should Match ([regex]::Escape($n))
        }
        $s | Should Not Match '_arm64\.appx'
        $s | Should Not Match '_x86\.appx'
    }
    It 'das erzeugte Skript ist gueltiges PowerShell (auch ohne Lizenz und Abhaengigkeiten)' {
        [void](Install-WingetViaAppx)
        $script:FailUrl = '*Dependencies.zip'
        Mock Get-WingetLicenseUrl { $null }
        Install-WingetViaAppx | Should Be $true
        $script:AppxScripts.Count | Should Be 2
        foreach ($s in $script:AppxScripts) {
            $errs = $null; [void][Management.Automation.PSParser]::Tokenize($s, [ref]$errs)
            @($errs).Count | Should Be 0
        }
    }
    It 'App Installer nicht ladbar -> $false, nichts wird installiert' {
        $script:FailUrl = '*.msixbundle'
        Install-WingetViaAppx | Should Be $false
        $script:AppxScripts.Count | Should Be 0
    }
    It 'Installation scheitert -> $false; der Temp-Ordner wird aufgeraeumt' {
        Mock Invoke-PowerShellScript { @{ ExitCode = 1; TimedOut = $false; Output = '0x80073CF3' } }
        $before = @(Get-ChildItem -LiteralPath (Join-Path $env:TEMP 'ReinstallScript') -Filter 'prereq-*' -Directory -ErrorAction SilentlyContinue).Count
        Install-WingetViaAppx | Should Be $false
        @(Get-ChildItem -LiteralPath (Join-Path $env:TEMP 'ReinstallScript') -Filter 'prereq-*' -Directory -ErrorAction SilentlyContinue).Count | Should Be $before
    }
}

Describe 'Get-WingetLicenseUrl' {
    It 'findet die Lizenzdatei in der neuesten Veroeffentlichung' {
        Mock Get-WebText { '{"assets":[{"name":"x.txt","browser_download_url":"https://github.com/a"},{"name":"0a1b_License1.xml","browser_download_url":"https://github.com/microsoft/winget-cli/releases/download/v1/0a1b_License1.xml"}]}' }
        Get-WingetLicenseUrl | Should Be 'https://github.com/microsoft/winget-cli/releases/download/v1/0a1b_License1.xml'
    }
    It 'offline oder unerwartete Antwort -> $null, wirft nie' {
        Mock Get-WebText { throw 'offline' }
        Get-WingetLicenseUrl | Should BeNullOrEmpty
        Mock Get-WebText { '<html>' }
        Get-WingetLicenseUrl | Should BeNullOrEmpty
    }
}

Describe 'Find-WorkingWinget' {
    It 'wirft nie, auch wenn alle Quellen Ausnahmen werfen' {
        Mock Get-Command { throw 'boom' }; Mock Test-Path { throw 'boom' }; Mock Get-AppxPackage { throw 'boom' }
        { Find-WorkingWinget } | Should Not Throw
        Find-WorkingWinget | Should BeNullOrEmpty
    }
    It 'findet nur bereitgestelltes winget ueber Get-AppxPackage -AllUsers' -Skip:(-not $script:HasMethods) {
        Mock Get-Command { $null }
        Mock Test-Path { $true }
        Mock Get-AppxPackage { [pscustomobject]@{ InstallLocation = 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.30'; Version = [version]'1.30' } } -ParameterFilter { $AllUsers }
        Mock Get-AppxPackage { $null }
        Mock Get-WingetVersion { if ($WingetPath -like '*Microsoft.DesktopAppInstaller_1.30*') { [version]'1.30.320' } else { $null } }
        $r = Find-WorkingWinget
        $r.Path | Should Be 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.30\winget.exe'
        Assert-MockCalled Get-AppxPackage -ParameterFilter { $AllUsers } -Scope It
    }
    It 'ueberspringt einen Kandidaten, dessen Pruefung wirft' -Skip:(-not $script:HasMethods) {
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\kaputt\winget.exe' } }
        Mock Test-Path { $true }
        Mock Get-AppxPackage { $null }
        Mock Get-WingetVersion { if ($WingetPath -like 'C:\kaputt*') { throw 'boom' } else { [version]'1.30.320' } }
        $r = Find-WorkingWinget
        $r.Version | Should Be ([version]'1.30.320')
        $r.Path | Should Not Be 'C:\kaputt\winget.exe'
    }
}

Describe 'Zeit/TLS-Robustheit (falsche Uhr auf frischem PC)' {
    It 'TLS-Vertrauensfehler gilt als erreichbar: Internet-Item nicht kritisch' {
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 0; Date = $null; Error = 'TLS-Zertifikat nicht vertrauenswürdig'; TlsError = $true } }
        $i = Test-InternetConnection -TimeoutSec 3
        $i.Critical | Should Be $false
        $i.Status | Should Be 'Erfolgreich'
        $i.Message | Should Match 'TLS'
    }
    It 'Get-RemoteUtcTime: HTTP-Fallback ohne Weiterleitung, wenn HTTPS scheitert' {
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 0; Date = $null; Error = 'TLS'; TlsError = $true } } -ParameterFilter { $Url -like 'https://*' }
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 301; Date = 'Sun, 20 Dec 2026 10:00:00 GMT'; Error = ''; TlsError = $false } } -ParameterFilter { $Url -like 'http://*' }
        $t = Get-RemoteUtcTime -TimeoutSec 3
        $t | Should Be ([DateTime]::new(2026, 12, 20, 10, 0, 0, [DateTimeKind]::Utc))
        Assert-MockCalled Invoke-HttpProbe -ParameterFilter { $Url -like 'http://*' -and $NoRedirect } -Scope It
    }
    It 'Get-RemoteUtcTime: kein HTTP-Aufruf, wenn HTTPS klappt' {
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 200; Date = 'Sun, 20 Dec 2026 10:00:00 GMT'; Error = ''; TlsError = $false } } -ParameterFilter { $Url -like 'https://*' }
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 301; Date = 'Sun, 20 Dec 2026 10:00:00 GMT'; Error = ''; TlsError = $false } } -ParameterFilter { $Url -like 'http://*' }
        [void](Get-RemoteUtcTime -TimeoutSec 3)
        Assert-MockCalled Invoke-HttpProbe -Exactly 1 -Scope It
    }
    It 'Get-RemoteUtcTime: $null, wenn beides scheitert' {
        Mock Invoke-HttpProbe { @{ Ok = $false; StatusCode = 0; Date = $null; Error = 'x'; TlsError = $false } } -ParameterFilter { $Url -like 'https://*' }
        Mock Invoke-HttpProbe { @{ Ok = $false; StatusCode = 0; Date = $null; Error = 'x'; TlsError = $false } } -ParameterFilter { $Url -like 'http://*' }
        Get-RemoteUtcTime -TimeoutSec 3 | Should BeNullOrEmpty
    }
    It 'Sync-SystemTime erkennt falsche Uhr trotz TLS-Fehler ueber den HTTP-Fallback (DryRun)' {
        $future = [DateTime]::UtcNow.AddDays(30).ToString('r', [Globalization.CultureInfo]::InvariantCulture)
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 0; Date = $null; Error = 'TLS'; TlsError = $true } } -ParameterFilter { $Url -like 'https://*' }
        Mock Invoke-HttpProbe { @{ Ok = $true; StatusCode = 301; Date = $future; Error = ''; TlsError = $false } } -ParameterFilter { $Url -like 'http://*' }
        $i = Sync-SystemTime -DryRun
        $i.Status | Should Be 'Geplant (DryRun)'
        $i.Message | Should Match 'würde'
    }
}

Describe 'Initialize-Choco' {
    It 'DryRun ohne Chocolatey: nur "würde installieren"' {
        Mock Test-Path { $false }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Choco -DryRun
        $r.Path | Should BeNullOrEmpty
        $r.Item.Message | Should Match 'würde'
        $r.Item.Status | Should Be 'Geplant (DryRun)'
        Assert-MockCalled Invoke-ProcessWithTimeout -Exactly 0 -Scope It
    }
    It 'vorhandenes Chocolatey wird nur zurueckgegeben' {
        Mock Test-Path { $true }
        Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
        $r = Initialize-Choco
        $r.Path | Should Match 'chocolatey\\bin\\choco\.exe$'
        $r.Item.Status | Should Be 'Erfolgreich'
    }
}
