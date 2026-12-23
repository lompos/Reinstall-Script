. "$PSScriptRoot\..\lib\Common.ps1"
. "$PSScriptRoot\..\lib\Programme.ps1"
. "$PSScriptRoot\..\lib\ProgramList.ps1"
. "$PSScriptRoot\..\lib\Auswahl.ps1"

# Kein Test hier zeigt auf einem normalen PC ein Fenster: Fenster werden nur gebaut und angeklickt.
# Show-SelectionWindow läuft nur im MTA-Thread (wirft vorher) und auf GitHub (letzter Block).

function New-TestItem($Name, $Category, [switch]$Installed, $Key) {
  if (-not $Key) { $Key = $Name.ToLowerInvariant() }
  $status = 'Wartet'
  if ($Installed) { $status = 'Bereits installiert' }
  return @{ Key = $Key; Status = $status; Program = [pscustomobject]@{ Name = $Name; WingetId = $Key; Category = $Category } }
}
function New-TestEntries([string[]]$Installed = @()) {
  $items = @(
    New-TestItem 'Alpha' 'Eins' -Installed:($Installed -contains 'alpha')
    New-TestItem 'Beta' 'Eins' -Installed:($Installed -contains 'beta')
    New-TestItem 'Gamma' 'Zwei' -Installed:($Installed -contains 'gamma')
  )
  return @(New-SelectionEntries -Items $items)
}
function Get-RealEntries([int]$InstalledEvery = 0) {
  $n = 0
  $items = foreach ($p in Get-BuiltInPrograms) {
    $n++
    $st = 'Wartet'
    if ($InstalledEvery -gt 0 -and ($n % $InstalledEvery) -eq 0) { $st = 'Bereits installiert' }
    @{ Key = $p.Key; Status = $st; Program = $p }
  }
  return @(New-SelectionEntries -Items @($items))
}
function Invoke-Click($Button) {
  $Button.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
}
function Set-TestLayout($Sel, [double]$Width, [double]$Height) {
  $root = $Sel.Window.Content
  foreach ($i in 1..2) {
    $root.Measure((New-Object System.Windows.Size $Width, $Height))
    $root.Arrange((New-Object System.Windows.Rect 0, 0, $Width, $Height))
    $root.UpdateLayout()
  }
}
function Get-TestRect($Sel, $Element) {
  $p = $Element.TransformToAncestor($Sel.Window.Content).Transform((New-Object System.Windows.Point 0, 0))
  return (New-Object System.Windows.Rect $p.X, $p.Y, $Element.ActualWidth, $Element.ActualHeight)
}
# Stellt die Eingaben für den Konsolenersatz; danach immer $null (Eingabeende)
function Invoke-Console($Entries, [object[]]$Inputs) {
  $Script:feed = New-Object System.Collections.Queue
  foreach ($i in $Inputs) { $Script:feed.Enqueue($i) }
  $Script:out = New-Object System.Collections.Generic.List[string]
  $Script:reads = 0
  return Read-ConsoleSelection -Entries $Entries -ReadLine {
    $Script:reads++
    if ($Script:reads -gt 20) { throw 'Endlosschleife' }
    if ($Script:feed.Count) { $Script:feed.Dequeue() } else { $null }
  } -Write { param($t) $Script:out.Add([string]$t) }
}

Describe 'Auswahl: Einträge und Zählertext' {
  It 'übernimmt Reihenfolge, Kurzname, Kategorie und Zustand' {
    $items = @(
      New-TestItem 'VALORANT (EU) – bringt Riot Client mit' 'Gaming' -Key 'riot.valorant'
      New-TestItem 'Ohne' '' -Installed
    )
    $e = @(New-SelectionEntries -Items $items)
    $e.Count | Should Be 2
    $e[0].Key | Should Be 'riot.valorant'
    $e[0].Name | Should Be 'VALORANT (EU)'
    $e[0].FullName | Should Be 'VALORANT (EU) – bringt Riot Client mit'
    $e[0].Category | Should Be 'Gaming'
    $e[0].Installed | Should Be $false
    $e[0].Selected | Should Be $true
    $e[1].Category | Should Be 'Weitere Programme'
    $e[1].Installed | Should Be $true
    $e[1].Selected | Should Be $false
  }
  It 'nennt ausgewählte und schon installierte' {
    Get-SelectionCountText -Entries (New-TestEntries) | Should Be '3 von 3 ausgewählt'
    Get-SelectionCountText -Entries (New-TestEntries -Installed 'beta') | Should Be '2 von 2 ausgewählt, 1 schon installiert'
    Get-SelectionCountText -Entries (New-TestEntries -Installed 'alpha', 'beta', 'gamma') | Should Be '3 von 3 schon installiert'
  }
}

Describe 'Auswahl: Fenster, Zustände und Knöpfe' {
  It 'nichts installiert: alles angehakt, Installieren liefert alle Schlüssel in Listenreihenfolge' {
    $s = New-SelectionWindow -Entries (New-TestEntries)
    $s.Window.Title | Should Be 'Reinstall-Script'
    @($s.Boxes.Values | Where-Object { $_.IsChecked -and $_.IsEnabled }).Count | Should Be 3
    $s.Count.Text | Should Be '3 von 3 ausgewählt'
    $s.Ok.IsEnabled | Should Be $true
    $s.Ok.Content | Should Be 'Installieren'
    $s.Cancel.Content | Should Be 'Abbrechen'
    $s.Result.Action | Should Be 'Cancel'
    Invoke-Click $s.Ok
    $s.Result.Action | Should Be 'Install'
    ($s.Result.Keys -join ',') | Should Be 'alpha,beta,gamma'
  }
  It 'einiges installiert: ausgegraut ohne Haken, abwählen und wieder anhaken zählt mit' {
    $s = New-SelectionWindow -Entries (New-TestEntries -Installed 'beta')
    $s.Boxes['beta'].IsEnabled | Should Be $false
    $s.Boxes['beta'].IsChecked | Should Be $false
    $s.Count.Text | Should Be '2 von 2 ausgewählt, 1 schon installiert'
    $s.Boxes['alpha'].IsChecked = $false
    $s.Count.Text | Should Be '1 von 2 ausgewählt, 1 schon installiert'
    $s.Boxes['alpha'].IsChecked = $true
    $s.Count.Text | Should Be '2 von 2 ausgewählt, 1 schon installiert'
    $s.Boxes['alpha'].IsChecked = $false
    Invoke-Click $s.Ok
    ($s.Result.Keys -join ',') | Should Be 'gamma'
  }
  It 'nichts angehakt: Installieren gesperrt und auch per Klick wirkungslos' {
    $s = New-SelectionWindow -Entries (New-TestEntries)
    foreach ($b in $s.Boxes.Values) { $b.IsChecked = $false }
    $s.Ok.IsEnabled | Should Be $false
    $s.Count.Text | Should Be '0 von 3 ausgewählt'
    Invoke-Click $s.Ok
    $s.Result.Action | Should Be 'Cancel'
    $s.Boxes['gamma'].IsChecked = $true
    $s.Ok.IsEnabled | Should Be $true
  }
  It 'Abbrechen und X liefern Cancel ohne Schlüssel' {
    $s = New-SelectionWindow -Entries (New-TestEntries)
    Invoke-Click $s.Cancel
    $s.Result.Action | Should Be 'Cancel'
    @($s.Result.Keys).Count | Should Be 0
    $x = New-SelectionWindow -Entries (New-TestEntries)
    $x.Window.Close()
    $x.Result.Action | Should Be 'Cancel'
    @($x.Result.Keys).Count | Should Be 0
  }
  It 'alles installiert: nur Schließen, Knopf und X liefern Close' {
    $all = New-TestEntries -Installed 'alpha', 'beta', 'gamma'
    $s = New-SelectionWindow -Entries $all
    $s.Ok.Visibility | Should Be 'Collapsed'
    $s.Cancel.Content | Should Be 'Schließen'
    $s.Window.FindName('Sub').Text | Should Be 'Alles ist schon installiert, es gibt nichts zu tun.'
    $s.Count.Text | Should Be '3 von 3 schon installiert'
    Invoke-Click $s.Cancel
    $s.Result.Action | Should Be 'Close'
    $x = New-SelectionWindow -Entries $all
    $x.Window.Close()
    $x.Result.Action | Should Be 'Close'
  }
  It 'liegt anfangs vorne, hat Mindestmaße und passt auf den Bildschirm' {
    $w = (New-SelectionWindow -Entries (New-TestEntries)).Window
    $w.Topmost | Should Be $true
    $w.ShowInTaskbar | Should Be $true
    $w.MinWidth | Should Be 400
    $w.MinHeight | Should Be 300
    ($w.Width -le [System.Windows.SystemParameters]::WorkArea.Width) | Should Be $true
    ($w.Height -le [System.Windows.SystemParameters]::WorkArea.Height) | Should Be $true
    [string]$w.WindowStartupLocation | Should Be 'CenterScreen'
    [string][System.Windows.Media.RenderOptions]::ProcessRenderMode | Should Be 'SoftwareOnly'
  }
}

Describe 'Auswahl: Fenster, Namen und Layout' {
  It 'zeigt Sonderzeichen, Umlaute und Unterstriche unverändert, mit Tooltip auch bei installierten' {
    $name = 'A_b & <Ö> "ü" {x} – Zusatz'
    $items = @((New-TestItem $name 'Spiele & <Mehr>' -Key 'x.y'), (New-TestItem 'C_d' 'Spiele & <Mehr>' -Installed -Key 'c.d'))
    $s = New-SelectionWindow -Entries (New-SelectionEntries -Items $items)
    $text = $s.Boxes['x.y'].Content.Children | Where-Object { $_.Text -ne 'bereits installiert' }
    $text.Text | Should Be 'A_b & <Ö> "ü" {x}'
    ($s.Boxes['x.y'].Content -is [System.Windows.Controls.Panel]) | Should Be $true
    $s.Boxes['x.y'].ToolTip | Should Be $name
    [System.Windows.Controls.ToolTipService]::GetShowOnDisabled($s.Boxes['c.d']) | Should Be $true
    @($s.Boxes['c.d'].Content.Children | Where-Object { $_.Text -eq 'bereits installiert' }).Count | Should Be 1
  }
  It 'hat alle 45 Programme der festen Liste als Haken, nach Kategorien' {
    $e = Get-RealEntries
    $e.Count | Should Be 45
    $s = New-SelectionWindow -Entries $e
    $s.Boxes.Count | Should Be 45
    $body = $s.Window.FindName('Body')
    $heads = @($body.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] } | ForEach-Object { $_.Text })
    $heads.Count | Should Be 6
    $heads[5] | Should Be 'Laufzeitumgebungen'
    $sum = 0
    foreach ($wp in @($body.Children | Where-Object { $_ -is [System.Windows.Controls.WrapPanel] })) { $sum += $wp.Children.Count }
    $sum | Should Be 45
  }
  foreach ($case in @(@(1000, 800, 3), @(920, 600, 3), @(620, 470, 2), @(400, 300, 1))) {
    It ('Breite {0}: {2} Spalten, Knöpfe sichtbar, kein waagrechtes Scrollen' -f $case) -TestCases @(@{ W = $case[0]; H = $case[1]; Cols = $case[2] }) {
      param($W, $H, $Cols)
      $s = New-SelectionWindow -Entries (Get-RealEntries -InstalledEvery 6)
      Set-TestLayout $s $W $H
      foreach ($el in $s.Ok, $s.Cancel, $s.Count) {
        $r = Get-TestRect $s $el
        ($r.Left -ge 0 -and $r.Top -ge 0 -and $r.Right -le $W -and $r.Bottom -le $H -and $r.Width -gt 0) | Should Be $true
      }
      ((Get-TestRect $s $s.Count).Right -le (Get-TestRect $s $s.Ok).Left) | Should Be $true
      ($s.Count.ActualWidth -ge 90) | Should Be $true
      $scroll = $s.Window.FindName('Scroll')
      ($scroll.ExtentWidth -le $scroll.ViewportWidth + 0.5) | Should Be $true
      $xs = @($s.Boxes.Values | ForEach-Object { [Math]::Round((Get-TestRect $s $_).X) } | Sort-Object -Unique)
      $xs.Count | Should Be $Cols
    }
  }
  It 'setzt weder IsDefault noch IsCancel (Enter beim Aufspringen darf nichts auslösen)' {
    $src = Get-Content -LiteralPath "$PSScriptRoot\..\lib\Auswahl.ps1" -Raw -Encoding UTF8
    $src | Should Not Match 'IsDefault'
    $src | Should Not Match 'IsCancel'
    $s = New-SelectionWindow -Entries (New-TestEntries)
    $s.Ok.IsDefault | Should Be $false
    $s.Cancel.IsCancel | Should Be $false
    [System.Windows.Input.FocusManager]::GetFocusedElement($s.Window) | Should BeNullOrEmpty
  }
  It 'lädt beim Dot-Sourcing nichts (Runspaces)' {
    $lib = (Resolve-Path "$PSScriptRoot\..\lib").Path
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    try {
      $src = Get-Content -LiteralPath (Join-Path $lib 'Auswahl.ps1') -Raw -Encoding UTF8
      $ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$null, [ref]$null)
      $other = @($ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and $_ -isnot [System.Management.Automation.Language.AssignmentStatementAst] })
      $other.Count | Should Be 0
      [void]$ps.AddScript({ param($lib) . (Join-Path $lib 'Common.ps1'); . (Join-Path $lib 'Auswahl.ps1') }).AddArgument($lib)
      $ps.Invoke() | Out-Null
      $ps.Streams.Error.Count | Should Be 0
    } finally { $ps.Dispose(); $rs.Dispose() }
  }
}

Describe 'Auswahl: Takt im Fenster' {
  function New-TickState($OnTick) {
    $s = New-SelectionWindow -Entries (New-TestEntries)
    return @{ Window = $s.Window; Result = $s.Result; OnTick = $OnTick; Busy = $false; Closed = $false }
  }
  It 'schließt als Cancel, wenn OnTick $true liefert' {
    $st = New-TickState { $true }
    $st.Result.Action = 'Close'
    $st.Window.Add_Closed({ $Script:closedSeen = $true })
    $Script:closedSeen = $false
    Invoke-SelectionTick -State $st
    $Script:closedSeen | Should Be $true
    $st.Result.Action | Should Be 'Cancel'
  }
  It 'lässt das Fenster bei $false, sonstigen Ausgaben und Exceptions offen' {
    foreach ($cb in { $false }, { 'Text' }, { }, { throw 'kaputt' }) {
      $st = New-TickState $cb
      $Script:closedSeen = $false
      $st.Window.Add_Closed({ $Script:closedSeen = $true })
      $o = @(Invoke-SelectionTick -State $st)
      $o.Count | Should Be 0
      $Script:closedSeen | Should Be $false
      $st.Busy | Should Be $false
    }
  }
  It 'läuft nicht verschachtelt' {
    $Script:ticks = 0
    $st = New-TickState { $Script:ticks++; Invoke-SelectionTick -State $Script:tickState; $false }
    $Script:tickState = $st
    Invoke-SelectionTick -State $st
    $Script:ticks | Should Be 1
  }
  It 'Show-SelectionWindow: der Zeitgeber ruft OnTick, $true beendet, danach tickt nichts mehr' {
    # Fenster-Ersatz ohne Anzeige: ShowDialog lässt nur die Nachrichtenschleife laufen, höchstens 10 s
    Mock New-SelectionWindow {
      Add-Type -AssemblyName WindowsBase
      $win = [pscustomobject]@{ Frame = (New-Object System.Windows.Threading.DispatcherFrame) }
      $win | Add-Member -MemberType ScriptMethod -Name Close -Value { $this.Frame.Continue = $false }
      $win | Add-Member -MemberType ScriptMethod -Name ShowDialog -Value {
        $guard = New-Object System.Windows.Threading.DispatcherTimer
        $guard.Interval = [TimeSpan]::FromSeconds(10)
        $guard.Tag = $this
        $guard.Add_Tick({ $this.Tag.Close() })
        $guard.Start()
        [System.Windows.Threading.Dispatcher]::PushFrame($this.Frame)
        $guard.Stop()
      }
      return @{ Window = $win; Result = @{ Action = 'Close'; Keys = [string[]]@() } }
    }
    $Script:ticks = 0
    $r = Show-SelectionWindow -Entries (New-TestEntries) -OnTick { $Script:ticks++; $Script:ticks -ge 3 } -TickMs 20
    $r.Action | Should Be 'Cancel'
    $Script:ticks | Should Be 3
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $end = New-Object System.Windows.Threading.DispatcherTimer
    $end.Interval = [TimeSpan]::FromMilliseconds(100)
    $end.Tag = $frame
    $end.Add_Tick({ $this.Tag.Continue = $false })
    $end.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
    $end.Stop()
    $Script:ticks | Should Be 3
  }
}

Describe 'Auswahl: Konsolenersatz' {
  It 'Enter installiert alles Ausgewählte' {
    $r = Invoke-Console (New-TestEntries -Installed 'beta') @('')
    $r.Action | Should Be 'Install'
    ($r.Keys -join ',') | Should Be 'alpha,gamma'
    $text = $Script:out -join "`n"
    $text | Should Match '1 \[x\] Alpha'
    $text | Should Match '2 \[x\] Gamma'
    $text | Should Match 'bereits installiert: Beta'
    $text | Should Not Match '\] Beta'
  }
  It 'Nummern und Bereiche schalten um und zeigen neu an' {
    $r = Invoke-Console (New-TestEntries) @('1 - 2, 3', '2', '')
    ($r.Keys -join ',') | Should Be 'beta'
    ($Script:out -join "`n") | Should Match '1 \[ \] Alpha'
    $Script:reads | Should Be 3
  }
  It 'Unsinn ändert nichts und gibt einen Hinweis' {
    foreach ($bad in 'hallo', '1 x', '0', '4', '1-9', '99999999999') {
      $r = Invoke-Console (New-TestEntries) @($bad, '')
      ($r.Keys -join ',') | Should Be 'alpha,beta,gamma'
      ($Script:out -join "`n") | Should Match 'Nicht verstanden'
    }
  }
  It 'Enter ohne Auswahl fragt weiter' {
    $r = Invoke-Console (New-TestEntries) @('1-3', '', '1', '')
    ($r.Keys -join ',') | Should Be 'alpha'
    ($Script:out -join "`n") | Should Match 'Nichts ausgewählt'
  }
  It 'a, Strg+C und Eingabeende brechen ab' {
    foreach ($in in @('a'), @(' A '), @([string][char]3), @($null), @('1', $null)) {
      $r = Invoke-Console (New-TestEntries) $in
      $r.Action | Should Be 'Cancel'
      @($r.Keys).Count | Should Be 0
    }
  }
  It 'alles installiert: Close ohne Frage' {
    $r = Invoke-Console (New-TestEntries -Installed 'alpha', 'beta', 'gamma') @('')
    $r.Action | Should Be 'Close'
    $Script:reads | Should Be 0
    ($Script:out -join "`n") | Should Match 'schon installiert'
  }
  It 'passt mit 45 Programmen in 80x25' {
    foreach ($every in 0, 6, 2) {
      $null = Invoke-Console (Get-RealEntries -InstalledEvery $every) @('a')
      $lines = @($Script:out | ForEach-Object { $_ -split "`n" })
      @($lines | Where-Object { $_.Length -gt 79 }).Count | Should Be 0
      if ($every -eq 0) { ($lines.Count -le 24) | Should Be $true }
    }
  }
}

Describe 'Auswahl: Eingabezeile' {
  function Invoke-Keys([object[]]$Keys, [int]$Pending = 0) {
    $Script:keys = New-Object System.Collections.Queue
    foreach ($k in $Keys) { $Script:keys.Enqueue($k) }
    $Script:pending = $Pending
    $Script:echo = ''
    return Read-SelectionLine -ReadKey { $Script:keys.Dequeue() } -KeyAvailable { if ($Script:pending -gt 0) { $Script:pending--; $true } else { $false } } -Echo { param($t) $Script:echo += $t }
  }
  function K([char]$c, $Key = 'A', [switch]$Ctrl) {
    New-Object System.ConsoleKeyInfo -ArgumentList $c, ([ConsoleKey]$Key), $false, $false, ([bool]$Ctrl)
  }
  $enter = K ([char]13) 'Enter'
  It 'liest Zeichen mit Rücktaste und Enter' {
    Invoke-Keys @((K '1' 'D1'), (K '2' 'D2'), (K ([char]8) 'Backspace'), (K '3' 'D3'), $enter) | Should Be '13'
    $Script:echo | Should Match "12`b `b3"
  }
  It 'Rücktaste auf leerer Zeile tut nichts' {
    Invoke-Keys @((K ([char]8) 'Backspace'), $enter) | Should Be ''
  }
  It 'Strg+C liefert $null, auch als Zeichen 3' {
    ($null -eq (Invoke-Keys @((K '1' 'D1'), (K ([char]3) 'C' -Ctrl)))) | Should Be $true
    ($null -eq (Invoke-Keys @((K ([char]3) 'A')))) | Should Be $true
  }
  It 'verwirft vorher getippte Tasten, damit kein altes Enter installiert' {
    Invoke-Keys @($enter, $enter, (K 'a'), $enter) -Pending 2 | Should Be 'a'
  }
  It 'ein vorher getipptes Strg+C bricht trotzdem ab' {
    ($null -eq (Invoke-Keys @((K ([char]3) 'C' -Ctrl)) -Pending 1)) | Should Be $true
  }
  It 'ohne lesbare Konsole: $null statt Endlosschleife' {
    ($null -eq (Read-SelectionLine -ReadKey { throw 'keine Konsole' } -KeyAvailable { $false } -Echo { })) | Should Be $true
  }
}

Describe 'Auswahl: Fenster oder Konsole' {
  It 'nimmt das Fenster, wenn es geht' {
    Mock Show-SelectionWindow { @{ Action = 'Install'; Keys = [string[]]@('alpha') } }
    Mock Read-ConsoleSelection { throw 'nicht erwartet' }
    $r = Invoke-ProgramSelection -Entries (New-TestEntries)
    $r.Via | Should Be 'Fenster'
    $r.Action | Should Be 'Install'
  }
  It 'wechselt bei Fehler zur Konsole, loggt den Grund und ruft vorher BeforeConsole' {
    Mock Show-SelectionWindow { throw 'kein Fenster hier' }
    $Script:order = @()
    Mock Read-ConsoleSelection { $Script:order += 'konsole'; @{ Action = 'Cancel'; Keys = [string[]]@() } }
    Mock Write-Log { $Script:logged = "$Level $Message" }
    $r = Invoke-ProgramSelection -Entries (New-TestEntries) -BeforeConsole { $Script:order += 'vorher'; 'Müll' }
    $r.Via | Should Be 'Konsole'
    $r.Action | Should Be 'Cancel'
    ($Script:order -join ',') | Should Be 'vorher,konsole'
    $Script:logged | Should Match 'Warn .*kein Fenster hier'
  }
  It 'im MTA-Thread wirft das Fenster und die Konsole übernimmt' {
    $lib = (Resolve-Path "$PSScriptRoot\..\lib").Path
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    try {
      [void]$ps.AddScript({
          param($lib)
          . (Join-Path $lib 'Common.ps1'); . (Join-Path $lib 'Auswahl.ps1')
          function Read-SelectionLine { 'a' }
          function Write-Host { }
          $entries = @(@{ Key = 'a'; Name = 'A'; FullName = 'A'; Category = 'K'; Installed = $false; Selected = $true })
          $msg = ''
          try { $null = Show-SelectionWindow -Entries $entries } catch { $msg = $_.Exception.Message }
          $msg
          $r = Invoke-ProgramSelection -Entries $entries
          '{0} {1}' -f $r.Via, $r.Action
        }).AddArgument($lib)
      $async = $ps.BeginInvoke()
      $done = $async.AsyncWaitHandle.WaitOne(30000)
      if (-not $done) { $ps.Stop() }
      $done | Should Be $true
      $o = @($ps.EndInvoke($async))
      $o[0] | Should Match 'STA'
      $o[1] | Should Be 'Konsole Cancel'
    } finally { $ps.Dispose(); $rs.Dispose() }
  }
}

Describe 'Auswahl: echtes Fenster (nur auf GitHub)' {
  # Zeigt wirklich ein Fenster, deshalb nie auf einem normalen PC.
  function Invoke-RealWindow([string]$Tick) {
    $lib = (Resolve-Path "$PSScriptRoot\..\lib").Path
    $script = Join-Path $TestDrive ('fenster-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
    $out = "$script.txt"
    $code = @'
param($Lib, $Out)
try {
  . (Join-Path $Lib 'Common.ps1'); . (Join-Path $Lib 'Auswahl.ps1')
  $entries = @(@{ Key = 'a'; Name = 'A'; FullName = 'A'; Category = 'K'; Installed = $false; Selected = $true })
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = Show-SelectionWindow -Entries $entries -OnTick {
    if ($sw.ElapsedMilliseconds -lt 1500) { return $false }
    TICKBODY
  }
  # zweites Öffnen im selben Prozess muss gehen
  $r2 = Show-SelectionWindow -Entries $entries -OnTick { $true }
  [IO.File]::WriteAllText($Out, ('{0}|{1}|{2}' -f $r.Action, ($r.Keys -join ','), $r2.Action))
} catch { [IO.File]::WriteAllText($Out, "FEHLER $($_.Exception.Message)") }
'@
    [IO.File]::WriteAllText($script, $code.Replace('TICKBODY', $Tick), (New-Object System.Text.UTF8Encoding $true))
    $p = Start-Process powershell.exe -PassThru -ArgumentList ('-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" "{1}" "{2}"' -f $script, $lib, $out)
    if (-not $p.WaitForExit(60000)) { $p.Kill(); return 'ZEITLIMIT' }
    return [IO.File]::ReadAllText($out)
  }
  It 'OnTick kann das Fenster schließen (Cancel)' -Skip:(-not $env:GITHUB_ACTIONS) {
    Invoke-RealWindow 'return $true' | Should Be 'Cancel||Cancel'
  }
  It 'Klick auf Installieren liefert die Auswahl' -Skip:(-not $env:GITHUB_ACTIONS) {
    # Der Knopf wird über das Fenster gefunden, das gerade im Takt ist
    $click = '$b = $Script:SelectionOpen.FindName(''Ok''); $b.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))); return $false'
    Invoke-RealWindow $click | Should Be 'Install|a|Cancel'
  }
}

Describe 'Auswahlfenster: Namen für Bedienungshilfen' {
  It 'jeder Haken heißt wie sein Programm (der Inhalt ist kein Text, sonst läse die Sprachausgabe nichts vor)' {
    $w = New-SelectionWindow -Entries @(
      @{ Key = 'a'; Name = 'Git'; FullName = 'Git'; Category = 'X'; Installed = $false; Selected = $true },
      @{ Key = 'b'; Name = '7-Zip'; FullName = '7-Zip'; Category = 'X'; Installed = $true; Selected = $false })
    [System.Windows.Automation.AutomationProperties]::GetName($w.Boxes['a']) | Should Be 'Git'
    [System.Windows.Automation.AutomationProperties]::GetName($w.Boxes['b']) | Should Be '7-Zip, bereits installiert'
  }
}
