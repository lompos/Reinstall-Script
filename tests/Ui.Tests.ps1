. "$PSScriptRoot\..\lib\Common.ps1"
. "$PSScriptRoot\..\lib\Ui.ps1"

Describe 'Format-ProgressBar' {
  It 'zeichnet 45 %' { Format-ProgressBar -Percent 45 -Width 10 | Should Be '[####------]  45%' }
  It 'begrenzt auf 0..100' {
    Format-ProgressBar -Percent 150 -Width 10 | Should Be '[##########] 100%'
    Format-ProgressBar -Percent -5 -Width 10 | Should Be '[----------]   0%'
  }
  It 'rundet die gefuellten Zeichen ab' {
    Format-ProgressBar -Percent 99 -Width 10 | Should Be '[#########-]  99%'
  }
}

Describe 'Format-Header' {
  It 'formatiert Fortschritt, Fehler und Laufzeit' {
    Format-Header -Done 12 -Total 50 -Failed 1 -Elapsed ([TimeSpan]::FromSeconds(271)) |
      Should Be 'Fortschritt: 12 von 50 fertig | Fehler: 1 | Laufzeit: 00:04:31'
  }
  It 'haengt die Notiz an' {
    Format-Header -Done 0 -Total 3 -Failed 0 -Elapsed ([TimeSpan]::Zero) -Note 'Wiederholung in 5 s' |
      Should Be 'Fortschritt: 0 von 3 fertig | Fehler: 0 | Laufzeit: 00:00:00 | Wiederholung in 5 s'
  }
  It 'zaehlt Stunden ueber 24 weiter' {
    Format-Header -Done 1 -Total 1 -Failed 0 -Elapsed ([TimeSpan]::FromHours(25)) | Should Match 'Laufzeit: 25:00:00$'
  }
}

Describe 'Format-StatusRow' {
  It 'hat genau die Breite und kürzt lange Namen' {
    $i = @{ Name = 'Ein sehr sehr langer Programmname der nicht passt'; Status='Lädt herunter'; Progress=50; Method='winget'; Attempt=1; MaxAttempts=3 }
    $r = Format-StatusRow -Item $i -Width 100
    $r.Length | Should Be 100
    $r | Should Match '…'
    $r | Should Match 'winget'
    $r | Should Match '1/3'
  }
  It 'passt bei kleiner Breite ebenfalls genau' {
    $i = @{ Name = 'Git'; Status='Wartend'; Progress=0; Method=''; Attempt=0; MaxAttempts=3 }
    (Format-StatusRow -Item $i -Width 40).Length | Should Be 40
  }
  It 'kommt mit fehlenden Feldern zurecht' {
    (Format-StatusRow -Item @{ Name = 'X' } -Width 90).Length | Should Be 90
  }
  It 'zeigt die Meldung hinter dem Versuch' {
    $i = @{ Name = 'Foo'; Status='Fehlgeschlagen'; Progress=0; Method='winget'; Attempt=3; MaxAttempts=3; Message='Timeout' }
    Format-StatusRow -Item $i -Width 120 | Should Match '3/3\s+Timeout'
  }
}

Describe 'Geladen und in der Warteschlange: wartet, lädt nicht mehr' {
  $wait = @{ Name = 'Foo'; Status = 'Lädt herunter'; HandedOver = $true; Progress = 100; Method = 'winget'; Attempt = 1; MaxAttempts = 3; Message = 'geladen, wartet auf Installation' }
  $load = @{ Name = 'Bar'; Status = 'Lädt herunter'; HandedOver = $false; Progress = 40; Method = 'winget'; Attempt = 1; MaxAttempts = 3 }
  It 'steht als Wartend da, sonst sieht es nach mehr als 5 Downloads gleichzeitig aus' {
    Format-StatusRow -Item $wait -Width 120 | Should Match '^Foo\s+Wartend\s+\[#+\] 100%'
    Format-StatusRow -Item $load -Width 120 | Should Match '^Bar\s+Lädt herunter\s'
    @(Get-ScreenLines -Header 'h' -PrereqRows @() -Items @($wait) -Width 120 -Height 20)[-1].Color | Should Be ([ConsoleColor]::Gray)
  }
  It 'macht in einem kleinen Fenster Platz für das, was wirklich läuft' {
    (Select-VisibleRows -Items @($wait, $wait, $wait, $load) -MaxRows 2).Rows[0].Name | Should Be 'Bar'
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

Describe 'Select-VisibleRows' {
  It 'zeigt alles, wenn es passt' { (Select-VisibleRows -Items @(@{Status='Wartend'},@{Status='Erfolgreich'}) -MaxRows 5).Hidden | Should Be 0 }
  It 'bevorzugt aktive und fehlgeschlagene Zeilen' {
    $items = @(1..20 | ForEach-Object { @{ Name="ok$_"; Status='Erfolgreich' } }) + @(@{Name='lade';Status='Lädt herunter'}, @{Name='kaputt';Status='Fehlgeschlagen'})
    $v = Select-VisibleRows -Items $items -MaxRows 5
    $v.Rows.Count | Should Be 4
    $v.Hidden | Should Be 18
    ($v.Rows | ForEach-Object { $_.Name }) -contains 'lade' | Should Be $true
    ($v.Rows | ForEach-Object { $_.Name }) -contains 'kaputt' | Should Be $true
  }
  It 'behaelt die Reihenfolge der Liste bei' {
    $items = @(
      @{Name='a';Status='Erfolgreich'}, @{Name='b';Status='Wartend'}, @{Name='c';Status='Installiert gerade'},
      @{Name='d';Status='Wartend'}, @{Name='e';Status='Fehlgeschlagen'}, @{Name='f';Status='Erfolgreich'}
    )
    $v = Select-VisibleRows -Items $items -MaxRows 4
    ($v.Rows | ForEach-Object { $_.Name }) -join ',' | Should Be 'b,c,e'
    $v.Hidden | Should Be 3
  }
  It 'ordnet aktiv vor Fehler vor Wartend vor fertig' {
    $items = @(
      @{Name='fertig';Status='Erfolgreich'}, @{Name='wartet';Status='Wartend'},
      @{Name='fehler';Status='Fehlgeschlagen'}, @{Name='aktiv';Status='Prüfe'}, @{Name='retry';Status='Wiederholung geplant'}
    )
    $v = Select-VisibleRows -Items $items -MaxRows 4
    ($v.Rows | ForEach-Object { $_.Name }) -join ',' | Should Be 'fehler,aktiv,retry'
    $v.Hidden | Should Be 2
  }
  It 'liefert bei MaxRows 1 nur den Hinweis' {
    $v = Select-VisibleRows -Items @(@{Status='Wartend'},@{Status='Wartend'}) -MaxRows 1
    @($v.Rows).Count | Should Be 0
    $v.Hidden | Should Be 2
  }
  It 'kommt mit leerer Liste zurecht' {
    $v = Select-VisibleRows -Items @() -MaxRows 5
    @($v.Rows).Count | Should Be 0
    $v.Hidden | Should Be 0
  }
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

Describe 'Get-ScreenLines (50+ Programme, kleines Fenster)' {
  $items = @(1..60 | ForEach-Object { @{ Key="k$_"; Name="Programm $_"; Status='Erfolgreich'; Progress=100; Method='winget'; Attempt=1; MaxAttempts=3; Message='' } })
  $items[10].Status = 'Lädt herunter'
  $items[11].Status = 'Installiert gerade'
  $items[40].Status = 'Fehlgeschlagen'
  $items[40].Message = 'Timeout'
  $prereq = @(@{ Name='winget'; Status='Erfolgreich'; Message='1.9' }, @{ Name='Zeit'; Status='Bereits installiert'; Message='' })

  It 'schreibt nie mehr Zeilen als Fensterhoehe - 1' {
    foreach ($h in 3, 6, 10, 15, 30, 100) {
      $lines = @(Get-ScreenLines -Header 'H' -PrereqRows $prereq -Items $items -Width 80 -Height $h)
      ($lines.Count -le ($h - 1)) | Should Be $true
    }
  }
  It 'schreibt nie breiter als die Breite' {
    $lines = @(Get-ScreenLines -Header ('H' * 300) -PrereqRows $prereq -Items $items -Width 50 -Height 20)
    foreach ($l in $lines) { ($l.Text.Length -le 50) | Should Be $true }
  }
  It 'zeigt aktive und fehlgeschlagene Zeilen sowie den Hinweis auf weitere' {
    $lines = @(Get-ScreenLines -Header 'H' -PrereqRows @() -Items $items -Width 120 -Height 12)
    $text = ($lines | ForEach-Object { $_.Text }) -join "`n"
    $text | Should Match 'Programm 11'
    $text | Should Match 'Programm 12'
    $text | Should Match 'Programm 41'
    $text | Should Match '… \d+ weitere'
    ($lines[$lines.Count - 1].Text) | Should Match '… \d+ weitere'
  }
  It 'zeigt alles ohne Hinweis, wenn es passt' {
    $few = @($items[0..2])
    $lines = @(Get-ScreenLines -Header 'H' -PrereqRows @() -Items $few -Width 120 -Height 40)
    (($lines | ForEach-Object { $_.Text }) -join "`n") | Should Not Match 'weitere'
  }
  It 'faerbt Zeilen nach Status' {
    $lines = @(Get-ScreenLines -Header 'H' -PrereqRows @() -Items @($items[40]) -Width 120 -Height 40)
    $row = $lines | Where-Object { $_.Text -match 'Programm 41' }
    $row.Color | Should Be ([ConsoleColor]::Red)
  }
}

Describe 'Write-Screen / Initialize-Screen / Restore-Screen' {
  It 'wirft nicht, auch ohne echte Konsole oder bei kleinem Fenster' {
    $items = @(1..60 | ForEach-Object { @{ Key="k$_"; Name="Programm $_"; Status='Wartend'; Progress=0; Method=''; Attempt=0; MaxAttempts=3; Message='' } })
    { Initialize-Screen } | Should Not Throw
    { Write-Screen -Header 'Test' -PrereqRows @(@{ Name='x'; Status='Erfolgreich'; Message='' }) -Items $items } | Should Not Throw
    $items[3].Status = 'Fehlgeschlagen'
    { Write-Screen -Header 'Test 2' -PrereqRows @() -Items $items } | Should Not Throw
    { Restore-Screen } | Should Not Throw
  }
}
