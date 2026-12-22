# Prereq.ps1 - Phase 0: Voraussetzungen pruefen und einrichten (System, Platz, Internet, Zeit/TLS, Neustart, winget, Chocolatey, Laufzeiten).
# Wird per Dot-Sourcing geladen. Windows PowerShell 5.1.
# Abhaengigkeiten (von der aufrufenden Stelle geladen): Common.ps1 (Write-Log, Invoke-ProcessWithTimeout),
#   ProgramList.ps1 (ConvertFrom-ProgramLine), Methods.ps1 (Get-WingetVersion, Test-WingetSupportsDownload, Invoke-FileDownload).
#
# Jede Pruefung liefert ein Prereq-Item (Hashtable, gleiche Form wie Programm-Items):
#   Name, Status, Progress, Method, Attempt, MaxAttempts, Message, Critical
# Status: 'Erfolgreich' = in Ordnung, 'Manuell nötig' = Warnung (Meldung beginnt mit 'Warnung:'),
#         'Fehlgeschlagen' (+ Critical) = Abbruchgrund, 'Geplant (DryRun)' = wuerde etwas aendern.
# Alle Einrichtungs-Funktionen haben -DryRun: dann wird nur geprueft, nichts am System geaendert.

$script:PQ_MinBuild        = 17763   # Windows 10 1809 - frueher laeuft winget nicht
$script:PQ_WindowsAppsDir  = ''      # wird bei Bedarf aus $env:LOCALAPPDATA berechnet
$script:PQ_MinUtcTime      = [DateTime]'2026-12-01'   # frueher kann es nicht sein: darauf wird die Uhr nie gestellt

# Laufzeiten, die in der Liste selbst erkannt werden (Praefix-/Teilmuster auf die winget-ID)
$script:PQ_RuntimePatterns = @(
  '^Microsoft\.VCRedist\.',
  '^Microsoft\.DotNet\.',
  '\.JDK',
  '^Oracle\.JavaRuntimeEnvironment$',
  '^Microsoft\.XNARedist$',
  '^Microsoft\.VSTOR$',
  '^Microsoft\.DirectX'
)
# needs:-Kuerzel -> winget-ID
$script:PQ_NeedsMap = [ordered]@{
  'vcredist' = 'Microsoft.VCRedist.2015+.x64'
  'dotnet8'  = 'Microsoft.DotNet.DesktopRuntime.8'
  'dotnet9'  = 'Microsoft.DotNet.DesktopRuntime.9'
  'java'     = 'EclipseAdoptium.Temurin.21.JRE'
}

# ---------------------------------------------------------------- Item

function New-PrereqItem {
  param(
    [Parameter(Mandatory)][string]$Name,
    [string]$Status = 'Wartend',
    [string]$Message = '',
    [bool]$Critical = $false,
    [int]$Progress = 0
  )
  return @{
    Name        = $Name
    Status      = $Status
    Progress    = $Progress
    Method      = ''
    Attempt     = 1
    MaxAttempts = 1
    Message     = $Message
    Critical    = $Critical
  }
}

# ---------------------------------------------------------------- Kleine Systemhelfer (einzeln mockbar)

function Get-OsBuild { return [int][Environment]::OSVersion.Version.Build }

function Get-SystemArchitecture {
  <# 'x64' | 'ARM64' | 'x86' (sonst der Rohwert). PROCESSOR_ARCHITEW6432 hat Vorrang (32-Bit-Prozess auf 64-Bit-Windows). #>
  $raw = $env:PROCESSOR_ARCHITEW6432
  if ([string]::IsNullOrEmpty($raw)) { $raw = $env:PROCESSOR_ARCHITECTURE }
  switch -Regex ([string]$raw) {
    '^(AMD64|x64)$' { return 'x64' }
    '^ARM64$'       { return 'ARM64' }
    '^x86$'         { return 'x86' }
    default         { return [string]$raw }
  }
}

function Test-IsAdmin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Get-WindowsAppsDir { return (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps') }

function Add-WindowsAppsToPath {
  <# Ergaenzt PATH (nur dieser Prozess) um den WindowsApps-Ordner. #>
  $dir = Get-WindowsAppsDir
  $parts = @($env:PATH -split ';' | Where-Object { $_ -ne '' })
  if (-not ($parts | Where-Object { $_.TrimEnd('\') -ieq $dir.TrimEnd('\') })) { $env:PATH = $env:PATH.TrimEnd(';') + ';' + $dir }
}

function Invoke-PowerShellScript {
  <# Fuehrt Skripttext in einem eigenen powershell.exe aus (mit Timeout, ohne Profil). Rueckgabe wie Invoke-ProcessWithTimeout. #>
  param([Parameter(Mandatory)][string]$Script, [int]$TimeoutSec = 300)
  $prefix = '$ErrorActionPreference = ''Stop''; $ProgressPreference = ''SilentlyContinue''; [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12' + [Environment]::NewLine
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($prefix + $Script))
  $exe = Join-Path $PSHOME 'powershell.exe'
  return Invoke-ProcessWithTimeout -FilePath $exe -Arguments ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $enc) -TimeoutSec $TimeoutSec
}

# ---------------------------------------------------------------- HTTP (mit hartem Timeout)

function Invoke-HttpProbe {
  <# GET auf eine URL mit hartem Gesamt-Timeout (auch fuer DNS/Verbindungsaufbau). Der Body wird nie gelesen.
     Jede HTTP-Antwort (auch 4xx/5xx) zaehlt als erreichbar. Ebenso TLS-Vertrauensfehler (TrustFailure/SecureChannelFailure):
     der Server ist erreichbar, typisches Symptom einer falschen Uhr - Ok=$true, StatusCode 0, Error gesetzt, TlsError=$true.
     -NoRedirect: Weiterleitungen nicht folgen (die 3xx-Antwort selbst liefert den Date-Header).
     Rueckgabe: @{ Ok; StatusCode; Date; Error; TlsError } #>
  param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 10, [switch]$NoRedirect)
  $req = $null; $resp = $null
  try {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $req.UserAgent = 'ReinstallScript'
    $req.KeepAlive = $false
    $req.AllowAutoRedirect = (-not $NoRedirect)
    $task = $req.GetResponseAsync()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $task.Wait(200)) {
      $err = ''
      if (Invoke-MainTick) { $err = 'Abgebrochen' } elseif ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) { $err = 'Timeout' }
      if ($err) {
        try { $req.Abort() } catch { }
        return @{ Ok = $false; StatusCode = 0; Date = $null; Error = $err; TlsError = $false }
      }
    }
    $resp = $task.Result
    return @{ Ok = $true; StatusCode = [int]$resp.StatusCode; Date = $resp.Headers['Date']; Error = ''; TlsError = $false }
  } catch {
    # Task.Wait wirft MethodInvocationException -> AggregateException -> WebException: Kette bis zur WebException ablaufen
    $ex = $_.Exception
    $web = $null
    $last = $ex
    while ($ex) {
      $last = $ex
      if ($ex -is [System.Net.WebException]) { $web = $ex; break }
      $ex = $ex.InnerException
    }
    if ($web -and $web.Response) {
      $r = $web.Response
      try { return @{ Ok = $true; StatusCode = [int]$r.StatusCode; Date = $r.Headers['Date']; Error = ''; TlsError = $false } } finally { try { $r.Close() } catch { } }
    }
    $msg = if ($web) { $web.Message } else { $last.Message }
    if ($web -and ($web.Status -eq [System.Net.WebExceptionStatus]::TrustFailure -or $web.Status -eq [System.Net.WebExceptionStatus]::SecureChannelFailure)) {
      return @{ Ok = $true; StatusCode = 0; Date = $null; Error = ('TLS-Zertifikat nicht vertrauenswürdig (Uhrzeit prüfen): ' + $msg); TlsError = $true }
    }
    return @{ Ok = $false; StatusCode = 0; Date = $null; Error = $msg; TlsError = $false }
  } finally {
    if ($resp) { try { $resp.Close() } catch { } }
  }
}

function Get-RemoteUtcTime {
  <# Liest den HTTP-Date-Header von https://www.microsoft.com. Scheitert das (z.B. TLS-Vertrauensfehler bei falscher Uhr),
     Fallback auf http://www.microsoft.com ohne Weiterleitung (der Date-Header der 301-Antwort genuegt; nichts aus der
     Antwort wird ausgewertet oder ausgefuehrt). Rueckgabe UTC-[DateTime] oder $null. #>
  param([int]$TimeoutSec = 10)
  $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
  $probes = @(
    @{ Url = 'https://www.microsoft.com'; NoRedirect = $false },
    @{ Url = 'http://www.microsoft.com'; NoRedirect = $true }
  )
  foreach ($p in $probes) {
    $r = $null
    try {
      if ($p.NoRedirect) { $r = Invoke-HttpProbe -Url $p.Url -TimeoutSec $TimeoutSec -NoRedirect } else { $r = Invoke-HttpProbe -Url $p.Url -TimeoutSec $TimeoutSec }
    } catch { $r = $null }
    if (-not $r -or -not $r.Ok -or [string]::IsNullOrWhiteSpace([string]$r.Date)) { continue }
    $dt = [DateTime]::MinValue
    if ([DateTime]::TryParse([string]$r.Date, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dt)) { return $dt }
  }
  return $null
}

# ---------------------------------------------------------------- System, Platz, Internet

function Test-SystemRequirements {
  <# Build >= 17763 (sonst nur Warnung: winget laeuft nicht -> nur Choco/Direkt), Architektur (x86 = Warnung), Administrator (kritisch). #>
  $build = Get-OsBuild
  $arch = Get-SystemArchitecture
  $admin = Test-IsAdmin
  $info = 'Windows-Build {0}, {1}' -f $build, $arch
  $warn = @()
  if ($build -lt $script:PQ_MinBuild) { $warn += ('Build unter {0} (Windows 10 1809): winget läuft nicht – nur Choco/Direkt' -f $script:PQ_MinBuild) }
  if ($arch -eq 'x86') { $warn += 'x86-System (32 Bit): manche Programme stehen nicht zur Verfügung' }
  elseif ($arch -ne 'x64' -and $arch -ne 'ARM64') { $warn += ('unbekannte Architektur "{0}"' -f $arch) }

  if (-not $admin) {
    $item = New-PrereqItem -Name 'System' -Status 'Fehlgeschlagen' -Critical $true -Progress 100 -Message ($info + ' – keine Administratorrechte (als Administrator starten)')
    Write-Log -Message ('Prereq System: {0}' -f $item.Message) -Level Error
    return $item
  }
  if ($warn.Count -gt 0) {
    $item = New-PrereqItem -Name 'System' -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: ' + ($warn -join '; ') + ' (' + $info + ')')
    Write-Log -Message ('Prereq System: {0}' -f $item.Message) -Level Warn
    return $item
  }
  $item = New-PrereqItem -Name 'System' -Status 'Erfolgreich' -Progress 100 -Message ($info + ', Administrator')
  Write-Log -Message ('Prereq System: {0}' -f $item.Message)
  return $item
}

function Test-FreeSpace {
  param([double]$MinGB = 10, [double]$CriticalGB = 3)
  $letter = ([string]$env:SystemDrive).TrimEnd(':', '\')
  if ([string]::IsNullOrEmpty($letter)) { $letter = 'C' }
  $free = $null
  try { $free = (Get-PSDrive -Name $letter -ErrorAction Stop).Free } catch { }
  if ($null -eq $free) {
    $item = New-PrereqItem -Name 'Speicherplatz' -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: freier Platz auf {0}: nicht ermittelbar' -f $letter)
    Write-Log -Message ('Prereq Speicherplatz: {0}' -f $item.Message) -Level Warn
    return $item
  }
  $gb = [math]::Round([double]$free / 1GB, 1)
  if ($gb -lt $CriticalGB) {
    $item = New-PrereqItem -Name 'Speicherplatz' -Status 'Fehlgeschlagen' -Critical $true -Progress 100 -Message ('Nur {0} GB frei auf {1}: (mindestens {2} GB nötig) – Platz schaffen und erneut starten' -f $gb, $letter, $CriticalGB)
    Write-Log -Message ('Prereq Speicherplatz: {0}' -f $item.Message) -Level Error
  } elseif ($gb -lt $MinGB) {
    $item = New-PrereqItem -Name 'Speicherplatz' -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: nur {0} GB frei auf {1}: (empfohlen: {2} GB)' -f $gb, $letter, $MinGB)
    Write-Log -Message ('Prereq Speicherplatz: {0}' -f $item.Message) -Level Warn
  } else {
    $item = New-PrereqItem -Name 'Speicherplatz' -Status 'Erfolgreich' -Progress 100 -Message ('{0} GB frei auf {1}:' -f $gb, $letter)
    Write-Log -Message ('Prereq Speicherplatz: {0}' -f $item.Message)
  }
  return $item
}

function Test-InternetConnection {
  <# Ohne Internet bricht der ganze Lauf ab, deshalb mehrere Durchgaenge mit Pause: Kurz nach dem Anmelden ist das WLAN oft
     noch nicht verbunden. #>
  param([int]$TimeoutSec = 10, [int]$Rounds = 3, [int]$PauseSec = 5)
  $urls = @('https://www.google.com/generate_204', 'https://www.microsoft.com')
  for ($round = 1; $round -le $Rounds; $round++) {
    if ($round -gt 1) { [void](Wait-MainTick -Seconds $PauseSec) }
    foreach ($u in $urls) {
      $r = Invoke-HttpProbe -Url $u -TimeoutSec $TimeoutSec
      if ($r -and $r.Error -eq 'Abgebrochen') { return (New-PrereqItem -Name 'Internet' -Status 'Fehlgeschlagen' -Progress 100 -Message 'Abgebrochen') }
      if ($r -and $r.Ok) {
        $msg = 'Verbindung ok'
        if ($r.TlsError) { $msg = 'Server erreichbar, aber TLS-Zertifikat nicht vertrauenswürdig (Uhrzeit wird geprüft)' }
        $item = New-PrereqItem -Name 'Internet' -Status 'Erfolgreich' -Progress 100 -Message $msg
        Write-Log -Message ('Prereq Internet: {0} ({1}) {2}' -f $msg, $u, $r.Error)
        return $item
      }
      Write-Log -Message ('Prereq Internet: {0} nicht erreichbar ({1})' -f $u, $(if ($r) { $r.Error } else { '?' })) -Level Warn
    }
  }
  $item = New-PrereqItem -Name 'Internet' -Status 'Fehlgeschlagen' -Critical $true -Progress 100 -Message 'Keine Internetverbindung – Netzwerkkabel/WLAN prüfen, dann erneut starten'
  Write-Log -Message 'Prereq Internet: keine Verbindung' -Level Error
  return $item
}

# ---------------------------------------------------------------- TLS und Zeit

function Enable-Tls12 {
  <# Immer (auch im DryRun): betrifft nur diesen Prozess. #>
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  } catch {
    Write-Log -Message ('TLS 1.2 konnte nicht aktiviert werden: {0}' -f $_.Exception.Message) -Level Warn
  }
}

function Set-SystemUtcTime {
  # Stellt die Windows-Uhr (braucht Administratorrechte). Eigene Funktion, damit Tests sie ersetzen koennen.
  param([Parameter(Mandatory)][DateTime]$UtcTime)
  Set-Date -Date $UtcTime.ToLocalTime() -ErrorAction Stop | Out-Null
}

function Sync-SystemTime {
  <# Vergleicht die lokale UTC-Zeit mit dem HTTP-Date-Header von www.microsoft.com. Abweichung > 5 min: w32time starten,
     w32tm konfigurieren + resync, danach erneut vergleichen. Bewirkt der Zeitdienst nichts (NTP gesperrt oder mehr als seine
     Hoechstkorrektur von 15 h), wird die Uhr nach dem Webserver gestellt. Im DryRun nur melden. #>
  param([switch]$DryRun, [int]$ToleranceMin = 5, [int]$TimeoutSec = 10)
  $name = 'Systemzeit'
  $remote = Get-RemoteUtcTime -TimeoutSec $TimeoutSec
  if ($null -eq $remote) {
    $item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: Systemzeit konnte nicht geprüft werden (kein Zeit-Header)'
    Write-Log -Message ('Prereq {0}: {1}' -f $name, $item.Message) -Level Warn
    return $item
  }
  $diff = [math]::Abs(($remote - [DateTime]::UtcNow).TotalMinutes)
  if ($diff -le $ToleranceMin) {
    $item = New-PrereqItem -Name $name -Status 'Erfolgreich' -Progress 100 -Message ('Zeit stimmt (Abweichung {0:N0} s)' -f ($diff * 60))
    Write-Log -Message ('Prereq {0}: {1}' -f $name, $item.Message)
    return $item
  }
  if ($DryRun) {
    $item = New-PrereqItem -Name $name -Status 'Geplant (DryRun)' -Progress 100 -Message ('Abweichung {0:N0} min – würde die Zeit synchronisieren (w32tm)' -f $diff)
    Write-Log -Message ('Prereq {0}: {1}' -f $name, $item.Message)
    return $item
  }

  Write-Log -Message ('Prereq {0}: Abweichung {1:N1} min, synchronisiere' -f $name, $diff) -Level Warn
  try { Start-Service -Name 'w32time' -ErrorAction Stop } catch { Write-Log -Message ('w32time-Start: {0}' -f $_.Exception.Message) -Level Warn }
  $w32tm = Join-Path $env:windir 'System32\w32tm.exe'
  $r1 = Invoke-ProcessWithTimeout -FilePath $w32tm -Arguments '/config /manualpeerlist:time.windows.com,0x9 /syncfromflags:manual /update' -TimeoutSec 30
  Write-Log -Message ('w32tm /config: Exit {0} {1}' -f $r1.ExitCode, (Format-ToolOutput $r1.Output))
  $r2 = Invoke-ProcessWithTimeout -FilePath $w32tm -Arguments '/resync /force' -TimeoutSec 60
  Write-Log -Message ('w32tm /resync: Exit {0} {1}' -f $r2.ExitCode, (Format-ToolOutput $r2.Output))

  $remote2 = Get-RemoteUtcTime -TimeoutSec $TimeoutSec
  if ($null -ne $remote2) {
    $diff2 = [math]::Abs(($remote2 - [DateTime]::UtcNow).TotalMinutes)
    if ($diff2 -gt $ToleranceMin -and $remote2 -ge $script:PQ_MinUtcTime) {
      try {
        Set-SystemUtcTime -UtcTime $remote2
        Write-Log -Message ('Prereq {0}: Zeitdienst ohne Wirkung, Uhr gestellt auf {1:yyyy-MM-dd HH:mm:ss} UTC' -f $name, $remote2)
        $remote3 = Get-RemoteUtcTime -TimeoutSec $TimeoutSec
        if ($null -ne $remote3) { $diff2 = [math]::Abs(($remote3 - [DateTime]::UtcNow).TotalMinutes) }
      } catch { Write-Log -Message ('Prereq {0}: Uhr nicht gestellt: {1}' -f $name, $_.Exception.Message) -Level Warn }
    }
    if ($diff2 -le $ToleranceMin) {
      $item = New-PrereqItem -Name $name -Status 'Erfolgreich' -Progress 100 -Message ('Zeit synchronisiert (Abweichung war {0:N0} min)' -f $diff)
      Write-Log -Message ('Prereq {0}: {1}' -f $name, $item.Message)
      return $item
    }
    $diff = $diff2
  }
  $item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: Systemzeit weicht weiter um {0:N0} min ab – Zertifikatsfehler möglich, Uhr manuell stellen' -f $diff)
  Write-Log -Message ('Prereq {0}: {1}' -f $name, $item.Message) -Level Warn
  return $item
}

# ---------------------------------------------------------------- Neustart

function Get-PendingRebootReasons {
  <# Gruende fuer einen ausstehenden Neustart (leer = keiner). #>
  $reasons = @()
  $cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
  $wu  = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
  if (Test-Path $cbs) { $reasons += 'Component Based Servicing\RebootPending' }
  if (Test-Path $wu)  { $reasons += 'WindowsUpdate\Auto Update\RebootRequired' }

  $sm = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
  if ($sm -and $sm.PendingFileRenameOperations) {
    $entries = @($sm.PendingFileRenameOperations | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
    if ($entries.Count -gt 0) { $reasons += 'PendingFileRenameOperations' }
  }

  $active  = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
  $pending = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
  if ($active -and $pending -and $active.ComputerName -and $pending.ComputerName -and ([string]$active.ComputerName -ine [string]$pending.ComputerName)) {
    $reasons += 'ComputerName (aktiv und ausstehend verschieden)'
  }
  return [string[]]$reasons
}

function Test-PendingReboot {
  $reasons = @(Get-PendingRebootReasons)
  if ($reasons.Count -eq 0) {
    $item = New-PrereqItem -Name 'Neustart' -Status 'Erfolgreich' -Progress 100 -Message 'Kein Neustart ausstehend'
    Write-Log -Message 'Prereq Neustart: keiner ausstehend'
    return $item
  }
  $item = New-PrereqItem -Name 'Neustart' -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: Neustart ausstehend ({0}) – Installationen laufen weiter; bei Fehlern erst neu starten' -f ($reasons -join ', '))
  Write-Log -Message ('Prereq Neustart: {0}' -f $item.Message) -Level Warn
  return $item
}

# ---------------------------------------------------------------- winget

function Find-WorkingWinget {
  <# Sucht winget (Get-Command, WindowsApps-Alias, App-Installer-Pakete aller Benutzer inkl. nur bereitgestellter).
     Funktionsfaehig = --version liefert eine Version. Wirft nie: ein unerwarteter Fehler bei einem Kandidaten
     ueberspringt nur diesen. Rueckgabe: @{ Path; Version } oder $null. #>
  $candidates = @()
  try {
    $cmd = Get-Command -Name 'winget' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
      $src = $cmd.Source
      if ([string]::IsNullOrEmpty($src)) { $src = $cmd.Path }
      if ($src) { $candidates += [string]$src }
    }
  } catch { Write-Log -Message ('winget-Suche (Get-Command): {0}' -f $_.Exception.Message) -Level Warn }
  try {
    $alias = Join-Path (Get-WindowsAppsDir) 'winget.exe'
    if (Test-Path -LiteralPath $alias) { $candidates += $alias }
  } catch { Write-Log -Message ('winget-Suche (Alias): {0}' -f $_.Exception.Message) -Level Warn }
  try {
    $pkgs = @()
    try { $pkgs = @(Get-AppxPackage -AllUsers -Name 'Microsoft.DesktopAppInstaller' -ErrorAction Stop) }
    catch { $pkgs = @(Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue) }
    foreach ($pkg in @($pkgs | Where-Object { $_ -and $_.InstallLocation } | Sort-Object -Property Version -Descending)) {
      $p = Join-Path $pkg.InstallLocation 'winget.exe'
      if (Test-Path -LiteralPath $p) { $candidates += $p }
    }
  } catch { Write-Log -Message ('winget-Suche (Appx): {0}' -f $_.Exception.Message) -Level Warn }
  foreach ($c in @($candidates | Select-Object -Unique)) {
    try {
      $v = Get-WingetVersion -WingetPath $c
      if ($v) { return @{ Path = $c; Version = $v } }
    } catch { Write-Log -Message ('winget-Kandidat {0}: {1}' -f $c, $_.Exception.Message) -Level Warn }
  }
  return $null
}

function Register-WingetPackage {
  <# Weg 0: Auf frischem Windows liegt der App Installer (winget) meist schon auf dem PC, ist fuer den gerade erst
     angemeldeten Benutzer aber noch nicht registriert (das macht sonst der Store nebenbei, oft Minuten spaeter).
     Offizieller Microsoft-Befehl dafuer, laedt nichts. Rueckgabe: [bool] (Exit 0). #>
  Write-Log -Message 'winget: Weg 0 - vorhandenen App Installer für diesen Benutzer registrieren'
  $r = Invoke-PowerShellScript -Script 'Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -TimeoutSec 180
  Write-Log -Message ('winget Weg 0: Exit {0}, Timeout {1}: {2}' -f $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output))
  return ((-not $r.TimedOut) -and $r.ExitCode -eq 0)
}

function Install-WingetViaModule {
  <# Weg 1: NuGet-Provider + Modul Microsoft.WinGet.Client + Repair-WinGetPackageManager -AllUsers -Latest. Rueckgabe: [bool] (Exit 0). #>
  $script = @'
if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' })) {
  Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers | Out-Null
}
if (-not (Get-Module -ListAvailable -Name Microsoft.WinGet.Client)) {
  Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -Force -AllowClobber | Out-Null
}
Import-Module Microsoft.WinGet.Client -Force
Repair-WinGetPackageManager -AllUsers -Latest
'@
  Write-Log -Message 'winget: Weg 1 - Modul Microsoft.WinGet.Client + Repair-WinGetPackageManager'
  $r = Invoke-PowerShellScript -Script $script -TimeoutSec 900
  Write-Log -Message ('winget Weg 1: Exit {0}, Timeout {1}: {2}' -f $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output))
  return ((-not $r.TimedOut) -and $r.ExitCode -eq 0)
}

function Get-WingetLicenseUrl {
  <# Adresse der Lizenzdatei (*_License1.xml) der neuesten winget-Veroeffentlichung; ihr Name wechselt mit jeder Version.
     $null, wenn nicht ermittelbar. #>
  try {
    $rel = (Get-WebText -Url 'https://api.github.com/repos/microsoft/winget-cli/releases/latest' -TimeoutSec 30) | ConvertFrom-Json
    $asset = @($rel.assets | Where-Object { $_.name -like '*License1.xml' }) | Select-Object -First 1
    if ($asset -and [string]$asset.browser_download_url -match '^https://github\.com/microsoft/winget-cli/') { return [string]$asset.browser_download_url }
  } catch { Write-Log -Message ('winget-Lizenzdatei nicht ermittelbar: {0}' -f $_.Exception.Message) -Level Warn }
  return $null
}

function Install-WingetViaAppx {
  <# Weg 2: App Installer und alle Abhaengigkeiten aus derselben winget-Veroeffentlichung laden (die Abhaengigkeiten
     wechseln mit der Version, deshalb keine festen Einzeladressen) und zusammen einspielen: fuer den Benutzer
     (Add-AppxPackage) und fuer alle Benutzer samt Lizenz (Add-AppxProvisionedPackage). Rueckgabe: [bool] #>
  $arch = (Get-SystemArchitecture).ToLowerInvariant()
  if ($arch -ne 'x64' -and $arch -ne 'arm64' -and $arch -ne 'x86') {
    Write-Log -Message ('winget Weg 2: Architektur {0} nicht unterstützt' -f $arch) -Level Warn
    return $false
  }
  $base = 'https://github.com/microsoft/winget-cli/releases/latest/download/'
  $dir = Join-Path (Join-Path $env:TEMP 'ReinstallScript') ('prereq-' + [guid]::NewGuid().ToString('N'))
  try {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Write-Log -Message 'winget: Weg 2 - App Installer und Abhängigkeiten von github.com/microsoft/winget-cli'
    $bundle = Join-Path $dir 'AppInstaller.msixbundle'
    $d = Invoke-FileDownload -Url ($base + 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle') -Destination $bundle -TimeoutSec 1800
    if (-not $d -or -not $d.Ok) {
      Write-Log -Message ('winget Weg 2: Download App Installer fehlgeschlagen: {0}' -f $(if ($d) { $d.Reason } else { '?' })) -Level Warn
      return $false
    }

    # Abhaengigkeiten und Lizenz: fehlen sie, wird es trotzdem versucht (vielleicht sind sie schon auf dem PC)
    $deps = @()
    $zip = Join-Path $dir 'Dependencies.zip'
    $d = Invoke-FileDownload -Url ($base + 'DesktopAppInstaller_Dependencies.zip') -Destination $zip -TimeoutSec 1800
    if ($d -and $d.Ok) {
      try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $depDir = Join-Path $dir 'dep'
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $depDir)
        $deps = @(Get-ChildItem -LiteralPath (Join-Path $depDir $arch) -Filter '*.appx' -File -ErrorAction Stop | ForEach-Object { $_.FullName })
      } catch { Write-Log -Message ('winget Weg 2: Abhängigkeiten nicht entpackbar: {0}' -f $_.Exception.Message) -Level Warn }
    } else { Write-Log -Message ('winget Weg 2: Download Abhängigkeiten fehlgeschlagen: {0}' -f $(if ($d) { $d.Reason } else { '?' })) -Level Warn }
    $license = ''
    $url = Get-WingetLicenseUrl
    if ($url) {
      $d = Invoke-FileDownload -Url $url -Destination (Join-Path $dir 'License1.xml') -TimeoutSec 120
      if ($d -and $d.Ok) { $license = Join-Path $dir 'License1.xml' }
    }

    $q = { param($t) "'" + ([string]$t).Replace("'", "''") + "'" }
    $script = @(
      ('$pkg = ' + (& $q $bundle))
      ('$deps = @(' + ((@($deps) | ForEach-Object { & $q $_ }) -join ', ') + ')')
      ('$license = ' + (& $q $license))
      '$user = @{ Path = $pkg }; $all = @{ Online = $true; PackagePath = $pkg }'
      'if ($deps.Count -gt 0) { $user.DependencyPath = $deps; $all.DependencyPackagePath = $deps }'
      'if ($license) { $all.LicensePath = $license } else { $all.SkipLicense = $true }'
      '$ok = $false'
      'try { Add-AppxPackage @user -ErrorAction Stop; $ok = $true; "Benutzer: ok" } catch { "Benutzer: " + $_.Exception.Message }'
      'try { Add-AppxProvisionedPackage @all -ErrorAction Stop | Out-Null; $ok = $true; "Alle Benutzer: ok" } catch { "Alle Benutzer: " + $_.Exception.Message }'
      'if (-not $ok) { exit 1 }'
    ) -join "`r`n"
    $r = Invoke-PowerShellScript -Script $script -TimeoutSec 900
    Write-Log -Message ('winget Weg 2: {0} Abhängigkeiten, Lizenz {1}: Exit {2}, Timeout {3}: {4}' -f $deps.Count, [bool]$license, $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output))
    return ((-not $r.TimedOut) -and $r.ExitCode -eq 0)
  } catch {
    Write-Log -Message ('winget Weg 2: {0}' -f $_.Exception.Message) -Level Warn
    return $false
  } finally {
    try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
  }
}

function Test-WingetSource {
  <# Liefert die winget-Quelle wirklich Paketdaten? 'source update' meldet auch dann Exit 0, wenn nichts geladen wurde,
     deshalb zaehlt nur eine echte Abfrage. "Kein Paket gefunden" heisst: die Daten sind da. Rueckgabe: @{ Ok; Detail } #>
  param([Parameter(Mandatory)][string]$WingetPath)
  $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments 'show --id Microsoft.AppInstaller --exact --source winget --accept-source-agreements --disable-interactivity' -TimeoutSec 120
  if ($r.TimedOut) { return @{ Ok = $false; Detail = 'Zeitüberschreitung' } }
  if ($r.ExitCode -eq 0) { return @{ Ok = $true; Detail = '' } }
  $info = Get-ExitCodeInfo -ExitCode $r.ExitCode
  return @{ Ok = ($info.Result -eq 'NotFound'); Detail = $info.Message }
}

function Update-WingetSource {
  <# Quellen aktualisieren. Rueckgabe: Zusatz fuer die Meldung ('' = ohne Auffaelligkeit).
     'source update' kennt --accept-source-agreements nicht (winget 1.30: Exit -1978335230); die Quellvereinbarungen werden
     bei show/list/download/install akzeptiert. #>
  param([Parameter(Mandatory)][string]$WingetPath)
  $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments 'source update --disable-interactivity' -TimeoutSec 120
  Write-Log -Message ('winget source update: Exit {0}, Timeout {1}: {2}' -f $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output))
  if ($r.TimedOut) { return ' (Quellen-Update: Zeitüberschreitung)' }
  if ($r.ExitCode -ne 0) { return (' (Quellen-Update: Exit {0})' -f $r.ExitCode) }
  return ''
}

function Initialize-Winget {
  <# Findet winget oder richtet es ein. Rueckgabe: @{ Item; Path; Version }; Path = $null, wenn nicht herstellbar.
     Zu alt = unter 1.8 (kein 'winget download'): Einrichtungsversuch, bei Misserfolg bleibt das alte winget nutzbar
     (Pakete laufen dann per 'winget install'). -DryRun: nur suchen und melden. Wirft nie: ein unerwarteter Fehler
     wird zur Warnung (Path = $null). #>
  param([switch]$DryRun)
  try {
    return (Initialize-WingetCore -DryRun:$DryRun)
  } catch {
    $msg = 'Warnung: winget-Einrichtung unerwartet fehlgeschlagen (' + $_.Exception.Message + ') – nur Choco/Direkt'
    Write-Log -Message ('Prereq winget: {0}' -f $msg) -Level Warn
    return @{ Item = (New-PrereqItem -Name 'winget' -Status 'Manuell nötig' -Progress 100 -Message $msg); Path = $null; Version = $null }
  }
}

function Initialize-WingetCore {
  param([switch]$DryRun)
  $name = 'winget'
  $result = @{ Item = $null; Path = $null; Version = $null }

  if ((Get-OsBuild) -lt $script:PQ_MinBuild) {
    $result.Item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: Windows zu alt für winget – nur Choco/Direkt'
    Write-Log -Message ('Prereq winget: {0}' -f $result.Item.Message) -Level Warn
    return $result
  }

  $found = Find-WorkingWinget
  $tooOld = $false
  if ($found) { $tooOld = -not (Test-WingetSupportsDownload -Version $found.Version) }

  if ($found -and -not $tooOld) {
    $result.Path = $found.Path; $result.Version = $found.Version
  }
  elseif ($DryRun) {
    if ($found) {
      $result.Path = $found.Path; $result.Version = $found.Version
      $result.Item = New-PrereqItem -Name $name -Status 'Geplant (DryRun)' -Progress 100 -Message ('winget {0} ist zu alt für "winget download" – würde aktualisieren (sonst läuft die Installation per "winget install")' -f $found.Version)
    } else {
      $result.Item = New-PrereqItem -Name $name -Status 'Geplant (DryRun)' -Progress 100 -Message 'winget nicht gefunden – würde es einrichten (Microsoft.WinGet.Client bzw. App Installer)'
    }
    Write-Log -Message ('Prereq winget: {0}' -f $result.Item.Message)
    return $result
  }
  else {
    if ($found) { Write-Log -Message ('winget {0} ist älter als 1.8 - versuche Aktualisierung' -f $found.Version) -Level Warn }
    else { Write-Log -Message 'winget nicht gefunden - richte es ein' -Level Warn }

    # Weg 0 (registrieren, nur wenn gar keines da ist), Weg 1 (Modul), Weg 2 (App Installer direkt). Exit 0 heisst
    # nicht, dass winget nutzbar ist -> nach jedem Weg nachpruefen und beim ersten Erfolg aufhoeren.
    $ways = @('Install-WingetViaModule', 'Install-WingetViaAppx')
    if (-not $found) { $ways = @('Register-WingetPackage') + $ways }
    $after = $null
    foreach ($way in $ways) {
      try { [void](& $way) } catch { Write-Log -Message ('{0}: {1}' -f $way, $_.Exception.Message) -Level Warn }
      Add-WindowsAppsToPath
      $now = Find-WorkingWinget
      if ($now) { $after = $now }
      if ($now -and (Test-WingetSupportsDownload -Version $now.Version)) { break }
      Write-Log -Message ('winget nach {0} nicht nutzbar bzw. weiter zu alt' -f $way) -Level Warn
    }
    if ($after -and (-not $found -or $after.Version -ge $found.Version)) { $found = $after }
    if ($found) {
      $result.Path = $found.Path; $result.Version = $found.Version
      if (-not (Test-WingetSupportsDownload -Version $found.Version)) {
        $result.Item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: winget {0} ohne "winget download" – Installation per "winget install"' -f $found.Version)
      }
    } else {
      $result.Item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message 'Warnung: winget nicht herstellbar – nur Choco/Direkt'
      Write-Log -Message ('Prereq winget: {0}' -f $result.Item.Message) -Level Warn
      return $result
    }
  }

  # winget laeuft (auch ein altes, das weiter genutzt wird): PATH ergaenzen, Quellen aktualisieren (nicht im DryRun)
  if ($result.Path -like ((Get-WindowsAppsDir) + '*')) { Add-WindowsAppsToPath }
  $suffix = ''
  if ($DryRun) {
    $suffix = ' gefunden'
  } else {
    $suffix = Update-WingetSource -WingetPath $result.Path
    $src = Test-WingetSource -WingetPath $result.Path
    if (-not $src.Ok) {
      # alle Quellen auf Standard zuruecksetzen. Nie mit --name winget: danach fehlt die Quelle ganz.
      Write-Log -Message ('winget-Paketquelle liefert keine Daten ({0}) - setze die Quellen zurück' -f $src.Detail) -Level Warn
      $r = Invoke-ProcessWithTimeout -FilePath $result.Path -Arguments 'source reset --force --disable-interactivity' -TimeoutSec 120
      Write-Log -Message ('winget source reset: Exit {0}, Timeout {1}: {2}' -f $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output))
      $suffix = Update-WingetSource -WingetPath $result.Path
      $src = Test-WingetSource -WingetPath $result.Path
    }
    if (-not $src.Ok) {
      $suffix = ''
      $result.Item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: winget {0} läuft, aber seine Paketquelle antwortet nicht ({1}) – wird je Programm erneut versucht, sonst Choco/Direkt' -f $result.Version, $src.Detail)
    }
  }
  if ($null -eq $result.Item) {
    $msg = ('winget {0}' -f $result.Version) + $suffix
    $result.Item = New-PrereqItem -Name $name -Status 'Erfolgreich' -Progress 100 -Message $msg
  } else {
    $result.Item.Message += $suffix
  }
  Write-Log -Message ('Prereq winget: {0} ({1})' -f $result.Item.Message, $result.Path) -Level $(if ($result.Item.Status -eq 'Erfolgreich') { 'Info' } else { 'Warn' })
  return $result
}

# ---------------------------------------------------------------- Chocolatey

function Initialize-Choco {
  <# Rueckgabe: @{ Item; Path }. Nur aufrufen, wenn Chocolatey gebraucht wird. Fehlt es: offizielles Installationsskript
     (https://community.chocolatey.org/install.ps1) im eigenen Prozess-Scope mit Timeout. -DryRun: nur melden. #>
  param([switch]$DryRun)
  $name = 'Chocolatey'
  $exe = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
  $result = @{ Item = $null; Path = $null }

  if (Test-Path -LiteralPath $exe) {
    $result.Path = $exe
    $result.Item = New-PrereqItem -Name $name -Status 'Erfolgreich' -Progress 100 -Message 'Chocolatey vorhanden'
    Write-Log -Message ('Prereq Chocolatey: vorhanden ({0})' -f $exe)
    return $result
  }
  if ($DryRun) {
    $result.Item = New-PrereqItem -Name $name -Status 'Geplant (DryRun)' -Progress 100 -Message 'Chocolatey nicht gefunden – würde es installieren'
    Write-Log -Message ('Prereq Chocolatey: {0}' -f $result.Item.Message)
    return $result
  }

  Write-Log -Message 'Chocolatey nicht gefunden - installiere über community.chocolatey.org/install.ps1' -Level Warn
  $script = @'
Set-ExecutionPolicy Bypass -Scope Process -Force
Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
'@
  $r = $null
  try { $r = Invoke-PowerShellScript -Script $script -TimeoutSec 600 } catch { Write-Log -Message ('Chocolatey-Installation: {0}' -f $_.Exception.Message) -Level Warn }
  if ($r) { Write-Log -Message ('Chocolatey-Installation: Exit {0}, Timeout {1}: {2}' -f $r.ExitCode, $r.TimedOut, (Format-ToolOutput $r.Output)) }
  if (Test-Path -LiteralPath $exe) {
    $result.Path = $exe
    $env:ChocolateyInstall = Join-Path $env:ProgramData 'chocolatey'
    $bin = Split-Path -Parent $exe
    if (-not (@($env:PATH -split ';') | Where-Object { $_.TrimEnd('\') -ieq $bin })) { $env:PATH = $env:PATH.TrimEnd(';') + ';' + $bin }
    $result.Item = New-PrereqItem -Name $name -Status 'Erfolgreich' -Progress 100 -Message 'Chocolatey installiert'
    Write-Log -Message 'Prereq Chocolatey: installiert'
  } else {
    $why = ''
    if ($r -and $r.TimedOut) { $why = ' (Zeitüberschreitung)' }
    $result.Item = New-PrereqItem -Name $name -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: Chocolatey nicht herstellbar{0} – Choco-Programme übersprungen' -f $why)
    Write-Log -Message ('Prereq Chocolatey: {0}' -f $result.Item.Message) -Level Warn
  }
  return $result
}

# ---------------------------------------------------------------- Laufzeiten, Hilfsprogramme

function Get-RuntimePrograms {
  <# Laufzeiten: zuerst die aus der Liste (in Listenreihenfolge), dann die ueber needs: angeforderten (in Reihenfolge des
     Auftretens), ohne Duplikate (nach Key). needs-Programme entstehen ueber ConvertFrom-ProgramLine. #>
  param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Programs)
  $result = New-Object System.Collections.Generic.List[object]
  $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  $list = @($Programs | Where-Object { $null -ne $_ })

  foreach ($p in $list) {
    $id = [string]$p.WingetId
    if ([string]::IsNullOrEmpty($id)) { continue }
    foreach ($pat in $script:PQ_RuntimePatterns) {
      if ($id -match $pat) {
        if ($seen.Add([string]$p.Key)) { $result.Add($p) }
        break
      }
    }
  }
  foreach ($p in $list) {
    foreach ($n in @($p.Needs)) {
      if ([string]::IsNullOrWhiteSpace([string]$n)) { continue }
      $token = ([string]$n).Trim().ToLowerInvariant()
      if (-not $script:PQ_NeedsMap.Contains($token)) {
        Write-Log -Message ('needs:{0} (bei {1}) ist unbekannt und wird ignoriert' -f $n, $p.Key) -Level Warn
        continue
      }
      $prog = ConvertFrom-ProgramLine -Line $script:PQ_NeedsMap[$token]
      if ($prog -and $seen.Add([string]$prog.Key)) { $result.Add($prog) }
    }
  }
  return [pscustomobject[]]$result.ToArray()
}

function Test-Helpers {
  <# msiexec.exe, Expand-Archive, Get-AuthenticodeSignature, schtasks.exe - fehlt etwas: nur Warnung. #>
  $missing = @()
  foreach ($exe in 'msiexec.exe', 'schtasks.exe') {
    $p = Join-Path (Join-Path $env:windir 'System32') $exe
    if (-not (Test-Path -LiteralPath $p) -and -not (Get-Command -Name $exe -ErrorAction SilentlyContinue)) { $missing += $exe }
  }
  foreach ($cmd in 'Expand-Archive', 'Get-AuthenticodeSignature') {
    if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) { $missing += $cmd }
  }
  if ($missing.Count -gt 0) {
    $item = New-PrereqItem -Name 'Hilfsprogramme' -Status 'Manuell nötig' -Progress 100 -Message ('Warnung: fehlt: ' + ($missing -join ', '))
    Write-Log -Message ('Prereq Hilfsprogramme: {0}' -f $item.Message) -Level Warn
    return $item
  }
  $item = New-PrereqItem -Name 'Hilfsprogramme' -Status 'Erfolgreich' -Progress 100 -Message 'msiexec, Expand-Archive, Authenticode, schtasks vorhanden'
  Write-Log -Message 'Prereq Hilfsprogramme: ok'
  return $item
}
