# Methods.ps1 - Installationsmethoden: Exit-Codes, winget/choco/direct laden + installieren, Manifest auswerten,
# Direktquellen-Tabelle. Wird vom Hauptthread UND von den Runspaces per Dot-Sourcing geladen (zusammen mit
# Common.ps1: Write-Log, Invoke-ProcessWithTimeout, Invoke-AsLimitedUser). Windows PowerShell 5.1.
#
# Ablauf je Programm: Get-MethodChain -> pro Methode Invoke-MethodDownload (im Download-Pool, parallel) -> Job in
# die Warteschlange -> Invoke-InstallJob (ein einziger Installations-Runspace, seriell).

# Programme, die nicht als Admin installiert werden duerfen oder sollen (laufen per Invoke-AsLimitedUser).
# Roblox richtet sich sonst fuer alle Benutzer ein; ueblich ist die Installation im Benutzerprofil.
$Script:NonAdminPackages = @('Spotify.Spotify', 'Roblox.Roblox')

# Bekannte Chocolatey-Paketnamen (alle am 20.12.2026 in der Paketquelle mit passendem Titel geprueft).
# Eintraege hier werden ohne Suche und Titelpruefung benutzt. Unsicher -> kein Eintrag (choco wird dann nur mit
# geprueftem geratenem Namen benutzt).
$Script:ChocoMap = @{
  '7zip.7zip'                         = '7zip'
  'Git.Git'                           = 'git'
  'Brave.Brave'                       = 'brave'
  'Spotify.Spotify'                   = 'spotify'
  'Mozilla.Firefox'                   = 'firefox'
  'Google.Chrome'                     = 'googlechrome'
  'Microsoft.PowerToys'               = 'powertoys'
  'EpicGames.EpicGamesLauncher'       = 'epicgameslauncher'
  'Logitech.GHUB'                     = 'lghub'
  'Elgato.StreamDeck'                 = 'streamdeck'
  'ViGEm.ViGEmBus'                    = 'vigembus'
  'Gyan.FFmpeg'                       = 'ffmpeg'
  'EclipseAdoptium.Temurin.25.JDK'    = 'temurin25'
  'Microsoft.XNARedist'               = 'xna'
  'Microsoft.VSTOR'                   = 'vstor2010'
  'CreativeTechnology.OpenAL'         = 'openal'
  'Microsoft.VisualStudioCode'        = 'vscode'
  'Valve.Steam'                       = 'steam'
  'Discord.Discord'                   = 'discord'
  'GitHub.cli'                        = 'gh'
  'Microsoft.WindowsTerminal'         = 'microsoft-windows-terminal'
  'OpenJS.NodeJS.LTS'                 = 'nodejs-lts'
  'Python.Python.3.12'                = 'python312'
  'RevoUninstaller.RevoUninstaller'   = 'revo-uninstaller'
  'Guru3D.Afterburner'                = 'msiafterburner'
  'Guru3D.RTSS'                       = 'rtss'
  'Microsoft.VCRedist.2015+.x64'      = 'vcredist140'
  'Microsoft.VCRedist.2010.x64'       = 'vcredist2010'
  'Microsoft.VCRedist.2008.x64'       = 'vcredist2008'
  'Microsoft.VCRedist.2008.x86'       = 'vcredist2008'
  'Microsoft.DotNet.DesktopRuntime.6' = 'dotnet-6.0-desktopruntime'
  'Microsoft.DotNet.DesktopRuntime.8' = 'dotnet-8.0-desktopruntime'
  'Microsoft.DotNet.DesktopRuntime.9' = 'dotnet-9.0-desktopruntime'
  'Microsoft.DotNet.SDK.9'            = 'dotnet-9.0-sdk'
  'EclipseAdoptium.Temurin.21.JDK'    = 'temurin21'
  'Oracle.JavaRuntimeEnvironment'     = 'javaruntime'
}

# Offizielle Direktquellen fuer Programme ohne winget/Choco. Schluessel = Name oder ID in Kleinbuchstaben.
# Url = fester Link, Resolver = Funktionsname, der den aktuellen Link ermittelt, ManualUrl = Hinweis fuer "Manuell noetig".
$Script:DirectSources = @{
  'nvidia app'    = @{ Resolver = 'Resolve-NvidiaAppUrl'; Args = '-s'; ExpectedSigner = 'NVIDIA'; ManualUrl = 'https://www.nvidia.com/de-de/software/nvidia-app/' }
  'amd chipset'   = @{ ManualUrl = 'https://www.amd.com/de/support/download/drivers.html' }
  'realtek audio' = @{ ManualUrl = 'Support-Seite deines Mainboard-Herstellers (Realtek-Audiotreiber passend zum Mainboard dort laden)' }
}

$Script:WingetIdPattern   = '^[A-Za-z0-9][\w.+-]*$'
$Script:StoreIdPattern    = '^(9[A-Z0-9]{11}|XP[A-Z0-9]{12})$'   # Produkt-IDs aus dem Microsoft Store (Quelle msstore)
$Script:ChocoNamePattern  = '^[A-Za-z0-9][A-Za-z0-9._+-]*$'
# Aus diesen (oder Zahlen-/kurzen) Teilen wird nie ein choco-Paketname geraten
$Script:ChocoGuessBlocklist = @('x64', 'x86', 'arm64', 'eu', 'na', 'lts', 'jdk', 'jre', 'sdk', 'cli', 'app', 'apps', 'client', 'launcher',
  'runtime', 'desktop', 'preview', 'beta', 'stable', 'community', 'free', 'pro', 'setup', 'installer')
$Script:MaxRedirects      = 10
$Script:DefaultSuccess    = [int[]]@(0, 3010, 1641)
$Script:MethodsUserAgent  = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ReinstallScript/1.0'

# ---------------------------------------------------------------- Exit-Codes

# Eintraege: Code, Result, Retry, Reboot, Meldung. winget-Codes sind HRESULTs; PS 5.1 liest 0x8A15.... als negative Int32.
$Script:ExitCodeTable = @{}
foreach ($e in @(
    @(0,          'Success',          $false, $false, 'Erfolgreich'),
    @(3010,       'Success',          $false, $true,  'Erfolgreich, Neustart nötig'),
    @(0x8A150109, 'Success',          $false, $true,  'Erfolgreich, Neustart nötig'),
    @(1641,       'Success',          $false, $true,  'Erfolgreich, Neustart wurde eingeleitet'),
    @(0x8A15010B, 'Success',          $false, $true,  'Erfolgreich, Neustart wurde eingeleitet'),
    @(0x8A150061, 'AlreadyInstalled', $false, $false, 'Bereits installiert'),
    @(0x8A15010D, 'AlreadyInstalled', $false, $false, 'Bereits installiert'),
    @(0x8A15002B, 'AlreadyInstalled', $false, $false, 'Bereits aktuell, kein Update nötig'),
    @(0x8A15010E, 'AlreadyInstalled', $false, $false, 'Neuere Version bereits installiert'),
    @(1638,       'AlreadyInstalled', $false, $false, 'Neuere Version bereits installiert'),   # ERROR_PRODUCT_VERSION (VC++/.NET-Redistributables)
    @(0x80070666, 'AlreadyInstalled', $false, $false, 'Neuere Version bereits installiert'),   # HRESULT dazu (-2147023258)
    @(0x8A150014, 'NotFound',         $false, $false, 'Kein passendes Paket gefunden'),
    @(0x8A150010, 'NotFound',         $false, $false, 'Kein passender Installer für dieses System'),
    @(0x8A150016, 'NotFound',         $false, $false, 'Paket nicht eindeutig'),
    @(0x8A150017, 'NotFound',         $false, $false, 'Keine Paketbeschreibung gefunden'),
    @(1618,       'Busy',             $true,  $false, 'Eine andere Installation läuft gerade'),
    @(0x8A150102, 'Busy',             $true,  $false, 'Eine andere Installation läuft gerade'),
    @(0x8A150101, 'Busy',             $true,  $false, 'Programm läuft gerade und muss geschlossen werden'),
    @(0x8A150103, 'Busy',             $true,  $false, 'Eine Datei wird gerade benutzt'),
    @(0x8A150111, 'Busy',             $true,  $false, 'Programm wird von einer anderen Anwendung benutzt'),
    @(0x8A15006D, 'Busy',             $true,  $false, 'Ein benötigter Dienst ist gerade nicht verfügbar'),
    @(0x8A150107, 'NoNetwork',        $true,  $false, 'Keine Netzwerkverbindung'),
    @(0x8A150008, 'NoNetwork',        $true,  $false, 'Download fehlgeschlagen'),
    @(0x8A15002E, 'NoNetwork',        $true,  $false, 'Download unvollständig'),
    @(0x8A150086, 'NoNetwork',        $true,  $false, 'Download leer'),
    @(0x8A15000F, 'NoNetwork',        $true,  $false, 'Paketquelle hat keine Daten'),
    @(0x8A150012, 'NoNetwork',        $true,  $false, 'Paketquelle ist nicht eingerichtet'),
    @(0x8A150045, 'NoNetwork',        $true,  $false, 'Paketquelle nicht erreichbar'),
    @(0x8A15004B, 'NoNetwork',        $true,  $false, 'Paketquelle nicht erreichbar'),
    @(0x8A15005E, 'NoNetwork',        $true,  $false, 'Zertifikat der Paketquelle passt nicht (Virenscanner/Proxy?)'),
    @(0x80072EE2, 'NoNetwork',        $true,  $false, 'Server antwortet nicht (Zeitüberschreitung)'),   # WinINet: Timeout
    @(0x80072EE7, 'NoNetwork',        $true,  $false, 'Server nicht gefunden (DNS)'),                   # WinINet: Name nicht aufgeloest
    @(0x80072EFD, 'NoNetwork',        $true,  $false, 'Keine Verbindung zum Server'),                   # WinINet: kein Verbindungsaufbau
    @(0x80072F8F, 'NoNetwork',        $true,  $false, 'Sichere Verbindung gescheitert (Uhrzeit prüfen)'),
    @(0x8A150105, 'DiskFull',         $false, $false, 'Zu wenig Speicherplatz'),
    @(0x8A150011, 'Failed',           $true,  $false, 'Hash-Fehler beim Download'),
    @(1602,       'Cancelled',        $false, $false, 'Installation abgebrochen'),
    @(0x8A15010C, 'Cancelled',        $false, $false, 'Installation abgebrochen'),
    @(1603,       'Failed',           $true,  $false, 'Installer meldet Fehler 1603'),
    @(0x8A150006, 'Failed',           $true,  $false, 'Installer ist gescheitert'),
    @(0x8A150001, 'Failed',           $true,  $false, 'Interner Fehler von winget'),
    @(0x8A150104, 'Failed',           $true,  $false, 'Eine Abhängigkeit fehlt'),
    @(0x8A150110, 'Failed',           $true,  $false, 'Abhängigkeiten ließen sich nicht installieren'),
    @(0x8A15002D, 'Failed',           $false, $false, 'Installer hat die Sicherheitsprüfung nicht bestanden'),
    @(0x8A15003A, 'Failed',           $false, $false, 'Durch eine Richtlinie gesperrt'),
    @(0x8A15010F, 'Failed',           $false, $false, 'Durch eine Richtlinie gesperrt'),
    @(0x8A150046, 'Failed',           $false, $false, 'Quellvereinbarung nicht akzeptiert'),
    @(0x8A150056, 'Failed',           $false, $false, 'Installer läuft nicht mit Administratorrechten'),
    @(0x8A15006C, 'Failed',           $false, $false, 'Paket erlaubt kein "winget download"'),
    @(0x8A150113, 'Failed',           $false, $false, 'Programm unterstützt dieses Windows nicht'),
    @(0x8A15010A, 'Failed',           $false, $true,  'Neustart vor Installation nötig')
  )) { $Script:ExitCodeTable[[int]$e[0]] = $e }

function New-ExitInfo {
  param([string]$Result, [bool]$Retry, [bool]$Reboot, [string]$Message, [int]$ExitCode = 0)
  return [pscustomobject]@{ Result = $Result; Retry = $Retry; Reboot = $Reboot; Message = $Message; ExitCode = $ExitCode }
}

function Get-ExitCodeInfo {
  <# Ordnet einen Exit-Code ein. Rueckgabe: [pscustomobject]@{ Result; Retry; Reboot; Message; ExitCode }.
     Nimmt auch die vorzeichenlose Schreibweise (z. B. 2316632161 statt -1978335135) an. #>
  param([Parameter(Mandatory, Position = 0)][long]$ExitCode)
  if ($ExitCode -gt [int]::MaxValue -and $ExitCode -le [uint32]::MaxValue) { $ExitCode -= 4294967296L }
  if ($ExitCode -lt [int]::MinValue -or $ExitCode -gt [int]::MaxValue) {
    return New-ExitInfo -Result 'Failed' -Retry $true -Reboot $false -Message ('Exit-Code {0}' -f $ExitCode) -ExitCode -1
  }
  $code = [int]$ExitCode
  $e = $Script:ExitCodeTable[$code]
  if ($null -ne $e) { return New-ExitInfo -Result $e[1] -Retry $e[2] -Reboot $e[3] -Message $e[4] -ExitCode $code }
  $hex = $code.ToString('X8')
  $msg = 'Exit-Code {0} (0x{1})' -f $code, $hex
  if ($hex -like '8019*') { $msg = 'Server meldet HTTP-Fehler {0}' -f ($code -band 0xFFFF) }
  elseif ($hex -like 'C0*') { $msg = 'Installer ist abgestürzt (0x{0})' -f $hex }   # NTSTATUS, z. B. Zugriffsverletzung
  return New-ExitInfo -Result 'Failed' -Retry $true -Reboot $false -Message $msg -ExitCode $code
}

# ---------------------------------------------------------------- winget-Version

function Get-WingetVersion {
  <# Liest die Version per "winget --version". $null, wenn winget fehlt oder nicht antwortet. #>
  param([AllowNull()][AllowEmptyString()][string]$WingetPath)
  if ([string]::IsNullOrWhiteSpace($WingetPath)) { return $null }
  $r = $null
  try { $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments '--version' -TimeoutSec 60 } catch { return $null }
  if ($null -eq $r -or $r.TimedOut -or $r.ExitCode -ne 0) { return $null }
  $m = [regex]::Match([string]$r.Output, 'v?(\d+\.\d+(?:\.\d+){0,2})')
  if (-not $m.Success) { return $null }
  try { return [version]$m.Groups[1].Value } catch { return $null }
}

function Get-WingetSourceArgument {
  <# '--source winget' bzw. '--source msstore' fuer Store-IDs. Ohne feste Quelle fragen "winget download" und "winget
     install" alle Quellen ab und brechen ab, sobald EINE davon nicht antwortet (z. B. msstore: 0x80072EFD). #>
  param([Parameter(Mandatory)][string]$PackageId)
  if ($PackageId.Trim() -match $Script:StoreIdPattern) { return '--source msstore' }
  return '--source winget'
}

function Test-WingetSupportsDownload {
  <# "winget download" gibt es ab Version 1.8. #>
  param([AllowNull()][version]$Version)
  return ($null -ne $Version -and $Version -ge [version]'1.8')
}

# ---------------------------------------------------------------- Manifest

function Get-YamlScalar {
  # Einzeiligen YAML-Wert saeubern: Anfuehrungszeichen entfernen, Kommentar abschneiden.
  param([string]$Value)
  $v = $Value.Trim()
  if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) { return $v.Substring(1, $v.Length - 2).Replace("''", "'") }
  if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { return $v.Substring(1, $v.Length - 2).Replace('\"', '"').Replace('\\', '\') }
  return ($v -replace '\s+#.*$', '').Trim()
}

function Test-YamlQuoteClosed {
  # Enthaelt der Text das schliessende Anfuehrungszeichen eines mehrzeiligen Strings?
  param([string]$Text, [string]$Quote)
  if ($Quote -eq "'") { return $Text.Replace("''", '').Contains("'") }
  return $Text.Replace('\\', '').Replace('\"', '').Contains('"')
}

function ConvertFrom-WingetManifest {
  <# Liest ein winget-Manifest (.yaml) zeilenbasiert. Nur diese Schluessel: InstallerType, NestedInstallerType, Scope,
     ElevationRequirement, InstallerUrl, Silent, SilentWithProgress, Custom, InstallerSuccessCodes ([int[]]).
     Werte des (ersten) Installers ueberschreiben die Wurzel-Ebene. Unbekannte Struktur -> fehlende Schluessel. #>
  param([Parameter(Mandatory)][string]$Path)
  $levels = @{ root = @{}; inst = @{} }
  $lines = $null
  try {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $lines = [System.IO.File]::ReadAllLines($full, [System.Text.Encoding]::UTF8)
  } catch { return @{} }

  $plainKeys  = @('InstallerType', 'NestedInstallerType', 'Scope', 'ElevationRequirement', 'InstallerUrl')
  $switchKeys = @('Silent', 'SilentWithProgress', 'Custom')
  $stack = New-Object System.Collections.ArrayList   # offene Schluessel: @{ Indent; Key }
  $installerCount = 0
  $quote = $null          # offener mehrzeiliger String
  $blockIndent = -1       # offener Block-Text (| oder >)

  foreach ($raw in $lines) {
    try {
      $line = $raw.TrimEnd()
      if ($null -ne $quote) { if (Test-YamlQuoteClosed -Text $line -Quote $quote) { $quote = $null }; continue }
      if ($line.Trim() -eq '') { continue }
      $indent = $line.Length - $line.TrimStart(' ').Length
      if ($blockIndent -ge 0) { if ($indent -gt $blockIndent) { continue } else { $blockIndent = -1 } }
      $text = $line.Substring($indent)
      if ($text.StartsWith('#')) { continue }

      $keyIndent = $indent
      if ($text -eq '-' -or $text.StartsWith('- ')) {
        # Listeneintrag: gehoert zum naechsten offenen Schluessel mit Einrueckung <= $indent
        while ($stack.Count -gt 0 -and $stack[$stack.Count - 1].Indent -gt $indent) { $stack.RemoveAt($stack.Count - 1) }
        $rest = $text.Substring(1).TrimStart(' ')
        $parent = $null
        if ($stack.Count -gt 0) { $parent = $stack[$stack.Count - 1].Key }
        if ($parent -eq 'InstallerSuccessCodes') {
          $target = $null
          if ($stack.Count -eq 1) { $target = $levels.root }
          elseif ($stack.Count -eq 3 -and $stack[0].Key -eq 'Installers' -and $installerCount -eq 1) { $target = $levels.inst }
          $n = 0
          if ($null -ne $target -and [int]::TryParse((Get-YamlScalar $rest), [ref]$n)) {
            if (-not $target.ContainsKey('InstallerSuccessCodes')) { $target['InstallerSuccessCodes'] = New-Object System.Collections.Generic.List[int] }
            $target['InstallerSuccessCodes'].Add($n)
          }
          continue
        }
        if ($parent -eq 'Installers' -and $stack.Count -eq 1) { $installerCount++ }
        [void]$stack.Add(@{ Indent = $indent + 1; Key = '#item' })
        if ($rest -eq '') { continue }
        $text = $rest
        $keyIndent = $line.Length - $rest.Length   # Spalte, in der der Schluessel nach "- " beginnt
      }

      $m = [regex]::Match($text, '^([A-Za-z][A-Za-z0-9]*)\s*:(?:\s+(.*))?$')
      if (-not $m.Success) { continue }
      $key = $m.Groups[1].Value
      $value = $m.Groups[2].Value
      while ($stack.Count -gt 0 -and $stack[$stack.Count - 1].Indent -ge $keyIndent) { $stack.RemoveAt($stack.Count - 1) }
      $path = @($stack | ForEach-Object { $_.Key }) -join '/'

      if ([string]::IsNullOrWhiteSpace($value)) { [void]$stack.Add(@{ Indent = $keyIndent; Key = $key }); continue }
      $value = $value.Trim()
      if ($value -match '^[|>][-+0-9]*$') { $blockIndent = $keyIndent; continue }
      if (($value.StartsWith("'") -or $value.StartsWith('"')) -and -not (Test-YamlQuoteClosed -Text $value.Substring(1) -Quote $value.Substring(0, 1))) {
        $quote = $value.Substring(0, 1); continue
      }

      $level = $null; $isSwitch = $false
      switch ($path) {
        ''                                 { $level = 'root' }
        'InstallerSwitches'                { $level = 'root'; $isSwitch = $true }
        'Installers/#item'                 { if ($installerCount -eq 1) { $level = 'inst' } }
        'Installers/#item/InstallerSwitches' { if ($installerCount -eq 1) { $level = 'inst'; $isSwitch = $true } }
      }
      if ($null -eq $level) { continue }
      $target = $levels[$level]
      if ($isSwitch) {
        if ($switchKeys -contains $key) { $target[$key] = Get-YamlScalar $value }
      } elseif ($plainKeys -contains $key) {
        $target[$key] = Get-YamlScalar $value
      } elseif ($key -eq 'InstallerSuccessCodes' -and $value -match '^\[(.*)\]$') {
        $list = New-Object System.Collections.Generic.List[int]
        foreach ($part in ($Matches[1] -split ',')) { $n = 0; if ([int]::TryParse($part.Trim(), [ref]$n)) { $list.Add($n) } }
        $target['InstallerSuccessCodes'] = $list
      }
    } catch {
      continue   # kaputte Zeile: ignorieren
    }
  }

  $result = @{}
  foreach ($lvl in @($levels.root, $levels.inst)) {
    foreach ($k in @($lvl.Keys)) { $result[$k] = $lvl[$k] }
  }
  if ($result.ContainsKey('InstallerSuccessCodes')) { $result['InstallerSuccessCodes'] = [int[]]@($result['InstallerSuccessCodes'].ToArray()) }
  return $result
}

function Get-SilentInstallCommand {
  <# Baut aus Manifest + geladenem Installer ein stilles Installationskommando.
     $null = kein sicheres stilles Kommando moeglich (Fallback: "winget install"). #>
  param(
    [AllowNull()][hashtable]$Manifest,
    [Parameter(Mandatory)][string]$InstallerPath,
    [AllowNull()][AllowEmptyString()][string]$ExtraArgs
  )
  if ($null -eq $Manifest) { return $null }
  $type = ([string]$Manifest['InstallerType']).Trim().ToLowerInvariant()
  $silent = ([string]$Manifest['Silent']).Trim()
  $custom = ([string]$Manifest['Custom']).Trim()
  # Roblox traegt seinen Installer als "portable" ein: "winget install" legt die Datei dann nur ab und meldet Erfolg
  if ($type -eq 'portable' -and $silent -and [string]$Manifest['InstallerUrl'] -match '(install|setup)[^/]*\.exe$') { $type = 'exe' }
  $file = $InstallerPath
  $parts = @()
  switch ($type) {
    'msi'      { $file = 'msiexec.exe'; $parts = @('/i', ('"{0}"' -f $InstallerPath), '/qn', '/norestart') }
    'wix'      { $file = 'msiexec.exe'; $parts = @('/i', ('"{0}"' -f $InstallerPath), '/qn', '/norestart') }
    'inno'     { if ($silent) { $parts = @($silent) } else { $parts = @('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-') } }
    'nullsoft' { if ($silent) { $parts = @($silent) } else { $parts = @('/S') } }
    'burn'     { if ($silent) { $parts = @($silent) } else { $parts = @('/quiet /norestart') } }
    'exe'      {
      # Ohne Silent-Schalter keine lokale Installation; SilentWithProgress ist laut Manifest-Schema ebenfalls ohne Rueckfrage.
      if (-not $silent) { $silent = ([string]$Manifest['SilentWithProgress']).Trim() }
      if (-not $silent) { return $null }
      $parts = @($silent)
    }
    default    { return $null }   # msix, appx, zip, portable, pwa, unbekannt
  }
  $parts += @($custom, $ExtraArgs)
  $argLine = (@($parts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ([string]$_).Trim() })) -join ' '

  $codes = New-Object System.Collections.Generic.List[int]
  foreach ($c in $Script:DefaultSuccess) { $codes.Add($c) }
  foreach ($c in @($Manifest['InstallerSuccessCodes'])) {
    if ($null -eq $c) { continue }
    $n = 0
    if ([int]::TryParse([string]$c, [ref]$n) -and -not $codes.Contains($n)) { $codes.Add($n) }
  }
  return @{ FilePath = $file; Arguments = $argLine; SuccessCodes = [int[]]$codes.ToArray() }
}

# ---------------------------------------------------------------- Fortschritt, Benutzerkontext

function Get-ProgressFromLine {
  <# Erkennt "45%" sowie "12.5 MB / 50.0 MB" (KB/MB/GB) in einer Ausgabezeile. Sonst $null. #>
  param([Parameter(Position = 0)][AllowNull()][AllowEmptyString()][string]$Line)
  if ([string]::IsNullOrEmpty($Line)) { return $null }
  $m = [regex]::Match($Line, '(\d{1,3})(?:[.,]\d+)?\s*%')
  if ($m.Success) { return [int][Math]::Min(100, [int]$m.Groups[1].Value) }
  $m = [regex]::Match($Line, '(\d+(?:[.,]\d+)?)\s*([KMG])i?B\s*/\s*(\d+(?:[.,]\d+)?)\s*([KMG])i?B', 'IgnoreCase')
  if (-not $m.Success) { return $null }
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $f = @{ K = 1KB; M = 1MB; G = 1GB }
  $done  = [double]::Parse($m.Groups[1].Value.Replace(',', '.'), $inv) * $f[$m.Groups[2].Value.ToUpperInvariant()]
  $total = [double]::Parse($m.Groups[3].Value.Replace(',', '.'), $inv) * $f[$m.Groups[4].Value.ToUpperInvariant()]
  if ($total -le 0) { return $null }
  return [int][Math]::Min(100, [Math]::Floor($done * 100 / $total))
}

function Test-NeedsLimitedUser {
  <# $true, wenn das Programm nicht als Admin installiert werden darf. #>
  param([AllowNull()]$Program, [AllowNull()]$Manifest)
  if ($null -ne $Manifest) {
    if ([string]$Manifest['ElevationRequirement'] -eq 'elevationProhibited') { return $true }
    if ([string]$Manifest['Scope'] -eq 'user') { return $true }
  }
  if ($null -ne $Program) {
    $id = [string]$Program.WingetId
    if ($id -and ($Script:NonAdminPackages -contains $id)) { return $true }
  }
  return $false
}

function Set-MethodProgress {
  # Setzt $State.Items[$Key].Progress, falls State und Item existieren. Wirft nie.
  param($State, [string]$Key, [int]$Percent)
  try {
    if ($null -eq $State) { return }
    $items = $State.Items
    if ($null -eq $items -or -not $items.Contains($Key)) { return }
    $item = $items[$Key]
    if ($null -ne $item) { $item.Progress = [Math]::Max(0, [Math]::Min(100, $Percent)) }
  } catch { }
}

function Get-DeliveryProgress {
  <# Stand eines Downloads laut Uebermittlungsoptimierung (damit laedt winget): @{ Done; Total } in Bytes zu einer dieser Adressen,
     laufende vor fertigen Downloads; sonst $null. Nur lesend, wirft nie. #>
  param([string[]]$Url)
  $found = $null
  try {
    foreach ($d in @(Get-DeliveryOptimizationStatus -ErrorAction Stop -WarningAction SilentlyContinue 3>$null)) {
      if ($Url -notcontains [string]$d.SourceURL -or [long]$d.FileSize -le 0) { continue }
      $found = @{ Done = [long]$d.TotalBytesDownloaded; Total = [long]$d.FileSize }
      if ($found.Done -lt $found.Total) { break }
    }
  } catch { }
  return $found
}

function New-WingetProgressCallback {
  <# Callbacks fuer Invoke-ProcessWithTimeout, waehrend winget laedt: @{ OnLine; OnTick }. In eine umgeleitete Ausgabe schreibt
     winget den Fortschritt nicht (aeltere Versionen erst am Ende), die Download-Adresse aber sofort; den Stand dazu kennt die
     Uebermittlungsoptimierung von Windows. OnTick liefert $true, wenn seit dem letzten Mal Daten dazugekommen sind. #>
  param($State, [string]$Key)
  $seen = @{ Urls = [string[]]@(); Done = 0L }
  $parser = ${function:Get-ProgressFromLine}
  $setter = ${function:Set-MethodProgress}
  $reader = ${function:Get-DeliveryProgress}
  return @{
    OnLine = {
      param($line)
      $m = [regex]::Match([string]$line, 'https?://\S+')
      if ($m.Success) { $seen.Urls += $m.Value; return }
      $p = & $parser $line
      if ($null -ne $p) { & $setter -State $State -Key $Key -Percent $p }
    }.GetNewClosure()
    OnTick = {
      if ($seen.Urls.Count -eq 0) { return $false }
      $d = & $reader -Url $seen.Urls
      if ($null -eq $d) { return $false }
      & $setter -State $State -Key $Key -Percent ([int][Math]::Floor($d.Done * 100 / $d.Total))
      $more = $d.Done -gt $seen.Done
      $seen.Done = $d.Done
      return $more
    }.GetNewClosure()
  }
}

function New-PercentProgressCallback {
  # Scriptblock fuer Invoke-FileDownload -OnProgress
  param($State, [string]$Key)
  if ($null -eq $State) { return $null }
  $setter = ${function:Set-MethodProgress}
  return { param($percent) & $setter -State $State -Key $Key -Percent $percent }.GetNewClosure()
}

# ---------------------------------------------------------------- Download und Vertrauen

function Test-DownloadTrust {
  <# Mit Sha256: Hash-Vergleich. Sonst: gueltige Authenticode-Signatur. ZIP ohne Sha256 ist nie ok.
     -ExpectedSigner (Direktquellen-Tabelle): Signatur muss gueltig sein UND der Signierer diesen Text enthalten. #>
  param(
    [Parameter(Mandatory)][string]$Path,
    [AllowNull()][AllowEmptyString()][string]$Sha256,
    [AllowNull()][AllowEmptyString()][string]$ExpectedSigner
  )
  try {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Ok = $false; Reason = 'Datei fehlt' } }
    $hashOk = $false
    if (-not [string]::IsNullOrWhiteSpace($Sha256)) {
      $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
      if ($h -ne $Sha256.Trim()) { return @{ Ok = $false; Reason = 'SHA256 stimmt nicht überein' } }
      if (-not $ExpectedSigner) { return @{ Ok = $true; Reason = 'SHA256 stimmt' } }
      $hashOk = $true
    }
    if (-not $hashOk -and [System.IO.Path]::GetExtension($Path) -eq '.zip') { return @{ Ok = $false; Reason = 'ZIP ohne sha256 kann nicht geprüft werden' } }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ([string]$sig.Status -ne 'Valid') { return @{ Ok = $false; Reason = ('Signatur ungültig ({0})' -f $sig.Status) } }
    $who = ''; $subject = ''
    if ($sig.SignerCertificate) {
      $who = $sig.SignerCertificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
      $subject = [string]$sig.SignerCertificate.Subject
    }
    if ($ExpectedSigner -and $subject.IndexOf($ExpectedSigner, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
      return @{ Ok = $false; Reason = ("Signiert von '{0}', erwartet '{1}'" -f $who, $ExpectedSigner) }
    }
    return @{ Ok = $true; Reason = ('Signatur gültig ({0})' -f $who) }
  } catch {
    return @{ Ok = $false; Reason = ('Prüfung fehlgeschlagen: ' + $_.Exception.Message) }
  }
}

function Enable-MethodsTls12 {
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
}

function Get-HttpResponseOnce {
  # Eine einzelne GET-Anfrage OHNE automatische Weiterleitung (eigene Funktion, damit Tests sie ersetzen koennen).
  param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 30, [int]$ReadWriteTimeoutSec = 60, [switch]$Decompress)
  Enable-MethodsTls12
  $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
  $req.Method = 'GET'
  $req.UserAgent = $Script:MethodsUserAgent
  $req.AllowAutoRedirect = $false
  $req.Timeout = $TimeoutSec * 1000
  $req.ReadWriteTimeout = $ReadWriteTimeoutSec * 1000
  if ($Decompress) { $req.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate }
  return $req.GetResponse()
}

function Invoke-HttpsRequest {
  <# GET mit selbst verfolgten Weiterleitungen (max. $Script:MaxRedirects): jede Station muss https:// sein, sonst
     Exception. Rueckgabe: @{ Response; Url } (Response offen, Aufrufer schliesst sie). #>
  param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 30, [int]$ReadWriteTimeoutSec = 60, [switch]$Decompress)
  $current = $Url
  for ($hop = 0; $hop -le $Script:MaxRedirects; $hop++) {
    if ($current -notmatch '^https://') { throw ('Weiterleitung auf eine Nicht-HTTPS-Adresse abgelehnt: {0}' -f $current) }
    $resp = Get-HttpResponseOnce -Url $current -TimeoutSec $TimeoutSec -ReadWriteTimeoutSec $ReadWriteTimeoutSec -Decompress:$Decompress
    $code = [int]$resp.StatusCode
    if ($code -lt 300 -or $code -ge 400) { return @{ Response = $resp; Url = $current } }
    $location = ''
    try { $location = [string]$resp.Headers['Location'] } catch { }
    try { $resp.Close() } catch { }
    if (-not $location) { throw ('Weiterleitung ohne Ziel ({0})' -f $code) }
    $current = (New-Object System.Uri ([System.Uri]$current), $location).AbsoluteUri
  }
  throw ('Zu viele Weiterleitungen (mehr als {0})' -f $Script:MaxRedirects)
}

function Invoke-FileDownload {
  <# Laedt eine Datei per HTTPS gestreamt nach <Destination>.part und benennt erst bei Erfolg um. Weiterleitungen nur
     auf https://. Bei Fehler/Abbruch wird die .part-Datei geloescht. Rueckgabe: @{ Ok; Reason }. #>
  param(
    [Parameter(Mandatory)][string]$Url,
    [Parameter(Mandatory)][string]$Destination,
    [int]$TimeoutSec = 1800,
    [scriptblock]$OnProgress
  )
  if ($Url -notmatch '^https://') { return @{ Ok = $false; Reason = 'Nur HTTPS-Downloads sind erlaubt' } }
  $Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
  $part = $Destination + '.part'
  $ok = $false; $reason = ''
  $resp = $null; $src = $null; $dst = $null
  try {
    $dir = Split-Path -Parent $Destination
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $resp = (Invoke-HttpsRequest -Url $Url -TimeoutSec ([Math]::Max(10, [Math]::Min($TimeoutSec, 120))) -ReadWriteTimeoutSec 60).Response
    $total = [long]$resp.ContentLength
    if ($total -gt 0) {
      $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Destination))
      $free = (New-Object System.IO.DriveInfo $root).AvailableFreeSpace
      if ($free -lt ($total + 100MB)) { $reason = ('Zu wenig Speicherplatz ({0:N0} MB frei, {1:N0} MB nötig)' -f ($free / 1MB), ($total / 1MB)); throw $reason }
    }
    $src = $resp.GetResponseStream()
    $dst = [System.IO.File]::Create($part)
    $buf = New-Object byte[] 81920
    $done = 0L; $last = -1
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (($n = $src.Read($buf, 0, $buf.Length)) -gt 0) {
      $dst.Write($buf, 0, $n)
      $done += $n
      if (Invoke-MainTick) { $reason = 'Abgebrochen'; throw $reason }
      if ($total -gt 0 -and $OnProgress) {
        $pct = [int][Math]::Floor($done * 100 / $total)
        if ($pct -ne $last) { $last = $pct; try { & $OnProgress $pct } catch { } }
      }
      if ($TimeoutSec -gt 0 -and $sw.Elapsed.TotalSeconds -gt $TimeoutSec) { $reason = 'Timeout beim Download'; throw $reason }
    }
    $dst.Dispose(); $dst = $null
    if ($total -gt 0 -and $done -ne $total) { $reason = ('Download unvollständig ({0} von {1} Bytes)' -f $done, $total); throw $reason }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
    [System.IO.File]::Move($part, $Destination)
    $ok = $true
  } catch {
    $e = $_.Exception
    while ($e -is [System.Management.Automation.MethodInvocationException] -and $null -ne $e.InnerException) { $e = $e.InnerException }
    if (-not $reason) { $reason = 'Download fehlgeschlagen: ' + $e.Message }
  } finally {
    if ($null -ne $dst) { try { $dst.Dispose() } catch { } }
    if ($null -ne $src) { try { $src.Dispose() } catch { } }
    if ($null -ne $resp) { try { $resp.Close() } catch { } }
    if (-not $ok) { try { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue } catch { } }
  }
  return @{ Ok = $ok; Reason = $reason }
}

function Get-WebText {
  # Laedt eine HTTPS-Seite als Text (Weiterleitungen nur auf https://). Wirft bei Fehlern.
  param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 30)
  if ($Url -notmatch '^https://') { throw 'Nur HTTPS ist erlaubt' }
  $resp = (Invoke-HttpsRequest -Url $Url -TimeoutSec $TimeoutSec -ReadWriteTimeoutSec $TimeoutSec -Decompress).Response
  try {
    $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
  } finally { try { $resp.Close() } catch { } }
}

# ---------------------------------------------------------------- Direktquellen

function Resolve-NvidiaAppUrl {
  # Sucht auf der Herstellerseite den aktuellen Link https://<...>.nvidia.com/...NVIDIA_app_v....exe (nur NVIDIA-Hosts)
  $page = 'https://www.nvidia.com/de-de/software/nvidia-app/'
  try { $html = Get-WebText -Url $page -TimeoutSec 30 } catch { return $null }
  $m = [regex]::Match([string]$html, 'https://(?:[a-z0-9-]+\.)*nvidia\.com/[^"''\s<>]*?NVIDIA_app_v[^"''\s<>/]*?\.exe', 'IgnoreCase')
  if ($m.Success) { return $m.Value }
  return $null
}

function Get-DirectSourceEntry {
  param([Parameter(Mandatory)]$Program)
  foreach ($k in @([string]$Program.Name, [string]$Program.WingetId, [string]$Program.Key)) {
    if ([string]::IsNullOrWhiteSpace($k)) { continue }
    $kk = $k.Trim().ToLowerInvariant()
    if ($Script:DirectSources.ContainsKey($kk)) { return $Script:DirectSources[$kk] }
  }
  return $null
}

function Test-HasDirectSource {
  # Ohne Netzwerk: gibt es eine Download-Moeglichkeit (Url im Programm oder Tabellen-Eintrag mit Url/Resolver)?
  param([Parameter(Mandatory)]$Program)
  if ([string]$Program.Url -match '^https://') { return $true }
  $e = Get-DirectSourceEntry -Program $Program
  return ($null -ne $e -and ($e.Url -or $e.Resolver))
}

function Resolve-DirectSource {
  <# @{ Url; Args; ManualUrl; ExpectedSigner } oder $null. Program.Url hat Vorrang vor der Tabelle (dann ohne
     ExpectedSigner: jede gueltige Signatur oder sha256). Ruft ggf. den Resolver (Netzwerk) auf. #>
  param([Parameter(Mandatory)]$Program)
  $entry = Get-DirectSourceEntry -Program $Program
  $url = [string]$Program.Url
  if ($url -notmatch '^https://') { $url = '' }
  if (-not $url -and $null -eq $entry) { return $null }

  $result = @{ Url = $null; Args = ''; ManualUrl = $null; ExpectedSigner = $null }
  if ($null -ne $entry) { $result.ManualUrl = $entry.ManualUrl }
  if ($url) {
    $result.Url = $url
    $result.Args = [string]$Program.Args
    if (-not $result.ManualUrl) { $result.ManualUrl = $url }
    return $result
  }
  $result.Args = [string]$entry.Args
  if ([string]$Program.Args) { $result.Args = [string]$Program.Args }
  $result.ExpectedSigner = $entry.ExpectedSigner
  if ($entry.Url) { $result.Url = [string]$entry.Url }
  elseif ($entry.Resolver) {
    $u = $null
    try { $u = & $entry.Resolver } catch { $u = $null }
    if ([string]$u -match '^https://') { $result.Url = [string]$u }
  }
  return $result
}

# ---------------------------------------------------------------- Methoden-Kette

function Test-ChocoGuessAllowed {
  # Aus Zahlen, Teilen unter 4 Zeichen und allgemeinen Woertern wird nie ein Paketname geraten.
  param([AllowNull()][AllowEmptyString()][string]$Name)
  if ([string]::IsNullOrEmpty($Name) -or $Name.Length -lt 4) { return $false }
  if ($Name -notmatch '[a-z]') { return $false }
  if ($Name -notmatch $Script:ChocoNamePattern) { return $false }
  return -not ($Script:ChocoGuessBlocklist -contains $Name)
}

function Get-ChocoPackageName {
  <# @{ Name; Guessed; Allowed } oder $null. ChocoId > ChocoMap[WingetId] > letzter ID-Teil > Name ohne Leerzeichen.
     Geratene Namen: Allowed=$false, wenn weder ID-Teil noch Name taugen (siehe Test-ChocoGuessAllowed); die
     Download-Phase benutzt sie dann nicht und prueft erlaubte zusaetzlich am Paket-Titel. #>
  param([Parameter(Mandatory)]$Program)
  $chocoId = ([string]$Program.ChocoId).Trim()
  $wid = ([string]$Program.WingetId).Trim()
  $name = ([string]$Program.Name).Trim()
  if ($chocoId) { $known = $chocoId }
  elseif ($wid -and $Script:ChocoMap.ContainsKey($wid)) { $known = $Script:ChocoMap[$wid] }
  else { $known = $null }
  if ($known) {
    if ($known -notmatch $Script:ChocoNamePattern) { return $null }
    return @{ Name = $known; Guessed = $false; Allowed = $true }
  }
  $fromName = ''
  if ($name -and $name -ne $wid) { $fromName = ($name -replace '\s', '').ToLowerInvariant() }
  $cands = @()
  if ($wid) { $cands += @($wid.Split('.') | Where-Object { $_ })[-1].ToLowerInvariant() }
  if ($fromName) { $cands += $fromName }
  foreach ($c in $cands) { if (Test-ChocoGuessAllowed $c) { return @{ Name = $c; Guessed = $true; Allowed = $true } } }
  foreach ($c in $cands) { if ($c -match $Script:ChocoNamePattern) { return @{ Name = $c; Guessed = $true; Allowed = $false } } }
  return $null
}

function ConvertTo-MatchKey {
  param([AllowNull()][AllowEmptyString()][string]$Text)
  return (([string]$Text).ToLowerInvariant() -replace '[^a-z0-9]', '')
}

function Test-ChocoTitleMatch {
  # Titel des Pakets passt zum Programmnamen: gleich oder einer enthaelt den anderen (kuerzerer mind. 4 Zeichen),
  # beide auf Kleinbuchstaben/Ziffern reduziert.
  param([AllowNull()][AllowEmptyString()][string]$Title, [AllowNull()][AllowEmptyString()][string]$ProgramName)
  $a = ConvertTo-MatchKey $Title
  $b = ConvertTo-MatchKey $ProgramName
  if (-not $a -or -not $b) { return $false }
  if ($a -eq $b) { return $true }
  if ($a.Length -le $b.Length) { $short = $a; $long = $b } else { $short = $b; $long = $a }
  return ($short.Length -ge 4 -and $long.Contains($short))
}

function Get-ChocoFeedEntry {
  <# Sucht das Paket mit genau diesem Namen in der offiziellen Chocolatey-Paketquelle (HTTPS).
     Rueckgabe: @{ Id; Title } oder $null (nicht gefunden oder offline). #>
  param([Parameter(Mandatory)][string]$Name)
  if ($Name -notmatch $Script:ChocoNamePattern) { return $null }
  $xml = $null
  try { $xml = Get-WebText -Url ("https://community.chocolatey.org/api/v2/FindPackagesById()?id='{0}'" -f $Name) -TimeoutSec 30 } catch { return $null }
  foreach ($part in ([string]$xml -split '<entry\b')) {
    $id = [regex]::Match($part, "Packages\(Id='([^']+)'")
    if (-not $id.Success -or $id.Groups[1].Value -ne $Name) { continue }
    $t = [regex]::Match($part, '<d:Title>([^<]*)</d:Title>')
    $title = ''
    if ($t.Success) { $title = [System.Net.WebUtility]::HtmlDecode($t.Groups[1].Value) }
    return @{ Id = $id.Groups[1].Value; Title = $title }
  }
  return $null
}

function Get-MethodChain {
  <# Reihenfolge der Methoden fuer ein Programm: winget, choco, direct (nur die moeglichen). Ohne Netzwerk.
     choco steht drin, sobald es einen Paketnamen-Kandidaten gibt; ob ein geratener Name wirklich benutzt wird
     (Allowed, Suche, Titel), entscheidet erst Invoke-MethodDownload. #>
  param([Parameter(Mandatory)]$Program, [AllowNull()][hashtable]$Tools)
  if ($null -eq $Tools) { $Tools = @{} }
  $chain = New-Object System.Collections.Generic.List[string]
  if ($Tools.Winget -and ([string]$Program.WingetId -or [string]$Program.Name)) { $chain.Add('winget') }
  if (($Tools.Choco -or $Tools.ChocoInstallable) -and $null -ne (Get-ChocoPackageName -Program $Program)) { $chain.Add('choco') }
  if (Test-HasDirectSource -Program $Program) { $chain.Add('direct') }
  return , ([string[]]$chain.ToArray())
}

function Test-ChocoPackageExists {
  <# Prueft, ob es genau dieses Chocolatey-Paket gibt: mit choco per "choco search <name> --exact --limit-output",
     ohne (noch nicht installiertes) choco ueber die offizielle Paketquelle per HTTPS. #>
  param([Parameter(Mandatory)][string]$Name, [AllowNull()][AllowEmptyString()][string]$ChocoPath)
  if ($Name -notmatch $Script:ChocoNamePattern) { return $false }
  if ($ChocoPath) {
    $r = Invoke-ProcessWithTimeout -FilePath $ChocoPath -Arguments ('search {0} --exact --limit-output' -f $Name) -TimeoutSec 120
    if ($null -eq $r -or $r.TimedOut) { return $false }
    foreach ($l in ([string]$r.Output -split "`r?`n")) {
      if (($l -split '\|')[0].Trim() -eq $Name) { return $true }
    }
    return $false
  }
  return ($null -ne (Get-ChocoFeedEntry -Name $Name))
}

function Resolve-WingetIdByName {
  # "winget show --name <Name> --exact" -> ID aus der Zeile "Found <Name> [<ID>]" (auch lokalisiert). $null, wenn nichts eindeutig passt.
  param([string]$Name, [string]$WingetPath)
  $clean = ([string]$Name).Replace('"', '').Trim()
  if (-not $clean) { return $null }
  $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments ('show --name "{0}" --exact --source winget --accept-source-agreements --disable-interactivity' -f $clean) -TimeoutSec 120
  if ($null -eq $r -or $r.TimedOut -or $r.ExitCode -ne 0) { return $null }
  foreach ($line in ([string]$r.Output -split "`r?`n")) {
    $m = [regex]::Match($line, '\[([A-Za-z0-9][\w.+-]*)\]\s*$')
    if ($m.Success) { return $m.Groups[1].Value }
  }
  return $null
}

function Get-WingetPackageInfo {
  <# Welchen Installer wuerde winget nehmen? Nur lesend ("winget show"), unabhaengig von der Sprache der Ausgabe.
     Rueckgabe: @{ ExitCode (-1: keine Antwort); Applicable (passender Installer vorhanden); Type (z. B. 'inno', 'nullsoft (zip)');
     HasDependencies }. Wirft nie. #>
  param([Parameter(Mandatory)][string]$WingetPath, [Parameter(Mandatory)][string]$PackageId, [ValidateSet('', 'machine', 'user')][string]$Scope = '')
  $info = @{ ExitCode = -1; Applicable = $false; Type = ''; HasDependencies = $false }
  $scopeArg = $(if ($Scope) { ' --scope ' + $Scope } else { '' })
  $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments ('show --id {0} --exact {1}{2} --accept-source-agreements --disable-interactivity' -f $PackageId, (Get-WingetSourceArgument -PackageId $PackageId), $scopeArg) -TimeoutSec 120
  if ($null -eq $r -or $r.TimedOut) { return $info }
  $out = [string]$r.Output
  if ([int]$r.ExitCode -eq 0 -and -not $out.Trim()) { return $info }   # Exit-Code 0 ohne Ausgabe ist keine Antwort
  $info.ExitCode = [int]$r.ExitCode
  # Der Abschnitt zum Installer steht am Ende: Typ-Zeile, SHA256-Zeile, danach ggf. Abhaengigkeiten als Liste
  $sha = [regex]::Match($out, '^\s+[^:\r\n]+:\s*[0-9a-fA-F]{64}\s*$', 'Multiline, RightToLeft')
  if ($info.ExitCode -ne 0 -or -not $sha.Success) { return $info }
  $info.Applicable = $true
  $type = [regex]::Match($out.Substring(0, $sha.Index), '^\s+[^:\r\n]+:\s*((?:exe|msi|wix|inno|nullsoft|burn|msix|appx|portable|zip|pwa|font)(?: \(zip\))?)\s*$', 'Multiline, RightToLeft')
  if ($type.Success) { $info.Type = $type.Groups[1].Value }
  $info.HasDependencies = $out.Substring($sha.Index + $sha.Length) -match '(?m)^\s+- '
  return $info
}

# ---------------------------------------------------------------- Download-Phase (Pool)

function ConvertTo-SafeFileName {
  param([AllowNull()][AllowEmptyString()][string]$Name)
  if (-not $Name) { return '' }
  $invalid = [System.IO.Path]::GetInvalidFileNameChars()
  $sb = New-Object System.Text.StringBuilder
  foreach ($ch in $Name.ToCharArray()) { if ($invalid -contains $ch) { [void]$sb.Append('_') } else { [void]$sb.Append($ch) } }
  $s = $sb.ToString().Trim().Trim('.')
  if ($s.Length -gt 80) { $s = $s.Substring(0, 80) }
  return $s
}

function New-DownloadResult {
  param([bool]$Ok, $Job = $null, [string]$Reason = '', [bool]$Retry = $false)
  return @{ Ok = $Ok; Job = $Job; Reason = $Reason; Retry = $Retry }
}

function New-InstallJob {
  param([string]$Key, [string]$Method, [string]$Kind, [string]$FilePath, [string]$Arguments, $SuccessCodes, [bool]$AsLimitedUser, [string]$PackageId, [string]$Scope)
  $codes = $Script:DefaultSuccess
  if ($null -ne $SuccessCodes -and @($SuccessCodes).Count -gt 0) { $codes = [int[]]@($SuccessCodes) }
  return @{
    Key = $Key; Method = $Method; Kind = $Kind; FilePath = $FilePath; Arguments = $Arguments
    SuccessCodes = $codes; AsLimitedUser = $AsLimitedUser; PackageId = $PackageId; Scope = $Scope
  }
}

function Initialize-MethodDir {
  # Leerer Arbeitsordner <WorkDir>\<Key>\<Methode> (Reste frueherer Versuche werden entfernt)
  param([string]$WorkDir, [string]$Key, [string]$Method)
  $safe = ConvertTo-SafeFileName $Key
  if (-not $safe) { $safe = 'programm' }
  $dir = Join-Path (Join-Path $WorkDir $safe) $Method
  if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Force | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }
  else { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  return $dir
}

function Invoke-WingetMethodDownload {
  param($Program, [hashtable]$Tools, [string]$WorkDir, $State, [string]$Key, [int]$TimeoutSec)
  $winget = [string]$Tools.Winget
  if (-not $winget) { return New-DownloadResult -Ok $false -Reason 'winget ist nicht verfügbar' }
  $id = ([string]$Program.WingetId).Trim()
  if (-not $id) {
    $id = Resolve-WingetIdByName -Name ([string]$Program.Name) -WingetPath $winget
    if (-not $id) { return New-DownloadResult -Ok $false -Reason ("winget: kein Paket mit dem Namen '{0}' gefunden" -f $Program.Name) }
    Write-Log -Message ("winget: '{0}' -> {1}" -f $Program.Name, $id)
  }
  if ($id -notmatch $Script:WingetIdPattern) { return New-DownloadResult -Ok $false -Reason ("Ungültige winget-ID '{0}'" -f $id) }
  $limited = (Test-NeedsLimitedUser -Program $Program -Manifest $null) -or ($Script:NonAdminPackages -contains $id)
  # Das Script laeuft als Admin: den Installer "fuer alle Benutzer" nehmen, wenn es einen gibt. Ohne Vorgabe waehlt winget den
  # fuer den einzelnen Benutzer; der liefe ohne Adminrechte, und Git oder IntelliJ oeffnen dann selbst eine Rechteabfrage.
  $scope = ''; $selfLoading = $false
  if (-not $limited) {
    $pkg = Get-WingetPackageInfo -WingetPath $winget -PackageId $id -Scope 'machine'
    if ($pkg.Applicable) { if ($pkg.Type -notmatch '^(msix|appx|portable)') { $scope = 'machine' } }
    elseif ($pkg.ExitCode -eq 0) { $pkg = Get-WingetPackageInfo -WingetPath $winget -PackageId $id }
    else {
      # Keine brauchbare Antwort: trotzdem verlangen; gibt es keinen, lädt die Schleife unten ohne Vorgabe
      Write-Log -Level Warn -Message ("winget show {0} ohne Ergebnis (Exit {1})" -f $id, $pkg.ExitCode)
      $scope = 'machine'
    }
    # Zip-Pakete und Pakete mit Abhaengigkeiten richtet nur "winget install" ein, und das laedt selbst: nicht doppelt laden
    $selfLoading = $pkg.Type -like '*(zip)' -or ($pkg.HasDependencies -and $scope)
  }
  $wingetInstall = New-InstallJob -Key $Key -Method 'winget' -Kind 'winget-install' -AsLimitedUser $limited -PackageId $id -Scope $scope

  if (-not $Tools.WingetCanDownload -or $selfLoading) {
    Write-Log -Message ("{0} wird per 'winget install' installiert ({1})" -f $id, $(if ($selfLoading) { 'Zip-Paket oder Abhängigkeiten' } else { 'winget zu alt zum Laden' }))
    Set-MethodProgress -State $State -Key $Key -Percent 100
    return New-DownloadResult -Ok $true -Job $wingetInstall
  }

  $dir = Initialize-MethodDir -WorkDir $WorkDir -Key $Key -Method 'winget'
  $progress = New-WingetProgressCallback -State $State -Key $Key
  while ($true) {
    $argLine = 'download --id {0} --exact {1} -d "{2}" --accept-source-agreements --accept-package-agreements --disable-interactivity' -f $id, (Get-WingetSourceArgument -PackageId $id), $dir
    if ($scope) { $argLine += ' --scope ' + $scope }
    Write-Log -Message ("winget {0}" -f $argLine)
    $r = Invoke-ProcessWithTimeout -FilePath $winget -Arguments $argLine -TimeoutSec $TimeoutSec -OnOutputLine $progress.OnLine -OnTick $progress.OnTick
    if (-not $scope -or $r.ExitCode -ne 0x8A150010) { break }
    $scope = ''; $wingetInstall.Scope = ''   # doch kein Installer fuer alle Benutzer
  }
  if ($r.TimedOut) { return New-DownloadResult -Ok $false -Reason 'Timeout beim Download (winget)' -Retry $true }
  if ($r.ExitCode -ne 0) {
    $info = Get-ExitCodeInfo -ExitCode $r.ExitCode
    if (@('NotFound', 'NoNetwork', 'DiskFull') -contains $info.Result) {
      return New-DownloadResult -Ok $false -Reason ('winget: ' + $info.Message) -Retry $info.Retry
    }
    # Download nicht moeglich (z. B. Store-Paket, Richtlinie): winget install versucht es selbst
    Write-Log -Level Warn -Message ("winget download {0}: {1} - weiter mit 'winget install'" -f $id, $info.Message)
    Set-MethodProgress -State $State -Key $Key -Percent 100
    return New-DownloadResult -Ok $true -Job $wingetInstall
  }

  # Manifest und Installer liegen oben im Ordner (gleicher Basisname). Unterordner = mitgeladene Abhaengigkeiten:
  # die installiert nur "winget install" mit, deshalb dann kein lokaler Job.
  $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
  $hasDeps = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue).Count -gt 0
  $yaml = $files | Where-Object { $_.Extension -eq '.yaml' -or $_.Extension -eq '.yml' } | Select-Object -First 1
  $others = @($files | Where-Object { @('.yaml', '.yml', '.part') -notcontains $_.Extension })
  $installer = $null
  if ($yaml) { $installer = $others | Where-Object { $_.BaseName -eq $yaml.BaseName } | Select-Object -First 1 }
  if (-not $installer) { $installer = $others | Sort-Object Length -Descending | Select-Object -First 1 }
  $cmd = $null
  if ($hasDeps) { Write-Log -Message ("{0}: Paket hat Abhängigkeiten" -f $id) }
  elseif ($yaml -and $installer) {
    $manifest = ConvertFrom-WingetManifest -Path $yaml.FullName
    $limited = $limited -or (Test-NeedsLimitedUser -Program $Program -Manifest $manifest)
    $cmd = Get-SilentInstallCommand -Manifest $manifest -InstallerPath $installer.FullName -ExtraArgs ([string]$Program.Args)
  }
  Set-MethodProgress -State $State -Key $Key -Percent 100
  if ($null -eq $cmd) {
    Write-Log -Message ("{0}: kein sicheres stilles Kommando aus dem Manifest - 'winget install'" -f $id)
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    $wingetInstall.AsLimitedUser = $limited
    return New-DownloadResult -Ok $true -Job $wingetInstall
  }
  # Ohne PackageId kein Rueckfall auf "winget install" - bei einem als "portable" getarnten Installer waere das ein falscher Erfolg
  if ([string]$manifest['InstallerType'] -eq 'portable') { $id = '' }
  $job = New-InstallJob -Key $Key -Method 'winget' -Kind 'local' -FilePath $cmd.FilePath -Arguments $cmd.Arguments -SuccessCodes $cmd.SuccessCodes -AsLimitedUser $limited -PackageId $id -Scope $scope
  return New-DownloadResult -Ok $true -Job $job
}

function Invoke-ChocoMethodDownload {
  param($Program, [hashtable]$Tools, [string]$Key, $State)
  if (-not ($Tools.Choco -or $Tools.ChocoInstallable)) { return New-DownloadResult -Ok $false -Reason 'Chocolatey ist nicht verfügbar' }
  $pkg = Get-ChocoPackageName -Program $Program
  if ($null -eq $pkg) { return New-DownloadResult -Ok $false -Reason 'Chocolatey: kein gültiger Paketname' }
  if ($pkg.Guessed) {
    # Geratener Name: nur spezifische Namen, das Paket muss existieren und sein Titel zum Programm passen
    if (-not $pkg.Allowed) { return New-DownloadResult -Ok $false -Reason ("Chocolatey: aus '{0}' wird kein Paketname geraten" -f $pkg.Name) }
    $notFound = New-DownloadResult -Ok $false -Reason ("Chocolatey: kein Paket '{0}' gefunden" -f $pkg.Name)
    if ($Tools.Choco -and -not (Test-ChocoPackageExists -Name $pkg.Name -ChocoPath ([string]$Tools.Choco))) { return $notFound }
    $entry = Get-ChocoFeedEntry -Name $pkg.Name
    if ($null -eq $entry) { return $notFound }
    if (-not (Test-ChocoTitleMatch -Title $entry.Title -ProgramName ([string]$Program.Name))) {
      return New-DownloadResult -Ok $false -Reason ("Chocolatey-Paket '{0}' ({1}) passt nicht zu '{2}'" -f $pkg.Name, $entry.Title, $Program.Name)
    }
  }
  Set-MethodProgress -State $State -Key $Key -Percent 100
  $job = New-InstallJob -Key $Key -Method 'choco' -Kind 'choco-install' -AsLimitedUser $false -PackageId $pkg.Name
  return New-DownloadResult -Ok $true -Job $job
}

function Get-FileNameFromUrl {
  param([string]$Url)
  $name = ''
  try { $name = [System.IO.Path]::GetFileName([Uri]::UnescapeDataString(([Uri]$Url).AbsolutePath)) } catch { }
  $name = ConvertTo-SafeFileName $name
  if (-not $name -or $name -notmatch '\.[A-Za-z0-9]{2,4}$') { $name = 'setup.exe' }
  return $name
}

function Get-FileTypeFromContent {
  # '.exe', '.msi' oder '.zip' anhand der ersten Bytes, sonst ''
  param([Parameter(Mandatory)][string]$Path)
  $b = New-Object byte[] 4
  $s = [System.IO.File]::OpenRead($Path)
  try { [void]$s.Read($b, 0, 4) } finally { $s.Dispose() }
  $hex = [BitConverter]::ToString($b)
  if ($hex -like '4D-5A-*') { return '.exe' }
  if ($hex -eq 'D0-CF-11-E0') { return '.msi' }
  if ($hex -eq '50-4B-03-04') { return '.zip' }
  return ''
}

function Invoke-DirectMethodDownload {
  param($Program, [string]$WorkDir, $State, [string]$Key, [int]$TimeoutSec)
  $src = Resolve-DirectSource -Program $Program
  if ($null -eq $src -or -not $src.Url) { return New-DownloadResult -Ok $false -Reason 'Kein Direktdownload verfügbar' }
  $dir = Initialize-MethodDir -WorkDir $WorkDir -Key $Key -Method 'direct'
  $dest = Join-Path $dir (Get-FileNameFromUrl -Url $src.Url)
  Write-Log -Message ("Direktdownload {0} -> {1}" -f $src.Url, $dest)
  $dl = Invoke-FileDownload -Url $src.Url -Destination $dest -TimeoutSec $TimeoutSec -OnProgress (New-PercentProgressCallback -State $State -Key $Key)
  if (-not $dl.Ok) { return New-DownloadResult -Ok $false -Reason $dl.Reason -Retry $true }
  if ([System.IO.Path]::GetFileName($dest) -eq 'setup.exe') {
    # Adressen wie ".../download/latest" verraten den Dateityp nicht - dann bestimmt ihn der Inhalt
    $type = Get-FileTypeFromContent -Path $dest
    if ($type -and $type -ne '.exe') {
      $renamed = [System.IO.Path]::ChangeExtension($dest, $type)
      Move-Item -LiteralPath $dest -Destination $renamed -Force
      $dest = $renamed
    }
  }
  $trust = Test-DownloadTrust -Path $dest -Sha256 ([string]$Program.Sha256) -ExpectedSigner ([string]$src.ExpectedSigner)
  if (-not $trust.Ok) {
    Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
    return New-DownloadResult -Ok $false -Reason ('Nicht vertrauenswürdig: ' + $trust.Reason)
  }
  Write-Log -Message ("{0}: {1}" -f $dest, $trust.Reason)

  $installer = $dest
  if ([System.IO.Path]::GetExtension($dest) -eq '.zip') {
    # nur mit sha256 moeglich (siehe Test-DownloadTrust): entpacken und den eindeutigen Installer nehmen
    $x = Join-Path $dir 'entpackt'
    $oldPref = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try { Expand-Archive -LiteralPath $dest -DestinationPath $x -Force -ErrorAction Stop } finally { $ProgressPreference = $oldPref }
    $cands = @(Get-ChildItem -LiteralPath $x -File -Recurse | Where-Object { $_.Extension -eq '.msi' -or $_.Extension -eq '.exe' })
    $pick = @($cands | Where-Object { $_.Extension -eq '.msi' })
    if ($pick.Count -ne 1) { $pick = @($cands | Where-Object { $_.Extension -eq '.exe' -and $_.BaseName -match '^(setup|install)' }) }
    if ($pick.Count -ne 1) { $pick = @($cands | Where-Object { $_.Extension -eq '.exe' }) }
    if ($pick.Count -ne 1) { return New-DownloadResult -Ok $false -Reason 'ZIP enthält keinen eindeutigen Installer' }
    $installer = $pick[0].FullName
  }

  $ext = [System.IO.Path]::GetExtension($installer).ToLowerInvariant()
  if ($ext -eq '.msi') {
    $file = 'msiexec.exe'
    $argLine = (@('/i', ('"{0}"' -f $installer), '/qn', '/norestart', [string]$src.Args) | Where-Object { $_ }) -join ' '
  } elseif ($ext -eq '.exe') {
    $file = $installer
    $argLine = [string]$src.Args
  } else {
    return New-DownloadResult -Ok $false -Reason ("Dateityp '{0}' wird nicht automatisch installiert" -f $ext)
  }
  Set-MethodProgress -State $State -Key $Key -Percent 100
  $limited = Test-NeedsLimitedUser -Program $Program -Manifest $null
  $job = New-InstallJob -Key $Key -Method 'direct' -Kind 'local' -FilePath $file -Arguments $argLine -SuccessCodes $Script:DefaultSuccess -AsLimitedUser $limited
  return New-DownloadResult -Ok $true -Job $job
}

function Invoke-MethodDownload {
  <# Download-Phase einer Methode (laeuft im Pool). Rueckgabe: @{ Ok; Job; Reason; Retry }.
     Job = @{ Key; Method; Kind = 'local'|'winget-install'|'choco-install'; FilePath; Arguments; SuccessCodes;
     AsLimitedUser; PackageId; Scope } fuer die Installations-Warteschlange. Fortschritt nach $State.Items[Key].Progress. #>
  param(
    [Parameter(Mandatory)]$Program,
    [Parameter(Mandatory)][ValidateSet('winget', 'choco', 'direct')][string]$Method,
    [AllowNull()][hashtable]$Tools,
    [Parameter(Mandatory)][string]$WorkDir,
    $State
  )
  if ($null -eq $Tools) { $Tools = @{} }
  $key = [string]$Program.Key
  if (-not $key) { $key = ([string]$Program.Name).ToLowerInvariant() }
  $timeout = 1800
  try { if ($null -ne $State -and $null -ne $State.Options -and $State.Options.DownloadTimeoutSec) { $timeout = [int]$State.Options.DownloadTimeoutSec } } catch { }
  try {
    switch ($Method) {
      'winget' { $res = Invoke-WingetMethodDownload -Program $Program -Tools $Tools -WorkDir $WorkDir -State $State -Key $key -TimeoutSec $timeout }
      'choco'  { $res = Invoke-ChocoMethodDownload -Program $Program -Tools $Tools -Key $key -State $State }
      'direct' { $res = Invoke-DirectMethodDownload -Program $Program -WorkDir $WorkDir -State $State -Key $key -TimeoutSec $timeout }
    }
    if (-not $res.Ok) { Write-Log -Level Warn -Message ("{0} via {1}: {2}" -f $key, $Method, $res.Reason) }
    return $res
  } catch {
    Write-Log -Level Error -Message ("{0} via {1}: {2}" -f $key, $Method, $_.Exception.Message)
    return New-DownloadResult -Ok $false -Reason ('Fehler: ' + $_.Exception.Message) -Retry $true
  }
}

# ---------------------------------------------------------------- Installations-Phase (seriell)

function Get-ChocoExe {
  param([hashtable]$Tools, [hashtable]$Job)
  if ($Tools.Choco) { return [string]$Tools.Choco }
  if ($Job.FilePath) { return [string]$Job.FilePath }
  $default = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
  if (Test-Path -LiteralPath $default) { return $default }
  return $null
}

function Invoke-InstallJob {
  <# Fuehrt einen Job aus der Warteschlange aus. Rueckgabe wie Get-ExitCodeInfo. Timeout -> Failed, Retry, 'Timeout'.
     Mit -State: Ladefortschritt von "winget install" im Item (und keine Frist, solange dabei Daten kommen). #>
  param(
    [Parameter(Mandatory)][hashtable]$Job,
    [AllowNull()][hashtable]$Tools,
    [int]$TimeoutSec = 1200,
    $State
  )
  if ($null -eq $Tools) { $Tools = @{} }
  $kind = [string]$Job.Kind
  try {
    $file = $null; $argLine = ''
    switch ($kind) {
      'local' {
        $file = [string]$Job.FilePath
        $argLine = [string]$Job.Arguments
      }
      'winget-install' {
        $file = [string]$Tools.Winget
        if (-not $file) { return New-ExitInfo -Result 'Failed' -Retry $false -Reboot $false -Message 'winget ist nicht verfügbar' -ExitCode -1 }
        $argLine = 'install --id {0} --exact {1} --silent --accept-source-agreements --accept-package-agreements --disable-interactivity' -f $Job.PackageId, (Get-WingetSourceArgument -PackageId ([string]$Job.PackageId))
        if ($Job.AsLimitedUser) { $argLine += ' --scope user' } elseif ($Job.Scope) { $argLine += ' --scope ' + $Job.Scope }
      }
      'choco-install' {
        $file = Get-ChocoExe -Tools $Tools -Job $Job
        if (-not $file) { return New-ExitInfo -Result 'Failed' -Retry $false -Reboot $false -Message 'Chocolatey ist nicht verfügbar' -ExitCode -1 }
        $argLine = 'install {0} -y --no-progress' -f $Job.PackageId
      }
      default { return New-ExitInfo -Result 'Failed' -Retry $false -Reboot $false -Message ("Unbekannte Job-Art '{0}'" -f $kind) -ExitCode -1 }
    }
    if (-not $file) { return New-ExitInfo -Result 'Failed' -Retry $false -Reboot $false -Message 'Kein Installer angegeben' -ExitCode -1 }

    $watch = @{}
    if ($kind -eq 'winget-install') {
      $progress = New-WingetProgressCallback -State $State -Key ([string]$Job.Key)
      $watch = @{ OnOutputLine = $progress.OnLine; OnTick = $progress.OnTick }
    }
    $asUser = [bool]$Job.AsLimitedUser
    for ($try = 1; $try -le 2; $try++) {
      Write-Log -Message ("Installiere {0} ({1}{2}): {3} {4}" -f $Job.Key, $kind, $(if ($asUser) { ', als Benutzer' } else { '' }), $file, $argLine)
      if ($asUser) { $r = Invoke-AsLimitedUser -FilePath $file -Arguments $argLine -TimeoutSec $TimeoutSec }
      else { $r = Invoke-ProcessWithTimeout -FilePath $file -Arguments $argLine -TimeoutSec $TimeoutSec @watch }
      # "winget install" mit unpassendem Bereich bzw. unpassenden Rechten: einmal andersherum, bevor die Methode als gescheitert gilt
      if ($kind -ne 'winget-install' -or $null -eq $r) { break }
      if ($r.ExitCode -eq 0x8A150010 -and $argLine -match ' --scope \w+$') { $argLine = $argLine -replace ' --scope \w+$', '' }
      elseif (-not $asUser -and $r.ExitCode -eq 0x8A150056) { $asUser = $true }
      else { break }
    }

    if ($null -eq $r -or ($null -eq $r.ExitCode -and -not $r.TimedOut)) {
      return New-ExitInfo -Result 'Failed' -Retry $true -Reboot $false -Message 'Kein Ergebnis vom Installer' -ExitCode -1
    }
    if ($r.TimedOut) {
      Write-Log -Level Warn -Message ("{0}: Timeout nach {1} s, Prozess beendet" -f $Job.Key, $TimeoutSec)
      return New-ExitInfo -Result 'Failed' -Retry $true -Reboot $false -Message 'Timeout' -ExitCode -1
    }
    $code = [int]$r.ExitCode
    $info = Get-ExitCodeInfo -ExitCode $code
    if ($info.Result -ne 'Success' -and $info.Result -ne 'AlreadyInstalled' -and (@($Job.SuccessCodes) -contains $code)) {
      $info = New-ExitInfo -Result 'Success' -Retry $false -Reboot $info.Reboot -Message ('Erfolgreich (Exit-Code {0})' -f $code) -ExitCode $code
    }
    $out = [string]$r.Output
    if ($kind -eq 'choco-install') {
      if ($code -ne 0 -and $out -match 'not found with the source') {
        $info = New-ExitInfo -Result 'NotFound' -Retry $false -Reboot $false -Message ("Chocolatey-Paket '{0}' nicht gefunden" -f $Job.PackageId) -ExitCode $code
      } elseif ($info.Result -eq 'Success' -and $out -match 'already installed') {
        $info = New-ExitInfo -Result 'AlreadyInstalled' -Retry $false -Reboot $info.Reboot -Message 'Bereits installiert' -ExitCode $code
      }
    }
    if ($info.Result -eq 'Failed' -and $code -eq -1) {
      $detail = [string]$r.Error
      if (-not $detail -and $kind -eq 'local') { $detail = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1) }
      if ($detail) { $info.Message = '{0} - {1}' -f $info.Message, $detail }
    }
    Write-Log -Level $(if ($info.Result -eq 'Success' -or $info.Result -eq 'AlreadyInstalled') { 'Info' } else { 'Warn' }) -Message ("{0}: {1} ({2})" -f $Job.Key, $info.Result, $info.Message)
    return $info
  } catch {
    Write-Log -Level Error -Message ("{0}: {1}" -f $Job.Key, $_.Exception.Message)
    return New-ExitInfo -Result 'Failed' -Retry $true -Reboot $false -Message ('Fehler: ' + $_.Exception.Message) -ExitCode -1
  }
}
