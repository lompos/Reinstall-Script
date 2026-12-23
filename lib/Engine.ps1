# Engine.ps1 - Sync-Zustand, Runspace-Pool (pruefen + laden), Installations-Warteschlange (ein Worker, seriell),
# Batches, Wiederholungen, Abbruch. Wird vom Hauptthread UND von den Runspaces per Dot-Sourcing geladen; die Runspaces
# laden alle lib\*.ps1 aus State.Options.LibDir. Setzt Common.ps1 voraus ($Script:StatusTerminal/StatusActive, Write-Log).
# Windows PowerShell 5.1.
#
# Ablauf: Invoke-Run -> Invoke-Batch (Hauptschleife alle 200 ms: Pool fuellen, Fertige einsammeln, Render, Strg+C)
#   Download-Pool (max. MaxParallel):  Invoke-ProgramWorker  (Pruefe -> Methoden-Kette -> Download -> Job in InstallQueue)
#   ein Installations-Runspace:        Invoke-InstallWorker  (Warteschlange seriell abarbeiten)
#   State.DownloadSlots:               gemeinsame Hoechstzahl der Downloads - "winget install"/"choco install" laden selbst
# Konfliktfreiheit: Downloads laufen parallel im Pool, Installationen - auch "winget install" und "choco install" -
# ausschliesslich im einen Installations-Runspace, zusaetzlich wird vor jedem Installer der Windows-Installer-Mutex
# geprueft (Test-InstallerBusy). So laufen nie zwei Installer gleichzeitig (kein Fehler 1618).

$Script:EngineLibDir = $PSScriptRoot

# Skripte der Runspaces: alle lib\*.ps1 laden, dann den Worker aufrufen
$Script:EnginePoolScript = @'
param($LibDir, $State, $Key)
$ProgressPreference = 'SilentlyContinue'
foreach ($__engineLib in @(Get-ChildItem -LiteralPath $LibDir -Filter '*.ps1' -File | Sort-Object Name)) { . $__engineLib.FullName }
Invoke-ProgramWorker -State $State -Key $Key
'@
$Script:EngineInstallScript = @'
param($LibDir, $State)
$ProgressPreference = 'SilentlyContinue'
foreach ($__engineLib in @(Get-ChildItem -LiteralPath $LibDir -Filter '*.ps1' -File | Sort-Object Name)) { . $__engineLib.FullName }
Invoke-InstallWorker -State $State
'@

# ---------------------------------------------------------------- Zustand

function New-EngineItem {
  <# Item (synchronisierte Hashtable): Felder aus Ui.ps1 (Key, Name, Status, Progress, Method, Attempt, MaxAttempts, Message)
     plus Program, Chain, ChainIndex, Reason, Reboot, Retry (Ergebnis des Versuchs wiederholbar?), ManualUrl, HandedOver
     (Job liegt in der Warteschlange bzw. beim Installations-Worker) und RetryAny (in diesem Versuch war mindestens eine
     Methode wiederholbar gescheitert - ueber die Kette gesammelt, damit ein spaeterer deterministischer Fehler es nicht
     ueberschreibt) sowie WingetInstallTried (nach scheiterndem winget-'local'-Job wurde in diesem Versuch schon ein
     'winget install' eingereiht) und Reasons (Gruende aller in diesem Versuch gescheiterten Methoden). #>
  param([Parameter(Mandatory)]$Program, [int]$MaxAttempts = 3)
  $key = [string]$Program.Key
  $name = [string]$Program.Name
  if (-not $name) { $name = $key }
  return [hashtable]::Synchronized(@{
      Key = $key; Name = $name; Status = 'Wartend'; Progress = 0; Method = ''; Attempt = 1; MaxAttempts = $MaxAttempts; Message = ''
      Program = $Program; Chain = $null; ChainIndex = 0; Reason = ''; Reboot = $false; Retry = $false; ManualUrl = ''; HandedOver = $false
      RetryAny = $false; WingetInstallTried = $false; Reasons = [string[]]@()
    })
}

function New-SyncState {
  <# Synchronisierte Hashtable mit Items (geordnet, Key -> Item), InstallQueue, Cancel, BatchDone, InstallerRunning,
     Tools, Options (fehlende Werte mit Standard), RebootRequired, StartTime, Trace (start/end je Installation), Note
     (Zusatz fuer die Kopfzeile, z. B. Countdown), Engine (laufende Runspaces, fuer Stop-Engine). #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][pscustomobject[]]$Programs,
    [AllowNull()][hashtable]$Tools,
    [AllowNull()][hashtable]$Options
  )
  $opts = [hashtable]::Synchronized(@{})
  if ($null -ne $Options) { foreach ($k in @($Options.Keys)) { $opts[$k] = $Options[$k] } }
  $defaults = [ordered]@{
    DryRun = $false; WorkDir = (Join-Path (Join-Path $env:TEMP 'ReinstallScript') (Get-Date -Format 'yyyyMMdd_HHmmss'))
    LibDir = $Script:EngineLibDir; DownloadTimeoutSec = 1800; InstallTimeoutSec = 1200; MaxAttempts = 3
    RetryPauseSec = 30; BusyWaitMaxSec = 300; BusyWaitStepSec = 10
  }
  foreach ($k in $defaults.Keys) {
    if (-not $opts.ContainsKey($k) -or $null -eq $opts[$k] -or [string]$opts[$k] -eq '') { $opts[$k] = $defaults[$k] }
  }
  $opts['DryRun'] = [bool]$opts['DryRun']

  if ($null -eq $Tools) { $Tools = @{} }
  $items = [ordered]@{}
  foreach ($p in @($Programs)) {
    if ($null -eq $p) { continue }
    $k = [string]$p.Key
    if (-not $k -or $items.Contains($k)) { continue }
    $items[$k] = New-EngineItem -Program $p -MaxAttempts ([int]$opts['MaxAttempts'])
  }
  return [hashtable]::Synchronized(@{
      Items            = $items
      InstallQueue     = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[hashtable]')
      Trace            = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]')
      Cancel           = $false
      BatchDone        = $false
      InstallerRunning = $null
      Tools            = [hashtable]::Synchronized($Tools)
      Options          = $opts
      RebootRequired   = $false
      StartTime        = (Get-Date)
      Note             = ''
      BusyIgnored      = [string[]]@()   # Prozesse, auf die in diesem Batch schon vergeblich gewartet wurde
      DownloadSlots    = $null           # SemaphoreSlim(MaxParallel), setzt Invoke-Batch
      Engine           = $null
      ChocoInitDone    = $false
    })
}

function Get-EngineOption {
  param($State, [string]$Name, $Default)
  try {
    $o = $State.Options
    if ($null -ne $o -and $o.ContainsKey($Name) -and $null -ne $o[$Name] -and [string]$o[$Name] -ne '') { return $o[$Name] }
  } catch { }
  return $Default
}

function Add-EngineTrace {
  param($State, [string]$Kind, [string]$Key)
  try { if ($null -ne $State.Trace) { $State.Trace.Enqueue(('{0}|{1}|{2}' -f $Kind, $Key, [DateTime]::UtcNow.Ticks)) } } catch { }
}

function Get-EngineErrorText {
  param($Exception)
  $e = $Exception
  while ($null -ne $e -and $null -ne $e.InnerException -and
    ($e -is [System.Management.Automation.MethodInvocationException] -or $e -is [System.Reflection.TargetInvocationException])) { $e = $e.InnerException }
  if ($null -eq $e) { return 'Unbekannter Fehler' }
  return [string]$e.Message
}

# ---------------------------------------------------------------- Ergebnisse auf Items schreiben (Status immer zuletzt)

function Get-EngineManualUrl {
  # ManualUrl aus Resolve-DirectSource (Programm-Url oder Direktquellen-Tabelle), sonst $null. Wirft nie.
  param($Program)
  try {
    $src = Resolve-DirectSource -Program $Program
    if ($null -ne $src -and -not [string]::IsNullOrWhiteSpace([string]$src.ManualUrl)) { return [string]$src.ManualUrl }
  } catch { }
  return $null
}

function Get-FallbackManualUrl {
  # Ohne bekannte Quelle: winstall-Seite der winget-ID, sonst Websuche nach dem Namen
  param($Program)
  $id = ([string]$Program.WingetId).Trim()
  if ($id) { return 'https://winstall.app/apps/' + $id }
  $name = ([string]$Program.Name).Trim()
  if (-not $name) { $name = [string]$Program.Key }
  return 'https://www.google.com/search?q=' + [Uri]::EscapeDataString($name) + '+download'
}

function Get-EngineStaticManualUrl {
  <# Link fuer 'Manuell nötig' OHNE Netzwerkzugriff (laeuft auch im Installations-Worker; kein Resolver-Aufruf):
     ManualUrl des Tabellen-Eintrags (Get-DirectSourceEntry), sonst Programm-Url, sonst winstall-Seite der winget-ID,
     sonst Websuche nach dem Namen. Wirft nie. #>
  param($Program)
  try {
    $e = Get-DirectSourceEntry -Program $Program
    if ($null -ne $e -and -not [string]::IsNullOrWhiteSpace([string]$e.ManualUrl)) { return [string]$e.ManualUrl }
  } catch { }
  $u = ([string]$Program.Url).Trim()
  if ($u -match '^https://') { return $u }
  return (Get-FallbackManualUrl -Program $Program)
}

function Remove-EngineItemDir {
  <# Loescht <WorkDir>\<Key> (heruntergeladene Installer des Programms), damit sich bei vielen Programmen nichts im
     Arbeitsordner anhaeuft. Best effort, wirft nie, nur innerhalb von WorkDir. #>
  param($State, [string]$Key)
  try {
    $work = [string]$State.Options.WorkDir
    if (-not (Test-EngineWorkDirSafe -Path $work)) { return }
    $safe = ConvertTo-SafeFileName $Key
    if (-not $safe) { $safe = 'programm' }
    $root = [IO.Path]::GetFullPath($work).TrimEnd('\')
    $dir = [IO.Path]::GetFullPath((Join-Path $root $safe))
    if (-not $dir.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
  } catch { }
}

function Add-EngineReason {
  # Grund einer gescheiterten Methode merken. Rueckgabe: die Gruende aller Methoden dieses Versuchs - sonst stuende am Ende
  # nur der letzte da (bei einer falschen winget-ID z. B. "Chocolatey: kein Paket gefunden").
  param($Item, [string]$Reason)
  $Item.Reasons = [string[]]@(@($Item.Reasons) + $Reason | Where-Object { $_ } | Select-Object -Unique)
  return ($Item.Reasons -join '; ')
}

function Set-EngineItemFailed {
  <# Misserfolg des Versuchs ($Retry = ueber die ganze Kette gesammelt, nicht nur das letzte Ergebnis). Wiederholbar und
     Versuche uebrig -> Fehlgeschlagen (Invoke-Run wiederholt). Sonst ist das der letzte Versuch dieses Programms
     (Attempt = MaxAttempts, oder nicht wiederholbar -> es kommt keiner mehr) -> 'Manuell nötig' mit Link und Grund. #>
  param($State, $Item, [string]$Reason, [bool]$Retry)
  if (-not $Reason) { $Reason = 'Unbekannter Fehler' }
  $Item.Reason = $Reason
  $Item.Retry = $Retry
  $attemptsLeft = ([int]$Item.Attempt -lt [int]$Item.MaxAttempts)
  if (-not ($Retry -and $attemptsLeft)) {
    $url = Get-EngineStaticManualUrl -Program $Item.Program
    $Item.ManualUrl = $url
    $Item.Message = 'Manuell nötig: {0} – Grund: {1}' -f $url, $Reason
    $Item.Status = 'Manuell nötig'
    Write-Log -Level Warn -Message ('{0}: Manuell nötig ({1}) - {2}' -f $Item.Key, $Reason, $url)
    return
  }
  $Item.Message = $Reason
  $Item.Status = 'Fehlgeschlagen'
  Write-Log -Level Warn -Message ('{0}: Fehlgeschlagen (Versuch {1}/{2}, wiederholbar: {3}): {4}' -f $Item.Key, $Item.Attempt, $Item.MaxAttempts, $Retry, $Reason)
}

function Set-EngineItemError {
  # Unerwartete Exception -> wiederholbarer Fehler (im letzten Versuch: Manuell nötig mit Link, wie jeder andere Misserfolg)
  param($Item, [string]$Reason)
  if ($null -eq $Item) { return }
  if (-not $Reason) { $Reason = 'Unbekannter Fehler' }
  $Item.RetryAny = $true
  Set-EngineItemFailed -State $null -Item $Item -Reason $Reason -Retry $true
}

function Set-InstallOutcome {
  <# Ergebnis von Invoke-InstallJob (wie Get-ExitCodeInfo) auf das Item anwenden. NotFound/Failed ohne Retry und es gibt
     eine weitere Methode -> ChainIndex+1, zurueck auf 'Wartend' (naechster Pool-Durchlauf). #>
  param($State, $Item, [hashtable]$Job, $Result)
  if ($null -eq $Result) { $Result = [pscustomobject]@{ Result = 'Failed'; Retry = $true; Reboot = $false; Message = 'Kein Ergebnis vom Installer'; ExitCode = -1 } }
  $kind = [string]$Result.Result
  $msg = [string]$Result.Message
  $method = [string]$Job.Method
  if (-not $method) { $method = [string]$Item.Method }
  if ([bool]$Result.Reboot) { $Item.Reboot = $true; $State.RebootRequired = $true }
  if ($kind -eq 'Success' -or $kind -eq 'AlreadyInstalled') {
    $Item.Progress = 100; $Item.Reason = ''; $Item.Retry = $false
    if ($kind -eq 'Success') {
      $Item.Message = $(if ([bool]$Result.Reboot) { $msg } else { '' })
      $Item.Status = 'Erfolgreich'
    } else {
      $Item.Message = $(if ($msg -and $msg -ne 'Bereits installiert') { $msg } else { '' })
      $Item.Status = 'Bereits installiert'
    }
    Write-Log -Message ('{0}: {1} via {2} ({3})' -f $Item.Key, $Item.Status, $method, $msg)
    return
  }
  $reason = $msg
  if ($method) { $reason = '{0}: {1}' -f $method, $msg }
  $all = Add-EngineReason -Item $Item -Reason $reason
  $chain = [string[]]@()
  if ($null -ne $Item.Chain) { $chain = [string[]]@($Item.Chain) }
  $next = [int]$Item.ChainIndex + 1
  # Wiederholbarkeit ueber die Kette sammeln: ein spaeterer deterministischer Fehler darf sie nicht ueberschreiben
  $Item.RetryAny = ([bool]$Item.RetryAny -or [bool]$Result.Retry)
  # Scheitert der aus dem winget-Manifest gebaute lokale Installer (Kind 'local'), versucht es der Reihe nach einmal
  # 'winget install' fuer dieselbe Paket-ID (eigene Pruefungen/Abhaengigkeiten von winget), bevor die Kette weitergeht oder
  # der Versuch wiederholt wird. Einmal je Item und Versuch (WingetInstallTried, wird mit RetryAny zurueckgesetzt).
  # Nicht nach Zeitueberschreitung (derselbe haengende Installer wuerde die Warteschlange noch einmal so lange blockieren),
  # Abbruch durch den Benutzer oder voller Platte.
  $pointless = ($msg -eq 'Timeout') -or (@('Cancelled', 'DiskFull') -contains $kind)
  if ($method -eq 'winget' -and [string]$Job.Kind -eq 'local' -and -not $pointless -and -not [bool]$Item.WingetInstallTried -and
      -not [string]::IsNullOrWhiteSpace([string]$Job.PackageId) -and -not $State.Cancel) {
    $Item.WingetInstallTried = $true
    $fallback = New-InstallJob -Key ([string]$Item.Key) -Method 'winget' -Kind 'winget-install' -AsLimitedUser ([bool]$Job.AsLimitedUser) -PackageId ([string]$Job.PackageId) -Scope ([string]$Job.Scope)
    $Item.Reason = $reason; $Item.Progress = 100; $Item.HandedOver = $true
    $Item.Message = '{0} - weiter mit winget install' -f $reason
    $Item.Status = 'Lädt herunter'   # bleibt beim Installations-Worker, bis der neue Job durch ist
    Write-Log -Message ('{0}: {1} - weiter mit winget install ({2})' -f $Item.Key, $reason, $fallback.PackageId)
    $State.InstallQueue.Enqueue($fallback)
    return
  }
  $final = ([int]$Item.Attempt -ge [int]$Item.MaxAttempts)
  # weiter mit der naechsten Methode: NotFound/Failed ohne Retry immer; im letzten Versuch auch wiederholbare Fehler
  # (es gibt keine Wiederholung mehr, also soll die Kette noch ausgeschoepft werden)
  $advance = (@('NotFound', 'Failed') -contains $kind) -and -not [bool]$Result.Retry
  if ($final -and [bool]$Result.Retry) { $advance = $true }
  if ($advance -and $next -lt $chain.Count) {
    $Item.Reason = $reason; $Item.ChainIndex = $next; $Item.Progress = 0
    $Item.Message = '{0} - weiter mit {1}' -f $reason, $chain[$next]
    $Item.Status = 'Wartend'
    Write-Log -Message ('{0}: {1} - weiter mit {2}' -f $Item.Key, $reason, $chain[$next])
    return
  }
  Set-EngineItemFailed -State $State -Item $Item -Reason $all -Retry ([bool]$Item.RetryAny)
}

# ---------------------------------------------------------------- Download-Plaetze

function Enter-EngineDownloadSlot {
  # Einen der MaxParallel Download-Plaetze belegen, notfalls darauf warten. $false nur bei Abbruch.
  param($State, $Item)
  if ($null -eq $State.DownloadSlots) { return $true }
  $wait = 0
  while (-not $State.Cancel) {
    if ($State.DownloadSlots.Wait($wait)) { if ($wait) { $Item.Message = '' }; return $true }
    if (-not $wait) { $wait = 200; $Item.Message = 'wartet auf freien Download-Platz' }
  }
  return $false
}

function Exit-EngineDownloadSlot {
  param($State)
  if ($null -ne $State.DownloadSlots) { [void]$State.DownloadSlots.Release() }
}

# ---------------------------------------------------------------- Download-Worker (im Pool)

function Test-WingetPackageListed {
  <# Nur lesende Einzelpruefung vor der Methoden-Kette: 'winget list --id <ID> --exact --source ...' (Timeout 60 s). Die Engine laedt
     mit 'winget download' und startet den Installer selbst - winget's eigene "schon installiert"-Pruefung faellt also
     weg; fehlt das Programm im Inventar (z. B. VALORANT), wuerde sonst der Installer erneut laufen.
     $true nur bei Exit 0 UND der ID in der Ausgabe; Timeout, Fehler, nicht gefunden -> $false. Wirft nie. #>
  param([AllowNull()][AllowEmptyString()][string]$WingetPath, [AllowNull()][AllowEmptyString()][string]$PackageId, [int]$TimeoutSec = 60)
  try {
    if ([string]::IsNullOrWhiteSpace($WingetPath) -or [string]::IsNullOrWhiteSpace($PackageId)) { return $false }
    $id = $PackageId.Trim()
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+\-]*$') { return $false }   # kein Leerraum/Anfuehrungszeichen in der Befehlszeile
    $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments ('list --id {0} --exact {1} --accept-source-agreements --disable-interactivity' -f $id, (Get-WingetSourceArgument -PackageId $id)) -TimeoutSec $TimeoutSec
    if ($null -eq $r -or [bool]$r.TimedOut) { return $false }
    if ($null -eq $r.ExitCode -or [int]$r.ExitCode -ne 0) { return $false }
    return ([string]$r.Output -match ('(?i)(?<![\w.+\-])' + [regex]::Escape($id) + '(?![\w.+\-])'))
  } catch { return $false }
}

function Test-EngineWingetKnows {
  # Fuer den DryRun, nur lesend: Gibt es das Paket (ID oder Name)? $false nur, wenn winget das ausdruecklich verneint.
  param($State, $Program)
  try {
    $winget = [string]$State.Tools.Winget
    $id = ([string]$Program.WingetId).Trim()
    if (-not $id) { return [bool](Resolve-WingetIdByName -Name ([string]$Program.Name) -WingetPath $winget) }
    return ((Get-ExitCodeInfo -ExitCode (Get-WingetPackageInfo -WingetPath $winget -PackageId $id).ExitCode).Result -ne 'NotFound')
  } catch { return $true }
}

function Invoke-ProgramWorker {
  <# Pruefe -> Methoden-Kette (leer -> Manuell nötig mit Link) -> DryRun: 'Geplant (DryRun)' -> sonst je Methode ab
     ChainIndex laden; Erfolg -> Job in die Warteschlange (Status bleibt 'Lädt herunter' mit 100 %, bis der
     Installations-Worker uebernimmt), Misserfolg -> naechste Methode. Wirft nie. #>
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Key)
  $item = $null
  try {
    $item = $State.Items[$Key]
    if ($null -eq $item) { Write-Log -Level Error -Message ('Engine: unbekannter Key {0}' -f $Key); return }
    if ($State.Cancel) { return }
    $prog = $item.Program
    $item.Message = ''; $item.Progress = 0
    $item.Status = 'Prüfe'
    $busy = $null
    try { $busy = Test-InstallerBusy } catch { }
    if ($busy) { Write-Log -Message ('{0}: Hinweis - gerade aktiv: {1} (Installation wartet ggf.)' -f $Key, $busy) }

    if ($null -eq $item.Chain) {
      $raw = Get-MethodChain -Program $prog -Tools $State.Tools
      $item.Chain = [string[]]@($raw | Where-Object { $_ })
    }
    $chain = [string[]]@($item.Chain | Where-Object { $_ })
    if ($chain.Count -eq 0) {
      $url = Get-EngineManualUrl -Program $prog
      if (-not $url) { $url = Get-FallbackManualUrl -Program $prog }
      $item.Reason = 'Keine Installationsmethode verfügbar'; $item.ManualUrl = $url; $item.Message = $url
      $item.Status = 'Manuell nötig'
      Write-Log -Level Warn -Message ('{0}: keine Methode verfügbar - Manuell nötig: {1}' -f $Key, $url)
      return
    }
    $idx = [int]$item.ChainIndex
    if ($idx -lt 0 -or $idx -ge $chain.Count) { $idx = 0; $item.ChainIndex = 0 }

    # Nicht im Inventar, aber winget in der Kette: einzeln nachsehen (nur lesend, auch im DryRun), bevor irgendein
    # Installer laeuft. Nur beim ersten Schritt der Kette (nach einem Methodenwechsel ist die Frage schon beantwortet).
    $wingetId = ([string]$prog.WingetId).Trim()
    if ($idx -eq 0 -and $wingetId -and ($chain -contains 'winget') -and [string]$State.Tools.Winget -and -not $State.Cancel) {
      $listTimeout = [int](Get-EngineOption -State $State -Name 'WingetListTimeoutSec' -Default 60)
      if (Test-WingetPackageListed -WingetPath ([string]$State.Tools.Winget) -PackageId $wingetId -TimeoutSec $listTimeout) {
        $item.Progress = 100; $item.Method = ''; $item.Reason = ''; $item.Retry = $false
        $item.Message = 'erkannt über winget list'
        $item.Status = 'Bereits installiert'
        Write-Log -Message ('{0}: bereits installiert (erkannt über winget list)' -f $Key)
        return
      }
      if ($State.Cancel) { return }
    }

    if ([bool]$State.Options.DryRun) {
      $item.Method = $chain[$idx]
      $item.Message = 'würde via {0} installieren' -f $chain[$idx]
      if ($chain[$idx] -eq 'winget' -and -not (Test-EngineWingetKnows -State $State -Program $prog)) {
        $item.Reason = "winget kennt '{0}' nicht – Schreibweise in der Liste prüfen" -f $(if ($wingetId) { $wingetId } else { $prog.Name })
        $item.Message = $item.Reason
      }
      $item.Status = 'Geplant (DryRun)'
      Write-Log -Message ('{0}: DryRun - {1} (Kette: {2})' -f $Key, $item.Message, ($chain -join ' > '))
      return
    }

    if ($idx -eq 0) { $item.RetryAny = $false; $item.WingetInstallTried = $false; $item.Reasons = [string[]]@() }   # neuer Durchlauf der Kette (neuer Versuch)
    $lastReason = ''; $allReasons = ''; $anyRetry = [bool]$item.RetryAny
    for ($i = $idx; $i -lt $chain.Count; $i++) {
      if ($State.Cancel) { return }
      $m = $chain[$i]
      $item.ChainIndex = $i; $item.Method = $m; $item.Progress = 0
      if (-not (Enter-EngineDownloadSlot -State $State -Item $item)) { return }
      $item.Status = 'Lädt herunter'
      try { $r = Invoke-MethodDownload -Program $prog -Method $m -Tools $State.Tools -WorkDir ([string]$State.Options.WorkDir) -State $State }
      finally { Exit-EngineDownloadSlot -State $State }
      if ($State.Cancel) { return }
      if ($null -ne $r -and $r.Ok -and $null -ne $r.Job) {
        $job = [hashtable]$r.Job
        $job['Key'] = $Key
        if (-not $job['Method']) { $job['Method'] = $m }
        $item.HandedOver = $true
        if ([string]$job['Kind'] -eq 'local') { $item.Progress = 100; $item.Message = 'geladen, wartet auf Installation' }
        else { $item.Progress = 0; $item.Message = 'wartet auf Installation' }   # winget/choco laedt erst beim Installieren
        $State.InstallQueue.Enqueue($job)   # ab hier gehoert das Item dem Installations-Worker
        Write-Log -Message ('{0}: geladen via {1} ({2}) - in der Warteschlange' -f $Key, $m, $job['Kind'])
        return
      }
      $stepRetry = $true; $lastReason = 'Kein Ergebnis'
      if ($null -ne $r) { $stepRetry = [bool]$r.Retry; $lastReason = [string]$r.Reason }
      if (-not $lastReason) { $lastReason = '{0}: unbekannter Fehler' -f $m }
      $allReasons = Add-EngineReason -Item $item -Reason $lastReason
      # Wiederholbarkeit sammeln: ein spaeterer deterministischer Fehler (z. B. choco: kein Paket) darf sie nicht loeschen
      $anyRetry = ($anyRetry -or $stepRetry); $item.RetryAny = $anyRetry
      Remove-EngineItemDir -State $State -Key $Key   # Reste dieser Methode nicht liegen lassen
      if ($i + 1 -lt $chain.Count) { $item.Message = '{0} - weiter mit {1}' -f $lastReason, $chain[$i + 1] }
    }
    Set-EngineItemFailed -State $State -Item $item -Reason $allReasons -Retry $anyRetry
  } catch {
    $msg = Get-EngineErrorText $_.Exception
    Write-Log -Level Error -Message ('{0}: Fehler im Download-Worker: {1}' -f $Key, $msg)
    Remove-EngineItemDir -State $State -Key $Key
    Set-EngineItemError -Item $item -Reason $msg
  }
}

# ---------------------------------------------------------------- Installations-Worker (genau einer)

function Initialize-EngineChoco {
  # Chocolatey einmalig nachholen, wenn ein choco-Job kommt, choco fehlt und installierbar ist
  param($State, $Item)
  $tools = $State.Tools
  if ($null -eq $tools -or $tools.Choco -or -not $tools.ChocoInstallable -or $State.ChocoInitDone) { return }
  $State.ChocoInitDone = $true
  if ($null -ne $Item) { $Item.Message = 'Richte Chocolatey ein …' }
  $r = $null
  try { $r = Initialize-Choco -DryRun:([bool]$State.Options.DryRun) } catch { Write-Log -Level Warn -Message ('Chocolatey einrichten: ' + $_.Exception.Message) }
  if ($null -ne $r -and $r.Path) { $tools.Choco = [string]$r.Path; Write-Log -Message ('Chocolatey bereit: {0}' -f $r.Path) }
  else { $tools.ChocoInstallable = $false; Write-Log -Level Warn -Message 'Chocolatey nicht herstellbar - choco-Jobs scheitern, Kette geht weiter' }
  if ($null -ne $Item) { $Item.Message = '' }
}

function Wait-InstallerIdle {
  <# Laeuft ein anderer Installer: in Schritten von BusyWaitStepSec (10) bis BusyWaitMaxSec (300) warten, dann trotzdem.
     Was die Hoechstwartezeit ueberdauert (z. B. ein Dauerprozess mit "setup" im Namen), wird fuer den Rest des Batches
     ignoriert, sonst wuerde es jedes einzelne Programm so lange aufhalten. Rueckgabe: gewartete Sekunden. #>
  param($State, $Item)
  $max = [double](Get-EngineOption -State $State -Name 'BusyWaitMaxSec' -Default 300)
  $step = [double](Get-EngineOption -State $State -Name 'BusyWaitStepSec' -Default 10)
  if ($step -le 0) { $step = 1 }
  $waited = 0.0
  while (-not $State.Cancel) {
    $busy = $null
    try { $busy = Test-InstallerBusy -Ignore @($State.BusyIgnored) } catch { $busy = $null }
    if (-not $busy) { break }
    if ($waited -ge $max) {
      $State.BusyIgnored = [string[]]@(@($State.BusyIgnored) + $busy | Where-Object { $_ })
      Write-Log -Level Warn -Message ('{0}: {1} nach {2} s noch aktiv - installiere trotzdem und warte darauf nicht mehr' -f $Item.Key, $busy, $waited)
      break
    }
    if ($waited -eq 0) { Write-Log -Message ('{0}: warte auf andere Installation ({1})' -f $Item.Key, $busy) }
    $Item.Message = 'Warte auf andere Installation ({0})' -f $busy
    $until = [DateTime]::UtcNow.AddSeconds($step)
    while (-not $State.Cancel -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
    $waited += $step
  }
  $Item.Message = ''
  return $waited
}

function Test-EngineInstalledMeanwhile {
  # Ist genau dieses Programm inzwischen da (nach einer Wartezeit oder nach einer Fehlermeldung)? Nur lesend, wirft nie.
  param($State, $Item)
  try {
    $id = ([string]$Item.Program.WingetId).Trim()
    if ($id -and [string]$State.Tools.Winget) { return (Test-WingetPackageListed -WingetPath ([string]$State.Tools.Winget) -PackageId $id) }
    return ($null -ne (Test-ProgramInstalled -Program $Item.Program -Inventory (Get-InstalledInventory -WingetPath $null -ChocoPath $null)))
  } catch { return $false }
}

function Invoke-QueuedInstall {
  # Einen Job aus der Warteschlange ausfuehren und das Ergebnis eintragen. Wirft nie.
  param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][hashtable]$Job)
  $key = [string]$Job.Key
  $item = $null
  try { $item = $State.Items[$key] } catch { }
  if ($null -eq $item) { Write-Log -Level Error -Message ('Installations-Worker: unbekannter Key {0}' -f $key); return }
  try {
    $State.InstallerRunning = $key
    if ($Job.Method) { $item.Method = [string]$Job.Method }
    $item.Message = ''
    $item.Status = 'Installiert gerade'
    if ([bool]$State.Options.DryRun) {
      # Sicherheitsnetz: im DryRun wird nie ein Installer gestartet
      $item.Message = 'würde via {0} installieren' -f $item.Method
      $item.Status = 'Geplant (DryRun)'
      return
    }
    if ([string]$Job.Kind -eq 'choco-install') { Initialize-EngineChoco -State $State -Item $item }
    $waited = Wait-InstallerIdle -State $State -Item $item
    if ($State.Cancel) { return }
    if ($waited -gt 0 -and (Test-EngineInstalledMeanwhile -State $State -Item $item)) {
      Remove-EngineItemDir -State $State -Key $key
      $item.Reason = ''; $item.Retry = $false; $item.Message = 'in der Zwischenzeit installiert'
      $item.Status = 'Bereits installiert'
      Write-Log -Message ('{0}: während des Wartens anderweitig installiert' -f $key)
      return
    }
    $timeout = [int](Get-EngineOption -State $State -Name 'InstallTimeoutSec' -Default 1200)
    $res = $null
    $loadsItself = @('winget-install', 'choco-install') -contains [string]$Job.Kind
    if ($loadsItself) {
      if (-not (Enter-EngineDownloadSlot -State $State -Item $item)) { return }
      $item.Message = '{0} lädt und installiert' -f $item.Method; $item.Progress = 0
    }
    Add-EngineTrace -State $State -Kind 'start' -Key $key
    try { $res = Invoke-InstallJob -Job $Job -Tools $State.Tools -TimeoutSec $timeout -State $State }
    finally {
      Add-EngineTrace -State $State -Kind 'end' -Key $key
      if ($loadsItself) { Exit-EngineDownloadSlot -State $State }
      # Installer wird nicht mehr gebraucht - vor dem Ergebnis (danach koennte schon die naechste Methode laden)
      Remove-EngineItemDir -State $State -Key $key
    }
    if ($State.Cancel) { $item.Reason = 'Abgebrochen'; $item.Message = 'Abgebrochen'; $item.Status = 'Fehlgeschlagen'; return }
    # Manche Installer melden einen Fehler, obwohl das Programm danach installiert ist (z. B. Roblox): nicht noch einmal installieren
    $note = ''
    if ($null -ne $res -and [string]$res.Result -eq 'Failed' -and (Test-EngineInstalledMeanwhile -State $State -Item $item)) {
      $note = 'installiert, trotz Meldung: {0}' -f $res.Message
      Write-Log -Message ('{0}: {1}' -f $key, $note)
      $res = [pscustomobject]@{ Result = 'Success'; Retry = $false; Reboot = [bool]$res.Reboot; Message = $note; ExitCode = $res.ExitCode }
    }
    Set-InstallOutcome -State $State -Item $item -Job $Job -Result $res
    if ($note) { $item.Message = $note }
  } catch {
    $msg = Get-EngineErrorText $_.Exception
    Write-Log -Level Error -Message ('{0}: Fehler im Installations-Worker: {1}' -f $key, $msg)
    Remove-EngineItemDir -State $State -Key $key
    Set-EngineItemError -Item $item -Reason $msg
  } finally {
    $State.InstallerRunning = $null
  }
}

function Invoke-InstallWorker {
  <# Der einzige Installations-Worker: Warteschlange seriell abarbeiten. Endet, wenn State.BatchDone gesetzt und die
     Warteschlange leer ist, oder bei Cancel. #>
  param([Parameter(Mandatory)]$State)
  while (-not $State.Cancel) {
    $done = [bool]$State.BatchDone   # vor dem Dequeue lesen: was davor eingereiht wurde, wird noch abgearbeitet
    $job = $null
    if ($State.InstallQueue.TryDequeue([ref]$job)) {
      if ($null -ne $job) { Invoke-QueuedInstall -State $State -Job $job }
      continue
    }
    if ($done) { break }
    Start-Sleep -Milliseconds 100
  }
}

# ---------------------------------------------------------------- Batch (Hauptthread)

function New-EngineSessionState {
  # Execution Policy nur fuer diese Runspaces (Prozess-Ebene), nie dauerhaft
  $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
  try { $iss.ExecutionPolicy = [Microsoft.PowerShell.ExecutionPolicy]::Bypass } catch { }
  return $iss
}

function Invoke-EngineRender {
  param($State, [scriptblock]$Render)
  if ($null -eq $Render) { return }
  try { $null = & $Render $State } catch {
    if (-not $State.RenderErrorLogged) { $State.RenderErrorLogged = $true; Write-Log -Level Warn -Message ('Anzeige: ' + $_.Exception.Message) }
  }
}

function Test-EngineCancelKey {
  # Strg+C bei [Console]::TreatControlCAsInput (nur mit echter Konsole) -> State.Cancel
  param($State)
  try {
    if (-not [Console]::TreatControlCAsInput -or [Console]::IsInputRedirected) { return }
    while ([Console]::KeyAvailable) {
      $k = [Console]::ReadKey($true)
      if (($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) -or [int]$k.KeyChar -eq 3) {
        if (-not $State.Cancel) { Write-Log -Level Warn -Message 'Abbruch mit Strg+C' }
        $State.Cancel = $true
        break
      }
    }
  } catch { }
}

function Test-EngineBatchComplete {
  param($State, [string[]]$Keys)
  foreach ($k in $Keys) { if ($Script:StatusTerminal -notcontains [string]$State.Items[$k].Status) { return $false } }
  return $true
}

function Start-EnginePoolWorker {
  param($State, $Pool, [string]$Key)
  $ps = [powershell]::Create()
  $ps.RunspacePool = $Pool
  [void]$ps.AddScript($Script:EnginePoolScript).AddArgument([string]$State.Options.LibDir).AddArgument($State).AddArgument($Key)
  return @{ PS = $ps; Handle = $ps.BeginInvoke(); Key = $Key }
}

function Receive-EnginePoolWorker {
  # Fertige PowerShell-Instanz einsammeln. Exception oder Worker ohne Ergebnis -> Item Fehlgeschlagen (nie haengen).
  param($State, $Entry)
  $key = [string]$Entry.Key
  $err = $null
  try { [void]$Entry.PS.EndInvoke($Entry.Handle) } catch { $err = Get-EngineErrorText $_.Exception }
  try { foreach ($e in @($Entry.PS.Streams.Error)) { Write-Log -Level Warn -Message ('{0}: {1}' -f $key, $e) } } catch { }
  try { $Entry.PS.Dispose() } catch { }
  if ($err) { Write-Log -Level Error -Message ('{0}: Worker-Exception: {1}' -f $key, $err) }
  if ($State.Cancel) { return }
  $item = $State.Items[$key]
  if ($null -eq $item -or $item.HandedOver -or ($Script:StatusActive -notcontains [string]$item.Status)) { return }
  if (-not $err) { $err = 'Worker ohne Ergebnis beendet' }
  Set-EngineItemError -Item $item -Reason $err
}

function Invoke-Batch {
  <# Verarbeitet Keys: Download-Pool (max. MaxParallel) + ein Installations-Runspace. Blockiert, bis alle Keys einen
     Endstatus haben oder State.Cancel gesetzt ist. Render wird alle 200 ms mit dem State als Argument aufgerufen. #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$State,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Keys,
    [int]$MaxParallel = 5,
    [scriptblock]$Render
  )
  if ($MaxParallel -lt 1) { $MaxParallel = 1 }
  $keyList = @($Keys | Where-Object { $_ -and $State.Items.Contains($_) } | Select-Object -Unique)
  if ($keyList.Count -eq 0) { return }
  $queued = @($State.InstallQueue.ToArray() | ForEach-Object { [string]$_.Key })
  foreach ($k in $keyList) {
    # haengengebliebene Zwischenstaende (z. B. 'Wiederholung geplant') zuruecksetzen; schon eingereihte Jobs bleiben
    $it = $State.Items[$k]
    $st = [string]$it.Status
    if ($st -eq 'Wartend' -or $Script:StatusTerminal -contains $st -or ($it.HandedOver -and $queued -contains $k)) { continue }
    $it.HandedOver = $false
    $it.Status = 'Wartend'
  }
  $State.BatchDone = $false
  $State.BusyIgnored = [string[]]@()
  $State.DownloadSlots = New-Object System.Threading.SemaphoreSlim($MaxParallel, $MaxParallel)
  $running = @{}
  $State.Engine = @{ Pool = $null; InstallPs = $null; InstallRs = $null; InstallHandle = $null; Running = $running }
  $libDir = [string]$State.Options.LibDir
  $normal = $false
  $installDead = $null
  Write-Log -Message ('Batch: {0} Programme, max. {1} parallel' -f $keyList.Count, $MaxParallel)
  try {
    # Download-Pool (wie CreateRunspacePool(1, MaxParallel), aber mit Bypass nur fuer diese Runspaces)
    $pool = [RunspaceFactory]::CreateRunspacePool((New-EngineSessionState))
    [void]$pool.SetMaxRunspaces($MaxParallel)
    [void]$pool.SetMinRunspaces(1)
    $pool.Open()
    $State.Engine.Pool = $pool
    # der eine Installations-Runspace
    $irs = [RunspaceFactory]::CreateRunspace((New-EngineSessionState))
    $irs.Open()
    $State.Engine.InstallRs = $irs
    $ips = [powershell]::Create()
    $ips.Runspace = $irs
    [void]$ips.AddScript($Script:EngineInstallScript).AddArgument($libDir).AddArgument($State)
    $State.Engine.InstallPs = $ips
    $ih = $ips.BeginInvoke()
    $State.Engine.InstallHandle = $ih

    while ($true) {
      foreach ($k in @($running.Keys)) {
        $e = $running[$k]
        if ($e.Handle.IsCompleted) { $running.Remove($k); Receive-EnginePoolWorker -State $State -Entry $e }
      }
      if ($State.Cancel) { break }

      # Installations-Worker ausgefallen: eingereihte und laufende Jobs als Fehlgeschlagen markieren, damit nichts haengt
      if ($null -eq $installDead -and $ih.IsCompleted) {
        $installDead = 'Installations-Worker unerwartet beendet'
        try { [void]$ips.EndInvoke($ih) } catch { $installDead = Get-EngineErrorText $_.Exception }
        Write-Log -Level Error -Message ('Installations-Worker ausgefallen: {0}' -f $installDead)
      }
      if ($null -ne $installDead) {
        $why = 'Installations-Worker ausgefallen: ' + $installDead
        $j = $null
        while ($State.InstallQueue.TryDequeue([ref]$j)) {
          if ($null -ne $j -and $State.Items.Contains([string]$j.Key)) { Set-EngineItemError -Item $State.Items[[string]$j.Key] -Reason $why }
          $j = $null
        }
        foreach ($k in $keyList) { if ([string]$State.Items[$k].Status -eq 'Installiert gerade') { Set-EngineItemError -Item $State.Items[$k] -Reason $why } }
      }

      if (Test-EngineBatchComplete -State $State -Keys $keyList) { break }

      # freie Pool-Plaetze mit den naechsten wartenden Keys fuellen
      foreach ($k in $keyList) {
        if ($running.Count -ge $MaxParallel) { break }
        if ($running.ContainsKey($k)) { continue }
        $it = $State.Items[$k]
        if ([string]$it.Status -ne 'Wartend') { continue }
        $it.HandedOver = $false; $it.Progress = 0
        $it.Status = 'Prüfe'
        try { $running[$k] = Start-EnginePoolWorker -State $State -Pool $pool -Key $k }
        catch { Set-EngineItemError -Item $it -Reason ('Worker nicht startbar: ' + (Get-EngineErrorText $_.Exception)) }
      }

      Invoke-EngineRender -State $State -Render $Render
      Test-EngineCancelKey -State $State
      if ($State.Cancel) { break }
      Start-Sleep -Milliseconds 200
    }
    $normal = -not $State.Cancel
  } finally {
    $State.BatchDone = $true
    $closed = $false
    if ($normal) { $closed = Close-EngineBatch -State $State }
    if (-not $closed) {
      # Abbruch/Exception: alles anhalten. Haengt nur das Aufraeumen nach normalem Ende, ist das kein Abbruch.
      if (-not $normal) { $State.Cancel = $true }
      Stop-EngineWork -State $State
      if (-not $normal) { Set-EngineActiveCancelled -State $State }
    }
    Invoke-EngineRender -State $State -Render $Render
    Write-Log -Message ('Batch beendet{0}' -f $(if ($State.Cancel) { ' (abgebrochen)' } else { '' }))
  }
}

function Close-EngineBatch {
  # Normales Ende: restliche Instanzen einsammeln, Runspaces schliessen. $false, wenn etwas nicht rechtzeitig endet.
  param($State, [int]$TimeoutSec = 30)
  $eng = $State.Engine
  if ($null -eq $eng) { return $true }
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
  $msLeft = { [int][Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds) }
  foreach ($k in @($eng.Running.Keys)) {
    $e = $eng.Running[$k]
    if ($e.Handle.AsyncWaitHandle.WaitOne((& $msLeft))) { $eng.Running.Remove($k); Receive-EnginePoolWorker -State $State -Entry $e }
  }
  $installOk = $true
  if ($null -ne $eng.InstallHandle) {
    $installOk = $eng.InstallHandle.AsyncWaitHandle.WaitOne((& $msLeft))
    if ($installOk) {
      try { [void]$eng.InstallPs.EndInvoke($eng.InstallHandle) } catch { Write-Log -Level Warn -Message ('Installations-Worker: ' + (Get-EngineErrorText $_.Exception)) }
      try { $eng.InstallPs.Dispose() } catch { }
      try { $eng.InstallRs.Dispose() } catch { }
    }
  }
  if (-not $installOk -or $eng.Running.Count -gt 0) {
    Write-Log -Level Warn -Message 'Batch-Ende: Worker reagieren nicht - werden beendet'
    return $false
  }
  if ($null -ne $eng.Pool) { try { $eng.Pool.Close() } catch { }; try { $eng.Pool.Dispose() } catch { } }
  $State.Engine = $null
  return $true
}

# ---------------------------------------------------------------- Wiederholungen

function Wait-RetryPause {
  # Pause vor der Wiederholung mit Countdown in State.Note (fuer die Kopfzeile); Strg+C moeglich
  param($State, [double]$Seconds, [scriptblock]$Render)
  $end = [DateTime]::UtcNow.AddSeconds($Seconds)
  while (-not $State.Cancel) {
    $left = [int][Math]::Ceiling(($end - [DateTime]::UtcNow).TotalSeconds)
    if ($left -le 0) { break }
    $State.Note = 'Wiederholung in {0} s (Strg+C bricht ab)' -f $left
    Invoke-EngineRender -State $State -Render $Render
    Test-EngineCancelKey -State $State
    Start-Sleep -Milliseconds 200
  }
  $State.Note = ''
}

function Invoke-Run {
  <# Invoke-Batch; danach, solange Versuche uebrig (MaxAttempts = 1 + Retries) und es Fehlgeschlagen-Items mit Retry gibt:
     'Wiederholung geplant', Pause (RetryPauseSec, 30) mit Countdown, Inventar neu lesen (inzwischen installiert ->
     'Bereits installiert'), Attempt+1, ChainIndex 0, Invoke-Batch nur mit diesen Keys. #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$State,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Keys,
    [int]$MaxParallel = 5,
    [int]$Retries = 2,
    [scriptblock]$Render
  )
  if ($Retries -lt 0) { $Retries = 0 }
  $maxAttempts = 1 + $Retries
  $State.Options.MaxAttempts = $maxAttempts
  $keyList = @($Keys | Where-Object { $_ -and $State.Items.Contains($_) } | Select-Object -Unique)
  foreach ($k in $keyList) {
    $it = $State.Items[$k]
    $it.MaxAttempts = $maxAttempts
    if ([int]$it.Attempt -lt 1) { $it.Attempt = 1 }
  }
  Invoke-Batch -State $State -Keys $keyList -MaxParallel $MaxParallel -Render $Render

  $pause = [double](Get-EngineOption -State $State -Name 'RetryPauseSec' -Default 30)
  while (-not $State.Cancel) {
    $retry = @($keyList | Where-Object {
        $it = $State.Items[$_]
        [string]$it.Status -eq 'Fehlgeschlagen' -and [bool]$it.Retry -and [int]$it.Attempt -lt [int]$it.MaxAttempts
      })
    if ($retry.Count -eq 0) { break }
    foreach ($k in $retry) { $State.Items[$k].Status = 'Wiederholung geplant' }
    Write-Log -Message ('Wiederholung für {0} Programme: {1}' -f $retry.Count, ($retry -join ', '))
    Wait-RetryPause -State $State -Seconds $pause -Render $Render
    if ($State.Cancel) {
      foreach ($k in $retry) { $it = $State.Items[$k]; if ([string]$it.Status -eq 'Wiederholung geplant') { $it.Status = 'Fehlgeschlagen' } }
      break
    }
    $inv = $null
    $State.Note = 'prüfe, was inzwischen installiert ist'
    try { $inv = Get-InstalledInventory -WingetPath ([string]$State.Tools.Winget) -ChocoPath ([string]$State.Tools.Choco) }
    catch { Write-Log -Level Warn -Message ('Inventar vor der Wiederholung: ' + $_.Exception.Message) }
    $State.Note = ''
    $next = New-Object System.Collections.Generic.List[string]
    foreach ($k in $retry) {
      $it = $State.Items[$k]
      $found = $null
      if ($null -ne $inv) { try { $found = Test-ProgramInstalled -Program $it.Program -Inventory $inv } catch { } }
      if ($found) {
        $it.Progress = 100; $it.Retry = $false; $it.Reason = ''
        $it.Message = 'in der Zwischenzeit installiert ({0})' -f $found
        $it.Status = 'Bereits installiert'
        Write-Log -Message ('{0}: in der Zwischenzeit installiert ({1})' -f $k, $found)
        continue
      }
      $it.Attempt = [int]$it.Attempt + 1
      $it.ChainIndex = 0; $it.Chain = $null; $it.Progress = 0; $it.Message = ''; $it.Retry = $false; $it.RetryAny = $false; $it.WingetInstallTried = $false; $it.HandedOver = $false
      $it.Status = 'Wartend'
      $next.Add($k)
    }
    if ($next.Count -gt 0) { Invoke-Batch -State $State -Keys $next.ToArray() -MaxParallel $MaxParallel -Render $Render }
  }
  $State.Note = ''
}

# ---------------------------------------------------------------- Abbruch und Aufraeumen

function Stop-EngineChildProcesses {
  <# Beendet die Prozesse dieses Laufs: Kindprozesse des eigenen Prozesses (die Runspaces laufen im selben Prozess, also
     sind winget, choco und Installer Kinder davon), die nach State.StartTime entstanden sind, samt ihrem Baum;
     conhost.exe bleibt. Luecken: Enkel, deren Elternprozess schon beendet ist, und Prozesse ausserhalb des Baums
     (geplante Aufgabe -> Stop-EngineLimitedUserTasks, msiexec-Dienst). #>
  param($State)
  try {
    $since = $State.StartTime
    if ($since -isnot [datetime]) { $since = [datetime]::MinValue }
    # Process.Start aus jedem Runspace -> direktes Kind dieses Prozesses; taskkill /T beendet den Rest des Baums
    $targets = @(Get-CimInstance -ClassName Win32_Process -Filter ('ParentProcessId = {0}' -f [int]$PID) -Property ProcessId, Name, CreationDate -ErrorAction Stop |
        Where-Object { [string]$_.Name -ine 'conhost.exe' -and ($null -eq $_.CreationDate -or $_.CreationDate -ge $since) })
    foreach ($t in $targets) {
      Write-Log -Level Warn -Message ('Abbruch: beende {0} (PID {1}) samt Kindprozessen' -f $t.Name, $t.ProcessId)
      try { & taskkill.exe /T /F /PID ([int]$t.ProcessId) 2>&1 | Out-Null } catch { }
    }
  } catch {
    Write-Log -Level Warn -Message ('Abbruch: Prozessliste nicht lesbar: ' + $_.Exception.Message)
  }
}

function Stop-EngineLimitedUserTasks {
  # Installationen als normaler Benutzer laufen als geplante Aufgabe 'ReinstallScript-<guid>' (Invoke-AsLimitedUser)
  try {
    foreach ($t in @(Get-ScheduledTask -TaskName 'ReinstallScript-*' -ErrorAction SilentlyContinue)) {
      Stop-LimitedUserProcess -TaskName $t.TaskName
      try { Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue } catch { }
      try { Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    }
  } catch { }
}

function Stop-EngineWork {
  # Laufende Worker anhalten (mit Zeitlimit), Prozesse dieses Laufs beenden, Runspaces schliessen
  param($State, [int]$TimeoutSec = 5)
  $eng = $State.Engine
  if ($null -eq $eng) { return }
  $wasInstalling = [string]$State.InstallerRunning
  $stops = New-Object System.Collections.ArrayList
  foreach ($e in @($eng.Running.Values)) { try { [void]$stops.Add(@{ PS = $e.PS; Async = $e.PS.BeginStop($null, $null) }) } catch { } }
  if ($null -ne $eng.InstallPs) { try { [void]$stops.Add(@{ PS = $eng.InstallPs; Async = $eng.InstallPs.BeginStop($null, $null) }) } catch { } }
  Stop-EngineChildProcesses -State $State
  if ($wasInstalling) { Stop-EngineLimitedUserTasks }
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
  $allStopped = $true
  foreach ($s in $stops) {
    $ok = $false
    try { $ok = $s.Async.AsyncWaitHandle.WaitOne([int][Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)) } catch { }
    if ($ok) { try { $s.PS.EndStop($s.Async) } catch { }; try { $s.PS.Dispose() } catch { } }
    else { $allStopped = $false }
  }
  $eng.Running.Clear()
  Stop-EngineChildProcesses -State $State   # zweiter Durchgang: kurz vor dem Anhalten noch gestartete Prozesse
  if ($allStopped) {
    if ($null -ne $eng.InstallRs) { try { $eng.InstallRs.Dispose() } catch { } }
    if ($null -ne $eng.Pool) { try { $eng.Pool.Close() } catch { }; try { $eng.Pool.Dispose() } catch { } }
  } else {
    Write-Log -Level Warn -Message 'Abbruch: nicht alle Worker haben rechtzeitig angehalten (blockierender Download?)'
  }
  $State.Engine = $null
  $State.InstallerRunning = $null
}

function Set-EngineActiveCancelled {
  # Nach Abbruch: aktive Items -> Fehlgeschlagen 'Abgebrochen'; geplante Wiederholungen -> zurueck auf Fehlgeschlagen
  param($State)
  foreach ($k in @($State.Items.Keys)) {
    $it = $State.Items[$k]
    $st = [string]$it.Status
    if ($st -eq 'Wiederholung geplant') { $it.Message = [string]$it.Reason; $it.Status = 'Fehlgeschlagen' }
    elseif ($Script:StatusActive -contains $st) { $it.Reason = 'Abgebrochen'; $it.Message = 'Abgebrochen'; $it.Status = 'Fehlgeschlagen' }
  }
}

function Test-EngineWorkDirSafe {
  # Nur absolute Pfade, nie Laufwerks-Wurzel, TEMP, Profil, Windows, Programme o. ae. (auch keine Elternordner davon)
  param([AllowNull()][AllowEmptyString()][string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  try {
    if (-not [IO.Path]::IsPathRooted($Path)) { return $false }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $root = [IO.Path]::GetPathRoot($full)
    if ([string]::IsNullOrEmpty($root) -or $full.Length -le $root.TrimEnd('\').Length) { return $false }
    $protected = @($env:TEMP, $env:TMP, $env:USERPROFILE, $env:windir, $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)},
      $env:ProgramData, $env:APPDATA, $env:LOCALAPPDATA, $env:PUBLIC, $Script:EngineLibDir)
    if ($Script:EngineLibDir) { $protected += (Split-Path -Parent $Script:EngineLibDir) }
    foreach ($p in $protected) {
      if ([string]::IsNullOrWhiteSpace($p)) { continue }
      $pf = [IO.Path]::GetFullPath($p).TrimEnd('\')
      if ($full -ieq $pf -or $pf.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
  } catch { return $false }
}

function Remove-EngineWorkDir {
  param($State, [int]$TimeoutSec = 10)
  $path = [string]$State.Options.WorkDir
  if (-not (Test-EngineWorkDirSafe -Path $path)) {
    if ($path) { Write-Log -Level Warn -Message ('WorkDir {0} wird aus Sicherheitsgründen nicht gelöscht' -f $path) }
    return
  }
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
  while (Test-Path -LiteralPath $path) {
    try { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop } catch { }
    if (-not (Test-Path -LiteralPath $path)) { break }
    if ([DateTime]::UtcNow -ge $deadline) { Write-Log -Level Warn -Message ('WorkDir {0} konnte nicht vollständig gelöscht werden' -f $path); return }
    Start-Sleep -Milliseconds 500
  }
  Write-Log -Message ('WorkDir aufgeräumt: {0}' -f $path)
}

function Remove-OldWorkDirs {
  <# Reste eines abgewuergten Laufs (Fenster geschlossen, Neustart mittendrin) loeschen: Arbeitsordner (geladene Installer sind
     oft mehrere GB gross) und die geplante Aufgabe von Invoke-AsLimitedUser. Nur aufrufen, solange die Einzelinstanz-Sperre
     gehalten wird. Installiert gerade etwas, bleibt alles liegen: Der Installer kann aus so einem Ordner laufen. Wirft nie. #>
  param([string]$Root = (Join-Path $env:TEMP 'ReinstallScript'))
  try {
    $old = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(\d{8}_\d{6}|(limited|prereq)-[0-9a-f]{32})$' })
    if ($old.Count -eq 0 -or (Test-InstallerBusy)) { return }
    $tasks = @(Get-ScheduledTask -TaskName 'ReinstallScript-*' -ErrorAction SilentlyContinue)
    if (@($tasks | Where-Object { [string]$_.State -eq 'Running' }).Count) { return }
    foreach ($t in $tasks) {
      Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
      Write-Log -Message ('Rest eines früheren Laufs gelöscht: geplante Aufgabe {0}' -f $t.TaskName)
    }
    foreach ($d in $old) {
      Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
      Write-Log -Message ('Rest eines früheren Laufs gelöscht: {0}' -f $d.FullName)
    }
  } catch { Write-Log -Level Warn -Message ('Reste früherer Läufe: ' + $_.Exception.Message) }
}

function Stop-Engine {
  <# Pool und Installations-Runspace schliessen, laufende Installer-Prozesse dieses Laufs beenden, aktive Items als
     'Abgebrochen' markieren, WorkDir loeschen. Auch nach normalem Ende aufrufen (dann nur Aufraeumen). Wirft nie. #>
  [CmdletBinding()]
  param([Parameter(Mandatory)]$State)
  try {
    if ($null -ne $State.Engine) {
      $State.Cancel = $true
      Stop-EngineWork -State $State
    } elseif ($State.Cancel) {
      Stop-EngineChildProcesses -State $State
    }
    Set-EngineActiveCancelled -State $State
    $State.Note = ''
    Remove-EngineWorkDir -State $State
  } catch {
    Write-Log -Level Error -Message ('Stop-Engine: ' + $_.Exception.Message)
  }
}
