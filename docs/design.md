# Design: Reinstall-Script (Install.ps1 + Start.bat)

Stand: 2026-12-20. Grundlage ist die Vorgabe des Nutzers (Prompt "Windows-Installationsscript"), mit den unten genannten Entscheidungen.

## Zweck
Alle 3–6 Monate wird der PC neu aufgesetzt. Per Doppelklick auf `Start.bat` richtet das Script auf einem frischen Windows 10/11 alles Nötige ein und installiert danach alle Programme aus `programme.txt` – ohne Handarbeit, mit Live-Anzeige, wiederholbar.

## Ziele
- Phase 0 "Voraussetzungen" (System, Zeit/TLS, Pending Reboot, winget, Fallback-Paketmanager, Laufzeiten), als eigener Block in der Anzeige.
- Programme aus `programme.txt` (fest, relativ zum Script; per `-ListFile` überschreibbar).
- Vorab-Prüfung "schon installiert" / "läuft gerade ein Installer".
- Fallback-Kette winget → Chocolatey → Direktdownload (offizielle HTTPS-Quellen, Signatur/Hash) → "manuell nötig" mit Link.
- Max. 5 parallele Downloads (Pool), Installationen nacheinander über eine Warteschlange.
- Live-Anzeige per Cursor-Positionierung (conhost + Windows Terminal), Farben, Kopfzeile mit Gesamtfortschritt.
- Fehler blockieren nie den Rest; automatische Wiederholungen am Ende (Standard 2, `-Retries`).
- Zusammenfassung, Log pro Lauf, `Programme_fehlgeschlagen.txt` (wieder als Eingabe nutzbar).
- Parameter: `-ListFile`, `-MaxParallel` (5), `-Retries`, `-DryRun`, `-SkipPrereq`.

## Nicht-Ziele
- Keine Beispiel-Programmliste anlegen (Vorgabe war hier falsch; die vorhandene `programme.txt` ist die Eingabe).
- Keine Einstellungen, Daten oder Treiber-Updates übertragen.
- Execution Policy wird nicht dauerhaft geändert.

## Anti-Ziele
- Das Script stürzt ab oder hängt endlos an einem Programm.
- Es installiert etwas aus inoffiziellen Quellen oder ohne Signatur/Hash.
- Die vorhandene `programme.txt` wird verändert oder überschrieben.

## Eingabeformat (`programme.txt`)
- Eine Zeile pro Programm; leere Zeilen und Zeilen mit `#` am Anfang ignoriert; Kommentar hinter der ID (`Valve.Steam   # Steam`) erlaubt.
- Einfach: winget-ID oder Programmname. Erweitert: `Name | winget:ID | choco:Paket | url:https://... | args:/S | needs:vcredist | sha256:...`
- Doppelte Einträge werden zusammengeführt.

## Ansätze (Parallelität)
1. **Gewählt:** Download parallel (Runspace-Pool, max. 5), Installation seriell über eine Warteschlange mit einem einzigen Installations-Worker. winget-Pakete: `winget download` (Hash-Prüfung durch winget), danach lokale Silent-Installation anhand des mitgeladenen Manifests (msi/wix/inno/nullsoft/burn/exe mit Silent-Switch/msix). Bei unsicheren Typen (zip/portable/Store) installiert der Worker per `winget install`. Chocolatey lädt+installiert in einem Schritt und läuft daher nur über die Warteschlange.
2. Mehrere `winget install` parallel: verworfen – MSI-Mutex-Konflikte (1618).
3. Alles seriell: verworfen – verschenkt die Download-Parallelität.

## Weitere Entscheidungen
- Windows PowerShell 5.1, keine Zusatzmodule nötig; Parallelität per Runspaces, geteilter Zustand per synchronisierter Hashtable.
- Programme, die nicht als Admin installiert werden dürfen (z. B. Spotify, user-scope Pakete), laufen über eine einmalige geplante Aufgabe unter dem angemeldeten Benutzer (Run level LIMITED).
- Kritisch (Abbruch): keine Adminrechte, kein Internet, zu wenig Speicher. Nicht kritisch: winget nicht herstellbar (dann Choco + Direkt), pending reboot (Hinweis, weiter).
- Chocolatey wird nur installiert, wenn es gebraucht wird.
- Eingebaute Tabelle offizieller Direktdownload-Quellen für Programme ohne winget/Choco.
- Ctrl+C: `TreatControlCAsInput`, sauberes Beenden, Temp-Dateien aufräumen.

## Test
- Auf dem Nutzer-PC nur `-DryRun` und eine Testliste mit bereits installierten Programmen. Nichts Neues installieren ohne Rückfrage.
- Ein echter Test auf frischem Windows (z. B. Windows Sandbox) steht aus.
