# Common.ps1 - Status-Konstanten, Log, Hilfsfunktionen (Prozess mit Timeout, als normaler Benutzer ausfuehren)
# Wird vom Hauptthread UND von den Runspaces per Dot-Sourcing geladen. Keine Abhaengigkeit von Variablen,
# die anderswo gesetzt werden (der Logpfad steht deshalb zusaetzlich in $env:REINSTALL_LOG).

$Script:StatusTerminal = @('Erfolgreich', 'Bereits installiert', 'Fehlgeschlagen', 'Manuell nötig', 'Geplant (DryRun)')
$Script:StatusActive   = @('Prüfe', 'Lädt herunter', 'Installiert gerade')

function Get-ShortName {
  # Name fuer Anzeige und Fenster: ohne den Zusatz hinter " – " (VALORANT (EU) – bringt Riot Client + Vanguard mit)
  param([AllowNull()][AllowEmptyString()][string]$Name)
  return (([string]$Name) -split ' – ', 2)[0].Trim()
}

# ---------------------------------------------------------------- Log

function Initialize-Log {
  <# Legt <Directory>\Install_yyyyMMdd_HHmmss.log an, setzt $env:REINSTALL_LOG und gibt den Pfad zurueck. #>
  param([Parameter(Mandatory)][string]$Directory)
  if (-not (Test-Path -LiteralPath $Directory)) { New-Item -ItemType Directory -Path $Directory -Force | Out-Null }
  $path = Join-Path $Directory ('Install_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
  $env:REINSTALL_LOG = $path
  Write-Log -Message 'Log gestartet'
  return $path
}

function Write-Log {
  <# Haengt eine Zeile an das Log (Pfad aus $env:REINSTALL_LOG). Thread-sicher ueber den Mutex Local\ReinstallScriptLog.
     Wirft nie: ein Logfehler darf die Installation nicht stoeren. #>
  param(
    [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
    [ValidateSet('Info', 'Warn', 'Error')][string]$Level = 'Info'
  )
  $path = $env:REINSTALL_LOG
  if ([string]::IsNullOrEmpty($path)) { return }
  $tag = switch ($Level) { 'Warn' { 'WARN ' } 'Error' { 'ERROR' } default { 'INFO ' } }
  $line = '{0:yyyy-MM-dd HH:mm:ss.fff} [{1}] {2}{3}' -f (Get-Date), $tag, $Message, [Environment]::NewLine
  $mutex = $null
  $locked = $false
  try {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\ReinstallScriptLog')
    try { $locked = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
    # AppendAllText schreibt bei neuer/leerer Datei die BOM, danach nicht mehr
    [System.IO.File]::AppendAllText($path, $line, (New-Object System.Text.UTF8Encoding $true))
  } catch {
    # bewusst verschluckt
  } finally {
    if ($mutex) {
      if ($locked) { try { $mutex.ReleaseMutex() } catch { } }
      $mutex.Dispose()
    }
  }
}

function Format-ToolOutput {
  # Programmausgabe fuers Log: eine Zeile, ohne Leerzeilen und ohne die Zeichen, mit denen winget seinen Fortschritt malt.
  # Fehler eines PowerShell-Unterprozesses kommen als XML (CLIXML): davon nur den Text.
  param([AllowNull()][AllowEmptyString()][string]$Text)
  $Text = [regex]::Replace($Text, '(?s)#< CLIXML\s*<Objs .*?</Objs>', {
      param($m)
      $parts = foreach ($s in [regex]::Matches($m.Value, '(?s)<S S="Error">(.*?)</S>')) { $s.Groups[1].Value }
      [Net.WebUtility]::HtmlDecode($parts -join '').Replace('_x000D__x000A_', "`n")
    })
  return (@($Text -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '[\p{L}\p{N}]' -and $_ -notmatch '[\u2580-\u259F]' }) -join ' | ')
}

# ---------------------------------------------------------------- Prozess mit Timeout

function Invoke-MainTick {
  <# Lebenszeichen waehrend langer Schritte im Hauptthread (Voraussetzungen, Inventar): ruft hoechstens alle 200 ms
     $Script:MainTick auf (setzt Install.ps1: Anzeige neu zeichnen, Strg+C pruefen). $true = abbrechen. In den Runspaces der
     Engine ist nichts gesetzt -> $false. Wirft nie. #>
  if ($null -eq $Script:MainTick) { return $false }
  $now = [DateTime]::UtcNow
  if ($null -ne $Script:MainTickLast -and [Math]::Abs(($now - $Script:MainTickLast).TotalMilliseconds) -lt 200) { return $false }
  $Script:MainTickLast = $now
  try { return [bool](& $Script:MainTick) } catch { return $false }
}

function Wait-MainTick {
  # Pause im Hauptthread, waehrend der die Anzeige weiterlaeuft. $true = abbrechen (Strg+C).
  param([int]$Seconds)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    if (Invoke-MainTick) { return $true }
    Start-Sleep -Milliseconds 100
  }
  return $false
}

function Set-ReaderThreadReserve {
  <# Jedes laufende Programm belegt zwei Threads (Ausgabe und Fehlerausgabe lesen). Sofort bereit hält .NET nur so viele, wie der
     PC Kerne hat, weitere kommen erst nach und nach. Auf PCs mit 2 oder 4 Kernen ginge während der Downloads sonst die
     Ausgabe weiterer winget-Aufrufe verloren (leer trotz Exit-Code 0). Gilt für den ganzen Prozess. #>
  $worker = 0; $io = 0
  [Threading.ThreadPool]::GetMinThreads([ref]$worker, [ref]$io)
  if ($worker -lt 64) { [void][Threading.ThreadPool]::SetMinThreads(64, $io) }
}
Set-ReaderThreadReserve

function Invoke-ProcessWithTimeout {
  <# Startet einen Prozess, liest stdout+stderr zeilenweise (optional an -OnOutputLine) und beendet bei Timeout
     den ganzen Prozessbaum (taskkill /T /F). TimeoutSec <= 0 heisst: kein Timeout. -OnTick wird etwa jede Sekunde aufgerufen;
     liefert es $true ("es geht voran"), beginnt die Frist von vorn. Abbruch im Hauptthread: siehe Invoke-MainTick.
     Rueckgabe: @{ ExitCode; TimedOut; Output }. Wirft nicht; ein nicht startbarer Prozess liefert ExitCode -1. #>
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [string]$Arguments = '',
    [int]$TimeoutSec = 0,
    [scriptblock]$OnOutputLine,
    [scriptblock]$OnTick
  )
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = $Arguments
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true

  $sb = New-Object System.Text.StringBuilder
  $p = $null
  try {
    $p = [System.Diagnostics.Process]::Start($psi)
  } catch {
    return @{ ExitCode = -1; TimedOut = $false; Output = $_.Exception.Message }
  }
  try { $p.StandardInput.Close() } catch { }   # Installer, die auf stdin warten, sofort mit EOF bedienen

  $streams = @(
    @{ Reader = $p.StandardOutput; Task = $null; Done = $false },
    @{ Reader = $p.StandardError;  Task = $null; Done = $false }
  )
  $deadline = $null
  if ($TimeoutSec -gt 0) { $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec) }
  $timedOut = $false
  $lastProgress = $lastTick = $lastPass = [DateTime]::UtcNow
  $exitSeen = $null
  $drainCapSec = 5   # hoechstens so lange nach Prozessende noch auf Ausgabe warten

  while ($true) {
    $progress = $false
    foreach ($s in $streams) {
      if ($s.Done) { continue }
      if ($null -eq $s.Task) { $s.Task = $s.Reader.ReadLineAsync() }
      if (-not $s.Task.IsCompleted) { continue }
      $line = $null
      try { $line = $s.Task.Result } catch { $s.Done = $true; continue }
      if ($null -eq $line) { $s.Done = $true; continue }   # EOF
      $s.Task = $null
      $progress = $true
      [void]$sb.AppendLine($line)
      if ($OnOutputLine) { try { & $OnOutputLine $line } catch { } }
    }
    $now = [DateTime]::UtcNow
    if ($progress) { $lastProgress = $now }

    $bothDone = $streams[0].Done -and $streams[1].Done
    if ($p.HasExited) {
      # Prozess fertig: Rest der Ausgabe bis EOF abholen. Die Wartezeit beginnt erst ab dem beobachteten Ende
      # ($exitSeen), nicht ab der letzten Ausgabezeile. Haelt ein Enkelprozess die Pipe offen, geben wir nach
      # 1 s Ruhe (seit Ende bzw. letzter Zeile) auf, spaetestens aber nach $drainCapSec Sekunden seit Ende.
      # Stand der ganze PC zwischendurch still (überlastet), zählt das nicht: auch die Leser standen still.
      if ($null -eq $exitSeen -or ($now - $lastPass).TotalSeconds -gt 0.5) { $exitSeen = $now }
      $quietSince = if ($lastProgress -gt $exitSeen) { $lastProgress } else { $exitSeen }
      if ($bothDone -or (($now - $quietSince).TotalSeconds -gt 1) -or (($now - $exitSeen).TotalSeconds -gt $drainCapSec)) { break }
      if ($null -ne $deadline -and $now -gt $deadline) { break }   # Timeout gilt auch nach dem Prozessende
    } else {
      if ($OnTick -and ($now - $lastTick).TotalSeconds -ge 1) {
        $lastTick = $now
        $alive = $false
        try { $alive = [bool](& $OnTick) } catch { }
        if ($alive -and $null -ne $deadline) { $deadline = $now.AddSeconds($TimeoutSec) }
      }
      $timedOut = ($null -ne $deadline -and $now -gt $deadline)
      if ($timedOut -or (Invoke-MainTick)) {
        try { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null } catch { }
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        break
      }
    }
    $lastPass = $now
    if (-not $progress) { Start-Sleep -Milliseconds 25 }
  }

  $exit = -1
  try {
    [void]$p.WaitForExit(5000)
    if (-not $timedOut -and $p.HasExited) { $exit = $p.ExitCode }
  } catch { }
  try { $p.Dispose() } catch { }
  return @{ ExitCode = $exit; TimedOut = $timedOut; Output = $sb.ToString() }
}

# ---------------------------------------------------------------- Als normaler Benutzer ausfuehren

function New-LimitedUserWrapperScript {
  <# Baut den Text des kleinen Wrapper-Skripts, das die geplante Aufgabe ausfuehrt: startet das Programm, wartet und
     schreibt den Exit-Code in -ExitCodeFile. Eigene Funktion, damit sie ohne Systemzustand testbar ist.
     Kein Start-Process -Wait: das wartet auch auf das Programm, das der Installer am Ende startet (Discord, Riot Client). #>
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [string]$Arguments = '',
    [Parameter(Mandatory)][string]$ExitCodeFile
  )
  $q = { param($s) "'" + ($s -replace "'", "''") + "'" }
  $lines = @(
    "`$code = -1",
    'try {',
    ("  `$sp = @{{ FilePath = {0}; PassThru = `$true }}" -f (& $q $FilePath)),
    $(if ($Arguments) { ("  `$sp.ArgumentList = {0}" -f (& $q $Arguments)) } else { '' }),
    # winget teilt sich die versteckte Konsole des Wrappers. In einem eigenen Fenster hielte ein Klick (Markieren) es an.
    # Nicht fuer Installer: Ohne neues Fenster koennen sie keine Rechteabfrage ausloesen.
    $(if ((Split-Path -Leaf $FilePath) -ieq 'winget.exe') { '  $sp.NoNewWindow = $true' } else { '' }),
    '  $p = Start-Process @sp',
    '  $null = $p.Handle   # sonst fehlt spaeter der Exit-Code',
    '  $p.WaitForExit()',
    '  $code = $p.ExitCode',
    '} catch { $code = -1 }',
    ("[System.IO.File]::WriteAllText({0}, [string]`$code)" -f (& $q $ExitCodeFile))
  )
  return ($lines -join "`r`n") + "`r`n"
}

function Get-InteractiveUserName {
  # Der am PC angemeldete Benutzer. Bei Fernzugriff (RDP) nennt Windows ihn hier nicht - dann der eigene.
  $user = $null
  try { $user = [string](Get-CimInstance Win32_ComputerSystem).UserName } catch { }
  if ([string]::IsNullOrEmpty($user)) { $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name }
  return $user
}

function Stop-LimitedUserProcess {
  <# Beendet, was die geplante Aufgabe von Invoke-AsLimitedUser gestartet hat: Wrapper, winget, Installer. Immer VOR
     Stop-ScheduledTask/Unregister-ScheduledTask: Auf Windows 11 (winget 1.30) beendet das nur den Wrapper, danach sind
     seine Kinder verwaist und nicht mehr zu finden - und ein uebriges winget laesst jedes weitere "winget install" warten. Wirft nie. #>
  param([Parameter(Mandatory)][string]$TaskName)
  try {
    $id = $TaskName -replace '^ReinstallScript-', ''
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*\limited-$id\run.ps1*" } |
      ForEach-Object { & taskkill.exe /T /F /PID $_.ProcessId 2>&1 | Out-Null }
  } catch { }
}

function Invoke-AsLimitedUser {
  <# Fuehrt ein Programm als der angemeldete (nicht erhoehte) Benutzer aus: einmalige geplante Aufgabe mit
     LogonType Interactive und RunLevel Limited. Der Exit-Code kommt ueber eine Datei im Temp-Ordner zurueck.
     Die Aufgabe wird immer wieder entfernt. Rueckgabe: @{ ExitCode; TimedOut } (bei Fehlern zusaetzlich Error). #>
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [string]$Arguments = '',
    [int]$TimeoutSec = 600
  )
  $user = Get-InteractiveUserName
  $id = [guid]::NewGuid().ToString('N')
  $dir = Join-Path (Join-Path $env:TEMP 'ReinstallScript') ('limited-' + $id)
  $wrapper = Join-Path $dir 'run.ps1'
  $exitFile = Join-Path $dir 'exitcode.txt'
  $taskName = 'ReinstallScript-' + $id
  $registered = $false
  $result = $null
  try {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # Der eingeschraenkte Benutzer muss Wrapper lesen und Exit-Code schreiben koennen (Temp gehoert evtl. einem anderen Admin)
    try { & icacls.exe $dir /grant ('{0}:(OI)(CI)M' -f $user) 2>&1 | Out-Null } catch { }
    $script = New-LimitedUserWrapperScript -FilePath $FilePath -Arguments $Arguments -ExitCodeFile $exitFile
    [System.IO.File]::WriteAllText($wrapper, $script, (New-Object System.Text.UTF8Encoding $true))

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $wrapper)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    # Priority 5 = normal. Vorgabe ist 7 (niedrig): Auf ausgelasteten PCs kaeme der Installer dann kaum dran
    $settings = New-ScheduledTaskSettingsSet -Priority 5 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Seconds ($TimeoutSec + 120))
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    $registered = $true
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $notRunningSince = $null
    while ($null -eq $result) {
      if (Test-Path -LiteralPath $exitFile) {
        $txt = $null
        try { $txt = (Get-Content -LiteralPath $exitFile -Raw -ErrorAction Stop).Trim() } catch { }
        $n = 0
        if ($txt -and [int]::TryParse($txt, [ref]$n)) { $result = @{ ExitCode = $n; TimedOut = $false }; break }
      }
      $now = [DateTime]::UtcNow
      if ($now -gt $deadline) { $result = @{ ExitCode = -1; TimedOut = $true }; break }   # beendet wird im finally
      # Aufgabe laeuft nicht mehr, aber es gibt keinen Exit-Code -> Wrapper ist gestorben
      $state = $null
      try { $state = (Get-ScheduledTask -TaskName $taskName -ErrorAction Stop).State } catch { }
      if ($state -eq 'Running' -or $state -eq 'Queued') { $notRunningSince = $null }
      elseif ($null -eq $notRunningSince) { $notRunningSince = $now }
      elseif (($now - $notRunningSince).TotalSeconds -gt 10 -and -not (Test-Path -LiteralPath $exitFile)) {
        $result = @{ ExitCode = -1; TimedOut = $false; Error = 'Aufgabe beendet, aber kein Exit-Code geschrieben' }
        break
      }
      Start-Sleep -Milliseconds 500
    }
  } catch {
    $result = @{ ExitCode = -1; TimedOut = $false; Error = $_.Exception.Message }
  } finally {
    if ($registered) {
      # Zeitlimit oder Strg+C (dann gibt es noch kein Ergebnis): nichts darf weiterlaufen
      if ($null -eq $result -or $result.TimedOut) {
        Stop-LimitedUserProcess -TaskName $taskName
        try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
      }
      try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    }
    try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
  }
  return $result
}
