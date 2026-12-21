@echo off
rem Reinstall-Script - Start per Doppelklick.
rem Holt Administratorrechte (UAC-Abfrage) und startet Install.ps1 mit -ExecutionPolicy Bypass (nur fuer diesen
rem Prozess, nie dauerhaft). Argumente werden durchgereicht, z. B.:  Start.bat -ListFile Programme_fehlgeschlagen.txt
setlocal
cd /d "%~dp0"

rem Direkt aus der ZIP heraus gestartet? Dann fehlen Install.ps1 bzw. lib\ neben dieser Datei.
if not exist "%~dp0Install.ps1" goto notextracted
if not exist "%~dp0lib\" goto notextracted

rem Mit -DryRun (Gross/Klein egal) wird nichts am System geaendert: keine Administratorrechte noetig, direkt starten.
set "RS_DRY="
for %%A in (%*) do if /i "%%~A"=="-DryRun" set "RS_DRY=1"
if defined RS_DRY goto run

rem Schon Administrator? (net session braucht den Serverdienst, fltmc nicht - eines von beiden genuegt)
net session >nul 2>&1
if not errorlevel 1 goto run
fltmc >nul 2>&1
if not errorlevel 1 goto run

rem Nicht erhoeht: diese Datei mit denselben Argumenten als Administrator neu starten. Pfad und Argumente gehen
rem ueber Umgebungsvariablen an PowerShell, damit Leerzeichen und Apostrophe im Pfad keine Rolle spielen.
set "RS_SELF=%~f0"
set "RS_ARGS=%*"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$a = @{ FilePath = $env:RS_SELF; Verb = 'RunAs' }; if ($env:RS_ARGS) { $a.ArgumentList = $env:RS_ARGS }; try { Start-Process @a -ErrorAction Stop } catch { Write-Host ('Administratorrechte wurden nicht erteilt: ' + $_.Exception.Message); exit 1 }"
set "RS_EXIT=%errorlevel%"
if "%RS_EXIT%"=="9009" goto psfail
if not "%RS_EXIT%"=="0" goto noadmin
exit /b 0

:run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install.ps1" %*
set "RS_EXIT=%errorlevel%"
rem powershell.exe liess sich nicht starten (9009 = nicht gefunden, 0xC... = Absturz beim Laden): Fenster nicht einfach schliessen.
if "%RS_EXIT%"=="9009" goto psfail
if %RS_EXIT% LSS -1000000000 goto psfail
exit /b %RS_EXIT%

:psfail
echo.
echo PowerShell konnte nicht gestartet werden (Exit-Code %RS_EXIT%).
echo Windows PowerShell 5.1 (powershell.exe) fehlt, ist nicht im PATH oder wird blockiert.
echo Bitte das pruefen und Start.bat danach erneut starten.
echo.
pause
exit /b 1

:noadmin
echo.
echo Ohne Administratorrechte kann nichts installiert werden.
echo Bitte Start.bat erneut starten und die Abfrage mit "Ja" bestaetigen.
echo.
pause
exit /b 1

:notextracted
echo.
echo Bitte die ZIP-Datei zuerst komplett entpacken (Rechtsklick ^> Alle extrahieren) und dann Start.bat im entpackten Ordner starten.
echo.
pause
exit /b 1
