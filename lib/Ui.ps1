# Ui.ps1 - Zeilen formatieren, Farben, sichtbare Zeilen waehlen, flackerfrei zeichnen
# Setzt Common.ps1 voraus ($Script:StatusActive) - die Tests/Install.ps1 laden beide Dateien.

$Script:ScreenCache     = @{}   # Zeilenindex -> @{ Text; Color }
$Script:ScreenSig       = ''    # letzte Fenstergroesse (Breite x Hoehe)
$Script:ScreenTop       = -1    # letzte [Console]::WindowTop
$Script:ScreenLastCount = 0     # Anzahl Zeilen des letzten Bildes

$Script:StatusColors = @{
  'Wartend'              = [ConsoleColor]::Gray
  'Prüfe'                = [ConsoleColor]::Cyan
  'Lädt herunter'        = [ConsoleColor]::Blue
  'Installiert gerade'   = [ConsoleColor]::Yellow
  'Erfolgreich'          = [ConsoleColor]::Green
  'Bereits installiert'  = [ConsoleColor]::DarkGreen
  'Fehlgeschlagen'       = [ConsoleColor]::Red
  'Wiederholung geplant' = [ConsoleColor]::Magenta
  'Manuell nötig'        = [ConsoleColor]::DarkYellow
  'Geplant (DryRun)'     = [ConsoleColor]::DarkCyan
}

# Spaltenbreiten der Programmzeile: Programm 30, Status 22, Balken 18, Methode 8, Versuch 5
$Script:ColName = 30; $Script:ColStatus = 22; $Script:ColBar = 18; $Script:ColMethod = 8; $Script:ColAttempt = 5

# ---------------------------------------------------------------- Formatierung

function Format-FixedWidth {
  <# Schneidet auf genau -Length Zeichen (mit '…' am Ende) oder fuellt rechts mit Leerzeichen auf. #>
  param([AllowNull()][string]$Text, [int]$Length)
  if ($Length -le 0) { return '' }
  if ($null -eq $Text) { $Text = '' }
  $Text = $Text -replace '[\r\n\t]+', ' '
  if ($Text.Length -gt $Length) {
    if ($Length -eq 1) { return '…' }
    return $Text.Substring(0, $Length - 1) + '…'
  }
  return $Text.PadRight($Length)
}

function Format-ProgressBar {
  <# '[####------]  45%' - Width = Zeichen zwischen den Klammern (abgerundet), nur ASCII. #>
  param([int]$Percent, [int]$Width)
  if ($Percent -lt 0) { $Percent = 0 }
  if ($Percent -gt 100) { $Percent = 100 }
  if ($Width -lt 0) { $Width = 0 }
  $filled = [int][Math]::Floor($Width * $Percent / 100)
  return '[' + ('#' * $filled) + ('-' * ($Width - $filled)) + '] ' + ('{0,3}%' -f $Percent)
}

function Format-Header {
  param([int]$Done, [int]$Total, [int]$Failed, [TimeSpan]$Elapsed, [string]$Note)
  $time = '{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($Elapsed.TotalHours), $Elapsed.Minutes, $Elapsed.Seconds
  $s = 'Fortschritt: {0} von {1} fertig | Fehler: {2} | Laufzeit: {3}' -f $Done, $Total, $Failed, $time
  if (-not [string]::IsNullOrEmpty($Note)) { $s += ' | ' + $Note }
  return $s
}

function Get-ShownStatus {
  # Fertig geladen und in der Warteschlange (HandedOver): das Programm wartet. Intern bleibt es bei 'Lädt herunter', aber so
  # sieht es in der Anzeige nach mehr Downloads gleichzeitig aus, als wirklich laufen.
  param([Parameter(Mandatory)][hashtable]$Item)
  if ($Item.HandedOver -and [string]$Item.Status -eq 'Lädt herunter') { return 'Wartend' }
  return [string]$Item.Status
}

function Format-StatusRow {
  <# Eine Programmzeile, genau -Width Zeichen: Programm | Status | Balken | Methode | Versuch n/m [| Meldung] #>
  param([Parameter(Mandatory)][hashtable]$Item, [int]$Width)
  $progress = 0
  if ($null -ne $Item.Progress) { $progress = [int]$Item.Progress }
  $attempt = ''
  if ($Item.MaxAttempts -and [int]$Item.MaxAttempts -gt 0) { $attempt = '{0}/{1}' -f [int]$Item.Attempt, [int]$Item.MaxAttempts }
  $bar = Format-ProgressBar -Percent $progress -Width ($Script:ColBar - 7)   # '[' + w + '] ' + 3 Ziffern + '%' = w + 7
  $row = (Format-FixedWidth ([string]$Item.Name) $Script:ColName) + ' ' +
         (Format-FixedWidth (Get-ShownStatus -Item $Item) $Script:ColStatus) + ' ' +
         (Format-FixedWidth $bar $Script:ColBar) + ' ' +
         (Format-FixedWidth ([string]$Item.Method) $Script:ColMethod) + ' ' +
         (Format-FixedWidth $attempt $Script:ColAttempt)
  if (-not [string]::IsNullOrEmpty([string]$Item.Message)) { $row += ' ' + [string]$Item.Message }
  return (Format-FixedWidth $row $Width)
}

function Format-PrereqRow {
  <# Zeile fuer Phase 0: Name | Status | Meldung (Hashtable mit Name, Status, Message). #>
  param([Parameter(Mandatory)][hashtable]$Item, [int]$Width)
  $row = (Format-FixedWidth ([string]$Item.Name) $Script:ColName) + ' ' + (Format-FixedWidth ([string]$Item.Status) $Script:ColStatus)
  if (-not [string]::IsNullOrEmpty([string]$Item.Message)) { $row += ' ' + [string]$Item.Message }
  return (Format-FixedWidth $row $Width)
}

function Get-StatusColor {
  param([string]$Status)
  if ($Status -and $Script:StatusColors.ContainsKey($Status)) { return $Script:StatusColors[$Status] }
  return [ConsoleColor]::Gray
}

# ---------------------------------------------------------------- Auswahl sichtbarer Zeilen

function Get-StatusPriority {
  # 0 = aktiv, 1 = Fehler/Wiederholung/Handarbeit, 2 = wartend, 3 = fertig
  param([string]$Status)
  if ($Script:StatusActive -contains $Status) { return 0 }
  if ($Status -eq 'Fehlgeschlagen' -or $Status -eq 'Wiederholung geplant' -or $Status -eq 'Manuell nötig') { return 1 }
  if ($Status -eq 'Wartend') { return 2 }
  return 3
}

function Select-VisibleRows {
  <# Passt alles in MaxRows -> alles. Sonst: aktive, dann Fehlgeschlagen/Wiederholung/Manuell, dann Wartend, dann fertige;
     die letzte Zeile bleibt fuer '… N weitere' frei. Die Reihenfolge der Liste bleibt erhalten. #>
  param([hashtable[]]$Items, [int]$MaxRows)
  $items = @($Items | Where-Object { $null -ne $_ })
  $n = $items.Count
  if ($n -le $MaxRows) { return @{ Rows = $items; Hidden = 0 } }
  $slots = $MaxRows - 1
  if ($slots -le 0) { return @{ Rows = @(); Hidden = $n } }

  $ranked = for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Index = $i; Prio = (Get-StatusPriority -Status (Get-ShownStatus -Item $items[$i])) } }
  $chosen = @($ranked | Sort-Object Prio, Index | Select-Object -First $slots | ForEach-Object { $_.Index } | Sort-Object)
  $rows = @(foreach ($i in $chosen) { $items[$i] })
  return @{ Rows = $rows; Hidden = ($n - $rows.Count) }
}

function Compress-PrereqRows {
  <# Sind die Voraussetzungen durch, zaehlt der Platz fuer die Programme (11 Zeilen sind in einem Fenster mit 30 Zeilen ein
     Drittel): Erledigtes kommt in eine Zeile, Warnungen, Fehler und Laufendes bleiben einzeln stehen. #>
  param([AllowNull()][AllowEmptyCollection()][hashtable[]]$Rows)
  $all = @($Rows | Where-Object { $null -ne $_ })
  $done = @($all | Where-Object { [string]$_.Status -eq 'Erfolgreich' })
  if ($done.Count -lt 2) { return $all }
  @{ Name = ('{0} erledigt' -f $done.Count); Status = 'Erfolgreich'; Message = (@($done | ForEach-Object { $_.Name }) -join ', ') }
  $all | Where-Object { [string]$_.Status -ne 'Erfolgreich' }
}

# ---------------------------------------------------------------- Bildaufbau (rein, testbar)

function Get-ScreenLines {
  <# Baut das komplette Bild als Liste von @{ Text; Color }, nie mehr als Height-1 Zeilen und nie breiter als Width. #>
  param([string]$Header, [hashtable[]]$PrereqRows, [hashtable[]]$Items, [int]$Width, [int]$Height)
  $maxLines = [Math]::Max(0, $Height - 1)
  $lines = New-Object System.Collections.ArrayList
  $add = {
    param($text, $color)
    [void]$lines.Add(@{ Text = (Format-FixedWidth ([string]$text) $Width).TrimEnd(); Color = $color })
  }

  & $add $Header ([ConsoleColor]::White)
  & $add '' ([ConsoleColor]::Gray)
  $prereq = @($PrereqRows | Where-Object { $null -ne $_ })
  if ($prereq.Count -gt 0) {
    & $add 'Voraussetzungen' ([ConsoleColor]::Gray)
    foreach ($p in $prereq) { & $add (Format-PrereqRow -Item $p -Width $Width) (Get-StatusColor -Status ([string]$p.Status)) }
    & $add '' ([ConsoleColor]::Gray)
  }
  $head = (Format-FixedWidth 'Programm' $Script:ColName) + ' ' + (Format-FixedWidth 'Status' $Script:ColStatus) + ' ' +
          (Format-FixedWidth 'Fortschritt' $Script:ColBar) + ' ' + (Format-FixedWidth 'Methode' $Script:ColMethod) + ' Versuch'
  & $add $head ([ConsoleColor]::DarkGray)

  $sel = Select-VisibleRows -Items $Items -MaxRows ($maxLines - $lines.Count)
  foreach ($r in $sel.Rows) { & $add (Format-StatusRow -Item $r -Width $Width) (Get-StatusColor -Status (Get-ShownStatus -Item $r)) }
  if ($sel.Hidden -gt 0) { & $add ('… {0} weitere' -f $sel.Hidden) ([ConsoleColor]::Gray) }

  if ($lines.Count -gt $maxLines) { return @($lines.GetRange(0, $maxLines).ToArray()) }
  return @($lines.ToArray())
}

# ---------------------------------------------------------------- Konsole

function Initialize-Screen {
  try { [Console]::CursorVisible = $false } catch { }
  try { Clear-Host } catch { }
  $Script:ScreenCache = @{}
  $Script:ScreenSig = ''
  $Script:ScreenTop = -1
  $Script:ScreenLastCount = 0
}

function Restore-Screen {
  try { [Console]::ResetColor() } catch { }
  try {
    # Cursor unter das letzte Bild setzen, damit die Zusammenfassung nichts ueberschreibt
    $row = [Console]::WindowTop + [Math]::Min($Script:ScreenLastCount, [Console]::WindowHeight - 1)
    [Console]::SetCursorPosition(0, $row)
  } catch { }
  try { [Console]::CursorVisible = $true } catch { }
}

function Write-Screen {
  <# Zeichnet das Bild flackerfrei: nur geaenderte Zeilen (Text oder Farbe) werden neu geschrieben, jede Zeile wird auf
     Fensterbreite-1 aufgefuellt (so wird die letzte Spalte nie beschrieben -> kein Umbruch), die letzte Fensterzeile
     bleibt frei. Fenstergroesse kann sich aendern -> alles in try/catch, nie eine Exception nach aussen. #>
  param([string]$Header, [hashtable[]]$PrereqRows, [hashtable[]]$Items)
  $oldFg = $null
  try {
    $w = [Math]::Max(10, [Console]::WindowWidth - 1)
    $h = [Console]::WindowHeight
    $sig = '{0}x{1}' -f $w, $h
    if ($sig -ne $Script:ScreenSig) {
      if ($Script:ScreenSig -ne '') { Clear-Host }   # Groesse geaendert: Reste im alten Layout entfernen
      $Script:ScreenCache = @{}
      $Script:ScreenSig = $sig
    }
    $top = [Console]::WindowTop
    if ($top -ne $Script:ScreenTop) { $Script:ScreenCache = @{}; $Script:ScreenTop = $top }

    $lines = @(Get-ScreenLines -Header $Header -PrereqRows $PrereqRows -Items $Items -Width $w -Height $h)
    $count = [Math]::Max($lines.Count, $Script:ScreenLastCount)
    $oldFg = [Console]::ForegroundColor
    for ($i = 0; $i -lt $count; $i++) {
      if ($i -ge ($h - 1)) { break }   # letzte Fensterzeile nie beschreiben
      if ($i -lt $lines.Count) { $text = $lines[$i].Text.PadRight($w); $color = $lines[$i].Color }
      else { $text = ''.PadRight($w); $color = [ConsoleColor]::Gray }
      $c = $Script:ScreenCache[$i]
      if ($c -and $c.Text -eq $text -and $c.Color -eq $color) { continue }
      [Console]::SetCursorPosition(0, $top + $i)
      [Console]::ForegroundColor = $color
      [Console]::Write($text)
      $Script:ScreenCache[$i] = @{ Text = $text; Color = $color }
    }
    $Script:ScreenLastCount = $lines.Count
  } catch {
    # Fenstergroesse hat sich waehrend des Zeichnens geaendert o. ae.: naechstes Bild versucht es neu
    $Script:ScreenCache = @{}
  } finally {
    if ($null -ne $oldFg) { try { [Console]::ForegroundColor = $oldFg } catch { } }
  }
}
