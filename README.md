# Reinstall-Script

Richtet nach einer Windows-Neuinstallation alle Programme automatisch ein. Du startest eine Datei, wählst in einem Fenster ab, was du nicht brauchst, und das Script lädt und installiert den Rest.

## So startest du

1. [Neueste Version](https://github.com/lompos/Reinstall-Script/releases/latest) öffnen und unter „Assets“ die Datei `Reinstall-Script-<Version>.zip` herunterladen.
2. Rechtsklick auf die ZIP → **Alle extrahieren**. Nicht direkt aus der ZIP starten.
3. `Start.bat` doppelklicken und die Administrator-Abfrage bestätigen.
4. Das Script prüft zuerst die Voraussetzungen, dann öffnet sich das Auswahlfenster. Haken weg, wo du etwas nicht willst, und auf **Installieren** klicken. Danach läuft alles ohne weitere Rückfragen.

Voraussetzungen: Windows 10 (ab Version 1809) oder Windows 11, Internet und Administratorrechte. Alles Weitere richtet das Script selbst ein, zum Beispiel winget.

## Was es kann

- **Auswahl im Fenster:** Alle 45 Programme sind nach Kategorien sortiert und angehakt. Was schon installiert ist, ist ausgegraut. Mit „Abbrechen“ wird kein Programm installiert. Lässt sich das Fenster nicht öffnen, fragt das Script in der Konsole.
- **Mehrere Wege je Programm:** zuerst winget, dann Chocolatey, dann ein Direktdownload, falls eine Adresse bekannt ist. Klappt nichts davon, nennt das Script einen Link zum Selbstinstallieren.
- **Schnell, ohne Konflikte:** bis zu 5 Downloads gleichzeitig, Installationen immer nacheinander.
- **Nichts doppelt:** Was schon installiert ist, wird übersprungen. Du kannst das Script also jederzeit noch einmal starten.
- **Bleibt nicht hängen:** Ein Installer, der nicht fertig wird, wird nach 20 Minuten beendet. Fehlgeschlagenes wird am Ende automatisch noch einmal versucht.
- **Geprüfte Downloads:** Direktdownloads laufen nur über HTTPS und brauchen eine gültige Signatur oder eine passende Prüfsumme.
- **Übersicht:** Live-Anzeige mit Gesamtfortschritt, laufenden, wartenden und fertigen Programmen, am Ende eine Zusammenfassung. Das Protokoll liegt im Ordner `logs`, offene Programme stehen in `Programme_fehlgeschlagen.txt`.

## Liste dauerhaft ändern

Die Liste steht in `lib\Programme.ps1`. Eine Zeile ist ein Programm: links die winget-ID, hinter dem `#` der Name fürs Fenster. Überschriften mit `===` sind die Kategorien:

```text
# === Tools ===
7zip.7zip          # 7-Zip
Gyan.FFmpeg        # FFmpeg
```

Die ID findest du mit `winget search <Name>`. Wer mehr festlegen will, kann Quellen und Schalter selbst angeben:

```text
Mein Tool | winget:Firma.Tool | choco:tool | url:https://example.com/setup.exe | args:/S
```

## Weitere Möglichkeiten

| Befehl | Wirkung |
|---|---|
| `Start.bat -DryRun` | Zeigt Fenster und Ablauf, installiert aber nichts |
| `Start.bat -NoGui` | Kein Fenster, keine Rückfrage: installiert die ganze Liste |
| `Start.bat -ListFile Programme_fehlgeschlagen.txt` | Versucht nur die fehlgeschlagenen Programme noch einmal, ohne Fenster |
| `Start.bat -MaxParallel 3` | Weniger Downloads gleichzeitig (1 bis 10) |
| `Start.bat -Retries 0` | Anzahl der automatischen Wiederholungen (0 bis 5) |

## Teststand

Echte Installationen liefen bisher auf Windows 11 (ARM), Windows Server 2025 und Windows Server 2022. Noch nicht getestet sind Windows 10, Windows 11 auf normalen PCs (x64) und VALORANT. Bekannte Einschränkungen stehen in den [Release-Notizen](https://github.com/lompos/Reinstall-Script/releases/latest).

Wie das Script aufgebaut ist, steht in [docs/design.md](docs/design.md).
