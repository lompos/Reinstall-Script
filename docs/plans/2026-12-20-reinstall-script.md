# Reinstall-Script – Umsetzungsplan

> **Für ausführende Agents:** Pflicht-Skill: superpowers:subagent-driven-development oder superpowers:executing-plans. Schritte mit Checkbox (`- [ ]`).

**Ziel:** `Start.bat` + `Install.ps1` installieren auf einem frischen Windows 10/11 alle Programme aus `programme.txt` – mit Phase 0 (Voraussetzungen), Fallback-Kette, parallelen Downloads, serieller Installations-Warteschlange und Live-Anzeige.

**Architektur:** `Install.ps1` ist der Einstieg (Parameter, Elevation, Ablauf). Die Logik liegt in kleinen Dateien unter `lib\`, die sowohl der Hauptthread als auch die Runspaces per Dot-Sourcing laden. Geteilter Zustand liegt in einer synchronisierten Hashtable; der Hauptthread zeichnet nur die Anzeige und verteilt Arbeit, Download-Runspaces (Pool, max. `-MaxParallel`) prüfen und laden, ein einziger Installations-Runspace arbeitet die Warteschlange ab.

**Tech Stack:** Windows PowerShell 5.1 (keine Zusatzmodule), Runspaces, winget, Chocolatey (nur bei Bedarf), Pester 3.4 (in Windows enthalten) für Tests.

**Spec:** `docs/design.md` (plus die ursprüngliche Vorgabe des Nutzers; Abweichung: keine Beispielliste, Eingabe ist die vorhandene `programme.txt`).

## Globale Vorgaben

- Kompatibel mit Windows PowerShell 5.1; kein Code, der PowerShell 7 braucht (`?.`, `??`, `-Parallel`, ternär).
- Alle `.ps1`-Dateien als **UTF-8 mit BOM** speichern (sonst liest PS 5.1 Umlaute falsch). `programme.txt` immer mit `-Encoding UTF8` lesen.
- `programme.txt` wird nie geschrieben oder verändert.
- Pfade relativ zu `$PSScriptRoot`, nie zum Arbeitsverzeichnis.
- Execution Policy nur per Prozess (`-ExecutionPolicy Bypass`), nie dauerhaft.
- Nur HTTPS-Quellen; Direktdownloads brauchen gültige Authenticode-Signatur oder angegebenen `sha256:`.
- Status-Texte exakt: `Wartend`, `Prüfe`, `Lädt herunter`, `Installiert gerade`, `Erfolgreich`, `Bereits installiert`, `Fehlgeschlagen`, `Wiederholung geplant`, zusätzlich `Manuell nötig` und `Geplant (DryRun)`.
- Methoden-Namen exakt: `winget`, `choco`, `direct`.
- Parameter: `-ListFile` (Standard `programme.txt`), `-MaxParallel` (5), `-Retries` (2), `-DryRun`, `-SkipPrereq`.
- `-DryRun` ändert nichts am System: keine Zeit-Synchronisation, keine Installation von winget/Choco, keine Downloads, keine Installer. Lesen (Registry, `winget list/export`) ist erlaubt; Log wird geschrieben.
- Kein Git-Repo im Ordner: keine Commit-Schritte.
- Tests: `Invoke-Pester -Script .\tests\<Datei>.Tests.ps1` (Pester-3-Syntax: `Should Be`, `Should BeNullOrEmpty`, `Mock`).

## Review-Fokus

1. **50+ Programme, kleines Konsolenfenster:** Anzeige darf nie über den Puffer schreiben (Exception); aktive und fehlgeschlagene Zeilen haben Vorrang, Rest als "… N weitere" zusammengefasst. → Test in Task 2.
2. **winget vorhanden, aber zu alt für `winget download` (< 1.8):** Paket läuft dann per `winget install` über die Installations-Warteschlange statt zu scheitern. → Test in Task 4.
3. **Eintrag nur als Name oder unbekannte ID:** Kette fällt sauber auf choco → direct → `Manuell nötig` durch, nichts hängt. → Test in Task 4.
4. **Installer hängt oder zeigt einen Dialog:** Timeout pro Programm beendet den Prozess(baum), Status `Fehlgeschlagen` mit Grund "Timeout", Rest läuft weiter. → Test in Task 4.
5. **Ctrl+C mitten im Download:** sauberer Abbruch, `.part`-Dateien und Temp-Ordner gelöscht, Cursor wieder sichtbar, Zusammenfassung geschrieben. → manuelle Prüfung in Task 7.

---

## Dateistruktur

| Datei | Verantwortung |
|---|---|
| `Start.bat` | Doppelklick-Start: Admin holen, `Install.ps1` mit Bypass starten, Argumente durchreichen |
| `Install.ps1` | Parameter, Elevation, Unblock, Einzelinstanz-Mutex, Ablauf der Phasen, Ctrl+C, Zusammenfassung |
| `lib\Common.ps1` | Log, Status-Konstanten, Hilfsfunktionen (Prozess mit Timeout starten, als normaler Benutzer ausführen) |
| `lib\ProgramList.ps1` | `programme.txt` parsen, Duplikate zusammenführen, Fehlerliste schreiben |
| `lib\Ui.ps1` | Zeilen formatieren, Farben, sichtbare Zeilen wählen, flackerfrei zeichnen |
| `lib\Detect.ps1` | Inventar (winget/Registry/Appx/Choco), "schon installiert?", "Installer läuft gerade?" |
| `lib\Prereq.ps1` | Phase-0-Prüfungen und Einrichtung |
| `lib\Methods.ps1` | Exit-Codes, winget/choco/direct laden+installieren, Manifest auswerten, Direktquellen-Tabelle |
| `lib\Engine.ps1` | Sync-Zustand, Runspace-Pool, Installations-Warteschlange, Batches, Wiederholungen |
| `tests\*.Tests.ps1` | Pester-Tests je lib-Datei |

Ausgaben zur Laufzeit: `logs\Install_yyyyMMdd_HHmmss.log`, `Programme_fehlgeschlagen.txt` (im Script-Ordner), Temp unter `$env:TEMP\ReinstallScript\<RunId>\`.

---

### Task 1: Programmliste parsen

**Files:** Create `lib\ProgramList.ps1`, `tests\ProgramList.Tests.ps1`

**Interfaces – Produces:**
- `ConvertFrom-ProgramLine -Line [string] -> [pscustomobject] | $null` mit Feldern `Key, Name, WingetId, ChocoId, Url, Args, Needs ([string[]]), Sha256, Raw`
- `Read-ProgramList -Path [string] -> [pscustomobject[]]` (Reihenfolge der Datei, Duplikate per `Key` zusammengeführt: spätere nicht-leere Felder füllen leere Felder)
- `Export-FailedList -Programs [pscustomobject[]] -Path [string]` schreibt je Programm eine Zeile in erweiterter Syntax (UTF-8), Kopfkommentar mit Datum
- `Key` = Kleinbuchstaben von `WingetId`, sonst `ChocoId`, sonst `Name`

Regeln: Kommentar hinter dem Eintrag wird ab `\s+#` abgeschnitten und – wenn kein Name angegeben – als `Name` benutzt. Ein Token ohne Leerzeichen mit Punkt (`^[A-Za-z0-9][\w.+-]*\.[\w.+-]+$`) gilt als winget-ID, sonst als Name. Präfixe: `winget:`, `choco:`, `url:`, `args:`, `needs:` (Komma-Liste), `sha256:`; unbekannte Präfixe werden ignoriert (Warnung ins Log ist optional). `url:` mit `http://` → Feld bleibt leer (nur HTTPS).

- [ ] **Step 1: Tests schreiben**

```powershell
Describe 'ConvertFrom-ProgramLine' {
  It 'ignoriert Leer- und Kommentarzeilen' {
    ConvertFrom-ProgramLine -Line '' | Should BeNullOrEmpty
    ConvertFrom-ProgramLine -Line '   # Gaming' | Should BeNullOrEmpty
  }
  It 'liest ID mit Kommentar als Name' {
    $p = ConvertFrom-ProgramLine -Line 'Valve.Steam                         # Steam'
    $p.WingetId | Should Be 'Valve.Steam'; $p.Name | Should Be 'Steam'; $p.Key | Should Be 'valve.steam'
  }
  It 'erkennt IDs mit Plus' { (ConvertFrom-ProgramLine -Line 'Microsoft.VCRedist.2015+.x64').WingetId | Should Be 'Microsoft.VCRedist.2015+.x64' }
  It 'liest reinen Namen' {
    $p = ConvertFrom-ProgramLine -Line 'Google Chrome'
    $p.WingetId | Should BeNullOrEmpty; $p.Name | Should Be 'Google Chrome'; $p.Key | Should Be 'google chrome'
  }
  It 'liest erweiterte Syntax' {
    $p = ConvertFrom-ProgramLine -Line 'Tool X | winget:Foo.Bar | choco:toolx | url:https://example.com/x.exe | args:/S | needs:vcredist,dotnet8 | sha256:ABC'
    $p.Name | Should Be 'Tool X'; $p.WingetId | Should Be 'Foo.Bar'; $p.ChocoId | Should Be 'toolx'
    $p.Url | Should Be 'https://example.com/x.exe'; $p.Args | Should Be '/S'
    $p.Needs -join ',' | Should Be 'vcredist,dotnet8'; $p.Sha256 | Should Be 'ABC'
  }
  It 'verwirft http-URLs' { (ConvertFrom-ProgramLine -Line 'X | url:http://example.com/x.exe').Url | Should BeNullOrEmpty }
}
Describe 'Read-ProgramList' {
  It 'führt Duplikate zusammen und liest Umlaute' {
    $f = Join-Path $TestDrive 'p.txt'
    [IO.File]::WriteAllText($f, "7zip.7zip # 7-Zip`r`n7ZIP.7zip | choco:7zip`r`nOracle.JavaRuntimeEnvironment # Java für alte Spiele", (New-Object Text.UTF8Encoding $false))
    $list = @(Read-ProgramList -Path $f)
    $list.Count | Should Be 2
    $list[0].ChocoId | Should Be '7zip'
    $list[1].Name | Should Be 'Java für alte Spiele'
  }
}
Describe 'Export-FailedList' {
  It 'schreibt wieder einlesbare Zeilen' {
    $f = Join-Path $TestDrive 'f.txt'
    Export-FailedList -Programs @(ConvertFrom-ProgramLine -Line 'Tool X | winget:Foo.Bar | args:/S') -Path $f
    $back = @(Read-ProgramList -Path $f)
    $back[0].WingetId | Should Be 'Foo.Bar'; $back[0].Args | Should Be '/S'
  }
}
```

- [ ] **Step 2: Tests laufen lassen** – `Invoke-Pester -Script .\tests\ProgramList.Tests.ps1` → FAIL (Funktionen fehlen)
- [ ] **Step 3: `lib\ProgramList.ps1` implementieren** (Signaturen oben)
- [ ] **Step 4: Tests laufen lassen** → alle PASS; Datei auf UTF-8 mit BOM prüfen

---

### Task 2: Gemeinsames + Anzeige

**Files:** Create `lib\Common.ps1`, `lib\Ui.ps1`, `tests\Ui.Tests.ps1`

**Interfaces – Produces (`Common.ps1`):**
- `$Script:StatusTerminal = @('Erfolgreich','Bereits installiert','Fehlgeschlagen','Manuell nötig','Geplant (DryRun)')`, `$Script:StatusActive = @('Prüfe','Lädt herunter','Installiert gerade')`
- `Initialize-Log -Directory [string] -> [string]` (Pfad), `Write-Log -Message [string] [-Level Info|Warn|Error]` – thread-sicher über benannten Mutex `Local\ReinstallScriptLog`; Logpfad steht zusätzlich in `$env:REINSTALL_LOG`, damit Runspaces ihn finden
- `Invoke-ProcessWithTimeout -FilePath -Arguments -TimeoutSec [-OnOutputLine [scriptblock]] -> @{ ExitCode=[int]; TimedOut=[bool]; Output=[string] }` – bei Timeout Prozessbaum beenden (`taskkill /T /F /PID`)
- `Invoke-AsLimitedUser -FilePath -Arguments -TimeoutSec -> @{ ExitCode; TimedOut }` – einmalige geplante Aufgabe für den angemeldeten Benutzer (`(Get-CimInstance Win32_ComputerSystem).UserName`), `RunLevel Limited`, `LogonType Interactive`; Exit-Code über eine Datei im Temp-Ordner zurück; Aufgabe danach immer entfernen

**Interfaces – Produces (`Ui.ps1`):**
- `Format-ProgressBar -Percent [int] -Width [int] -> [string]` → `'[####------]  45%'` (Width = Zeichen zwischen den Klammern, abgerundet; Prozent rechtsbündig 4-stellig; nur ASCII, damit conhost-Rasterschriften es darstellen)
- `Format-Header -Done [int] -Total [int] -Failed [int] -Elapsed [TimeSpan] [-Note [string]] -> [string]` → `'Fortschritt: 12 von 50 fertig | Fehler: 1 | Laufzeit: 00:04:31'` (+ `' | <Note>'`, z. B. Countdown bis zur Wiederholung)
- `Format-StatusRow -Item [hashtable] -Width [int] -> [string]` Spalten: Programm 30, Status 22, Balken 18, Methode 8, Versuch `n/m`; Ergebnis genau `Width` Zeichen (abschneiden mit `…` / auffüllen)
- `Get-StatusColor -Status [string] -> [ConsoleColor]` – Wartend Gray, Prüfe Cyan, Lädt herunter Blue, Installiert gerade Yellow, Erfolgreich Green, Bereits installiert DarkGreen, Fehlgeschlagen Red, Wiederholung geplant Magenta, Manuell nötig DarkYellow, Geplant (DryRun) DarkCyan
- `Select-VisibleRows -Items [hashtable[]] -MaxRows [int] -> @{ Rows=[hashtable[]]; Hidden=[int] }` – Reihenfolge der Liste beibehalten; wenn zu viele: aktive, dann Fehlgeschlagen/Wiederholung, dann Wartend, dann fertige; letzte Zeile ist dann für "… N weitere" reserviert
- `Initialize-Screen`, `Restore-Screen`, `Write-Screen -Header [string] -PrereqRows [hashtable[]] -Items [hashtable[]]` – Cursor aus, einmal `Clear-Host`, danach nur `[Console]::SetCursorPosition` + Zeilen mit Leerzeichen auf Fensterbreite auffüllen; nur geänderte Zeilen neu schreiben (Cache Text+Farbe); Zeilen ≥ `[Console]::WindowHeight - 1` nie beschreiben; alles in try/catch (Fenstergröße kann sich ändern)

Item-Hashtable (von Engine, hier schon festgelegt): `@{ Key; Name; Status; Progress=[int]; Method; Attempt=[int]; MaxAttempts=[int]; Message }`

- [ ] **Step 1: Tests schreiben**

```powershell
Describe 'Format-ProgressBar' {
  It 'zeichnet 45 %' { Format-ProgressBar -Percent 45 -Width 10 | Should Be '[####------]  45%' }
  It 'begrenzt auf 0..100' { Format-ProgressBar -Percent 150 -Width 10 | Should Be '[##########] 100%'; Format-ProgressBar -Percent -5 -Width 10 | Should Be '[----------]   0%' }
}
Describe 'Format-StatusRow' {
  It 'hat genau die Breite und kürzt lange Namen' {
    $i = @{ Name = 'Ein sehr sehr langer Programmname der nicht passt'; Status='Lädt herunter'; Progress=50; Method='winget'; Attempt=1; MaxAttempts=3 }
    $r = Format-StatusRow -Item $i -Width 100
    $r.Length | Should Be 100
    $r | Should Match '…'
    $r | Should Match 'winget'
    $r | Should Match '1/3'
  }
}
Describe 'Get-StatusColor' { It 'Fehlgeschlagen ist rot' { Get-StatusColor -Status 'Fehlgeschlagen' | Should Be ([ConsoleColor]::Red) } }
Describe 'Select-VisibleRows' {
  It 'zeigt alles, wenn es passt' { (Select-VisibleRows -Items @(@{Status='Wartend'},@{Status='Erfolgreich'}) -MaxRows 5).Hidden | Should Be 0 }
  It 'bevorzugt aktive und fehlgeschlagene Zeilen' {
    $items = @(1..20 | ForEach-Object { @{ Name="ok$_"; Status='Erfolgreich' } }) + @(@{Name='lade';Status='Lädt herunter'}, @{Name='kaputt';Status='Fehlgeschlagen'})
    $v = Select-VisibleRows -Items $items -MaxRows 5
    $v.Rows.Count | Should Be 4
    $v.Hidden | Should Be 18
    ($v.Rows | ForEach-Object { $_.Name }) -contains 'lade' | Should Be $true
    ($v.Rows | ForEach-Object { $_.Name }) -contains 'kaputt' | Should Be $true
  }
}
```

- [ ] **Step 2: Tests laufen lassen** → FAIL
- [ ] **Step 3: `lib\Common.ps1` und `lib\Ui.ps1` implementieren**
- [ ] **Step 4: Tests laufen lassen** → PASS
- [ ] **Step 5: Sichtprüfung** – kleines Demo-Snippet (nicht ausgeliefert) im Scratchpad: 30 Fake-Items, Status alle 200 ms ändern, in conhost (`conhost.exe powershell -File demo.ps1`) und Windows Terminal ansehen: kein Flackern, keine Exception bei Fenster kleiner als Liste

---

### Task 3: Erkennung "schon installiert" / "Installer läuft"

**Files:** Create `lib\Detect.ps1`, `tests\Detect.Tests.ps1`

**Interfaces – Consumes:** Programm-Objekt aus Task 1.
**Produces:**
- `Get-InstalledInventory -WingetPath [string] -ChocoPath [string] -> [pscustomobject]@{ WingetIds=[HashSet[string]] (case-insensitive); ArpNames=[string[]]; AppxNames=[string[]]; ChocoIds=[HashSet[string]] }` – winget-IDs über `winget export -o <temp.json> --accept-source-agreements --disable-interactivity` (ConvertFrom-Json); ARP aus `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`, `HKLM:\SOFTWARE\WOW6432Node\...\Uninstall`, `HKCU:\...\Uninstall` (DisplayName, ohne SystemComponent=1); Appx aus `Get-AppxPackage` (Name); Choco aus `choco list --limit-output` (falls vorhanden). Fehlende Werkzeuge → leere Mengen, keine Exception.
- `Test-ProgramInstalled -Program -Inventory -> [string] | $null` (Rückgabe = Fundstelle `'winget'|'registry'|'appx'|'choco'`): WingetId in WingetIds; ChocoId in ChocoIds; Name (nur wenn ≥ 4 Zeichen) als Präfix (`-like "$Name*"`) in ArpNames oder AppxNames
- `Test-InstallerBusy -> [string] | $null` (Grund): Mutex `Global\_MSIExecute` existiert (`[Threading.Mutex]::TryOpenExisting`) → `'Windows Installer belegt'`; laufende Prozesse `winget`, `choco`, `*setup*`, `*install*` (außer eigener PID und Kindprozessen) → Prozessname

- [ ] **Step 1: Tests schreiben** (Inventar wird als Objekt übergeben, kein echtes System nötig)

```powershell
Describe 'Test-ProgramInstalled' {
  $inv = [pscustomobject]@{ WingetIds = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)); ArpNames=@('7-Zip 26.05 (x64)','Discord'); AppxNames=@('Microsoft.PowerToys'); ChocoIds=(New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)) }
  [void]$inv.WingetIds.Add('Valve.Steam'); [void]$inv.ChocoIds.Add('vlc')
  It 'findet per winget-ID (Groß/klein egal)' { Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='valve.steam';Name='Steam'}) -Inventory $inv | Should Be 'winget' }
  It 'findet per Registry-Name' { Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='Discord.Discord';Name='Discord'}) -Inventory $inv | Should Be 'registry' }
  It 'findet per choco' { Test-ProgramInstalled -Program ([pscustomobject]@{ChocoId='vlc';Name='VLC'}) -Inventory $inv | Should Be 'choco' }
  It 'ignoriert zu kurze Namen' { Test-ProgramInstalled -Program ([pscustomobject]@{Name='7-'}) -Inventory $inv | Should BeNullOrEmpty }
  It 'meldet nicht installiert' { Test-ProgramInstalled -Program ([pscustomobject]@{WingetId='Foo.Bar';Name='Foo'}) -Inventory $inv | Should BeNullOrEmpty }
}
Describe 'Get-InstalledInventory' {
  It 'liefert ohne winget/choco leere Mengen statt Fehler' {
    $inv = Get-InstalledInventory -WingetPath $null -ChocoPath $null
    $inv.WingetIds.Count | Should Be 0
    $inv.ArpNames.Count | Should BeGreaterThan 0
  }
}
```

- [ ] **Step 2: Tests laufen lassen** → FAIL
- [ ] **Step 3: `lib\Detect.ps1` implementieren**
- [ ] **Step 4: Tests laufen lassen** → PASS
- [ ] **Step 5: Gegenprobe am echten PC** – `Get-InstalledInventory` mit echtem winget-Pfad; `Valve.Steam`, `Git.Git` müssen erkannt werden

---

### Task 4: Installationsmethoden

**Files:** Create `lib\Methods.ps1`, `tests\Methods.Tests.ps1`

**Interfaces – Consumes:** `Invoke-ProcessWithTimeout`, `Invoke-AsLimitedUser`, `Write-Log` (Task 2).
**Produces:**
- `Get-ExitCodeInfo -ExitCode [int] -> [pscustomobject]@{ Result; Retry=[bool]; Reboot=[bool]; Message }`, `Result` ∈ `Success|AlreadyInstalled|NotFound|Busy|Failed|NoNetwork|DiskFull|Cancelled`. Tabelle (winget-Codes als Int32, PS 5.1 wertet `0x8A15…` als negative Int32):
  - `0` Success · `3010`, `0x8A150109` Success+Reboot · `1641`, `0x8A15010B` Success+Reboot
  - `0x8A150061`, `0x8A15010D`, `0x8A15002B` AlreadyInstalled
  - `0x8A150014` NotFound (nächste Methode) · `0x8A15010E` AlreadyInstalled (Downgrade = neuere Version da)
  - `1618`, `0x8A150102`, `0x8A150101`, `0x8A150103`, `0x8A150111` Busy, Retry
  - `0x8A150107`, `0x8A150008` NoNetwork, Retry · `0x8A150105` DiskFull
  - `0x8A150011` Failed (Hash-Fehler, Retry) · `1602`, `0x8A15010C` Cancelled · `0x8A15010A` Failed+Reboot ("Neustart vor Installation nötig")
  - alles andere: Failed, Retry, Message `"Exit-Code <n> (0x<hex>)"`
- `Get-WingetVersion -WingetPath -> [version] | $null`; `Test-WingetSupportsDownload -Version [version] -> [bool]` (≥ 1.8)
- `ConvertFrom-WingetManifest -Path [string] -> [hashtable]` – zeilenbasiert, liest nur: `InstallerType`, `NestedInstallerType`, `Scope`, `ElevationRequirement`, `Silent`, `SilentWithProgress`, `Custom`, `InstallerSuccessCodes` ([int[]]); Werte auf Installer-Ebene überschreiben Wurzel-Ebene; unbekannte Struktur → fehlende Schlüssel, keine Exception
- `Get-SilentInstallCommand -Manifest [hashtable] -InstallerPath [string] -ExtraArgs [string] -> @{ FilePath; Arguments; SuccessCodes=[int[]] } | $null` – `msi`/`wix` → `msiexec.exe /i "<f>" /qn /norestart <Custom>`; `inno` → `<Silent>` oder `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-`; `nullsoft` → `<Silent>` oder `/S`; `burn` → `<Silent>` oder `/quiet /norestart`; `exe` → nur mit `Silent`, sonst `$null`; `msix`/`appx`/`zip`/`portable`/unbekannt → `$null` (= Fallback `winget install`); SuccessCodes = `0,3010,1641` + Manifest-Codes
- `Get-ProgressFromLine -Line [string] -> [int] | $null` – erkennt `NN%` sowie `x.y MB / z.w MB` (KB/MB/GB)
- `Test-NeedsLimitedUser -Program -Manifest -> [bool]` – `ElevationRequirement -eq 'elevationProhibited'` oder `Scope -eq 'user'` oder WingetId in `$Script:NonAdminPackages = @('Spotify.Spotify')`
- `Test-DownloadTrust -Path [string] -Sha256 [string] -> @{ Ok=[bool]; Reason }` – mit Sha256: Vergleich `Get-FileHash`; sonst `Get-AuthenticodeSignature` Status `Valid`; `.zip` ohne Sha256 → nicht ok
- `Invoke-FileDownload -Url -Destination -TimeoutSec -OnProgress [scriptblock] -> @{ Ok; Reason }` – nur `https://`; `HttpWebRequest` gestreamt in `<Destination>.part`, Fortschritt per `OnProgress(percent)`, erst bei Erfolg umbenennen; bei Fehler `.part` löschen; Speicherplatz vorher prüfen, wenn `Content-Length` bekannt
- `Resolve-DirectSource -Program -> @{ Url; Args; ManualUrl } | $null` – Tabelle `$Script:DirectSources` (Schlüssel = Kleinbuchstaben Name/ID) mit Einträgen für `nvidia app` (Resolver: Herstellerseite `https://www.nvidia.com/de-de/software/nvidia-app/` nach `https://…NVIDIA_app_v….exe` durchsuchen, Args `-s`; ManualUrl dieselbe Seite), `amd chipset` (nur ManualUrl `https://www.amd.com/de/support/download/drivers.html`), `realtek audio` (nur ManualUrl, Mainboard-Hersteller-Hinweis); plus Hilfsfunktion `Resolve-GitHubReleaseAsset -Repo -Pattern -> url` über `https://api.github.com/repos/<repo>/releases/latest`. `Program.Url` hat Vorrang vor der Tabelle.
- `Get-MethodChain -Program -Tools -> [string[]]` – Reihenfolge `winget` (wenn WingetId oder Name und winget verfügbar), `choco` (wenn choco verfügbar oder installierbar; Paketname = `ChocoId`, sonst `$Script:ChocoMap[WingetId]` (kleine Tabelle für abweichende Namen, z. B. `Microsoft.VisualStudioCode`→`vscode`, `Valve.Steam`→`steam`, `Discord.Discord`→`discord`), sonst letzter ID-Teil bzw. Name ohne Leerzeichen in Kleinbuchstaben – ein geratener Name wird erst benutzt, wenn `choco search <name> --exact --limit-output` genau dieses Paket findet), `direct` (wenn Url oder Tabellen-Eintrag)
- Download-Phase (läuft im Pool): `Invoke-MethodDownload -Program -Method -Tools -WorkDir -State -> @{ Ok; Job; Reason; Retry }` – `Job` ist die Installations-Arbeit für die Warteschlange: `@{ Key; Method; Kind = 'local'|'winget-install'|'choco-install'; FilePath; Arguments; SuccessCodes; AsLimitedUser }`. winget: wenn Download unterstützt → `winget download --id <id> --exact -d <WorkDir> --accept-source-agreements --accept-package-agreements --disable-interactivity`, Manifest-`.yaml` + Installer im Ordner finden, `Get-SilentInstallCommand`; ergibt das `$null` oder ist winget zu alt → `Kind='winget-install'` (ohne Download). choco → immer `Kind='choco-install'`. direct → `Invoke-FileDownload` + `Test-DownloadTrust`, Kind `local` mit Args aus Programm/Tabelle (MSI automatisch über msiexec).
- Installations-Phase (seriell): `Invoke-InstallJob -Job -Tools -TimeoutSec -> [pscustomobject] (Ergebnis wie Get-ExitCodeInfo)` – `local` per `Invoke-ProcessWithTimeout` bzw. `Invoke-AsLimitedUser`; `winget-install` → `winget install --id <id> --exact --silent --accept-source-agreements --accept-package-agreements --disable-interactivity` (+ `--scope user` über `Invoke-AsLimitedUser`, wenn nötig); `choco-install` → `choco install <pkg> -y --no-progress`; Exit-Code über `Get-ExitCodeInfo`, lokale SuccessCodes zählen als Success; Timeout → `Result=Failed, Retry=$true, Message='Timeout'`

- [ ] **Step 1: Tests schreiben**

```powershell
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
  It 'signierte exe ist ok' { (Test-DownloadTrust -Path "$env:windir\System32\notepad.exe" -Sha256 $null).Ok | Should Be $true }
}
```

- [ ] **Step 2: Tests laufen lassen** → FAIL
- [ ] **Step 3: `lib\Methods.ps1` implementieren**
- [ ] **Step 4: Tests laufen lassen** → PASS
- [ ] **Step 5: echte Gegenprobe ohne Installation** – `winget download --id 7zip.7zip --exact -d <Scratchpad>` (kleine Datei, offizielle Quelle) → `ConvertFrom-WingetManifest` auf die geladene `.yaml` → `Get-SilentInstallCommand` liefert ein Kommando; Dateien danach löschen. Nicht installieren.

---

### Task 5: Voraussetzungen (Phase 0)

**Files:** Create `lib\Prereq.ps1`, `tests\Prereq.Tests.ps1`

**Interfaces – Consumes:** `Write-Log`, `Invoke-ProcessWithTimeout`, `Invoke-FileDownload`, `Get-WingetVersion`, `Test-WingetSupportsDownload`.
**Produces:** Jede Prüfung liefert ein Prereq-Item `@{ Name; Status; Progress; Method=''; Attempt=1; MaxAttempts=1; Message; Critical=[bool] }` (gleiche Form wie Programm-Items, damit `Format-StatusRow` sie zeichnet). Alle Funktionen haben `-DryRun` (nur prüfen).
- `Test-SystemRequirements -> item` – Build ≥ 17763 (Win10 1809, sonst kritisch, weil winget nicht läuft → nur Warnung + "nur Choco/Direkt"), Architektur aus `PROCESSOR_ARCHITEW6432`/`PROCESSOR_ARCHITECTURE` → `x64|ARM64|x86` (x86 = Warnung), Admin (kritisch)
- `Test-FreeSpace -MinGB 10 -CriticalGB 3 -> item` (Systemlaufwerk)
- `Test-InternetConnection -TimeoutSec 10 -> item` – `https://www.msftconnecttest.com/connecttest.txt`, Fallback `https://www.google.com/generate_204`; beides scheitert → kritisch, Meldung "Keine Internetverbindung – Netzwerkkabel/WLAN prüfen, dann erneut starten"
- `Enable-Tls12` (immer, auch DryRun – betrifft nur diesen Prozess) und `Sync-SystemTime -> item` – HTTP-`Date`-Header von `https://www.microsoft.com` mit lokaler UTC vergleichen; > 5 min Abweichung → Dienst `w32time` starten, `w32tm /config /manualpeerlist:time.windows.com /syncfromflags:manual /update`, `w32tm /resync /force`; danach erneut vergleichen
- `Get-PendingRebootReasons -> [string[]]` – `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending`, `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired`, `PendingFileRenameOperations` unter `HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager`, abweichender `ComputerName` (Active vs. pending); `Test-PendingReboot -> item` = Warnung (nicht kritisch), Hinweis "Installationen laufen weiter; bei Fehlern erst neu starten"
- `Initialize-Winget -DryRun -> @{ Item; Path; Version }` – Suche: `Get-Command winget`, `$env:LOCALAPPDATA\Microsoft\WindowsApps\winget.exe`, `(Get-AppxPackage Microsoft.DesktopAppInstaller).InstallLocation\winget.exe`; funktionsfähig = `--version` liefert Version. Fehlt/zu alt → (1) Modul `Microsoft.WinGet.Client` (NuGet-Provider, PSGallery) + `Repair-WinGetPackageManager -AllUsers -Latest`; (2) sonst `Add-AppxPackage` von `https://aka.ms/Microsoft.VCLibs.<arch>.14.00.Desktop.appx`, UI.Xaml 2.8 (`https://github.com/microsoft/microsoft-ui-xaml/releases/download/v2.8.6/Microsoft.UI.Xaml.2.8.<arch>.appx`), App Installer (`https://aka.ms/getwinget`); danach PATH für den Prozess um WindowsApps ergänzen und vollen Pfad zurückgeben. Dann `winget source update --disable-interactivity` (Timeout 120 s). Nicht herstellbar → Warnung, `Path=$null`.
- `Initialize-Choco -DryRun -> @{ Item; Path }` – nur aufrufen, wenn nötig (siehe Task 6); vorhanden: `$env:ProgramData\chocolatey\bin\choco.exe`; sonst offizieller Weg `https://community.chocolatey.org/install.ps1` per `Invoke-Expression` im Prozess-Scope; nicht herstellbar → Warnung
- `Get-RuntimePrograms -Programs -> [pscustomobject[]]` – Programme aus der Liste, die Laufzeiten sind (WingetId passt auf `^Microsoft\.VCRedist\.`, `^Microsoft\.DotNet\.`, `\.JDK`, `^Oracle\.JavaRuntimeEnvironment$`, `^Microsoft\.XNARedist$`, `^Microsoft\.VSTOR$`, `^Microsoft\.DirectX`), plus über `needs:` angeforderte (`vcredist` → `Microsoft.VCRedist.2015+.x64`, `dotnet8` → `Microsoft.DotNet.DesktopRuntime.8`, `dotnet9` → `Microsoft.DotNet.DesktopRuntime.9`, `java` → `EclipseAdoptium.Temurin.21.JRE`), ohne Duplikate
- `Test-Helpers -> item` – `msiexec.exe`, `Expand-Archive`, `Get-AuthenticodeSignature`, `schtasks.exe` vorhanden (sonst Warnung)

- [ ] **Step 1: Tests schreiben**

```powershell
Describe 'Get-PendingRebootReasons' {
  It 'meldet CBS RebootPending' {
    Mock Test-Path { $Path -like '*Component Based Servicing\RebootPending' }
    Mock Get-ItemProperty { $null }
    (Get-PendingRebootReasons) -join ';' | Should Match 'Component Based Servicing'
  }
  It 'meldet nichts auf sauberem System' {
    Mock Test-Path { $false }; Mock Get-ItemProperty { $null }
    @(Get-PendingRebootReasons).Count | Should Be 0
  }
}
Describe 'Get-RuntimePrograms' {
  It 'zieht Laufzeiten aus der Liste und aus needs' {
    $p = @([pscustomobject]@{Key='valve.steam';WingetId='Valve.Steam';Needs=@()},
           [pscustomobject]@{Key='microsoft.vcredist.2015+.x64';WingetId='Microsoft.VCRedist.2015+.x64';Needs=@()},
           [pscustomobject]@{Key='x';WingetId='X.Y';Needs=@('dotnet8','vcredist')})
    $r = @(Get-RuntimePrograms -Programs $p)
    ($r | ForEach-Object WingetId) -join ',' | Should Be 'Microsoft.VCRedist.2015+.x64,Microsoft.DotNet.DesktopRuntime.8'
  }
}
Describe 'Test-FreeSpace' {
  It 'kritisch unter CriticalGB' {
    Mock Get-PSDrive { [pscustomobject]@{ Free = 1GB } }
    (Test-FreeSpace -MinGB 10 -CriticalGB 3).Critical | Should Be $true
  }
}
Describe 'Initialize-Winget -DryRun' {
  It 'installiert im DryRun nichts' {
    Mock Get-Command { $null }; Mock Add-AppxPackage { throw 'darf nicht laufen' }; Mock Install-Module { throw 'darf nicht laufen' }
    Mock Test-Path { $false }; Mock Get-AppxPackage { $null }
    $r = Initialize-Winget -DryRun
    $r.Path | Should BeNullOrEmpty
    $r.Item.Message | Should Match 'würde'
  }
}
```

- [ ] **Step 2: Tests laufen lassen** → FAIL
- [ ] **Step 3: `lib\Prereq.ps1` implementieren**
- [ ] **Step 4: Tests laufen lassen** → PASS
- [ ] **Step 5: echte Prüfung** – alle Prüfungen mit `-DryRun` am PC ausführen und Items ausgeben: winget wird gefunden (1.30), Internet ok, keine Änderungen

---

### Task 6: Engine (Pool, Warteschlange, Batches, Wiederholungen)

**Files:** Create `lib\Engine.ps1`, `tests\Engine.Tests.ps1`

**Interfaces – Consumes:** alles aus Task 1–5.
**Produces:**
- `New-SyncState -Programs [pscustomobject[]] -Tools [hashtable] -Options [hashtable] -> [hashtable]` (synchronisiert) mit `Items` (geordnet, Key → Item-Hashtable aus Task 2 plus `Program`, `Chain`, `ChainIndex`, `Reason`, `Reboot`), `InstallQueue` (`Collections.Concurrent.ConcurrentQueue[hashtable]`), `Cancel` (bool), `InstallerRunning` (Key|null), `Tools`, `Options` (`DryRun`, `WorkDir`, `LibDir`, `DownloadTimeoutSec`=1800, `InstallTimeoutSec`=1200, `MaxAttempts`), `RebootRequired`, `StartTime`
- `Invoke-Batch -State -Keys [string[]] -MaxParallel [int] -Render [scriptblock]` – blockiert bis alle `Keys` terminal sind oder `Cancel`:
  - Download-Runspace-Pool (`[RunspaceFactory]::CreateRunspacePool(1, MaxParallel)`), Job-Script lädt `lib\*.ps1` per Dot-Sourcing aus `State.Options.LibDir`, dann `Invoke-ProgramWorker -State -Key`
  - ein eigener Installations-Runspace mit `Invoke-InstallWorker -State` (Schleife: Queue leeren, vor jedem Job `Test-InstallerBusy` – bei belegt bis 5 min in 10-s-Schritten warten, dann `Invoke-InstallJob`; endet, wenn `State.BatchDone` und Queue leer, oder `Cancel`)
  - Hauptschleife alle 200 ms: freie Pool-Plätze mit nächsten `Wartend`-Keys füllen, fertige PowerShell-Instanzen einsammeln (Exceptions → Item `Fehlgeschlagen`, Grund = Exception-Text), `& $Render`, Ctrl+C prüfen (`[Console]::KeyAvailable` + `ReadKey($true)` mit Ctrl+C bei `TreatControlCAsInput`) → `State.Cancel = $true`
- `Invoke-ProgramWorker -State -Key` (im Pool): Status `Prüfe` → `Test-InstallerBusy` nur informativ → Kette `Get-MethodChain`; leer → `Manuell nötig` (+ ManualUrl aus `Resolve-DirectSource`, sonst `https://winstall.app/apps/<id>` bzw. `https://www.google.com/search?q=<name>+download`) ; DryRun → `Geplant (DryRun)` mit Message `"würde via <methode> installieren"`; sonst für jede Methode ab `ChainIndex`: `Lädt herunter` → `Invoke-MethodDownload`; Erfolg → Job in Queue, Status bleibt `Lädt herunter` mit 100 % bis der Installations-Worker übernimmt; Misserfolg → nächste Methode
- Installations-Worker setzt Status `Installiert gerade`, dann je Ergebnis: `Success` → `Erfolgreich` (Reboot merken), `AlreadyInstalled` → `Bereits installiert`, `NotFound`/`Failed` ohne Retry und weitere Methode vorhanden → `ChainIndex++`, Item zurück auf `Wartend` (nächster Pool-Durchlauf), sonst `Fehlgeschlagen` + `Reason`
- `Invoke-Run -State -Keys -MaxParallel -Retries -Render` – `Invoke-Batch`; danach solange Versuche übrig und es `Fehlgeschlagen`-Items mit Retry gibt: Status `Wiederholung geplant`, 30 s Pause (Countdown im Header, Ctrl+C möglich), Inventar neu einlesen (in der Zwischenzeit installierte → `Bereits installiert`), `Attempt++`, `ChainIndex=0`, `Invoke-Batch` nur mit diesen Keys
- `Stop-Engine -State` – Pool und Installations-Runspace schließen, laufende Installer-Prozesse dieses Laufs beenden, `WorkDir` löschen

Konfliktfreiheit (für die Erklärung an den Nutzer): Downloads parallel im Pool, Installationen ausschließlich im einen Installations-Runspace, zusätzlich Prüfung des Windows-Installer-Mutex vor jedem Installer; `winget install`/`choco install` laufen ebenfalls nur dort.

- [ ] **Step 1: Tests schreiben** (Methoden werden in den Worker-Runspaces nicht gemockt; deshalb Test mit `-DryRun` und mit einem Fake-`local`-Job)

```powershell
Describe 'Invoke-Run DryRun' {
  It 'setzt alle Programme auf Geplant oder Manuell, ohne etwas zu laden' {
    $progs = @(ConvertFrom-ProgramLine 'Foo.Bar # Foo'), @(ConvertFrom-ProgramLine 'Nur Ein Name')
    $tools = @{ Winget='C:\fake\winget.exe'; WingetCanDownload=$true; Choco=$null; ChocoInstallable=$false }
    $s = New-SyncState -Programs $progs -Tools $tools -Options @{ DryRun=$true; WorkDir=$TestDrive; LibDir=(Resolve-Path "$PSScriptRoot\..\lib").Path; MaxAttempts=3 }
    Invoke-Run -State $s -Keys @($s.Items.Keys) -MaxParallel 2 -Retries 0 -Render {}
    $s.Items['foo.bar'].Status | Should Be 'Geplant (DryRun)'
    $s.Items['foo.bar'].Message | Should Match 'winget'
  }
}
Describe 'Installations-Warteschlange' {
  It 'führt nie zwei Jobs gleichzeitig aus' {
    # 3 Fake-Jobs (powershell -Command "Start-Sleep 1"), Worker protokolliert Start/Ende-Zeitstempel in State.Trace
    # Assertion: für alle i: Ende[i] <= Start[i+1]
  }
}
```

Der zweite Test: Hilfsfunktion `Add-TestInstallJob -State -Key -Seconds` (nur im Test definiert) legt Items + `local`-Jobs an; `State.Trace` ist eine `ConcurrentQueue[string]`, die `Invoke-InstallWorker` bei Start/Ende jedes Jobs befüllt (`"start|<key>|<ticks>"`, `"end|<key>|<ticks>"`).

- [ ] **Step 2: Tests laufen lassen** → FAIL
- [ ] **Step 3: `lib\Engine.ps1` implementieren**
- [ ] **Step 4: Tests laufen lassen** → PASS

---

### Task 7: Einstieg (Install.ps1, Start.bat) und Gesamtprüfung

**Files:** Create `Install.ps1`, `Start.bat`

**Interfaces – Consumes:** alles aus Task 1–6.

`Install.ps1` Ablauf:
1. `param([string]$ListFile = 'programme.txt', [int]$MaxParallel = 5, [int]$Retries = 2, [switch]$DryRun, [switch]$SkipPrereq)`; relativer `ListFile` wird gegen `$PSScriptRoot` aufgelöst; `MaxParallel` auf 1..10, `Retries` auf 0..5 begrenzen
2. Nicht Admin → `Start-Process powershell.exe -Verb RunAs` mit `-NoProfile -ExecutionPolicy Bypass -File "<PSCommandPath>"` + gleiche Parameter; Ende. (Ausnahme: `-DryRun` läuft auch ohne Admin, Prereq meldet dann "Adminrechte fehlen – im echten Lauf nötig")
3. `Get-ChildItem $PSScriptRoot -Recurse -File | Unblock-File`
4. Einzelinstanz: Mutex `Global\ReinstallScript_Install`; schon belegt → Meldung "Das Script läuft bereits" und Ende
5. Libs dot-sourcen, Log anlegen, `[Console]::OutputEncoding = UTF8`, `Initialize-Screen`, `[Console]::TreatControlCAsInput = $true`
6. Liste lesen; fehlt Datei oder ist leer → klare Meldung, Ende
7. Phase 0 (außer `-SkipPrereq`): Prereq-Items nacheinander ausführen und live zeichnen; kritisches Item → Anzeige beenden, Erklärung + was zu tun ist, Ende mit Exit-Code 1; Choco nur einrichten, wenn winget fehlt oder ein Programm `choco:` hat (sonst Item "Chocolatey: nicht nötig"; bei späterem Bedarf in der Kette wird `Initialize-Choco` einmalig vom Installations-Worker nachgeholt – `Tools.ChocoInstallable=$true`)
8. Inventar lesen, bereits installierte Programme sofort auf `Bereits installiert`
9. Laufzeiten-Batch (`Get-RuntimePrograms`, Prereq-Zeile "Laufzeiten" zeigt `x/y`), danach Haupt-Batch mit den restlichen Keys über `Invoke-Run`
10. `finally`: `Stop-Engine`, `Restore-Screen`, Zusammenfassung (Erfolgreich / Bereits installiert / Fehlgeschlagen mit Grund / Manuell nötig mit Link / Neustart nötig ja/nein), `Export-FailedList` nach `Programme_fehlgeschlagen.txt` (nur wenn Fehler und nicht DryRun; sonst alte Datei löschen), Logpfad anzeigen, "Taste drücken zum Beenden", Mutex freigeben

`Start.bat` (zusätzlich: fehlt `Install.ps1` oder `lib\` neben der Batch-Datei – typisch, wenn sie direkt aus der ZIP heraus gestartet wurde –, dann Meldung "Bitte die ZIP-Datei zuerst komplett entpacken (Rechtsklick > Alle extrahieren) und dann Start.bat im entpackten Ordner starten." + `pause` + Ende):
```bat
@echo off
setlocal
cd /d "%~dp0"
rem (Prüfung auf Install.ps1 und lib\ hier)
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install.ps1" %*
```

- [ ] **Step 1: Alle Pester-Tests** – `Invoke-Pester -Script .\tests` → alle PASS
- [ ] **Step 2: DryRun mit echter Liste** – `powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -DryRun` → Phase 0 grün/gelb, fast alle Programme `Bereits installiert`, Rest `Geplant (DryRun)`, nichts installiert, Log angelegt
- [ ] **Step 3: Echter Lauf mit Testliste** – `<Scratchpad>\test.txt` mit `7zip.7zip`, `Git.Git`, `Valve.Steam` → `-ListFile <test.txt> -SkipPrereq` → alle `Bereits installiert`, keine Installation
- [ ] **Step 4: Ctrl+C und kleines Fenster** – DryRun im verkleinerten conhost-Fenster starten, Ctrl+C drücken → sauberes Ende, Cursor sichtbar, Temp-Ordner weg
- [ ] **Step 5: `Start.bat`** – Doppelklick-Weg prüfen (UAC-Abfrage erscheint, Fenster bleibt am Ende offen) – vom Nutzer, da UAC-Bestätigung nötig
- [ ] **Step 6: Echte Installation (nur mit Zustimmung des Nutzers)** – ein kleines, noch nicht installiertes Programm über die volle Kette installieren; sonst als offen im Abschlussbericht nennen

---

### Task 8: Release-Paket (Download → entpacken → Start.bat)

Nachtrag des Nutzers: Repo bleibt privat; ein GitHub-Release soll so funktionieren, dass auf einem völlig neuen PC nur die Release-ZIP heruntergeladen (im Browser bei GitHub angemeldet), entpackt und `Start.bat` gestartet wird.

**Files:** Create `tools\Build-Release.ps1`, `.github\workflows\release.yml`, `LIESMICH.txt`, `tests\Build-Release.Tests.ps1`

**Interfaces – Produces:**
- `tools\Build-Release.ps1 -Version [string] -OutDir [string] -> [string]` (Pfad der ZIP). Baut `Reinstall-Script-<Version>.zip` mit genau einem Ordner `Reinstall-Script\` darin, Inhalt: `Start.bat`, `Install.ps1`, `programme.txt`, `LIESMICH.txt`, `lib\*.ps1`. Nicht enthalten: `tests\`, `docs\`, `tools\`, `.github\`, `.git*`, `logs\`. `programme.txt` ist die Liste des Nutzers aus dem Repo-Stamm und kommt **byte-genau unverändert** in die ZIP – sie ist die Standardliste des Release (keine Beispielliste, kein Umschreiben, kein Encoding-Wechsel). Schreibt die Versionsnummer in `Reinstall-Script\VERSION.txt`. Bricht mit klarer Meldung ab, wenn eine Pflichtdatei fehlt. `Start.bat` und `LIESMICH.txt` mit CRLF-Zeilenenden (cmd.exe braucht CRLF).
- `LIESMICH.txt` (Deutsch, kurz): 1. Im Browser bei GitHub anmelden, Release-ZIP herunterladen. 2. Rechtsklick > Alle extrahieren. 3. Optional `programme.txt` anpassen. 4. `Start.bat` doppelklicken; bei "Der Computer wurde durch Windows geschützt" auf "Weitere Informationen" > "Trotzdem ausführen"; Adminabfrage mit Ja bestätigen. 5. Am Ende Zusammenfassung lesen, ggf. neu starten; `Programme_fehlgeschlagen.txt` kann mit `Start.bat -ListFile Programme_fehlgeschlagen.txt` erneut versucht werden.
- `.github\workflows\release.yml`: Auslöser `push` von Tags `v*` und `workflow_dispatch` (Eingabe `version`). Job auf `windows-latest` mit `shell: powershell` (Windows PowerShell 5.1): Pester **3.4.0** explizit laden (`Import-Module Pester -RequiredVersion 3.4.0`), alle Tests ausführen (`Invoke-Pester -Script .\tests -EnableExit`), dann `tools\Build-Release.ps1`, dann Release mit der ZIP als Asset anlegen (`gh release create <tag> <zip> --title <tag> --notes-file LIESMICH.txt`, `GH_TOKEN: ${{ github.token }}`, `permissions: contents: write`). Bei `workflow_dispatch` wird das Tag `v<version>` vom Workflow angelegt.

- [ ] **Step 1: Test schreiben** – `tests\Build-Release.Tests.ps1`: baut in `$TestDrive` eine ZIP aus dem Projektordner; Assertions: ZIP existiert; Einträge beginnen alle mit `Reinstall-Script/`; enthält `Reinstall-Script/Start.bat`, `Reinstall-Script/Install.ps1`, `Reinstall-Script/programme.txt`, `Reinstall-Script/LIESMICH.txt`, `Reinstall-Script/VERSION.txt`, `Reinstall-Script/lib/Engine.ps1`; enthält keinen Eintrag mit `tests/`, `docs/`, `.github/`, `tools/`; `Start.bat` in der ZIP enthält `\r\n`; SHA256 von `Reinstall-Script/programme.txt` in der ZIP = SHA256 von `programme.txt` im Repo.
- [ ] **Step 2: Test laufen lassen** → FAIL
- [ ] **Step 3: Dateien anlegen**
- [ ] **Step 4: Test laufen lassen** → PASS
- [ ] **Step 5: Entpack-Probe** – ZIP lokal nach `<Scratchpad>\release-probe` entpacken, dort `Install.ps1 -DryRun` starten → läuft wie im Projektordner (Pfade relativ zum Script)
- [ ] **Step 6: Release** – nach Merge in `main`: Tag `v1.0.0` pushen, Workflow-Lauf beobachten, Release-Asset prüfen (`gh release view v1.0.0`)
