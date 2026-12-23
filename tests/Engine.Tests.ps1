# Engine.Tests.ps1 - Pester 3.4
# Es wird nichts installiert: -DryRun, harmlose Fake-Jobs (powershell.exe mit Start-Sleep/exit), Fake-Worker in einem
# kopierten lib-Ordner (fuer die Runspaces, dort greifen keine Mocks) und Mocks im Hauptthread.
$script:LibDir = (Resolve-Path "$PSScriptRoot\..\lib").Path
. "$script:LibDir\Common.ps1"
. "$script:LibDir\ProgramList.ps1"
. "$script:LibDir\Ui.ps1"
. "$script:LibDir\Detect.ps1"
. "$script:LibDir\Methods.ps1"
. "$script:LibDir\Prereq.ps1"
. "$script:LibDir\Engine.ps1"

$script:PsExe = Join-Path $PSHOME 'powershell.exe'

# ------------------------------------------------------------------ Hilfsfunktionen (nur im Test)

function New-TestState {
  param([string[]]$Lines = @(), [hashtable]$Options = @{}, $Tools = $null)
  if ($null -eq $Tools) { $Tools = @{ Winget = 'C:\fake\winget.exe'; WingetCanDownload = $true; Choco = $null; ChocoInstallable = $false } }
  $progs = @(foreach ($l in $Lines) { ConvertFrom-ProgramLine $l })
  $o = @{
    DryRun = $false; LibDir = $script:LibDir; RetryPauseSec = 0; BusyWaitMaxSec = 0; BusyWaitStepSec = 1
    WorkDir = (Join-Path $TestDrive ('work_' + [guid]::NewGuid().ToString('N')))
  }
  foreach ($k in @($Options.Keys)) { $o[$k] = $Options[$k] }
  return New-SyncState -Programs $progs -Tools $Tools -Options $o
}

function New-TestJob {
  param([string]$Key, [string]$Command, [string]$Method = 'winget', [string]$Kind = 'local')
  return @{
    Key = $Key; Method = $Method; Kind = $Kind; FilePath = $script:PsExe
    Arguments = ('-NoProfile -NonInteractive -Command "{0}"' -f $Command)
    SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = $Key
  }
}

function Add-TestInstallJob {
  # Legt ein Item an, das schon "geladen" ist, und stellt einen harmlosen local-Job in die Warteschlange.
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Key, [int]$Seconds = 1, [string]$Command)
  if (-not $Command) { $Command = 'Start-Sleep -Seconds {0}' -f $Seconds }
  $prog = ConvertFrom-ProgramLine ('{0}  # Test {0}' -f $Key)
  $item = New-EngineItem -Program $prog -MaxAttempts 1
  $item.Status = 'Lädt herunter'; $item.Progress = 100; $item.Method = 'winget'
  $item.Chain = [string[]]@('winget'); $item.HandedOver = $true
  $State.Items[$prog.Key] = $item
  $State.InstallQueue.Enqueue((New-TestJob -Key $prog.Key -Command $Command))
}

function Set-Queued {
  # Item als "geladen, Job in der Warteschlange" markieren (fuer Invoke-InstallWorker im Hauptthread)
  param($State, [string]$Key, [string[]]$Chain = @('winget', 'choco'), [string]$Kind = 'winget-install')
  $item = $State.Items[$Key]
  $item.Chain = $Chain; $item.ChainIndex = 0; $item.Method = $Chain[0]
  $item.Status = 'Lädt herunter'; $item.Progress = 100; $item.HandedOver = $true
  $State.InstallQueue.Enqueue((New-TestJob -Key $Key -Command 'exit 0' -Method $Chain[0] -Kind $Kind))
}

function New-FakeLibDir {
  # Kopie von lib\ plus zz_Fake.ps1 (wird zuletzt geladen und ueberschreibt Funktionen in den Runspaces)
  param([Parameter(Mandatory)][string]$Override)
  $dir = Join-Path $TestDrive ('lib_' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  Copy-Item -Path (Join-Path $script:LibDir '*.ps1') -Destination $dir
  [IO.File]::WriteAllText((Join-Path $dir 'zz_Fake.ps1'), $Override, (New-Object Text.UTF8Encoding $true))
  return $dir
}

function New-TestItemFiles {
  # Legt <WorkDir>\<Key>\<Methode>\setup.exe an (wie ein fertiger Download) und gibt <WorkDir>\<Key> zurueck
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Key, [string]$Method = 'winget')
  $d = Join-Path (Join-Path $State.Options.WorkDir (ConvertTo-SafeFileName $Key)) $Method
  New-Item -ItemType Directory -Path $d -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $d 'setup.exe') -Value 'x'
  return (Split-Path -Parent $d)
}

function Get-TraceEvents {
  param($State)
  @($State.Trace.ToArray() | ForEach-Object {
      $p = $_ -split '\|'
      [pscustomobject]@{ Kind = $p[0]; Key = $p[1]; Value = $p[2] }
    })
}

function Assert-Serial {
  # Start/Ende je Key aus State.Trace; nach Start sortiert muss gelten: Ende[i] <= Start[i+1]
  param($State, [int]$Expected)
  $ev = @(Get-TraceEvents $State | Where-Object { $_.Kind -eq 'start' -or $_.Kind -eq 'end' })
  $ev.Count | Should Be (2 * $Expected)
  # in Einfuegereihenfolge: immer start(k), end(k) im Wechsel
  for ($i = 0; $i -lt $ev.Count; $i += 2) {
    $ev[$i].Kind | Should Be 'start'
    $ev[$i + 1].Kind | Should Be 'end'
    $ev[$i + 1].Key | Should Be $ev[$i].Key
  }
  $runs = @(for ($i = 0; $i -lt $ev.Count; $i += 2) { [pscustomobject]@{ Key = $ev[$i].Key; Start = [long]$ev[$i].Value; End = [long]$ev[$i + 1].Value } })
  $runs = @($runs | Sort-Object Start)
  foreach ($r in $runs) { ($r.End -ge $r.Start) | Should Be $true }
  for ($i = 0; $i -lt $runs.Count - 1; $i++) { ($runs[$i].End -le $runs[$i + 1].Start) | Should Be $true }
}

function New-Result {
  param([string]$Result, [bool]$Retry = $false, [bool]$Reboot = $false, [string]$Message = '', [int]$ExitCode = 0)
  [pscustomobject]@{ Result = $Result; Retry = $Retry; Reboot = $Reboot; Message = $Message; ExitCode = $ExitCode }
}

# ------------------------------------------------------------------ Fake-Worker fuer die Runspaces

$script:FakeThrow = @'
function Invoke-ProgramWorker {
  param($State, $Key)
  if ($Key -like 'boom.*') { throw ('Kaputt ' + $Key) }
  $State.Items[$Key].Status = 'Erfolgreich'
}
'@

$script:FakeSilent = @'
function Invoke-ProgramWorker { param($State, $Key) }
'@

$script:FakeConcurrency = @'
function Invoke-ProgramWorker {
  param($State, $Key)
  $State.Trace.Enqueue('pstart|' + $Key + '|' + [DateTime]::UtcNow.Ticks)
  Start-Sleep -Milliseconds 1000
  $State.Trace.Enqueue('pend|' + $Key + '|' + [DateTime]::UtcNow.Ticks)
  $State.Items[$Key].Status = 'Erfolgreich'
}
'@

$script:FakeEnqueue = @'
function Invoke-ProgramWorker {
  param($State, $Key)
  $item = $State.Items[$Key]
  $item.Chain = [string[]]@('winget'); $item.Method = 'winget'
  $item.Status = 'Lädt herunter'; $item.Progress = 100; $item.HandedOver = $true
  $State.InstallQueue.Enqueue(@{
    Key = $Key; Method = 'winget'; Kind = 'local'; FilePath = (Join-Path $PSHOME 'powershell.exe')
    Arguments = '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 1"'
    SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = $Key
  })
}
'@

# winget-Job endet mit 0x8A150014 (NotFound), der choco-Job mit 0 -> Fallback ueber Installations-Worker und Pool
$script:FakeFallback = @'
function Invoke-ProgramWorker {
  param($State, $Key)
  $item = $State.Items[$Key]
  if ($null -eq $item.Chain) { $item.Chain = [string[]]@('winget', 'choco') }
  $m = $item.Chain[[int]$item.ChainIndex]
  $code = 0
  if ($m -eq 'winget') { $code = -1978335212 }
  $item.WingetInstallTried = $true   # der winget-install-Zwischenschritt (Engine) ist hier nicht Thema
  $item.Method = $m; $item.Status = 'Lädt herunter'; $item.Progress = 100; $item.HandedOver = $true
  $State.Trace.Enqueue('pool|' + $Key + '|' + $m)
  $State.InstallQueue.Enqueue(@{
    Key = $Key; Method = $m; Kind = 'local'; FilePath = (Join-Path $PSHOME 'powershell.exe')
    Arguments = ('-NoProfile -NonInteractive -Command "exit {0}"' -f $code)
    SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = $Key
  })
}
'@

$script:FakeRetry = @'
function Invoke-ProgramWorker {
  param($State, $Key)
  $item = $State.Items[$Key]
  $State.Trace.Enqueue('worker|' + $Key + '|' + $item.Attempt)
  switch -Wildcard ($Key) {
    'retry.*'     { if ([int]$item.Attempt -lt 2) { $item.Status = 'Fehlgeschlagen'; $item.Retry = $true; $item.Reason = 'Netzfehler' } else { $item.Status = 'Erfolgreich' } }
    'noretry.*'   { $item.Status = 'Fehlgeschlagen'; $item.Retry = $false; $item.Reason = 'Paket kaputt' }
    'always.*'    { $item.Status = 'Fehlgeschlagen'; $item.Retry = $true; $item.Reason = 'immer kaputt' }
    'meanwhile.*' { $item.Status = 'Fehlgeschlagen'; $item.Retry = $true; $item.Reason = 'Netzfehler' }
  }
}
'@

# Download-Phase: Versuch 1 -> winget scheitert wiederholbar (Netz), choco deterministisch (kein Paket); Versuch 2 klappt
$script:FakeMixedDownload = @'
function Invoke-MethodDownload {
  param($Program, $Method, $Tools, $WorkDir, $State)
  $key = [string]$Program.Key
  $att = [int]$State.Items[$key].Attempt
  $State.Trace.Enqueue('dl|' + $key + '|' + $Method + ':' + $att)
  if ($att -eq 1) {
    if ($Method -eq 'winget') { return @{ Ok = $false; Job = $null; Reason = 'winget: Keine Netzwerkverbindung'; Retry = $true } }
    return @{ Ok = $false; Job = $null; Reason = 'choco: kein Paket gefunden'; Retry = $false }
  }
  return @{ Ok = $true; Reason = ''; Retry = $false; Job = @{
    Key = $key; Method = $Method; Kind = 'local'; FilePath = (Join-Path $PSHOME 'powershell.exe')
    Arguments = '-NoProfile -NonInteractive -Command "exit 0"'; SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = $key } }
}
'@

# Echte Worker, nur Laden und Installieren sind Attrappen. Schluessel 'selbst.*': winget install (laedt selbst), sonst lokaler Installer
$script:FakeSlots = @'
function Test-InstallerBusy { param($Ignore) $null }
function Invoke-MethodDownload {
  param($Program, $Method, $Tools, $WorkDir, $State)
  $State.Trace.Enqueue('dstart|' + $Program.Key + '|')
  Start-Sleep -Milliseconds 700
  $State.Trace.Enqueue('dend|' + $Program.Key + '|')
  $kind = 'local'
  if ($Program.Key -like 'selbst.*') { $kind = 'winget-install' }
  return @{ Ok = $true; Reason = ''; Retry = $false; Job = @{ Key = $Program.Key; Method = $Method; Kind = $kind; PackageId = $Program.Key } }
}
function Invoke-InstallJob {
  param($Job, $Tools, $TimeoutSec, $State)
  Start-Sleep -Milliseconds 1500
  return [pscustomobject]@{ Result = 'Success'; Retry = $false; Reboot = $false; Message = 'Erfolgreich'; ExitCode = 0 }
}
'@

$script:FakeDeadInstaller = $script:FakeEnqueue + @'

function Invoke-InstallWorker { param($State) throw 'Installations-Worker kaputt' }
'@

# ================================================================== Tests aus dem Plan

Describe 'Invoke-Run DryRun' {
  It 'setzt alle Programme auf Geplant oder Manuell, ohne etwas zu laden' {
    $progs = @((ConvertFrom-ProgramLine 'Foo.Bar # Foo'), (ConvertFrom-ProgramLine 'Nur Ein Name'))
    $tools = @{ Winget='C:\fake\winget.exe'; WingetCanDownload=$true; Choco=$null; ChocoInstallable=$false }
    $s = New-SyncState -Programs $progs -Tools $tools -Options @{ DryRun=$true; WorkDir=$TestDrive; LibDir=(Resolve-Path "$PSScriptRoot\..\lib").Path; MaxAttempts=3 }
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Retries 0 -Render {}
    $s.Items['foo.bar'].Status | Should Be 'Geplant (DryRun)'
    $s.Items['foo.bar'].Message | Should Match 'winget'
    @('Geplant (DryRun)', 'Manuell nötig') -contains $s.Items['nur ein name'].Status | Should Be $true
    @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force).Count | Should Be 0
    $s.InstallQueue.Count | Should Be 0
  }
}

Describe 'Installations-Warteschlange' {
  It 'führt nie zwei Jobs gleichzeitig aus' {
    $s = New-TestState
    Add-TestInstallJob -State $s -Key 'Test.Eins' -Seconds 1
    Add-TestInstallJob -State $s -Key 'Test.Zwei' -Seconds 1
    Add-TestInstallJob -State $s -Key 'Test.Drei' -Seconds 1
    Invoke-Batch -State $s -Keys @('test.eins', 'test.zwei', 'test.drei') -MaxParallel 3 -Render {}
    Assert-Serial -State $s -Expected 3
    foreach ($k in 'test.eins', 'test.zwei', 'test.drei') { $s.Items[$k].Status | Should Be 'Erfolgreich' }
    $s.InstallerRunning | Should BeNullOrEmpty
  }
  It 'bleibt seriell, wenn mehrere Pool-Worker gleichzeitig Jobs einreihen' {
    $lib = New-FakeLibDir $script:FakeEnqueue
    $s = New-TestState -Lines @('Para.Eins', 'Para.Zwei', 'Para.Drei') -Options @{ LibDir = $lib }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 3 -Render {}
    Assert-Serial -State $s -Expected 3
    foreach ($k in @($s.Items.Keys)) { $s.Items[$k].Status | Should Be 'Erfolgreich' }
  }
}

# ================================================================== New-SyncState

Describe 'New-SyncState' {
  It 'baut geordnete Items in der Form aus Task 2 plus Engine-Felder' {
    $progs = @((ConvertFrom-ProgramLine 'Zeta.App # Zeta'), (ConvertFrom-ProgramLine 'Alpha.App # Alpha'), (ConvertFrom-ProgramLine 'Nur Ein Name'))
    $s = New-SyncState -Programs $progs -Tools @{ Winget = 'C:\w.exe' } -Options @{ WorkDir = $TestDrive; LibDir = $script:LibDir; MaxAttempts = 4 }
    @($s.Items.Keys) -join ',' | Should Be 'zeta.app,alpha.app,nur ein name'
    $i = $s.Items['zeta.app']
    $i.Key | Should Be 'zeta.app'
    $i.Name | Should Be 'Zeta'
    $i.Status | Should Be 'Wartend'
    $i.Progress | Should Be 0
    $i.Method | Should Be ''
    $i.Attempt | Should Be 1
    $i.MaxAttempts | Should Be 4
    $i.Message | Should Be ''
    $i.Program.WingetId | Should Be 'Zeta.App'
    $i.Chain | Should BeNullOrEmpty
    $i.ChainIndex | Should Be 0
    $i.Reason | Should Be ''
    $i.Reboot | Should Be $false
  }
  It 'hat Warteschlange, Flags, Tools, Optionen mit Standardwerten' {
    $s = New-SyncState -Programs @() -Tools @{ Winget = 'C:\w.exe'; Choco = $null } -Options @{ WorkDir = $TestDrive; LibDir = $script:LibDir }
    $s.IsSynchronized | Should Be $true
    $s.InstallQueue.GetType().FullName | Should Match 'ConcurrentQueue.*Hashtable'
    $s.Trace.GetType().FullName | Should Match 'ConcurrentQueue.*String'
    $s.Cancel | Should Be $false
    $s.BatchDone | Should Be $false
    $s.InstallerRunning | Should BeNullOrEmpty
    $s.RebootRequired | Should Be $false
    ($s.StartTime -is [datetime]) | Should Be $true
    $s.Tools.Winget | Should Be 'C:\w.exe'
    $s.Options.DryRun | Should Be $false
    $s.Options.DownloadTimeoutSec | Should Be 1800
    $s.Options.InstallTimeoutSec | Should Be 1200
    $s.Options.MaxAttempts | Should Be 3
    $s.Options.RetryPauseSec | Should Be 30
    $s.Options.BusyWaitMaxSec | Should Be 300
    $s.Options.BusyWaitStepSec | Should Be 10
    $s.Items.Count | Should Be 0
  }
  It 'übernimmt angegebene Werte (auch 0) und lässt doppelte Keys weg' {
    $progs = @((ConvertFrom-ProgramLine 'Foo.Bar # Foo'), (ConvertFrom-ProgramLine 'foo.bar # zweimal'))
    $s = New-SyncState -Programs $progs -Tools @{} -Options @{ WorkDir = $TestDrive; LibDir = $script:LibDir; DownloadTimeoutSec = 5; InstallTimeoutSec = 7; RetryPauseSec = 0; DryRun = $true }
    $s.Items.Count | Should Be 1
    $s.Items['foo.bar'].Name | Should Be 'Foo'
    $s.Options.DownloadTimeoutSec | Should Be 5
    $s.Options.InstallTimeoutSec | Should Be 7
    $s.Options.RetryPauseSec | Should Be 0
    $s.Options.DryRun | Should Be $true
  }
}

# ================================================================== Invoke-ProgramWorker (im Hauptthread, mit Mocks)

Describe 'Invoke-ProgramWorker' {
  Mock Test-InstallerBusy { $null }
  $noTools = @{ Winget = $null; WingetCanDownload = $false; Choco = $null; ChocoInstallable = $false }
  $wgChoco = @{ Winget = 'C:\fake\winget.exe'; WingetCanDownload = $true; Choco = $null; ChocoInstallable = $true }
  $okJob = { @{ Ok = $true; Job = @{ Key = [string]$Program.Key; Method = $Method; Kind = 'local'; FilePath = 'C:\fake\setup.exe'; Arguments = '/S'; SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = '' }; Reason = ''; Retry = $false } }

  Context 'leere Kette mit ManualUrl aus Resolve-DirectSource -> Manuell nötig mit Link' {
    It 'leere Kette mit ManualUrl aus Resolve-DirectSource -> Manuell nötig mit Link' {
      Mock Resolve-DirectSource { @{ Url = $null; Args = ''; ManualUrl = 'https://example.org/handbuch' } }
      $s = New-TestState -Lines @('Spezial Treiber') -Tools $noTools
      Invoke-ProgramWorker -State $s -Key 'spezial treiber'
      $s.Items['spezial treiber'].Status | Should Be 'Manuell nötig'
      $s.Items['spezial treiber'].Message | Should Be 'https://example.org/handbuch'
    }
  }
  Context 'leere Kette ohne ManualUrl, mit winget-ID -> winstall-Link' {
    It 'leere Kette ohne ManualUrl, mit winget-ID -> winstall-Link' {
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $noTools
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
      $s.Items['foo.bar'].Message | Should Be 'https://winstall.app/apps/Foo.Bar'
    }
  }
  Context 'leere Kette ohne ManualUrl, nur Name -> Google-Suche' {
    It 'leere Kette ohne ManualUrl, nur Name -> Google-Suche' {
      $s = New-TestState -Lines @('Nur Ein Name') -Tools $noTools
      Invoke-ProgramWorker -State $s -Key 'nur ein name'
      $s.Items['nur ein name'].Status | Should Be 'Manuell nötig'
      $s.Items['nur ein name'].Message | Should Be 'https://www.google.com/search?q=Nur%20Ein%20Name+download'
    }
  }
  Context 'DryRun -> Geplant (DryRun) mit Methode, nichts geladen' {
    It 'DryRun -> Geplant (DryRun) mit Methode, nichts geladen' {
      Mock Invoke-MethodDownload { throw 'darf im DryRun nicht laufen' }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco -Options @{ DryRun = $true }
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Geplant (DryRun)'
      $s.Items['foo.bar'].Message | Should Be 'würde via winget installieren'
      $s.Items['foo.bar'].Method | Should Be 'winget'
      Assert-MockCalled Invoke-MethodDownload -Scope It -Times 0 -Exactly
      $s.InstallQueue.Count | Should Be 0
    }
  }
  Context 'Download ok -> Job in die Warteschlange, Status bleibt Lädt herunter mit 100 %' {
    It 'Download ok -> Job in die Warteschlange, Status bleibt Lädt herunter mit 100 %' {
      Mock Invoke-MethodDownload $okJob
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $i = $s.Items['foo.bar']
      $i.Status | Should Be 'Lädt herunter'
      $i.Progress | Should Be 100
      $i.Method | Should Be 'winget'
      $i.HandedOver | Should Be $true
      $i.Message | Should Be 'geladen, wartet auf Installation'
      $s.InstallQueue.Count | Should Be 1
      $j = $null; [void]$s.InstallQueue.TryDequeue([ref]$j)
      $j.Key | Should Be 'foo.bar'
      $j.Method | Should Be 'winget'
    }
  }
  Context 'winget install lädt selbst: hier ist noch nichts geladen' {
    It 'winget install lädt selbst: hier ist noch nichts geladen' {
      Mock Invoke-MethodDownload { @{ Ok = $true; Reason = ''; Retry = $false; Job = (New-TestJob -Key 'foo.bar' -Command 'exit 0' -Kind 'winget-install') } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Message | Should Be 'wartet auf Installation'
      $s.Items['foo.bar'].Progress | Should Be 0
    }
  }
  Context 'Download einer Methode scheitert -> nächste Methode' {
    It 'Download einer Methode scheitert -> nächste Methode' {
      Mock Invoke-MethodDownload -ParameterFilter { $Method -eq 'winget' } { @{ Ok = $false; Job = $null; Reason = 'winget: Kein passendes Paket gefunden'; Retry = $false } }
      Mock Invoke-MethodDownload -ParameterFilter { $Method -eq 'choco' } $okJob
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $i = $s.Items['foo.bar']
      $i.ChainIndex | Should Be 1
      $i.Method | Should Be 'choco'
      $j = $null; [void]$s.InstallQueue.TryDequeue([ref]$j)
      $j.Method | Should Be 'choco'
    }
  }
  Context 'beginnt bei ChainIndex' {
    It 'beginnt bei ChainIndex' {
      Mock Invoke-MethodDownload $okJob
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      $s.Items['foo.bar'].ChainIndex = 1
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      Assert-MockCalled Invoke-MethodDownload -Scope It -Times 0 -Exactly -ParameterFilter { $Method -eq 'winget' }
      Assert-MockCalled Invoke-MethodDownload -Scope It -Times 1 -Exactly -ParameterFilter { $Method -eq 'choco' }
    }
  }
  Context 'alle Methoden scheitern -> Fehlgeschlagen mit den Gründen aller Methoden' {
    It 'alle Methoden scheitern -> Fehlgeschlagen mit den Gründen aller Methoden' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = ('{0} kaputt' -f $Method); Retry = ($Method -eq 'choco') } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $i = $s.Items['foo.bar']
      $i.Status | Should Be 'Fehlgeschlagen'
      $i.Reason | Should Be 'winget kaputt; choco kaputt'
      $i.Retry | Should Be $true
      $s.InstallQueue.Count | Should Be 0
    }
  }
  Context 'alle scheitern ohne Retry (kein weiterer Versuch) -> Manuell nötig mit Link und Grund' {
    It 'alle scheitern ohne Retry (kein weiterer Versuch) -> Manuell nötig mit Link und Grund' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'nicht gefunden'; Retry = $false } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
      $s.Items['foo.bar'].ManualUrl | Should Be 'https://winstall.app/apps/Foo.Bar'
      $s.Items['foo.bar'].Message | Should Be 'Manuell nötig: https://winstall.app/apps/Foo.Bar – Grund: nicht gefunden'
      $s.Items['foo.bar'].Reason | Should Be 'nicht gefunden'
    }
  }
  Context 'alle scheitern mit Retry: erst wiederholen, im letzten Versuch Manuell nötig' {
    It 'alle scheitern mit Retry: erst wiederholen, im letzten Versuch Manuell nötig' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'Netz weg'; Retry = $true } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Retry | Should Be $true
      $s.Items['foo.bar'].Attempt = 3; $s.Items['foo.bar'].MaxAttempts = 3; $s.Items['foo.bar'].ChainIndex = 0
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
      $s.Items['foo.bar'].Message | Should Match 'Grund: Netz weg'
    }
  }
  Context 'neuer Versuch: alte Gründe zählen nicht mehr' {
    It 'neuer Versuch: alte Gründe zählen nicht mehr' {
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = ('{0}: erster Versuch' -f $Method); Retry = $true } }
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = ('{0}: zweiter Versuch' -f $Method); Retry = $true } }
      $s.Items['foo.bar'].ChainIndex = 0
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Reason | Should Be 'winget: zweiter Versuch; choco: zweiter Versuch'
    }
  }
  Context 'Download scheitert, Installation der nächsten Methode auch -> beide Gründe' {
    It 'Download scheitert, Installation der nächsten Methode auch -> beide Gründe' {
      Mock Invoke-MethodDownload -ParameterFilter { $Method -eq 'winget' } { @{ Ok = $false; Job = $null; Reason = 'winget: Kein passendes Paket gefunden'; Retry = $false } }
      Mock Invoke-MethodDownload -ParameterFilter { $Method -eq 'choco' } $okJob
      Mock Invoke-InstallJob { New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5 }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
      $s.Items['foo.bar'].Reason | Should Be 'winget: Kein passendes Paket gefunden; choco: Exit-Code 5'
    }
  }
  Context 'Retry-Flag wird über die Kette gesammelt: winget wiederholbar, choco deterministisch -> bleibt wiederholbar' {
    It 'Retry-Flag wird über die Kette gesammelt: winget wiederholbar, choco deterministisch -> bleibt wiederholbar' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = ('{0}: nix' -f $Method); Retry = ($Method -eq 'winget') } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $i = $s.Items['foo.bar']
      $i.Status | Should Be 'Fehlgeschlagen'
      $i.Retry | Should Be $true
      $i.Reason | Should Be 'winget: nix; choco: nix'
      $i.Attempt | Should Be 1
    }
    It 'beginnt jeden neuen Durchlauf der Kette ohne altes Retry-Flag' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'kaputt'; Retry = $false } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      $s.Items['foo.bar'].RetryAny = $true   # Rest aus einem früheren Versuch
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Retry | Should Be $false
    }
  }
  Context 'letzter Versuch: Manuell nötig mit Link ohne Netzwerkzugriff' {
    Mock Resolve-DirectSource { throw 'Netzwerk/Resolver darf nicht aufgerufen werden' }
    Mock Resolve-NvidiaAppUrl { throw 'Netzwerk/Resolver darf nicht aufgerufen werden' }
    Mock Get-WebText { throw 'Netzwerk darf nicht aufgerufen werden' }
    Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'Netz weg'; Retry = $true } }
    $cases = @(
      @{ Line = 'Foo.Bar # Foo';                                   Key = 'foo.bar';       Url = 'https://winstall.app/apps/Foo.Bar' },
      @{ Line = 'Nur Ein Name';                                    Key = 'nur ein name';  Url = 'https://www.google.com/search?q=Nur%20Ein%20Name+download' },
      @{ Line = 'AMD Chipset';                                     Key = 'amd chipset';   Url = 'https://www.amd.com/de/support/download/drivers.html' },
      @{ Line = 'NVIDIA App';                                      Key = 'nvidia app';    Url = 'https://www.nvidia.com/de-de/software/nvidia-app/' },
      @{ Line = 'Mit.Url | url:https://example.org/setup.exe # X'; Key = 'mit.url';       Url = 'https://example.org/setup.exe' }
    )
    foreach ($c in $cases) {
      It ('{0} -> Link {1}' -f $c.Key, $c.Url) {
        $s = New-TestState -Lines @($c.Line) -Tools $wgChoco -Options @{ MaxAttempts = 2 }
        $s.Items[$c.Key].Attempt = 2   # = MaxAttempts
        Invoke-ProgramWorker -State $s -Key $c.Key
        $i = $s.Items[$c.Key]
        $i.Status | Should Be 'Manuell nötig'
        $i.ManualUrl | Should Be $c.Url
        $i.Message | Should Be ('Manuell nötig: {0} – Grund: Netz weg' -f $c.Url)
        $i.Reason | Should Be 'Netz weg'
      }
    }
    It 'ruft weder Resolve-DirectSource noch Resolver noch Web auf' {
      $s = New-TestState -Lines @('NVIDIA App') -Tools $wgChoco -Options @{ MaxAttempts = 1 }
      Invoke-ProgramWorker -State $s -Key 'nvidia app'
      $s.Items['nvidia app'].Status | Should Be 'Manuell nötig'
      Assert-MockCalled Resolve-DirectSource -Scope It -Times 0 -Exactly
      Assert-MockCalled Resolve-NvidiaAppUrl -Scope It -Times 0 -Exactly
      Assert-MockCalled Get-WebText -Scope It -Times 0 -Exactly
    }
    It 'vor dem letzten Versuch bleibt ein wiederholbarer Fehler Fehlgeschlagen (kein Link)' {
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco -Options @{ MaxAttempts = 3 }
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Message | Should Be 'Netz weg'
    }
  }
  Context 'Download-Phase räumt das Programm-Verzeichnis in WorkDir auf' {
    It 'scheiternde Methoden hinterlassen nichts; andere Programme bleiben unberührt' {
      Mock Invoke-MethodDownload {
        $d = Join-Path (Join-Path $WorkDir (ConvertTo-SafeFileName ([string]$Program.Key))) $Method
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $d 'halb.part') -Value 'x'
        @{ Ok = $false; Job = $null; Reason = 'kaputt'; Retry = $false }
      }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      $other = New-TestItemFiles -State $s -Key 'anderes.programm'
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      Test-Path -LiteralPath (Join-Path $s.Options.WorkDir 'foo.bar') | Should Be $false
      Test-Path -LiteralPath (Join-Path $other 'winget\setup.exe') | Should Be $true
    }
    It 'erfolgreicher Download behält seine Dateien (der Installer braucht sie noch)' {
      Mock Invoke-MethodDownload {
        $d = Join-Path (Join-Path $WorkDir (ConvertTo-SafeFileName ([string]$Program.Key))) $Method
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $d 'setup.exe') -Value 'x'
        @{ Ok = $true; Reason = ''; Retry = $false; Job = @{ Key = [string]$Program.Key; Method = $Method; Kind = 'local'; FilePath = (Join-Path $d 'setup.exe'); Arguments = ''; SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = '' } }
      }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      Test-Path -LiteralPath (Join-Path $s.Options.WorkDir 'foo.bar\winget\setup.exe') | Should Be $true
    }
  }
  Context 'Exception -> Fehlgeschlagen mit Exception-Text' {
    It 'Exception -> Fehlgeschlagen mit Exception-Text' {
      Mock Invoke-MethodDownload { throw 'Boom im Download' }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Reason | Should Match 'Boom im Download'
    }
  }
  Context 'Cancel -> lädt nichts' {
    It 'Cancel -> lädt nichts' {
      Mock Invoke-MethodDownload $okJob
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      $s.Cancel = $true
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      Assert-MockCalled Invoke-MethodDownload -Scope It -Times 0 -Exactly
      $s.InstallQueue.Count | Should Be 0
    }
  }
}

# ================================================================== winget list vor der Methoden-Kette

Describe 'Test-WingetPackageListed' {
  function New-FakeWingetCmd {
    param([string]$Body)
    $f = Join-Path $TestDrive ('winget_' + [guid]::NewGuid().ToString('N') + '.cmd')
    Set-Content -LiteralPath $f -Value ("@echo off`r`n" + $Body) -Encoding Ascii
    return $f
  }
  $header = 'echo Name   ID       Version^& echo -----------------------'

  Context 'mit gemocktem Prozessaufruf' {
  It 'ruft winget list mit --id, --exact und den Nicht-interaktiv-Optionen auf (Timeout 60 s)' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = 'Git  Git.Git  2.50' } }
    Test-WingetPackageListed -WingetPath 'C:\w\winget.exe' -PackageId 'Git.Git' | Should Be $true
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -Exactly -ParameterFilter {
      $FilePath -eq 'C:\w\winget.exe' -and $Arguments -eq 'list --id Git.Git --exact --source winget --accept-source-agreements --disable-interactivity' -and $TimeoutSec -eq 60
    }
  }
  }
  Context 'mit Fake-winget (echter Prozess)' {
  It 'Exit 0 und ID in der Ausgabe -> $true (echtes Fake-winget)' {
    $f = New-FakeWingetCmd -Body ($header + "`r`necho Git              Git.Git      2.50.0`r`nexit /b 0")
    Test-WingetPackageListed -WingetPath $f -PackageId 'Git.Git' -TimeoutSec 30 | Should Be $true
  }
  It 'Exit ungleich 0 (nicht gefunden) -> $false' {
    $f = New-FakeWingetCmd -Body ("echo Git.Git`r`nexit /b 1")
    Test-WingetPackageListed -WingetPath $f -PackageId 'Git.Git' -TimeoutSec 30 | Should Be $false
  }
  It 'Exit 0, aber ID nicht in der Ausgabe -> $false' {
    $f = New-FakeWingetCmd -Body ("echo Es wurde kein installiertes Paket gefunden.`r`nexit /b 0")
    Test-WingetPackageListed -WingetPath $f -PackageId 'Foo.DoesNotExist' -TimeoutSec 30 | Should Be $false
  }
  It 'ein laengerer Name, der die ID nur enthaelt, zaehlt nicht' {
    $f = New-FakeWingetCmd -Body ("echo Foo   Foo.Bar.Baz   1.0`r`nexit /b 0")
    Test-WingetPackageListed -WingetPath $f -PackageId 'Foo.Bar' -TimeoutSec 30 | Should Be $false
  }
  It 'Gross/Klein egal' {
    $f = New-FakeWingetCmd -Body ("echo Git   git.git   1.0`r`nexit /b 0")
    Test-WingetPackageListed -WingetPath $f -PackageId 'Git.Git' -TimeoutSec 30 | Should Be $true
  }
  It 'Timeout -> $false und kein Haengen' {
    $f = New-FakeWingetCmd -Body ("ping -n 30 127.0.0.1 >nul")
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Test-WingetPackageListed -WingetPath $f -PackageId 'Git.Git' -TimeoutSec 2 | Should Be $false
    $sw.Elapsed.TotalSeconds | Should BeLessThan 25
  }
  It 'nicht startbares winget -> $false (wirft nie)' {
    Test-WingetPackageListed -WingetPath 'C:\gibt\es\nicht\winget.exe' -PackageId 'Git.Git' | Should Be $false
  }
  }
  Context 'mit gemocktem Prozessaufruf (Fehlerfaelle)' {
  It 'Exception im Prozessaufruf -> $false' {
    Mock Invoke-ProcessWithTimeout { throw 'boom' }
    Test-WingetPackageListed -WingetPath 'C:\w\winget.exe' -PackageId 'Git.Git' | Should Be $false
  }
  It 'leerer Pfad, leere oder unzulaessige ID -> $false ohne Aufruf' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    Test-WingetPackageListed -WingetPath '' -PackageId 'Git.Git' | Should Be $false
    Test-WingetPackageListed -WingetPath 'C:\w\winget.exe' -PackageId '' | Should Be $false
    Test-WingetPackageListed -WingetPath 'C:\w\winget.exe' -PackageId 'Foo Bar' | Should Be $false
    Test-WingetPackageListed -WingetPath 'C:\w\winget.exe' -PackageId 'a"b' | Should Be $false
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
  }
  }
}

Describe 'Invoke-ProgramWorker: winget list vor der Methoden-Kette' {
  Mock Test-InstallerBusy { $null }
  Mock Write-Log { }
  $wgChoco = @{ Winget = 'C:\fake\winget.exe'; WingetCanDownload = $true; Choco = $null; ChocoInstallable = $true }
  $okJob = { @{ Ok = $true; Job = @{ Key = [string]$Program.Key; Method = $Method; Kind = 'local'; FilePath = 'C:\fake\setup.exe'; Arguments = '/S'; SuccessCodes = [int[]]@(0); AsLimitedUser = $false; PackageId = '' }; Reason = ''; Retry = $false } }
  $listed = { @{ ExitCode = 0; TimedOut = $false; Output = "Name   ID        Version`r`nFoo    Foo.Bar   1.0" } }
  $notListed = { @{ ExitCode = -1978335212; TimedOut = $false; Output = 'Es wurde kein installiertes Paket gefunden.' } }

  It 'gelistet -> Bereits installiert, kein Download, Log "erkannt über winget list"' {
    Mock Invoke-ProcessWithTimeout $listed
    Mock Invoke-MethodDownload { throw 'darf nicht laufen' }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $i = $s.Items['foo.bar']
    $i.Status | Should Be 'Bereits installiert'
    $i.Progress | Should Be 100
    $i.Message | Should Match 'winget list'
    Assert-MockCalled Invoke-MethodDownload -Scope It -Times 0 -Exactly
    $s.InstallQueue.Count | Should Be 0
    Assert-MockCalled Write-Log -Scope It -ParameterFilter { $Message -like '*erkannt über winget list*' }
  }
  It 'nicht gelistet -> normale Kette (Download)' {
    Mock Invoke-ProcessWithTimeout $notListed
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $s.Items['foo.bar'].Status | Should Be 'Lädt herunter'
    $s.InstallQueue.Count | Should Be 1
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -Exactly -ParameterFilter { $Arguments -like 'list --id Foo.Bar --exact*' }
  }
  It 'Timeout oder Fehler der Pruefung -> normale Kette' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = $null; TimedOut = $true; Output = '' } }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $s.Items['foo.bar'].Status | Should Be 'Lädt herunter'
  }
  It 'Exception der Pruefung -> normale Kette' {
    Mock Invoke-ProcessWithTimeout { throw 'boom' }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $s.Items['foo.bar'].Status | Should Be 'Lädt herunter'
  }
  It 'DryRun: gelistet -> Bereits installiert (die Pruefung ist nur lesend)' {
    Mock Invoke-ProcessWithTimeout $listed
    Mock Invoke-MethodDownload { throw 'darf im DryRun nicht laufen' }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco -Options @{ DryRun = $true }
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $s.Items['foo.bar'].Status | Should Be 'Bereits installiert'
  }
  It 'DryRun: nicht gelistet, aber winget kennt die ID -> Geplant (DryRun)' {
    Mock Invoke-ProcessWithTimeout $notListed
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = 'Found Foo [Foo.Bar]' } } -ParameterFilter { $Arguments -like 'show --id Foo.Bar --exact*' }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco -Options @{ DryRun = $true }
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $i = $s.Items['foo.bar']
    $i.Status | Should Be 'Geplant (DryRun)'; $i.Message | Should Be 'würde via winget installieren'; $i.Reason | Should Be ''
  }
  It 'DryRun: ungültige winget-ID fällt schon hier auf' {
    Mock Invoke-ProcessWithTimeout $notListed
    $s = New-TestState -Lines @('Foo.Brr # Foo') -Tools $wgChoco -Options @{ DryRun = $true }
    Invoke-ProgramWorker -State $s -Key 'foo.brr'
    $i = $s.Items['foo.brr']
    $i.Status | Should Be 'Geplant (DryRun)'
    $i.Reason | Should Be "winget kennt 'Foo.Brr' nicht – Schreibweise in der Liste prüfen"
    $i.Message | Should Be $i.Reason
  }
  It 'DryRun: Name ohne Treffer bei winget wird ebenso gemeldet' {
    Mock Invoke-ProcessWithTimeout $notListed
    $s = New-TestState -Lines @('Nur Ein Name') -Tools $wgChoco -Options @{ DryRun = $true }
    Invoke-ProgramWorker -State $s -Key 'nur ein name'
    $s.Items['nur ein name'].Reason | Should Match "^winget kennt 'Nur Ein Name' nicht"
  }
  It 'DryRun: antwortet winget nicht, ist das kein Fehler der Liste' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0x8A15000F; TimedOut = $false; Output = '' } }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco -Options @{ DryRun = $true }
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    $s.Items['foo.bar'].Reason | Should Be ''
  }
  It 'Kette ohne winget -> keine Pruefung' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    $s.Items['foo.bar'].Chain = [string[]]@('choco')
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
    $s.Items['foo.bar'].Status | Should Be 'Lädt herunter'
  }
  It 'Programm ohne winget-ID -> keine Pruefung' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Nur Ein Name') -Tools $wgChoco
    $s.Items['nur ein name'].Chain = [string[]]@('winget')
    Invoke-ProgramWorker -State $s -Key 'nur ein name'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
  }
  It 'ohne winget-Pfad in den Werkzeugen -> keine Pruefung' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools @{ Winget = $null; WingetCanDownload = $false; Choco = $null; ChocoInstallable = $true }
    $s.Items['foo.bar'].Chain = [string[]]@('winget')
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
  }
  It 'mitten in der Kette (ChainIndex > 0) -> keine erneute Pruefung' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    Mock Invoke-MethodDownload $okJob
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    $s.Items['foo.bar'].Chain = [string[]]@('winget', 'choco')
    $s.Items['foo.bar'].ChainIndex = 1
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
    $s.Items['foo.bar'].Method | Should Be 'choco'
  }
  It 'Cancel -> keine Pruefung' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
    $s.Cancel = $true
    Invoke-ProgramWorker -State $s -Key 'foo.bar'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
  }
}

# ================================================================== Invoke-InstallWorker (im Hauptthread, mit Mocks)

Describe 'Invoke-InstallWorker' {
  Mock Test-InstallerBusy { $null }

  Context 'setzt die Ergebnisse je Exit-Info' {
    It 'setzt die Ergebnisse je Exit-Info' {
      Mock Invoke-InstallJob {
        switch ($Job.Key) {
          'ok.reboot'     { New-Result -Result 'Success' -Reboot $true -Message 'Erfolgreich, Neustart nötig' -ExitCode 3010 }
          'schon.da'      { New-Result -Result 'AlreadyInstalled' -Message 'Bereits installiert' }
          'weiter.geht'   { New-Result -Result 'NotFound' -Message 'Kein passendes Paket gefunden' }
          'nochmal.bitte' { New-Result -Result 'Busy' -Retry $true -Message 'Eine andere Installation läuft gerade' -ExitCode 1618 }
          'ende.aus'      { New-Result -Result 'Failed' -Message 'Exit-Code 5 (0x00000005)' -ExitCode 5 }
        }
      }
      $s = New-TestState -Lines @('Ok.Reboot', 'Schon.Da', 'Weiter.Geht', 'Nochmal.Bitte', 'Ende.Aus')
      foreach ($k in 'ok.reboot', 'schon.da', 'weiter.geht', 'nochmal.bitte') { Set-Queued -State $s -Key $k }
      Set-Queued -State $s -Key 'ende.aus' -Chain @('winget')
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['ok.reboot'].Status | Should Be 'Erfolgreich'
      $s.Items['ok.reboot'].Reboot | Should Be $true
      $s.RebootRequired | Should Be $true
      $s.Items['schon.da'].Status | Should Be 'Bereits installiert'
      $s.Items['weiter.geht'].Status | Should Be 'Wartend'
      $s.Items['weiter.geht'].ChainIndex | Should Be 1
      $s.Items['weiter.geht'].Reason | Should Match 'Kein passendes Paket'
      $s.Items['nochmal.bitte'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['nochmal.bitte'].Retry | Should Be $true
      $s.Items['nochmal.bitte'].Reason | Should Match 'andere Installation'
      $s.Items['ende.aus'].Status | Should Be 'Manuell nötig'   # nicht wiederholbar, Kette zu Ende -> kein weiterer Versuch
      $s.Items['ende.aus'].Retry | Should Be $false
      $s.Items['ende.aus'].Message | Should Match 'Grund: winget: Exit-Code 5'
      $s.InstallerRunning | Should BeNullOrEmpty
      $s.InstallQueue.Count | Should Be 0
      @(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'start' }).Count | Should Be 5
    }
  }
  Context 'Retry-Flag wird auch hier gesammelt: früherer wiederholbarer Fehler + deterministischer Fehler -> wiederholbar' {
    It 'Retry-Flag wird auch hier gesammelt: früherer wiederholbarer Fehler + deterministischer Fehler -> wiederholbar' {
      Mock Invoke-InstallJob { New-Result -Result 'Failed' -Message 'Exit-Code 5 (0x00000005)' -ExitCode 5 }
      $s = New-TestState -Lines @('Foo.Bar # Foo')
      Set-Queued -State $s -Key 'foo.bar' -Chain @('winget', 'choco')
      $s.Items['foo.bar'].ChainIndex = 1; $s.Items['foo.bar'].RetryAny = $true   # winget war per Netzfehler gescheitert
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Retry | Should Be $true
    }
  }
  Context 'letzter Versuch: wiederholbarer Fehler geht zur nächsten Methode, am Kettenende Manuell nötig' {
    Mock Invoke-InstallJob { New-Result -Result 'Busy' -Retry $true -Message 'Eine andere Installation läuft gerade' -ExitCode 1618 }
    Mock Resolve-DirectSource { throw 'Netzwerk darf nicht aufgerufen werden' }
    It 'letzter Versuch: wiederholbarer Fehler geht zur nächsten Methode, am Kettenende Manuell nötig' {
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Options @{ MaxAttempts = 1 }
      Set-Queued -State $s -Key 'foo.bar' -Chain @('winget', 'choco')
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $i = $s.Items['foo.bar']
      $i.Status | Should Be 'Wartend'
      $i.ChainIndex | Should Be 1
      $i.Reason | Should Match 'winget: Eine andere Installation'
      # zweiter Durchlauf (choco) - Kette zu Ende
      $i.ChainIndex = 1; $i.Method = 'choco'; $i.Status = 'Lädt herunter'; $i.HandedOver = $true
      $s.InstallQueue.Enqueue((New-TestJob -Key 'foo.bar' -Command 'exit 0' -Method 'choco'))
      Invoke-InstallWorker -State $s
      $i.Status | Should Be 'Manuell nötig'
      $i.ManualUrl | Should Be 'https://winstall.app/apps/Foo.Bar'
      $i.Message | Should Be 'Manuell nötig: https://winstall.app/apps/Foo.Bar – Grund: winget: Eine andere Installation läuft gerade; choco: Eine andere Installation läuft gerade'
      $i.Retry | Should Be $true
      Assert-MockCalled Resolve-DirectSource -Scope It -Times 0 -Exactly
    }
    It 'nicht im letzten Versuch: wiederholbarer Fehler bleibt Fehlgeschlagen (wird von Invoke-Run wiederholt)' {
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Options @{ MaxAttempts = 3 }
      Set-Queued -State $s -Key 'foo.bar' -Chain @('winget', 'choco')
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Retry | Should Be $true
      $s.Items['foo.bar'].ChainIndex | Should Be 0
    }
  }
  Context 'räumt <WorkDir>\<Key> nach dem Ergebnis auf (Erfolg, nächste Methode, Fehler)' {
    It 'räumt <WorkDir>\<Key> nach dem Ergebnis auf (Erfolg, nächste Methode, Fehler)' {
      Mock Invoke-InstallJob {
        switch ($Job.Key) {
          'gut.eins'   { New-Result -Result 'Success' -Message 'Erfolgreich' }
          'weiter.zwei' { New-Result -Result 'NotFound' -Message 'Kein passendes Paket gefunden' }
          'kaputt.drei' { New-Result -Result 'Failed' -Retry $true -Message 'Exit-Code 9' -ExitCode 9 }
        }
      }
      $s = New-TestState -Lines @('Gut.Eins', 'Weiter.Zwei', 'Kaputt.Drei', 'Anderes.Vier')
      $dirs = @{}
      foreach ($k in 'gut.eins', 'weiter.zwei', 'kaputt.drei') { $dirs[$k] = New-TestItemFiles -State $s -Key $k; Set-Queued -State $s -Key $k }
      $keep = New-TestItemFiles -State $s -Key 'anderes.vier'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      foreach ($k in 'gut.eins', 'weiter.zwei', 'kaputt.drei') { Test-Path -LiteralPath $dirs[$k] | Should Be $false }
      $s.Items['weiter.zwei'].Status | Should Be 'Wartend'
      Test-Path -LiteralPath (Join-Path $keep 'winget\setup.exe') | Should Be $true
      Test-Path -LiteralPath $s.Options.WorkDir | Should Be $true
    }
    It 'räumt auch bei einer Exception im Job auf' {
      Mock Invoke-InstallJob { throw 'Explodiert' }
      $s = New-TestState -Lines @('Boom.Eins')
      $dir = New-TestItemFiles -State $s -Key 'boom.eins'; Set-Queued -State $s -Key 'boom.eins'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      Test-Path -LiteralPath $dir | Should Be $false
      $s.Items['boom.eins'].Status | Should Be 'Fehlgeschlagen'
    }
  }
  Context 'winget install und choco install laden selbst: das steht dabei' {
    It 'winget install und choco install laden selbst: das steht dabei' {
      $script:JobView = @{}
      Mock Invoke-InstallJob {
        $it = $State.Items[$Job.Key]
        $script:JobView[$Job.Key] = '{0}|{1}|{2}' -f $it.Status, $it.Message, $it.Progress
        New-Result -Result 'Success' -Message 'Erfolgreich'
      }
      $s = New-TestState -Lines @('Selbst.Eins', 'Lokal.Zwei')
      Set-Queued -State $s -Key 'selbst.eins'; Set-Queued -State $s -Key 'lokal.zwei' -Kind 'local'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $script:JobView['selbst.eins'] | Should Be 'Installiert gerade|winget lädt und installiert|0'
      $script:JobView['lokal.zwei'] | Should Be 'Installiert gerade||100'
      $s.Items['selbst.eins'].Progress | Should Be 100
    }
  }
  Context 'Exception in einem Job stoppt die anderen nicht' {
    It 'Exception in einem Job stoppt die anderen nicht' {
      Mock Invoke-InstallJob { if ($Job.Key -eq 'boom.eins') { throw 'Explodiert' }; New-Result -Result 'Success' -Message 'Erfolgreich' }
      $s = New-TestState -Lines @('Boom.Eins', 'Gut.Zwei')
      Set-Queued -State $s -Key 'boom.eins'; Set-Queued -State $s -Key 'gut.zwei'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['boom.eins'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['boom.eins'].Reason | Should Match 'Explodiert'
      $s.Items['gut.zwei'].Status | Should Be 'Erfolgreich'
    }
  }
  Context 'wartet bei belegtem Installer (Grenzen per Options) und installiert dann trotzdem' {
    It 'wartet bei belegtem Installer (Grenzen per Options) und installiert dann trotzdem' {
      Mock Test-InstallerBusy { 'FakeSetup' }
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      $s = New-TestState -Lines @('Warte.Mal') -Options @{ BusyWaitMaxSec = 1; BusyWaitStepSec = 1 }
      Set-Queued -State $s -Key 'warte.mal'
      $s.BatchDone = $true
      $sw = [Diagnostics.Stopwatch]::StartNew()
      Invoke-InstallWorker -State $s
      $sw.Elapsed.TotalSeconds | Should BeGreaterThan 0.9
      $sw.Elapsed.TotalSeconds | Should BeLessThan 10
      Assert-MockCalled Test-InstallerBusy -Scope It -Times 2
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 1 -Exactly
      $s.Items['warte.mal'].Status | Should Be 'Erfolgreich'
    }
  }
  Context 'ein Prozess, der die Höchstwartezeit überdauert, bremst nur einmal' {
    It 'ein Prozess, der die Höchstwartezeit überdauert, bremst nur einmal' {
      Mock Test-InstallerBusy { if (@($Ignore) -contains 'DauerSetup') { $null } else { 'DauerSetup' } }
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      Mock Test-WingetPackageListed { $false }
      $s = New-TestState -Lines @('Eins.A', 'Zwei.B', 'Drei.C') -Options @{ BusyWaitMaxSec = 1; BusyWaitStepSec = 1 }
      foreach ($k in 'eins.a', 'zwei.b', 'drei.c') { Set-Queued -State $s -Key $k }
      $s.BatchDone = $true
      $sw = [Diagnostics.Stopwatch]::StartNew()
      Invoke-InstallWorker -State $s
      $sw.Elapsed.TotalSeconds | Should BeLessThan 2   # nur beim ersten Programm 1 s gewartet, nicht dreimal
      foreach ($k in 'eins.a', 'zwei.b', 'drei.c') { $s.Items[$k].Status | Should Be 'Erfolgreich' }
    }
  }
  Context 'während des Wartens anderweitig installiert -> Bereits installiert, Installer startet nicht' {
    It 'während des Wartens anderweitig installiert -> Bereits installiert, Installer startet nicht' {
      $script:BusyCalls = 0
      Mock Test-InstallerBusy { $script:BusyCalls++; if ($script:BusyCalls -le 1) { 'FremdSetup' } else { $null } }
      Mock Test-WingetPackageListed { $true }
      Mock Invoke-InstallJob { throw 'darf nicht laufen' }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Options @{ BusyWaitMaxSec = 5; BusyWaitStepSec = 1 }
      Set-Queued -State $s -Key 'foo.bar'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['foo.bar'].Status | Should Be 'Bereits installiert'
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 0 -Exactly
    }
  }
  Context 'Installer meldet einen Fehler' {
    # Roblox: Der Installer endet mit Absturz oder Code 7, obwohl das Programm danach installiert ist
    Mock Test-InstallerBusy { $null }
    Mock Invoke-InstallJob { New-Result -Result 'Failed' -Retry $true -Message 'Installer ist abgestürzt (0xC0000409)' -ExitCode -1073740791 }
    It 'das Programm ist trotzdem da -> Erfolgreich mit Hinweis, kein weiterer Versuch' {
      Mock Test-WingetPackageListed { $true }
      $s = New-TestState -Lines @('Roblox.Roblox # Roblox')
      Set-Queued -State $s -Key 'roblox.roblox'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $it = $s.Items['roblox.roblox']
      $it.Status | Should Be 'Erfolgreich'; $it.Retry | Should Be $false; [string]$it.Reason | Should Be ''
      $it.Message | Should Match 'abgestürzt'
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 1 -Exactly
    }
    It 'das Programm fehlt wirklich -> Fehlgeschlagen, Wiederholung am Ende' {
      Mock Test-WingetPackageListed { $false }
      $s = New-TestState -Lines @('Roblox.Roblox # Roblox')
      Set-Queued -State $s -Key 'roblox.roblox'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $it = $s.Items['roblox.roblox']
      $it.Status | Should Be 'Fehlgeschlagen'; $it.Retry | Should Be $true; $it.Reason | Should Match 'abgestürzt'
    }
  }
  Context 'ohne Wartezeit keine zusätzliche Prüfung' {
    It 'ohne Wartezeit keine zusätzliche Prüfung' {
      Mock Test-InstallerBusy { $null }
      Mock Test-WingetPackageListed { $true }
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      $s = New-TestState -Lines @('Foo.Bar # Foo')
      Set-Queued -State $s -Key 'foo.bar'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      $s.Items['foo.bar'].Status | Should Be 'Erfolgreich'
      Assert-MockCalled Test-WingetPackageListed -Scope It -Times 0 -Exactly
    }
  }
  Context 'richtet Chocolatey bei Bedarf genau einmal ein' {
    It 'richtet Chocolatey bei Bedarf genau einmal ein' {
      Mock Initialize-Choco { @{ Item = $null; Path = 'C:\fake\choco.exe' } }
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      $tools = @{ Winget = $null; WingetCanDownload = $false; Choco = $null; ChocoInstallable = $true }
      $s = New-TestState -Lines @('Choco.Eins', 'Choco.Zwei') -Tools $tools
      Set-Queued -State $s -Key 'choco.eins' -Chain @('choco') -Kind 'choco-install'
      Set-Queued -State $s -Key 'choco.zwei' -Chain @('choco') -Kind 'choco-install'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      Assert-MockCalled Initialize-Choco -Scope It -Times 1 -Exactly
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 2 -Exactly
      $s.Tools.Choco | Should Be 'C:\fake\choco.exe'
    }
  }
  Context 'Chocolatey nicht herstellbar: nur ein Versuch, ChocoInstallable aus' {
    It 'Chocolatey nicht herstellbar: nur ein Versuch, ChocoInstallable aus' {
      Mock Initialize-Choco { @{ Item = $null; Path = $null } }
      Mock Invoke-InstallJob { New-Result -Result 'Failed' -Message 'Chocolatey ist nicht verfügbar' -ExitCode -1 }
      $tools = @{ Winget = $null; WingetCanDownload = $false; Choco = $null; ChocoInstallable = $true }
      $s = New-TestState -Lines @('Choco.Eins', 'Choco.Zwei') -Tools $tools
      Set-Queued -State $s -Key 'choco.eins' -Chain @('choco') -Kind 'choco-install'
      Set-Queued -State $s -Key 'choco.zwei' -Chain @('choco') -Kind 'choco-install'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      Assert-MockCalled Initialize-Choco -Scope It -Times 1 -Exactly
      $s.Tools.ChocoInstallable | Should Be $false
      $s.Items['choco.eins'].Status | Should Be 'Manuell nötig'   # nicht wiederholbar, Kette zu Ende -> Link statt Fehlgeschlagen
    }
  }
  Context 'Cancel -> keine weiteren Jobs' {
    It 'Cancel -> keine weiteren Jobs' {
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      $s = New-TestState -Lines @('Gut.Eins')
      Set-Queued -State $s -Key 'gut.eins'
      $s.Cancel = $true
      Invoke-InstallWorker -State $s
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 0 -Exactly
    }
  }
  Context 'DryRun -> führt keinen Job aus' {
    It 'DryRun -> führt keinen Job aus' {
      Mock Invoke-InstallJob { New-Result -Result 'Success' -Message 'Erfolgreich' }
      $s = New-TestState -Lines @('Gut.Eins') -Options @{ DryRun = $true }
      Set-Queued -State $s -Key 'gut.eins'
      $s.BatchDone = $true
      Invoke-InstallWorker -State $s
      Assert-MockCalled Invoke-InstallJob -Scope It -Times 0 -Exactly
      $s.Items['gut.eins'].Status | Should Be 'Geplant (DryRun)'
    }
  }
}

# ================================================================== winget 'local' scheitert -> einmal 'winget install'

Describe 'Set-InstallOutcome: scheiterndes winget-local versucht einmal winget install' {
  Mock Test-InstallerBusy { $null }
  Mock Resolve-DirectSource { throw 'Netzwerk darf nicht aufgerufen werden' }

  function New-LocalFailState {
    param([string]$Method = 'winget', [string]$Kind = 'local', [int]$MaxAttempts = 3, [string[]]$Chain = @('winget', 'choco'))
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Options @{ MaxAttempts = $MaxAttempts }
    Set-Queued -State $s -Key 'foo.bar' -Chain $Chain
    $tmp = $null; [void]$s.InstallQueue.TryDequeue([ref]$tmp)
    $s.Items['foo.bar'].Method = $Method
    $job = New-TestJob -Key 'foo.bar' -Command 'exit 0' -Method $Method -Kind $Kind
    $job.AsLimitedUser = $true; $job.PackageId = 'Foo.Bar'; $job.Scope = 'machine'
    return @{ State = $s; Item = $s.Items['foo.bar']; Job = $job }
  }

  It 'Fehler (nicht wiederholbar): genau ein winget-install-Job mit derselben PackageId, Kette bleibt stehen' {
    $t = New-LocalFailState
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5)
    $t.State.InstallQueue.Count | Should Be 1
    $q = $null; [void]$t.State.InstallQueue.TryDequeue([ref]$q)
    $q.Kind | Should Be 'winget-install'
    $q.Method | Should Be 'winget'
    $q.Key | Should Be 'foo.bar'
    $q.PackageId | Should Be 'Foo.Bar'
    $q.AsLimitedUser | Should Be $true
    $q.Scope | Should Be 'machine'
    $t.Item.WingetInstallTried | Should Be $true
    $t.Item.ChainIndex | Should Be 0
    $t.Item.HandedOver | Should Be $true
    $t.Item.Status | Should Be 'Lädt herunter'
    $t.Item.RetryAny | Should Be $false
  }
  It 'wiederholbarer Fehler: ebenfalls winget install, Retry-Flag wird für später gesammelt' {
    $t = New-LocalFailState
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Busy' -Retry $true -Message 'Andere Installation' -ExitCode 1618)
    $t.State.InstallQueue.Count | Should Be 1
    $t.Item.RetryAny | Should Be $true
    $t.Item.Status | Should Be 'Lädt herunter'
  }
  It 'Zeitüberschreitung, Abbruch durch den Benutzer oder volle Platte: kein sofortiges winget install' {
    # Timeout: der Installer hängt; derselbe Installer würde die Warteschlange noch einmal bis zu 20 min blockieren
    $t = New-LocalFailState
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Failed' -Retry $true -Message 'Timeout' -ExitCode -1)
    $t.State.InstallQueue.Count | Should Be 0
    $t.Item.Status | Should Be 'Fehlgeschlagen'
    $t.Item.Retry | Should Be $true
    foreach ($r in @((New-Result -Result 'Cancelled' -Message 'Installation abgebrochen' -ExitCode 1602), (New-Result -Result 'DiskFull' -Message 'Zu wenig Speicherplatz' -ExitCode 112))) {
      $t = New-LocalFailState
      Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result $r
      $t.State.InstallQueue.Count | Should Be 0
      $t.Item.Status | Should Be 'Manuell nötig'
    }
  }
  It 'zweiter Fehlschlag eines winget-local-Jobs im selben Lauf: kein zweiter winget-install-Job' {
    $t = New-LocalFailState
    $t.Item.WingetInstallTried = $true
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5)
    $t.State.InstallQueue.Count | Should Be 0
    $t.Item.Status | Should Be 'Wartend'
    $t.Item.ChainIndex | Should Be 1
  }
  It 'winget-install scheitert ohne Retry -> bestehende Logik: weiter mit der nächsten Methode' {
    $t = New-LocalFailState -Kind 'winget-install'
    $t.Item.WingetInstallTried = $true
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'NotFound' -Message 'Kein passendes Paket gefunden')
    $t.State.InstallQueue.Count | Should Be 0
    $t.Item.Status | Should Be 'Wartend'
    $t.Item.ChainIndex | Should Be 1
  }
  It 'winget-install scheitert wiederholbar -> Fehlgeschlagen (Invoke-Run wiederholt); im letzten Versuch nächste Methode' {
    $t = New-LocalFailState -Kind 'winget-install'
    $t.Item.WingetInstallTried = $true
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Busy' -Retry $true -Message 'Andere Installation' -ExitCode 1618)
    $t.Item.Status | Should Be 'Fehlgeschlagen'
    $t.Item.Retry | Should Be $true
    $t.State.InstallQueue.Count | Should Be 0
    $t2 = New-LocalFailState -Kind 'winget-install' -MaxAttempts 1
    $t2.Item.WingetInstallTried = $true
    Set-InstallOutcome -State $t2.State -Item $t2.Item -Job $t2.Job -Result (New-Result -Result 'Busy' -Retry $true -Message 'Andere Installation' -ExitCode 1618)
    $t2.Item.Status | Should Be 'Wartend'
    $t2.Item.ChainIndex | Should Be 1
  }
  It 'winget-local Erfolg oder bereits installiert -> kein zusätzlicher Job' {
    $t = New-LocalFailState
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Success' -Message 'Erfolgreich')
    $t.State.InstallQueue.Count | Should Be 0
    $t.Item.Status | Should Be 'Erfolgreich'
    $t.Item.WingetInstallTried | Should Not Be $true
    $u = New-LocalFailState
    Set-InstallOutcome -State $u.State -Item $u.Item -Job $u.Job -Result (New-Result -Result 'AlreadyInstalled' -Message 'Bereits installiert')
    $u.State.InstallQueue.Count | Should Be 0
    $u.Item.Status | Should Be 'Bereits installiert'
  }
  It 'andere Methoden (direct local, choco) lösen keinen winget-install aus' {
    foreach ($pair in @(@('direct', 'local'), @('choco', 'choco-install'))) {
      $t = New-LocalFailState -Method $pair[0] -Kind $pair[1] -Chain @('direct', 'choco')
      Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5)
      $t.State.InstallQueue.Count | Should Be 0
      $t.Item.ChainIndex | Should Be 1
    }
  }
  It 'ohne PackageId wird kein winget-install eingereiht' {
    $t = New-LocalFailState
    $t.Job.PackageId = ''
    Set-InstallOutcome -State $t.State -Item $t.Item -Job $t.Job -Result (New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5)
    $t.State.InstallQueue.Count | Should Be 0
    $t.Item.ChainIndex | Should Be 1
  }
  It 'Installations-Worker: local scheitert, winget-install läuft danach und gelingt -> Erfolgreich, zwei Aufrufe' {
    Mock Invoke-InstallJob {
      if ($Job.Kind -eq 'local') { New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5 }
      else { New-Result -Result 'Success' -Message 'Erfolgreich' }
    }
    $s = New-TestState -Lines @('Foo.Bar # Foo')
    Set-Queued -State $s -Key 'foo.bar' -Chain @('winget', 'choco') -Kind 'local'
    $s.BatchDone = $true
    Invoke-InstallWorker -State $s
    $s.Items['foo.bar'].Status | Should Be 'Erfolgreich'
    Assert-MockCalled Invoke-InstallJob -Scope It -Times 2 -Exactly
    Assert-MockCalled Invoke-InstallJob -Scope It -Times 1 -Exactly -ParameterFilter { $Job.Kind -eq 'winget-install' }
  }
  It 'scheitert danach auch winget install, steht der Grund des ersten Installers mit in der Zusammenfassung' {
    Mock Invoke-InstallJob {
      if ($Job.Kind -eq 'local') { New-Result -Result 'Failed' -Retry $true -Message 'Installer meldet Fehler 1603' -ExitCode 1603 }
      else { New-Result -Result 'Failed' -Retry $true -Message 'Installer ist gescheitert' -ExitCode -1978335226 }
    }
    $s = New-TestState -Lines @('Foo.Bar # Foo')
    Set-Queued -State $s -Key 'foo.bar' -Chain @('winget') -Kind 'local'
    $s.BatchDone = $true
    Invoke-InstallWorker -State $s
    $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['foo.bar'].Reason | Should Be 'winget: Installer meldet Fehler 1603; winget: Installer ist gescheitert'
  }
  It 'Installations-Worker: local und winget-install scheitern -> nächste Methode, winget-install nur einmal' {
    Mock Invoke-InstallJob { New-Result -Result 'Failed' -Message 'Exit-Code 5' -ExitCode 5 }
    $s = New-TestState -Lines @('Foo.Bar # Foo')
    Set-Queued -State $s -Key 'foo.bar' -Chain @('winget', 'choco') -Kind 'local'
    $s.BatchDone = $true
    Invoke-InstallWorker -State $s
    $s.Items['foo.bar'].Status | Should Be 'Wartend'
    $s.Items['foo.bar'].ChainIndex | Should Be 1
    Assert-MockCalled Invoke-InstallJob -Scope It -Times 2 -Exactly
  }
  It 'DryRun: führt weder local noch winget-install aus' {
    Mock Invoke-InstallJob { New-Result -Result 'Failed' -Message 'x' -ExitCode 5 }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Options @{ DryRun = $true }
    Set-Queued -State $s -Key 'foo.bar' -Kind 'local'
    $s.BatchDone = $true
    Invoke-InstallWorker -State $s
    Assert-MockCalled Invoke-InstallJob -Scope It -Times 0 -Exactly
    $s.Items['foo.bar'].Status | Should Be 'Geplant (DryRun)'
    $s.InstallQueue.Count | Should Be 0
  }
  It 'Invoke-Run setzt WingetInstallTried pro Versuch zurück' {
    $lib = New-FakeLibDir $script:FakeRetry
    $s = New-TestState -Lines @('Retry.Eins') -Options @{ LibDir = $lib; RetryPauseSec = 0 }
    Mock Get-InstalledInventory { $null }
    $s.Items['retry.eins'].WingetInstallTried = $true
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Retries 1 -Render {}
    $s.Items['retry.eins'].Attempt | Should Be 2
    $s.Items['retry.eins'].WingetInstallTried | Should Be $false
  }
}

# ================================================================== Invoke-Batch (echte Runspaces, Fake-Worker)

Describe 'Invoke-Batch' {
  It 'Exception im Worker -> Fehlgeschlagen mit Exception-Text, die anderen laufen weiter' {
    $lib = New-FakeLibDir $script:FakeThrow
    $s = New-TestState -Lines @('Boom.Eins', 'Gut.Zwei', 'Gut.Drei') -Options @{ LibDir = $lib }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Render {}
    $s.Items['boom.eins'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['boom.eins'].Reason | Should Match 'Kaputt boom\.eins'
    $s.Items['gut.zwei'].Status | Should Be 'Erfolgreich'
    $s.Items['gut.drei'].Status | Should Be 'Erfolgreich'
    $s.Engine | Should BeNullOrEmpty
  }
  It 'Worker ohne Ergebnis -> Fehlgeschlagen statt Hängen' {
    $lib = New-FakeLibDir $script:FakeSilent
    $s = New-TestState -Lines @('Leer.Eins') -Options @{ LibDir = $lib }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Render {}
    $s.Items['leer.eins'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['leer.eins'].Reason | Should Match 'ohne Ergebnis'
  }
  It 'läuft parallel, aber nie mit mehr als MaxParallel Workern' {
    $lib = New-FakeLibDir $script:FakeConcurrency
    $s = New-TestState -Lines @('P.A', 'P.B', 'P.C', 'P.D', 'P.E') -Options @{ LibDir = $lib }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Render {}
    $cur = 0; $max = 0
    foreach ($e in (Get-TraceEvents $s)) {
      if ($e.Kind -eq 'pstart') { $cur++; if ($cur -gt $max) { $max = $cur } }
      elseif ($e.Kind -eq 'pend') { $cur-- }
    }
    $max | Should Be 2
    @(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'pstart' }).Count | Should Be 5
  }
  It 'zählt winget install (lädt selbst) bei der Höchstzahl gleichzeitiger Downloads mit' {
    $s = New-TestState -Lines @('Selbst.A', 'Selbst.B', 'Selbst.C', 'Selbst.D') -Options @{ LibDir = (New-FakeLibDir $script:FakeSlots) }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Render {}
    $cur = 0; $max = 0
    foreach ($e in (Get-TraceEvents $s)) {
      if (@('dstart', 'start') -contains $e.Kind) { $cur++; if ($cur -gt $max) { $max = $cur } }
      elseif (@('dend', 'end') -contains $e.Kind) { $cur-- }
    }
    $max | Should Be 2
    foreach ($k in @($s.Items.Keys)) { $s.Items[$k].Status | Should Be 'Erfolgreich' }
  }
  It 'ein lokaler Installer belegt keinen Download-Platz: das nächste Programm lädt schon während der Installation' {
    $s = New-TestState -Lines @('Lokal.A', 'Lokal.B') -Options @{ LibDir = (New-FakeLibDir $script:FakeSlots) }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Render {}
    $order = @(Get-TraceEvents $s | ForEach-Object { $_.Kind + ':' + $_.Key })
    ([Array]::IndexOf($order, 'dstart:lokal.b') -lt [Array]::IndexOf($order, 'end:lokal.a')) | Should Be $true
    foreach ($k in @($s.Items.Keys)) { $s.Items[$k].Status | Should Be 'Erfolgreich' }
  }
  It 'NotFound ohne Retry im Installations-Worker -> nächste Methode über den Pool' {
    $lib = New-FakeLibDir $script:FakeFallback
    $s = New-TestState -Lines @('Fall.Back') -Options @{ LibDir = $lib }
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Render {}
    $i = $s.Items['fall.back']
    $i.Status | Should Be 'Erfolgreich'
    $i.Method | Should Be 'choco'
    $i.ChainIndex | Should Be 1
    (@(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'pool' } | ForEach-Object { $_.Value }) -join ',') | Should Be 'winget,choco'
    Assert-Serial -State $s -Expected 2
  }
  It 'Installations-Worker fällt aus -> Items Fehlgeschlagen statt Hängen' {
    $lib = New-FakeLibDir $script:FakeDeadInstaller
    $s = New-TestState -Lines @('Tot.Eins', 'Tot.Zwei') -Options @{ LibDir = $lib }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Render {}
    $sw.Elapsed.TotalSeconds | Should BeLessThan 30
    $s.Items['tot.eins'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['tot.eins'].Reason | Should Match 'Installations-Worker kaputt'
    $s.Items['tot.zwei'].Status | Should Be 'Fehlgeschlagen'
  }
  It 'setzt verwaiste Zwischenstände (übergeben, aber kein Job in der Warteschlange) zurück statt zu hängen' {
    $lib = New-FakeLibDir $script:FakeThrow
    $s = New-TestState -Lines @('Gut.Eins', 'Gut.Zwei') -Options @{ LibDir = $lib }
    $s.Items['gut.eins'].Status = 'Lädt herunter'; $s.Items['gut.eins'].HandedOver = $true
    $s.Items['gut.zwei'].Status = 'Wiederholung geplant'; $s.Items['gut.zwei'].HandedOver = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $render = { param($st) if ($sw.Elapsed.TotalSeconds -gt 10) { $st.Cancel = $true } }.GetNewClosure()   # Schutz gegen Hängen
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Render $render
    $s.Cancel | Should Be $false
    $s.Items['gut.eins'].Status | Should Be 'Erfolgreich'
    $s.Items['gut.zwei'].Status | Should Be 'Erfolgreich'
  }
  It 'ruft Render mit dem State auf und kehrt bei leeren Keys sofort zurück' {
    $s = New-TestState
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Batch -State $s -Keys @() -MaxParallel 2 -Render {}
    $sw.Elapsed.TotalSeconds | Should BeLessThan 2
    $lib = New-FakeLibDir $script:FakeThrow
    $s = New-TestState -Lines @('Gut.Eins') -Options @{ LibDir = $lib }
    $seen = New-Object System.Collections.ArrayList
    $render = { param($st) [void]$seen.Add($st) }.GetNewClosure()
    Invoke-Batch -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Render $render
    $seen.Count | Should BeGreaterThan 0
    [object]::ReferenceEquals($seen[0], $s) | Should Be $true
  }
}

# ================================================================== Invoke-Run Wiederholungen

Describe 'Invoke-Run Wiederholungen' {
  Mock Get-InstalledInventory {
    $global:NoteBeimInventar = [string]$State.Note
    $w = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$w.Add('Meanwhile.Vier')
    [pscustomobject]@{ WingetIds = $w; ArpNames = [string[]]@(); AppxNames = [string[]]@(); ChocoIds = (New-Object 'System.Collections.Generic.HashSet[string]') }
  }

  It 'wiederholt nur Fehlgeschlagen mit Retry, bis MaxAttempts; zwischendurch Installiertes -> Bereits installiert' {
    $lib = New-FakeLibDir $script:FakeRetry
    $s = New-TestState -Lines @('Retry.Eins', 'NoRetry.Zwei', 'Always.Drei', 'Meanwhile.Vier') -Options @{ LibDir = $lib; RetryPauseSec = 1 }
    $notes = New-Object System.Collections.ArrayList
    $render = { param($st) if ($st.Note) { [void]$notes.Add([string]$st.Note) } }.GetNewClosure()
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Retries 2 -Render $render
    $s.Items['retry.eins'].Status | Should Be 'Erfolgreich'
    $s.Items['retry.eins'].Attempt | Should Be 2
    $s.Items['noretry.zwei'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['noretry.zwei'].Attempt | Should Be 1
    $s.Items['always.drei'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['always.drei'].Attempt | Should Be 3
    $s.Items['always.drei'].MaxAttempts | Should Be 3
    $s.Items['always.drei'].Reason | Should Be 'immer kaputt'
    $s.Items['meanwhile.vier'].Status | Should Be 'Bereits installiert'
    $s.Items['meanwhile.vier'].Attempt | Should Be 1
    $calls = @(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'worker' })
    @($calls | Where-Object { $_.Key -eq 'always.drei' }).Count | Should Be 3
    @($calls | Where-Object { $_.Key -eq 'retry.eins' }).Count | Should Be 2
    @($calls | Where-Object { $_.Key -eq 'meanwhile.vier' }).Count | Should Be 1
    @($calls | Where-Object { $_.Key -eq 'noretry.zwei' }).Count | Should Be 1
    @($notes | Where-Object { $_ -match 'Wiederholung' }).Count | Should BeGreaterThan 0
    $global:NoteBeimInventar | Should Be 'prüfe, was inzwischen installiert ist'   # dauert mit winget bis zu einer Minute
    Remove-Variable NoteBeimInventar -Scope Global
    $s.Note | Should BeNullOrEmpty
    Assert-MockCalled Get-InstalledInventory -Scope It -Times 2 -Exactly
  }
  It 'winget wiederholbar + choco deterministisch gescheitert -> Item bleibt wiederholbar und wird von Invoke-Run wiederholt' {
    $lib = New-FakeLibDir $script:FakeMixedDownload
    $tools = @{ Winget = 'C:\fake\winget.exe'; WingetCanDownload = $true; Choco = $null; ChocoInstallable = $true }
    $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $tools -Options @{ LibDir = $lib }
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Retries 1 -Render {}
    $i = $s.Items['foo.bar']
    $i.Attempt | Should Be 2
    $i.Status | Should Be 'Erfolgreich'
    (@(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'dl' } | ForEach-Object { $_.Value }) -join ',') | Should Be 'winget:1,choco:1,winget:2'
    Assert-MockCalled Get-InstalledInventory -Scope It -Times 1 -Exactly
  }
  It 'Retries 0 -> keine Wiederholung' {
    $lib = New-FakeLibDir $script:FakeRetry
    $s = New-TestState -Lines @('Always.Drei') -Options @{ LibDir = $lib }
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 1 -Retries 0 -Render {}
    $s.Items['always.drei'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['always.drei'].Attempt | Should Be 1
    $s.Items['always.drei'].MaxAttempts | Should Be 1
    Assert-MockCalled Get-InstalledInventory -Scope It -Times 0 -Exactly
  }
}

# ================================================================== Stop-Engine

Describe 'Remove-EngineItemDir' {
  It 'löscht nur <WorkDir>\<Key>, nie etwas außerhalb' {
    $s = New-TestState
    $inside = New-TestItemFiles -State $s -Key 'foo.bar'
    $outside = Join-Path $TestDrive 'ausserhalb'
    New-Item -ItemType Directory -Path $outside -Force | Out-Null
    Remove-EngineItemDir -State $s -Key '..\..\ausserhalb'
    Remove-EngineItemDir -State $s -Key '..'
    Remove-EngineItemDir -State $s -Key ''
    Test-Path -LiteralPath $outside | Should Be $true
    Test-Path -LiteralPath $s.Options.WorkDir | Should Be $true
    Remove-EngineItemDir -State $s -Key 'foo.bar'
    Test-Path -LiteralPath $inside | Should Be $false
  }
  It 'fasst bei unsicherem WorkDir (hier: TEMP selbst) nichts an' {
    $name = 'engtest_' + [guid]::NewGuid().ToString('N')
    $dir = Join-Path $env:TEMP $name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
      $s = New-TestState -Options @{ WorkDir = $env:TEMP }
      Remove-EngineItemDir -State $s -Key $name
      Test-Path -LiteralPath $dir | Should Be $true
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
  }
  It 'wirft nie, auch wenn WorkDir fehlt' {
    $s = New-TestState
    { Remove-EngineItemDir -State $s -Key 'gibt.es.nicht' } | Should Not Throw
  }
}

Describe 'Remove-OldWorkDirs (Reste eines abgewürgten Laufs)' {
  $root = Join-Path $TestDrive 'ReinstallScript'
  $script:Tasks = @(); $script:TasksRemoved = New-Object System.Collections.ArrayList
  Mock Get-ScheduledTask { $script:Tasks }
  Mock Unregister-ScheduledTask { [void]$script:TasksRemoved.Add([string]$TaskName) }
  function New-Rest {
    foreach ($n in '20261222_101010', ('limited-' + 'a' * 32), ('prereq-' + 'b' * 32), 'Fotos') {
      New-Item -ItemType Directory -Path (Join-Path $root "$n\foo\winget") -Force | Out-Null
      [IO.File]::WriteAllText((Join-Path $root "$n\foo\winget\setup.exe"), 'x')
    }
  }
  Context 'es installiert gerade nichts' {
    Mock Test-InstallerBusy { $null }
    It 'löscht die alten Arbeitsordner und sonst nichts' {
      New-Rest
      Remove-OldWorkDirs -Root $root
      @(Get-ChildItem -LiteralPath $root | ForEach-Object { $_.Name }) -join ',' | Should Be 'Fotos'
    }
    It 'kommt ohne Ordner zurecht' { { Remove-OldWorkDirs -Root (Join-Path $TestDrive 'gibt es nicht') } | Should Not Throw }
    It 'entfernt auch die geplante Aufgabe des alten Laufs' {
      New-Rest
      $script:Tasks = @([pscustomobject]@{ TaskName = 'ReinstallScript-' + 'a' * 32; State = 'Ready' }); $script:TasksRemoved.Clear()
      Remove-OldWorkDirs -Root $root
      $script:TasksRemoved -join ',' | Should Be ('ReinstallScript-' + 'a' * 32)
      Assert-MockCalled Get-ScheduledTask -Scope It -ParameterFilter { "$TaskName" -eq 'ReinstallScript-*' }
    }
    It 'läuft die Aufgabe noch, installiert der alte Lauf noch: alles bleibt' {
      New-Rest
      $script:Tasks = @([pscustomobject]@{ TaskName = 'ReinstallScript-' + 'a' * 32; State = 'Running' }); $script:TasksRemoved.Clear()
      Remove-OldWorkDirs -Root $root
      @(Get-ChildItem -LiteralPath $root).Count | Should Be 4
      $script:TasksRemoved.Count | Should Be 0
      $script:Tasks = @()
    }
  }
  Context 'ein Installer des alten Laufs arbeitet noch' {
    Mock Test-InstallerBusy { 'setup' }
    It 'lässt alles liegen, der Installer kann aus dem Ordner laufen' {
      New-Rest
      Remove-OldWorkDirs -Root $root
      @(Get-ChildItem -LiteralPath $root).Count | Should Be 4
    }
  }
}

Describe 'Stop-EngineLimitedUserTasks (Strg+C während einer Installation als normaler Benutzer)' {
  It 'beendet den Wrapper samt winget und Installer und entfernt die Aufgabe' {
    $id = [guid]::NewGuid().ToString('N'); $marker = 'LimitedStop' + $PID
    $dir = Join-Path $TestDrive ('ReinstallScript\limited-' + $id)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'run.ps1'), "cmd.exe /c waitfor.exe /T 60 $marker")
    $script:Wrapper = Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}\run.ps1"' -f $dir) -WindowStyle Hidden -PassThru
    $script:StopTask = [pscustomobject]@{ TaskName = 'ReinstallScript-' + $id }; $script:Unregistered = @()
    Mock Get-ScheduledTask { $script:StopTask }
    Mock Stop-ScheduledTask { if (-not $script:Wrapper.HasExited) { $script:Wrapper.Kill(); $script:Wrapper.WaitForExit() } }   # wie Windows 11 bei winget: nur der Wrapper
    Mock Unregister-ScheduledTask { $script:Unregistered += $TaskName }
    $find = { @(Get-CimInstance Win32_Process -Filter "Name='waitfor.exe'" | Where-Object { $_.CommandLine -like "*$marker*" }) }
    try {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      while (@(& $find).Count -eq 0 -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 300 }
      @(& $find).Count | Should Be 1
      Stop-EngineLimitedUserTasks
      @(& $find).Count | Should Be 0
      $script:Wrapper.HasExited | Should Be $true
      $script:Unregistered -join ',' | Should Be ('ReinstallScript-' + $id)
    } finally { & $find | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
  }
}

Describe 'Stop-Engine' {
  It 'Abbruch beendet den laufenden Installer-Prozess, markiert das Item und löscht WorkDir' {
    $marker = 'EngineStopTest_' + [guid]::NewGuid().ToString('N')
    $s = New-TestState
    New-Item -ItemType Directory -Path $s.Options.WorkDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $s.Options.WorkDir 'rest.part') -Value 'x'
    Add-TestInstallJob -State $s -Key 'Test.Lang' -Command ('Start-Sleep -Seconds 60; Write-Output {0}' -f $marker)
    $t0 = @{ V = $null }
    $render = {
      param($st)
      if ($st.Items['test.lang'].Status -eq 'Installiert gerade' -and $st.Trace.Count -ge 1) {
        if ($null -eq $t0.V) { $t0.V = [DateTime]::UtcNow }
        elseif (([DateTime]::UtcNow - $t0.V).TotalSeconds -gt 1.5) { $st.Cancel = $true }
      }
    }.GetNewClosure()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Batch -State $s -Keys @('test.lang') -MaxParallel 1 -Render $render
    $sw.Elapsed.TotalSeconds | Should BeLessThan 30
    $s.Cancel | Should Be $true
    Stop-Engine -State $s
    $left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*$marker*" })
    $left.Count | Should Be 0
    Test-Path -LiteralPath $s.Options.WorkDir | Should Be $false
    $s.Items['test.lang'].Status | Should Be 'Fehlgeschlagen'
    $s.Items['test.lang'].Reason | Should Match 'Abgebrochen'
    $s.Engine | Should BeNullOrEmpty
  }
  It 'nach normalem Ende: kein Cancel, WorkDir weg, fertige Items unverändert' {
    $s = New-TestState -Lines @('Fertig.Eins')
    New-Item -ItemType Directory -Path $s.Options.WorkDir -Force | Out-Null
    $s.Items['fertig.eins'].Status = 'Erfolgreich'
    Stop-Engine -State $s
    $s.Cancel | Should Be $false
    Test-Path -LiteralPath $s.Options.WorkDir | Should Be $false
    $s.Items['fertig.eins'].Status | Should Be 'Erfolgreich'
  }
  It 'hält Laufwerks-Wurzel, TEMP, Profil und Windows nie für einen löschbaren WorkDir' {
    # nur die Prüffunktion - es wird hier nichts gelöscht
    Test-EngineWorkDirSafe -Path 'C:\' | Should Be $false
    Test-EngineWorkDirSafe -Path $env:TEMP | Should Be $false
    Test-EngineWorkDirSafe -Path ($env:TEMP + '\') | Should Be $false
    Test-EngineWorkDirSafe -Path $env:USERPROFILE | Should Be $false
    Test-EngineWorkDirSafe -Path $env:windir | Should Be $false
    Test-EngineWorkDirSafe -Path '' | Should Be $false
    Test-EngineWorkDirSafe -Path 'relativ\ordner' | Should Be $false
    Test-EngineWorkDirSafe -Path (Join-Path $env:TEMP 'ReinstallScript\20261220_120000') | Should Be $true
  }
}
