# Auswahl.ps1 - Auswahlfenster (WPF, Bordmittel) und Ersatz in der Konsole. Braucht Common.ps1 (Write-Log, Get-ShortName).
# Wird auch von den Runspaces geladen: hier nur Funktionen. WPF wird erst beim Öffnen geladen.

function New-SelectionEntries {
  # Items der Engine -> Einträge fürs Fenster, in Listenreihenfolge
  param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items)
  foreach ($it in $Items) {
    $category = [string]$it.Program.Category
    if (-not $category) { $category = 'Weitere Programme' }
    $installed = ($it.Status -eq 'Bereits installiert')
    @{
      Key = [string]$it.Key; Name = (Get-ShortName $it.Program.Name); FullName = [string]$it.Program.Name
      Category = $category; Installed = $installed; Selected = (-not $installed)
    }
  }
}

function Get-SelectionCountText {
  param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries)
  $open = @($Entries | Where-Object { -not $_.Installed })
  $installed = $Entries.Count - $open.Count
  if ($open.Count -eq 0) { return ('{0} von {0} schon installiert' -f $installed) }
  $text = '{0} von {1} ausgewählt' -f @($open | Where-Object { $_.Selected }).Count, $open.Count
  if ($installed -gt 0) { $text += ', {0} schon installiert' -f $installed }
  return $text
}

function Get-CategoryTitle {
  # Die Erklärung "(brauchen Spiele ... im Hintergrund)" gehört in die Liste, nicht in die Überschrift
  param([string]$Category)
  return ($Category -replace '\s*\(brauchen[^)]*\)\s*$', '')
}

# ---------------------------------------------------------------- Fenster

function Get-SelectionXaml {
  # Alle Farben ausdrücklich, damit es auch bei Kontrast-Themen lesbar bleibt. Die Knöpfe haben eine eigene Vorlage:
  # Die Windows-Vorlage färbt beim Überfahren hellblau, weiße Schrift wäre dann unlesbar.
  # Programmnamen werden nie in diesen Text eingesetzt (&, < ...).
  return @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Reinstall-Script" Background="#FFFFFF" Foreground="#1A1A1A" FontFamily="Segoe UI" FontSize="14"
        MinWidth="400" MinHeight="300" WindowStartupLocation="CenterScreen" ResizeMode="CanResize"
        ShowInTaskbar="True" Topmost="True" UseLayoutRounding="True">
 <Window.Resources>
  <Style TargetType="ToolTip">
   <Setter Property="Background" Value="#FFFFFF"/><Setter Property="Foreground" Value="#1A1A1A"/><Setter Property="BorderBrush" Value="#8A8A8A"/>
  </Style>
  <Style x:Key="Knopf" TargetType="Button">
   <Setter Property="Background" Value="#DDDDDD"/><Setter Property="Foreground" Value="#1A1A1A"/><Setter Property="BorderBrush" Value="#707070"/>
   <Setter Property="Height" Value="34"/>
   <Setter Property="Template">
    <Setter.Value>
     <ControlTemplate TargetType="Button">
      <Grid>
       <Border x:Name="Flaeche" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"/>
       <Border x:Name="Schleier" Background="#000000" Opacity="0"/>
       <Border x:Name="Fokus" BorderBrush="#1A1A1A" BorderThickness="2" Margin="-3" Visibility="Collapsed"/>
       <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" Margin="12,0"/>
      </Grid>
      <ControlTemplate.Triggers>
       <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Schleier" Property="Opacity" Value="0.1"/></Trigger>
       <Trigger Property="IsPressed" Value="True"><Setter TargetName="Schleier" Property="Opacity" Value="0.22"/></Trigger>
       <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Fokus" Property="Visibility" Value="Visible"/></Trigger>
       <Trigger Property="IsEnabled" Value="False">
        <Setter TargetName="Flaeche" Property="Background" Value="#E4E4E4"/><Setter TargetName="Flaeche" Property="BorderBrush" Value="#BDBDBD"/>
        <Setter Property="Foreground" Value="#6E6E6E"/>
       </Trigger>
      </ControlTemplate.Triggers>
     </ControlTemplate>
    </Setter.Value>
   </Setter>
  </Style>
 </Window.Resources>
 <DockPanel Background="#FFFFFF" TextElement.Foreground="#1A1A1A">
  <StackPanel DockPanel.Dock="Top" Margin="24,16,24,10">
   <TextBlock Text="Welche Programme sollen installiert werden?" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
   <TextBlock x:Name="Sub" Foreground="#5A5A5A" Margin="0,4,0,0" TextWrapping="Wrap"/>
  </StackPanel>
  <Border DockPanel.Dock="Bottom" Background="#F3F3F3" BorderBrush="#DDDDDD" BorderThickness="0,1,0,0" Padding="20,14">
   <DockPanel>
    <Button x:Name="Cancel" DockPanel.Dock="Right" Style="{StaticResource Knopf}" Content="Abbrechen" MinWidth="110" Margin="10,0,0,0"/>
    <Button x:Name="Ok" DockPanel.Dock="Right" Style="{StaticResource Knopf}" Content="Installieren" MinWidth="130" FontWeight="SemiBold"
            Background="#0F5FB4" Foreground="#FFFFFF" BorderBrush="#0F5FB4"/>
    <TextBlock x:Name="Count" VerticalAlignment="Center" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap" Margin="4,0,0,0"/>
   </DockPanel>
  </Border>
  <ScrollViewer x:Name="Scroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Focusable="False">
   <StackPanel x:Name="Body" Margin="24,0,14,14"/>
  </ScrollViewer>
 </DockPanel>
</Window>
'@
}

function Update-SelectionState {
  # Zähler und Installieren-Knopf an die Haken angleichen
  param([Parameter(Mandatory)][hashtable]$State)
  foreach ($e in $State.Entries) { $e.Selected = [bool]$State.Boxes[$e.Key].IsChecked }
  $State.Count.Text = Get-SelectionCountText -Entries $State.Entries
  $State.Ok.IsEnabled = @($State.Entries | Where-Object { $_.Selected }).Count -gt 0
}

function New-SelectionWindow {
  <# Baut das Fenster, zeigt es nicht. Rückgabe: @{ Window; Boxes; Ok; Cancel; Count; Result }; die Knöpfe setzen Result.
     Braucht einen STA-Thread. Die Ereignisse holen ihren Zustand aus Tag, ohne Variablen dieser Funktion. #>
  param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries)
  Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
  # Auf einem frischen PC fehlt noch der Grafiktreiber
  [System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly

  $window = [System.Windows.Markup.XamlReader]::Parse((Get-SelectionXaml))
  $work = [System.Windows.SystemParameters]::WorkArea
  $window.Width = [Math]::Max(400, [Math]::Min(1020, $work.Width - 32))
  $window.Height = [Math]::Max(300, [Math]::Min(830, $work.Height - 32))

  $body = $window.FindName('Body')
  $ok = $window.FindName('Ok')
  $cancel = $window.FindName('Cancel')
  $copies = @(foreach ($e in $Entries) { $e.Clone() })   # die Einträge des Aufrufers bleiben, wie sie sind
  $nothingToDo = @($copies | Where-Object { -not $_.Installed }).Count -eq 0
  $result = @{ Action = 'Cancel'; Keys = [string[]]@() }
  if ($nothingToDo) { $result.Action = 'Close' }
  $boxes = @{}
  $state = @{
    Entries = $copies; Boxes = $boxes; Ok = $ok; Count = $window.FindName('Count'); Result = $result
    NothingToDo = $nothingToDo; WasActive = $false
  }
  $window.Tag = $state
  $converter = New-Object System.Windows.Media.BrushConverter

  $panels = [ordered]@{}
  foreach ($e in $copies) {
    if (-not $panels.Contains($e.Category)) {
      $head = New-Object System.Windows.Controls.TextBlock
      $head.Text = Get-CategoryTitle $e.Category
      $head.FontWeight = [System.Windows.FontWeights]::SemiBold
      $head.Foreground = $converter.ConvertFromString('#0F5FB4')
      $head.Margin = New-Object System.Windows.Thickness 0, 12, 0, 5
      $head.TextWrapping = 'Wrap'
      $panel = New-Object System.Windows.Controls.WrapPanel
      $panel.ItemWidth = 310
      $panels[$e.Category] = $panel
      [void]$body.Children.Add($head)
      [void]$body.Children.Add($panel)
    }
    $box = New-Object System.Windows.Controls.CheckBox
    $box.Margin = New-Object System.Windows.Thickness 0, 4, 12, 4
    $box.VerticalContentAlignment = 'Center'
    $box.Background = $converter.ConvertFromString('#FFFFFF')
    $box.Foreground = $converter.ConvertFromString('#1A1A1A')
    $box.ToolTip = $e.FullName
    [System.Windows.Controls.ToolTipService]::SetShowOnDisabled($box, $true)
    $content = New-Object System.Windows.Controls.DockPanel
    if ($e.Installed) {
      $box.IsEnabled = $false
      $box.Foreground = $converter.ConvertFromString('#6E6E6E')
      $hint = New-Object System.Windows.Controls.TextBlock
      $hint.Text = 'bereits installiert'
      $hint.FontSize = 12
      $hint.FontStyle = [System.Windows.FontStyles]::Italic
      $hint.Margin = New-Object System.Windows.Thickness 8, 1, 0, 0
      $hint.VerticalAlignment = 'Center'
      [System.Windows.Controls.DockPanel]::SetDock($hint, 'Right')
      [void]$content.Children.Add($hint)
    }
    # TextBlock statt Text als Inhalt: sonst würde "_" zur Zugriffstaste
    $label = New-Object System.Windows.Controls.TextBlock
    $label.Text = $e.Name
    $label.TextTrimming = 'CharacterEllipsis'
    [void]$content.Children.Add($label)
    $box.Content = $content
    $box.IsChecked = [bool]($e.Selected -and -not $e.Installed)
    # Der Inhalt ist kein Text: ohne Namen läse die Sprachausgabe nichts vor
    [System.Windows.Automation.AutomationProperties]::SetName($box, $e.Name + $(if ($e.Installed) { ', bereits installiert' }))
    $box.Tag = $state
    $boxes[$e.Key] = $box
    [void]$panels[$e.Category].Children.Add($box)
  }
  foreach ($box in $boxes.Values) {
    $box.Add_Checked({ Update-SelectionState -State $this.Tag })
    $box.Add_Unchecked({ Update-SelectionState -State $this.Tag })
  }

  # Spalten sind 310 breit. Passt nur eine, aber zwei etwas schmalere (ab 270), dann zwei.
  $body.Add_SizeChanged({
      $avail = $this.ActualWidth
      $width = 310
      if ($avail -lt 620 -and $avail -ge 540) { $width = [Math]::Floor($avail / 2) }
      elseif ($avail -lt 310) { $width = [Math]::Max(100, [Math]::Floor($avail)) }
      foreach ($child in $this.Children) {
        if ($child -is [System.Windows.Controls.WrapPanel] -and $child.ItemWidth -ne $width) { $child.ItemWidth = $width }
      }
    })

  Update-SelectionState -State $state
  if ($nothingToDo) {
    $window.FindName('Sub').Text = 'Alles ist schon installiert, es gibt nichts zu tun.'
    $ok.Visibility = 'Collapsed'
    $cancel.Content = 'Schließen'
  } else {
    $window.FindName('Sub').Text = 'Zu Beginn ist alles angehakt. Nimm den Haken weg, wo du etwas nicht brauchst.'
  }

  $ok.Tag = $window
  $ok.Add_Click({
      $win = $this.Tag
      $data = $win.Tag
      $keys = [string[]]@(foreach ($e in $data.Entries) { if ($data.Boxes[$e.Key].IsChecked) { $e.Key } })
      if ($keys.Count -eq 0) { return }
      $data.Result.Action = 'Install'
      $data.Result.Keys = $keys
      $win.Close()
    })
  $cancel.Tag = $window
  # Result steht schon auf Cancel bzw. Close, wie beim X
  $cancel.Add_Click({ $this.Tag.Close() })

  # Nach vorne kommen, aber nicht im Weg bleiben, wenn der Nutzer woanders hinklickt
  $window.Add_ContentRendered({ [void]$this.Activate() })
  $window.Add_Activated({ $this.Tag.WasActive = $true })
  $window.Add_Deactivated({ if ($this.Tag.WasActive) { $this.Topmost = $false } })

  return @{ Window = $window; Boxes = $boxes; Ok = $ok; Cancel = $cancel; Count = $state.Count; Result = $result }
}

function Invoke-SelectionTick {
  # Ein Takt des Fensters: ruft OnTick auf; liefert es $true (Strg+C in der Konsole), schließt das Fenster als Cancel.
  # Keine Ausnahme darf hinaus, sie würde das Fenster beenden. Busy verhindert verschachtelte Zeichnungsaufrufe.
  param([Parameter(Mandatory)][hashtable]$State)
  if ($State.Busy -or $State.Closed) { return }
  $State.Busy = $true
  try {
    $answer = @(& $State.OnTick)
    if ($answer.Count -gt 0 -and $answer[-1] -is [bool] -and $answer[-1]) {
      $State.Closed = $true
      $State.Result.Action = 'Cancel'
      $State.Result.Keys = [string[]]@()
      $State.Window.Close()
    }
  } catch {
    if (-not $State.Logged) {
      $State.Logged = $true
      Write-Log -Level Warn -Message ('Auswahlfenster: Fehler im Takt: ' + $_.Exception.Message)
    }
  } finally {
    $State.Busy = $false
  }
}

function Show-SelectionWindow {
  <# Zeigt das Fenster modal. Rückgabe: @{ Action = 'Install'|'Cancel'|'Close'; Keys }. Wirft, wenn es sich nicht öffnen lässt.
     -OnTick läuft im Fenster-Thread; die Namen hier sind lang, weil OnTick Variablen dieser Funktion sehen könnte. #>
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries,
    [scriptblock]$OnTick,
    [int]$TickMs = 250
  )
  if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Das Fenster braucht einen STA-Thread.' }
  if (-not [Environment]::UserInteractive) { throw 'Keine Benutzersitzung für ein Fenster.' }

  $selectionUi = New-SelectionWindow -Entries $Entries
  $selectionTimer = $null
  # das offene Fenster (für Tests mit echtem Fenster)
  $Script:SelectionOpen = $selectionUi.Window
  try {
    if ($OnTick) {
      $selectionTimer = New-Object System.Windows.Threading.DispatcherTimer
      $selectionTimer.Interval = [TimeSpan]::FromMilliseconds($TickMs)
      $selectionTimer.Tag = @{ Window = $selectionUi.Window; Result = $selectionUi.Result; OnTick = $OnTick; Busy = $false; Closed = $false; Logged = $false }
      $selectionTimer.Add_Tick({ Invoke-SelectionTick -State $this.Tag })
      $selectionTimer.Start()
    }
    [void]$selectionUi.Window.ShowDialog()
  } finally {
    if ($selectionTimer) { $selectionTimer.Stop() }
    try { $selectionUi.Window.Close() } catch { }
    $Script:SelectionOpen = $null
  }
  return $selectionUi.Result
}

# ---------------------------------------------------------------- Ersatz in der Konsole

function Format-ConsoleSelection {
  # Die Liste als Zeilen für 80x25: drei Spalten zu 26 Zeichen, schon Installiertes in der Überschrift
  param([Parameter(Mandatory)][object[]]$Entries, [Parameter(Mandatory)][hashtable]$Numbers)
  $cut = { param([string]$s, [int]$max) if ($s.Length -le $max) { $s } else { $s.Substring(0, $max - 1) + '…' } }
  $groups = [ordered]@{}
  foreach ($e in $Entries) {
    if (-not $groups.Contains($e.Category)) { $groups[$e.Category] = New-Object System.Collections.ArrayList }
    [void]$groups[$e.Category].Add($e)
  }
  foreach ($category in $groups.Keys) {
    $head = Get-CategoryTitle $category
    $installed = @($groups[$category] | Where-Object { $_.Installed } | ForEach-Object { $_.Name })
    if ($installed.Count) { $head += '  (bereits installiert: ' + ($installed -join ', ') + ')' }
    # lange Überschriften an Wortgrenzen umbrechen
    while ($head.Length -gt 79) {
      $at = $head.LastIndexOf(' ', 79)
      if ($at -le 4) { $at = 79 }
      $head.Substring(0, $at).TrimEnd()
      $head = '    ' + $head.Substring($at).TrimStart()
    }
    $head
    $row = ''
    $column = 0
    foreach ($e in $groups[$category]) {
      if ($e.Installed) { continue }
      $mark = ' '
      if ($e.Selected) { $mark = 'x' }
      $cell = '{0,2} [{1}] {2}' -f $Numbers[$e.Key], $mark, (& $cut $e.Name 18)
      $row += $cell.PadRight(26)
      $column++
      if ($column -eq 3) { $row.TrimEnd(); $row = ''; $column = 0 }
    }
    if ($column) { $row.TrimEnd() }
  }
}

function Read-SelectionLine {
  <# Liest eine Zeile Taste für Taste: Install.ps1 setzt TreatControlCAsInput, damit gehen Rücktaste und Enter in
     Console.ReadLine nicht richtig. $null = Strg+C oder keine lesbare Konsole.
     Vorher Getipptes wird verworfen: ein altes Enter würde sonst sofort alles installieren. #>
  param(
    [scriptblock]$ReadKey = { [Console]::ReadKey($true) },
    [scriptblock]$KeyAvailable = { [Console]::KeyAvailable },
    [scriptblock]$Echo = { param($t) [Console]::Write($t) }
  )
  $isBreak = { param($k) ([int]$k.KeyChar -eq 3) -or ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) }
  $line = ''
  try {
    while (& $KeyAvailable) {
      if (& $isBreak (& $ReadKey)) { return $null }
    }
    & $Echo '> '
    while ($true) {
      $k = & $ReadKey
      if (& $isBreak $k) { & $Echo "`r`n"; return $null }
      if ($k.Key -eq [ConsoleKey]::Enter) { & $Echo "`r`n"; return $line }
      if ($k.Key -eq [ConsoleKey]::Backspace) {
        if ($line.Length) { $line = $line.Substring(0, $line.Length - 1); & $Echo "`b `b" }
        continue
      }
      if (-not [char]::IsControl($k.KeyChar)) { $line += $k.KeyChar; & $Echo ([string]$k.KeyChar) }
    }
  } catch [System.Management.Automation.PipelineStoppedException] {
    throw
  } catch {
    Write-Log -Level Warn -Message ('Eingabe nicht lesbar: ' + $_.Exception.Message)
    return $null
  }
}

function Read-ConsoleSelection {
  # Auswahl ohne Fenster. Rückgabe wie Show-SelectionWindow. -ReadLine liefert $null = Abbruch.
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries,
    [scriptblock]$ReadLine = { Read-SelectionLine },
    [scriptblock]$Write = { param($t) Write-Host $t }
  )
  $list = @(foreach ($e in $Entries) { $e.Clone() })
  $open = @($list | Where-Object { -not $_.Installed })
  if ($open.Count -eq 0) {
    & $Write 'Alles ist schon installiert, es gibt nichts zu tun.'
    return @{ Action = 'Close'; Keys = [string[]]@() }
  }
  $numbers = @{}
  for ($i = 0; $i -lt $open.Count; $i++) { $numbers[$open[$i].Key] = $i + 1 }

  $show = $true
  while ($true) {
    if ($show) {
      foreach ($l in Format-ConsoleSelection -Entries $list -Numbers $numbers) { & $Write $l }
      & $Write (Get-SelectionCountText -Entries $list)
      & $Write 'Nummern schalten um (z. B. 3 7-9), Enter = installieren, a = abbrechen'
      $show = $false
    }
    $text = & $ReadLine
    if ($null -eq $text) { break }
    $text = ([string]$text).Trim()
    if ($text -eq 'a' -or $text.Contains([string][char]3)) { break }
    if ($text -eq '') {
      $keys = [string[]]@($open | Where-Object { $_.Selected } | ForEach-Object { $_.Key })
      if ($keys.Count) { return @{ Action = 'Install'; Keys = $keys } }
      & $Write 'Nichts ausgewählt. Nummern eingeben oder a zum Abbrechen.'
      continue
    }
    # erst alles prüfen: bei einem Fehler ändert sich nichts
    $toggle = @{}
    $valid = $true
    foreach ($token in (($text -replace '\s*-\s*', '-') -split '[\s,;]+' | Where-Object { $_ })) {
      if ($token -notmatch '^(\d{1,4})(?:-(\d{1,4}))?$') { $valid = $false; break }
      $from = [int]$Matches[1]
      $to = $from
      if ($Matches[2]) { $to = [int]$Matches[2] }
      if ($from -lt 1 -or $to -gt $open.Count -or $to -lt $from) { $valid = $false; break }
      foreach ($n in $from..$to) { $toggle[$n] = $true }
    }
    if (-not $valid -or $toggle.Count -eq 0) {
      & $Write ('Nicht verstanden: Nummern von 1 bis {0}, Bereiche wie 7-9.' -f $open.Count)
      continue
    }
    foreach ($n in $toggle.Keys) { $open[$n - 1].Selected = -not $open[$n - 1].Selected }
    & $Write ''
    $show = $true
  }
  return @{ Action = 'Cancel'; Keys = [string[]]@() }
}

# ---------------------------------------------------------------- Fenster, sonst Konsole

function Invoke-ProgramSelection {
  # Rückgabe wie Show-SelectionWindow, zusätzlich Via = 'Fenster'|'Konsole'
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries,
    [scriptblock]$OnTick,
    [scriptblock]$BeforeConsole
  )
  try {
    $selection = Show-SelectionWindow -Entries $Entries -OnTick $OnTick
    $selection.Via = 'Fenster'
    return $selection
  } catch [System.Management.Automation.PipelineStoppedException] {
    throw
  } catch {
    Write-Log -Level Warn -Message ('Auswahlfenster nicht möglich, Auswahl in der Konsole: ' + $_.Exception.Message)
  }
  if ($BeforeConsole) { & $BeforeConsole | Out-Null }
  $selection = Read-ConsoleSelection -Entries $Entries
  $selection.Via = 'Konsole'
  return $selection
}
