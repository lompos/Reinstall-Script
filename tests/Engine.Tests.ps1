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
  param($State, [string]$Key, [string[]]$Chain = @('winget', 'choco'), [string]$Kind = 'local')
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
      $s.InstallQueue.Count | Should Be 1
      $j = $null; [void]$s.InstallQueue.TryDequeue([ref]$j)
      $j.Key | Should Be 'foo.bar'
      $j.Method | Should Be 'winget'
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
  Context 'alle Methoden scheitern -> Fehlgeschlagen mit Grund und Retry des letzten Ergebnisses' {
    It 'alle Methoden scheitern -> Fehlgeschlagen mit Grund und Retry des letzten Ergebnisses' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = ('{0} kaputt' -f $Method); Retry = ($Method -eq 'choco') } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $i = $s.Items['foo.bar']
      $i.Status | Should Be 'Fehlgeschlagen'
      $i.Reason | Should Be 'choco kaputt'
      $i.Retry | Should Be $true
      $s.InstallQueue.Count | Should Be 0
    }
  }
  Context 'alle scheitern ohne Retry, ManualUrl vorhanden -> Manuell nötig' {
    It 'alle scheitern ohne Retry, ManualUrl vorhanden -> Manuell nötig' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'nicht gefunden'; Retry = $false } }
      Mock Resolve-DirectSource { @{ Url = $null; Args = ''; ManualUrl = 'https://example.org/selbst' } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
      $s.Items['foo.bar'].Message | Should Be 'https://example.org/selbst'
      $s.Items['foo.bar'].Reason | Should Be 'nicht gefunden'
    }
  }
  Context 'alle scheitern mit Retry, ManualUrl vorhanden: erst wiederholen, im letzten Versuch Manuell nötig' {
    It 'alle scheitern mit Retry, ManualUrl vorhanden: erst wiederholen, im letzten Versuch Manuell nötig' {
      Mock Invoke-MethodDownload { @{ Ok = $false; Job = $null; Reason = 'Netz weg'; Retry = $true } }
      Mock Resolve-DirectSource { @{ Url = $null; Args = ''; ManualUrl = 'https://example.org/selbst' } }
      $s = New-TestState -Lines @('Foo.Bar # Foo') -Tools $wgChoco
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['foo.bar'].Retry | Should Be $true
      $s.Items['foo.bar'].Attempt = 3; $s.Items['foo.bar'].MaxAttempts = 3; $s.Items['foo.bar'].ChainIndex = 0
      Invoke-ProgramWorker -State $s -Key 'foo.bar'
      $s.Items['foo.bar'].Status | Should Be 'Manuell nötig'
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
      $s.Items['ende.aus'].Status | Should Be 'Fehlgeschlagen'
      $s.Items['ende.aus'].Retry | Should Be $false
      $s.InstallerRunning | Should BeNullOrEmpty
      $s.InstallQueue.Count | Should Be 0
      @(Get-TraceEvents $s | Where-Object { $_.Kind -eq 'start' }).Count | Should Be 5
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
      $s.Items['choco.eins'].Status | Should Be 'Fehlgeschlagen'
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
    $s.Note | Should BeNullOrEmpty
    Assert-MockCalled Get-InstalledInventory -Scope It -Times 2 -Exactly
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
