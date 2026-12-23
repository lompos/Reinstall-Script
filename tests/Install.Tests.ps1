# Install.Tests.ps1 - Pester 3.4
# Testet die reinen Hilfsfunktionen aus Install.ps1 (per Dot-Sourcing, Main laeuft dabei nicht), Start.bat
# ("nicht entpackt"-Zweig) und einen DryRun-Ende-zu-Ende-Lauf mit Fake-Inventar. Es wird nichts installiert und
# nie erhoeht: Start.bat laeuft nur ohne Install.ps1/lib daneben, Install.ps1 nur mit -DryRun.
$script:RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
$script:LibDir = Join-Path $script:RepoRoot 'lib'
. "$script:LibDir\Common.ps1"
. "$script:LibDir\ProgramList.ps1"
. "$script:LibDir\Programme.ps1"
. "$script:LibDir\Auswahl.ps1"
. "$script:LibDir\Ui.ps1"
. "$script:LibDir\Detect.ps1"
. "$script:LibDir\Methods.ps1"
. "$script:LibDir\Prereq.ps1"
. "$script:LibDir\Engine.ps1"
. "$script:RepoRoot\Install.ps1"

$script:PsExe = Join-Path $PSHOME 'powershell.exe'

# ------------------------------------------------------------------ Hilfsfunktionen (nur im Test)

function New-TestItems {
  # Engine-Items aus Zeilen; Status je Key per Hashtable
  param([string[]]$Lines, [hashtable]$Status = @{})
  $progs = @(foreach ($l in $Lines) { ConvertFrom-ProgramLine $l })
  $state = New-SyncState -Programs $progs -Tools @{} -Options @{ MaxAttempts = 3 }
  foreach ($k in @($Status.Keys)) { $state.Items[$k].Status = $Status[$k] }
  return $state
}

function Invoke-TestProcess {
  # Startet einen Prozess mit geschlossener Standardeingabe (wie "< nul"), liest stdout+stderr als UTF-8.
  param([string]$FilePath, [string]$Arguments, [int]$TimeoutSec = 120, [string]$WorkingDirectory)
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = $Arguments
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
  $psi.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
  $p = [Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  $done = $p.WaitForExit($TimeoutSec * 1000)
  if (-not $done) { try { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null } catch { } }
  [void]$out.Wait(5000); [void]$err.Wait(5000)
  $code = -1
  if ($done) { $code = $p.ExitCode }
  return @{ ExitCode = $code; TimedOut = (-not $done); Output = ([string]$out.Result + [string]$err.Result) }
}

# ------------------------------------------------------------------ Phase 0 (alle Schritte durch Attrappen ersetzt)

function Set-PhaseTestContext {
  # Anzeige-Kontext wie in Invoke-InstallRun, im Klartext-Modus
  param([DateTime]$StartTime = (Get-Date))
  $Script:InstallCtx = @{
    PrereqRows = (New-Object System.Collections.ArrayList); Plain = $true; DryRun = $true; Phase = 'Voraussetzungen'
    StartTime = $StartTime; Clock = [Diagnostics.Stopwatch]::StartNew()
    RuntimeKeys = @(); RuntimeRowIndex = -1; RuntimeActive = $false; Printed = @{}; RenderError = $false; WaitSince = $null; Title = 'Reinstall-Script'
  }
}

Describe 'Invoke-Phase0: Startzeit nach dem Stellen der Uhr' {
  foreach ($f in 'Test-SystemRequirements', 'Test-FreeSpace', 'Test-InternetConnection', 'Sync-SystemTime', 'Test-PendingReboot', 'Test-Helpers') {
    Mock $f { New-PrereqItem -Name 'Test' -Status 'Erfolgreich' }
  }
  Mock Initialize-Winget { @{ Path = 'C:\w.exe'; Version = [version]'1.30'; Item = (New-PrereqItem -Name 'winget' -Status 'Erfolgreich') } }
  Mock Write-Host { }
  It 'nimmt die neue Uhrzeit (sonst beendet Strg+C die eigenen Prozesse nicht und die Laufzeit stimmt nicht)' {
    $s = New-TestItems -Lines @('Foo.Bar')
    $s.StartTime = (Get-Date).AddHours(2)   # die Uhr ging beim Start zwei Stunden vor
    Set-PhaseTestContext -StartTime $s.StartTime
    (Invoke-Phase0 -State $s -Programs @() -DryRun $true -IsAdmin $true).Abort | Should BeNullOrEmpty
    ($s.StartTime -le (Get-Date)) | Should Be $true
    ($Script:InstallCtx.StartTime -le (Get-Date)) | Should Be $true
  }
  It 'die Laufzeit-Anzeige springt dabei nicht zurück' {
    Mock Sync-SystemTime { $script:SyncAt = Get-Date; New-PrereqItem -Name 'Systemzeit' -Status 'Erfolgreich' }
    $s = New-TestItems -Lines @('Foo.Bar')
    Set-PhaseTestContext
    Start-Sleep -Milliseconds 50
    [void](Invoke-Phase0 -State $s -Programs @() -DryRun $true -IsAdmin $true)
    ($Script:InstallCtx.StartTime -lt $script:SyncAt) | Should Be $true
    $s.StartTime | Should Be $Script:InstallCtx.StartTime
  }
}

Describe 'Invoke-ProgramPhase: Laufzeiten zuerst, Wiederholungen erst ganz am Ende' {
  Mock Wait-RetryPause { }
  Mock Write-Host { }
  function Invoke-Batch {
    # ersetzt nur in diesem Describe die echte Funktion (Mock scheitert in Pester 3.4 an ihrem Parameter MaxParallel)
    param($State, $Keys, $MaxParallel, $Render)
    foreach ($k in $Keys) {
      $it = $State.Items[$k]
      if ([string]$it.Status -ne 'Wartend') { continue }
      [void]$script:PhaseLog.Add(('{0}#{1}' -f $k, $it.Attempt))
      if ($k -eq 'rt.b' -and [int]$it.Attempt -eq 1) { $it.Status = 'Fehlgeschlagen'; $it.Retry = $true } else { $it.Status = 'Erfolgreich' }
    }
  }
  function Start-TestPhase {
    param($State)
    $script:PhaseLog = New-Object System.Collections.ArrayList
    Set-PhaseTestContext
    Invoke-ProgramPhase -State $State -Runtimes @($State.Items['rt.a'].Program, $State.Items['rt.b'].Program) -MaxParallel 5 -Retries 2
  }

  It 'eine gescheiterte Laufzeit hält die Programme nicht auf' {
    $s = New-TestItems -Lines @('Rt.A', 'Rt.B', 'Prog.C', 'Prog.D')
    Start-TestPhase -State $s
    ($script:PhaseLog -join ' ') | Should Be 'rt.a#1 rt.b#1 prog.c#1 prog.d#1 rt.b#2'
    $s.Items['rt.b'].Status | Should Be 'Erfolgreich'
    @($Script:InstallCtx.PrereqRows | Where-Object { $_.Name -eq 'Laufzeiten' })[0].Status | Should Be 'Erfolgreich'
  }
  It 'sie wird auch wiederholt, wenn sonst nichts mehr zu tun ist' {
    $s = New-TestItems -Lines @('Rt.A', 'Rt.B', 'Prog.C') -Status @{ 'prog.c' = 'Bereits installiert' }
    Start-TestPhase -State $s
    ($script:PhaseLog -join ' ') | Should Be 'rt.a#1 rt.b#1 rt.b#2'
  }
  It 'nichts offen: kein Durchlauf' {
    $s = New-TestItems -Lines @('Rt.A', 'Rt.B') -Status @{ 'rt.a' = 'Bereits installiert'; 'rt.b' = 'Bereits installiert' }
    Start-TestPhase -State $s
    $script:PhaseLog.Count | Should Be 0
  }
}

Describe 'Invoke-InventoryStep' {
  Mock Write-Host { }
  It 'setzt Erkanntes auf Bereits installiert und nennt die Anzahl' {
    $ids = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$ids.Add('Foo.Bar')
    $script:Inv = [pscustomobject]@{ WingetIds = $ids; ArpNames = [string[]]@(); AppxNames = [string[]]@(); ChocoIds = $null }
    Mock Get-InstalledInventory { $script:Inv }
    $s = New-TestItems -Lines @('Foo.Bar', 'Baz.Baz')
    Set-PhaseTestContext
    Invoke-InventoryStep -State $s
    $s.Items['foo.bar'].Status | Should Be 'Bereits installiert'
    $s.Items['baz.baz'].Status | Should Be 'Wartend'
    $Script:InstallCtx.PrereqRows[0].Message | Should Be '1 von 2 Programmen bereits installiert'
  }
  It 'nicht lesbar: Warnung, alle Programme bleiben auswählbar' {
    Mock Get-InstalledInventory { $null }
    $s = New-TestItems -Lines @('Foo.Bar')
    Set-PhaseTestContext
    Invoke-InventoryStep -State $s
    $s.Items['foo.bar'].Status | Should Be 'Wartend'
    $Script:InstallCtx.PrereqRows[0].Status | Should Be 'Manuell nötig'
  }
}

Describe 'Invoke-SelectionPhase (Auswahl vor der Installation)' {
  Mock Write-Host { }
  $lines = 'A.Eins # Eins', 'B.Zwei # Zwei – mit Zusatz', 'C.Drei | winget:C.Drei | needs:vcredist', 'D.Da # Schon da'
  function New-SelectionState {
    $progs = @(foreach ($l in $lines) { ConvertFrom-ProgramLine $l })
    $s = New-SyncState -Programs (@($progs) + @(Get-RuntimePrograms -Programs $progs)) -Tools @{} -Options @{ MaxAttempts = 3 }
    $s.Items['d.da'].Status = 'Bereits installiert'
    Set-PhaseTestContext
    return @{ State = $s; Programs = $progs }
  }
  It 'Abgewähltes verschwindet überall, Installiertes und Ausgewähltes bleibt' {
    Mock Invoke-ProgramSelection { @{ Action = 'Install'; Keys = [string[]]@('a.eins'); Via = 'Fenster' } }
    $t = New-SelectionState
    @($t.State.Items.Keys).Count | Should Be 5   # vier Programme und die Laufzeit, die Drei verlangt
    $r = Invoke-SelectionPhase -State $t.State -Programs $t.Programs
    $r.Cancelled | Should Be $false
    $r.Deselected -join '|' | Should Be 'Zwei|C.Drei'
    @($t.State.Items.Keys) -join '|' | Should Be 'a.eins|d.da'
    @($r.Programs | ForEach-Object { $_.Key }) -join '|' | Should Be 'a.eins|d.da'
    (Get-RunCounts -Items @($t.State.Items.Values)).Total | Should Be 2
    @(Select-FailedPrograms -Items @($t.State.Items.Values) | ForEach-Object { $_.Key }) -join '|' | Should Be 'a.eins'
    $Script:InstallCtx.PrereqRows[0].Message | Should Be '1 ausgewählt, 2 abgewählt'
  }
  It 'eine verlangte Laufzeit bleibt, wenn ihr Programm ausgewählt ist' {
    Mock Invoke-ProgramSelection { @{ Action = 'Install'; Keys = [string[]]@('c.drei'); Via = 'Fenster' } }
    $t = New-SelectionState
    [void](Invoke-SelectionPhase -State $t.State -Programs $t.Programs)
    @($t.State.Items.Keys).Count | Should Be 3
  }
  It 'Abbrechen: nichts wird verändert' {
    Mock Invoke-ProgramSelection { @{ Action = 'Cancel'; Keys = [string[]]@(); Via = 'Fenster' } }
    $t = New-SelectionState
    (Invoke-SelectionPhase -State $t.State -Programs $t.Programs).Cancelled | Should Be $true
    @($t.State.Items.Keys).Count | Should Be 5
  }
  It 'alles schon installiert (Schließen) ist kein Abbruch' {
    Mock Invoke-ProgramSelection { @{ Action = 'Close'; Keys = [string[]]@(); Via = 'Fenster' } }
    $t = New-SelectionState
    foreach ($k in @($t.State.Items.Keys)) { $t.State.Items[$k].Status = 'Bereits installiert' }
    $r = Invoke-SelectionPhase -State $t.State -Programs $t.Programs
    $r.Cancelled | Should Be $false
    @($r.Deselected).Count | Should Be 0
    Get-InstallExitCode -Items @($t.State.Items.Values) -Aborted $false | Should Be 0
  }
  It 'die Wartezeit zählt nicht zur Laufzeit' {
    Mock Invoke-ProgramSelection { Start-Sleep -Milliseconds 600; @{ Action = 'Cancel'; Keys = [string[]]@(); Via = 'Fenster' } }
    $t = New-SelectionState
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void](Invoke-SelectionPhase -State $t.State -Programs $t.Programs)
    (((Get-Date) - $Script:InstallCtx.StartTime).TotalMilliseconds -lt ($sw.ElapsedMilliseconds - 400)) | Should Be $true
    $Script:InstallCtx.WaitSince | Should BeNullOrEmpty
  }
  It 'ohne Fenster und ohne sichtbare Konsole wird nicht gefragt, sondern klar abgebrochen' {
    Mock Invoke-ProgramSelection { & $BeforeConsole }
    $t = New-SelectionState
    { Invoke-SelectionPhase -State $t.State -Programs $t.Programs } | Should Throw '-NoGui'
  }
}

Describe 'Show-InstallScreen: Voraussetzungen nach Phase 0 nur noch kurz' {
  Mock Write-Screen { $script:RowCount = @($PrereqRows).Count; $script:Head = $Head }
  It 'gibt Fortschritt, Laufzeit und Hinweis an die Anzeige' {
    $s = New-TestItems -Lines @('Foo.Bar', 'Baz.Baz') -Status @{ 'foo.bar' = 'Erfolgreich'; 'baz.baz' = 'Wiederholung geplant' }
    Set-PhaseTestContext -StartTime (Get-Date).AddMinutes(-5)
    $Script:InstallCtx.Plain = $false; $Script:InstallCtx.Phase = 'Auswahl'; $Script:InstallCtx.WaitSince = $Script:InstallCtx.StartTime.AddSeconds(42)
    Show-InstallScreen -State $s
    '{0}|{1}|{2}|{3}' -f $script:Head.Title, $script:Head.Done, $script:Head.Total, $script:Head.Failed | Should Be 'Reinstall-Script|1|2|1'
    $script:Head.Elapsed.TotalSeconds | Should Be 42   # steht, solange das Fenster wartet
    $script:Head.Note | Should Be 'DryRun · Bitte im Fenster auswählen'
    $s.Note = 'Wiederholung in 5 s'
    Show-InstallScreen -State $s
    $script:Head.Note | Should Be 'DryRun · Wiederholung in 5 s'
  }
  It 'zeigt während der Prüfungen jede Zeile, danach die erledigten zusammengefasst' {
    $s = New-TestItems -Lines @('Foo.Bar')
    Set-PhaseTestContext
    $Script:InstallCtx.Plain = $false
    foreach ($n in 'System', 'Internet', 'winget') { [void](Add-PrereqRow -Name $n -Status 'Erfolgreich') }
    Show-InstallScreen -State $s
    $script:RowCount | Should Be 3
    $Script:InstallCtx.Phase = 'Programme'
    Show-InstallScreen -State $s
    $script:RowCount | Should Be 1
  }
}

Describe 'Set-RunPriority (Anzeige, Strg+C und Nachrücken auch bei voll ausgelasteter CPU)' {
  It 'etwas Vorrang für diesen Prozess, gestartete Programme laufen normal' {
    $p = [Diagnostics.Process]::GetCurrentProcess()
    $before = $p.PriorityClass
    try {
      $p.PriorityClass = 'Normal'
      Set-RunPriority -Class 'AboveNormal' | Should Be 'Normal'   # der alte Wert, um ihn am Ende zurückzustellen
      $p.Refresh(); $p.PriorityClass | Should Be 'AboveNormal'
      & powershell.exe -NoProfile -Command '[string](Get-Process -Id $PID).PriorityClass' | Should Be 'Normal'
      Set-RunPriority -Class 'Normal' | Should Be 'AboveNormal'
      $p.Refresh(); $p.PriorityClass | Should Be 'Normal'
    } finally { $p.PriorityClass = $before }
  }
}

Describe 'Set-KeepAwake (kein Energiesparmodus während des Laufs)' {
  It 'setzt und löscht die Anforderung (nur für diesen Prozess)' {
    Set-KeepAwake -On $true | Should Be $true
    # SetThreadExecutionState liefert den vorherigen Zustand: ES_CONTINUOUS | ES_SYSTEM_REQUIRED
    [ReinstallScript.ConsoleApi]::SetThreadExecutionState([uint32]2147483649) | Should Be 2147483649
    Set-KeepAwake -On $false | Should Be $true
    [ReinstallScript.ConsoleApi]::SetThreadExecutionState([uint32]2147483648) | Should Be 2147483648
  }
  It 'wirft nie' {
    Mock Initialize-ConsoleApi { throw 'kein Compiler' }
    Set-KeepAwake -On $true | Should Be $false
  }
}

Describe 'Get-OutputDir (Log und Fehlerliste)' {
  It 'der Script-Ordner, wenn er beschreibbar ist; keine Testdatei bleibt liegen' {
    $d = Join-Path $TestDrive 'out [1]'
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Get-OutputDir -ScriptDir $d | Should Be $d
    @(Get-ChildItem -LiteralPath $d -Force).Count | Should Be 0
  }
  It 'sonst ein Ordner im Benutzerprofil' {
    Get-OutputDir -ScriptDir (Join-Path $TestDrive 'gibt es nicht') | Should Be (Join-Path $env:USERPROFILE 'Reinstall-Script')
  }
}

Describe 'Unblock-ScriptFiles' {
  It 'entsperrt nur die eigenen Dateien, nicht alles im Ordner (z. B. Downloads)' {
    $d = Join-Path $TestDrive 'Downloads [neu]'
    New-Item -ItemType Directory -Path (Join-Path $d 'lib') -Force | Out-Null
    foreach ($f in 'Start.bat', 'Install.ps1', 'lib\Engine.ps1', 'fremd.exe', 'lib\fremd.dll') {
      [IO.File]::WriteAllText((Join-Path $d $f), 'x')
      Set-Content -LiteralPath (Join-Path $d $f) -Stream 'Zone.Identifier' -Value "[ZoneTransfer]`r`nZoneId=3"
    }
    Unblock-ScriptFiles -Root $d
    $left = @(foreach ($f in 'Start.bat', 'Install.ps1', 'lib\Engine.ps1', 'fremd.exe', 'lib\fremd.dll') {
        if (Get-Item -LiteralPath (Join-Path $d $f) -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue) { $f }
      })
    $left -join '|' | Should Be 'fremd.exe|lib\fremd.dll'
  }
}

# ------------------------------------------------------------------ Parameter

Describe 'Resolve-ListFilePath' {
  It 'loest einen relativen Namen gegen den Script-Ordner auf' {
    Resolve-ListFilePath -ListFile 'Programme_fehlgeschlagen.txt' -ScriptDir 'C:\Users\Max\Desktop\Reinstall Script' |
      Should Be 'C:\Users\Max\Desktop\Reinstall Script\Programme_fehlgeschlagen.txt'
  }
  It 'loest .\ und Unterordner auf' {
    Resolve-ListFilePath -ListFile '.\listen\test.txt' -ScriptDir 'C:\A B' | Should Be 'C:\A B\listen\test.txt'
  }
  It 'laesst absolute Pfade unveraendert' {
    Resolve-ListFilePath -ListFile 'D:\Listen\meine liste.txt' -ScriptDir 'C:\A B' | Should Be 'D:\Listen\meine liste.txt'
  }
  It 'bleibt leer, wenn nichts angegeben ist (dann gilt die feste Liste)' {
    foreach ($v in '', '  ', $null) { Resolve-ListFilePath -ListFile $v -ScriptDir 'C:\A B' | Should Be '' }
  }
}

Describe 'Limit-IntRange' {
  It 'begrenzt nach unten und oben' {
    Limit-IntRange -Value 0 -Min 1 -Max 10 | Should Be 1
    Limit-IntRange -Value 11 -Min 1 -Max 10 | Should Be 10
    Limit-IntRange -Value 5 -Min 1 -Max 10 | Should Be 5
    Limit-IntRange -Value -1 -Min 0 -Max 5 | Should Be 0
    Limit-IntRange -Value 9 -Min 0 -Max 5 | Should Be 5
  }
}

# ------------------------------------------------------------------ Elevation

Describe 'Test-ElevationNeeded' {
  It 'erhoeht nur ohne Adminrechte und ohne DryRun' {
    Test-ElevationNeeded -IsAdmin $false -DryRun $false | Should Be $true
    Test-ElevationNeeded -IsAdmin $true -DryRun $false | Should Be $false
    Test-ElevationNeeded -IsAdmin $false -DryRun $true | Should Be $false
    Test-ElevationNeeded -IsAdmin $true -DryRun $true | Should Be $false
  }
}

Describe 'ConvertTo-ArgumentToken' {
  It 'laesst einfache Werte ohne Anfuehrungszeichen' {
    ConvertTo-ArgumentToken 'abc' | Should Be 'abc'
    ConvertTo-ArgumentToken '5' | Should Be '5'
  }
  It 'setzt Werte mit Leerzeichen in Anfuehrungszeichen' {
    ConvertTo-ArgumentToken 'C:\Mein Ordner\liste.txt' | Should Be '"C:\Mein Ordner\liste.txt"'
  }
  It 'verdoppelt Backslashes vor dem schliessenden Anfuehrungszeichen' {
    ConvertTo-ArgumentToken 'C:\Mein Ordner\' | Should Be '"C:\Mein Ordner\\"'
  }
  It 'maskiert Anfuehrungszeichen und liefert "" fuer leere Werte' {
    ConvertTo-ArgumentToken 'a"b' | Should Be '"a\"b"'
    ConvertTo-ArgumentToken '' | Should Be '""'
  }
}

Describe 'Get-ElevationArguments' {
  $sp = 'C:\Users\Max Mustermann\Desktop\Reinstall Script\Install.ps1'
  $lf = 'C:\Users\Max Mustermann\Desktop\Reinstall Script\meine liste.txt'

  It 'startet ohne Profil, mit Bypass und -File in Anfuehrungszeichen' {
    $a = Get-ElevationArguments -ScriptPath $sp -ListFile $lf -MaxParallel 5 -Retries 2
    $a.StartsWith('-NoProfile -ExecutionPolicy Bypass -File "' + $sp + '"') | Should Be $true
  }
  It 'reicht ListFile, MaxParallel und Retries weiter' {
    $a = Get-ElevationArguments -ScriptPath $sp -ListFile $lf -MaxParallel 3 -Retries 1
    $a | Should Match ([regex]::Escape('-ListFile "' + $lf + '"'))
    $a | Should Match '-MaxParallel 3'
    $a | Should Match '-Retries 1'
  }
  It 'Schalter nur, wenn gesetzt' {
    $a = Get-ElevationArguments -ScriptPath $sp -ListFile $lf -MaxParallel 5 -Retries 2
    $a | Should Not Match '-SkipPrereq'
    $a | Should Not Match '-DryRun'
    $b = Get-ElevationArguments -ScriptPath $sp -ListFile $lf -MaxParallel 5 -Retries 2 -SkipPrereq -DryRun
    $b | Should Match ' -SkipPrereq'
    $b | Should Match ' -DryRun'
    $b | Should Not Match '-NoGui'
    Get-ElevationArguments -ScriptPath $sp -NoGui | Should Match ' -NoGui$'
  }
  It 'ohne Liste kein -ListFile (sonst entfiele nach dem Neustart das Auswahlfenster)' {
    Get-ElevationArguments -ScriptPath $sp -ListFile '' | Should Not Match 'ListFile'
  }
  It 'kommt in powershell.exe genau so an (Pfade mit Leerzeichen, Apostroph, $)' {
    $dir = Join-Path $TestDrive "Max's Ordner mit `$Geld"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $probe = Join-Path $dir 'probe.ps1'
    $probeText = @'
param([string]$ListFile, [int]$MaxParallel, [int]$Retries, [switch]$DryRun, [switch]$SkipPrereq, [switch]$NoGui)
[Console]::Out.Write(('{0}|{1}|{2}|{3}|{4}|{5}' -f $ListFile, $MaxParallel, $Retries, [bool]$DryRun, [bool]$SkipPrereq, [bool]$NoGui))
'@
    [IO.File]::WriteAllText($probe, $probeText, (New-Object Text.UTF8Encoding $true))
    $list = Join-Path $dir 'meine liste.txt'
    $a = Get-ElevationArguments -ScriptPath $probe -ListFile $list -MaxParallel 4 -Retries 0 -SkipPrereq -NoGui
    $r = Invoke-TestProcess -FilePath $script:PsExe -Arguments $a -TimeoutSec 60
    $r.Output.Trim() | Should Be ('{0}|4|0|False|True|True' -f $list)
  }
}

# ------------------------------------------------------------------ Phase 0

Describe 'Test-ChocoNeeded' {
  $plain = @(ConvertFrom-ProgramLine 'Git.Git'; ConvertFrom-ProgramLine '7zip.7zip')
  $withChoco = @(ConvertFrom-ProgramLine 'Git.Git'; ConvertFrom-ProgramLine 'Paint | choco:paint.net')

  It 'ist noetig, wenn winget fehlt' {
    Test-ChocoNeeded -WingetPath $null -Programs $plain | Should Be $true
    Test-ChocoNeeded -WingetPath '' -Programs $plain | Should Be $true
  }
  It 'ist nicht noetig mit winget und ohne choco:-Eintrag' {
    Test-ChocoNeeded -WingetPath 'C:\x\winget.exe' -Programs $plain | Should Be $false
  }
  It 'ist noetig, sobald ein Programm choco: hat' {
    Test-ChocoNeeded -WingetPath 'C:\x\winget.exe' -Programs $withChoco | Should Be $true
  }
}

Describe 'ConvertTo-DryRunSystemItem' {
  It 'macht aus fehlenden Adminrechten im DryRun eine Warnung' {
    $it = New-PrereqItem -Name 'System' -Status 'Fehlgeschlagen' -Critical $true -Progress 100 -Message 'Windows-Build 26100, x64 – keine Administratorrechte (als Administrator starten)'
    $r = ConvertTo-DryRunSystemItem -Item $it -IsAdmin $false
    $r.Status | Should Be 'Manuell nötig'
    $r.Critical | Should Be $false
    $r.Message.StartsWith('Warnung: Adminrechte fehlen – im echten Lauf nötig') | Should Be $true
    $r.Message | Should Match 'Windows-Build 26100, x64'
  }
  It 'laesst andere Items unveraendert' {
    $ok = New-PrereqItem -Name 'System' -Status 'Erfolgreich' -Progress 100 -Message 'Windows-Build 26100, x64, Administrator'
    (ConvertTo-DryRunSystemItem -Item $ok -IsAdmin $true).Status | Should Be 'Erfolgreich'
    $net = New-PrereqItem -Name 'Internet' -Status 'Fehlgeschlagen' -Critical $true -Message 'Keine Internetverbindung'
    $r = ConvertTo-DryRunSystemItem -Item $net -IsAdmin $false
    $r.Status | Should Be 'Fehlgeschlagen'
    $r.Critical | Should Be $true
  }
}

Describe 'Get-RunCounts' {
  It 'zaehlt fertige, alle und Fehler (Fehlgeschlagen, Manuell nötig, Wiederholung geplant)' {
    $s = New-TestItems -Lines @('a.a', 'b.b', 'c.c', 'd.d', 'e.e', 'f.f', 'g.g') -Status @{
      'a.a' = 'Erfolgreich'; 'b.b' = 'Bereits installiert'; 'c.c' = 'Fehlgeschlagen'; 'd.d' = 'Manuell nötig'
      'e.e' = 'Wiederholung geplant'; 'f.f' = 'Lädt herunter'; 'g.g' = 'Geplant (DryRun)'
    }
    $c = Get-RunCounts -Items @($s.Items.Values)
    $c.Total | Should Be 7
    $c.Done | Should Be 5
    $c.Failed | Should Be 3
  }
  It 'kommt mit einer leeren Liste zurecht' {
    $c = Get-RunCounts -Items @()
    $c.Total | Should Be 0
    $c.Done | Should Be 0
  }
}

Describe 'Get-RuntimeRowState' {
  It 'meldet "keine", wenn es keine Laufzeiten gibt' {
    $r = Get-RuntimeRowState -Items @() -DryRun $false
    $r.Status | Should Be 'Erfolgreich'
    $r.Message | Should Match 'keine'
  }
  It 'zeigt x/y waehrend des Laufs' {
    $s = New-TestItems -Lines @('Microsoft.VCRedist.2015+.x64', 'Microsoft.DotNet.DesktopRuntime.8') -Status @{
      'microsoft.vcredist.2015+.x64' = 'Bereits installiert'; 'microsoft.dotnet.desktopruntime.8' = 'Lädt herunter'
    }
    $r = Get-RuntimeRowState -Items @($s.Items.Values) -DryRun $false
    $r.Status | Should Be 'Installiert gerade'
    $r.Message | Should Match '^1/2'
    (Get-RuntimeRowState -Items @($s.Items.Values) -DryRun $true).Status | Should Be 'Prüfe'
  }
  It 'ist erfolgreich, wenn alle installiert sind' {
    $s = New-TestItems -Lines @('a.a', 'b.b') -Status @{ 'a.a' = 'Bereits installiert'; 'b.b' = 'Erfolgreich' }
    $r = Get-RuntimeRowState -Items @($s.Items.Values) -DryRun $false
    $r.Status | Should Be 'Erfolgreich'
    $r.Message | Should Match '^2/2'
  }
  It 'warnt bei Fehlern' {
    $s = New-TestItems -Lines @('a.a', 'b.b') -Status @{ 'a.a' = 'Fehlgeschlagen'; 'b.b' = 'Erfolgreich' }
    $r = Get-RuntimeRowState -Items @($s.Items.Values) -DryRun $false
    $r.Status | Should Be 'Manuell nötig'
    $r.Message | Should Match '^Warnung: 2/2'
    $r.Message | Should Match '1 nicht installiert'
  }
  It 'zeigt im DryRun "Geplant (DryRun)"' {
    $s = New-TestItems -Lines @('a.a', 'b.b') -Status @{ 'a.a' = 'Geplant (DryRun)'; 'b.b' = 'Bereits installiert' }
    (Get-RuntimeRowState -Items @($s.Items.Values) -DryRun $true).Status | Should Be 'Geplant (DryRun)'
  }
}

Describe 'Set-InstalledFromInventory' {
  It 'setzt erkannte Programme sofort auf Bereits installiert' {
    $s = New-TestItems -Lines @('7zip.7zip  # 7-Zip', 'Foo.DoesNotExist', 'Nur Ein Name')
    $ids = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$ids.Add('7zip.7zip')
    $inv = [pscustomobject]@{ WingetIds = $ids; ArpNames = [string[]]@('Irgendwas'); AppxNames = [string[]]@(); ChocoIds = (New-Object 'Collections.Generic.HashSet[string]') }
    $n = Set-InstalledFromInventory -State $s -Keys @($s.Items.Keys) -Inventory $inv
    $n | Should Be 1
    $s.Items['7zip.7zip'].Status | Should Be 'Bereits installiert'
    $s.Items['7zip.7zip'].Progress | Should Be 100
    $s.Items['7zip.7zip'].Message | Should Match 'winget'
    $s.Items['foo.doesnotexist'].Status | Should Be 'Wartend'
    $s.Items['nur ein name'].Status | Should Be 'Wartend'
  }
  It 'liefert 0 ohne Inventar' {
    $s = New-TestItems -Lines @('Git.Git')
    Set-InstalledFromInventory -State $s -Keys @('git.git') -Inventory $null | Should Be 0
    $s.Items['git.git'].Status | Should Be 'Wartend'
  }
}

Describe 'Test-RebootPendingItem' {
  It 'ist $true nur, wenn der Neustart-Schritt Gruende gefunden hat' {
    $pending = New-PrereqItem -Name 'Neustart' -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: Neustart ausstehend (Windows Update, CBS) – Installationen laufen weiter; bei Fehlern erst neu starten'
    Test-RebootPendingItem -Item $pending | Should Be $true
  }
  It 'ist $false bei "Kein Neustart ausstehend"' {
    $ok = New-PrereqItem -Name 'Neustart' -Status 'Erfolgreich' -Progress 100 -Message 'Kein Neustart ausstehend'
    Test-RebootPendingItem -Item $ok | Should Be $false
  }
  It 'ist $false, wenn der Schritt selbst eine Exception hatte (Warnung ohne Gruende)' {
    $threw = New-PrereqItem -Name 'Neustart' -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: unerwarteter Fehler: boom'
    Test-RebootPendingItem -Item $threw | Should Be $false
  }
  It 'ist $false fuer $null' {
    Test-RebootPendingItem -Item $null | Should Be $false
  }
}

# ------------------------------------------------------------------ Konsole: QuickEdit

Describe 'Get-ConsoleModeWithoutQuickEdit' {
  It 'loescht ENABLE_QUICK_EDIT_MODE (0x40) und setzt ENABLE_EXTENDED_FLAGS (0x80)' {
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]0x1F7) | Should Be ([uint32]0x1B7)   # 0x80 schon gesetzt
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]0x77) | Should Be ([uint32]0xB7)     # 0x40 weg, 0x80 neu
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]0x37) | Should Be ([uint32]0xB7)     # 0x40 nicht gesetzt -> nur 0x80
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]0) | Should Be ([uint32]0x80)
  }
  It 'laesst alle anderen Bits unveraendert (auch das hoechste)' {
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]2147483648 + 0x40 + 0x7) | Should Be ([uint32]2147483648 + 0x80 + 0x7)
  }
  It 'liefert einen uint32' {
    (Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]0x1F7)) -is [uint32] | Should Be $true
  }
}

Describe 'Disable-ConsoleQuickEdit / Restore-ConsoleQuickEdit' {
  It 'schaltet QuickEdit aus und merkt sich den alten Modus' {
    Mock Initialize-ConsoleApi { $true }
    Mock Get-ConsoleInputMode { [uint32]0x1F7 }
    Mock Set-ConsoleInputMode { $true }
    $s = Disable-ConsoleQuickEdit
    $s.Changed | Should Be $true
    $s.OldMode | Should Be ([uint32]0x1F7)
    $s.Error | Should BeNullOrEmpty
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 1 -Exactly -ParameterFilter { $Mode -eq [uint32]0x1B7 }
  }
  It 'aendert nichts, wenn QuickEdit schon aus ist' {
    Mock Initialize-ConsoleApi { $true }
    Mock Get-ConsoleInputMode { [uint32]0x1B7 }
    Mock Set-ConsoleInputMode { $true }
    $s = Disable-ConsoleQuickEdit
    $s.Changed | Should Be $false
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 0 -Exactly
  }
  It 'wirft nie: Add-Type scheitert -> Changed false, Fehlertext gesetzt' {
    Mock Initialize-ConsoleApi { throw 'kein Compiler' }
    Mock Set-ConsoleInputMode { $true }
    $s = $null
    { $script:s = Disable-ConsoleQuickEdit } | Should Not Throw
    $script:s.Changed | Should Be $false
    $script:s.Error | Should Match 'kein Compiler'
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 0 -Exactly
  }
  It 'wirft nie: Modus nicht lesbar (keine Konsole)' {
    Mock Initialize-ConsoleApi { $true }
    Mock Get-ConsoleInputMode { $null }
    Mock Set-ConsoleInputMode { $true }
    $s = Disable-ConsoleQuickEdit
    $s.Changed | Should Be $false
    $s.Error | Should Not BeNullOrEmpty
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 0 -Exactly
  }
  It 'wirft nie: Modus setzen scheitert' {
    Mock Initialize-ConsoleApi { $true }
    Mock Get-ConsoleInputMode { [uint32]0x1F7 }
    Mock Set-ConsoleInputMode { $false }
    $s = Disable-ConsoleQuickEdit
    $s.Changed | Should Be $false
    $s.Error | Should Not BeNullOrEmpty
  }
  It 'wirft nie: Exception beim Lesen/Setzen' {
    Mock Initialize-ConsoleApi { $true }
    Mock Get-ConsoleInputMode { throw 'Handle kaputt' }
    { $script:s2 = Disable-ConsoleQuickEdit } | Should Not Throw
    $script:s2.Changed | Should Be $false
    $script:s2.Error | Should Match 'Handle kaputt'
  }
  It 'Restore setzt den alten Modus zurueck, nur wenn etwas geaendert wurde' {
    Mock Set-ConsoleInputMode { $true }
    Restore-ConsoleQuickEdit -State @{ Changed = $true; OldMode = [uint32]0x1F7; Error = '' }
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 1 -Exactly -ParameterFilter { $Mode -eq [uint32]0x1F7 }
    Restore-ConsoleQuickEdit -State @{ Changed = $false; OldMode = $null; Error = '' }
    Restore-ConsoleQuickEdit -State $null
    Assert-MockCalled Set-ConsoleInputMode -Scope It -Times 1 -Exactly
  }
  It 'Restore wirft nie' {
    Mock Set-ConsoleInputMode { throw 'boom' }
    { Restore-ConsoleQuickEdit -State @{ Changed = $true; OldMode = [uint32]0x1F7; Error = '' } } | Should Not Throw
  }
}

# ------------------------------------------------------------------ Ergebnis

Describe 'Select-FailedPrograms' {
  It 'nimmt alles, was nicht Erfolgreich oder Bereits installiert ist (Reihenfolge der Liste)' {
    $s = New-TestItems -Lines @('a.a', 'b.b', 'c.c', 'd.d', 'e.e') -Status @{
      'a.a' = 'Erfolgreich'; 'b.b' = 'Fehlgeschlagen'; 'c.c' = 'Bereits installiert'; 'd.d' = 'Manuell nötig'
    }
    $p = @(Select-FailedPrograms -Items @($s.Items.Values))
    ($p | ForEach-Object { $_.Key }) -join ',' | Should Be 'b.b,d.d,e.e'
  }
  It 'liefert nichts, wenn alles geklappt hat' {
    $s = New-TestItems -Lines @('a.a', 'b.b') -Status @{ 'a.a' = 'Erfolgreich'; 'b.b' = 'Bereits installiert' }
    @(Select-FailedPrograms -Items @($s.Items.Values)).Count | Should Be 0
  }
}

Describe 'Update-FailedListFile' {
  $failed = @(ConvertFrom-ProgramLine 'Foo.DoesNotExist'; ConvertFrom-ProgramLine 'Nur Ein Name')

  It 'schreibt die Liste bei Fehlern und gibt den Pfad zurueck' {
    $path = Join-Path $TestDrive 'a\Programme_fehlgeschlagen.txt'
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    Update-FailedListFile -Path $path -Programs $failed -DryRun $false | Should Be $path
    $text = [IO.File]::ReadAllText($path)
    $text | Should Match 'Foo\.DoesNotExist'
    $text | Should Match 'Nur Ein Name'
    # wieder einlesbar
    @(Read-ProgramList -Path $path).Count | Should Be 2
  }
  It 'loescht eine alte Liste, wenn es keine Fehler gibt' {
    $path = Join-Path $TestDrive 'b\Programme_fehlgeschlagen.txt'
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, 'Alt.Alt')
    Update-FailedListFile -Path $path -Programs @() -DryRun $false | Should BeNullOrEmpty
    Test-Path -LiteralPath $path | Should Be $false
  }
  It 'aendert im DryRun nichts' {
    $path = Join-Path $TestDrive 'c\Programme_fehlgeschlagen.txt'
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, 'Alt.Alt')
    Update-FailedListFile -Path $path -Programs $failed -DryRun $true | Should BeNullOrEmpty
    [IO.File]::ReadAllText($path) | Should Be 'Alt.Alt'
    $path2 = Join-Path $TestDrive 'c\neu.txt'
    Update-FailedListFile -Path $path2 -Programs $failed -DryRun $true | Should BeNullOrEmpty
    Test-Path -LiteralPath $path2 | Should Be $false
  }
  It 'verlangt einen absoluten Pfad' {
    { Update-FailedListFile -Path 'Programme_fehlgeschlagen.txt' -Programs $failed -DryRun $false } | Should Throw
  }
}

Describe 'Get-SummaryLines' {
  $s = New-TestItems -Lines @('Git.Git  # Git', '7zip.7zip  # 7-Zip', 'Valve.Steam  # Steam', 'Foo.Bar  # FooBar', 'NVIDIA App', 'Baz.Baz  # Baz')
  $s.Items['git.git'].Status = 'Erfolgreich'
  $s.Items['7zip.7zip'].Status = 'Bereits installiert'
  $s.Items['valve.steam'].Status = 'Bereits installiert'
  $s.Items['foo.bar'].Reason = 'winget: Exit-Code 5'; $s.Items['foo.bar'].Message = 'winget: Exit-Code 5'; $s.Items['foo.bar'].Status = 'Fehlgeschlagen'
  $s.Items['nvidia app'].Reason = 'Keine Installationsmethode verfügbar'; $s.Items['nvidia app'].ManualUrl = 'https://www.nvidia.com/de-de/software/nvidia-app/'
  $s.Items['nvidia app'].Status = 'Manuell nötig'
  $items = @($s.Items.Values)
  $prereq = @(
    (New-PrereqItem -Name 'System' -Status 'Erfolgreich' -Message 'ok'),
    (New-PrereqItem -Name 'winget' -Status 'Manuell nötig' -Message 'Warnung: winget zu alt')
  )
  $text = (@(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $true -DryRun $false -FailedListPath 'C:\X\Programme_fehlgeschlagen.txt' -LogPath 'C:\X\logs\Install_1.log' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"

  It 'liefert Zeilen mit Text und Farbe' {
    $l = @(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true)
    $l.Count | Should BeGreaterThan 5
    ($l[0].Text -is [string]) | Should Be $true
    ($l[0].Color -is [ConsoleColor]) | Should Be $true
  }
  It 'gruppiert Erfolgreich und Bereits installiert mit Namen' {
    $text | Should Match 'Erfolgreich \(1\): Git'
    $text | Should Match 'Bereits installiert \(2\): 7-Zip, Steam'
  }
  It 'nennt Manuell nötig mit Grund und Link' {
    $text | Should Match 'Manuell nötig \(1\)'
    $text | Should Match 'NVIDIA App: Keine Installationsmethode verfügbar – https://www\.nvidia\.com/de-de/software/nvidia-app/'
  }
  It 'Manuell nötig: Message im Format "Manuell nötig: <url> – Grund: <grund>" erscheint ohne doppelten Grund' {
    $m = New-TestItems -Lines @('Foo.Bar  # FooBar')
    $m.Items['foo.bar'].Status = 'Manuell nötig'
    $m.Items['foo.bar'].Message = 'Manuell nötig: https://example.org/foo – Grund: winget: Exit-Code 5'
    $m.Items['foo.bar'].Reason = ''
    $t = (@(Get-SummaryLines -Items @($m.Items.Values) -PrereqRows @() -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match '- FooBar: winget: Exit-Code 5 – https://example\.org/foo'
    ([regex]::Matches($t, 'Exit-Code 5')).Count | Should Be 1
    $t | Should Not Match 'Grund:'
    $m.Items['foo.bar'].Reason = 'winget: Exit-Code 5'
    $t2 = (@(Get-SummaryLines -Items @($m.Items.Values) -PrereqRows @() -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"
    ([regex]::Matches($t2, 'Exit-Code 5')).Count | Should Be 1
    $t2 | Should Match 'https://example\.org/foo'
  }
  It 'Manuell nötig: nackter Link in Message (leere Kette) bleibt erhalten' {
    $m = New-TestItems -Lines @('Foo.Bar  # FooBar')
    $m.Items['foo.bar'].Status = 'Manuell nötig'
    $m.Items['foo.bar'].Reason = 'Keine Installationsmethode verfügbar'
    $m.Items['foo.bar'].Message = 'https://example.org/foo'
    $t = (@(Get-SummaryLines -Items @($m.Items.Values) -PrereqRows @() -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match 'FooBar: Keine Installationsmethode verfügbar – https://example\.org/foo'
  }
  It 'nennt Fehlgeschlagen mit Grund' {
    $text | Should Match 'Fehlgeschlagen \(1\)'
    $text | Should Match 'FooBar: winget: Exit-Code 5'
  }
  It 'nennt nicht bearbeitete Programme' {
    $text | Should Match 'Nicht bearbeitet \(1\): Baz'
  }
  It 'zeigt Hinweise aus den Voraussetzungen' {
    $text | Should Match 'winget: Warnung: winget zu alt'
    $text | Should Not Match 'System: ok'
  }
  It 'zeigt Neustart, Fehlerliste und Log' {
    $text | Should Match 'Neustart nötig: ja'
    $text | Should Match ([regex]::Escape('C:\X\Programme_fehlgeschlagen.txt'))
    $text | Should Match ([regex]::Escape('Log: C:\X\logs\Install_1.log'))
    $t2 = (@(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"
    $t2 | Should Match 'Neustart nötig: nein'
  }
  It 'zeigt im DryRun die geplanten Programme und den Hinweis' {
    $d = New-TestItems -Lines @('Foo.DoesNotExist', 'Nur Ein Name') -Status @{ 'foo.doesnotexist' = 'Geplant (DryRun)'; 'nur ein name' = 'Geplant (DryRun)' }
    $d.Items['foo.doesnotexist'].Method = 'winget'
    $t = (@(Get-SummaryLines -Items @($d.Items.Values) -PrereqRows @() -RebootNeeded $false -DryRun $true -LogPath 'x' -ProgramsStarted $true) | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match 'DryRun'
    $t | Should Match 'Geplant \(DryRun\) \(2\): Foo\.DoesNotExist \(winget\), Nur Ein Name'
    $t | Should Not Match 'Bitte prüfen'
    $d.Items['foo.doesnotexist'].Reason = "winget kennt 'Foo.DoesNotExist' nicht"
    $l = @(Get-SummaryLines -Items @($d.Items.Values) -PrereqRows @() -RebootNeeded $false -DryRun $true -LogPath 'x' -ProgramsStarted $true)
    $t = ($l | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match "Bitte prüfen \(1\):\n  - Foo\.DoesNotExist: winget kennt 'Foo\.DoesNotExist' nicht"
  }
  It 'zeigt nach Abbruch in Phase 0 nur die Voraussetzungen und den Grund' {
    $t = (@(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $false -AbortReason 'Internet: Keine Internetverbindung') | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match 'Abbruch: Internet: Keine Internetverbindung'
    $t | Should Match 'System'
    $t | Should Not Match 'Bereits installiert \('
  }
  It 'nennt Abgewähltes und was selbst zu erledigen ist' {
    $t = (@(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $true -Deselected @('Roblox', 'Spotify') -Notes @('AMD Chipset-Treiber -> amd.com')) | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match 'Abgewählt \(2\): Roblox, Spotify'
    $t | Should Match 'selbst erledigen:\n  - AMD Chipset-Treiber -> amd\.com'
    $text | Should Not Match 'Abgewählt|selbst erledigen'
  }
  It 'Abbrechen in der Auswahl: es wurde nichts installiert' {
    $t = (@(Get-SummaryLines -Items $items -PrereqRows $prereq -RebootNeeded $false -DryRun $false -LogPath 'x' -ProgramsStarted $false -Cancelled $true -CancelText 'Abgebrochen in der Auswahl.') | ForEach-Object { $_.Text }) -join "`n"
    $t | Should Match 'Abgebrochen in der Auswahl\.\nEs wurde kein Programm installiert\.'
    $t | Should Not Match 'Strg\+C|Nicht bearbeitet'
  }
}

Describe 'Get-InstallExitCode' {
  It '0, wenn alles geklappt hat (auch DryRun-geplant)' {
    $s = New-TestItems -Lines @('a.a', 'b.b', 'c.c') -Status @{ 'a.a' = 'Erfolgreich'; 'b.b' = 'Bereits installiert'; 'c.c' = 'Geplant (DryRun)' }
    Get-InstallExitCode -Items @($s.Items.Values) -Aborted $false | Should Be 0
  }
  It '2, wenn etwas fehlgeschlagen ist oder manuell noetig ist' {
    $s = New-TestItems -Lines @('a.a', 'b.b') -Status @{ 'a.a' = 'Erfolgreich'; 'b.b' = 'Manuell nötig' }
    Get-InstallExitCode -Items @($s.Items.Values) -Aborted $false | Should Be 2
  }
  It '1 bei Abbruch' {
    $s = New-TestItems -Lines @('a.a') -Status @{ 'a.a' = 'Erfolgreich' }
    Get-InstallExitCode -Items @($s.Items.Values) -Aborted $true | Should Be 1
  }
}

# ------------------------------------------------------------------ Einzelinstanz

Describe 'Enter-SingleInstance' {
  It 'belegt einen freien Mutex und gibt ihn wieder frei' {
    $name = 'Local\ReinstallScript_Test_' + [guid]::NewGuid().ToString('N')
    $m = Enter-SingleInstance -Name $name
    $m | Should Not BeNullOrEmpty
    Exit-SingleInstance -Mutex $m
    $m2 = Enter-SingleInstance -Name $name
    $m2 | Should Not BeNullOrEmpty
    Exit-SingleInstance -Mutex $m2
  }
  It 'liefert $null, wenn ein anderer Thread den Mutex haelt' {
    $name = 'Local\ReinstallScript_Test_' + [guid]::NewGuid().ToString('N')
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($n)
        $m = New-Object System.Threading.Mutex($false, $n)
        [void]$m.WaitOne()
        Start-Sleep -Seconds 4
        $m.ReleaseMutex(); $m.Dispose()
      }).AddArgument($name)
    $h = $ps.BeginInvoke()
    try {
      $deadline = [DateTime]::UtcNow.AddSeconds(3)
      $probe = $null
      while ([DateTime]::UtcNow -lt $deadline) {
        $probe = $null
        if ([System.Threading.Mutex]::TryOpenExisting($name, [ref]$probe)) { $probe.Dispose(); break }
        Start-Sleep -Milliseconds 50
      }
      Start-Sleep -Milliseconds 200
      Enter-SingleInstance -Name $name | Should BeNullOrEmpty
    } finally {
      [void]$ps.EndInvoke($h); $ps.Dispose()
    }
    $m = Enter-SingleInstance -Name $name
    $m | Should Not BeNullOrEmpty
    Exit-SingleInstance -Mutex $m
  }
}

Describe 'Enter-SingleInstance -Info (belegt oder Fehler?)' {
  It 'freier Mutex: Taken false, kein Fehler' {
    $name = 'Local\ReinstallScript_Test_' + [guid]::NewGuid().ToString('N')
    $info = @{}
    $m = Enter-SingleInstance -Name $name -Info $info
    $m | Should Not BeNullOrEmpty
    $info.Taken | Should Be $false
    $info.Error | Should BeNullOrEmpty
    Exit-SingleInstance -Mutex $m
  }
  It 'von einem anderen Thread gehalten: Taken true' {
    $name = 'Local\ReinstallScript_Test_' + [guid]::NewGuid().ToString('N')
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($n)
        $m = New-Object System.Threading.Mutex($false, $n)
        [void]$m.WaitOne()
        Start-Sleep -Seconds 4
        $m.ReleaseMutex(); $m.Dispose()
      }).AddArgument($name)
    $h = $ps.BeginInvoke()
    try {
      $deadline = [DateTime]::UtcNow.AddSeconds(3)
      $probe = $null
      while ([DateTime]::UtcNow -lt $deadline) {
        $probe = $null
        if ([System.Threading.Mutex]::TryOpenExisting($name, [ref]$probe)) { $probe.Dispose(); break }
        Start-Sleep -Milliseconds 50
      }
      Start-Sleep -Milliseconds 200
      $info = @{}
      Enter-SingleInstance -Name $name -Info $info | Should BeNullOrEmpty
      $info.Taken | Should Be $true
    } finally {
      [void]$ps.EndInvoke($h); $ps.Dispose()
    }
  }
  It 'Mutex nicht anlegbar (Name zu lang): Taken false und der echte Fehlertext' {
    $info = @{}
    Enter-SingleInstance -Name ('Local\' + ('x' * 400)) -Info $info | Should BeNullOrEmpty
    $info.Taken | Should Be $false
    $info.Error | Should Not BeNullOrEmpty
  }
}

Describe 'Get-SingleInstanceFailureText' {
  It 'belegt -> "läuft bereits"' {
    Get-SingleInstanceFailureText -Info @{ Taken = $true; Error = '' } | Should Match 'läuft bereits'
  }
  It 'nicht anlegbar -> klarer Fehler mit dem Grund, nicht "läuft bereits"' {
    $t = Get-SingleInstanceFailureText -Info @{ Taken = $false; Error = 'Der Zugriff auf den Pfad wurde verweigert' }
    $t | Should Match 'Einzelinstanz'
    $t | Should Match 'Zugriff auf den Pfad wurde verweigert'
    $t | Should Not Match 'läuft bereits'
  }
}

# ------------------------------------------------------------------ Dateien

Describe 'Install.ps1 und Start.bat (Dateien)' {
  $installPath = Join-Path $script:RepoRoot 'Install.ps1'
  $batPath = Join-Path $script:RepoRoot 'Start.bat'

  It 'Install.ps1 ist UTF-8 mit BOM und fehlerfrei parsebar' {
    $b = [IO.File]::ReadAllBytes($installPath)
    ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) | Should Be $true
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($installPath, [ref]$tokens, [ref]$errors)
    @($errors).Count | Should Be 0
  }
  It 'Start.bat hat keine BOM, nur CRLF und reicht die Argumente durch' {
    $b = [IO.File]::ReadAllBytes($batPath)
    ($b[0] -eq 0xEF -and $b[1] -eq 0xBB) | Should Be $false
    for ($i = 0; $i -lt $b.Length; $i++) {
      if ($b[$i] -eq 10) { ($i -gt 0 -and $b[$i - 1] -eq 13) | Should Be $true }
    }
    @($b | Where-Object { $_ -gt 127 }).Count | Should Be 0
    $t = [Text.Encoding]::ASCII.GetString($b)
    ([regex]::Matches($t, '%\*')).Count | Should BeGreaterThan 1
    $t | Should Match '-ExecutionPolicy Bypass -File "%~dp0Install\.ps1" %\*'
    $t | Should Match 'cd /d "%~dp0"'
  }
}

Describe 'Start.bat ohne entpackten Ordner' {
  # Nur Start.bat (bzw. ohne lib\) im Ordner: Meldung + pause (liest EOF) + Ende - erhoeht nie.
  $src = Join-Path $script:RepoRoot 'Start.bat'

  It 'meldet "entpacken", wenn Start.bat allein liegt (Pfad mit Leerzeichen)' {
    $dir = Join-Path $TestDrive 'Neuer Ordner (2)\Reinstall Script'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination $dir
    $r = Invoke-TestProcess -FilePath "$env:windir\System32\cmd.exe" -Arguments ('/c "{0}"' -f (Join-Path $dir 'Start.bat')) -TimeoutSec 30 -WorkingDirectory $TestDrive
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'entpacken'
    $r.ExitCode | Should Be 1
  }
  It 'meldet "entpacken", wenn lib\ fehlt' {
    $dir = Join-Path $TestDrive 'ohne lib'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination $dir
    [IO.File]::WriteAllText((Join-Path $dir 'Install.ps1'), "exit 0`r`n")
    $r = Invoke-TestProcess -FilePath "$env:windir\System32\cmd.exe" -Arguments ('/c "{0}"' -f (Join-Path $dir 'Start.bat')) -TimeoutSec 30
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'entpacken'
  }
}

Describe 'Start.bat mit -DryRun (keine Erhoehung)' {
  # Mit -DryRun startet Start.bat Install.ps1 direkt. Hier liegt statt der echten Install.ps1 eine Attrappe daneben,
  # die nur ihre Argumente ausgibt. Der Zweig ohne -DryRun (Erhoehung) wird nie ausgefuehrt: dort laeuft nur eine
  # Kopie, in der Admin-Pruefung und alle Startbefehle durch echo ersetzt sind.
  $src = Join-Path $script:RepoRoot 'Start.bat'

  function New-FakeInstallDir {
    param([string]$Name, [string]$BatText)
    $dir = Join-Path $TestDrive $Name
    New-Item -ItemType Directory -Path (Join-Path $dir 'lib') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'Start.bat'), $BatText, (New-Object Text.UTF8Encoding $false))
    [IO.File]::WriteAllText((Join-Path $dir 'Install.ps1'), "Write-Output ('FAKE-INSTALL: ' + (`$args -join '|'))`r`nexit 7`r`n", (New-Object Text.UTF8Encoding $true))
    return $dir
  }
  function Invoke-StartBat {
    param([string]$Dir, [string]$Arguments)
    return (Invoke-TestProcess -FilePath "$env:windir\System32\cmd.exe" -Arguments ('/c ""{0}" {1}"' -f (Join-Path $Dir 'Start.bat'), $Arguments) -TimeoutSec 60 -WorkingDirectory $TestDrive)
  }

  It 'startet Install.ps1 direkt (ohne Erhoehung) und reicht die Argumente samt Exit-Code durch' {
    $dir = New-FakeInstallDir -Name 'dry a' -BatText ([IO.File]::ReadAllText($src))
    $r = Invoke-StartBat -Dir $dir -Arguments '-DryRun'
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'FAKE-INSTALL: -DryRun'
    $r.ExitCode | Should Be 7
  }
  It 'erkennt -DryRun ohne Beachtung von Gross/Klein und zwischen anderen Argumenten' {
    $dir = New-FakeInstallDir -Name 'dry b' -BatText ([IO.File]::ReadAllText($src))
    $r = Invoke-StartBat -Dir $dir -Arguments '-ListFile "meine liste.txt" -DRYRUN -SkipPrereq'
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'FAKE-INSTALL: -ListFile\|meine liste\.txt\|-DRYRUN\|-SkipPrereq'
    $r.ExitCode | Should Be 7
    $r2 = Invoke-StartBat -Dir $dir -Arguments '-dryrun'
    $r2.Output | Should Match 'FAKE-INSTALL: -dryrun'
  }

  # Kopie ohne jede Wirkung: net session/fltmc scheitern immer ("nicht Administrator"), der Neustart als Admin und
  # der Start von Install.ps1 werden nur ausgegeben.
  $text = [IO.File]::ReadAllText($src)
  $lines = @($text -split "`r`n")
  $instr = New-Object System.Collections.ArrayList
  $replaced = @{ net = 0; flt = 0; elevate = 0; run = 0 }
  foreach ($l in $lines) {
    if ($l -match '^net session ') { [void]$instr.Add('cmd /c exit 1'); $replaced.net++ }
    elseif ($l -match '^fltmc ') { [void]$instr.Add('cmd /c exit 1'); $replaced.flt++ }
    elseif ($l -match '^powershell\.exe .*RunAs') { [void]$instr.Add('echo ELEVATE& cmd /c exit 0'); $replaced.elevate++ }
    elseif ($l -match '^powershell\.exe .*-File "%~dp0Install\.ps1"') { [void]$instr.Add('echo RUN %*'); $replaced.run++ }
    else { [void]$instr.Add($l) }
  }
  $instrText = $instr -join "`r`n"
  $instrSafe = ($replaced.net -eq 1 -and $replaced.flt -eq 1 -and $replaced.elevate -eq 1 -and $replaced.run -eq 1 -and $instrText -notmatch 'RunAs' -and $instrText -notmatch '(?im)^powershell')

  It 'Sicherheitsnetz: die Test-Kopie enthaelt keinen echten Start mehr' {
    $instrSafe | Should Be $true
  }
  It 'ohne -DryRun bleibt es beim Neustart als Administrator (nur ausgegeben)' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'instr a' -BatText $instrText
    $r = Invoke-StartBat -Dir $dir -Arguments '-ListFile liste.txt -SkipPrereq'
    $r.Output | Should Match 'ELEVATE'
    $r.Output | Should Not Match 'RUN '
  }
  It '"dryrun" in einem Dateinamen oder Pfad zaehlt nicht als Schalter' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'instr b' -BatText $instrText
    $r = Invoke-StartBat -Dir $dir -Arguments '-ListFile "dryrun und -DryRun.txt" -Retries 1'
    $r.Output | Should Match 'ELEVATE'
    $r.Output | Should Not Match 'RUN '
  }
  It 'mit -DryRun wird in der Test-Kopie direkt gestartet, ohne ELEVATE' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'instr c' -BatText $instrText
    $r = Invoke-StartBat -Dir $dir -Arguments '-SkipPrereq -DryRun'
    $r.Output | Should Match 'RUN -SkipPrereq -DryRun'
    $r.Output | Should Not Match 'ELEVATE'
  }
  It 'ohne Argumente: Neustart als Administrator (leeres %* bricht die Schleife nicht)' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'instr d' -BatText $instrText
    $r = Invoke-StartBat -Dir $dir -Arguments ''
    $r.Output | Should Match 'ELEVATE'
    $r.Output | Should Not Match 'unerwartet|unexpected'
  }

  # Startfehler von powershell.exe (nicht gefunden = 9009, Absturz beim Laden = NTSTATUS 0xC...) -> Meldung + pause, damit
  # das Fenster nicht einfach verschwindet. Die Test-Kopie liefert den Exit-Code nach dem (ausgegebenen) Start.
  function New-InstrTextWithExit {
    param([int]$Code)
    return ($instrText -replace '(?m)^echo RUN %\*\s*$', ('echo RUN %*& cmd /c exit {0}' -f $Code))
  }
  It 'Start.bat: Exit 9009 (powershell.exe nicht gefunden) -> Hinweis mit pause statt stillem Ende, Exit 1' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'fail a' -BatText (New-InstrTextWithExit 9009)
    $r = Invoke-StartBat -Dir $dir -Arguments '-DryRun'
    $r.TimedOut | Should Be $false
    $r.Output | Should Match 'RUN -DryRun'
    $r.Output | Should Match 'PowerShell konnte nicht gestartet werden'
    $r.Output | Should Match '9009'
    $r.Output | Should Match '(?i)(Press any key|Taste)'   # pause lief
    $r.ExitCode | Should Be 1
  }
  It 'Start.bat: Absturz beim Start (NTSTATUS -1073741515 = DLL fehlt) -> ebenfalls Hinweis mit pause' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    $dir = New-FakeInstallDir -Name 'fail b' -BatText (New-InstrTextWithExit -1073741515)
    $r = Invoke-StartBat -Dir $dir -Arguments '-DryRun'
    $r.Output | Should Match 'PowerShell konnte nicht gestartet werden'
    $r.Output | Should Match '(?i)(Press any key|Taste)'
    $r.ExitCode | Should Be 1
  }
  It 'Start.bat: normale Exit-Codes von Install.ps1 (0, 1, 7) werden ohne Hinweis und ohne pause durchgereicht' {
    if (-not $instrSafe) { throw 'Test-Kopie nicht sicher - nicht ausgefuehrt' }
    foreach ($code in 0, 1, 7) {
      $dir = New-FakeInstallDir -Name ('ok ' + $code) -BatText (New-InstrTextWithExit $code)
      $r = Invoke-StartBat -Dir $dir -Arguments '-DryRun'
      $r.Output | Should Not Match 'nicht gestartet'
      $r.Output | Should Not Match '(?i)(Press any key|Taste)'
      $r.ExitCode | Should Be $code
    }
  }
  It 'echtes Start.bat -DryRun ohne powershell.exe im PATH: Hinweis + pause statt stillem Ende (nichts wird gestartet)' {
    $dir = New-FakeInstallDir -Name 'nopath' -BatText ([IO.File]::ReadAllText($src))
    $empty = Join-Path $TestDrive 'leerer pfad'
    New-Item -ItemType Directory -Path $empty -Force | Out-Null
    $oldPath = $env:PATH
    try {
      $env:PATH = $empty
      $r = Invoke-StartBat -Dir $dir -Arguments '-DryRun'
    } finally { $env:PATH = $oldPath }
    $r.TimedOut | Should Be $false
    $r.Output | Should Not Match 'FAKE-INSTALL'
    $r.Output | Should Match 'PowerShell konnte nicht gestartet werden'
    $r.ExitCode | Should Be 1
  }
}

# ------------------------------------------------------------------ Ende zu Ende (DryRun, nichts wird veraendert)

# Ein echter, noch laufender Lauf haelt den globalen Mutex - dann lassen sich Install.ps1-Laeufe nicht pruefen
# (Ergebnis: uebersprungen/inconclusive statt rot).
$script:MutexProbe = Enter-SingleInstance -Name $Script:InstallMutexName
$script:MutexTaken = ($null -eq $script:MutexProbe)
if ($null -ne $script:MutexProbe) { Exit-SingleInstance -Mutex $script:MutexProbe }
$script:MutexMsg = 'Der globale Mutex Global\ReinstallScript_Install ist belegt (ein echter Install.ps1-Lauf ist noch offen) - Ende-zu-Ende-Test uebersprungen.'

Describe 'Install.ps1 -DryRun (Ende zu Ende mit Fake-Inventar)' {
  # Kopie in einen Ordner mit Leerzeichen; zz_Fake.ps1 ersetzt Werkzeugsuche und Inventar (kein winget export).
  $root = Join-Path $TestDrive 'Mein Desktop\Reinstall Script'
  New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Install.ps1') -Destination $root
  Copy-Item -Path (Join-Path $script:LibDir '*.ps1') -Destination (Join-Path $root 'lib')
  $fake = @'
function Find-WorkingWinget { return $null }
function Get-InstalledInventory {
  param($WingetPath, $ChocoPath, $ToolTimeoutSec)
  $Script:InstallCtx.State.Cancel = $true; $tick = & $Script:MainTick; $Script:InstallCtx.State.Cancel = $false
  Write-Host ('TICK=' + $tick)
  Write-Host ('PRIO=' + [Diagnostics.Process]::GetCurrentProcess().PriorityClass)
  $ids = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  [void]$ids.Add('7zip.7zip')
  [pscustomobject]@{ WingetIds = $ids; ArpNames = [string[]]@(); AppxNames = [string[]]@(); ChocoIds = (New-Object 'Collections.Generic.HashSet[string]') }
}
function Test-InstallerBusy { return $null }
'@
  [IO.File]::WriteAllText((Join-Path $root 'lib\zz_Fake.ps1'), $fake, (New-Object Text.UTF8Encoding $true))
  $listText = "7zip.7zip   # 7-Zip`r`nFoo.DoesNotExist`r`nNur Ein Name`r`n"
  [IO.File]::WriteAllText((Join-Path $root 'test liste.txt'), $listText, (New-Object Text.UTF8Encoding $false))
  $script_ = Join-Path $root 'Install.ps1'

  $r = $null
  if (-not $script:MutexTaken) {
    $r = Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -DryRun -SkipPrereq -ListFile "test liste.txt" -MaxParallel 99 -Retries 9' -f $script_) -TimeoutSec 180
  }

  It 'endet ohne Haengen mit Exit-Code 0' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Be 0
  }
  It 'zeigt bereits installierte und geplante Programme in der Zusammenfassung' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.Output | Should Match 'Bereits installiert \(1\): 7-Zip'
    $r.Output | Should Match 'Geplant \(DryRun\) \(2\)'
    $r.Output | Should Match 'Foo\.DoesNotExist'
    $r.Output | Should Match 'Nur Ein Name'
  }
  It 'lange Schritte im Hauptthread merken einen Abbruch (MainTick ist gesetzt)' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.Output | Should Match 'TICK=True'
  }
  It 'läuft mit etwas Vorrang' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.Output | Should Match 'PRIO=AboveNormal'
  }
  It 'schreibt das Log in den Script-Ordner und keine Fehlerliste' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    @(Get-ChildItem -LiteralPath (Join-Path $root 'logs') -Filter 'Install_*.log').Count | Should Be 1
    Test-Path -LiteralPath (Join-Path $root 'Programme_fehlgeschlagen.txt') | Should Be $false
  }
  It 'begrenzt MaxParallel und Retries und protokolliert die Parameter' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $log = Get-ChildItem -LiteralPath (Join-Path $root 'logs') -Filter 'Install_*.log' | Select-Object -First 1
    $t = [IO.File]::ReadAllText($log.FullName)
    $t | Should Match 'MaxParallel=10'
    $t | Should Match 'Retries=5'
    $t | Should Match 'DryRun=True'
  }
  It 'veraendert die Liste nicht' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    [IO.File]::ReadAllText((Join-Path $root 'test liste.txt')) | Should Be $listText
  }

  It 'schreibgeschützter Ordner: das Log liegt im Benutzerprofil, und die Ausgabe nennt es' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $ro = Join-Path $TestDrive 'nur lesen'
    Copy-Item -LiteralPath $root -Destination $ro -Recurse
    Remove-Item -LiteralPath (Join-Path $ro 'logs') -Recurse -Force
    $profileDir = Join-Path $TestDrive 'profil'
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    $old = $env:USERPROFILE
    & icacls.exe $ro /deny '*S-1-1-0:(OI)(CI)(WD,AD)' | Out-Null
    try {
      $env:USERPROFILE = $profileDir
      $r3 = Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -DryRun -SkipPrereq -ListFile "test liste.txt"' -f (Join-Path $ro 'Install.ps1')) -TimeoutSec 120
    } finally {
      $env:USERPROFILE = $old
      & icacls.exe $ro /remove:d '*S-1-1-0' | Out-Null
    }
    $r3.ExitCode | Should Be 0
    $log = [regex]::Match($r3.Output, 'Log: (.+?\.log)').Groups[1].Value
    $log | Should Match ([regex]::Escape((Join-Path $profileDir 'Reinstall-Script\logs')))
    Test-Path -LiteralPath $log | Should Be $true
    $r3.Output | Should Match 'nicht beschreibbar'
  }
  It 'eingeschränktes PowerShell (Sicherheitsrichtlinie): klare Meldung statt rätselhafter Fehler' {
    $cmd = '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''; & ''{0}'' -DryRun -SkipPrereq; exit $LASTEXITCODE' -f $script_
    $r4 = Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -Command "{0}"' -f $cmd) -TimeoutSec 60
    $r4.TimedOut | Should Be $false
    $r4.ExitCode | Should Be 1
    $r4.Output | Should Match 'PowerShell-Skripte auf diesem PC nur'   # Umlaute kommen hier in der Zeichentabelle der Konsole
    $r4.Output | Should Not Match 'Unerwarteter Fehler'
  }
  It 'meldet eine fehlende Liste klar und endet mit 1' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r2 = Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -DryRun -SkipPrereq -ListFile "gibt es nicht.txt"' -f $script_) -TimeoutSec 120
    $r2.TimedOut | Should Be $false
    $r2.ExitCode | Should Be 1
    $r2.Output | Should Match 'nicht gefunden'
  }
}

Describe 'Install.ps1 -DryRun: kritisches Item in Phase 0 stoppt den Lauf' {
  # zz_Fake.ps1 meldet "Speicherplatz" als kritisch gescheitert. Erwartung: Exit-Code 1, Grund in der Zusammenfassung,
  # kein Inventar, kein Programm-Batch (die Fake-Funktionen dafuer schreiben eine Markerdatei, wenn sie laufen).
  $root = Join-Path $TestDrive 'Kritisch Test\Reinstall Script'
  New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Install.ps1') -Destination $root
  Copy-Item -Path (Join-Path $script:LibDir '*.ps1') -Destination (Join-Path $root 'lib')
  $marker = Join-Path $root 'MARKER_inventar.txt'
  $fake = @'
function Find-WorkingWinget { return $null }
function Test-FreeSpace {
  New-PrereqItem -Name 'Speicherplatz' -Status 'Fehlgeschlagen' -Critical $true -Progress 100 -Message 'Nur 1 GB frei (Test)'
}
function Get-InstalledInventory {
  param($WingetPath, $ChocoPath, $ToolTimeoutSec)
  [IO.File]::WriteAllText('__MARKER__', 'inventar gelesen')
  return $null
}
function Invoke-Run { param($State, $Keys, $MaxParallel, $Retries, $Render) [IO.File]::WriteAllText('__MARKER__', 'batch gestartet') }
function Test-InstallerBusy { return $null }
'@
  $fake = $fake.Replace('__MARKER__', $marker)
  [IO.File]::WriteAllText((Join-Path $root 'lib\zz_Fake.ps1'), $fake, (New-Object Text.UTF8Encoding $true))
  [IO.File]::WriteAllText((Join-Path $root 'liste.txt'), "7zip.7zip   # 7-Zip`r`nFoo.DoesNotExist`r`n", (New-Object Text.UTF8Encoding $false))
  $script_ = Join-Path $root 'Install.ps1'
  $r = $null
  if (-not $script:MutexTaken) {
    $r = Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -DryRun -ListFile liste.txt' -f $script_) -TimeoutSec 180
  }

  It 'endet mit Exit-Code 1 ohne Haengen' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.TimedOut | Should Be $false
    $r.ExitCode | Should Be 1
  }
  It 'nennt den Grund und was zu tun ist' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r.Output | Should Match 'Abbruch: Speicherplatz: Nur 1 GB frei'
    $r.Output | Should Match 'Bitte die Ursache beheben'
  }
  It 'liest kein Inventar und startet keinen Programm-Batch' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    Test-Path -LiteralPath $marker | Should Be $false
    $r.Output | Should Not Match 'Geplant \(DryRun\)'
    $r.Output | Should Not Match 'Inventar'
    Test-Path -LiteralPath (Join-Path $root 'Programme_fehlgeschlagen.txt') | Should Be $false
  }
}

Describe 'Install.ps1 -DryRun mit fester Liste: Auswahl, Abbruch, ohne Rückfrage' {
  # Drei Programme statt der 45, 7-Zip gilt als installiert. Statt des Fensters antwortet eine Attrappe (Umgebungsvariable
  # RS_TEST_WAHL); ist sie leer, darf niemand gefragt werden.
  $root = Join-Path $TestDrive 'Auswahl Test\Reinstall Script'
  New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Install.ps1') -Destination $root
  Copy-Item -Path (Join-Path $script:LibDir '*.ps1') -Destination (Join-Path $root 'lib')
  $fake = @'
function Find-WorkingWinget { return $null }
function Get-BuiltInPrograms { ConvertTo-ProgramList -Lines @('# === Eins ===', '7zip.7zip   # 7-Zip', 'Foo.DoesNotExist   # Foo', '# === Zwei ===', 'Bar.DoesNotExist   # Bar') }
function Get-InstalledInventory {
  param($WingetPath, $ChocoPath, $ToolTimeoutSec)
  Write-Host 'INVENTAR'
  $ids = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  [void]$ids.Add('7zip.7zip')
  [pscustomobject]@{ WingetIds = $ids; ArpNames = [string[]]@(); AppxNames = [string[]]@(); ChocoIds = (New-Object 'Collections.Generic.HashSet[string]') }
}
function Test-InstallerBusy { return $null }
if ($env:RS_TEST_WAHL) { function Test-InteractiveConsole { return $true } }
function Invoke-ProgramSelection {
  param($Entries, $OnTick, $BeforeConsole)
  Write-Host ('GEFRAGT=' + ((@($Entries) | ForEach-Object { '{0}/{1}/{2}' -f $_.Name, $_.Category, $_.Installed }) -join ','))
  if ($env:RS_TEST_WAHL -eq 'abbruch') { return @{ Action = 'Cancel'; Keys = [string[]]@(); Via = 'Fenster' } }
  return @{ Action = 'Install'; Keys = [string[]]@($env:RS_TEST_WAHL); Via = 'Fenster' }
}
'@
  [IO.File]::WriteAllText((Join-Path $root 'lib\zz_Fake.ps1'), $fake, (New-Object Text.UTF8Encoding $true))
  $failed = Join-Path $root 'Programme_fehlgeschlagen.txt'
  function Invoke-ChoiceRun {
    param([string]$Choice, [string]$More = '')
    $env:RS_TEST_WAHL = $Choice
    try { Invoke-TestProcess -FilePath $script:PsExe -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -DryRun -SkipPrereq {1}' -f (Join-Path $root 'Install.ps1'), $More) -TimeoutSec 120 }
    finally { $env:RS_TEST_WAHL = $null }
  }

  It 'nur Ausgewähltes ist geplant, das Inventar wird genau einmal gelesen, die Hinweise stehen am Ende' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    $r = Invoke-ChoiceRun -Choice 'foo.doesnotexist'
    $r.ExitCode | Should Be 0
    $r.Output | Should Match 'GEFRAGT=7-Zip/Eins/True,Foo/Eins/False,Bar/Zwei/False'
    ([regex]::Matches($r.Output, '(?m)^INVENTAR')).Count | Should Be 1
    $r.Output | Should Match 'Bereits installiert \(1\): 7-Zip'
    $r.Output | Should Match 'Geplant \(DryRun\) \(1\): Foo'
    $r.Output | Should Match 'Abgewählt \(1\): Bar'
    $r.Output | Should Match 'NVIDIA App \+ Grafiktreiber'
  }
  It 'Abbrechen: Exit-Code 1, nichts geplant, eine alte Fehlerliste bleibt liegen' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    [IO.File]::WriteAllText($failed, 'alt')
    $r = Invoke-ChoiceRun -Choice 'abbruch'
    $r.ExitCode | Should Be 1
    $r.Output | Should Match 'Abgebrochen in der Auswahl\.'
    $r.Output | Should Match 'Es wurde kein Programm installiert\.'
    $r.Output | Should Not Match 'Geplant \(DryRun\)|NVIDIA App'
    [IO.File]::ReadAllText($failed) | Should Be 'alt'
    Remove-Item -LiteralPath $failed
  }
  foreach ($case in @(@{ Name = '-NoGui'; Choice = 'foo.doesnotexist'; More = '-NoGui' }, @{ Name = 'umgeleitete Eingabe'; Choice = ''; More = '' })) {
    It "$($case.Name): keine Frage, alles geplant, kein Hängen" {
      if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
      $r = Invoke-ChoiceRun -Choice $case.Choice -More $case.More
      $r.TimedOut | Should Be $false
      $r.ExitCode | Should Be 0
      $r.Output | Should Not Match 'GEFRAGT'
      $r.Output | Should Match 'Geplant \(DryRun\) \(2\): Foo.*, Bar'
    }
  }
  It '-ListFile: keine Frage und keine Hinweise' {
    if ($script:MutexTaken) { Set-TestInconclusive $script:MutexMsg; return }
    [IO.File]::WriteAllText((Join-Path $root 'Liste.txt'), "Foo.DoesNotExist`r`n")
    $r = Invoke-ChoiceRun -Choice 'foo.doesnotexist' -More '-ListFile Liste.txt'
    $r.ExitCode | Should Be 0
    $r.Output | Should Not Match 'GEFRAGT|NVIDIA App'
  }
}
