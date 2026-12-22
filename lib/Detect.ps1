# Detect.ps1 - Inventar, "schon installiert?", "Installer läuft gerade?"
# Wird per Dot-Sourcing geladen. Windows PowerShell 5.1. Eigenständig (keine Abhängigkeit zu Common.ps1).

function Invoke-ToolWithTimeout {
    # Startet ein Programm per System.Diagnostics.Process, liest stdout/stderr asynchron (kein Deadlock)
    # und beendet bei Zeitüberschreitung den ganzen Prozessbaum. Liefert @{ TimedOut; ExitCode; StdOut }.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$Arguments = '',
        [int]$TimeoutSec = 120
    )

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName               = $FilePath
    $psi.Arguments              = $Arguments
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $psi
    $result = [pscustomobject]@{ TimedOut = $false; ExitCode = $null; StdOut = '' }
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        [void]$proc.StandardError.ReadToEndAsync()   # nur leeren, sonst kann das Programm daran hängen bleiben
        $end = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, $TimeoutSec))
        $stop = $false
        while (-not ($exited = $proc.WaitForExit(200)) -and -not $stop -and [DateTime]::UtcNow -lt $end) {
            if ($Script:MainTick) { $stop = Invoke-MainTick }   # im Hauptthread: Anzeige läuft weiter, Strg+C wirkt
        }
        if ($exited) {
            $proc.WaitForExit()   # wartet, bis die Ausgabe-Streams vollständig sind
            $result.ExitCode = $proc.ExitCode
            [void]$outTask.Wait(5000)
            if ($outTask.IsCompleted) { $result.StdOut = [string]$outTask.Result }
        } else {
            $result.TimedOut = $true
            try { & "$env:WINDIR\System32\taskkill.exe" /T /F /PID $proc.Id 2>&1 | Out-Null } catch { }
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        }
    } catch {
        $result.TimedOut = $false
        $result.ExitCode = $null
    } finally {
        $proc.Dispose()
    }
    $result
}

function Get-InstalledInventory {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$WingetPath,
        [AllowNull()][AllowEmptyString()][string]$ChocoPath,
        [ValidateRange(1, 3600)][int]$ToolTimeoutSec = 120
    )

    $wingetIds = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $chocoIds  = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $arp       = New-Object 'Collections.Generic.List[string]'
    $appx      = New-Object 'Collections.Generic.List[string]'

    # --- winget export -> PackageIdentifier ---
    if (-not [string]::IsNullOrWhiteSpace($WingetPath) -and (Test-Path -LiteralPath $WingetPath -PathType Leaf)) {
        $tmp = Join-Path $env:TEMP ('winget_export_' + [guid]::NewGuid().ToString('N') + '.json')
        try {
            $r = Invoke-ToolWithTimeout -FilePath $WingetPath -Arguments ('export -o "{0}" --accept-source-agreements --disable-interactivity' -f $tmp) -TimeoutSec $ToolTimeoutSec
            if (-not $r.TimedOut -and (Test-Path -LiteralPath $tmp -PathType Leaf)) {
                $json = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($src in @($json.Sources)) {
                    foreach ($pkg in @($src.Packages)) {
                        if ($pkg -and $pkg.PackageIdentifier) { [void]$wingetIds.Add([string]$pkg.PackageIdentifier) }
                    }
                }
            }
        } catch {
            # winget kaputt/nicht nutzbar -> leere Menge
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    # --- Registry (ARP) ---
    $arpKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($key in $arpKeys) {
        try {
            foreach ($item in @(Get-ItemProperty -Path $key -ErrorAction SilentlyContinue)) {
                if ($null -eq $item) { continue }
                $dn = $item.DisplayName
                if ([string]::IsNullOrWhiteSpace($dn)) { continue }
                if ($item.SystemComponent -eq 1) { continue }
                $arp.Add(([string]$dn).Trim())
            }
        } catch { }
    }

    # --- Appx ---
    try {
        foreach ($p in @(Get-AppxPackage -ErrorAction SilentlyContinue)) {
            if ($p -and $p.Name) { $appx.Add([string]$p.Name) }
        }
    } catch { }

    # --- Chocolatey ---
    if (-not [string]::IsNullOrWhiteSpace($ChocoPath) -and (Test-Path -LiteralPath $ChocoPath -PathType Leaf)) {
        try {
            $listArgs = 'list --limit-output'
            # Choco 1.x listet ohne -l die Online-Quelle; ab 2.0 ist lokal Standard.
            $v = Invoke-ToolWithTimeout -FilePath $ChocoPath -Arguments '--version' -TimeoutSec $ToolTimeoutSec
            if (-not $v.TimedOut -and $v.StdOut -match '^\s*(\d+)\.' -and [int]$Matches[1] -lt 2) { $listArgs += ' -l' }
            $lr = Invoke-ToolWithTimeout -FilePath $ChocoPath -Arguments $listArgs -TimeoutSec $ToolTimeoutSec
            $lines = if ($lr.TimedOut) { @() } else { @($lr.StdOut -split '\r?\n') }
            foreach ($line in $lines) {
                $s = [string]$line
                if ($s -match '^([^|\s]+)\|') { [void]$chocoIds.Add($Matches[1]) }
            }
        } catch { }
    }

    [pscustomobject]@{
        WingetIds = $wingetIds
        ArpNames  = [string[]]@($arp | Sort-Object -Unique)
        AppxNames = [string[]]@($appx | Sort-Object -Unique)
        ChocoIds  = $chocoIds
    }
}

function Get-ProgramCoreName {
    # Kernname eines Programmnamens: alles ab " – " bzw. " - " und eine abschliessende Klammer (z. B. " (EU)")
    # entfernt, getrimmt. "VALORANT (EU) – bringt Riot Client mit" -> "VALORANT".
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $core = $Name.Trim()
    $core = ($core -split '\s[–-]\s', 2)[0]
    $core = [regex]::Replace($core, '\s*\([^()]*\)\s*$', '')
    return $core.Trim()
}

function Test-ProgramInstalled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Program,
        [Parameter(Mandatory)]$Inventory
    )

    $wid = [string]$Program.WingetId
    if ($wid -and $Inventory.WingetIds -and $Inventory.WingetIds.Contains($wid)) { return 'winget' }

    $cid = [string]$Program.ChocoId
    if ($cid -and $Inventory.ChocoIds -and $Inventory.ChocoIds.Contains($cid)) { return 'choco' }

    # Namensmuster: der volle Name und zusaetzlich der Kernname (ohne " (EU)" / " – Kommentar"), je mindestens 4 Zeichen
    $name = ([string]$Program.Name).Trim()
    $candidates = New-Object 'Collections.Generic.List[string]'
    if ($name.Length -ge 4) { $candidates.Add($name) }
    $core = Get-ProgramCoreName -Name $name
    if ($core.Length -ge 4 -and $core -ne $name) { $candidates.Add($core) }
    foreach ($cand in $candidates) {
        # Anzeigenamen: dahinter darf eine Version oder ein Zusatz stehen, aber kein längeres Wort ("Steam" ist nicht "SteamVR")
        $word = '^' + [regex]::Escape($cand) + '(?![\p{L}\p{N}])'
        foreach ($n in @($Inventory.ArpNames)) {
            if ($n -and ($n -match $word)) { return 'registry' }
        }
        $pattern = [Management.Automation.WildcardPattern]::Escape($cand) + '*'
        foreach ($n in @($Inventory.AppxNames)) {
            if ($n -and ($n -like $pattern)) { return 'appx' }
        }
    }
    return $null
}

function Get-InstallerProcessName {
    # Namen laufender Installer-Prozesse (winget, choco, *setup*, *install*) ohne eigenen Prozess und dessen Kinder.
    # Namen und Elternprozesse stammen aus EINEM Schnappschuss: Mit einer zweiten, späteren Prozessliste gälte ein
    # dazwischen gestartetes eigenes winget als fremde Installation. Nicht lesbar -> leere Liste (der MSI-Mutex bleibt).
    # -Process: optional vorgegebene Prozessliste (Objekte mit Id/ProcessName), v. a. für Tests.
    [CmdletBinding()]
    param($Process = $null)

    # Dauerhaft residente Systemprozesse, die den Windows Installer nicht für uns blockieren.
    $ignore = @('TrustedInstaller', 'TiWorker', 'InstallAgent', 'InstallAgentUserBroker')

    $exclude = New-Object 'Collections.Generic.HashSet[int]'
    [void]$exclude.Add([int]$PID)
    $all = @()
    try {
        $all = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name -ErrorAction Stop)
        $children = @{}
        foreach ($p in $all) {
            $pp = [int]$p.ParentProcessId
            if (-not $children.ContainsKey($pp)) { $children[$pp] = New-Object 'Collections.Generic.List[int]' }
            $children[$pp].Add([int]$p.ProcessId)
        }
        $queue = New-Object 'Collections.Generic.Queue[int]'
        $queue.Enqueue([int]$PID)
        while ($queue.Count -gt 0) {
            $cur = $queue.Dequeue()
            if ($children.ContainsKey($cur)) {
                foreach ($c in $children[$cur]) {
                    if ($exclude.Add($c)) { $queue.Enqueue($c) }
                }
            }
        }
    } catch { }

    $names = New-Object 'Collections.Generic.List[string]'
    if ($null -eq $Process) {
        $Process = @($all | ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; ProcessName = ([string]$_.Name -replace '\.exe$', '') } })
    }
    foreach ($proc in @($Process)) {
        if ($exclude.Contains([int]$proc.Id)) { continue }
        $n = [string]$proc.ProcessName
        if ($ignore -contains $n) { continue }
        if ($n -ieq 'winget' -or $n -ieq 'choco' -or $n -like '*setup*' -or $n -like '*install*') {
            if (-not $names.Contains($n)) { $names.Add($n) }
        }
    }
    $names.ToArray()
}

function Test-InstallerBusy {
    # Name dessen, was gerade installiert ('Windows Installer belegt' oder ein Prozessname), sonst $null.
    # -Ignore: Namen, die nicht mehr zählen (z. B. ein Dauerprozess, auf den schon vergeblich gewartet wurde).
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Ignore = @())

    $msi = 'Windows Installer belegt'
    if ($Ignore -notcontains $msi) {
        $mutex = $null
        try {
            if ([Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [Security.AccessControl.MutexRights]::Synchronize, [ref]$mutex)) { return $msi }
        } catch [UnauthorizedAccessException] {
            # Mutex existiert, ist aber nicht zugreifbar -> belegt
            return $msi
        } catch {
        } finally {
            if ($mutex) { $mutex.Dispose() }
        }
    }

    foreach ($n in @(Get-InstallerProcessName)) { if ($n -and $Ignore -notcontains $n) { return [string]$n } }
    return $null
}
