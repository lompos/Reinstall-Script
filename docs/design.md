# Design: Reinstall-Script (Install.ps1 + Start.bat)

Stand: 2026-12-23. Grundlage ist die Vorgabe des Nutzers (Prompt "Windows-Installationsscript"), mit den unten genannten Entscheidungen.

## Zweck
Alle 3–6 Monate wird der PC neu aufgesetzt. Per Doppelklick auf `Start.bat` richtet das Script auf einem frischen Windows 10/11 alles Nötige ein zeigt ein Fenster zum Abwählen und installiert danach die ausgewählten Programme ohne weitere Rückfragen, mit Live-Anzeige, wiederholbar.

## Ziele
- Phase 0 "Voraussetzungen" (System, Zeit/TLS, Pending Reboot, winget, Fallback-Paketmanager, Laufzeiten), als eigener Block in der Anzeige.
- Feste Programmliste in `lib\Programme.ps1` (Name, ID, Kategorie; per `-ListFile` überschreibbar, dann ohne Fenster).
- Ablauf: Voraussetzungen → installierte Programme erkennen → Auswahlfenster → Installation.
- Vorab-Prüfung "schon installiert" / "läuft gerade ein Installer".
- Fallback-Kette winget → Chocolatey → Direktdownload (offizielle HTTPS-Quellen, Signatur/Hash) → "manuell nötig" mit Link.
- Max. 5 parallele Downloads (Pool), Installationen nacheinander über eine Warteschlange.
- Live-Anzeige per Cursor-Positionierung (conhost + Windows Terminal), Farben, Kopfzeile mit Gesamtfortschritt.
- Fehler blockieren nie den Rest; automatische Wiederholungen am Ende (Standard 2, `-Retries`). Das gilt auch für Laufzeiten: Sie kommen zuerst dran, gescheiterte aber erst nach allen Programmen noch einmal.
- Zusammenfassung, Log pro Lauf, `Programme_fehlgeschlagen.txt` (wieder als Eingabe nutzbar).
- Parameter: `-ListFile`, `-MaxParallel` (5), `-Retries`, `-DryRun`, `-SkipPrereq`, `-NoGui` (kein Fenster, keine Rückfrage).

## Nicht-Ziele
- Keine Einstellungen, Daten oder Treiber-Updates übertragen.
- Execution Policy wird nicht dauerhaft geändert.

## Anti-Ziele
- Das Script stürzt ab oder hängt endlos an einem Programm.
- Es installiert etwas aus inoffiziellen Quellen oder ohne Signatur/Hash.
- Das Script wartet auf eine Antwort, die niemand geben kann (Fenster nicht sichtbar, Eingabe umgeleitet).

## Listenformat (`lib\Programme.ps1` und `-ListFile`)
- Eine Zeile pro Programm; leere Zeilen und Zeilen mit `#` am Anfang ignoriert; Kommentar hinter der ID (`Valve.Steam   # Steam`) erlaubt.
- Einfach: winget-ID oder Programmname. Erweitert: `Name | winget:ID | choco:Paket | url:https://... | args:/S | needs:vcredist | sha256:...`
- Doppelte Einträge werden zusammengeführt. `# === Name ===` ist eine Kategorie im Fenster.
- Die Liste steht als einfacher Textblock im Code: Kein vergessenes Komma und kein Anführungszeichen kann das Script unbrauchbar machen.

## Ansätze (Parallelität)
1. **Gewählt:** Download parallel (Runspace-Pool, max. 5), Installation seriell über eine Warteschlange mit einem einzigen Installations-Worker. winget-Pakete: `winget download` (Hash-Prüfung durch winget), danach lokale Silent-Installation anhand des mitgeladenen Manifests (msi/wix/inno/nullsoft/burn/exe mit Silent-Switch/msix). Bei unsicheren Typen (zip/portable/Store) installiert der Worker per `winget install`. Chocolatey lädt+installiert in einem Schritt und läuft daher nur über die Warteschlange. Auch diese Downloads belegen einen der `-MaxParallel` Plätze (gemeinsame `SemaphoreSlim`).
2. Mehrere `winget install` parallel: verworfen – MSI-Mutex-Konflikte (1618).
3. Alles seriell: verworfen – verschenkt die Download-Parallelität.

## Weitere Entscheidungen
- Windows PowerShell 5.1, keine Zusatzmodule nötig; Parallelität per Runspaces, geteilter Zustand per synchronisierter Hashtable.
- Programme, die nicht als Admin installiert werden dürfen (z. B. Spotify, user-scope Pakete), laufen über eine einmalige geplante Aufgabe unter dem angemeldeten Benutzer (Run level LIMITED).
- Kritisch (Abbruch): keine Adminrechte, kein Internet, zu wenig Speicher. Nicht kritisch: winget nicht herstellbar (dann Choco + Direkt), pending reboot (Hinweis, weiter).
- Feste Quelle bei jedem winget-Aufruf (`--source winget` bzw. `msstore`): Ohne sie bricht winget ab, sobald irgendeine Quelle nicht antwortet.
- Bereich: Das Script läuft als Admin und nimmt den Installer für alle Benutzer (`--scope machine`), wenn es einen gibt. Installer für einzelne Benutzer (z. B. Git, IntelliJ) würden sonst mitten im Lauf eine Rechteabfrage öffnen. Passt der Bereich nicht (0x8A150010) oder verweigert der Installer Adminrechte (0x8A150056), einmal andersherum.
- winget einrichten: vorhandenes Paket registrieren → Modul Microsoft.WinGet.Client → App Installer samt Abhängigkeiten und Lizenz von GitHub. Ob die Paketquelle wirklich Daten liefert, zeigt nur eine Abfrage (`winget show`); `source update` meldet auch ohne Daten Erfolg. Defekt → `source reset --force` (nie mit `--name`: danach fehlt die Quelle).
- Uhr: erst Windows-Zeitdienst, sonst nach dem HTTP-Datum von www.microsoft.com stellen (Zeitdienst korrigiert höchstens 15 Stunden).
- Ladefortschritt bei winget: Adresse aus der Ausgabe, Stand aus der Übermittlungsoptimierung (`Get-DeliveryOptimizationStatus`), weil winget in eine umgeleitete Ausgabe keinen Fortschritt schreibt. Solange Daten kommen, läuft keine Zeitgrenze ab.
- `-DryRun` fragt winget nur lesend, ob es die ID gibt, und meldet Tippfehler unter "Bitte prüfen".
- Log und Fehlerliste liegen im Script-Ordner, bei schreibgeschütztem Ordner in `%USERPROFILE%\Reinstall-Script`.
- Lese-Threads: Jedes laufende Programm belegt zwei (Ausgabe, Fehlerausgabe). `Common.ps1` hält deshalb mindestens 64 bereit (`ThreadPool.SetMinThreads`). Vorgabe von .NET ist die Zahl der Kerne; auf PCs mit 2 oder 4 Kernen kam die Ausgabe weiterer winget-Aufrufe leer zurück, trotz Exit-Code 0.
- Nach jeder Fehlermeldung eines Installers sieht das Script nach, ob das Programm trotzdem da ist (Roblox endet mit Absturz oder Code 7). Dann zählt es als erfolgreich, mit Hinweis.
- Arbeitsordner und geplante Aufgabe abgewürgter Läufe (Fenster geschlossen, Absturz) löscht der nächste Start.
- Installation als normaler Benutzer: Bei Zeitlimit oder Strg+C zuerst den Prozessbaum des Wrappers beenden, dann die Aufgabe. `Stop-ScheduledTask` allein beendet auf Windows 11 (winget 1.30) nur den Wrapper; ein verwaistes winget liefe weiter, und jedes folgende `winget install` wartete darauf. Die Aufgabe läuft mit normaler Priorität (Vorgabe von Windows ist niedrig), winget darin ohne eigenes Fenster.
- Auswahlfenster: WPF, weil es zu Windows gehört und mit der Bildschirmskalierung selbst umgeht. Es läuft im Hauptthread; solange es offen ist, arbeitet sonst nichts. Ein Zeitgeber hält Anzeige und Strg+C am Leben. Gezeichnet wird per Software, weil auf einem frischen PC der Grafiktreiber noch fehlt. Kein Knopf reagiert auf Enter oder Esc: Das Fenster springt nach vorn, während man vielleicht gerade tippt.
- Lässt sich das Fenster nicht öffnen, fragt das Script in der Konsole. Ist die Eingabe umgeleitet, fragt es nicht und nimmt die ganze Liste (wie `-NoGui`).
- Abgewähltes wird aus dem Zustand entfernt: Es zählt nirgends mit und kommt nicht in `Programme_fehlgeschlagen.txt`. Das Inventar wird einmal gelesen, Fenster und Installation nutzen dasselbe Ergebnis.
- Abbrechen im Fenster installiert kein Programm. Was die Voraussetzungen davor eingerichtet haben (winget, Uhr), bleibt.
- Zeichen der Anzeige: nur solche, die Consolas, Lucida Console und Courier New alle haben (√ statt ✓, keine Braille-Animation). Sonst stünden in der klassischen Konsole Kästchen.
- Beim Installieren gibt es keinen echten Prozentwert, deshalb eine Laufanimation mit Dauer. Sie entsteht nur beim Zeichnen; Downloads und Installationen laufen in eigenen Threads und Prozessen.
- Anzeige: ein Bild = ein Konsolenaufruf (`WriteConsoleOutputW`, sonst Zeile für Zeile), dazu Priorität `AboveNormal` für das Script (gestartete Programme erben sie nicht). Auf ausgelasteten PCs wartet jeder einzelne Konsolenaufruf; Zeile für Zeile stand die Anzeige auf 2 Kernen zusammen 157 s still (höchstens 24 s am Stück), jetzt noch 85 s (höchstens 15 s).
- Während des Laufs kein Energiesparmodus (`SetThreadExecutionState`, gilt nur für den Prozess).
- Chocolatey wird nur installiert, wenn es gebraucht wird.
- Eingebaute Tabelle offizieller Direktdownload-Quellen für Programme ohne winget/Choco.
- Ctrl+C: `TreatControlCAsInput`, sauberes Beenden, Temp-Dateien aufräumen.

## Test
- Automatisch: Pester-Tests (`tests\`), bei jedem Push auf GitHub.
- Auf dem Nutzer-PC nur `-DryRun`. Nichts installieren ohne Rückfrage.
- Echte Läufe am 2026-12-22/23 auf Wegwerf-Rechnern von GitHub: jeweils die ganze Liste ohne VALORANT (44 Einträge).
  - Windows Server 2025 (x64): 41 installiert, 3 schon da, 0 gescheitert, 22 Minuten.
  - Windows Server 2022 ohne winget: winget selbst eingerichtet, 37 installiert, 6 schon da, ViGEm Bus Driver scheiterte (1603), 21 Minuten.
  - Windows 11 (ARM64, 8 statt 20 Minuten Zeitlimit): 38 installiert, 5 schon da, Discord nicht (sein Installer zeigt ein Fehlerfenster), 63 Minuten. Ein zweiter Lauf (`-DryRun`) erkannte alle 43 als installiert. Die Anzeige stand dabei bis zu 20 s still.
  - Eigener Benutzer mit Rechteabfrage, kurze Liste: alles installiert, je Lauf eine Rechteabfrage kurz nach Discord (einmal nachweislich Discords eigener Helfer, einmal Quelle nicht erfasst).
  - Störungen: kein Internet, falsche Uhr, gesperrte Hosts, kaputte Paketquelle, abgewürgter Lauf, Strg+C.
- Auswahlfenster und neue Anzeige, 2026-12-23, bewusst nur zwei kurze Läufe aus der entpackten ZIP:
  - Windows Server 2025 im Windows Terminal, Bildschirm 1024x768: Fenster kommt nach vorn, X installiert nichts, Auswahl von sieben Programmen in 1,5 Minuten installiert.
  - Windows Server 2022 ohne winget in der klassischen Konsole: winget selbst eingerichtet, kurze Liste installiert. Auswahl in der Konsole bei gesperrtem Fenster (`-DryRun`).
  - Anzeige: Ein Bild aufzubauen dauert etwa 3 ms statt 14 ms. Längster Stillstand 4,7 s beim Installieren, 7,5 s bei der Konsolenauswahl.
- Nicht getestet: Windows 10, Windows 11 auf x64, VALORANT/Vanguard, die ganze Liste und die Gesamtdauer mit der neuen Version.
