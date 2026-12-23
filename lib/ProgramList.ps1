# ProgramList.ps1 - Programmliste (Programme.ps1 oder eine Datei) parsen, zusammenführen, Fehlerliste schreiben.
# Wird per Dot-Sourcing geladen. Windows PowerShell 5.1.

$script:PL_IdPattern     = '^[A-Za-z0-9][\w.+-]*\.[\w.+-]+$'
$script:PL_StoreIdPattern = '^(9[A-Z0-9]{11}|XP[A-Z0-9]{12})$'   # Produkt-IDs aus dem Microsoft Store
$script:PL_KnownPrefixes = @('winget', 'choco', 'url', 'args', 'needs', 'sha256')

function ConvertFrom-ProgramLine {
    [CmdletBinding()]
    param([Parameter(Position = 0)][AllowEmptyString()][AllowNull()][string]$Line)

    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    $text = $Line.Trim()
    if ($text.StartsWith('#')) { return $null }

    # Kommentar ab "<Leerraum>#" abschneiden
    $comment = ''
    $m = [regex]::Match($text, '\s+#')
    if ($m.Success) {
        $comment = $text.Substring($m.Index + $m.Length).Trim()
        $text    = $text.Substring(0, $m.Index).TrimEnd()
    }
    if ($text -eq '') { return $null }

    $name = ''; $wingetId = ''; $chocoId = ''; $url = ''; $progArgs = ''; $sha = ''
    $needs = @()

    $segments = $text -split '\|'
    for ($i = 0; $i -lt $segments.Count; $i++) {
        $seg = $segments[$i].Trim()
        if ($seg -eq '') { continue }
        $pm = [regex]::Match($seg, '^([A-Za-z0-9]+):(.*)$')
        $prefix = ''; $value = ''
        if ($pm.Success) {
            $prefix = $pm.Groups[1].Value.ToLowerInvariant()
            $value  = $pm.Groups[2].Value.Trim()
        }
        if ($prefix -ne '' -and $script:PL_KnownPrefixes -contains $prefix) {
            switch ($prefix) {
                'winget' { $wingetId = $value }
                'choco'  { $chocoId  = $value }
                'url'    { if ($value -match '^https://\S+') { $url = $value } else { $url = '' } }
                'args'   { $progArgs = $value }
                'needs'  { $needs = @($value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) }
                'sha256' { $sha = $value }
            }
        }
        elseif ($i -eq 0) {
            # erstes Segment ohne bekanntes Präfix: winget-ID oder Name
            if ($seg -match $script:PL_IdPattern -or $seg -cmatch $script:PL_StoreIdPattern) { $wingetId = $seg } else { $name = $seg }
        }
        # übrige Segmente mit unbekanntem Präfix oder ohne Präfix: ignorieren
    }

    if ($name -eq '') { $name = $comment }
    if ($name -eq '') { if ($wingetId -ne '') { $name = $wingetId } else { $name = $chocoId } }

    if ($wingetId -ne '')   { $key = $wingetId.ToLowerInvariant() }
    elseif ($chocoId -ne '') { $key = $chocoId.ToLowerInvariant() }
    else                     { $key = $name.ToLowerInvariant() }
    if ($key -eq '') { return $null }

    return [pscustomobject]@{
        Key      = $key
        Name     = $name
        WingetId = $wingetId
        ChocoId  = $chocoId
        Url      = $url
        Args     = $progArgs
        Needs    = [string[]]$needs
        Sha256   = $sha
        Raw      = $Line.Trim()
        Category = ''
    }
}

function ConvertTo-ProgramList {
    # Zeilen -> Programme ohne Duplikate, in Listenreihenfolge. "# === Name ===" setzt die Kategorie der folgenden.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)

    $order    = New-Object System.Collections.Generic.List[string]
    $byKey    = @{}
    $category = ''

    foreach ($line in $Lines) {
        if ($line -match '^\s*#\s*={3,}\s*([^=\s].*?)\s*={3,}\s*$') { $category = $Matches[1]; continue }
        $p = ConvertFrom-ProgramLine -Line $line
        if ($null -eq $p) { continue }
        $p.Category = $category
        if (-not $p.Url -and $p.Raw -match '\|\s*url:\s*([^|\s]+)' -and (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
            Write-Log -Level Warn -Message ('{0}: Download-Adresse ignoriert, sie muss mit https:// beginnen: {1}' -f $p.Name, $Matches[1])
        }
        if (-not $byKey.ContainsKey($p.Key)) {
            $byKey[$p.Key] = $p
            [void]$order.Add($p.Key)
            continue
        }
        $e = $byKey[$p.Key]
        # Ein Name, der nur aus der ID abgeleitet wurde, darf durch einen echten Namen ersetzt werden.
        $eNameIsFallback = ($e.Name -eq $e.WingetId) -or ($e.Name -eq $e.ChocoId)
        $pNameIsFallback = ($p.Name -eq $p.WingetId) -or ($p.Name -eq $p.ChocoId)
        if ($eNameIsFallback -and -not $pNameIsFallback -and $p.Name -ne '') { $e.Name = $p.Name }
        foreach ($f in 'WingetId', 'ChocoId', 'Url', 'Args', 'Sha256') {
            if ([string]::IsNullOrEmpty($e.$f) -and -not [string]::IsNullOrEmpty($p.$f)) { $e.$f = $p.$f }
        }
        if ($e.Needs.Count -eq 0 -and $p.Needs.Count -gt 0) { $e.Needs = $p.Needs }
    }

    $result = @()
    foreach ($k in $order) { $result += $byKey[$k] }
    return $result
}

function Read-ProgramList {
    # Programme aus einer Datei (-ListFile, z. B. Programme_fehlgeschlagen.txt)
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    ConvertTo-ProgramList -Lines @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)
}

function Get-BuiltInPrograms {
    # Die feste Programmliste aus Programme.ps1
    ConvertTo-ProgramList -Lines @($Script:ProgrammListe -split '\r?\n')
}

function Export-FailedList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][pscustomobject[]]$Programs,
        [Parameter(Mandatory)][string]$Path
    )

    $out = New-Object System.Collections.Generic.List[string]
    [void]$out.Add('# Fehlgeschlagene Programme - ' + (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    [void]$out.Add('# Format wie in lib\Programme.ps1; diese Datei kann direkt als -ListFile verwendet werden.')

    foreach ($p in $Programs) {
        if ($null -eq $p) { continue }
        $name = ([string]$p.Name) -replace '\|', '-' -replace '\s+#', ' '
        $name = $name.Trim()
        $parts = @()
        $nameAsComment = $false
        if ($name -ne '') {
            if ($name -match $script:PL_IdPattern -and $name -ne $p.WingetId) { $nameAsComment = $true }
            elseif ($name -match '^[A-Za-z0-9]+:' ) { $nameAsComment = $true }
            else { $parts += $name }
        }
        if ($p.WingetId) { $parts += ('winget:' + $p.WingetId) }
        if ($p.ChocoId)  { $parts += ('choco:'  + $p.ChocoId) }
        if ($p.Url)      { $parts += ('url:'    + $p.Url) }
        if ($p.Args)     { $parts += ('args:'   + $p.Args) }
        if ($p.Needs -and @($p.Needs).Count -gt 0) { $parts += ('needs:' + (@($p.Needs) -join ',')) }
        if ($p.Sha256)   { $parts += ('sha256:' + $p.Sha256) }
        if ($parts.Count -eq 0) { continue }
        $line = $parts -join ' | '
        if ($nameAsComment) { $line += '  # ' + $name }
        [void]$out.Add($line)
    }

    [IO.File]::WriteAllLines($Path, $out.ToArray(), (New-Object System.Text.UTF8Encoding $false))
}