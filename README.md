# Reinstall-Script

Richtet nach einer Windows-Neuinstallation alle Programme automatisch ein. Du startest eine Datei, das Script lädt und installiert alles, was in `programme.txt` steht.

## So startest du

1. [Neueste Version](https://github.com/lompos/Reinstall-Script/releases/latest) öffnen und unter „Assets“ die Datei `Reinstall-Script-<Version>.zip` herunterladen.
2. Rechtsklick auf die ZIP → **Alle extrahieren**. Nicht direkt aus der ZIP starten.
3. `programme.txt` öffnen und löschen, was du nicht brauchst. Die mitgelieferte Liste wird sonst komplett installiert.
4. `Start.bat` doppelklicken und die Administrator-Abfrage bestätigen.

Voraussetzungen: Windows 10 (ab Version 1809) oder Windows 11, Internet und Administratorrechte. Alles Weitere richtet das Script selbst ein, zum Beispiel winget.

## Was es kann

- **Mehrere Wege je Programm:** zuerst winget, dann Chocolatey, dann ein Direktdownload, falls eine Adresse bekannt ist. Klappt nichts davon, nennt das Script einen Link zum Selbstinstallieren.
- **Schnell, ohne Konflikte:** bis zu 5 Downloads gleichzeitig, Installationen immer nacheinander.
- **Nichts doppelt:** Was schon installiert ist, wird übersprungen. Du kannst das Script also jederzeit noch einmal starten.
- **Bleibt nicht hängen:** Ein Installer, der nicht fertig wird, wird nach 20 Minuten beendet. Fehlgeschlagenes wird am Ende automatisch noch einmal versucht.
- **Geprüfte Downloads:** Direktdownloads laufen nur über HTTPS und brauchen eine gültige Signatur oder eine passende Prüfsumme.
- **Übersicht:** Live-Anzeige mit Fortschritt, am Ende eine Zusammenfassung. Das Protokoll liegt im Ordner `logs`, offene Programme stehen in `Programme_fehlgeschlagen.txt`.

## Liste anpassen

Eine Zeile ist ein Programm. Links steht die winget-ID, hinter dem `#` ein Kommentar:

```text
7zip.7zip          # 7-Zip
Valve.Steam        # Steam
# Zeilen, die mit # anfangen, werden ignoriert
```

Die ID findest du mit `winget search <Name>`. Wer mehr festlegen will, kann Quellen und Schalter selbst angeben:

```text
Mein Tool | winget:Firma.Tool | choco:tool | url:https://example.com/setup.exe | args:/S
```

## Weitere Möglichkeiten

| Befehl | Wirkung |
|---|---|
| `Start.bat -DryRun` | Zeigt nur, was passieren würde, und installiert nichts |
| `Start.bat -ListFile Programme_fehlgeschlagen.txt` | Versucht nur die fehlgeschlagenen Programme noch einmal |
| `Start.bat -MaxParallel 3` | Weniger Downloads gleichzeitig (1 bis 10) |
| `Start.bat -Retries 0` | Anzahl der automatischen Wiederholungen (0 bis 5) |

## Teststand

Echte Installationen liefen bisher auf Windows 11 (ARM), Windows Server 2025 und Windows Server 2022. Noch nicht getestet sind Windows 10, Windows 11 auf normalen PCs (x64) und VALORANT. Bekannte Einschränkungen stehen in den [Release-Notizen](https://github.com/lompos/Reinstall-Script/releases/latest).

Wie das Script aufgebaut ist, steht in [docs/design.md](docs/design.md).
