. "$PSScriptRoot\..\lib\Common.ps1"
. "$PSScriptRoot\..\lib\Methods.ps1"

# Gefälschte HTTP-Antwort für Tests ohne Netzwerk (Form wie HttpWebResponse, soweit Methods.ps1 sie benutzt)
function New-FakeResponse {
  param([int]$Status, [string]$Location = '', [byte[]]$Body = $null)
  $len = -1L
  if ($null -ne $Body) { $len = [long]$Body.Length }
  $o = [pscustomobject]@{ StatusCode = $Status; Headers = @{ Location = $Location }; ContentLength = $len; Body = $Body }
  $o | Add-Member -MemberType ScriptMethod -Name GetResponseStream -Value { New-Object System.IO.MemoryStream (, [byte[]]$this.Body) }
  $o | Add-Member -MemberType ScriptMethod -Name Close -Value { }
  return $o
}

# Eine auf jedem Windows/Runner vorhandene, von Microsoft signierte Datei fuer die Signatur-Tests (powershell.exe zuerst);
# $null, wenn kein Kandidat gueltig signiert ist -> die Tests melden dann "inconclusive" statt zu scheitern.
function Get-SignedTestExe {
  foreach ($f in @((Join-Path $PSHOME 'powershell.exe'), (Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'),
      (Join-Path $env:windir 'explorer.exe'), (Join-Path $env:windir 'System32\cmd.exe'))) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
    try {
      $s = Get-AuthenticodeSignature -LiteralPath $f -ErrorAction Stop
      if ([string]$s.Status -eq 'Valid' -and $s.SignerCertificate -and [string]$s.SignerCertificate.Subject -match 'Microsoft') { return $f }
    } catch { }
  }
  return $null
}
$script:SignedExe = Get-SignedTestExe

# ------------------------------------------------------------------ Tests aus dem Plan (wörtlich)

Describe 'Get-ExitCodeInfo' {
  It 'Erfolg'                   { (Get-ExitCodeInfo 0).Result | Should Be 'Success' }
  It '3010 = Erfolg + Neustart'  { $r = Get-ExitCodeInfo 3010; $r.Result | Should Be 'Success'; $r.Reboot | Should Be $true }
  It 'bereits installiert'      { (Get-ExitCodeInfo -1978335135).Result | Should Be 'AlreadyInstalled' }   # 0x8A150061
  It 'kein Paket gefunden'      { (Get-ExitCodeInfo -1978335212).Result | Should Be 'NotFound' }           # 0x8A150014
  It '1618 = belegt, Retry'     { $r = Get-ExitCodeInfo 1618; $r.Result | Should Be 'Busy'; $r.Retry | Should Be $true }
  It 'unbekannt = Failed + Hex' { (Get-ExitCodeInfo 5).Message | Should Match '0x' }
}
Describe 'ConvertFrom-WingetManifest + Get-SilentInstallCommand' {
  It 'inno mit Silent-Switch aus Installer-Ebene' {
    $y = Join-Path $TestDrive 'm.yaml'
    Set-Content $y -Encoding UTF8 -Value @('PackageIdentifier: Foo.Bar','InstallerType: exe','Installers:','- Architecture: x64','  InstallerType: inno','  InstallerSwitches:','    Silent: /VERYSILENT /NORESTART','  InstallerSuccessCodes:','  - 1','ManifestType: singleton')
    $m = ConvertFrom-WingetManifest -Path $y
    $m.InstallerType | Should Be 'inno'
    $c = Get-SilentInstallCommand -Manifest $m -InstallerPath 'C:\t\setup.exe' -ExtraArgs ''
    $c.Arguments | Should Be '/VERYSILENT /NORESTART'
    $c.SuccessCodes -contains 1 | Should Be $true
  }
  It 'msi über msiexec' { (Get-SilentInstallCommand -Manifest @{InstallerType='msi'} -InstallerPath 'C:\t\a.msi' -ExtraArgs '').FilePath | Should Be 'msiexec.exe' }
  It 'exe ohne Silent = Fallback'   { Get-SilentInstallCommand -Manifest @{InstallerType='exe'} -InstallerPath 'C:\t\a.exe' -ExtraArgs '' | Should BeNullOrEmpty }
  It 'zip = Fallback'               { Get-SilentInstallCommand -Manifest @{InstallerType='zip'} -InstallerPath 'C:\t\a.zip' -ExtraArgs '' | Should BeNullOrEmpty }
}
Describe 'Get-ProgressFromLine' {
  It 'Prozent'  { Get-ProgressFromLine '  ██████   45%' | Should Be 45 }
  It 'MB / MB'  { Get-ProgressFromLine '  ▒▒▒  12.5 MB / 50.0 MB' | Should Be 25 }
  It 'nichts'   { Get-ProgressFromLine 'Found Steam [Valve.Steam]' | Should BeNullOrEmpty }
}
Describe 'Test-WingetSupportsDownload' {
  It 'alt'  { Test-WingetSupportsDownload -Version ([version]'1.6.3482') | Should Be $false }
  It 'neu'  { Test-WingetSupportsDownload -Version ([version]'1.30.320') | Should Be $true }
}
Describe 'Get-MethodChain' {
  $tools = @{ Winget='C:\w.exe'; WingetCanDownload=$true; Choco=$null; ChocoInstallable=$true }
  It 'ID → winget, choco' { (Get-MethodChain -Program ([pscustomobject]@{WingetId='Foo.Bar';Name='Foo'}) -Tools $tools) -join ',' | Should Be 'winget,choco' }
  It 'mit url → direct am Ende' { (Get-MethodChain -Program ([pscustomobject]@{WingetId='Foo.Bar';Name='Foo';Url='https://x/y.exe'}) -Tools $tools) -join ',' | Should Be 'winget,choco,direct' }
  It 'ohne winget' { (Get-MethodChain -Program ([pscustomobject]@{WingetId='Foo.Bar';Name='Foo'}) -Tools @{Winget=$null;Choco=$null;ChocoInstallable=$false}) -join ',' | Should Be '' }
}
Describe 'Invoke-InstallJob Timeout' {
  It 'meldet Timeout statt zu hängen' {
    $job = @{ Key='t'; Method='direct'; Kind='local'; FilePath='powershell.exe'; Arguments='-NoProfile -Command Start-Sleep 30'; SuccessCodes=@(0); AsLimitedUser=$false }
    $r = Invoke-InstallJob -Job $job -Tools @{} -TimeoutSec 2
    $r.Result | Should Be 'Failed'; $r.Message | Should Be 'Timeout'
  }
}
Describe 'Test-DownloadTrust' {
  It 'zip ohne Hash wird abgelehnt' { $z = Join-Path $TestDrive 'a.zip'; Set-Content $z 'x'; (Test-DownloadTrust -Path $z -Sha256 $null).Ok | Should Be $false }
  It 'signierte exe ist ok' {
    if (-not $script:SignedExe) { Set-TestInconclusive -Message 'keine gueltig signierte Microsoft-Datei auf diesem System'; return }
    (Test-DownloadTrust -Path $script:SignedExe -Sha256 $null).Ok | Should Be $true
  }
}

# ------------------------------------------------------------------ Zusätzliche Tests

Describe 'Get-ExitCodeInfo – ganze Tabelle' {
  It 'Erfolg + Neustart: 0x8A150109, 1641, 0x8A15010B' {
    foreach ($c in @(0x8A150109, 1641, 0x8A15010B)) {
      $r = Get-ExitCodeInfo -ExitCode $c
      $r.Result | Should Be 'Success'; $r.Reboot | Should Be $true; $r.Retry | Should Be $false
    }
  }
  It 'bereits installiert: 0x8A15010D, 0x8A15002B, 0x8A15010E (Downgrade)' {
    foreach ($c in @(0x8A15010D, 0x8A15002B, 0x8A15010E)) { (Get-ExitCodeInfo $c).Result | Should Be 'AlreadyInstalled' }
  }
  It 'neuere Version bereits installiert: 1638 und 0x80070666 (VC++/.NET), auch vorzeichenlos' {
    foreach ($c in @(1638, 0x80070666, -2147023258, 2147944038, 2147944038L)) {
      $r = Get-ExitCodeInfo $c
      $r.Result | Should Be 'AlreadyInstalled'; $r.Retry | Should Be $false; $r.Reboot | Should Be $false
      $r.Message | Should Match 'Neuere Version'
    }
  }
  It 'Busy mit Retry: 0x8A150102, 0x8A150101, 0x8A150103, 0x8A150111' {
    foreach ($c in @(0x8A150102, 0x8A150101, 0x8A150103, 0x8A150111)) {
      $r = Get-ExitCodeInfo $c; $r.Result | Should Be 'Busy'; $r.Retry | Should Be $true
    }
  }
  It 'NoNetwork mit Retry: 0x8A150107, 0x8A150008' {
    foreach ($c in @(0x8A150107, 0x8A150008)) {
      $r = Get-ExitCodeInfo $c; $r.Result | Should Be 'NoNetwork'; $r.Retry | Should Be $true
    }
  }
  It 'Quelle oder Server nicht erreichbar: NoNetwork mit Retry und verstaendlicher Meldung (kein nackter Code)' {
    # 0x8A15000F Daten fehlen, 0x8A150012 Quelle fehlt, 0x8A150045/0x8A15004B nicht zu oeffnen, 0x8A15005E Zertifikat, WinINet 0x80072E..
    foreach ($c in @(0x8A15000F, 0x8A150012, 0x8A150045, 0x8A15004B, 0x8A15005E, 0x8A15002E, 0x8A150086, 0x80072EFD, 0x80072EE7, 0x80072EE2, 0x80072F8F)) {
      $r = Get-ExitCodeInfo $c
      $r.Result | Should Be 'NoNetwork'; $r.Retry | Should Be $true; $r.Message | Should Not Match '0x|Exit-Code'
    }
  }
  It 'kein passender Installer bzw. kein Manifest: NotFound ohne Retry (naechste Methode)' {
    foreach ($c in @(0x8A150010, 0x8A150016, 0x8A150017)) {
      $r = Get-ExitCodeInfo $c
      $r.Result | Should Be 'NotFound'; $r.Retry | Should Be $false; $r.Message | Should Not Match '0x|Exit-Code'
    }
  }
  It 'durch Wiederholen nicht loesbar: Failed ohne Retry' {
    # Sicherheitspruefung, Richtlinie, Vereinbarung, nicht als Admin, Download verboten, System nicht unterstuetzt
    foreach ($c in @(0x8A15002D, 0x8A15003A, 0x8A15010F, 0x8A150046, 0x8A150056, 0x8A15006C, 0x8A150113)) {
      $r = Get-ExitCodeInfo $c
      $r.Result | Should Be 'Failed'; $r.Retry | Should Be $false; $r.Message | Should Not Match '0x|Exit-Code'
    }
  }
  It 'Abhaengigkeit fehlt bzw. Dienst beschaeftigt: Retry' {
    foreach ($c in @(0x8A150104, 0x8A150110)) { $r = Get-ExitCodeInfo $c; $r.Result | Should Be 'Failed'; $r.Retry | Should Be $true; $r.Message | Should Match 'Abhängigkeit' }
    $r = Get-ExitCodeInfo 0x8A15006D; $r.Result | Should Be 'Busy'; $r.Retry | Should Be $true
  }
  It 'DiskFull: 0x8A150105' { (Get-ExitCodeInfo 0x8A150105).Result | Should Be 'DiskFull' }
  It 'Hash-Fehler: Failed mit Retry' {
    $r = Get-ExitCodeInfo 0x8A150011; $r.Result | Should Be 'Failed'; $r.Retry | Should Be $true; $r.Message | Should Match 'Hash'
  }
  It 'Abbruch: 1602, 0x8A15010C' {
    foreach ($c in @(1602, 0x8A15010C)) { $r = Get-ExitCodeInfo $c; $r.Result | Should Be 'Cancelled'; $r.Retry | Should Be $false }
  }
  It 'Neustart vor Installation: Failed + Reboot' {
    $r = Get-ExitCodeInfo 0x8A15010A
    $r.Result | Should Be 'Failed'; $r.Reboot | Should Be $true; $r.Message | Should Be 'Neustart vor Installation nötig'
  }
  It 'unbekannt: Failed, Retry, Meldung mit Dezimal- und Hexwert' {
    $r = Get-ExitCodeInfo 5
    $r.Result | Should Be 'Failed'; $r.Retry | Should Be $true; $r.Message | Should Be 'Exit-Code 5 (0x00000005)'
    (Get-ExitCodeInfo -1).Message | Should Be 'Exit-Code -1 (0xFFFFFFFF)'
  }
  It 'gescheiterter oder abgestuerzter Installer, HTTP-Fehler: Klartext statt nacktem Code, weiter mit Retry' {
    foreach ($p in @(
        @(1603, 'Installer meldet Fehler 1603'), @(0x8A150006, 'Installer ist gescheitert'), @(0x8A150001, 'Interner Fehler von winget'),
        @(-1073740791, 'Installer ist abgestürzt (0xC0000409)'), @(3221225477, 'Installer ist abgestürzt (0xC0000005)'),
        @(0x80190193, 'Server meldet HTTP-Fehler 403'), @(0x801901F7, 'Server meldet HTTP-Fehler 503'))) {
      $r = Get-ExitCodeInfo $p[0]
      $r.Result | Should Be 'Failed'; $r.Retry | Should Be $true; $r.Message | Should Be $p[1]
    }
  }
  It 'versteht auch die vorzeichenlose Schreibweise (2316632161 = 0x8A150061)' {
    (Get-ExitCodeInfo 2316632161).Result | Should Be 'AlreadyInstalled'
  }
  It 'liefert ein pscustomobject mit allen Feldern' {
    $r = Get-ExitCodeInfo 0
    $r | Should BeOfType [pscustomobject]
    $r.Retry | Should Be $false; $r.Reboot | Should Be $false
    [string]::IsNullOrEmpty($r.Message) | Should Be $false
  }
}

Describe 'ConvertFrom-WingetManifest – weitere Formen' {
  It 'liest Wurzel-Ebene, Flow-Liste und lässt Installer-Ebene gewinnen' {
    $y = Join-Path $TestDrive 'root.yaml'
    Set-Content $y -Encoding UTF8 -Value @(
      'PackageIdentifier: A.B', 'InstallerType: nullsoft', 'Scope: machine',
      'InstallerSwitches:', '  Silent: /S /quiet', '  SilentWithProgress: /S', '  Custom: /X',
      'InstallerSuccessCodes: [3, 4]',
      'Installers:', '- Architecture: x64', '  InstallerUrl: https://example.com/a.exe', '  Scope: user',
      '  ElevationRequirement: elevationProhibited', 'ManifestType: installer')
    $m = ConvertFrom-WingetManifest -Path $y
    $m.InstallerType | Should Be 'nullsoft'
    $m.Silent | Should Be '/S /quiet'
    $m.SilentWithProgress | Should Be '/S'
    $m.Custom | Should Be '/X'
    $m.Scope | Should Be 'user'
    $m.ElevationRequirement | Should Be 'elevationProhibited'
    ($m.InstallerSuccessCodes -join ',') | Should Be '3,4'
  }
  It 'entfernt Anführungszeichen, liest NestedInstallerType, ignoriert Localization und mehrzeilige Texte' {
    $y = Join-Path $TestDrive 'quoted.yaml'
    Set-Content $y -Encoding UTF8 -Value @(
      'PackageIdentifier: A.B',
      "ReleaseNotes: '- Zeile eins",
      '',
      "  InstallerType: falsch'",
      'Description: |-',
      '  InstallerType: auch falsch',
      'Localization:', '- PackageLocale: de-DE', '  InstallerType: nein',
      'Installers:', '- Architecture: x64', "  InstallerType: 'zip'", '  NestedInstallerType: "exe"',
      '  InstallerSwitches:', "    Silent: '/s'")
    $m = ConvertFrom-WingetManifest -Path $y
    $m.InstallerType | Should Be 'zip'
    $m.NestedInstallerType | Should Be 'exe'
    $m.Silent | Should Be '/s'
  }
  It 'Erfolgscodes als Liste auf Installer-Ebene sind [int[]]' {
    $y = Join-Path $TestDrive 'codes.yaml'
    Set-Content $y -Encoding UTF8 -Value @('Installers:', '- InstallerType: exe', '  InstallerSuccessCodes:', '  - 1', '  - -2147024891', '  InstallerSwitches:', '    Silent: /q')
    $m = ConvertFrom-WingetManifest -Path $y
    ,$m.InstallerSuccessCodes | Should BeOfType [int[]]
    ($m.InstallerSuccessCodes -join ',') | Should Be '1,-2147024891'
    $m.InstallerType | Should Be 'exe'
  }
  It 'unbekannte Struktur: keine Exception, fehlende Schlüssel' {
    $y = Join-Path $TestDrive 'junk.yaml'
    Set-Content $y -Encoding UTF8 -Value @('{ das ist: [kein', "`tyaml", '- - -', ':::')
    $m = ConvertFrom-WingetManifest -Path $y
    $m | Should BeOfType [hashtable]
    $m.ContainsKey('InstallerType') | Should Be $false
  }
  It 'fehlende Datei: leere Hashtable, keine Exception' {
    $m = ConvertFrom-WingetManifest -Path (Join-Path $TestDrive 'gibtsnicht.yaml')
    $m | Should BeOfType [hashtable]
    $m.Count | Should Be 0
  }
}

Describe 'Get-SilentInstallCommand – Typen' {
  It 'msi: msiexec mit Custom und Zusatzargumenten' {
    $c = Get-SilentInstallCommand -Manifest @{ InstallerType='msi'; Custom='ADDLOCAL=ALL' } -InstallerPath 'C:\t\a.msi' -ExtraArgs 'FOO=1'
    $c.Arguments | Should Be '/i "C:\t\a.msi" /qn /norestart ADDLOCAL=ALL FOO=1'
  }
  It 'wix wie msi' { (Get-SilentInstallCommand -Manifest @{InstallerType='wix'} -InstallerPath 'C:\t\a.msi' -ExtraArgs '').Arguments | Should Be '/i "C:\t\a.msi" /qn /norestart' }
  It 'Standard-Schalter für inno, nullsoft, burn' {
    (Get-SilentInstallCommand -Manifest @{InstallerType='inno'} -InstallerPath 'C:\t\a.exe' -ExtraArgs '').Arguments | Should Be '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    (Get-SilentInstallCommand -Manifest @{InstallerType='nullsoft'} -InstallerPath 'C:\t\a.exe' -ExtraArgs '').Arguments | Should Be '/S'
    (Get-SilentInstallCommand -Manifest @{InstallerType='burn'} -InstallerPath 'C:\t\a.exe' -ExtraArgs '').Arguments | Should Be '/quiet /norestart'
  }
  It 'exe mit Silent: Installer direkt, Zusatzargumente hinten' {
    $c = Get-SilentInstallCommand -Manifest @{InstallerType='exe'; Silent='/s'} -InstallerPath 'C:\t\a.exe' -ExtraArgs '/norestart'
    $c.FilePath | Should Be 'C:\t\a.exe'; $c.Arguments | Should Be '/s /norestart'
  }
  It 'Erfolgscodes: 0, 3010, 1641 plus Manifest' {
    $c = Get-SilentInstallCommand -Manifest @{InstallerType='nullsoft'; InstallerSuccessCodes=[int[]]@(7)} -InstallerPath 'C:\t\a.exe' -ExtraArgs ''
    ($c.SuccessCodes -join ',') | Should Be '0,3010,1641,7'
    ,$c.SuccessCodes | Should BeOfType [int[]]
  }
  It 'msix, appx, portable, unbekannt, leer = Fallback' {
    foreach ($t in 'msix', 'appx', 'portable', 'pwa', '') {
      Get-SilentInstallCommand -Manifest @{InstallerType=$t} -InstallerPath 'C:\t\a.exe' -ExtraArgs '' | Should BeNullOrEmpty
    }
    Get-SilentInstallCommand -Manifest @{} -InstallerPath 'C:\t\a.exe' -ExtraArgs '' | Should BeNullOrEmpty
  }
}

Describe 'Get-ProgressFromLine – Einheiten' {
  It 'GB / GB'  { Get-ProgressFromLine '1.0 GB / 2.0 GB' | Should Be 50 }
  It 'KB / MB'  { Get-ProgressFromLine '512 KB / 1.00 MB' | Should Be 50 }
  It 'Komma als Dezimaltrenner' { Get-ProgressFromLine '12,5 MB / 50,0 MB' | Should Be 25 }
  It 'begrenzt auf 100' { Get-ProgressFromLine '150%' | Should Be 100 }
  It 'leer' { Get-ProgressFromLine '' | Should BeNullOrEmpty }
}

Describe 'Get-DeliveryProgress (Stand laut Übermittlungsoptimierung)' {
  $u = 'https://a.example/x.exe'
  It 'nimmt den laufenden Download mit dieser Adresse' {
    Mock Get-DeliveryOptimizationStatus {
      [pscustomobject]@{ SourceURL = 'https://b.example/y.exe'; Status = 'Downloading'; TotalBytesDownloaded = 900; FileSize = 1000 }
      [pscustomobject]@{ SourceURL = 'https://a.example/x.exe'; Status = 'Downloading'; TotalBytesDownloaded = 250; FileSize = 1000 }
      [pscustomobject]@{ SourceURL = 'https://a.example/x.exe'; Status = 'Caching'; TotalBytesDownloaded = 1000; FileSize = 1000 }
    }
    $d = Get-DeliveryProgress -Url @('https://c.example/', $u)
    $d.Done | Should Be 250; $d.Total | Should Be 1000
  }
  It 'läuft keiner mehr, den fertigen' {
    Mock Get-DeliveryOptimizationStatus { [pscustomobject]@{ SourceURL = 'https://a.example/x.exe'; Status = 'Caching'; TotalBytesDownloaded = 1000; FileSize = 1000 } }
    (Get-DeliveryProgress -Url $u).Done | Should Be 1000
  }
  It 'fremde Adresse, unbekannte Größe oder Fehler: nichts' {
    Mock Get-DeliveryOptimizationStatus { [pscustomobject]@{ SourceURL = 'https://b.example/y.exe'; Status = 'Downloading'; TotalBytesDownloaded = 9; FileSize = 10 } }
    Get-DeliveryProgress -Url $u | Should BeNullOrEmpty
    Mock Get-DeliveryOptimizationStatus { [pscustomobject]@{ SourceURL = 'https://a.example/x.exe'; Status = 'Downloading'; TotalBytesDownloaded = 9; FileSize = 0 } }
    Get-DeliveryProgress -Url $u | Should BeNullOrEmpty
    Mock Get-DeliveryOptimizationStatus { throw 'Dienst aus' }
    Get-DeliveryProgress -Url $u | Should BeNullOrEmpty
  }
}

Describe 'New-WingetProgressCallback' {
  It 'merkt sich die Adresse aus der Ausgabe und trägt den Stand ein; $true nur bei neuen Daten' {
    $state = @{ Items = @{ 'foo.bar' = @{ Key = 'foo.bar'; Progress = 0 } } }
    $script:DoneBytes = 100
    Mock Get-DeliveryProgress { @{ Done = $script:DoneBytes; Total = 1000 } }
    $cb = New-WingetProgressCallback -State $state -Key 'foo.bar'
    & $cb.OnTick | Should Be $false   # Adresse noch unbekannt
    & $cb.OnLine 'https://a.example/x.exe wird heruntergeladen'
    & $cb.OnTick | Should Be $true
    $state.Items['foo.bar'].Progress | Should Be 10
    & $cb.OnTick | Should Be $false
    $script:DoneBytes = 500
    & $cb.OnTick | Should Be $true
    $state.Items['foo.bar'].Progress | Should Be 50
    Assert-MockCalled Get-DeliveryProgress -Scope It -Times 3 -Exactly -ParameterFilter { $Url -contains 'https://a.example/x.exe' }
  }
  It 'ohne State (z. B. in Tests) nur die Frist' {
    Mock Get-DeliveryProgress { @{ Done = 1; Total = 1000 } }
    $cb = New-WingetProgressCallback -State $null -Key 'foo.bar'
    & $cb.OnLine 'Downloading https://a.example/x.exe'
    & $cb.OnTick | Should Be $true
  }
}

Describe 'Get-WingetVersion' {
  It 'liest die Version aus --version' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "v1.30.320`r`n" } }
    Get-WingetVersion -WingetPath 'C:\w.exe' | Should Be ([version]'1.30.320')
  }
  It 'Vorschau-Version' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "v1.9.1763-preview`r`n" } }
    Get-WingetVersion -WingetPath 'C:\w.exe' | Should Be ([version]'1.9.1763')
  }
  It 'Fehler -> $null' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1; TimedOut = $false; Output = 'nicht gefunden' } }
    Get-WingetVersion -WingetPath 'C:\w.exe' | Should BeNullOrEmpty
  }
  It 'ohne Pfad -> $null' { Get-WingetVersion -WingetPath '' | Should BeNullOrEmpty }
}

Describe 'Test-WingetSupportsDownload – Grenzen' {
  It 'genau 1.8 reicht' { Test-WingetSupportsDownload -Version ([version]'1.8.0') | Should Be $true }
  It '1.7.x reicht nicht' { Test-WingetSupportsDownload -Version ([version]'1.7.11261') | Should Be $false }
  It 'ohne Version' { Test-WingetSupportsDownload -Version $null | Should Be $false }
}

Describe 'Test-NeedsLimitedUser' {
  $p = [pscustomobject]@{ WingetId = 'Foo.Bar'; Name = 'Foo' }
  It 'Spotify immer als Benutzer' { Test-NeedsLimitedUser -Program ([pscustomobject]@{ WingetId = 'Spotify.Spotify' }) -Manifest $null | Should Be $true }
  It 'Scope user' { Test-NeedsLimitedUser -Program $p -Manifest @{ Scope = 'user' } | Should Be $true }
  It 'elevationProhibited' { Test-NeedsLimitedUser -Program $p -Manifest @{ ElevationRequirement = 'elevationProhibited' } | Should Be $true }
  It 'normal' {
    Test-NeedsLimitedUser -Program $p -Manifest @{ Scope = 'machine'; ElevationRequirement = 'elevatesSelf' } | Should Be $false
    Test-NeedsLimitedUser -Program $p -Manifest $null | Should Be $false
  }
}

Describe 'Test-DownloadTrust – Hash und Signatur' {
  It 'richtiger sha256 ist ok (auch für zip)' {
    $z = Join-Path $TestDrive 'b.zip'; Set-Content $z 'inhalt'
    $h = (Get-FileHash $z -Algorithm SHA256).Hash.ToLowerInvariant()
    (Test-DownloadTrust -Path $z -Sha256 $h).Ok | Should Be $true
  }
  It 'falscher sha256 wird abgelehnt' {
    $f = Join-Path $TestDrive 'c.exe'; Set-Content $f 'inhalt'
    $r = Test-DownloadTrust -Path $f -Sha256 ('0' * 64)
    $r.Ok | Should Be $false; $r.Reason | Should Match 'SHA256'
  }
  It 'unsignierte exe wird abgelehnt' {
    $f = Join-Path $TestDrive 'd.exe'; Set-Content $f 'kein echtes programm'
    $r = Test-DownloadTrust -Path $f -Sha256 ''
    $r.Ok | Should Be $false; $r.Reason | Should Match 'Signatur'
  }
}

Describe 'Invoke-FileDownload' {
  It 'lehnt http ab, ohne etwas anzulegen' {
    $d = Join-Path $TestDrive 'x.exe'
    $r = Invoke-FileDownload -Url 'http://example.com/x.exe' -Destination $d -TimeoutSec 5
    $r.Ok | Should Be $false; $r.Reason | Should Match 'HTTPS'
    Test-Path $d | Should Be $false; Test-Path "$d.part" | Should Be $false
  }
  It 'Fehler beim Verbinden: Ok=$false, keine .part-Datei' {
    $d = Join-Path $TestDrive 'y.exe'
    $r = Invoke-FileDownload -Url 'https://host.invalid/y.exe' -Destination $d -TimeoutSec 10
    $r.Reason | Should Match '^Download fehlgeschlagen: .*host\.invalid'
    $r.Reason | Should Not Match 'GetResponse'   # nicht 'Ausnahme beim Aufrufen von "GetResponse" mit ...'
    $r.Ok | Should Be $false
    Test-Path $d | Should Be $false; Test-Path "$d.part" | Should Be $false
  }
}

Describe 'Resolve-DirectSource' {
  It 'Program.Url hat Vorrang vor der Tabelle' {
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'NVIDIA App'; Url = 'https://example.com/a.exe'; Args = '/S' })
    $r.Url | Should Be 'https://example.com/a.exe'; $r.Args | Should Be '/S'
    $r.ManualUrl | Should Be 'https://www.nvidia.com/de-de/software/nvidia-app/'
  }
  It 'nvidia app: Link von der Herstellerseite, Args -s' {
    Mock Get-WebText { '<a href="https://us.download.nvidia.com/nvapp/client/11.0.1.163/NVIDIA_app_v11.0.1.163.exe">Download</a>' }
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'NVIDIA App' })
    $r.Url | Should Be 'https://us.download.nvidia.com/nvapp/client/11.0.1.163/NVIDIA_app_v11.0.1.163.exe'
    $r.Args | Should Be '-s'
  }
  It 'nvidia app: Seite ohne Link -> nur ManualUrl' {
    Mock Get-WebText { '<html>nichts</html>' }
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'nvidia app' })
    $r.Url | Should BeNullOrEmpty
    $r.ManualUrl | Should Be 'https://www.nvidia.com/de-de/software/nvidia-app/'
  }
  It 'amd chipset: nur ManualUrl' {
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'AMD Chipset' })
    $r.Url | Should BeNullOrEmpty
    $r.ManualUrl | Should Be 'https://www.amd.com/de/support/download/drivers.html'
  }
  It 'realtek audio: Hinweis auf Mainboard-Hersteller' {
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'Realtek Audio' })
    $r.Url | Should BeNullOrEmpty
    $r.ManualUrl | Should Match 'Mainboard'
  }
  It 'unbekannt ohne Url -> $null' { Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'Gibts Nicht'; WingetId = 'Gibts.Nicht' }) | Should BeNullOrEmpty }
}

Describe 'Get-ChocoPackageName' {
  It 'ChocoId gewinnt' { $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Foo.Bar'; ChocoId = 'foo' }); $r.Name | Should Be 'foo'; $r.Guessed | Should Be $false }
  It 'ChocoMap für abweichende Namen' {
    $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Microsoft.VisualStudioCode' })
    $r.Name | Should Be 'vscode'; $r.Guessed | Should Be $false
    (Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Valve.Steam' })).Name | Should Be 'steam'
    (Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Discord.Discord' })).Name | Should Be 'discord'
  }
  It 'geraten: letzter ID-Teil bzw. Name ohne Leerzeichen' {
    $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Foo.BarBaz'; Name = 'Foo' }); $r.Name | Should Be 'barbaz'; $r.Guessed | Should Be $true
    $r = Get-ChocoPackageName -Program ([pscustomobject]@{ Name = 'Nur Ein Name' }); $r.Name | Should Be 'nureinname'; $r.Guessed | Should Be $true
  }
  It 'ungültige Zeichen -> kein Paketname' {
    Get-ChocoPackageName -Program ([pscustomobject]@{ Name = 'A & B "C"' }) | Should BeNullOrEmpty
    Get-ChocoPackageName -Program ([pscustomobject]@{ ChocoId = 'x y' }) | Should BeNullOrEmpty
  }
}

Describe 'Get-MethodChain – Fallback-Kette' {
  $tools = @{ Winget = 'C:\w.exe'; WingetCanDownload = $true; Choco = $null; ChocoInstallable = $true }
  It 'nur Name -> winget (Namenssuche), choco' { (Get-MethodChain -Program ([pscustomobject]@{ Name = 'Nur Ein Name' }) -Tools $tools) -join ',' | Should Be 'winget,choco' }
  It 'Tabellen-Eintrag mit Download -> direct' { (Get-MethodChain -Program ([pscustomobject]@{ Name = 'NVIDIA App' }) -Tools $tools) -join ',' | Should Be 'winget,choco,direct' }
  It 'Tabellen-Eintrag nur mit ManualUrl -> kein direct' { (Get-MethodChain -Program ([pscustomobject]@{ Name = 'AMD Chipset' }) -Tools $tools) -join ',' | Should Be 'winget,choco' }
  It 'nur choco vorhanden' { (Get-MethodChain -Program ([pscustomobject]@{ Name = 'X'; ChocoId = 'x' }) -Tools @{ Winget = $null; Choco = 'C:\c.exe'; ChocoInstallable = $false }) -join ',' | Should Be 'choco' }
  It 'ungültiger choco-Name -> kein choco' { (Get-MethodChain -Program ([pscustomobject]@{ Name = 'A & B' }) -Tools $tools) -join ',' | Should Be 'winget' }
  It 'liefert immer ein Array' { ,(Get-MethodChain -Program ([pscustomobject]@{ Name = 'X' }) -Tools @{}) | Should BeOfType [string[]] }
}

Describe 'Test-ChocoPackageExists' {
  It 'mit choco: choco search --exact --limit-output' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "steam|3.10.91`r`n" } }
    Test-ChocoPackageExists -Name 'steam' -ChocoPath 'C:\c.exe' | Should Be $true
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -ParameterFilter { $FilePath -eq 'C:\c.exe' -and $Arguments -eq 'search steam --exact --limit-output' }
  }
  It 'mit choco: anderes Paket zählt nicht' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "steam-client|1.0`r`n" } }
    Test-ChocoPackageExists -Name 'steam' -ChocoPath 'C:\c.exe' | Should Be $false
  }
  It 'ohne choco: Paketquelle per HTTPS' {
    Mock Get-WebText { "<feed><entry><id>https://community.chocolatey.org/api/v2/Packages(Id='steam',Version='1')</id></entry></feed>" }
    Test-ChocoPackageExists -Name 'steam' -ChocoPath $null | Should Be $true
    Assert-MockCalled Get-WebText -Scope It -Times 1 -ParameterFilter { $Url -like 'https://community.chocolatey.org/api/v2/FindPackagesById()*steam*' }
  }
  It 'ohne choco: leerer Feed' {
    Mock Get-WebText { '<feed></feed>' }
    Test-ChocoPackageExists -Name 'gibtsnicht' -ChocoPath $null | Should Be $false
  }
  It 'ohne choco: offline -> $false' {
    Mock Get-WebText { throw 'offline' }
    Test-ChocoPackageExists -Name 'steam' -ChocoPath $null | Should Be $false
  }
}

Describe 'Get-WingetSourceArgument (eine gestoerte Quelle darf die andere nicht mitreissen)' {
  It 'normale Paket-ID -> Quelle winget' {
    Get-WingetSourceArgument -PackageId '7zip.7zip' | Should Be '--source winget'
    Get-WingetSourceArgument -PackageId 'Microsoft.VCRedist.2015+.x64' | Should Be '--source winget'
  }
  It 'Store-ID (12 Zeichen mit 9 oder 14 Zeichen mit XP) -> Quelle msstore' {
    Get-WingetSourceArgument -PackageId '9NKSQGP7F2NH' | Should Be '--source msstore'
    Get-WingetSourceArgument -PackageId 'XP89DCGQ3K6VLD' | Should Be '--source msstore'
  }
}

Describe 'Get-WingetPackageInfo (winget show)' {
  $sha = 'f9a83be8f97b8989a223a15e4af234accd0842bacf7c126af5a3aae759785e48'
  function Get-TestShowOutput {
    param([string]$Type, [string[]]$After = @())
    return (@('Found Foo [Foo.Bar]', 'Version: 1', 'Release Notes:', '  - type: exe', 'Installer:', ('  Installer Type: ' + $Type),
        '  Installer Url: https://example.com/foo', ('  Installer SHA256: ' + $sha), '  Offline Distribution Supported: true') + $After) -join "`r`n"
  }
  It 'fragt nur lesend ab, mit fester Quelle und Bereich' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = (Get-TestShowOutput 'inno') } }
    $i = Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar' -Scope 'machine'
    $i.Applicable | Should Be $true; $i.Type | Should Be 'inno'; $i.HasDependencies | Should Be $false
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -Exactly -ParameterFilter {
      $Arguments -eq 'show --id Foo.Bar --exact --source winget --scope machine --accept-source-agreements --disable-interactivity'
    }
  }
  It 'erkennt Zip-Pakete und Abhängigkeiten' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = (Get-TestShowOutput 'nullsoft (zip)') } }
    (Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar').Type | Should Be 'nullsoft (zip)'
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = (Get-TestShowOutput 'wix' @('  Dependencies: ', '    - Package Dependencies: ', '        Microsoft.VCRedist.2015+.x64')) } }
    (Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar').HasDependencies | Should Be $true
  }
  It 'versteht auch die Ausgabe auf Deutsch' {
    $de = "Gefunden Foo [Foo.Bar]`r`nInstallationsprogramm:`r`n  Installertyp: burn`r`n  Installations-URL: https://example.com/a.exe`r`n  SHA256 des Installationsprogramms: $sha`r`n"
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = $de } }
    $i = Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar'
    $i.Applicable | Should Be $true; $i.Type | Should Be 'burn'
  }
  It 'kein passender Installer, unbekannte ID und Zeitüberschreitung' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "Found Foo [Foo.Bar]`r`nInstaller:`r`n  No applicable installer found; see logs for more details.`r`n" } }
    $i = Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar' -Scope 'machine'
    $i.Applicable | Should Be $false; $i.ExitCode | Should Be 0
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1978335212; TimedOut = $false; Output = 'No package found matching input criteria.' } }
    $i = Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar'
    $i.Applicable | Should Be $false; $i.ExitCode | Should Be -1978335212
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1; TimedOut = $true; Output = '' } }
    (Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar').Applicable | Should Be $false
  }
  It 'Exit-Code 0 ohne Ausgabe ist keine Antwort (nicht: "kein passender Installer")' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "`r`n" } }
    $i = Get-WingetPackageInfo -WingetPath 'C:\w.exe' -PackageId 'Foo.Bar' -Scope 'machine'
    $i.Applicable | Should Be $false; $i.ExitCode | Should Be -1
  }
}

Describe 'Invoke-MethodDownload – winget: Installer für alle Benutzer, Zip, getarnte Installer' {
  # winget nimmt ohne Vorgabe den Installer fuer den einzelnen Benutzer. Der laeuft ohne Adminrechte, und Git/IntelliJ
  # oeffnen dann selbst eine Rechteabfrage - mitten im unbeaufsichtigten Lauf.
  Mock Invoke-AsLimitedUser { throw 'darf im Download nicht laufen' }
  $prog = [pscustomobject]@{ Key = 'foo.bar'; Name = 'Foo'; WingetId = 'Foo.Bar'; ChocoId = ''; Url = ''; Args = ''; Sha256 = '' }
  $tools = @{ Winget = 'C:\w.exe'; WingetCanDownload = $true }
  $seen = New-Object System.Collections.ArrayList
  $yaml = @{ Lines = @() }
  Mock Invoke-ProcessWithTimeout {
    [void]$seen.Add($Arguments)
    if ($yaml.FailMachine -and $Arguments -match '--scope machine') { return @{ ExitCode = 0x8A150010; TimedOut = $false; Output = '' } }
    $dir = [regex]::Match($Arguments, '-d "([^"]+)"').Groups[1].Value
    Set-Content (Join-Path $dir 'App.yaml') -Encoding UTF8 -Value $yaml.Lines
    Set-Content (Join-Path $dir 'App.exe') -Value 'x'
    @{ ExitCode = 0; TimedOut = $false; Output = '' }
  }
  function New-TestInfo { param([bool]$Applicable, [string]$Type, [bool]$Deps) @{ ExitCode = 0; Applicable = $Applicable; Type = $Type; HasDependencies = $Deps } }

  It 'gibt es einen Installer für alle Benutzer, wird der geladen und als Admin gestartet' {
    $seen.Clear(); $yaml.Lines = @('Installers:', '- InstallerType: nullsoft', '  Scope: machine')
    Mock Get-WingetPackageInfo { New-TestInfo ($Scope -eq 'machine') 'nullsoft' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'local'; $r.Job.AsLimitedUser | Should Be $false; $r.Job.Scope | Should Be 'machine'
    $seen.Count | Should Be 1; $seen[0] | Should Match '^download --id Foo\.Bar .* --scope machine$'
  }
  It 'sonst der für den Benutzer, ohne Adminrechte' {
    $seen.Clear(); $yaml.Lines = @('Installers:', '- InstallerType: nullsoft', '  Scope: user')
    Mock Get-WingetPackageInfo { New-TestInfo ($Scope -ne 'machine') 'nullsoft' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'local'; $r.Job.AsLimitedUser | Should Be $true
    $seen.Count | Should Be 1; $seen[0] | Should Not Match '--scope'
  }
  It 'Store-Pakete (MSIX) werden nicht für alle Benutzer eingerichtet' {
    $seen.Clear(); $yaml.Lines = @('Installers:', '- InstallerType: msix')
    Mock Get-WingetPackageInfo { New-TestInfo $true 'msix' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'winget-install'; [string]$r.Job.Scope | Should Be ''
    $seen.Count | Should Be 1; $seen[0] | Should Not Match '--scope'
  }
  It 'passt der Installer doch nicht, ohne --scope noch einmal' {
    $seen.Clear(); $yaml.FailMachine = $true; $yaml.Lines = @('Installers:', '- InstallerType: inno')
    Mock Get-WingetPackageInfo { New-TestInfo $true 'inno' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $yaml.FailMachine = $false
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'local'; [string]$r.Job.Scope | Should Be ''
    $seen.Count | Should Be 2; $seen[1] | Should Not Match '--scope'
  }
  It 'bleibt die Abfrage ohne Antwort, trotzdem zuerst den für alle Benutzer verlangen' {
    $seen.Clear(); $yaml.Lines = @('Installers:', '- InstallerType: inno', '  Scope: machine')
    Mock Get-WingetPackageInfo { @{ ExitCode = -1; Applicable = $false; Type = ''; HasDependencies = $false } }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'local'; $r.Job.AsLimitedUser | Should Be $false; $r.Job.Scope | Should Be 'machine'
    $seen.Count | Should Be 1; $seen[0] | Should Match '--scope machine$'
    $seen.Clear(); $yaml.FailMachine = $true; $yaml.Lines = @('Installers:', '- InstallerType: inno', '  Scope: user')
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $yaml.FailMachine = $false
    $r.Ok | Should Be $true; [string]$r.Job.Scope | Should Be ''
    $seen.Count | Should Be 2; $seen[1] | Should Not Match '--scope'
  }
  It 'Zip-Pakete und Pakete mit Abhängigkeiten installiert winget selbst: nicht vorher schon laden' {
    $seen.Clear()
    Mock Get-WingetPackageInfo { New-TestInfo $true 'nullsoft (zip)' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'winget-install'; $r.Job.Scope | Should Be 'machine'
    Mock Get-WingetPackageInfo { New-TestInfo $true 'portable (zip)' $false }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'winget-install'; [string]$r.Job.Scope | Should Be ''
    Mock Get-WingetPackageInfo { New-TestInfo $true 'wix' $true }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'winget-install'; $r.Job.Scope | Should Be 'machine'
    $seen.Count | Should Be 0
  }
  It 'Roblox: als "portable" eingetragener Installer wird ausgeführt statt nur abgelegt, und zwar als Benutzer' {
    $seen.Clear(); $yaml.Lines = @('InstallerType: portable', 'InstallerSwitches:', '  Silent: -install -silent', 'Installers:', '- Architecture: x64',
      '  InstallerUrl: https://setup.rbxcdn.com/version-4ea8e85481e34f46-RobloxPlayerInstaller.exe')
    Mock Get-WingetPackageInfo { New-TestInfo $true 'portable' $false }
    $rb = [pscustomobject]@{ Key = 'roblox.roblox'; Name = 'Roblox'; WingetId = 'Roblox.Roblox'; Args = '' }
    $r = Invoke-MethodDownload -Program $rb -Method 'winget' -Tools $tools -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'local'; $r.Job.Arguments | Should Be '-install -silent'; $r.Job.AsLimitedUser | Should Be $true
    [string]$r.Job.PackageId | Should Be ''   # kein Rueckfall auf "winget install": das meldet Erfolg, ohne Roblox zu installieren
  }
  It 'echte portable Programme installiert weiter winget' {
    $m = @{ InstallerType = 'portable'; Silent = '/S'; InstallerUrl = 'https://example.com/tool.exe' }
    Get-SilentInstallCommand -Manifest $m -InstallerPath 'C:\t\tool.exe' | Should BeNullOrEmpty
    $m = @{ InstallerType = 'portable'; InstallerUrl = 'https://example.com/tool-setup.exe' }
    Get-SilentInstallCommand -Manifest $m -InstallerPath 'C:\t\tool.exe' | Should BeNullOrEmpty
  }
}

Describe 'Invoke-MethodDownload – winget' {
  Mock Invoke-AsLimitedUser { throw 'darf im Download nicht laufen' }
  Mock Get-WingetPackageInfo { @{ ExitCode = 0; Applicable = $false; Type = ''; HasDependencies = $false } }
  $prog = [pscustomobject]@{ Key = 'foo.bar'; Name = 'Foo'; WingetId = 'Foo.Bar'; ChocoId = ''; Url = ''; Args = ''; Sha256 = '' }

  It 'winget zu alt -> winget install über die Warteschlange, kein Download' {
    Mock Invoke-ProcessWithTimeout { throw 'darf nicht laufen' }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $false } -WorkDir $TestDrive -State $null
    $r.Ok | Should Be $true
    $r.Job.Kind | Should Be 'winget-install'
    $r.Job.PackageId | Should Be 'Foo.Bar'
    $r.Job.Key | Should Be 'foo.bar'; $r.Job.Method | Should Be 'winget'
    $r.Job.AsLimitedUser | Should Be $false
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 0 -Exactly
  }
  It 'Spotify -> Job als normaler Benutzer' {
    $sp = [pscustomobject]@{ Key = 'spotify.spotify'; Name = 'Spotify'; WingetId = 'Spotify.Spotify' }
    $r = Invoke-MethodDownload -Program $sp -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $false } -WorkDir $TestDrive
    $r.Job.AsLimitedUser | Should Be $true
  }
  It 'unbekannte ID -> Ok=$false ohne Retry (nächste Methode)' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1978335212; TimedOut = $false; Output = 'No package found matching input criteria.' } }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $false
    [string]::IsNullOrEmpty($r.Reason) | Should Be $false
  }
  It 'nur Name, nicht gefunden -> Ok=$false, Namenssuche per winget show' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1978335212; TimedOut = $false; Output = '' } }
    $n = [pscustomobject]@{ Key = 'nur ein name'; Name = 'Nur Ein Name'; WingetId = '' }
    $r = Invoke-MethodDownload -Program $n -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $false
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -Exactly -ParameterFilter { $Arguments -like 'show --name "Nur Ein Name" --exact*' }
  }
  It 'nur Name, gefunden -> ID aus "Found ... [ID]"' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "Found Google Chrome [Google.Chrome]`r`nVersion: 1`r`n" } }
    $n = [pscustomobject]@{ Key = 'google chrome'; Name = 'Google Chrome'; WingetId = '' }
    $r = Invoke-MethodDownload -Program $n -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $false } -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.PackageId | Should Be 'Google.Chrome'; $r.Job.Kind | Should Be 'winget-install'
  }
  It 'Download ok, inno -> lokaler Job, Fortschritt im State' {
    $probe = @{}
    $state = @{ Items = @{ 'foo.bar' = @{ Key = 'foo.bar'; Progress = 0 } } }
    Mock Invoke-ProcessWithTimeout {
      $dir = [regex]::Match($Arguments, '-d "([^"]+)"').Groups[1].Value
      Set-Content (Join-Path $dir 'Foo_1.0_Machine_X64_inno_en-US.yaml') -Encoding UTF8 -Value @('PackageIdentifier: Foo.Bar', 'Installers:', '- InstallerType: inno', '  InstallerSwitches:', '    Silent: /VERYSILENT /NORESTART', '  InstallerSuccessCodes:', '  - 1')
      Set-Content (Join-Path $dir 'Foo_1.0_Machine_X64_inno_en-US.exe') -Value 'x'
      if ($OnOutputLine) { & $OnOutputLine '  ▒▒▒  12.5 MB / 50.0 MB' }
      $probe.Progress = $state.Items['foo.bar'].Progress
      @{ ExitCode = 0; TimedOut = $false; Output = 'Installer downloaded' }
    }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive -State $state
    $r.Ok | Should Be $true
    $r.Job.Kind | Should Be 'local'
    $r.Job.FilePath | Should Match 'inno_en-US\.exe$'
    $r.Job.Arguments | Should Be '/VERYSILENT /NORESTART'
    $r.Job.SuccessCodes -contains 1 | Should Be $true
    $probe.Progress | Should Be 25
    $state.Items['foo.bar'].Progress | Should Be 100
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -ParameterFilter {
      $FilePath -eq 'C:\w.exe' -and $Arguments -like 'download --id Foo.Bar --exact --source winget -d "*" --accept-source-agreements --accept-package-agreements --disable-interactivity'
    }
  }
  It 'zeigt während des Ladens den Stand und verlängert dabei die Frist' {
    $probe = @{}
    $state = @{ Items = @{ 'foo.bar' = @{ Key = 'foo.bar'; Progress = 0 } } }
    Mock Get-DeliveryProgress { @{ Done = 400; Total = 1000 } }
    Mock Invoke-ProcessWithTimeout {
      & $OnOutputLine 'Downloading https://a.example/foo.exe'
      $probe.Alive = & $OnTick
      $probe.Progress = $state.Items['foo.bar'].Progress
      @{ ExitCode = -1978335212; TimedOut = $false; Output = '' }
    }
    [void](Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive -State $state)
    $probe.Alive | Should Be $true; $probe.Progress | Should Be 40
  }
  It 'Download ok, aber zip -> winget install' {
    Mock Invoke-ProcessWithTimeout {
      $dir = [regex]::Match($Arguments, '-d "([^"]+)"').Groups[1].Value
      Set-Content (Join-Path $dir 'a.yaml') -Encoding UTF8 -Value @('Installers:', '- InstallerType: zip', '  NestedInstallerType: portable')
      Set-Content (Join-Path $dir 'a.zip') -Value 'x'
      @{ ExitCode = 0; TimedOut = $false; Output = '' }
    }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'winget-install'; $r.Job.PackageId | Should Be 'Foo.Bar'
  }
  It 'mitgeladene Abhängigkeiten (Unterordner) -> winget install' {
    Mock Invoke-ProcessWithTimeout {
      $dir = [regex]::Match($Arguments, '-d "([^"]+)"').Groups[1].Value
      Set-Content (Join-Path $dir 'b.yaml') -Encoding UTF8 -Value @('Installers:', '- InstallerType: nullsoft')
      Set-Content (Join-Path $dir 'b.exe') -Value 'x'
      New-Item -ItemType Directory -Path (Join-Path $dir 'Dependencies') -Force | Out-Null
      Set-Content (Join-Path $dir 'Dependencies\vc.exe') -Value 'xxxxxxxxxxxxxxxxxxxx'
      @{ ExitCode = 0; TimedOut = $false; Output = '' }
    }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'winget-install'
  }
  It 'Installer passend zum Manifest-Namen, nicht die größte Datei' {
    Mock Invoke-ProcessWithTimeout {
      $dir = [regex]::Match($Arguments, '-d "([^"]+)"').Groups[1].Value
      Set-Content (Join-Path $dir 'App_1_x64_nullsoft.yaml') -Encoding UTF8 -Value @('Installers:', '- InstallerType: nullsoft')
      Set-Content (Join-Path $dir 'App_1_x64_nullsoft.exe') -Value 'x'
      Set-Content (Join-Path $dir 'zzz-gross.bin') -Value ('x' * 1000)
      @{ ExitCode = 0; TimedOut = $false; Output = '' }
    }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Job.Kind | Should Be 'local'; $r.Job.FilePath | Should Match 'App_1_x64_nullsoft\.exe$'; $r.Job.Arguments | Should Be '/S'
  }
  It 'anderer winget-Fehler beim Laden -> winget install versucht es' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1978335000; TimedOut = $false; Output = '' } }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'winget-install'
  }
  It 'Download hängt -> Ok=$false mit Retry' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1; TimedOut = $true; Output = '' } }
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = 'C:\w.exe'; WingetCanDownload = $true } -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $true; $r.Reason | Should Match 'Timeout'
  }
  It 'kein winget -> Ok=$false' {
    $r = Invoke-MethodDownload -Program $prog -Method 'winget' -Tools @{ Winget = $null } -WorkDir $TestDrive
    $r.Ok | Should Be $false
  }
}

Describe 'Invoke-MethodDownload – choco' {
  Mock Invoke-AsLimitedUser { throw 'darf im Download nicht laufen' }
  $tools = @{ Winget = $null; Choco = $null; ChocoInstallable = $true }
  It 'ChocoId -> choco-install ohne Suche' {
    Mock Test-ChocoPackageExists { throw 'darf nicht laufen' }
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'x'; Name = 'X'; ChocoId = 'xtool' }) -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'choco-install'; $r.Job.PackageId | Should Be 'xtool'
    Assert-MockCalled Test-ChocoPackageExists -Scope It -Times 0 -Exactly
  }
  It 'geratener Name wird nur benutzt, wenn die Paketquelle ihn mit passendem Titel findet' {
    Mock Get-ChocoFeedEntry { $null }
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'nur ein name'; Name = 'Nur Ein Name' }) -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $false
    Mock Get-ChocoFeedEntry { @{ Id = 'nureinname'; Title = 'Nur Ein Name' } }
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'nur ein name'; Name = 'Nur Ein Name' }) -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.PackageId | Should Be 'nureinname'
  }
}

Describe 'Chocolatey: geratene Namen absichern' {
  Mock Invoke-AsLimitedUser { throw 'darf im Download nicht laufen' }
  $tools = @{ Winget = $null; Choco = $null; ChocoInstallable = $true }
  It 'rät nie aus Zahlen, kurzen oder allgemeinen ID-Teilen' {
    foreach ($wid in 'RiotGames.Valorant.EU', 'Oracle.JDK.25', 'Python.Launcher', 'Foo.Bar.2015+', 'Foo.Tool.x64', 'Foo.Bar') {
      $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = $wid; Name = $wid })
      if ($null -ne $r) { $r.Allowed | Should Be $false }
    }
  }
  It 'erlaubt längere, spezifische ID-Teile' {
    $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Moonsworth.LunarClient'; Name = 'Lunar Client (Minecraft)' })
    $r.Name | Should Be 'lunarclient'; $r.Guessed | Should Be $true; $r.Allowed | Should Be $true
  }
  It 'unbrauchbarer ID-Teil: Name als Ersatz, wenn er taugt' {
    $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = 'Python.Launcher'; Name = 'Python Launcher' })
    $r.Name | Should Be 'pythonlauncher'; $r.Allowed | Should Be $true
  }
  It 'allgemeiner ID-Teil -> choco ohne Netzwerk abgelehnt' {
    Mock Get-ChocoFeedEntry { throw 'darf nicht laufen' }
    Mock Test-ChocoPackageExists { throw 'darf nicht laufen' }
    $p = [pscustomobject]@{ Key = 'riotgames.valorant.eu'; Name = 'VALORANT (EU) – bringt Riot Client + Vanguard mit'; WingetId = 'RiotGames.Valorant.EU' }
    $r = Invoke-MethodDownload -Program $p -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $false
    Assert-MockCalled Get-ChocoFeedEntry -Scope It -Times 0 -Exactly
  }
  It 'Titel passt nicht zum Programm -> kein choco' {
    Mock Get-ChocoFeedEntry { @{ Id = 'pythonlauncher'; Title = 'Devolutions Launcher' } }
    $p = [pscustomobject]@{ Key = 'python.launcher'; Name = 'Python Launcher'; WingetId = 'Python.Launcher' }
    $r = Invoke-MethodDownload -Program $p -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Reason | Should Match 'passt nicht'
  }
  It 'Titel passt -> choco-install' {
    Mock Get-ChocoFeedEntry { @{ Id = 'lunarclient'; Title = 'Lunar Client' } }
    $p = [pscustomobject]@{ Key = 'moonsworth.lunarclient'; Name = 'Lunar Client (Minecraft)'; WingetId = 'Moonsworth.LunarClient' }
    $r = Invoke-MethodDownload -Program $p -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.PackageId | Should Be 'lunarclient'
  }
  It 'mit choco: zusätzlich choco search, Titel aus der Paketquelle' {
    Mock Test-ChocoPackageExists { $false }
    Mock Get-ChocoFeedEntry { @{ Id = 'lunarclient'; Title = 'Lunar Client' } }
    $p = [pscustomobject]@{ Key = 'moonsworth.lunarclient'; Name = 'Lunar Client'; WingetId = 'Moonsworth.LunarClient' }
    $r = Invoke-MethodDownload -Program $p -Method 'choco' -Tools @{ Choco = 'C:\c.exe' } -WorkDir $TestDrive
    $r.Ok | Should Be $false
    Assert-MockCalled Test-ChocoPackageExists -Scope It -Times 1 -ParameterFilter { $Name -eq 'lunarclient' -and $ChocoPath -eq 'C:\c.exe' }
  }
  It 'ChocoMap-Treffer umgeht Suche und Titelprüfung' {
    Mock Get-ChocoFeedEntry { throw 'darf nicht laufen' }
    Mock Test-ChocoPackageExists { throw 'darf nicht laufen' }
    $p = [pscustomobject]@{ Key = 'spotify.spotify'; Name = 'Ganz anderer Name'; WingetId = 'Spotify.Spotify' }
    $r = Invoke-MethodDownload -Program $p -Method 'choco' -Tools $tools -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.PackageId | Should Be 'spotify'
    Assert-MockCalled Get-ChocoFeedEntry -Scope It -Times 0 -Exactly
  }
  It 'ChocoMap enthält bekannte Zuordnungen aus der Programmliste' {
    foreach ($pair in @(@('7zip.7zip', '7zip'), @('Git.Git', 'git'), @('Brave.Brave', 'brave'), @('Spotify.Spotify', 'spotify'),
        @('EpicGames.EpicGamesLauncher', 'epicgameslauncher'), @('Logitech.GHUB', 'lghub'), @('Mozilla.Firefox', 'firefox'),
        @('Google.Chrome', 'googlechrome'), @('Microsoft.PowerToys', 'powertoys'), @('Python.Python.3.12', 'python312'),
        @('OpenJS.NodeJS.LTS', 'nodejs-lts'), @('EclipseAdoptium.Temurin.25.JDK', 'temurin25'))) {
      $r = Get-ChocoPackageName -Program ([pscustomobject]@{ WingetId = $pair[0] })
      $r.Name | Should Be $pair[1]; $r.Guessed | Should Be $false
    }
  }
}

Describe 'Chocolatey: Titel und Paketquelle' {
  It 'Titelvergleich: gleich oder enthalten (ab 4 Zeichen)' {
    Test-ChocoTitleMatch -Title '7-Zip' -ProgramName '7-Zip' | Should Be $true
    Test-ChocoTitleMatch -Title 'Lunar Client' -ProgramName 'Lunar Client (Minecraft)' | Should Be $true
    Test-ChocoTitleMatch -Title 'Devolutions Launcher' -ProgramName 'Python Launcher' | Should Be $false
    Test-ChocoTitleMatch -Title 'EU' -ProgramName 'VALORANT (EU)' | Should Be $false
    Test-ChocoTitleMatch -Title '' -ProgramName 'X' | Should Be $false
  }
  It 'liest Id und Titel aus dem Feed' {
    Mock Get-WebText { "<feed><entry><id>https://community.chocolatey.org/api/v2/Packages(Id='steam',Version='1')</id><m:properties><d:Title>Steam &amp; Co</d:Title></m:properties></entry></feed>" }
    $e = Get-ChocoFeedEntry -Name 'steam'
    $e.Id | Should Be 'steam'; $e.Title | Should Be 'Steam & Co'
  }
  It 'anderes Paket im Feed zählt nicht' {
    Mock Get-WebText { "<feed><entry><id>https://community.chocolatey.org/api/v2/Packages(Id='steamcmd',Version='1')</id><d:Title>SteamCMD</d:Title></entry></feed>" }
    Get-ChocoFeedEntry -Name 'steam' | Should BeNullOrEmpty
  }
}

Describe 'HTTPS bei jeder Weiterleitung' {
  It 'folgt https-Weiterleitungen (auch relativ)' {
    Mock Get-HttpResponseOnce {
      switch ($Url) {
        'https://a.example/x' { New-FakeResponse -Status 302 -Location 'https://b.example/y' }
        'https://b.example/y' { New-FakeResponse -Status 301 -Location '/z' }
        'https://b.example/z' { New-FakeResponse -Status 200 -Body ([Text.Encoding]::UTF8.GetBytes('ok')) }
      }
    }
    $r = Invoke-HttpsRequest -Url 'https://a.example/x' -TimeoutSec 5
    $r.Url | Should Be 'https://b.example/z'
    [int]$r.Response.StatusCode | Should Be 200
  }
  It 'lehnt eine http-Weiterleitung ab' {
    Mock Get-HttpResponseOnce { New-FakeResponse -Status 302 -Location 'http://evil.example/x' }
    { Invoke-HttpsRequest -Url 'https://a.example/x' -TimeoutSec 5 } | Should Throw 'HTTPS'
  }
  It 'Get-WebText: http-Weiterleitung -> Fehler' {
    Mock Get-HttpResponseOnce { New-FakeResponse -Status 301 -Location 'http://evil.example/feed' }
    { Get-WebText -Url 'https://a.example/feed' } | Should Throw 'HTTPS'
  }
  It 'Get-WebText: liest Text über https-Weiterleitung' {
    Mock Get-HttpResponseOnce {
      if ($Url -eq 'https://a.example/p') { New-FakeResponse -Status 302 -Location 'https://cdn.example/p' }
      else { New-FakeResponse -Status 200 -Body ([Text.Encoding]::UTF8.GetBytes('hallo')) }
    }
    Get-WebText -Url 'https://a.example/p' | Should Be 'hallo'
  }
  It 'Invoke-FileDownload: http-Weiterleitung -> Ok=$false, keine Dateien' {
    Mock Get-HttpResponseOnce {
      if ($Url -eq 'https://a.example/f.exe') { New-FakeResponse -Status 302 -Location 'https://b.example/f.exe' }
      else { New-FakeResponse -Status 307 -Location 'http://evil.example/f.exe' }
    }
    $d = Join-Path $TestDrive 'f.exe'
    $r = Invoke-FileDownload -Url 'https://a.example/f.exe' -Destination $d -TimeoutSec 5
    $r.Ok | Should Be $false; $r.Reason | Should Match 'HTTPS'
    Test-Path $d | Should Be $false; Test-Path "$d.part" | Should Be $false
  }
  Context 'Abbruch im Hauptthread (Strg+C)' {
    It 'Invoke-FileDownload hört sofort auf, keine Dateien' {
      Mock Get-HttpResponseOnce { New-FakeResponse -Status 200 -Body ([byte[]](1..200)) }
      Mock Invoke-MainTick { $true }
      $d = Join-Path $TestDrive 'h.bin'
      $r = Invoke-FileDownload -Url 'https://a.example/h.bin' -Destination $d -TimeoutSec 5
      $r.Ok | Should Be $false; $r.Reason | Should Be 'Abgebrochen'
      Test-Path $d | Should Be $false; Test-Path "$d.part" | Should Be $false
    }
  }
  It 'Invoke-FileDownload: gestreamt, Fortschritt, erst am Ende umbenannt' {
    $body = [byte[]](1..200)
    Mock Get-HttpResponseOnce { New-FakeResponse -Status 200 -Body $body }
    $d = Join-Path $TestDrive 'g.bin'
    $seen = New-Object System.Collections.ArrayList
    $r = Invoke-FileDownload -Url 'https://a.example/g.bin' -Destination $d -TimeoutSec 5 -OnProgress { param($p) [void]$seen.Add($p) }
    $r.Ok | Should Be $true
    (Get-Item $d).Length | Should Be 200
    Test-Path "$d.part" | Should Be $false
    $seen[$seen.Count - 1] | Should Be 100
  }
  It 'zu viele Weiterleitungen -> Fehler' {
    Mock Get-HttpResponseOnce { New-FakeResponse -Status 302 -Location 'https://loop.example/x' }
    { Invoke-HttpsRequest -Url 'https://loop.example/x' -TimeoutSec 5 } | Should Throw 'Weiterleitungen'
  }
}

Describe 'Direktquellen: nur offizielle Hosts und erwarteter Signierer' {
  It 'NVIDIA-Link auf fremdem Host wird ignoriert' {
    Mock Get-WebText { '<a href="https://evil.example.com/NVIDIA_app_v11.0.1.163.exe">x</a> <a href="https://nvidia.com.evil.example/NVIDIA_app_v1.exe">y</a>' }
    (Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'NVIDIA App' })).Url | Should BeNullOrEmpty
  }
  It 'NVIDIA-Link auf *.nvidia.com wird genommen, mit ExpectedSigner' {
    Mock Get-WebText { '<a href="https://evil.example.com/NVIDIA_app_v9.exe">x</a> <a href="https://us.download.nvidia.com/nvapp/client/11.0.1.163/NVIDIA_app_v11.0.1.163.exe">y</a>' }
    $r = Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'NVIDIA App' })
    $r.Url | Should Be 'https://us.download.nvidia.com/nvapp/client/11.0.1.163/NVIDIA_app_v11.0.1.163.exe'
    $r.ExpectedSigner | Should Be 'NVIDIA'
  }
  It 'eigene url: ohne ExpectedSigner' {
    (Resolve-DirectSource -Program ([pscustomobject]@{ Name = 'NVIDIA App'; Url = 'https://example.com/a.exe' })).ExpectedSigner | Should BeNullOrEmpty
  }
  It 'Test-DownloadTrust prüft den erwarteten Signierer' {
    if (-not $script:SignedExe) { Set-TestInconclusive -Message 'keine gueltig signierte Microsoft-Datei auf diesem System'; return }
    (Test-DownloadTrust -Path $script:SignedExe -Sha256 '' -ExpectedSigner 'Microsoft').Ok | Should Be $true
    $r = Test-DownloadTrust -Path $script:SignedExe -Sha256 '' -ExpectedSigner 'NVIDIA'
    $r.Ok | Should Be $false; $r.Reason | Should Match 'NVIDIA'
  }
  It 'Tabellen-Download übergibt ExpectedSigner an die Prüfung' {
    Mock Get-WebText { '<a href="https://us.download.nvidia.com/nvapp/NVIDIA_app_v11.exe">y</a>' }
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'nvidia app'; Name = 'NVIDIA App' }) -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $true; $r.Job.Arguments | Should Be '-s'
    Assert-MockCalled Test-DownloadTrust -Scope It -Times 1 -Exactly -ParameterFilter { $ExpectedSigner -eq 'NVIDIA' }
  }
  It 'eigene url: Prüfung ohne ExpectedSigner' {
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'e'; Name = 'E'; Url = 'https://example.com/e.exe' }) -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $true
    Assert-MockCalled Test-DownloadTrust -Scope It -Times 1 -Exactly -ParameterFilter { [string]::IsNullOrEmpty($ExpectedSigner) }
  }
}

Describe 'Invoke-MethodDownload – direct' {
  Mock Invoke-AsLimitedUser { throw 'darf im Download nicht laufen' }
  It 'keine Quelle -> Ok=$false' {
    $r = Invoke-MethodDownload -Program ([pscustomobject]@{ Key = 'amd chipset'; Name = 'AMD Chipset' }) -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $false
  }
  It 'exe: Download + Prüfung -> lokaler Job mit Args aus dem Programm' {
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; if ($OnProgress) { & $OnProgress 40 }; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $state = @{ Items = @{ 't' = @{ Progress = 0 } } }
    $p = [pscustomobject]@{ Key = 't'; Name = 'T'; Url = 'https://example.com/dl/tool-setup.exe?x=1'; Args = '/S'; Sha256 = '' }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive -State $state
    $r.Ok | Should Be $true; $r.Job.Kind | Should Be 'local'
    $r.Job.FilePath | Should Match 'tool-setup\.exe$'
    $r.Job.Arguments | Should Be '/S'
    $state.Items['t'].Progress | Should Be 100
  }
  It 'msi automatisch über msiexec' {
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $p = [pscustomobject]@{ Key = 'm'; Name = 'M'; Url = 'https://example.com/a.msi'; Args = ''; Sha256 = '' }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Job.FilePath | Should Be 'msiexec.exe'
    $r.Job.Arguments | Should Match '^/i ".+a\.msi" /qn /norestart$'
  }
  It 'Adresse ohne Dateinamen (".../download/latest"): der Inhalt bestimmt den Typ' {
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $p = [pscustomobject]@{ Key = 'l'; Name = 'L'; Url = 'https://example.com/download/latest'; Args = ''; Sha256 = '' }
    Mock Invoke-FileDownload { [IO.File]::WriteAllBytes($Destination, [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1)); @{ Ok = $true; Reason = '' } }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Job.FilePath | Should Be 'msiexec.exe'
    $r.Job.Arguments | Should Match '^/i ".+\\setup\.msi" /qn /norestart$'
    Test-Path -LiteralPath ([regex]::Match($r.Job.Arguments, '"([^"]+)"').Groups[1].Value) | Should Be $true
    Mock Invoke-FileDownload { [IO.File]::WriteAllBytes($Destination, [byte[]](0x4D, 0x5A, 0x90, 0)); @{ Ok = $true; Reason = '' } }
    (Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive).Job.FilePath | Should Match '\\setup\.exe$'
  }
  It 'Signatur/Hash falsch -> Ok=$false, Datei gelöscht' {
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $false; Reason = 'Signatur ungültig' } }
    $p = [pscustomobject]@{ Key = 'u'; Name = 'U'; Url = 'https://example.com/u.exe'; Args = ''; Sha256 = '' }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Reason | Should Match 'Signatur'
    @(Get-ChildItem -Path $TestDrive -Recurse -Filter 'u.exe').Count | Should Be 0
  }
  It 'Download-Fehler -> Ok=$false mit Retry' {
    Mock Invoke-FileDownload { @{ Ok = $false; Reason = 'Verbindung abgebrochen' } }
    $p = [pscustomobject]@{ Key = 'v'; Name = 'V'; Url = 'https://example.com/v.exe' }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Retry | Should Be $true
  }
  It 'State ohne passendes Item stört nicht' {
    Mock Invoke-FileDownload { Set-Content $Destination 'x'; if ($OnProgress) { & $OnProgress 40 }; @{ Ok = $true; Reason = '' } }
    Mock Test-DownloadTrust { @{ Ok = $true; Reason = '' } }
    $p = [pscustomobject]@{ Key = 'w'; Name = 'W'; Url = 'https://example.com/w.exe' }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive -State @{ Items = @{} }
    $r.Ok | Should Be $true
  }
}

Describe 'Invoke-MethodDownload – direct zip (echte Hash-Prüfung)' {
  It 'zip mit sha256: entpacken und den Installer darin nehmen' {
    $src = Join-Path $TestDrive 'zipsrc'
    New-Item -ItemType Directory -Path $src -Force | Out-Null
    Set-Content (Join-Path $src 'Setup.exe') 'x'; Set-Content (Join-Path $src 'liesmich.txt') 'y'
    $zip = Join-Path $TestDrive 'paket.zip'
    Compress-Archive -Path "$src\*" -DestinationPath $zip -Force
    Mock Invoke-FileDownload { Copy-Item -LiteralPath $zip -Destination $Destination; @{ Ok = $true; Reason = '' } }
    $p = [pscustomobject]@{ Key = 'z'; Name = 'Z'; Url = 'https://example.com/paket.zip'; Args = '/quiet'; Sha256 = (Get-FileHash $zip -Algorithm SHA256).Hash }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $true
    $r.Job.FilePath | Should Match 'entpackt\\Setup\.exe$'
    $r.Job.Arguments | Should Be '/quiet'
  }
  It 'zip mit falschem sha256 wird abgelehnt' {
    $zip = Join-Path $TestDrive 'paket.zip'
    Mock Invoke-FileDownload { Copy-Item -LiteralPath $zip -Destination $Destination; @{ Ok = $true; Reason = '' } }
    $p = [pscustomobject]@{ Key = 'z2'; Name = 'Z2'; Url = 'https://example.com/paket.zip'; Sha256 = ('0' * 64) }
    $r = Invoke-MethodDownload -Program $p -Method 'direct' -Tools @{} -WorkDir $TestDrive
    $r.Ok | Should Be $false; $r.Reason | Should Match 'SHA256'
  }
}

Describe 'Invoke-InstallJob – Kommandos und Ergebnis' {
  Mock Invoke-AsLimitedUser { throw 'unerwartet' }
  $tools = @{ Winget = 'C:\w.exe'; Choco = 'C:\c.exe' }
  It 'local: Manifest-Erfolgscode zählt als Erfolg' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 1; TimedOut = $false; Output = '' } }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Method = 'winget'; Kind = 'local'; FilePath = 'C:\s.exe'; Arguments = '/S'; SuccessCodes = @(0, 3010, 1641, 1); AsLimitedUser = $false } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'Success'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -ParameterFilter { $FilePath -eq 'C:\s.exe' -and $Arguments -eq '/S' -and $TimeoutSec -eq 60 }
  }
  It 'local: 3010 = Erfolg mit Neustart' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 3010; TimedOut = $false; Output = '' } }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'local'; FilePath = 'C:\s.exe'; Arguments = ''; SuccessCodes = @(0, 3010, 1641); AsLimitedUser = $false } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'Success'; $r.Reboot | Should Be $true
  }
  It 'local als normaler Benutzer über Invoke-AsLimitedUser' {
    Mock Invoke-AsLimitedUser { @{ ExitCode = 0; TimedOut = $false } }
    Mock Invoke-ProcessWithTimeout { throw 'falscher Weg' }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'local'; FilePath = 'C:\s.exe'; Arguments = '/S'; SuccessCodes = @(0); AsLimitedUser = $true } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'Success'
    Assert-MockCalled Invoke-AsLimitedUser -Scope It -Times 1 -ParameterFilter { $FilePath -eq 'C:\s.exe' -and $Arguments -eq '/S' }
  }
  It 'winget-install: exaktes Kommando' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1978335135; TimedOut = $false; Output = '' } }
    $r = Invoke-InstallJob -Job @{ Key = 'foo.bar'; Method = 'winget'; Kind = 'winget-install'; PackageId = 'Foo.Bar'; AsLimitedUser = $false } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'AlreadyInstalled'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -ParameterFilter {
      $FilePath -eq 'C:\w.exe' -and $Arguments -eq 'install --id Foo.Bar --exact --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity'
    }
  }
  It 'winget-install: Stand beim Laden, Frist erst ohne neue Daten' {
    $probe = @{}
    $state = @{ Items = @{ 'foo.bar' = @{ Key = 'foo.bar'; Progress = 0 } } }
    Mock Get-DeliveryProgress { @{ Done = 700; Total = 1000 } }
    Mock Invoke-ProcessWithTimeout {
      & $OnOutputLine 'Downloading https://a.example/foo.zip'
      $probe.Alive = & $OnTick
      $probe.Progress = $state.Items['foo.bar'].Progress
      @{ ExitCode = 0; TimedOut = $false; Output = '' }
    }
    $r = Invoke-InstallJob -Job @{ Key = 'foo.bar'; Kind = 'winget-install'; PackageId = 'Foo.Bar'; AsLimitedUser = $false } -Tools $tools -TimeoutSec 60 -State $state
    $r.Result | Should Be 'Success'
    $probe.Alive | Should Be $true; $probe.Progress | Should Be 70
  }
  It 'winget-install als Benutzer: --scope user über Invoke-AsLimitedUser' {
    Mock Invoke-AsLimitedUser { @{ ExitCode = 0; TimedOut = $false } }
    Mock Invoke-ProcessWithTimeout { throw 'falscher Weg' }
    $r = Invoke-InstallJob -Job @{ Key = 'spotify.spotify'; Kind = 'winget-install'; PackageId = 'Spotify.Spotify'; AsLimitedUser = $true } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'Success'
    Assert-MockCalled Invoke-AsLimitedUser -Scope It -Times 1 -ParameterFilter { $FilePath -eq 'C:\w.exe' -and $Arguments -like 'install --id Spotify.Spotify --exact --source winget --silent * --scope user' }
  }
  It 'winget-install als Benutzer: kein Installer für --scope user -> genau einmal ohne diese Angabe' {
    $seen = New-Object System.Collections.ArrayList
    Mock Invoke-AsLimitedUser { [void]$seen.Add($Arguments); @{ ExitCode = $(if ($Arguments -match '--scope') { 0x8A150010 } else { 0 }); TimedOut = $false } }
    $job = @{ Key = 'foo.bar'; Kind = 'winget-install'; PackageId = 'Foo.Bar'; AsLimitedUser = $true }
    (Invoke-InstallJob -Job $job -Tools $tools -TimeoutSec 60).Result | Should Be 'Success'
    $seen.Count | Should Be 2
    $seen[1] | Should Be 'install --id Foo.Bar --exact --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity'
    Mock Invoke-AsLimitedUser { [void]$seen.Add($Arguments); @{ ExitCode = 0x8A150010; TimedOut = $false } }
    $seen.Clear()
    (Invoke-InstallJob -Job $job -Tools $tools -TimeoutSec 60).Result | Should Be 'NotFound'
    $seen.Count | Should Be 2
  }
  It 'winget-install für alle Benutzer: --scope machine, passt das nicht, einmal ohne' {
    $seen = New-Object System.Collections.ArrayList
    Mock Invoke-ProcessWithTimeout { [void]$seen.Add($Arguments); @{ ExitCode = $(if ($Arguments -match '--scope') { 0x8A150010 } else { 0 }); TimedOut = $false; Output = '' } }
    $job = @{ Key = 'foo.bar'; Kind = 'winget-install'; PackageId = 'Foo.Bar'; AsLimitedUser = $false; Scope = 'machine' }
    (Invoke-InstallJob -Job $job -Tools $tools -TimeoutSec 60).Result | Should Be 'Success'
    $seen.Count | Should Be 2
    $seen[0] | Should Match ' --disable-interactivity --scope machine$'
    $seen[1] | Should Not Match '--scope'
  }
  It 'winget-install: Installer verweigert Administratorrechte -> genau einmal als normaler Benutzer' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0x8A150056; TimedOut = $false; Output = '' } }
    Mock Invoke-AsLimitedUser { @{ ExitCode = 0; TimedOut = $false } }
    $job = @{ Key = 'foo.bar'; Kind = 'winget-install'; PackageId = 'Foo.Bar'; AsLimitedUser = $false }
    (Invoke-InstallJob -Job $job -Tools $tools -TimeoutSec 60).Result | Should Be 'Success'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -Exactly
    Assert-MockCalled Invoke-AsLimitedUser -Scope It -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'C:\w.exe' -and $Arguments -like 'install --id Foo.Bar *' }
  }
  It 'choco-install: exaktes Kommando' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = '' } }
    $r = Invoke-InstallJob -Job @{ Key = 'valve.steam'; Method = 'choco'; Kind = 'choco-install'; PackageId = 'steam'; AsLimitedUser = $false } -Tools $tools -TimeoutSec 60
    $r.Result | Should Be 'Success'
    Assert-MockCalled Invoke-ProcessWithTimeout -Scope It -Times 1 -ParameterFilter { $FilePath -eq 'C:\c.exe' -and $Arguments -eq 'install steam -y --no-progress' }
  }
  It 'choco-install: Paket nicht gefunden -> NotFound' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 1; TimedOut = $false; Output = "steamx not installed. The package was not found with the source(s) listed.`r`n" } }
    (Invoke-InstallJob -Job @{ Key = 'x'; Kind = 'choco-install'; PackageId = 'steamx' } -Tools $tools -TimeoutSec 60).Result | Should Be 'NotFound'
  }
  It 'choco-install: schon installiert -> AlreadyInstalled' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = 0; TimedOut = $false; Output = "steam v3.10 already installed.`r`n Use --force to reinstall`r`n" } }
    (Invoke-InstallJob -Job @{ Key = 'x'; Kind = 'choco-install'; PackageId = 'steam' } -Tools $tools -TimeoutSec 60).Result | Should Be 'AlreadyInstalled'
  }
  It 'Timeout auch über Invoke-AsLimitedUser' {
    Mock Invoke-AsLimitedUser { @{ ExitCode = -1; TimedOut = $true } }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'local'; FilePath = 'C:\s.exe'; Arguments = ''; SuccessCodes = @(0); AsLimitedUser = $true } -Tools $tools -TimeoutSec 5
    $r.Result | Should Be 'Failed'; $r.Retry | Should Be $true; $r.Message | Should Be 'Timeout'
  }
  It 'Installer startet nicht -> Failed mit Grund' {
    Mock Invoke-ProcessWithTimeout { @{ ExitCode = -1; TimedOut = $false; Output = 'Das System kann die angegebene Datei nicht finden' } }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'local'; FilePath = 'C:\fehlt.exe'; Arguments = ''; SuccessCodes = @(0); AsLimitedUser = $false } -Tools $tools -TimeoutSec 5
    $r.Result | Should Be 'Failed'; $r.Message | Should Match 'nicht finden'
  }
  It 'Ergebnis ohne Exit-Code ist kein Erfolg' {
    Mock Invoke-AsLimitedUser { @{ TimedOut = $false; Error = 'kaputt' } }
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'local'; FilePath = 'C:\s.exe'; Arguments = ''; SuccessCodes = @(0); AsLimitedUser = $true } -Tools $tools -TimeoutSec 5
    $r.Result | Should Be 'Failed'
  }
  It 'winget fehlt -> Failed ohne Retry' {
    $r = Invoke-InstallJob -Job @{ Key = 'a'; Kind = 'winget-install'; PackageId = 'Foo.Bar' } -Tools @{} -TimeoutSec 5
    $r.Result | Should Be 'Failed'; $r.Retry | Should Be $false
  }
}
