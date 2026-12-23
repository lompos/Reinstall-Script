# Ui.ps1 - Bild aufbauen (Bereiche, Balken, Farben), in kleine Fenster einpassen, flackerfrei zeichnen
# Setzt Common.ps1 voraus ($Script:StatusActive, Get-ShortName) - die Tests/Install.ps1 laden beide Dateien.

$Script:ScreenCache     = @{}   # Zeilenindex -> @{ Text; Colors }
$Script:ScreenSig       = ''    # letzte Fenstergroesse (Breite x Hoehe)
$Script:ScreenTop       = -1    # letzte [Console]::WindowTop
$Script:ScreenLastCount = 0     # Anzahl Zeilen des letzten Bildes
$Script:ScreenApi       = $null # Initialize-ScreenApi: $true/$false, $null = noch nicht versucht
$Script:ScreenRaster    = $false # Rasterschrift der alten Konsole: ihr fehlen einige Zeichen (Initialize-Screen)
$Script:ScreenClock     = [Diagnostics.Stopwatch]::StartNew()   # Animation und "seit m:ss"; unabhaengig von der Systemzeit
$Script:ScreenSince     = @{}   # Key -> @{ Status; At (ms) }: seit wann der Status gilt
$Script:ShortNames      = @{}   # Name -> Get-ShortName, damit nicht jedes Bild neu gekuerzt wird

# Farben je Zeichen: eine Hex-Ziffer = [ConsoleColor] (0 Schwarz, 2 DunkelGruen, 3 DunkelCyan, 6 DunkelGelb, 7 Grau,
# 8 DunkelGrau, A Gruen, B Cyan, C Rot, E Gelb, F Weiss)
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

function Get-ShownStatus {
  # Fertig geladen und in der Warteschlange (HandedOver): das Programm wartet. Intern bleibt es bei 'Lädt herunter', aber so
  # sieht es in der Anzeige nach mehr Downloads gleichzeitig aus, als wirklich laufen.
  param([Parameter(Mandatory)][hashtable]$Item)
  if ($Item.HandedOver -and [string]$Item.Status -eq 'Lädt herunter') { return 'Wartend' }
  return [string]$Item.Status
}

function Get-StatusColor {
  param([string]$Status)
  if ($Status -and $Script:StatusColors.ContainsKey($Status)) { return $Script:StatusColors[$Status] }
  return [ConsoleColor]::Gray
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

function New-ScreenLine {
  # Zeile aus Paaren (Text, Farbziffer), hoechstens -Width breit (dann mit '…'). Colors hat immer genau Text.Length Zeichen.
  param([int]$Width, [object[]]$Parts)
  $text = ''; $colors = ''
  for ($i = 0; $i -lt $Parts.Count; $i += 2) {
    $s = [string]$Parts[$i]
    $text += $s
    $colors += ([string]$Parts[$i + 1]) * $s.Length
  }
  # Zeilenumbrueche und Tabs aus Meldungen wuerden das Bild verschieben (Zeichen fuer Zeichen ersetzen: Farben bleiben passend)
  if ($text -match '[\x00-\x1F]') { $text = $text -replace '[\x00-\x1F]', ' ' }
  $text = $text.TrimEnd()   # vor dem Kuerzen: Leerzeichen, die herausragen, sind kein '…' wert
  if ($text.Length -gt $Width) {
    if ($Width -lt 1) { $text = ''; $colors = '' }
    else { $text = $text.Substring(0, $Width - 1) + '…'; $colors = $colors.Substring(0, $Width) }
  }
  $colors = $colors.Substring(0, $text.Length)
  if ($Script:ScreenRaster) { $text = $text.Replace('√', '+').Replace('►', '>').Replace('○', 'o').Replace('…', '.').Replace('·', '-') }
  return @{ Text = $text; Colors = $colors }
}

function New-HeadLine {
  # '── Name (Anzahl) ─────── Zusatz'
  param([int]$Width, [string]$Title, [string]$Extra)
  if ($Extra) { $Extra = " $Extra " }
  $fill = '─' * [Math]::Max(0, $Width - 6 - $Title.Length - $Extra.Length)
  return (New-ScreenLine $Width @(' ── ', '8', "$Title ", 'F', $fill, '8', $Extra, '7'))
}

function Add-GridLines {
  # Raster aus Zellen @(Symbol, Farbe, Name, Anzahl Programme) in -Rows Zeilen; was nicht passt, wird '… n weitere'
  param([Collections.ArrayList]$Lines, [Collections.ArrayList]$Cells, [int]$Rows, [int]$Columns, [int]$Width)
  if ($Rows -le 0) { return }
  $cell = [int][Math]::Floor($Width / $Columns)
  $nameW = [Math]::Max(1, $cell - 4)
  $shown = $Cells.Count
  if ($shown -gt $Rows * $Columns) {
    $shown = $Rows * $Columns - 1
    $hidden = 0
    for ($i = $shown; $i -lt $Cells.Count; $i++) { $hidden += $Cells[$i][3] }
  }
  $total = $shown
  if ($shown -lt $Cells.Count) { $total = $shown + 1 }
  $parts = New-Object Collections.ArrayList
  for ($i = 0; $i -lt $total; $i++) {
    if ($i -lt $shown) { $sym = $Cells[$i][0]; $color = $Cells[$i][1]; $name = $Cells[$i][2] }
    else { $sym = '…'; $color = '8'; $name = '{0} weitere' -f $hidden }
    if ($name.Length -gt $nameW) { $name = $name.Substring(0, $nameW - 1) + '…' }
    [void]$parts.Add(" $sym "); [void]$parts.Add($color)
    [void]$parts.Add($name.PadRight($nameW + 1)); [void]$parts.Add('7')
    if ((($i + 1) % $Columns) -eq 0 -or $i -eq $total - 1) {
      [void]$Lines.Add((New-ScreenLine $Width $parts.ToArray()))
      $parts.Clear()
    }
  }
}

function Get-ScreenLines {
  <# Baut das komplette Bild als Liste von @{ Text; Colors }, nie mehr als Height-1 Zeilen und nie breiter als Width.
     -Tick bewegt nur die Laufanimation, -Since (Key -> TimeSpan) sagt, wie lange der Status eines Programms schon gilt. #>
  param([hashtable]$Head, [hashtable[]]$PrereqRows, [hashtable[]]$Items, [int]$Width, [int]$Height, [int]$Tick = 0, [hashtable]$Since = @{})
  $maxLines = [Math]::Max(0, $Height - 1)

  # ---- Programme auf die Bereiche verteilen
  $installing = New-Object Collections.ArrayList; $active = New-Object Collections.ArrayList
  $retry = New-Object Collections.ArrayList; $waitGrid = New-Object Collections.ArrayList
  $errors = New-Object Collections.ArrayList; $doneGrid = New-Object Collections.ArrayList
  $downloads = 0; $loaded = 0; $ok = 0; $present = 0; $failed = 0; $manual = 0; $planned = 0
  foreach ($it in $Items) {
    if ($null -eq $it) { continue }
    $status = [string]$it.Status
    $handedOver = [bool]$it.HandedOver
    if ($handedOver) { $status = Get-ShownStatus -Item $it }
    $full = [string]$it.Name
    $name = $Script:ShortNames[$full]
    if ($null -eq $name) { $name = Get-ShortName $full; $Script:ShortNames[$full] = $name }
    switch ($status) {
      'Installiert gerade' { [void]$installing.Add(@($name, $status, $it)) }
      'Lädt herunter'      { $downloads++; [void]$active.Add(@($name, $status, $it)) }
      'Prüfe'              { [void]$active.Add(@($name, $status, $it)) }
      'Wiederholung geplant' {
        $why = [string]$it.Message
        if (-not $why) { $why = [string]$it.Reason }
        if ($why) { $why += ', ' }
        [void]$retry.Add(@('×', 'C', $name, ($why + 'wird noch einmal versucht')))
      }
      { $_ -eq 'Fehlgeschlagen' -or $_ -eq 'Manuell nötig' } {
        $why = [string]$it.Reason
        if (-not $why) { $why = [string]$it.Message }
        if ($status -eq 'Fehlgeschlagen') { $failed++; [void]$errors.Add(@('×', 'C', $name, $why)) }
        else { $manual++; [void]$errors.Add(@('!', '6', $name, $why)) }
      }
      'Erfolgreich'         { $ok++; [void]$doneGrid.Add(@('√', 'A', $name, 1)) }
      'Geplant (DryRun)'    { $planned++; [void]$doneGrid.Add(@('√', '3', $name, 1)) }
      'Bereits installiert' { $present++ }
      default {
        if ($handedOver) { $loaded++; $name += ' (geladen)' }
        [void]$waitGrid.Add(@('○', '8', $name, 1))
      }
    }
  }
  if ($present) { [void]$doneGrid.Add(@('√', '2', "$present schon da", $present)) }
  $installs = $installing.Count
  $installing.AddRange($active); $active = $installing

  # ---- Hoehe planen: was wie viele Zeilen bekommt
  $prereq = @($PrereqRows | Where-Object { $null -ne $_ })
  $columns = [int][Math]::Max(1, [Math]::Floor($Width / 29))
  $waitRows = [int][Math]::Ceiling($waitGrid.Count / $columns)
  $doneRows = [int][Math]::Ceiling($doneGrid.Count / $columns)
  $hasWait = ($retry.Count + $waitGrid.Count) -gt 0
  $hasDone = ($errors.Count + $doneGrid.Count + $present) -gt 0
  $blanks = 0; $total = 2
  if ($prereq.Count) { $blanks++; $total += 1 + $prereq.Count }
  if ($active.Count) { $blanks++; $total += 1 + $active.Count }
  if ($hasWait) { $blanks++; $total += 1 + $retry.Count + $waitRows }
  if ($hasDone) { $blanks++; $total += 1 + $errors.Count + $doneRows }
  $over = $total + $blanks - $maxLines
  $dropBlanks = 0
  if ($over -gt 0 -and $over -le $blanks) { $dropBlanks = $over }   # nur Leerzeilen weg, dafuer bleibt jeder Name stehen
  elseif ($over -gt 0) {
    # Reihenfolge: Raster Fertig, Raster Wartend, Leerzeilen, Voraussetzungen ohne Warnung. Laufendes und Fehler bleiben.
    $cut = [Math]::Max(0, [Math]::Min($over, $doneRows - 1)); $doneRows -= $cut; $over -= $cut
    $cut = [Math]::Max(0, [Math]::Min($over, $waitRows - 1)); $waitRows -= $cut; $over -= $cut
    $dropBlanks = [Math]::Max(0, [Math]::Min($over, $blanks)); $over -= $dropBlanks
    if ($over -gt 0 -and $prereq.Count) {
      $warn = @($prereq | Where-Object { [string]$_.Status -eq 'Manuell nötig' -or [string]$_.Status -eq 'Fehlgeschlagen' })
      $over -= $prereq.Count - $warn.Count
      if (-not $warn.Count) { $over-- }   # dann faellt auch die Ueberschrift weg
      $prereq = $warn
    }
    $cut = [Math]::Max(0, [Math]::Min($over, $doneRows)); $doneRows -= $cut; $over -= $cut
    $cut = [Math]::Max(0, [Math]::Min($over, $waitRows)); $waitRows -= $cut; $over -= $cut
    # winzige Fenster: auch Ueberschriften ohne eigene Zeilen und die Voraussetzungen machen den Fehlern Platz
    if ($over -gt 0 -and $hasWait -and -not $retry.Count) { $hasWait = $false; $over-- }
    if ($over -gt 0 -and $hasDone -and -not $errors.Count) { $hasDone = $false; $over-- }
    if ($over -gt 0) { $prereq = @() }
  }

  # ---- Zeilen bauen
  $lines = New-Object Collections.ArrayList

  $title = ' ' + [string]$Head.Title
  $elapsed = [TimeSpan]::Zero
  if ($null -ne $Head.Elapsed) { $elapsed = [TimeSpan]$Head.Elapsed }
  $time = 'Laufzeit {0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($elapsed.TotalHours), $elapsed.Minutes, $elapsed.Seconds
  $gap = ' ' * [Math]::Max(1, $Width - 1 - $title.Length - $time.Length)
  [void]$lines.Add((New-ScreenLine $Width @($title, 'F', $gap, '7', $time, '7')))

  $done = [int]$Head.Done; $all = [int]$Head.Total
  $errorText = ''
  if ([int]$Head.Failed -gt 0) { $errorText = '   {0} Fehler' -f [int]$Head.Failed }
  $note = ''
  if ($Head.Note) { $note = '  ' + [string]$Head.Note }
  $counts = "  $done von $all fertig"
  # 70 Zeichen, in schmalen Fenstern so viel kuerzer, dass die Zahlen dahinter noch Platz haben
  $barW = [Math]::Max(10, [Math]::Min(70, [Math]::Min($Width - 49, $Width - 1 - $counts.Length - $errorText.Length - $note.Length)))
  $filled = 0
  if ($all -gt 0) { $filled = [int][Math]::Max(0, [Math]::Min($barW, [Math]::Floor($barW * $done / $all))) }
  [void]$lines.Add((New-ScreenLine $Width @(' ', '7', ('▄' * $filled), 'A', ('▄' * ($barW - $filled)), '8',
        $counts, 'F', $errorText, 'C', $note, '7')))

  $blank = @{ Text = ''; Colors = '' }

  if ($prereq.Count) {
    if ($dropBlanks -gt 0) { $dropBlanks-- } else { [void]$lines.Add($blank) }
    [void]$lines.Add((New-HeadLine $Width 'Voraussetzungen' ''))
    foreach ($p in $prereq) {
      $color = '7'
      switch ([string]$p.Status) {
        'Erfolgreich'         { $sym = '√'; $symColor = 'A' }
        'Bereits installiert' { $sym = '√'; $symColor = '2' }
        'Geplant (DryRun)'    { $sym = '√'; $symColor = '3' }
        'Manuell nötig'       { $sym = '!'; $symColor = 'E'; $color = 'E' }
        'Fehlgeschlagen'      { $sym = '×'; $symColor = 'C'; $color = 'C' }
        'Wartend'             { $sym = '○'; $symColor = '8' }
        default               { $sym = '►'; $symColor = 'B' }
      }
      $text = [string]$p.Name
      if ($p.Message) { $text += ': ' + [string]$p.Message }
      [void]$lines.Add((New-ScreenLine $Width @(" $sym ", $symColor, $text, $color)))
    }
  }

  # Spalten: erst fallen Meldung und Methode weg, dann schrumpft der Balken bis 10, dann der Name (Symbol 3, Status 14, Wert 14)
  $nameW = 32
  $barW = [Math]::Min(26, $Width - 31 - $nameW)
  if ($barW -lt 10) { $barW = 10; $nameW = [int][Math]::Max(4, [Math]::Min(32, $Width - 41)) }

  if ($active.Count) {
    if ($dropBlanks -gt 0) { $dropBlanks-- } else { [void]$lines.Add($blank) }
    $extra = @()
    if ($downloads) { $extra += '{0} Download{1}' -f $downloads, $(if ($downloads -ne 1) { 's' }) }
    if ($installs) { $extra += '{0} Installation{1}' -f $installs, $(if ($installs -ne 1) { 'en' }) }
    [void]$lines.Add((New-HeadLine $Width ('Gerade aktiv ({0})' -f $active.Count) ($extra -join ', ')))

    # Laufanimation: ein 5 Zeichen langer Block pendelt
    $travel = $barW - 5
    $pos = [Math]::Abs($Tick) % (2 * $travel)
    if ($pos -gt $travel) { $pos = 2 * $travel - $pos }

    foreach ($a in $active) {
      $name = $a[0]; $status = $a[1]; $it = $a[2]
      $progress = [int]$it.Progress
      if ($status -eq 'Installiert gerade') { $word = 'Installiert'; $color = 'E'; $real = $progress -gt 0 -and $progress -lt 100 }
      elseif ($status -eq 'Lädt herunter') { $word = 'Lädt'; $color = 'B'; $real = $progress -gt 0 }
      else { $word = 'Prüft'; $color = '7'; $real = $false }
      $value = ''
      if ($real) {
        $progress = [Math]::Min(100, $progress)
        $n = [int][Math]::Floor($barW * $progress / 100)
        $b1 = '▄' * $n; $c1 = $color; $b2 = '▄' * ($barW - $n); $c2 = '8'; $b3 = ''
        $value = '  {0,3} %' -f $progress
      } else {
        $b1 = '▄' * $pos; $c1 = '8'; $b2 = '▄▄▄▄▄'; $c2 = $color; $b3 = '▄' * ($travel - $pos)
        if ($status -eq 'Installiert gerade') {
          $t = $Since[[string]$it.Key]
          if ($null -eq $t) { $t = [TimeSpan]::Zero }
          $value = '  seit {0}:{1:00}' -f [int][Math]::Floor($t.TotalMinutes), $t.Seconds
        }
      }
      $method = [string]$it.Method
      if (31 + $nameW + $barW + $method.Length -gt $Width) { $method = '' }
      $attempt = ''
      if ([int]$it.Attempt -gt 1) { $attempt = '{0}. Versuch   ' -f [int]$it.Attempt }
      $message = [string]$it.Message
      # passt die Methode nicht mehr, ist auch fuer Versuch und Meldung kein Platz
      if ($Width -lt 40 + $nameW + $barW) { $attempt = ''; $message = '' }
      if ($name.Length -gt $nameW - 1) { $name = $name.Substring(0, $nameW - 2) + '…' }
      [void]$lines.Add((New-ScreenLine $Width @(' ► ', $color, $name.PadRight($nameW), 'F', $word.PadRight(14), $color,
            $b1, $c1, $b2, $c2, $b3, '8', $value.PadRight(14), '7', $method.PadRight(9), '8', $attempt, 'E', $message, '7')))
    }
  }

  if ($hasWait) {
    if ($dropBlanks -gt 0) { $dropBlanks-- } else { [void]$lines.Add($blank) }
    $extra = ''
    if ($loaded) { $extra = "$loaded schon geladen" }
    [void]$lines.Add((New-HeadLine $Width ('Wartend ({0})' -f ($retry.Count + $waitGrid.Count)) $extra))
    foreach ($r in $retry) {
      $name = $r[2]
      if ($name.Length -gt $nameW - 1) { $name = $name.Substring(0, $nameW - 2) + '…' }
      [void]$lines.Add((New-ScreenLine $Width @(" $($r[0]) ", $r[1], $name.PadRight($nameW), 'F', $r[3], $r[1])))
    }
    Add-GridLines -Lines $lines -Cells $waitGrid -Rows $waitRows -Columns $columns -Width $Width
  }

  if ($hasDone) {
    if ($dropBlanks -gt 0) { $dropBlanks-- } else { [void]$lines.Add($blank) }
    $extra = @()
    if ($ok) { $extra += "$ok installiert" }
    if ($present) { $extra += "$present schon da" }
    if ($failed) { $extra += "$failed fehlgeschlagen" }
    if ($manual) { $extra += "$manual manuell" }
    if ($planned) { $extra += "$planned geplant" }
    [void]$lines.Add((New-HeadLine $Width ('Fertig ({0})' -f ($ok + $present + $failed + $manual + $planned)) ($extra -join ', ')))
    foreach ($r in $errors) {
      $name = $r[2]
      if ($name.Length -gt $nameW - 1) { $name = $name.Substring(0, $nameW - 2) + '…' }
      [void]$lines.Add((New-ScreenLine $Width @(" $($r[0]) ", $r[1], $name.PadRight($nameW), 'F', $r[3], $r[1])))
    }
    Add-GridLines -Lines $lines -Cells $doneGrid -Rows $doneRows -Columns $columns -Width $Width
  }

  if ($lines.Count -gt $maxLines) { return @($lines.GetRange(0, $maxLines).ToArray()) }
  return @($lines.ToArray())
}

# ---------------------------------------------------------------- Konsole

function Initialize-ScreenApi {
  # Konsolenfunktionen, die das Fenster in einem Aufruf abfragen und viele Zeilen in einem Aufruf schreiben (Add-Type,
  # einmal je Prozess). Rueckgabe: $true, wenn sie da sind - sonst zeichnet Write-Screen Zeile fuer Zeile. Wirft nie.
  if ($null -ne $Script:ScreenApi) { return $Script:ScreenApi }
  $Script:ScreenApi = $false
  try {
    if (-not ('ReinstallScript.Screen2' -as [type])) {
      Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace ReinstallScript {
  public static class Screen2 {
    [StructLayout(LayoutKind.Sequential)] struct Coord { public short X; public short Y; }
    [StructLayout(LayoutKind.Sequential)] struct Rect { public short Left; public short Top; public short Right; public short Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct Info { public Coord Size; public Coord Cursor; public ushort Attributes; public Rect Window; public Coord Max; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Cell { public char Char; public ushort Attributes; }
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int id);
    [DllImport("kernel32.dll")] static extern bool GetConsoleScreenBufferInfo(IntPtr console, out Info info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool WriteConsoleOutputW(IntPtr console, [In] Cell[] cells, Coord size, Coord from, ref Rect to);

    // Breite, Hoehe, oberste Zeile und Farben des Fensters; null ohne echte Konsole
    public static int[] GetWindow() {
      Info i;
      if (!GetConsoleScreenBufferInfo(GetStdHandle(-11), out i)) return null;
      return new int[] { i.Window.Right - i.Window.Left + 1, i.Window.Bottom - i.Window.Top + 1, i.Window.Top, i.Attributes };
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Font {
      public uint Size; public uint Index; public Coord Cell; public uint Family; public uint Weight;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Face;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetCurrentConsoleFontEx(IntPtr console, bool max, ref Font font);

    // Name der Konsolenschrift; null ohne echte Konsole
    public static string GetFontName() {
      Font f = new Font();
      f.Size = (uint)Marshal.SizeOf(typeof(Font));
      return GetCurrentConsoleFontEx(GetStdHandle(-11), false, ref f) ? f.Face : null;
    }
    // Schreibt alle Zeilen ab Zeile top auf einmal; colors: je Zeichen eine Hex-Ziffer, Hintergrund aus attributes
    public static bool WriteRows(int top, string[] rows, string[] colors, int attributes) {
      int width = rows[0].Length;
      Cell[] cells = new Cell[width * rows.Length];
      for (int r = 0; r < rows.Length; r++) {
        for (int c = 0; c < width; c++) {
          int color = 7;
          if (c < colors[r].Length) { char h = colors[r][c]; color = h >= 'A' ? h - 'A' + 10 : h - '0'; }
          cells[r * width + c].Char = c < rows[r].Length ? rows[r][c] : ' ';
          cells[r * width + c].Attributes = (ushort)((attributes & 0xF0) | color);
        }
      }
      Coord size; size.X = (short)width; size.Y = (short)rows.Length;
      Coord from; from.X = 0; from.Y = 0;
      Rect to; to.Left = 0; to.Top = (short)top; to.Right = (short)(width - 1); to.Bottom = (short)(top + rows.Length - 1);
      return WriteConsoleOutputW(GetStdHandle(-11), cells, size, from, ref to);
    }
  }
}
'@
    }
    $Script:ScreenApi = $true
  } catch { }
  return $Script:ScreenApi
}

function Get-ScreenWindow {
  # Groesse, oberste Zeile und Farben des Konsolenfensters. Wirft ohne echte Konsole.
  if (Initialize-ScreenApi) {
    $i = [ReinstallScript.Screen2]::GetWindow()
    if ($null -ne $i) { return @{ Width = $i[0]; Height = $i[1]; Top = $i[2]; Attributes = $i[3] } }
  }
  return @{ Width = [Console]::WindowWidth; Height = [Console]::WindowHeight; Top = [Console]::WindowTop; Attributes = 0 }
}

function Write-ScreenBlock {
  # Schreibt aufeinanderfolgende Zeilen in einem Aufruf. $false: ging nicht, dann Zeile fuer Zeile (Write-Screen).
  param([int]$Top, [string[]]$Rows, [string[]]$Colors, [int]$Attributes)
  if (-not (Initialize-ScreenApi)) { return $false }
  return [ReinstallScript.Screen2]::WriteRows($Top, $Rows, $Colors, $Attributes)
}

function Initialize-Screen {
  try { [Console]::CursorVisible = $false } catch { }
  try { Clear-Host } catch { }
  $Script:ScreenCache = @{}
  $Script:ScreenSig = ''
  $Script:ScreenTop = -1
  $Script:ScreenLastCount = 0
  $Script:ScreenSince = @{}
  $Script:ScreenClock = [Diagnostics.Stopwatch]::StartNew()
  $Script:ScreenRaster = $false
  try { if (Initialize-ScreenApi) { $Script:ScreenRaster = [ReinstallScript.Screen2]::GetFontName() -ceq 'Terminal' } } catch { }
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
     bleibt frei. Fenstergroesse kann sich aendern -> alles in try/catch, nie eine Exception nach aussen.
     Ein Bild = ein Schreibaufruf: Auf voll ausgelasteten PCs wartet jeder Konsolenaufruf, Zeile fuer Zeile stand die
     Anzeige so bis zu 24 s still. #>
  param([hashtable]$Head, [hashtable[]]$PrereqRows, [hashtable[]]$Items)
  $oldFg = $null
  try {
    $win = Get-ScreenWindow
    $w = [Math]::Max(10, $win.Width - 1)
    $h = $win.Height
    $sig = '{0}x{1}' -f $w, $h
    if ($sig -ne $Script:ScreenSig) {
      if ($Script:ScreenSig -ne '') { Clear-Host }   # Groesse geaendert: Reste im alten Layout entfernen
      $Script:ScreenCache = @{}
      $Script:ScreenSig = $sig
    }
    $top = $win.Top
    if ($top -ne $Script:ScreenTop) { $Script:ScreenCache = @{}; $Script:ScreenTop = $top }

    # Andere Threads aendern die Programme nebenher: je Bild eine Kopie, damit Zahlen und Zeilen zueinander passen
    $ms = $Script:ScreenClock.ElapsedMilliseconds
    $since = @{}
    $copies = [hashtable[]]@(foreach ($it in $Items) {
        if ($null -eq $it) { continue }
        $copy = $it.Clone()
        $key = [string]$copy.Key
        $status = [string]$copy.Status
        $seen = $Script:ScreenSince[$key]
        if ($null -eq $seen -or $seen.Status -ne $status) { $seen = @{ Status = $status; At = $ms }; $Script:ScreenSince[$key] = $seen }
        if ($status -eq 'Installiert gerade') { $since[$key] = [TimeSpan]::FromMilliseconds($ms - $seen.At) }
        $copy
      })
    $tick = [int][Math]::Floor($ms / 200)

    $lines = @(Get-ScreenLines -Head $Head -PrereqRows $PrereqRows -Items $copies -Width $w -Height $h -Tick $tick -Since $since)
    $count = [Math]::Min([Math]::Max($lines.Count, $Script:ScreenLastCount), $h - 1)   # letzte Fensterzeile nie beschreiben
    $new = @{}
    $changed = @(for ($i = 0; $i -lt $count; $i++) {
        if ($i -lt $lines.Count) { $text = $lines[$i].Text.PadRight($w); $colors = $lines[$i].Colors.PadRight($w, [char]'7') }
        else { $text = ' ' * $w; $colors = '7' * $w }
        $new[$i] = @{ Text = $text; Colors = $colors }
        $c = $Script:ScreenCache[$i]
        if (-not $c -or $c.Text -cne $text -or $c.Colors -cne $colors) { $i }
      })
    if ($changed.Count) {
      $first = $changed[0]; $n = $changed[-1] - $first + 1
      $rows = New-Object string[] $n; $rowColors = New-Object string[] $n
      for ($i = 0; $i -lt $n; $i++) { $rows[$i] = $new[$first + $i].Text; $rowColors[$i] = $new[$first + $i].Colors }
      if (-not (Write-ScreenBlock -Top ($top + $first) -Rows $rows -Colors $rowColors -Attributes $win.Attributes)) {
        $oldFg = [Console]::ForegroundColor
        foreach ($i in $changed) {
          [Console]::SetCursorPosition(0, $top + $i)
          foreach ($run in [regex]::Matches($new[$i].Colors, '(.)\1*')) {   # je Farbabschnitt ein Aufruf
            [Console]::ForegroundColor = [ConsoleColor][Convert]::ToInt32($run.Value.Substring(0, 1), 16)
            [Console]::Write($new[$i].Text.Substring($run.Index, $run.Length))
          }
        }
      }
      foreach ($i in $changed) { $Script:ScreenCache[$i] = $new[$i] }
    }
    $Script:ScreenLastCount = $lines.Count
  } catch {
    # Fenstergroesse hat sich waehrend des Zeichnens geaendert o. ae.: naechstes Bild versucht es neu
    $Script:ScreenCache = @{}
  } finally {
    if ($null -ne $oldFg) { try { [Console]::ForegroundColor = $oldFg } catch { } }
  }
}
