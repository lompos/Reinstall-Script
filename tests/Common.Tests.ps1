. "$PSScriptRoot\..\lib\Common.ps1"

Describe 'Status-Konstanten' {
  It 'enthaelt die exakten Statustexte' {
    ($Script:StatusTerminal -join '|') | Should Be 'Erfolgreich|Bereits installiert|Fehlgeschlagen|Manuell nötig|Geplant (DryRun)'
    ($Script:StatusActive -join '|') | Should Be 'Prüfe|Lädt herunter|Installiert gerade'
  }
}

Describe 'Initialize-Log / Write-Log' {
  $oldLog = $env:REINSTALL_LOG
  It 'legt Ordner und Datei an, setzt REINSTALL_LOG und schreibt Zeilen' {
    $dir = Join-Path $TestDrive 'logs'
    $path = Initialize-Log -Directory $dir
    Test-Path -LiteralPath $path | Should Be $true
    $path | Should Match 'Install_\d{8}_\d{6}\.log$'
    $env:REINSTALL_LOG | Should Be $path
    Write-Log -Message 'Hallo Welt äöü'
    Write-Log -Message 'Achtung' -Level Warn
    Write-Log -Message 'Kaputt' -Level Error
    $c = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $c | Should Match 'INFO\s*\] Hallo Welt äöü'
    $c | Should Match 'WARN\s*\] Achtung'
    $c | Should Match 'ERROR\s*\] Kaputt'
    $c | Should Match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}'
  }
  It 'schreibt nichts und wirft nicht, wenn kein Log initialisiert ist' {
    $env:REINSTALL_LOG = $null
    { Write-Log -Message 'ins Leere' } | Should Not Throw
  }
  It 'ist thread-sicher: parallele Runspaces verlieren keine Zeilen' {
    $path = Initialize-Log -Directory (Join-Path $TestDrive 'logs2')
    $common = (Resolve-Path "$PSScriptRoot\..\lib\Common.ps1").Path
    $pool = [runspacefactory]::CreateRunspacePool(1, 4)
    $pool.Open()
    $jobs = foreach ($t in 1..4) {
      $ps = [powershell]::Create()
      $ps.RunspacePool = $pool
      [void]$ps.AddScript({ param($common, $t) . $common; foreach ($n in 1..25) { Write-Log -Message (("T{0} Zeile {1} " -f $t, $n) + ('x' * 200)) } }).AddArgument($common).AddArgument($t)
      @{ Ps = $ps; Handle = $ps.BeginInvoke() }
    }
    foreach ($j in $jobs) { $j.Ps.EndInvoke($j.Handle); $j.Ps.Dispose() }
    $pool.Close()
    $lines = @(Get-Content -LiteralPath $path -Encoding UTF8)
    $lines.Count | Should Be 101   # 100 Testzeilen + Startzeile von Initialize-Log
    @($lines | Where-Object { $_ -match '\[INFO\s*\] T\d Zeile \d+ x{200}$' }).Count | Should Be 100
  }
  $env:REINSTALL_LOG = $oldLog
}

Describe 'Format-ToolOutput (Programmausgabe fürs Log)' {
  It 'macht eine Zeile daraus, ohne Leerzeilen und ohne das Fortschritts-Gemale von winget' {
    $out = "Updating source: winget...`r`n`r`n   - `r`n   \\ `r`n   | `r`n   / `r`n  $([char]0x2588)$([char]0x2588)$([char]0x2592)  60%`r`nDone`r`n"
    Format-ToolOutput -Text $out | Should Be 'Updating source: winget... | Done'
  }
  It 'holt aus der Fehlerausgabe eines PowerShell-Unterprozesses (CLIXML) den Klartext' {
    $out = "vorher`r`n#< CLIXML`r`n" + '<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04"><Obj S="progress" RefId="0"><I64 N="SourceId">1</I64></Obj><S S="Error">Add-AppxPackage : Fehler 0x80073CF1, &lt;Paket&gt; fehlt._x000D__x000A_</S><S S="Error">+ ~~~~_x000D__x000A_</S><S S="Error">Zeile 2_x000D__x000A_</S></Objs>'
    Format-ToolOutput -Text $out | Should Be 'vorher | Add-AppxPackage : Fehler 0x80073CF1, <Paket> fehlt. | Zeile 2'
  }
  It 'kommt mit leerer Ausgabe zurecht' {
    Format-ToolOutput -Text $null | Should Be ''
    Format-ToolOutput -Text "  `r`n" | Should Be ''
  }
}

Describe 'Invoke-ProcessWithTimeout' {
  It 'liefert Exit-Code und Ausgabe' {
    $r = Invoke-ProcessWithTimeout -FilePath 'powershell.exe' -Arguments '-NoProfile -Command "Write-Output hallo; exit 3"' -TimeoutSec 30
    $r.ExitCode | Should Be 3
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'hallo'
  }
  It 'liefert Exit-Code 0 bei Erfolg' {
    (Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c exit 0' -TimeoutSec 30).ExitCode | Should Be 0
  }
  It 'ruft OnOutputLine pro Zeile auf (auch stderr)' {
    $script:seen = New-Object System.Collections.ArrayList
    $r = Invoke-ProcessWithTimeout -FilePath 'powershell.exe' -Arguments '-NoProfile -Command "Write-Output eins; [Console]::Error.WriteLine(''zwei''); Write-Output drei"' -TimeoutSec 30 -OnOutputLine { param($l) [void]$script:seen.Add($l) }
    $r.ExitCode | Should Be 0
    ($script:seen -contains 'eins') | Should Be $true
    ($script:seen -contains 'zwei') | Should Be $true
    ($script:seen -contains 'drei') | Should Be $true
  }
  It 'bricht bei Timeout ab und meldet TimedOut' {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ProcessWithTimeout -FilePath 'powershell.exe' -Arguments '-NoProfile -Command "Start-Sleep -Seconds 60"' -TimeoutSec 2
    $sw.Stop()
    $r.TimedOut | Should Be $true
    $r.ExitCode | Should Not Be 0
    ($sw.Elapsed.TotalSeconds -lt 20) | Should Be $true
  }
  It 'beendet bei Timeout den ganzen Prozessbaum' {
    # Kindprozess mit eindeutiger Kommandozeile starten; nach dem Timeout darf er nicht mehr laufen
    $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c ping -n 47 127.0.0.1 >nul' -TimeoutSec 2
    $r.TimedOut | Should Be $true
    Start-Sleep -Milliseconds 500
    @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -match '-n 47 ' }).Count | Should Be 0
  }
  It 'verliert die letzte Zeile nicht, wenn der Prozess >1 s still war und dann Fehlertext schreibt und endet' {
    $r = Invoke-ProcessWithTimeout -FilePath 'powershell.exe' -Arguments '-NoProfile -Command "Start-Sleep -Seconds 2; [Console]::Error.WriteLine(''LETZTE-FEHLERZEILE''); exit 5"' -TimeoutSec 30
    $r.ExitCode | Should Be 5
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'LETZTE-FEHLERZEILE'
  }
  It 'haengt nicht, wenn ein Enkelprozess nach Prozessende die Pipe offen haelt und weiterschreibt' {
    # cmd endet sofort; das per 'start /b' gestartete powershell erbt die Pipes und schreibt noch ~15 s
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c start /b powershell.exe -NoProfile -Command "1..15 | ForEach-Object { Write-Output tick; Start-Sleep -Seconds 1 }"' -TimeoutSec 60
    $sw.Stop()
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Be 0
    ($sw.Elapsed.TotalSeconds -lt 12) | Should Be $true
  }
  It 'verliert auf einem PC mit 2 Kernen keine Ausgabe, wenn nebenher mehrere Programme laufen' {
    # Eigener Prozess auf 2 Kernen: .NET legt beim Start fest, wie viele Threads sofort bereitstehen (so viele wie Kerne).
    # Jedes laufende Programm belegt zwei davon mit Lesen.
    $inner = Join-Path $TestDrive 'zwei-kerne.ps1'
    $code = @'
. 'COMMON'
$busy = foreach ($i in 1..6) {
  $psi = New-Object Diagnostics.ProcessStartInfo 'ping.exe', '-n 44 127.0.0.1'
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $p = [Diagnostics.Process]::Start($psi)
  @{ Process = $p; Readers = @($p.StandardOutput.ReadToEndAsync(), $p.StandardError.ReadToEndAsync()) }
}
$r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c echo eins& echo zwei' -TimeoutSec 30
foreach ($b in $busy) { $b.Process.Kill() }
[Console]::Out.WriteLine(('Exit={0} Ausgabe={1}' -f $r.ExitCode, ($r.Output.Trim() -replace '\s+', ',')))
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
    $common = (Resolve-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'lib\Common.ps1')).Path
    Set-Content -LiteralPath $inner -Value $code.Replace('COMMON', $common) -Encoding UTF8
    $out = & cmd.exe /c ('start "" /b /wait /affinity 3 powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $inner)
    ($out -join ' ') | Should Match 'Exit=0 Ausgabe=eins,zwei'
  }
  Context 'der ganze PC steht kurz still (überlastet)' {
    $ready = Join-Path $TestDrive 'bereit.txt'; $go = Join-Path $TestDrive 'weiter.txt'
    Mock Start-Sleep {
      $script:sleeps++
      if ($script:sleeps -eq 1) {   # warten, bis der Enkelprozess laeuft (das Programm selbst ist dann schon beendet)
        for ($i = 0; $i -lt 400 -and -not (Test-Path -LiteralPath $ready); $i++) { [Threading.Thread]::Sleep(50) }
      } elseif ($script:sleeps -eq 2) {   # Stillstand: laenger als die Ruhezeit, erst danach kommt der Rest der Ausgabe an
        [Threading.Thread]::Sleep(1500)
        [IO.File]::WriteAllText($go, 'x')
      } else { [Threading.Thread]::Sleep(25) }
    }
    It 'die Zeit zählt nicht als Ruhe: der Rest der Ausgabe wird noch gelesen' {
      $child = Join-Path $TestDrive 'enkel.ps1'
      Set-Content -LiteralPath $child -Encoding UTF8 -Value ("[IO.File]::WriteAllText('{0}', 'x'); while (-not (Test-Path -LiteralPath '{1}')) {{ [Threading.Thread]::Sleep(20) }}; [Console]::Out.WriteLine('REST')" -f $ready, $go)
      $script:sleeps = 0
      $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments ('/c start /b powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $child) -TimeoutSec 60
      $r.ExitCode | Should Be 0
      $r.Output | Should Match 'REST'
    }
  }
  It 'OnTick mit $true ("es geht voran"): die Frist beginnt von vorn' {
    $script:n = 0
    $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c ping -n 6 127.0.0.1 >nul & exit 4' -TimeoutSec 2 -OnTick { $script:n++; $true }
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Be 4
    ($script:n -ge 3) | Should Be $true
  }
  It 'OnTick ohne Fortschritt: die Frist gilt' {
    (Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c ping -n 46 127.0.0.1 >nul' -TimeoutSec 2 -OnTick { $false }).TimedOut | Should Be $true
  }
  It 'wirft nicht bei nicht vorhandener Datei, sondern meldet Fehler' {
    $r = Invoke-ProcessWithTimeout -FilePath 'C:\gibt\es\nicht.exe' -Arguments '' -TimeoutSec 5
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Not Be 0
  }
}

Describe 'Invoke-MainTick (Lebenszeichen und Strg+C während langer Schritte im Hauptthread)' {
  AfterEach { $Script:MainTick = $null }
  It 'nichts gesetzt: $false' { Invoke-MainTick | Should Be $false }
  It 'Wait-MainTick: Pause mit laufender Anzeige, Strg+C beendet sie' {
    $script:n = 0
    $Script:MainTick = { $script:n++; $false }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Wait-MainTick -Seconds 1 | Should Be $false
    ($sw.Elapsed.TotalSeconds -ge 1 -and $sw.Elapsed.TotalSeconds -lt 3) | Should Be $true
    $script:n | Should BeGreaterThan 2
    $Script:MainTick = { $true }
    Start-Sleep -Milliseconds 250
    $sw.Restart()
    Wait-MainTick -Seconds 5 | Should Be $true
    ($sw.Elapsed.TotalSeconds -lt 2) | Should Be $true
  }
  It 'läuft während eines Prozesses, höchstens alle 200 ms' {
    $script:n = 0
    $Script:MainTick = { $script:n++; $false }
    $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c ping -n 3 127.0.0.1 >nul' -TimeoutSec 30
    $r.ExitCode | Should Be 0
    ($script:n -ge 3 -and $script:n -le 15) | Should Be $true
  }
  It 'liefert der Rückruf $true (Abbruch), endet der Prozess samt Kindern sofort' {
    $Script:MainTick = { $true }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments '/c ping -n 48 127.0.0.1 >nul' -TimeoutSec 60
    ($sw.Elapsed.TotalSeconds -lt 10) | Should Be $true
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Not Be 0
    Start-Sleep -Milliseconds 500
    @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -match '-n 48 ' }).Count | Should Be 0
  }
  It 'ein Fehler im Rückruf stört nicht' {
    $Script:MainTick = { throw 'Anzeige kaputt' }
    Invoke-MainTick | Should Be $false
  }
}

Describe 'Get-InteractiveUserName' {
  It 'nimmt den am PC angemeldeten Benutzer' {
    Mock Get-CimInstance { [pscustomobject]@{ UserName = 'PC\anna' } }
    Get-InteractiveUserName | Should Be 'PC\anna'
  }
  It 'kennt Windows ihn nicht (z. B. per Fernzugriff), der eigene Benutzer' {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    Mock Get-CimInstance { [pscustomobject]@{ UserName = $null } }
    Get-InteractiveUserName | Should Be $me
    Mock Get-CimInstance { throw 'WMI kaputt' }
    Get-InteractiveUserName | Should Be $me
  }
}

Describe 'Invoke-AsLimitedUser: Priorität der geplanten Aufgabe' {
  Mock Register-ScheduledTask { $script:TaskSettings = $Settings; throw 'Test: nichts eintragen' }
  It 'normal: mit der Vorgabe von Windows (niedrig) dauert es auf ausgelasteten PCs dreimal so lange' {
    (Invoke-AsLimitedUser -FilePath 'C:\gibt es nicht.exe').Error | Should Be 'Test: nichts eintragen'
    $script:TaskSettings.Priority | Should Be 5
  }
}

Describe 'Invoke-AsLimitedUser: Zeitlimit und Abbruch' {
  # Attrappe der Aufgabenplanung: startet den Wrapper direkt und beendet beim Stoppen nur ihn, nicht seine Kinder (so Windows 11 bei winget)
  $script:TaskProc = $null; $script:TaskAction = $null
  Mock Register-ScheduledTask { $script:TaskAction = @($Action)[0] }
  Mock Start-ScheduledTask { $script:TaskProc = Start-Process $script:TaskAction.Execute -ArgumentList $script:TaskAction.Arguments -WindowStyle Hidden -PassThru }
  Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = $TaskName; State = $(if ($script:TaskProc.HasExited) { 'Ready' } else { 'Running' }) } }
  Mock Stop-ScheduledTask { if (-not $script:TaskProc.HasExited) { $script:TaskProc.Kill(); $script:TaskProc.WaitForExit() } }
  Mock Unregister-ScheduledTask { }
  function Get-Marked { param($Marker) @(Get-CimInstance Win32_Process -Filter "Name='waitfor.exe'" | Where-Object { $_.CommandLine -like "*$Marker*" }) }

  It 'Zeitlimit: beendet auch winget und den Installer, nicht nur den Wrapper' {
    $marker = 'LimitedTimeout' + $PID
    $r = Invoke-AsLimitedUser -FilePath 'cmd.exe' -Arguments "/c waitfor.exe /T 60 $marker" -TimeoutSec 4
    $r.TimedOut | Should Be $true
    @(Get-Marked $marker).Count | Should Be 0   # sonst blockiert das übrige winget jede weitere winget-Installation
  }
  It 'Abbruch (Strg+C): ebenso' {
    $marker = 'LimitedCancel' + $PID
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($Lib, $Marker)
        . $Lib
        function Register-ScheduledTask { param($TaskName, $Action, $Principal, $Settings, [switch]$Force) $script:A = @($Action)[0] }
        function Start-ScheduledTask { param($TaskName) $script:P = Start-Process $script:A.Execute -ArgumentList $script:A.Arguments -WindowStyle Hidden -PassThru }
        function Get-ScheduledTask { param($TaskName) [pscustomobject]@{ TaskName = $TaskName; State = 'Running' } }
        function Stop-ScheduledTask { param($TaskName) if (-not $script:P.HasExited) { $script:P.Kill(); $script:P.WaitForExit() } }
        function Unregister-ScheduledTask { param($TaskName, $Confirm) }
        Invoke-AsLimitedUser -FilePath 'cmd.exe' -Arguments "/c waitfor.exe /T 60 $Marker" -TimeoutSec 50
      }).AddArgument((Resolve-Path "$PSScriptRoot\..\lib\Common.ps1").Path).AddArgument($marker)
    try {
      [void]$ps.BeginInvoke()
      $sw = [Diagnostics.Stopwatch]::StartNew()
      while (@(Get-Marked $marker).Count -eq 0 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 300 }
      @(Get-Marked $marker).Count | Should Be 1
      $ps.Stop()
      @(Get-Marked $marker).Count | Should Be 0
    } finally { $ps.Dispose(); Get-Marked $marker | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
  }
}

Describe 'New-LimitedUserWrapperScript (Invoke-AsLimitedUser, nur Skriptbau)' {
  It 'erzeugt syntaktisch gueltigen Code, auch bei Apostrophen in Pfaden' {
    $s = New-LimitedUserWrapperScript -FilePath "C:\Temp\O'Brien\setup.exe" -Arguments "/S /D='C:\a b'" -ExitCodeFile "C:\Temp\x'y\exit.txt"
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($s, [ref]$null, [ref]$errors)
    @($errors).Count | Should Be 0
    $s | Should Match "O''Brien"
    $s | Should Match 'exit\.txt'
  }
  It 'fuehrt den Wrapper mit einem harmlosen Programm aus und schreibt den Exit-Code' {
    $f = Join-Path $TestDrive 'code.txt'
    $s = New-LimitedUserWrapperScript -FilePath 'cmd.exe' -Arguments '/c exit 7' -ExitCodeFile $f
    $w = Join-Path $TestDrive 'wrap.ps1'
    [IO.File]::WriteAllText($w, $s, (New-Object Text.UTF8Encoding $true))
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $w
    (Get-Content -LiteralPath $f -Raw).Trim() | Should Be '7'
  }
  It 'winget bekommt kein eigenes Fenster (ein Klick hinein hielte es an), Installer starten wie bisher' {
    $dir = Join-Path $TestDrive 'fenster'; New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # Das "winget" schreibt auf, welche Prozesse an seiner Konsole hängen: Ohne eigenes Fenster ist der Wrapper dabei
    [IO.File]::WriteAllText((Join-Path $dir 'konsole.ps1'), @'
param($Out)
$k = Add-Type -PassThru -Name K -Namespace T -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetConsoleProcessList(uint[] list, uint count);'
$l = New-Object 'uint32[]' 50; $n = $k::GetConsoleProcessList($l, 50)
[IO.File]::WriteAllText($Out, (@($l[0..($n - 1)]) -join ','))
'@)
    foreach ($name in 'winget.exe', 'setup.exe') {
      $exe = Join-Path $dir $name; Copy-Item -LiteralPath "$env:windir\System32\cmd.exe" -Destination $exe
      $out = Join-Path $dir ($name + '.txt'); $code = Join-Path $dir ($name + '.code')
      $w = Join-Path $dir ($name + '.ps1')
      $s = New-LimitedUserWrapperScript -FilePath $exe -Arguments ('/c powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}\konsole.ps1" "{1}"' -f $dir, $out) -ExitCodeFile $code
      [IO.File]::WriteAllText($w, $s, (New-Object Text.UTF8Encoding $true))
      $p = Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $w) -WindowStyle Hidden -PassThru
      $p.WaitForExit(60000) | Should Be $true
      [IO.File]::ReadAllText($code) | Should Be '0'
      (@([IO.File]::ReadAllText($out) -split ',') -contains [string]$p.Id) | Should Be ($name -eq 'winget.exe')
    }
  }
  It 'wartet nur auf den Installer, nicht auf das Programm, das er am Ende startet (Discord, Riot Client)' {
    $f = Join-Path $TestDrive 'code2.txt'
    $s = New-LimitedUserWrapperScript -FilePath 'cmd.exe' -Arguments ('/c start "" /b waitfor.exe /T 15 ReinstallTest{0} & exit 5' -f $PID) -ExitCodeFile $f
    $w = Join-Path $TestDrive 'wrap2.ps1'
    [IO.File]::WriteAllText($w, $s, (New-Object Text.UTF8Encoding $true))
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $w) -WindowStyle Hidden -PassThru
    while (-not (Test-Path -LiteralPath $f) -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }
    $sec = $sw.Elapsed.TotalSeconds
    [void]$p.WaitForExit(20000)
    (Get-Content -LiteralPath $f -Raw).Trim() | Should Be '5'
    ($sec -lt 12) | Should Be $true
  }
}
