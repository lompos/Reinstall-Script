<#
.SYNOPSIS
    Installiert auf einem frischen Windows 10/11 die Programme aus der festen Liste (lib\Programme.ps1).
.DESCRIPTION
    Einstieg des Reinstall-Scripts (Start per Doppelklick auf Start.bat): Parameter, Adminrechte, Einzelinstanz,
    Phase 0 (Voraussetzungen) mit Live-Anzeige, Inventar ("schon installiert?"), Fenster zum Abwaehlen, Laufzeiten,
    alle Programme (parallele Downloads, serielle Installation, Wiederholungen), Zusammenfassung, Log und
    Programme_fehlgeschlagen.txt. Die Logik liegt in lib\*.ps1.
    Exit-Codes: 0 = alles erledigt (im DryRun: alles geplant), 1 = Abbruch (Voraussetzung, Liste, Strg+C,
    Fenster, laeuft schon, keine Adminrechte), 2 = fertig, aber Programme fehlgeschlagen bzw. manuell noetig.
    Wird die Datei per Dot-Sourcing geladen (Tests), laeuft nichts - es werden nur die Funktionen definiert.
.PARAMETER ListFile
    Andere Programmliste statt der festen, z. B. Programme_fehlgeschlagen.txt. Das Auswahlfenster entfaellt dann.
    Ein relativer Pfad gilt relativ zum Script-Ordner.
.PARAMETER NoGui
    Kein Auswahlfenster und keine Rueckfrage: Es wird alles installiert, was in der Liste steht.
.PARAMETER MaxParallel
    Gleichzeitige Downloads (1..10, Standard 5). Installationen laufen immer nacheinander.
.PARAMETER Retries
    Automatische Wiederholungen fehlgeschlagener Programme (0..5, Standard 2).
.PARAMETER DryRun
    Nur pruefen und anzeigen, was passieren wuerde: keine Installation, keine Downloads, keine Zeit-Synchronisation,
    keine Einrichtung von winget/Chocolatey. Laeuft auch ohne Adminrechte. Das Log wird geschrieben.
.PARAMETER SkipPrereq
    Phase 0 (Pruefungen und Einrichtung) ueberspringen; winget/Chocolatey werden nur gesucht, nichts wird
    eingerichtet. Laufzeiten aus der Liste werden trotzdem zuerst installiert.
#>
[CmdletBinding()]
param(
  [string]$ListFile = '',
  [int]$MaxParallel = 5,
  [int]$Retries = 2,
  [switch]$DryRun,
  [switch]$SkipPrereq,
  [switch]$NoGui
)

$Script:InstallMutexName = 'Global\ReinstallScript_Install'
$Script:InstallLibNames = @('Common.ps1', 'Programme.ps1', 'ProgramList.ps1', 'Auswahl.ps1', 'Ui.ps1', 'Detect.ps1', 'Methods.ps1', 'Prereq.ps1', 'Engine.ps1')
$Script:InstallCtx = $null   # Anzeige-Kontext (PrereqRows, Plain, DryRun, Phase, StartTime, Clock, Laufzeiten-Zeile)
$Script:InstallQuickEdit = $null   # Ergebnis von Disable-ConsoleQuickEdit (Restore im finally von Invoke-InstallMain)
$Script:ConsoleApiLoaded = $false

# ================================================================ Reine Hilfsfunktionen (getestet)

function Resolve-ListFilePath {
  # Relativer Pfad -> gegen den Script-Ordner (nie gegen das Arbeitsverzeichnis); leer -> '' = feste Programmliste
  param([AllowNull()][AllowEmptyString()][string]$ListFile, [Parameter(Mandatory)][string]$ScriptDir)
  if ([string]::IsNullOrWhiteSpace($ListFile)) { return '' }
  $ListFile = $ListFile.Trim().Trim('"')
  if (-not [IO.Path]::IsPathRooted($ListFile)) { $ListFile = Join-Path $ScriptDir $ListFile }
  return [IO.Path]::GetFullPath($ListFile)
}

function Limit-IntRange {
  param([int]$Value, [int]$Min, [int]$Max)
  if ($Value -lt $Min) { return $Min }
  if ($Value -gt $Max) { return $Max }
  return $Value
}

function Test-ElevationNeeded {
  # Neu als Administrator starten nur ohne Adminrechte und ohne -DryRun (DryRun aendert nichts, braucht also keine)
  param([bool]$IsAdmin, [bool]$DryRun)
  return (-not $IsAdmin -and -not $DryRun)
}

function ConvertTo-ArgumentToken {
  <# Ein Argument fuer eine Windows-Befehlszeile (Regeln von CommandLineToArgvW, gelten auch fuer powershell.exe -File):
     ohne Leerraum/Anfuehrungszeichen unveraendert, sonst in "..." mit \" und verdoppelten Backslashes davor. #>
  param([Parameter(Position = 0)][AllowNull()][AllowEmptyString()][string]$Value)
  if ($null -eq $Value) { $Value = '' }
  if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  $bs = 0
  foreach ($ch in $Value.ToCharArray()) {
    if ($ch -eq [char]'\') { $bs++; continue }
    if ($ch -eq [char]'"') {
      [void]$sb.Append([char]'\', (2 * $bs + 1)); [void]$sb.Append([char]'"'); $bs = 0
      continue
    }
    if ($bs -gt 0) { [void]$sb.Append([char]'\', $bs); $bs = 0 }
    [void]$sb.Append($ch)
  }
  if ($bs -gt 0) { [void]$sb.Append([char]'\', (2 * $bs)) }
  [void]$sb.Append('"')
  return $sb.ToString()
}

function Get-ElevationArguments {
  # Befehlszeile fuer den erhoehten Neustart: powershell.exe <das hier>
  param(
    [Parameter(Mandatory)][string]$ScriptPath,
    [AllowNull()][AllowEmptyString()][string]$ListFile,
    [int]$MaxParallel = 5,
    [int]$Retries = 2,
    [switch]$DryRun,
    [switch]$SkipPrereq,
    [switch]$NoGui
  )
  $parts = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-ArgumentToken $ScriptPath))
  if ($ListFile) { $parts += @('-ListFile', (ConvertTo-ArgumentToken $ListFile)) }
  $parts += @('-MaxParallel', [string]$MaxParallel, '-Retries', [string]$Retries)
  if ($DryRun) { $parts += '-DryRun' }
  if ($SkipPrereq) { $parts += '-SkipPrereq' }
  if ($NoGui) { $parts += '-NoGui' }
  return ($parts -join ' ')
}

function Test-ChocoNeeded {
  # Chocolatey in Phase 0 einrichten nur, wenn winget fehlt oder ein Programm ausdruecklich choco: hat
  param([AllowNull()][AllowEmptyString()][string]$WingetPath, [AllowNull()][AllowEmptyCollection()][object[]]$Programs)
  if ([string]::IsNullOrWhiteSpace($WingetPath)) { return $true }
  foreach ($p in @($Programs)) {
    if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.ChocoId)) { return $true }
  }
  return $false
}

function ConvertTo-DryRunSystemItem {
  # Im DryRun sind fehlende Adminrechte kein Abbruchgrund, nur ein Hinweis fuer den echten Lauf
  param([Parameter(Mandatory)][hashtable]$Item, [bool]$IsAdmin)
  if ($IsAdmin -or [string]$Item.Name -ne 'System' -or -not [bool]$Item.Critical -or [string]$Item.Status -ne 'Fehlgeschlagen') { return $Item }
  $info = (([string]$Item.Message) -split ' – ', 2)[0].Trim()
  $copy = $Item.Clone()
  $copy.Status = 'Manuell nötig'
  $copy.Critical = $false
  $copy.Message = 'Warnung: Adminrechte fehlen – im echten Lauf nötig'
  if ($info) { $copy.Message += ' (' + $info + ')' }
  return $copy
}

function Get-RunCounts {
  # Kopfzeile: fertig (Endstatus), gesamt, Fehler (Fehlgeschlagen, Manuell nötig, Wiederholung geplant)
  param([AllowNull()][AllowEmptyCollection()][object[]]$Items)
  $done = 0; $failed = 0; $total = 0
  foreach ($it in @($Items)) {
    if ($null -eq $it) { continue }
    $total++
    $st = [string]$it.Status
    if ($Script:StatusTerminal -contains $st) { $done++ }
    if ($st -eq 'Fehlgeschlagen' -or $st -eq 'Manuell nötig' -or $st -eq 'Wiederholung geplant') { $failed++ }
  }
  return @{ Done = $done; Total = $total; Failed = $failed }
}

function Get-RuntimeRowState {
  # Prereq-Zeile "Laufzeiten": Status + "x/y fertig" aus den Laufzeit-Items
  param([AllowNull()][AllowEmptyCollection()][object[]]$Items, [bool]$DryRun)
  $list = @($Items | Where-Object { $null -ne $_ })
  $n = $list.Count
  if ($n -eq 0) { return @{ Status = 'Erfolgreich'; Message = 'keine in der Liste' } }
  $done = 0; $bad = 0; $planned = 0
  foreach ($it in $list) {
    $st = [string]$it.Status
    if ($Script:StatusTerminal -contains $st) { $done++ }
    if ($st -eq 'Fehlgeschlagen' -or $st -eq 'Manuell nötig') { $bad++ }
    if ($st -eq 'Geplant (DryRun)') { $planned++ }
  }
  if ($done -lt $n) {
    $status = 'Installiert gerade'
    if ($DryRun) { $status = 'Prüfe' }
    return @{ Status = $status; Message = ('{0}/{1} fertig' -f $done, $n) }
  }
  if ($bad -gt 0) { return @{ Status = 'Manuell nötig'; Message = ('Warnung: {0}/{1} fertig, {2} nicht installiert' -f $done, $n, $bad) } }
  if ($planned -gt 0) { return @{ Status = 'Geplant (DryRun)'; Message = ('{0}/{1} fertig ({2} geplant)' -f $done, $n, $planned) } }
  return @{ Status = 'Erfolgreich'; Message = ('{0}/{1} fertig' -f $done, $n) }
}

function Set-InstalledFromInventory {
  # Wartende Programme, die laut Inventar schon da sind -> sofort 'Bereits installiert'. Rueckgabe: Anzahl.
  param([Parameter(Mandatory)]$State, [AllowNull()][AllowEmptyCollection()][string[]]$Keys, $Inventory)
  if ($null -eq $Inventory) { return 0 }
  $n = 0
  foreach ($k in @($Keys)) {
    if (-not $k) { continue }
    $it = $State.Items[$k]
    if ($null -eq $it -or [string]$it.Status -ne 'Wartend') { continue }
    $found = $null
    try { $found = Test-ProgramInstalled -Program $it.Program -Inventory $Inventory } catch { $found = $null }
    if (-not $found) { continue }
    $it.Progress = 100; $it.Method = ''
    $it.Message = 'erkannt über ' + $found
    $it.Status = 'Bereits installiert'
    Write-Log -Message ('{0}: bereits installiert (erkannt über {1})' -f $k, $found)
    $n++
  }
  return $n
}

function Select-FailedPrograms {
  # Programme fuer Programme_fehlgeschlagen.txt: alles, was nicht Erfolgreich oder Bereits installiert endete
  param([AllowNull()][AllowEmptyCollection()][object[]]$Items)
  $ok = @('Erfolgreich', 'Bereits installiert')
  foreach ($it in @($Items)) {
    if ($null -eq $it -or $null -eq $it.Program) { continue }
    if ($ok -notcontains [string]$it.Status) { $it.Program }
  }
}

function Update-FailedListFile {
  <# Schreibt Programme_fehlgeschlagen.txt (absoluter Pfad!), wenn es Fehler gibt, sonst wird eine alte Datei
     geloescht. Im DryRun bleibt alles, wie es ist. Rueckgabe: Pfad der geschriebenen Datei oder $null. #>
  param([Parameter(Mandatory)][string]$Path, [AllowNull()][AllowEmptyCollection()][object[]]$Programs, [bool]$DryRun)
  if (-not [IO.Path]::IsPathRooted($Path)) { throw ('Update-FailedListFile braucht einen absoluten Pfad: ' + $Path) }
  if ($DryRun) { return $null }
  $list = @($Programs | Where-Object { $null -ne $_ })
  if ($list.Count -gt 0) {
    Export-FailedList -Programs ([pscustomobject[]]$list) -Path $Path
    return $Path
  }
  if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
  return $null
}

function Get-OutputDir {
  <# Ordner fuer Log und Programme_fehlgeschlagen.txt: der Script-Ordner. Ist er nicht beschreibbar (schreibgeschuetzter
     USB-Stick, DVD, Netzwerkfreigabe), ein Ordner im Benutzerprofil. #>
  param([Parameter(Mandatory)][string]$ScriptDir)
  $probe = Join-Path $ScriptDir ('schreibtest_{0}.tmp' -f [guid]::NewGuid().ToString('N'))
  try {
    [IO.File]::WriteAllText($probe, '')
    [IO.File]::Delete($probe)
    return $ScriptDir
  } catch { return (Join-Path $env:USERPROFILE 'Reinstall-Script') }
}

function Get-SummaryLines {
  <# Zusammenfassung als Zeilen @{ Text; Color }. Nach Abbruch in Phase 0 (-ProgramsStarted:$false) nur die
     Voraussetzungen und der Grund; sonst Hinweise aus Phase 0 und die Gruppen Erfolgreich, Bereits installiert,
     (Geplant (DryRun)), Abgewählt, Manuell nötig (Grund + Link), Fehlgeschlagen (Grund), Nicht bearbeitet, dann -Notes
     (was der Nutzer selbst erledigen muss) und Neustart ja/nein. #>
  param(
    [AllowNull()][AllowEmptyCollection()][object[]]$Items,
    [AllowNull()][AllowEmptyCollection()][object[]]$PrereqRows,
    [bool]$RebootNeeded,
    [bool]$DryRun,
    [AllowNull()][AllowEmptyString()][string]$FailedListPath,
    [string]$RetryListArg = 'Programme_fehlgeschlagen.txt',
    [AllowNull()][AllowEmptyString()][string]$LogPath,
    [bool]$ProgramsStarted = $true,
    [AllowNull()][AllowEmptyString()][string]$AbortReason,
    [bool]$Cancelled,
    [string]$CancelText = 'Abgebrochen mit Strg+C.',
    [AllowNull()][AllowEmptyCollection()][string[]]$Deselected,
    [AllowNull()][AllowEmptyCollection()][string[]]$Notes
  )
  $lines = New-Object System.Collections.ArrayList
  $add = {
    param([string]$Text, $Color)
    if ($null -eq $Color) { $Color = [ConsoleColor]::Gray }
    [void]$lines.Add(@{ Text = $Text; Color = [ConsoleColor]$Color })
  }
  $all = @($Items | Where-Object { $null -ne $_ })
  $rows = @($PrereqRows | Where-Object { $null -ne $_ })
  $names = { param($list) (@($list) | ForEach-Object { [string]$_.Name }) -join ', ' }

  & $add '' $null
  & $add '==================== Zusammenfassung ====================' ([ConsoleColor]::White)
  if ($DryRun) { & $add 'DryRun: Es wurde nichts installiert und nichts am System verändert.' ([ConsoleColor]::Cyan) }
  if ($Cancelled) {
    & $add $CancelText ([ConsoleColor]::Yellow)
    if (-not $ProgramsStarted) { & $add 'Es wurde kein Programm installiert.' ([ConsoleColor]::Yellow) }
  }
  if ($AbortReason) { & $add ('Abbruch: ' + $AbortReason) ([ConsoleColor]::Red) }

  if (-not $ProgramsStarted) {
    if ($rows.Count -gt 0) {
      & $add 'Voraussetzungen:' ([ConsoleColor]::White)
      foreach ($r in $rows) {
        $t = '  {0}: {1}' -f $r.Name, $r.Status
        if ($r.Message) { $t += ' – ' + $r.Message }
        & $add $t (Get-StatusColor -Status ([string]$r.Status))
      }
    }
    if ($AbortReason) { & $add 'Bitte die Ursache beheben und Start.bat danach erneut starten.' ([ConsoleColor]::Yellow) }
  } else {
    $hints = @($rows | Where-Object { [string]$_.Status -ne 'Erfolgreich' })
    if ($hints.Count -gt 0) {
      & $add 'Hinweise aus den Voraussetzungen:' ([ConsoleColor]::White)
      foreach ($r in $hints) { & $add ('  {0}: {1}' -f $r.Name, $r.Message) (Get-StatusColor -Status ([string]$r.Status)) }
    }
    $ok = @($all | Where-Object { [string]$_.Status -eq 'Erfolgreich' })
    $already = @($all | Where-Object { [string]$_.Status -eq 'Bereits installiert' })
    $planned = @($all | Where-Object { [string]$_.Status -eq 'Geplant (DryRun)' })
    $manual = @($all | Where-Object { [string]$_.Status -eq 'Manuell nötig' })
    $failed = @($all | Where-Object { [string]$_.Status -eq 'Fehlgeschlagen' })
    $open = @($all | Where-Object { $Script:StatusTerminal -notcontains [string]$_.Status })

    foreach ($g in @(
        @{ Title = 'Erfolgreich'; List = $ok; Color = [ConsoleColor]::Green },
        @{ Title = 'Bereits installiert'; List = $already; Color = [ConsoleColor]::DarkGreen }
      )) {
      if ($g.List.Count -gt 0) { & $add ('{0} ({1}): {2}' -f $g.Title, $g.List.Count, (& $names $g.List)) $g.Color }
      else { & $add ('{0} (0)' -f $g.Title) $null }
    }
    if ($DryRun -or $planned.Count -gt 0) {
      $pl = @($planned | ForEach-Object { if ($_.Method) { '{0} ({1})' -f $_.Name, $_.Method } else { [string]$_.Name } })
      if ($planned.Count -gt 0) { & $add ('Geplant (DryRun) ({0}): {1}' -f $planned.Count, ($pl -join ', ')) ([ConsoleColor]::DarkCyan) }
      else { & $add 'Geplant (DryRun) (0)' $null }
      $check = @($planned | Where-Object { [string]$_.Reason })
      if ($check.Count -gt 0) {
        & $add ('Bitte prüfen ({0}):' -f $check.Count) ([ConsoleColor]::Yellow)
        foreach ($it in $check) { & $add ('  - {0}: {1}' -f $it.Name, $it.Reason) ([ConsoleColor]::Yellow) }
      }
    }
    $off = @($Deselected | Where-Object { $_ })
    if ($off.Count -gt 0) { & $add ('Abgewählt ({0}): {1}' -f $off.Count, ($off -join ', ')) $null }
    if ($manual.Count -gt 0) {
      & $add ('Manuell nötig ({0}):' -f $manual.Count) ([ConsoleColor]::DarkYellow)
      foreach ($it in $manual) {
        $reason = [string]$it.Reason
        $url = [string]$it.ManualUrl
        if (-not $url -and [string]$it.Message -and [string]$it.Message -ne $reason) {
          $msg = [string]$it.Message
          if ($msg -match '^Manuell nötig:\s*(.+?)\s+–\s+Grund:\s*(.*)$') {
            # Form "Manuell nötig: <url> – Grund: <grund>" (Set-EngineItemFailed): Link und Grund getrennt verwenden
            $url = $Matches[1]
            if (-not $reason) { $reason = $Matches[2] }
          } else { $url = $msg }
        }
        $parts = @(@($reason, $url) | Where-Object { $_ })
        $t = '  - ' + [string]$it.Name
        if ($parts.Count -gt 0) { $t += ': ' + ($parts -join ' – ') }
        & $add $t ([ConsoleColor]::DarkYellow)
      }
    } else { & $add 'Manuell nötig (0)' $null }
    if ($failed.Count -gt 0) {
      & $add ('Fehlgeschlagen ({0}):' -f $failed.Count) ([ConsoleColor]::Red)
      foreach ($it in $failed) {
        $reason = [string]$it.Reason
        if (-not $reason) { $reason = [string]$it.Message }
        $parts = @(@($reason, [string]$it.ManualUrl) | Where-Object { $_ })
        $t = '  - ' + [string]$it.Name
        if ($parts.Count -gt 0) { $t += ': ' + ($parts -join ' – ') }
        & $add $t ([ConsoleColor]::Red)
      }
    } else { & $add 'Fehlgeschlagen (0)' $null }
    if ($open.Count -gt 0) { & $add ('Nicht bearbeitet ({0}): {1}' -f $open.Count, (& $names $open)) ([ConsoleColor]::Yellow) }
    $todo = @($Notes | Where-Object { $_ })
    if ($todo.Count -gt 0) {
      & $add 'Das gibt es nicht über winget, bitte selbst erledigen:' ([ConsoleColor]::Cyan)
      foreach ($n in $todo) { & $add ('  - ' + $n) ([ConsoleColor]::Cyan) }
    }
  }

  if ($RebootNeeded) { & $add 'Neustart nötig: ja – bitte den PC neu starten' ([ConsoleColor]::Yellow) }
  else { & $add 'Neustart nötig: nein' $null }
  if ($FailedListPath) {
    & $add ('Nicht installierte Programme stehen in: {0}' -f $FailedListPath) ([ConsoleColor]::Yellow)
    & $add ('  Nur diese erneut versuchen: Start.bat -ListFile ' + $RetryListArg) $null
  }
  if ($LogPath) { & $add ('Log: {0}' -f $LogPath) $null }
  return $lines.ToArray()
}

function Get-InstallExitCode {
  # 1 = Abbruch, 2 = mindestens ein Programm nicht erledigt, 0 = alles erledigt (DryRun: geplant zaehlt als erledigt)
  param([AllowNull()][AllowEmptyCollection()][object[]]$Items, [bool]$Aborted)
  if ($Aborted) { return 1 }
  $ok = @('Erfolgreich', 'Bereits installiert', 'Geplant (DryRun)')
  foreach ($it in @($Items)) { if ($null -ne $it -and $ok -notcontains [string]$it.Status) { return 2 } }
  return 0
}

function Get-InstallErrorText {
  # Eigentliche Fehlermeldung einer Exception (ohne die PowerShell-Huelle "Ausnahme beim Aufrufen von ...")
  param($Exception)
  $e = $Exception
  while ($null -ne $e -and $null -ne $e.InnerException -and
    ($e -is [System.Management.Automation.MethodInvocationException] -or $e -is [System.Reflection.TargetInvocationException])) { $e = $e.InnerException }
  if ($null -eq $e) { return 'Unbekannter Fehler' }
  return ('{0}: {1}' -f $e.GetType().Name, $e.Message)
}

function Enter-SingleInstance {
  <# Named Mutex belegen. Rueckgabe: Mutex (gehoert diesem Thread) oder $null, wenn eine andere Instanz ihn haelt
     bzw. er nicht zugreifbar ist (z. B. von einer erhoehten Instanz angelegt). Verlassener Mutex = frei.
     -Info (Hashtable, optional) bekommt bei $null den Grund: Taken = $true (belegt bzw. fremd angelegt) oder $false
     (Mutex nicht anlegbar/abfragbar), Error = Text der echten Exception. #>
  param([Parameter(Mandatory)][string]$Name, [hashtable]$Info)
  if ($null -ne $Info) { $Info.Taken = $false; $Info.Error = '' }
  $m = $null
  try { $m = New-Object System.Threading.Mutex($false, $Name) } catch {
    if ($null -ne $Info) {
      $Info.Error = Get-InstallErrorText $_.Exception
      # Mutex existiert, ist fuer uns aber nicht zugreifbar (z. B. von einer erhoehten Instanz angelegt) -> belegt
      $ex = $_.Exception
      while ($null -ne $ex -and -not ($ex -is [UnauthorizedAccessException])) { $ex = $ex.InnerException }
      $Info.Taken = ($null -ne $ex)
    }
    return $null
  }
  $got = $false
  try {
    $got = $m.WaitOne(0)
    if (-not $got -and $null -ne $Info) { $Info.Taken = $true }
  } catch {
    $e = $_.Exception
    while ($null -ne $e -and -not ($e -is [System.Threading.AbandonedMutexException])) { $e = $e.InnerException }
    $got = ($null -ne $e)
    if (-not $got -and $null -ne $Info) { $Info.Error = Get-InstallErrorText $_.Exception }
  }
  if ($got) { return $m }
  try { $m.Dispose() } catch { }
  return $null
}

function Get-SingleInstanceFailureText {
  # Meldung, wenn Enter-SingleInstance $null lieferte: "laeuft bereits" nur, wenn der Mutex wirklich belegt ist
  param([hashtable]$Info)
  if ($null -ne $Info -and [bool]$Info.Taken) { return 'Das Script läuft bereits (in einem anderen Fenster). Bitte warten, bis es fertig ist.' }
  $err = ''
  if ($null -ne $Info) { $err = [string]$Info.Error }
  if (-not $err) { $err = 'unbekannter Fehler' }
  return ('Die Einzelinstanz-Prüfung (Mutex) ist fehlgeschlagen, das Script startet deshalb nicht: ' + $err)
}

function Exit-SingleInstance {
  param($Mutex)
  if ($null -eq $Mutex) { return }
  try { $Mutex.ReleaseMutex() } catch { }
  try { $Mutex.Dispose() } catch { }
}

function Test-InteractiveConsole {
  # Nur mit echter, nicht umgeleiteter Konsole auf eine Taste warten (automatische Laeufe duerfen nie haengen)
  try { return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) } catch { return $false }
}

function Test-RebootPendingItem {
  # $true nur, wenn der Neustart-Schritt tatsaechlich ausstehende Neustart-Gruende gefunden hat (nicht, wenn er eine
  # Exception hatte oder uebersprungen wurde)
  param($Item)
  if ($null -eq $Item) { return $false }
  return ([string]$Item.Status -ne 'Erfolgreich' -and [string]$Item.Message -like '*Neustart ausstehend*')
}

# ================================================================== Konsole: QuickEdit aus

function Get-ConsoleModeWithoutQuickEdit {
  # Neuer Eingabe-Konsolenmodus: ENABLE_QUICK_EDIT_MODE (0x40) loeschen, ENABLE_EXTENDED_FLAGS (0x80) setzen
  # (ohne 0x80 wirkt das Loeschen von 0x40 nicht). Alle anderen Bits bleiben.
  param([Parameter(Mandatory)][uint32]$Mode)
  $m = [int64]$Mode
  $m = ($m -band (-bnot [int64]0x40)) -bor [int64]0x80
  return [uint32]$m
}

function Initialize-ConsoleApi {
  # Kernel32-Funktionen fuer Konsolenmodus und Energiesparmodus bereitstellen (Add-Type, einmal je Prozess). Wirft bei Fehlern.
  if ($Script:ConsoleApiLoaded) { return $true }
  if (-not ('ReinstallScript.ConsoleApi' -as [type])) {
    $def = @(
      '[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetStdHandle(int nStdHandle);',
      '[DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);',
      '[DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);',
      '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
    ) -join "`n"
    Add-Type -Namespace 'ReinstallScript' -Name 'ConsoleApi' -MemberDefinition $def -ErrorAction Stop
  }
  $Script:ConsoleApiLoaded = $true
  return $true
}

function Get-ConsoleInputMode {
  # Aktueller Modus des Standard-Eingabepuffers oder $null (keine Konsole)
  $h = [ReinstallScript.ConsoleApi]::GetStdHandle(-10)   # STD_INPUT_HANDLE
  if ($h -eq [IntPtr]::Zero -or $h -eq [IntPtr](-1)) { return $null }
  [uint32]$mode = 0
  if (-not [ReinstallScript.ConsoleApi]::GetConsoleMode($h, [ref]$mode)) { return $null }
  return $mode
}

function Set-ConsoleInputMode {
  param([Parameter(Mandatory)][uint32]$Mode)
  $h = [ReinstallScript.ConsoleApi]::GetStdHandle(-10)
  if ($h -eq [IntPtr]::Zero -or $h -eq [IntPtr](-1)) { return $false }
  return [bool][ReinstallScript.ConsoleApi]::SetConsoleMode($h, $Mode)
}

function Disable-ConsoleQuickEdit {
  <# QuickEdit abschalten: Markieren per Maus haelt in conhost die Konsolenausgabe an (der Lauf friert dann ein).
     Rueckgabe: @{ Changed; OldMode; NewMode; Error }. Wirft nie. #>
  $r = @{ Changed = $false; OldMode = $null; NewMode = $null; Error = '' }
  try {
    [void](Initialize-ConsoleApi)
    $old = Get-ConsoleInputMode
    if ($null -eq $old) { $r.Error = 'Konsolenmodus nicht lesbar (keine Konsole?)'; return $r }
    $new = Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]$old)
    if ([uint32]$new -eq [uint32]$old) { return $r }   # QuickEdit ist schon aus
    if (Set-ConsoleInputMode -Mode ([uint32]$new)) { $r.Changed = $true; $r.OldMode = [uint32]$old; $r.NewMode = [uint32]$new }
    else { $r.Error = 'SetConsoleMode ist fehlgeschlagen' }
  } catch { $r.Error = [string]$_.Exception.Message }
  return $r
}

function Restore-ConsoleQuickEdit {
  # Urspruenglichen Konsolenmodus wiederherstellen (nur wenn Disable-ConsoleQuickEdit ihn geaendert hat). Wirft nie.
  param($State)
  try {
    if ($null -ne $State -and [bool]$State.Changed -and $null -ne $State.OldMode) { [void](Set-ConsoleInputMode -Mode ([uint32]$State.OldMode)) }
  } catch { }
}

function Set-RunPriority {
  <# Prioritaet dieses Prozesses. Mit etwas Vorrang kommen Anzeige, Strg+C und Nachruecken auch dann dran, wenn mehrere
     Installer einen PC mit wenigen Kernen voll auslasten. Gestartete Programme erben AboveNormal nicht, sie laufen normal.
     Rueckgabe: die bisherige Prioritaet, $null bei Fehlern. Wirft nie. #>
  param([Parameter(Mandatory)][string]$Class)
  try {
    $p = [Diagnostics.Process]::GetCurrentProcess()
    $old = [string]$p.PriorityClass
    $p.PriorityClass = $Class
    return $old
  } catch { return $null }
}

function Set-KeepAwake {
  <# Solange das Script laeuft, soll der PC nicht in den Energiesparmodus gehen (Laden und Installieren verhindern das nicht).
     Gilt nur fuer diesen Prozess, an den Energieeinstellungen aendert sich nichts. Rueckgabe: $true bei Erfolg. Wirft nie. #>
  param([bool]$On)
  try {
    [void](Initialize-ConsoleApi)
    $flags = [uint32]2147483648                      # ES_CONTINUOUS
    if ($On) { $flags = [uint32]2147483649 }         # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
    return ([ReinstallScript.ConsoleApi]::SetThreadExecutionState($flags) -ne 0)
  } catch { return $false }
}

function Test-InstallIsAdmin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

# ================================================================ Konsole

function Wait-InstallKey {
  if (-not (Test-InteractiveConsole)) { return }
  Write-Host ''
  Write-Host 'Taste drücken zum Beenden …'
  try {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }   # waehrend des Laufs gedrueckte Tasten verwerfen
    [void][Console]::ReadKey($true)
  } catch { }
}

function Write-InstallLines {
  # Zeilen @{ Text; Color } ausgeben und ins Log schreiben
  param([object[]]$Lines)
  foreach ($l in @($Lines)) {
    if ($null -eq $l) { continue }
    try { Write-Host ([string]$l.Text) -ForegroundColor ([ConsoleColor]$l.Color) } catch { Write-Host ([string]$l.Text) }
    if ([string]$l.Text) { Write-Log -Message ('Zusammenfassung: ' + [string]$l.Text) }
  }
}

function Unblock-ScriptFiles {
  # Zone.Identifier (aus dem Internet geladen) von den eigenen Dateien entfernen. Nicht von allem im Ordner: Wer die ZIP direkt
  # nach "Downloads" entpackt, haette sonst jeden Download dort entsperrt.
  param([Parameter(Mandatory)][string]$Root)
  try {
    $files = @((Join-Path $Root 'Start.bat'), (Join-Path $Root 'Install.ps1'))
    $files += @(Get-ChildItem -LiteralPath (Join-Path $Root 'lib') -Filter '*.ps1' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    foreach ($f in $files) { Unblock-File -LiteralPath $f -ErrorAction SilentlyContinue }
  } catch { }
}

# ================================================================ Anzeige (Render-Callback der Engine)

function Show-InstallScreen {
  <# Zeichnet Gesamtfortschritt, Voraussetzungen und Programme. Ohne echte Konsole (Ausgabe umgeleitet) stattdessen
     Klartext: jede Programm-Zeile einmal, sobald sie einen Endstatus erreicht. Wirft nie. #>
  param($State)
  $ctx = $Script:InstallCtx
  if ($null -eq $ctx -or $null -eq $State) { return }
  try {
    Update-RuntimeRow -State $State
    if ($ctx.Plain) { Write-PlainProgress -State $State; return }
    $items = @($State.Items.Values)
    $c = Get-RunCounts -Items $items
    $note = [string]$State.Note
    if (-not $note -and $ctx.Phase -eq 'Auswahl') { $note = 'Bitte im Fenster auswählen' }
    if ($ctx.DryRun) { $note = 'DryRun' + $(if ($note) { ' · ' + $note } else { '' }) }
    $head = @{ Title = [string]$ctx.Title; Done = $c.Done; Total = $c.Total; Failed = $c.Failed; Elapsed = ($(if ($ctx.WaitSince) { $ctx.WaitSince } else { Get-Date }) - $ctx.StartTime); Note = $note }
    $rows = [hashtable[]]@($ctx.PrereqRows)
    if (@('Voraussetzungen', 'Inventar', 'Auswahl') -notcontains [string]$ctx.Phase) { $rows = [hashtable[]]@(Compress-PrereqRows -Rows $rows) }
    Write-Screen -Head $head -PrereqRows $rows -Items ([hashtable[]]$items)
  } catch {
    if (-not $ctx.RenderError) { $ctx.RenderError = $true; Write-Log -Level Warn -Message ('Anzeige: ' + $_.Exception.Message) }
  }
}

function Write-PlainProgress {
  param($State)
  $ctx = $Script:InstallCtx
  foreach ($it in @($State.Items.Values)) {
    $st = [string]$it.Status
    if ($Script:StatusTerminal -notcontains $st) { continue }
    if ([string]$ctx.Printed[[string]$it.Key] -eq $st) { continue }
    $ctx.Printed[[string]$it.Key] = $st
    $line = '  {0}: {1}' -f $it.Name, $st
    if ($it.Method) { $line += ' (' + $it.Method + ')' }
    if ($it.Message) { $line += ' – ' + $it.Message }
    Write-Host $line -ForegroundColor (Get-StatusColor -Status $st)
  }
}

function Update-RuntimeRow {
  # Waehrend des Laufzeiten-Batches: Zeile "Laufzeiten" mit x/y aktualisieren
  param($State)
  $ctx = $Script:InstallCtx
  if ($null -eq $ctx -or -not $ctx.RuntimeActive -or $ctx.RuntimeRowIndex -lt 0) { return }
  $items = @(foreach ($k in @($ctx.RuntimeKeys)) { $State.Items[$k] })
  $rs = Get-RuntimeRowState -Items $items -DryRun ([bool]$ctx.DryRun)
  $row = $ctx.PrereqRows[$ctx.RuntimeRowIndex]
  $row.Status = $rs.Status
  $row.Message = $rs.Message
}

function Add-PrereqRow {
  param([Parameter(Mandatory)][string]$Name, [string]$Status = 'Prüfe', [string]$Message = '')
  return $Script:InstallCtx.PrereqRows.Add((New-PrereqItem -Name $Name -Status $Status -Message $Message))
}

function Set-PrereqRow {
  # Endergebnis einer Zeile eintragen (im Klartext-Modus auch ausgeben) und protokollieren
  param([int]$Index, [Parameter(Mandatory)][hashtable]$Item)
  $ctx = $Script:InstallCtx
  $ctx.PrereqRows[$Index] = $Item
  if ($ctx.Plain) {
    $t = '[Voraussetzung] {0}: {1}' -f $Item.Name, $Item.Status
    if ($Item.Message) { $t += ' – ' + $Item.Message }
    Write-Host $t -ForegroundColor (Get-StatusColor -Status ([string]$Item.Status))
  }
}

function Invoke-PrereqStep {
  <# Eine Zeile der Voraussetzungen: 'Prüfe' anzeigen, Aktion ausfuehren (liefert ein Prereq-Item), Ergebnis
     anzeigen, auf Strg+C pruefen. Eine unerwartete Exception wird zur Warnung. Rueckgabe: das Item. #>
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Action)
  $idx = Add-PrereqRow -Name $Name
  Show-InstallScreen -State $State
  $item = $null
  try {
    $out = @(& $Action)
    $hs = @($out | Where-Object { $_ -is [hashtable] })
    if ($hs.Count -gt 0) { $item = $hs[-1] }
  } catch {
    Write-Log -Level Warn -Message ('Voraussetzung {0}: unerwarteter Fehler: {1}' -f $Name, $_.Exception.Message)
    $item = New-PrereqItem -Name $Name -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: unerwarteter Fehler: ' + $_.Exception.Message)
  }
  if ($null -eq $item) { $item = New-PrereqItem -Name $Name -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: kein Ergebnis' }
  if (-not $item.Name) { $item.Name = $Name }
  Set-PrereqRow -Index $idx -Item $item
  Show-InstallScreen -State $State
  Test-EngineCancelKey -State $State
  return $item
}

# ================================================================ Phasen

function Test-StopAfterPrereq {
  param([hashtable]$Item, $State, [hashtable]$Result)
  if ([bool]$Item.Critical -and [string]$Item.Status -eq 'Fehlgeschlagen') { $Result.Abort = $Item; return $true }
  if ($State.Cancel) { $Result.Cancelled = $true; return $true }
  return $false
}

function Invoke-Phase0 {
  <# Voraussetzungen der Reihe nach: TLS, System, Speicherplatz, Internet, Systemzeit, Neustart, winget, Chocolatey,
     Hilfsprogramme. Fuellt State.Tools. Rueckgabe: @{ Abort (kritisches Item oder $null); Cancelled; RebootPending } #>
  param([Parameter(Mandatory)]$State, [AllowEmptyCollection()][object[]]$Programs, [bool]$DryRun, [bool]$IsAdmin)
  $res = @{ Abort = $null; Cancelled = $false; RebootPending = $false }
  $tools = $State.Tools
  Enable-Tls12

  $it = Invoke-PrereqStep -State $State -Name 'System' -Action {
    $x = Test-SystemRequirements
    if ($DryRun) { $x = ConvertTo-DryRunSystemItem -Item $x -IsAdmin $IsAdmin }
    $x
  }
  if (Test-StopAfterPrereq $it $State $res) { return $res }
  $it = Invoke-PrereqStep -State $State -Name 'Speicherplatz' -Action { Test-FreeSpace }
  if (Test-StopAfterPrereq $it $State $res) { return $res }
  $it = Invoke-PrereqStep -State $State -Name 'Internet' -Action { Test-InternetConnection }
  if (Test-StopAfterPrereq $it $State $res) { return $res }
  $it = Invoke-PrereqStep -State $State -Name 'Systemzeit' -Action { Sync-SystemTime -DryRun:$DryRun }
  # Die Uhr kann eben gestellt worden sein: Startzeit nach der neuen Uhr (Laufzeit-Anzeige; Stop-Engine beendet nur Juengeres)
  $Script:InstallCtx.StartTime = $State.StartTime = (Get-Date) - $Script:InstallCtx.Clock.Elapsed
  if (Test-StopAfterPrereq $it $State $res) { return $res }
  $it = Invoke-PrereqStep -State $State -Name 'Neustart' -Action { Test-PendingReboot }
  $res.RebootPending = (Test-RebootPendingItem -Item $it)
  if (Test-StopAfterPrereq $it $State $res) { return $res }

  $it = Invoke-PrereqStep -State $State -Name 'winget' -Action {
    $w = Initialize-Winget -DryRun:$DryRun
    $tools.Winget = $w.Path
    $tools.WingetVersion = $w.Version
    $tools.WingetCanDownload = [bool]($w.Path -and (Test-WingetSupportsDownload -Version $w.Version))
    $w.Item
  }
  if (Test-StopAfterPrereq $it $State $res) { return $res }

  $it = Invoke-PrereqStep -State $State -Name 'Chocolatey' -Action {
    if (Test-ChocoNeeded -WingetPath ([string]$tools.Winget) -Programs $Programs) {
      $c = Initialize-Choco -DryRun:$DryRun
      $tools.Choco = $c.Path
      $tools.ChocoInstallable = ([bool]$c.Path -or $DryRun)
      $c.Item
    } else {
      # nicht noetig: bei spaeterem Bedarf in der Kette richtet der Installations-Worker Chocolatey einmalig ein
      $tools.ChocoInstallable = $true
      $exe = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
      if (Test-Path -LiteralPath $exe) {
        $tools.Choco = $exe
        New-PrereqItem -Name 'Chocolatey' -Status 'Erfolgreich' -Progress 100 -Message 'nicht nötig (vorhanden, wird bei Bedarf genutzt)'
      } else {
        New-PrereqItem -Name 'Chocolatey' -Status 'Erfolgreich' -Progress 100 -Message 'nicht nötig (wird bei Bedarf eingerichtet)'
      }
    }
  }
  if (Test-StopAfterPrereq $it $State $res) { return $res }

  $it = Invoke-PrereqStep -State $State -Name 'Hilfsprogramme' -Action { Test-Helpers }
  [void](Test-StopAfterPrereq $it $State $res)
  return $res
}

function Invoke-ToolDiscovery {
  # -SkipPrereq: nichts pruefen oder einrichten, nur winget/Chocolatey suchen
  param([Parameter(Mandatory)]$State)
  $tools = $State.Tools
  Enable-Tls12
  [void](Invoke-PrereqStep -State $State -Name 'Prüfungen' -Action {
      New-PrereqItem -Name 'Prüfungen' -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: übersprungen (-SkipPrereq) – es wird nichts eingerichtet'
    })
  [void](Invoke-PrereqStep -State $State -Name 'winget' -Action {
      $f = Find-WorkingWinget
      if ($null -ne $f -and $f.Path) {
        $tools.Winget = $f.Path
        $tools.WingetVersion = $f.Version
        $tools.WingetCanDownload = [bool](Test-WingetSupportsDownload -Version $f.Version)
        New-PrereqItem -Name 'winget' -Status 'Erfolgreich' -Progress 100 -Message ('winget {0} gefunden' -f $f.Version)
      } else {
        New-PrereqItem -Name 'winget' -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: winget nicht gefunden – nur Choco/Direkt'
      }
    })
  [void](Invoke-PrereqStep -State $State -Name 'Chocolatey' -Action {
      $tools.ChocoInstallable = $true
      $exe = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
      if (Test-Path -LiteralPath $exe) {
        $tools.Choco = $exe
        New-PrereqItem -Name 'Chocolatey' -Status 'Erfolgreich' -Progress 100 -Message 'vorhanden'
      } else {
        New-PrereqItem -Name 'Chocolatey' -Status 'Erfolgreich' -Progress 100 -Message 'nicht vorhanden (wird bei Bedarf eingerichtet)'
      }
    })
}

function Invoke-InventoryStep {
  # Was ist schon da? Erkannte Programme stehen danach auf 'Bereits installiert'. Fenster und Installation nutzen dieses Ergebnis.
  param([Parameter(Mandatory)]$State)
  $tools = $State.Tools
  $Script:InstallCtx.Phase = 'Inventar'
  [void](Invoke-PrereqStep -State $State -Name 'Inventar' -Action {
      $inv = $null
      try { $inv = Get-InstalledInventory -WingetPath ([string]$tools.Winget) -ChocoPath ([string]$tools.Choco) }
      catch { Write-Log -Level Warn -Message ('Inventar: ' + $_.Exception.Message) }
      if ($null -eq $inv) {
        New-PrereqItem -Name 'Inventar' -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: Inventar nicht lesbar – alle Programme werden geprüft'
      } else {
        $n = Set-InstalledFromInventory -State $State -Keys @($State.Items.Keys) -Inventory $inv
        New-PrereqItem -Name 'Inventar' -Status 'Erfolgreich' -Progress 100 -Message ('{0} von {1} Programmen bereits installiert' -f $n, $State.Items.Count)
      }
    })
}

function Invoke-SelectionPhase {
  <# Fenster zum Abwaehlen (Ersatz: Auswahl in der Konsole). Abgewaehltes verschwindet aus State.Items: Es zaehlt nirgends
     mit, ist kein Fehler und kommt nicht in Programme_fehlgeschlagen.txt. Rueckgabe: @{ Cancelled; Programs = was uebrig
     bleibt (ausgewaehlt oder schon installiert); Deselected = Namen }. #>
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][object[]]$Programs)
  $ctx = $Script:InstallCtx
  $ctx.Phase = 'Auswahl'
  $idx = Add-PrereqRow -Name 'Auswahl' -Message 'Bitte im Fenster auswählen, was installiert werden soll'
  Show-InstallScreen -State $State
  $entries = @(New-SelectionEntries -Items @(foreach ($p in $Programs) { $State.Items[[string]$p.Key] }))
  $wait = [Diagnostics.Stopwatch]::StartNew()
  $ctx.WaitSince = Get-Date   # die Laufzeit steht, solange das Script auf den Nutzer wartet
  $sel = Invoke-ProgramSelection -Entries $entries -OnTick { Invoke-MainTick } -BeforeConsole {
    # Ohne sichtbare Konsole saehe niemand die Frage, das Script wartete fuer immer
    if ($Script:InstallCtx.Plain) { throw 'Das Auswahlfenster lässt sich nicht öffnen. Ohne Auswahl starten: Start.bat -NoGui' }
    Restore-Screen
    Clear-Host
  }
  if ($sel.Via -eq 'Konsole') { Initialize-Screen }
  $ctx.StartTime = $ctx.StartTime + $wait.Elapsed
  $ctx.WaitSince = $null

  if ($sel.Action -eq 'Cancel') {
    Write-Log -Level Warn -Message ('Auswahl ({0}): abgebrochen' -f $sel.Via)
    Set-PrereqRow -Index $idx -Item (New-PrereqItem -Name 'Auswahl' -Status 'Manuell nötig' -Progress 100 -Message 'abgebrochen')
    return @{ Cancelled = $true; Programs = @(); Deselected = @() }
  }
  $keep = @($entries | Where-Object { $_.Installed -or $sel.Keys -contains $_.Key } | ForEach-Object { [string]$_.Key })
  $left = @($Programs | Where-Object { $keep -contains [string]$_.Key })
  $off = @($Programs | Where-Object { $keep -notcontains [string]$_.Key })
  # Laufzeiten, die nur ein abgewaehltes Programm ueber needs: verlangt hat, fallen mit weg
  $needed = $keep + @(Get-RuntimePrograms -Programs $left | ForEach-Object { [string]$_.Key })
  foreach ($k in @($State.Items.Keys)) { if ($needed -notcontains $k) { $State.Items.Remove($k) } }
  $names = @($off | ForEach-Object { Get-ShortName $_.Name })
  $msg = '{0} ausgewählt, {1} abgewählt' -f @($sel.Keys).Count, $off.Count
  Write-Log -Message ('Auswahl ({0}): {1}{2}' -f $sel.Via, $msg, $(if ($off.Count) { ': ' + ($names -join ', ') }))
  Set-PrereqRow -Index $idx -Item (New-PrereqItem -Name 'Auswahl' -Status 'Erfolgreich' -Progress 100 -Message $msg)
  return @{ Cancelled = $false; Programs = $left; Deselected = $names }
}

function Invoke-ProgramPhase {
  <# Laufzeiten (ein Durchlauf) -> Programme. Was dabei scheitert, kommt erst danach noch einmal dran - auch
     Laufzeiten: Deren Wiederholungen (mit Pausen) hielten sonst alle Programme auf. #>
  param([Parameter(Mandatory)]$State, [AllowEmptyCollection()][object[]]$Runtimes, [int]$MaxParallel, [int]$Retries)
  $ctx = $Script:InstallCtx
  $render = { param($s) Show-InstallScreen -State $s }

  # Laufzeiten zuerst (aus der Liste und ueber needs: angefordert)
  $runtimeKeys = @(@($Runtimes) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Key } |
      Where-Object { $_ -and $State.Items.Contains($_) } | Select-Object -Unique)
  $ctx.RuntimeKeys = $runtimeKeys
  $ctx.RuntimeRowIndex = Add-PrereqRow -Name 'Laufzeiten'
  $pending = @($runtimeKeys | Where-Object { [string]$State.Items[$_].Status -eq 'Wartend' })
  if ($pending.Count -gt 0) {
    $ctx.Phase = 'Laufzeiten'
    $ctx.RuntimeActive = $true   # die Zeile zaehlt bis zum Ende mit, auch bei den Wiederholungen
    Invoke-Batch -State $State -Keys $pending -MaxParallel $MaxParallel -Render $render
  }
  $before = Complete-RuntimeRow -State $State
  if ($State.Cancel) { return }

  $ctx.Phase = 'Programme'
  $open = @(@($State.Items.Keys) | Where-Object { @('Wartend', 'Fehlgeschlagen') -contains [string]$State.Items[$_].Status })
  if ($open.Count -gt 0) { Invoke-Run -State $State -Keys $open -MaxParallel $MaxParallel -Retries $Retries -Render $render }
  $ctx.RuntimeActive = $false
  if ((Get-RuntimeRowState -Items @(foreach ($k in $runtimeKeys) { $State.Items[$k] })).Message -ne $before) { [void](Complete-RuntimeRow -State $State) }
  $ctx.Phase = ''
  Show-InstallScreen -State $State
}

function Complete-RuntimeRow {
  # Zeile "Laufzeiten" mit dem jetzigen Stand abschliessen und protokollieren. Rueckgabe: ihre Meldung.
  param([Parameter(Mandatory)]$State)
  $ctx = $Script:InstallCtx
  $rs = Get-RuntimeRowState -Items @(foreach ($k in @($ctx.RuntimeKeys)) { $State.Items[$k] }) -DryRun ([bool]$State.Options.DryRun)
  Set-PrereqRow -Index $ctx.RuntimeRowIndex -Item (New-PrereqItem -Name 'Laufzeiten' -Status $rs.Status -Progress 100 -Message $rs.Message)
  Write-Log -Message ('Laufzeiten: {0} - {1}' -f $rs.Status, $rs.Message)
  return $rs.Message
}

# ================================================================ Ablauf

function Invoke-InstallRun {
  <# Lauf nach Elevation und Mutex (Libs sind geladen): Log, Liste, Anzeige, Phase 0, Inventar, Auswahl, Programme; im finally
     Stop-Engine, Anzeige zuruecksetzen, Zusammenfassung, Programme_fehlgeschlagen.txt. Rueckgabe: Exit-Code. #>
  param([string]$ScriptDir, [string]$ListPath, [int]$MaxParallel, [int]$Retries, [bool]$DryRun, [bool]$SkipPrereq, [bool]$IsAdmin, [bool]$NoGui)
  $plain = $true
  try { $plain = [Console]::IsOutputRedirected } catch { $plain = $true }
  $outDir = Get-OutputDir -ScriptDir $ScriptDir
  $logPath = Initialize-Log -Directory (Join-Path $outDir 'logs')
  $version = ''
  try { $vf = Join-Path $ScriptDir 'VERSION.txt'; if (Test-Path -LiteralPath $vf) { $version = ([IO.File]::ReadAllText($vf)).Trim() } } catch { }
  Write-Log -Message ('Install.ps1 {0}: ListFile={1} MaxParallel={2} Retries={3} DryRun={4} SkipPrereq={5} NoGui={6} Admin={7} Ordner={8} PS={9}' -f
    $version, $(if ($ListPath) { $ListPath } else { '(feste Liste)' }), $MaxParallel, $Retries, $DryRun, $SkipPrereq, $NoGui, $IsAdmin, $ScriptDir, $PSVersionTable.PSVersion)

  # Liste
  $programs = @()
  $listError = ''
  if (-not $ListPath) {
    $programs = @(Get-BuiltInPrograms)
    if ($programs.Count -eq 0) { $listError = 'Die feste Programmliste ist leer: ' + (Join-Path $ScriptDir 'lib\Programme.ps1') }
  } elseif (-not (Test-Path -LiteralPath $ListPath -PathType Leaf)) {
    $listError = 'Programmliste nicht gefunden: {0}' -f $ListPath
  } else {
    try { $programs = @(Read-ProgramList -Path $ListPath) } catch { $listError = 'Programmliste nicht lesbar: {0} ({1})' -f $ListPath, $_.Exception.Message }
    if (-not $listError -and $programs.Count -eq 0) { $listError = 'Die Programmliste enthält keine Programme: {0}' -f $ListPath }
  }
  if ($listError) {
    Write-Log -Level Error -Message $listError
    Write-Host $listError -ForegroundColor Red
    if ($ListPath) { Write-Host 'Ohne -ListFile nimmt Start.bat die feste Programmliste.' }
    Write-Host ('Log: {0}' -f $logPath)
    return 1
  }
  $runtimes = @(Get-RuntimePrograms -Programs $programs)
  $listKeys = @($programs | ForEach-Object { [string]$_.Key })
  $allPrograms = @($programs) + @($runtimes | Where-Object { $listKeys -notcontains [string]$_.Key })
  Write-Log -Message ('Liste: {0} Programme, Laufzeiten: {1}, gesamt {2}' -f $programs.Count, $runtimes.Count, $allPrograms.Count)

  $tools = @{ Winget = $null; WingetVersion = $null; WingetCanDownload = $false; Choco = $null; ChocoInstallable = $false }
  $state = New-SyncState -Programs ([pscustomobject[]]$allPrograms) -Tools $tools -Options @{
    DryRun = $DryRun; LibDir = (Join-Path $ScriptDir 'lib'); MaxAttempts = (1 + $Retries)
  }
  $Script:InstallCtx = @{
    State = $state
    PrereqRows = (New-Object System.Collections.ArrayList); Plain = $plain; DryRun = $DryRun; Phase = 'Voraussetzungen'
    Title = ('Reinstall-Script ' + $version).Trim(); StartTime = (Get-Date); Clock = [Diagnostics.Stopwatch]::StartNew()
    RuntimeKeys = @(); RuntimeRowIndex = -1; RuntimeActive = $false; Printed = @{}; RenderError = $false; WaitSince = $null
  }

  # QuickEdit aus (Markieren im Fenster friert sonst die Ausgabe ein); wiederhergestellt wird im finally von Invoke-InstallMain
  $Script:InstallQuickEdit = $null
  try {
    if (-not [Console]::IsInputRedirected) {
      $qe = Disable-ConsoleQuickEdit
      $Script:InstallQuickEdit = $qe
      if ($qe.Changed) { Write-Log -Message ('Konsole: QuickEdit abgeschaltet (Modus 0x{0:X} -> 0x{1:X})' -f $qe.OldMode, $qe.NewMode) }
      elseif ($qe.Error) { Write-Log -Level Warn -Message ('Konsole: QuickEdit nicht abgeschaltet: ' + $qe.Error) }
      else { Write-Log -Message 'Konsole: QuickEdit war schon aus' }
    }
  } catch { try { Write-Log -Level Warn -Message ('Konsole: QuickEdit: ' + $_.Exception.Message) } catch { } }

  # Waehrend langer Schritte im Hauptthread (winget einrichten, Inventar) laeuft die Anzeige weiter und Strg+C wirkt sofort
  $Script:MainTick = {
    $s = $Script:InstallCtx.State
    Show-InstallScreen -State $s
    Test-EngineCancelKey -State $s
    [bool]$s.Cancel
  }
  if (-not $DryRun) { Remove-OldWorkDirs }   # vor der Pruefung des freien Speicherplatzes
  if (-not $DryRun -and -not (Set-KeepAwake -On $true)) { Write-Log -Level Warn -Message 'Energiesparmodus lässt sich nicht verhindern' }
  $oldPriority = Set-RunPriority -Class 'AboveNormal'
  $aborted = $false; $abortReason = ''; $programsStarted = $false; $rebootPending = $false; $declined = $false; $deselected = @()
  $screenOn = $false; $ctrlCSet = $false; $prevCtrlC = $false
  try {
    if ($plain) {
      $mode = ''
      if ($DryRun) { $mode = ' (DryRun)' }
      Write-Host ('Reinstall-Script{0}: {1} Programme aus {2}' -f $mode, $allPrograms.Count, $(if ($ListPath) { $ListPath } else { 'der festen Liste' }))
    } else {
      Initialize-Screen
      $screenOn = $true
    }
    try { $prevCtrlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true; $ctrlCSet = $true } catch { $ctrlCSet = $false }

    if ($SkipPrereq) {
      Invoke-ToolDiscovery -State $state
    } else {
      $p0 = Invoke-Phase0 -State $state -Programs $programs -DryRun $DryRun -IsAdmin $IsAdmin
      $rebootPending = [bool]$p0.RebootPending
      if ($null -ne $p0.Abort) { $aborted = $true; $abortReason = '{0}: {1}' -f $p0.Abort.Name, $p0.Abort.Message }
      elseif ($p0.Cancelled) { $aborted = $true }   # Grund steht als "Abgebrochen mit Strg+C" in der Zusammenfassung
    }
    Write-Log -Message ('Werkzeuge: winget={0} ({1}, download={2}) choco={3} chocoInstallierbar={4}' -f
      $state.Tools.Winget, $state.Tools.WingetVersion, $state.Tools.WingetCanDownload, $state.Tools.Choco, $state.Tools.ChocoInstallable)

    if (-not $aborted -and -not $state.Cancel) { Invoke-InventoryStep -State $state }
    if (-not $aborted -and -not $state.Cancel -and -not $ListPath -and -not $NoGui) {
      if (Test-InteractiveConsole) {
        $sel = Invoke-SelectionPhase -State $state -Programs $programs
        $declined = [bool]$sel.Cancelled; $deselected = @($sel.Deselected)
        $runtimes = @(Get-RuntimePrograms -Programs @($sel.Programs))
      } else { Write-Log -Message 'Auswahl: übersprungen, niemand da zum Auswählen (Eingabe umgeleitet) - alle Programme' }
    }
    if (-not $aborted -and -not $declined -and -not $state.Cancel) {
      $programsStarted = $true
      Invoke-ProgramPhase -State $state -Runtimes $runtimes -MaxParallel $MaxParallel -Retries $Retries
    }
  } catch {
    $aborted = $true
    $abortReason = 'Unerwarteter Fehler: ' + $_.Exception.Message
    Write-Log -Level Error -Message ($abortReason + ' | ' + $_.ScriptStackTrace)
  } finally {
    $Script:MainTick = $null
    if (-not $DryRun) { [void](Set-KeepAwake -On $false) }
    if ($oldPriority) { [void](Set-RunPriority -Class $oldPriority) }
    $cancelText = 'Abgebrochen mit Strg+C.'
    if ($declined -and -not $state.Cancel) { $cancelText = 'Abgebrochen in der Auswahl.' }
    $cancelled = ([bool]$state.Cancel -or $declined)
    try { Stop-Engine -State $state } catch { Write-Log -Level Error -Message ('Stop-Engine: ' + $_.Exception.Message) }
    if ($screenOn) { Restore-Screen }
    if ($ctrlCSet) { try { [Console]::TreatControlCAsInput = $prevCtrlC } catch { } }
  }

  $items = @($state.Items.Values)
  $failedPath = $null
  if ($programsStarted) {
    $failedFile = Join-Path $outDir 'Programme_fehlgeschlagen.txt'
    try { $failedPath = Update-FailedListFile -Path $failedFile -Programs @(Select-FailedPrograms -Items $items) -DryRun $DryRun }
    catch { Write-Log -Level Error -Message ('Programme_fehlgeschlagen.txt: ' + $_.Exception.Message) }
  }
  $reboot = ([bool]$state.RebootRequired -or $rebootPending)
  $retryArg = 'Programme_fehlgeschlagen.txt'
  if ($outDir -ne $ScriptDir) { $retryArg = '"{0}"' -f (Join-Path $outDir $retryArg) }
  $lines = @(Get-SummaryLines -Items $items -PrereqRows @($Script:InstallCtx.PrereqRows) -RebootNeeded $reboot -DryRun $DryRun `
      -FailedListPath $failedPath -RetryListArg $retryArg -LogPath $logPath -ProgramsStarted $programsStarted -AbortReason $abortReason -Cancelled $cancelled `
      -CancelText $cancelText -Deselected $deselected -Notes $(if (-not $ListPath -and -not $cancelled) { $Script:ProgrammHinweise }))
  if ($outDir -ne $ScriptDir) { $lines += @{ Text = ('Der Ordner des Scripts ist nicht beschreibbar, deshalb liegen die Dateien in: ' + $outDir); Color = [ConsoleColor]::Yellow } }
  Write-InstallLines -Lines $lines
  $code = Get-InstallExitCode -Items $items -Aborted ($aborted -or $cancelled)
  Write-Log -Message ('Ende, Exit-Code {0}' -f $code)
  return $code
}

function Invoke-InstallMain {
  <# Parameter normalisieren, ggf. als Administrator neu starten, Dateien entsperren, Einzelinstanz, Libs laden,
     Lauf, Mutex freigeben, auf Taste warten. Rueckgabe: Exit-Code. #>
  param([string]$ScriptPath, [string]$ScriptDir, [string]$ListFile, [int]$MaxParallel, [int]$Retries, [bool]$DryRun, [bool]$SkipPrereq, [bool]$NoGui)
  $ProgressPreference = 'SilentlyContinue'
  $listPath = Resolve-ListFilePath -ListFile $ListFile -ScriptDir $ScriptDir
  $MaxParallel = Limit-IntRange -Value $MaxParallel -Min 1 -Max 10
  $Retries = Limit-IntRange -Value $Retries -Min 0 -Max 5
  $prevEnc = $null
  try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { $prevEnc = $null }
  try {
    $isAdmin = Test-InstallIsAdmin
    if (Test-ElevationNeeded -IsAdmin $isAdmin -DryRun $DryRun) {
      $argLine = Get-ElevationArguments -ScriptPath $ScriptPath -ListFile $listPath -MaxParallel $MaxParallel -Retries $Retries -SkipPrereq:$SkipPrereq -NoGui:$NoGui
      try {
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $argLine -Verb RunAs -ErrorAction Stop | Out-Null
        return 0
      } catch {
        Write-Host 'Das Script braucht Administratorrechte. Die Abfrage wurde abgelehnt oder ist fehlgeschlagen:' -ForegroundColor Red
        Write-Host ('  ' + $_.Exception.Message)
        Write-Host 'Bitte Start.bat erneut starten und die Abfrage mit "Ja" bestätigen.'
        Wait-InstallKey
        return 1
      }
    }

    $libDir = Join-Path $ScriptDir 'lib'
    $missing = @($Script:InstallLibNames | Where-Object { -not (Test-Path -LiteralPath (Join-Path $libDir $_) -PathType Leaf) })
    if ($missing.Count -gt 0) {
      Write-Host 'Bitte die ZIP-Datei zuerst komplett entpacken (Rechtsklick > Alle extrahieren) und dann Start.bat im entpackten Ordner starten.' -ForegroundColor Red
      Write-Host ('Es fehlt: lib\' + ($missing -join ', lib\'))
      Wait-InstallKey
      return 1
    }
    if (-not $DryRun) { Unblock-ScriptFiles -Root $ScriptDir }

    # Alle lib\*.ps1 in Namensreihenfolge - genau wie die Runspaces der Engine (vor dem Mutex, damit ein Fehler beim
    # Anlegen des Mutex ins Log geschrieben werden kann)
    foreach ($lib in @(Get-ChildItem -LiteralPath $libDir -Filter '*.ps1' -File | Sort-Object Name)) { . $lib.FullName }

    $mutexInfo = @{}
    $mutex = Enter-SingleInstance -Name $Script:InstallMutexName -Info $mutexInfo
    if ($null -eq $mutex) {
      $text = Get-SingleInstanceFailureText -Info $mutexInfo
      if (-not [bool]$mutexInfo.Taken) {
        # kein "laeuft bereits": die echte Ursache ins Log
        try {
          $lp = Initialize-Log -Directory (Join-Path (Get-OutputDir -ScriptDir $ScriptDir) 'logs')
          Write-Log -Level Error -Message ('Einzelinstanz-Mutex {0}: {1}' -f $Script:InstallMutexName, $mutexInfo.Error)
          $text += ' (Log: ' + $lp + ')'
        } catch { }
        Write-Host $text -ForegroundColor Red
      } else {
        Write-Host $text -ForegroundColor Yellow
      }
      Wait-InstallKey
      return 1
    }
    $code = 1
    try {
      $code = @(Invoke-InstallRun -ScriptDir $ScriptDir -ListPath $listPath -MaxParallel $MaxParallel -Retries $Retries `
          -DryRun $DryRun -SkipPrereq $SkipPrereq -IsAdmin $isAdmin -NoGui $NoGui)[-1]
    } finally {
      # Konsolenmodus (QuickEdit) zurueck und Mutex frei, bevor auf eine Taste gewartet wird: ein offenes Fenster am
      # Ende blockiert keinen neuen Lauf
      Restore-ConsoleQuickEdit -State $Script:InstallQuickEdit
      Exit-SingleInstance -Mutex $mutex
    }
    Wait-InstallKey
    return $code
  } finally {
    if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
  }
}

# ================================================================ Start (nicht beim Dot-Sourcing)

if ($MyInvocation.InvocationName -ne '.') {
  if ([string]$ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    # Eingeschraenkter Sprachmodus: Fast jeder Befehl unten schluege mit einer raetselhaften Meldung fehl
    Write-Host 'Windows lässt PowerShell-Skripte auf diesem PC nur eingeschränkt laufen. So kann das Script nichts installieren.' -ForegroundColor Red
    Write-Host 'Übliche Ursachen: "Intelligente App-Steuerung" (Windows-Sicherheit > App- und Browsersteuerung) oder eine Richtlinie der Firma.'
    & "$env:SystemRoot\System32\cmd.exe" /c pause
    exit 1
  }
  $exitCode = 1
  try {
    $exitCode = @(Invoke-InstallMain -ScriptPath $PSCommandPath -ScriptDir $PSScriptRoot -ListFile $ListFile -MaxParallel $MaxParallel `
        -Retries $Retries -DryRun ([bool]$DryRun) -SkipPrereq ([bool]$SkipPrereq) -NoGui ([bool]$NoGui))[-1]
  } catch {
    Write-Host ('Unerwarteter Fehler: ' + $_.Exception.Message) -ForegroundColor Red
    try { Write-Log -Level Error -Message ('Unerwarteter Fehler: ' + $_.Exception.Message + ' | ' + $_.ScriptStackTrace) } catch { }
    Wait-InstallKey
  }
  exit ([int]$exitCode)
}
