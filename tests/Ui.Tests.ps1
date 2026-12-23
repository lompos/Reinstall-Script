. "$PSScriptRoot\..\lib\Common.ps1"
. "$PSScriptRoot\..\lib\Ui.ps1"

function New-TestItem {
  param([string]$Name, [string]$Status = 'Wartend', [int]$Progress = 0, [string]$Method = 'winget', [int]$Attempt = 1,
    [string]$Message = '', [string]$Reason = '', [bool]$HandedOver = $false)
  @{ Key = $Name; Name = $Name; Status = $Status; Progress = $Progress; Method = $Method; Attempt = $Attempt; MaxAttempts = 3
     Message = $Message; Reason = $Reason; HandedOver = $HandedOver }
}
function New-TestHead {
  param([int]$Done = 0, [int]$Total = 0, [int]$Failed = 0, [int]$Seconds = 0, [string]$Note = '')
  @{ Title = 'Reinstall-Script 1.2.0'; Done = $Done; Total = $Total; Failed = $Failed; Elapsed = [TimeSpan]::FromSeconds($Seconds); Note = $Note }
}
function Get-Lines {
  param($Items = @(), $PrereqRows = @(), $Head = (New-TestHead), [int]$Width = 119, [int]$Height = 60, [int]$Tick = 0, [hashtable]$Since = @{})
  @(Get-ScreenLines -Head $Head -PrereqRows $PrereqRows -Items $Items -Width $Width -Height $Height -Tick $Tick -Since $Since)
}
function Get-Text { param($Lines) (@($Lines) | ForEach-Object { $_.Text }) -join "`n" }
function Get-Section {
  # Zeilen unter der Ueberschrift -Name bis zur naechsten Ueberschrift oder Leerzeile
  param($Lines, [string]$Name)
  $in = $false
  foreach ($l in @($Lines)) {
    if ($l.Text -match '^ ── ') { $in = $l.Text.StartsWith(" ── $Name"); continue }
    if ($l.Text -eq '') { $in = $false }
    if ($in) { $l }
  }
}
function Get-ColorOf {
  # Farbziffer des ersten Zeichens von -Part in der Zeile
  param($Line, [string]$Part)
  [string]$Line.Colors[$Line.Text.IndexOf($Part)]
}

Describe 'Kopf: Titel, Laufzeit und Gesamtbalken' {
  It 'Titel links weiß, Laufzeit rechts' {
    $l = (Get-Lines -Head (New-TestHead -Seconds 462))[0]
    $l.Text | Should Match '^ Reinstall-Script 1\.2\.0 +Laufzeit 00:07:42$'
    $l.Text.Length | Should Be 118
    Get-ColorOf $l 'Reinstall' | Should Be 'F'
    Get-ColorOf $l 'Laufzeit' | Should Be '7'
  }
  It 'zählt Stunden über 24 weiter' {
    (Get-Lines -Head (New-TestHead -Seconds 90000))[0].Text | Should Match 'Laufzeit 25:00:00$'
  }
  It 'Balken 70 breit, gefüllt grün, Rest dunkelgrau, Zahlen dahinter' {
    $l = (Get-Lines -Head (New-TestHead -Done 18 -Total 42 -Failed 1 -Note 'DryRun | Inventar'))[1]
    $l.Text | Should Match '^ ▄{70}  18 von 42 fertig   1 Fehler  DryRun \| Inventar$'
    $l.Colors.Substring(1, 30) | Should Be ('A' * 30)
    $l.Colors.Substring(31, 40) | Should Be ('8' * 40)
    Get-ColorOf $l '18 von' | Should Be 'F'
    Get-ColorOf $l '1 Fehler' | Should Be 'C'
    Get-ColorOf $l 'DryRun' | Should Be '7'
  }
  It 'ohne Fehler steht kein Fehlerzähler da, mit dreien "3 Fehler"' {
    (Get-Lines -Head (New-TestHead -Total 3))[1].Text | Should Not Match 'Fehler'
    (Get-Lines -Head (New-TestHead -Total 3 -Failed 3))[1].Text | Should Match '3 Fehler'
  }
  It 'kommt mit 0 Programmen und bei 80 Zeichen zurecht' {
    (Get-Lines)[1].Text | Should Match '0 von 0 fertig'
    (Get-Lines -Head (New-TestHead -Done 18 -Total 42 -Failed 1 -Note 'DryRun | Inventar') -Width 79)[1].Text | Should Match '18 von 42 fertig   1 Fehler  DryRun \| Inventar$'
  }
}

Describe 'Bereiche: jeder Status an seinem Platz' {
  $items = @(
    New-TestItem 'Alpha' 'Prüfe'
    New-TestItem 'Bravo' 'Lädt herunter' 40
    New-TestItem 'Charlie' 'Installiert gerade'
    New-TestItem 'Delta' 'Wartend'
    New-TestItem 'Echo' 'Lädt herunter' 100 -HandedOver $true
    New-TestItem 'Foxtrot' 'Wiederholung geplant' -Message 'Fehlercode 1603'
    New-TestItem 'Golf' 'Erfolgreich' 100
    New-TestItem 'Hotel' 'Geplant (DryRun)' 100
    New-TestItem 'India' 'Bereits installiert' 100
    New-TestItem 'Juliett' 'Fehlgeschlagen' 100 -Reason 'Zeitüberschreitung' -Message 'andere Meldung'
    New-TestItem 'Kilo' 'Manuell nötig' 100 -Message 'Manuell nötig: https://example.org'
    New-TestItem 'VALORANT (EU) – bringt Riot Client + Vanguard mit' 'Wartend'
  )
  $lines = Get-Lines -Items $items -PrereqRows @(@{ Name = 'winget'; Status = 'Erfolgreich'; Message = '1.30' }, @{ Name = 'Neustart'; Status = 'Manuell nötig'; Message = 'ausstehend' })
  $text = Get-Text $lines

  It 'Überschriften mit Anzahl und Zusatz, in fester Reihenfolge, durch Leerzeilen getrennt' {
    $heads = @($lines | Where-Object { $_.Text -match '^ ── ' } | ForEach-Object { $_.Text })
    $heads.Count | Should Be 4
    $heads[0] | Should Match '^ ── Voraussetzungen ─+$'
    $heads[1] | Should Match '^ ── Gerade aktiv \(3\) ─+ 1 Download, 1 Installation$'
    $heads[2] | Should Match '^ ── Wartend \(4\) ─+ 1 schon geladen$'
    $heads[3] | Should Match '^ ── Fertig \(5\) ─+ 1 installiert, 1 schon da, 1 fehlgeschlagen, 1 manuell, 1 geplant$'
    for ($i = 2; $i -lt $lines.Count; $i++) { if ($lines[$i].Text -match '^ ── ') { $lines[$i - 1].Text | Should Be '' } }
    foreach ($h in $heads) { ($h.Length -le 119) | Should Be $true }
  }
  It 'Voraussetzungen: Symbol, Name, Meldung' {
    $p = @(Get-Section $lines 'Voraussetzungen')
    $p[0].Text | Should Be ' √ winget: 1.30'
    Get-ColorOf $p[0] '√' | Should Be 'A'
    $p[1].Text | Should Be ' ! Neustart: ausstehend'
    Get-ColorOf $p[1] 'Neustart' | Should Be 'E'
  }
  It 'Gerade aktiv: Installation zuerst, sonst Listenreihenfolge' {
    $a = @(Get-Section $lines 'Gerade aktiv')
    $a.Count | Should Be 3
    $a[0].Text | Should Match '^ ► Charlie +Installiert +▄{26}'
    $a[1].Text | Should Match '^ ► Alpha +Prüft +▄{26}'
    $a[2].Text | Should Match '^ ► Bravo +Lädt +▄{26} +40 % +winget$'
  }
  It 'Wartend: Wiederholung zuerst als eigene Zeile, dann das Raster mit (geladen) und Kurznamen' {
    $w = @(Get-Section $lines 'Wartend')
    $w[0].Text | Should Match '^ × Foxtrot +Fehlercode 1603, wird noch einmal versucht$'
    Get-ColorOf $w[0] '×' | Should Be 'C'
    $w[1].Text | Should Match '^ ○ Delta +○ Echo \(geladen\) +○ VALORANT \(EU\)$'
    Get-ColorOf $w[1] '○' | Should Be '8'
    $w.Count | Should Be 2
    $text | Should Not Match 'Vanguard'
  }
  It 'Fertig: Fehler und Handarbeit zuerst mit Grund, dann das Raster mit "schon da" zuletzt' {
    $f = @(Get-Section $lines 'Fertig')
    $f[0].Text | Should Match '^ × Juliett +Zeitüberschreitung$'
    Get-ColorOf $f[0] '×' | Should Be 'C'
    $f[1].Text | Should Match '^ ! Kilo +Manuell nötig: https://example.org$'
    Get-ColorOf $f[1] '!' | Should Be '6'
    $f[2].Text | Should Match '^ √ Golf +√ Hotel +√ 1 schon da$'
    Get-ColorOf $f[2] '√' | Should Be 'A'
    $f[2].Colors[$f[2].Text.IndexOf('√ Hotel')] | Should Be '3'
    $f.Count | Should Be 3
    $text | Should Not Match 'India'
  }
  It 'leere Bereiche fehlen' {
    $t = Get-Text (Get-Lines -Items @(New-TestItem 'Alpha' 'Wartend'))
    $t | Should Match '── Wartend \(1\)'
    $t | Should Not Match 'Voraussetzungen|Gerade aktiv|Fertig \('
  }
}

Describe 'Get-StatusColor' {
  It 'Fehlgeschlagen ist rot' { Get-StatusColor -Status 'Fehlgeschlagen' | Should Be ([ConsoleColor]::Red) }
  It 'liefert alle festgelegten Farben' {
    $expected = [ordered]@{
      'Wartend' = 'Gray'; 'Prüfe' = 'Cyan'; 'Lädt herunter' = 'Blue'; 'Installiert gerade' = 'Yellow'
      'Erfolgreich' = 'Green'; 'Bereits installiert' = 'DarkGreen'; 'Fehlgeschlagen' = 'Red'
      'Wiederholung geplant' = 'Magenta'; 'Manuell nötig' = 'DarkYellow'; 'Geplant (DryRun)' = 'DarkCyan'
    }
    foreach ($k in $expected.Keys) {
      (Get-StatusColor -Status $k).ToString() | Should Be $expected[$k]
    }
  }
  It 'faellt bei unbekanntem Status auf Gray' { Get-StatusColor -Status 'Quatsch' | Should Be ([ConsoleColor]::Gray) }
}

Describe 'Compress-PrereqRows (Platz für die Programme)' {
  It 'fasst Erledigtes zusammen, Warnungen und Laufendes bleiben' {
    $rows = @(
      @{ Name='System'; Status='Erfolgreich'; Message='Windows 11' }, @{ Name='Neustart'; Status='Manuell nötig'; Message='Warnung: Neustart ausstehend' },
      @{ Name='winget'; Status='Erfolgreich'; Message='1.30' }, @{ Name='Laufzeiten'; Status='Installiert gerade'; Message='3/8 fertig' }
    )
    $c = @(Compress-PrereqRows -Rows $rows)
    ($c | ForEach-Object { $_.Name }) -join '|' | Should Be '2 erledigt|Neustart|Laufzeiten'
    $c[0].Status | Should Be 'Erfolgreich'
    $c[0].Message | Should Be 'System, winget'
  }
  It 'eine einzelne Zeile oder keine bleibt, wie sie ist' {
    @(Compress-PrereqRows -Rows @(@{ Name='System'; Status='Erfolgreich'; Message='x' }))[0].Name | Should Be 'System'
    @(Compress-PrereqRows -Rows @()).Count | Should Be 0
  }
}

Describe 'Balken und Laufanimation' {
  It 'Lädt mit Stand: echter Balken und Prozent' {
    $a = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Lädt herunter' 58)) 'Gerade aktiv')[0]
    $at = $a.Text.IndexOf('▄')
    $a.Colors.Substring($at, 26) | Should Be (('B' * 15) + ('8' * 11))
    $a.Text | Should Match ' 58 % '
  }
  It 'Installiert mit Zwischenstand (winget lädt dabei noch): echter Balken' {
    $a = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Installiert gerade' 50)) 'Gerade aktiv')[0]
    $a.Colors.Substring($a.Text.IndexOf('▄'), 26) | Should Be (('E' * 13) + ('8' * 13))
    $a.Text | Should Match ' 50 % '
  }
  It 'Installiert bei 0 oder 100: Animation und "seit m:ss", nie ein Prozentwert' {
    foreach ($p in 0, 100) {
      $items = @(New-TestItem 'Alpha' 'Installiert gerade' $p)
      $a = @(Get-Section (Get-Lines -Items $items -Since @{ Alpha = [TimeSpan]::FromSeconds(102) }) 'Gerade aktiv')[0]
      $a.Text | Should Match 'seit 1:42'
      $a.Text | Should Not Match '%'
      ($a.Colors.Substring($a.Text.IndexOf('▄'), 26) -replace '8') | Should Be 'EEEEE'
    }
  }
  It 'Lädt ohne Stand und Prüft: Animation ohne 0 %' {
    foreach ($s in 'Lädt herunter', 'Prüfe') {
      $a = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' $s 0)) 'Gerade aktiv')[0]
      $a.Text | Should Not Match '%'
    }
  }
  It 'der Tick ändert nur den Balken, der Block pendelt und bleibt 5 Zeichen lang' {
    $items = @(New-TestItem 'Alpha' 'Installiert gerade' 0)
    $first = Get-Lines -Items $items -Tick 0
    $at = @(Get-Section $first 'Gerade aktiv')[0].Text.IndexOf('▄')
    $seen = @{}
    foreach ($t in 0..50) {
      $l = Get-Lines -Items $items -Tick $t
      Get-Text $l | Should Be (Get-Text $first)
      $a = @(Get-Section $l 'Gerade aktiv')[0]
      $bar = $a.Colors.Substring($at, 26)
      $bar | Should Match '^8*E{5}8*$'
      $seen[$bar.IndexOf('E')] = 1
      $b = @(Get-Section $first 'Gerade aktiv')[0].Colors
      $a.Colors.Remove($at, 26) | Should Be ($b.Remove($at, 26))
    }
    $seen.Count | Should Be 22
  }
  It 'Versuch erst ab dem zweiten, Meldung dahinter' {
    $a = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Lädt herunter' 5)) 'Gerade aktiv')[0]
    $a.Text | Should Not Match 'Versuch'
    $b = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Lädt herunter' 5 -Attempt 2 -Message 'choco')) 'Gerade aktiv')[0]
    $b.Text | Should Match 'winget +2\. Versuch +choco$'
    Get-ColorOf $b '2. Versuch' | Should Be 'E'
    $c = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Lädt herunter' 5 -Message ('x' * 100))) 'Gerade aktiv')[0]
    $c.Text.Length | Should Be 119
    $c.Text | Should Match 'x…$'
  }
}

Describe 'Schmale Fenster' {
  $item = New-TestItem 'Ein sehr sehr langer Programmname der nicht passt' 'Lädt herunter' 58 -Attempt 2 -Message 'eine lange Meldung dazu'
  It 'bei 80 Zeichen bleiben Name, Status, Balken und Prozent' {
    $a = @(Get-Section (Get-Lines -Items @($item) -Width 79) 'Gerade aktiv')[0]
    $a.Text | Should Match '^ ► Ein sehr sehr langer Programm\w*…? +Lädt +▄{10,26} +58 %'
    ($a.Text.Length -le 79) | Should Be $true
  }
  It 'zuerst fällt Methode und Meldung weg, dann schrumpft der Balken bis 10, dann der Name' {
    $bars = foreach ($w in 119, 90, 70, 50) {
      $a = @(Get-Section (Get-Lines -Items @($item) -Width $w) 'Gerade aktiv')[0]
      @($a.Text.ToCharArray() | Where-Object { $_ -eq [char]0x2584 }).Count
    }
    $bars -join ',' | Should Be '26,26,10,10'
  }
  It 'setzt kein … hinter eine Zeile, die nur aus Leerzeichen herausragt' {
    $a = @(Get-Section (Get-Lines -Items @(New-TestItem 'Alpha' 'Lädt herunter' 58) -Width 79) 'Gerade aktiv')[0]
    $a.Text | Should Match '58 %$'
  }
  It 'Raster hat bei 80 Zeichen zwei Spalten' {
    $items = @(1..4 | ForEach-Object { New-TestItem "P$_" })
    @(Get-Section (Get-Lines -Items $items -Width 79) 'Wartend').Count | Should Be 2
  }
}

Describe 'Höhe und Breite' {
  $mix = @(
    1..8 | ForEach-Object { New-TestItem "Aktiv$_" 'Lädt herunter' 10 }
    1..20 | ForEach-Object { New-TestItem "Wartet$_" }
    1..30 | ForEach-Object { New-TestItem "Fertig$_" 'Erfolgreich' 100 }
    New-TestItem 'Nochmal' 'Wiederholung geplant' -Message 'x'
    New-TestItem 'Kaputt' 'Fehlgeschlagen' -Reason 'Timeout'
    New-TestItem 'Hand' 'Manuell nötig' -Reason 'Seite'
  )
  $pre = @(@{ Name = '9 erledigt'; Status = 'Erfolgreich'; Message = ('a, ' * 60) }, @{ Name = 'Neustart'; Status = 'Manuell nötig'; Message = 'ausstehend' })

  It 'nie mehr als Höhe-1 Zeilen, nie breiter, je Zeichen genau eine Farbe, keine Exception' {
    $bad = @()
    foreach ($w in 10, 11, 20, 29, 30, 40, 50, 63, 79, 80, 100, 119, 120, 200, 300) {
      foreach ($h in 2, 3, 4, 5, 6, 8, 10, 12, 15, 18, 20, 25, 29, 30, 40, 100) {
        $lines = @(Get-Lines -Items $mix -PrereqRows $pre -Width $w -Height $h -Head (New-TestHead -Done 33 -Total 61 -Failed 3 -Note 'DryRun | Wiederholung in 30 s'))
        if ($lines.Count -gt $h - 1) { $bad += "$w x $h Zeilen $($lines.Count)" }
        foreach ($l in $lines) {
          if ($l.Text.Length -gt $w -or $l.Text.Length -ne $l.Colors.Length -or $l.Colors -notmatch '^[0-9A-F]*$') { $bad += "$w x ${h}: $($l.Text)" }
        }
      }
    }
    $bad.Count | Should Be 0
  }
  It 'spart zuerst im Raster Fertig: letzter Eintrag "… n weitere"' {
    $t = Get-Text (Get-Lines -Items $mix -PrereqRows $pre -Height 30)
    $t | Should Match '√ Fertig1 '
    $t | Should Match '… \d+ weitere'
    foreach ($i in 1..20) { $t | Should Match "○ Wartet$i\b" }
    $shown = [regex]::Matches($t, '√ Fertig\d+').Count
    [int][regex]::Match($t, '… (\d+) weitere').Groups[1].Value | Should Be (30 - $shown)
  }
  It 'Laufendes und Fehler bleiben am längsten' {
    $t = Get-Text (Get-Lines -Items $mix -PrereqRows $pre -Height 20)
    foreach ($n in 'Aktiv1', 'Aktiv8', 'Nochmal', 'Kaputt', 'Hand') { $t | Should Match $n }
  }
  It 'lässt bei Platznot Voraussetzungen ohne Warnung weg, die Warnung bleibt' {
    $t = Get-Text (Get-Lines -Items $mix -PrereqRows $pre -Height 21)
    $t | Should Not Match '9 erledigt'
    $t | Should Match 'Neustart'
  }
  It 'zeigt alles ohne Hinweis, wenn es passt' {
    Get-Text (Get-Lines -Items @($mix[0..10]) -Height 40) | Should Not Match 'weitere'
  }
  It '45 Programme passen bei 119x29 ohne "… weitere" (jede Verteilung von Wartend und Fertig)' {
    $prereq = @(@{ Name = '9 erledigt'; Status = 'Erfolgreich'; Message = 'System' }, @{ Name = 'Neustart'; Status = 'Manuell nötig'; Message = 'ausstehend' })
    foreach ($done in 0..38) {
      $items = @(
        1..6 | ForEach-Object { New-TestItem "A$_" 'Lädt herunter' 10 }
        New-TestItem 'R1' 'Wiederholung geplant' -Message 'x'
        if ($done -gt 0) { 1..$done | ForEach-Object { New-TestItem "D$_" 'Erfolgreich' } }
        if ($done -lt 38) { 1..(38 - $done) | ForEach-Object { New-TestItem "W$_" } }
      )
      $items.Count | Should Be 45
      $t = Get-Text (Get-Lines -Items $items -PrereqRows $prereq -Height 29)
      $t | Should Not Match 'weitere'
      $missing = @($items | Where-Object { $t -notmatch ('\b' + $_.Name + '\b') })
      "$done fehlen: $($missing.Count)" | Should Be "$done fehlen: 0"
    }
  }
}

Describe 'Rasterschrift der alten Konsole' {
  It 'ersetzt die Zeichen, die dort fehlen, ohne die Länge zu ändern' {
    $items = @(
      New-TestItem 'Alpha' 'Lädt herunter' 50; New-TestItem ('n' * 60); New-TestItem 'Golf' 'Erfolgreich'
    )
    $items[2].Message = 'a·b'
    $pre = @(@{ Name = 'winget'; Status = 'Erfolgreich'; Message = 'a · b' })
    $normal = Get-Lines -Items $items -PrereqRows $pre
    $Script:ScreenRaster = $true
    try { $raster = Get-Lines -Items $items -PrereqRows $pre } finally { $Script:ScreenRaster = $false }
    Get-Text $normal | Should Match '√'
    Get-Text $normal | Should Match '►'
    Get-Text $normal | Should Match '○'
    Get-Text $normal | Should Match '…'
    Get-Text $raster | Should Not Match '[√►○…·]'
    Get-Text $raster | Should Match 'a - b'
    for ($i = 0; $i -lt $normal.Count; $i++) { $raster[$i].Text.Length | Should Be $normal[$i].Text.Length }
  }
}

Describe 'Write-Screen: ein Bild, ein Schreibvorgang' {
  # Bei voll ausgelasteter CPU wartet jeder einzelne Konsolenaufruf. Zeile für Zeile stand die Anzeige so bis zu 24 s still.
  $script:Blocks = New-Object System.Collections.ArrayList
  $script:Win = @{ Width = 100; Height = 30; Top = 5; Attributes = 7 }
  Mock Get-ScreenWindow { $script:Win }
  Mock Write-ScreenBlock { [void]$script:Blocks.Add(@{ Top = $Top; Rows = $Rows; Colors = $Colors }); $true }
  Mock Clear-Host { }
  $head = New-TestHead
  function New-TestRows { param([int]$Count) 1..$Count | ForEach-Object { New-TestItem "Programm $_" } }

  It 'alle geänderten Zeilen in einem Aufruf, Unverändertes gar nicht' {
    $items = @(New-TestRows 10)
    $script:Blocks.Clear(); Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items $items
    $script:Blocks.Count | Should Be 1
    $lines = Get-Lines -Head $head -Items $items -Width 99 -Height 30
    $script:Blocks[0].Top | Should Be 5
    $script:Blocks[0].Rows.Count | Should Be $lines.Count
    @($script:Blocks[0].Rows | Where-Object { $_.Length -ne 99 }).Count | Should Be 0   # letzte Spalte bleibt frei
    @($script:Blocks[0].Colors | Where-Object { $_.Length -ne 99 }).Count | Should Be 0

    Write-Screen -Head $head -PrereqRows @() -Items $items
    $script:Blocks.Count | Should Be 1

    $items[9].Name = 'Neu'
    Write-Screen -Head $head -PrereqRows @() -Items $items
    $script:Blocks.Count | Should Be 2
    $script:Blocks[1].Rows.Count | Should Be 1
    $script:Blocks[1].Rows[0] | Should Match 'Neu'
    $script:Blocks[1].Top | Should Be (5 + $lines.Count - 1)
  }
  It 'eine reine Farbänderung (Animation) wird geschrieben' {
    $items = @(New-TestItem 'Alpha' 'Installiert gerade')
    $script:Blocks.Clear(); Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items $items
    Start-Sleep -Milliseconds 450
    Write-Screen -Head $head -PrereqRows @() -Items $items
    $script:Blocks.Count | Should Be 2
    $script:Blocks[1].Rows.Count | Should Be 1
  }
  It 'merkt sich je Programm, seit wann der Status gilt; Initialize-Screen setzt zurück' {
    $items = @(New-TestItem 'Alpha' 'Installiert gerade')
    $script:Blocks.Clear(); Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items $items
    ($script:Blocks[0].Rows -join '') | Should Match 'seit 0:00'
    Start-Sleep -Milliseconds 1100
    Write-Screen -Head $head -PrereqRows @() -Items $items
    ($script:Blocks[1].Rows -join '') | Should Match 'seit 0:01'
    Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items $items
    ($script:Blocks[2].Rows -join '') | Should Match 'seit 0:00'
  }
  It 'werden es weniger Zeilen, werden die alten geleert' {
    $items = @(New-TestRows 20)
    $script:Blocks.Clear(); Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items $items
    $before = $script:Blocks[0].Rows.Count
    Write-Screen -Head $head -PrereqRows @() -Items @($items[0..2])
    $script:Blocks.Count | Should Be 2
    $last = $script:Blocks[1].Rows[$script:Blocks[1].Rows.Count - 1]
    $last.Trim() | Should Be ''
    ($script:Blocks[1].Top + $script:Blocks[1].Rows.Count) | Should Be (5 + $before)
  }
  It 'die letzte Fensterzeile bleibt frei' {
    $script:Win = @{ Width = 100; Height = 12; Top = 0; Attributes = 7 }
    $script:Blocks.Clear(); Initialize-Screen
    Write-Screen -Head $head -PrereqRows @() -Items @(New-TestRows 60)
    $script:Blocks.Count | Should Be 1
    ($script:Blocks[0].Rows.Count -le 11) | Should Be $true
  }
}

Describe 'Write-Screen in einem echten Konsolenfenster' {
  # Verstecktes Fenster: zwei Bilder zeichnen und Zeichen für Zeichen samt Farbe zurücklesen
  $code = @'
param([string]$Lib, [string]$Out, [string]$Mode)
try {
  . (Join-Path $Lib 'Common.ps1'); . (Join-Path $Lib 'Ui.ps1')
  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false   # wie Install.ps1
  $block = ${function:Write-ScreenBlock}; $used = @()
  function Write-ScreenBlock { param($Top, $Rows, $Colors, $Attributes) if ($Mode -eq 'zeilenweise') { return $false }; $r = & $block @PSBoundParameters; $script:used += $r; return $r }
  $lines = ${function:Get-ScreenLines}; $script:last = @()
  function Get-ScreenLines { param($Head, $PrereqRows, $Items, $Width, $Height, $Tick, $Since) $script:last = @(& $lines @PSBoundParameters); $script:last }
  function New-Item2 { param($n, $s, $p, $msg) @{ Key = $n; Name = $n; Status = $s; Progress = $p; Method = 'winget'; Attempt = 2; MaxAttempts = 3; Message = $msg; Reason = ''; HandedOver = $false } }
  $items = @(
    New-Item2 'Lädt äöüß' 'Lädt herunter' 40 'a · b'
    New-Item2 'Installiert ÄÖÜ' 'Installiert gerade' 0 ''
    New-Item2 ('Sehr langer Name ' * 4) 'Wartend' 0 ''
    New-Item2 'Nochmal' 'Wiederholung geplant' 0 'Fehlercode 1603'
    New-Item2 'Fertig' 'Erfolgreich' 100 ''
    New-Item2 'Probe' 'Geplant (DryRun)' 100 ''
    New-Item2 'Danach' 'Wartend' 0 ''
    New-Item2 'Hand' 'Manuell nötig' 100 'Seite öffnen'
  )
  $pre = @(@{ Name = 'Neustart'; Status = 'Manuell nötig'; Message = 'ausstehend' })
  $head = @{ Title = 'Bild 1'; Done = 3; Total = 7; Failed = 2; Elapsed = [TimeSpan]::FromSeconds(62); Note = 'DryRun · Test' }
  if ($Mode -eq 'zeilenweise') { [Console]::WindowWidth = 100 }   # nicht überall ist das Fenster 120 breit
  Initialize-Screen
  if (-not [ReinstallScript.Screen2]::GetFontName()) { throw 'Schriftname nicht lesbar' }
  $Script:ScreenRaster = $false
  Write-Screen -Head $head -PrereqRows $pre -Items $items
  $head.Title = 'Bild 2'; $items[2].Status = 'Erfolgreich'; $items[3].Status = 'Fehlgeschlagen'
  Write-Screen -Head $head -PrereqRows @() -Items $items
  $want = $script:last
  $w = [Console]::WindowWidth; $h = [Console]::WindowHeight; $top = [Console]::WindowTop
  $cells = $Host.UI.RawUI.GetBufferContents((New-Object Management.Automation.Host.Rectangle 0, $top, ($w - 1), ($top + $h - 2)))
  $bad = @()
  if ($Mode -ne 'zeilenweise' -and ($used -join ',') -ne 'True,True') { $bad += 'Block-Aufrufe: ' + ($used -join ',') }
  if ($want.Count -lt 12) { $bad += "nur $($want.Count) Zeilen ($w x $h)" }
  $all = ($want | ForEach-Object { $_.Text }) -join ''
  foreach ($code in 0x2500, 0x2584, 0x221A, 0xD7, 0x25BA, 0x25CB, 0x2026, 0xB7, 0xE4) { if ($all.IndexOf([char]$code) -lt 0) { $bad += 'Zeichen fehlt im Bild: {0:X4}' -f $code } }
  for ($r = 0; $r -lt $h - 1; $r++) {
    $text = ''; $col = ''
    $exp = ''; $expCol = ''
    if ($r -lt $want.Count) { $exp = $want[$r].Text; $expCol = $want[$r].Colors }
    for ($c = 0; $c -lt $w; $c++) {
      $ch = $cells[$r, $c].Character; $text += $ch
      if ($c -lt $exp.Length -and $exp[$c] -ne ' ') { $col += '{0:X}' -f [int]$cells[$r, $c].ForegroundColor } elseif ($c -lt $exp.Length) { $col += $expCol[$c] }
    }
    if ($text.TrimEnd() -cne $exp) { $bad += "Zeile ${r}: '$($text.TrimEnd())' statt '$exp'" }
    if ($col -cne $expCol) { $bad += "Zeile ${r}: Farben $col statt $expCol" }
  }
  $res = if ($bad.Count) { $bad -join '; ' } else { 'ok' }
} catch { $res = 'Fehler: ' + $_ + ' ' + $_.InvocationInfo.PositionMessage }
[IO.File]::WriteAllText($Out, $res)
'@
  $inner = Join-Path $TestDrive 'fenster.ps1'
  Set-Content -LiteralPath $inner -Value $code -Encoding UTF8
  $lib = (Resolve-Path "$PSScriptRoot\..\lib").Path
  foreach ($mode in 'ein Aufruf', 'zeilenweise') {
    It "Text und Farben stehen richtig da ($mode)" {
      $out = Join-Path $TestDrive ($mode + '.txt')
      $p = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Lib "{1}" -Out "{2}" -Mode "{3}"' -f $inner, $lib, $out, $mode)
      $p.WaitForExit(60000) | Should Be $true
      [IO.File]::ReadAllText($out) | Should Be 'ok'
    }
  }
}

Describe 'Write-Screen / Initialize-Screen / Restore-Screen' {
  It 'wirft nicht, auch ohne echte Konsole oder bei kleinem Fenster' {
    $items = @(1..60 | ForEach-Object { New-TestItem "Programm $_" })
    { Initialize-Screen } | Should Not Throw
    { Write-Screen -Head (New-TestHead) -PrereqRows @(@{ Name = 'x'; Status = 'Erfolgreich'; Message = '' }) -Items $items } | Should Not Throw
    $items[3].Status = 'Fehlgeschlagen'
    { Write-Screen -Head (New-TestHead) -PrereqRows @() -Items $items } | Should Not Throw
    { Write-Screen -Head @{} -PrereqRows $null -Items @($null) } | Should Not Throw
    { Restore-Screen } | Should Not Throw
  }
}
