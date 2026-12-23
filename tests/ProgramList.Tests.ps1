. "$PSScriptRoot\..\lib\ProgramList.ps1"
. "$PSScriptRoot\..\lib\Programme.ps1"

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
  It 'erkennt Store-IDs (ohne Punkt)' {
    $p = ConvertFrom-ProgramLine -Line '9NBLGGH4NNS1   # App-Installer'
    $p.WingetId | Should Be '9NBLGGH4NNS1'; $p.Name | Should Be 'App-Installer'
    (ConvertFrom-ProgramLine -Line 'XP89DCGQ3K6VLD').WingetId | Should Be 'XP89DCGQ3K6VLD'
    (ConvertFrom-ProgramLine -Line 'Battlefield2').WingetId | Should BeNullOrEmpty
  }
  It 'verwirft http-URLs' { (ConvertFrom-ProgramLine -Line 'X | url:http://example.com/x.exe').Url | Should BeNullOrEmpty }

  It 'nimmt -Line auch positional' {
    (ConvertFrom-ProgramLine 'Valve.Steam').WingetId | Should Be 'Valve.Steam'
  }
  It 'Key faellt auf ChocoId zurueck, wenn keine winget-ID da ist' {
    $p = ConvertFrom-ProgramLine -Line 'Tool X | choco:ToolX'
    $p.Key | Should Be 'toolx'
  }
  It 'ein expliziter Name gewinnt gegen den Kommentar' {
    $p = ConvertFrom-ProgramLine -Line 'Mein Tool | winget:Foo.Bar   # Kommentar'
    $p.Name | Should Be 'Mein Tool'
  }
  It 'schneidet Kommentar ab, auch bei reinem Namen' {
    $p = ConvertFrom-ProgramLine -Line 'Google Chrome   # Browser'
    $p.Name | Should Be 'Google Chrome'; $p.Key | Should Be 'google chrome'
  }
  It 'ignoriert unbekannte Praefixe' {
    $p = ConvertFrom-ProgramLine -Line 'Tool X | winget:Foo.Bar | foo:bar'
    $p.WingetId | Should Be 'Foo.Bar'; $p.Name | Should Be 'Tool X'
  }
  It 'liefert Needs immer als Array' {
    $p = ConvertFrom-ProgramLine -Line 'Tool X | needs:vcredist'
    ,$p.Needs | Should BeOfType [string[]]
    $p.Needs.Count | Should Be 1
    (ConvertFrom-ProgramLine -Line 'Valve.Steam').Needs.Count | Should Be 0
  }
  It 'behaelt die Rohzeile' {
    (ConvertFrom-ProgramLine -Line '  Valve.Steam   # Steam ').Raw | Should Be 'Valve.Steam   # Steam'
  }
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
  It 'behaelt die Reihenfolge der Datei und ueberspringt Kommentare' {
    $f = Join-Path $TestDrive 'o.txt'
    [IO.File]::WriteAllText($f, "# Kopf`r`nB.B`r`n`r`nA.A # Alpha`r`n", (New-Object Text.UTF8Encoding $false))
    $list = @(Read-ProgramList -Path $f)
    $list.Count | Should Be 2
    $list[0].Key | Should Be 'b.b'; $list[1].Key | Should Be 'a.a'
  }
  It 'nennt eine unverschlüsselte Adresse im Log, statt sie stillschweigend zu ignorieren' {
    $f = Join-Path $TestDrive 'u.txt'
    [IO.File]::WriteAllText($f, "Tool X | url:http://example.com/x.exe`r`nTool Y | url:https://example.com/y.exe", (New-Object Text.UTF8Encoding $false))
    $script:Logged = New-Object System.Collections.ArrayList
    function Write-Log { param([string]$Message, [string]$Level) [void]$script:Logged.Add("$Level $Message") }
    @(Read-ProgramList -Path $f).Count | Should Be 2
    $script:Logged.Count | Should Be 1
    $script:Logged[0] | Should Match '^Warn Tool X: .*https'
  }
  It 'ueberschreibt vorhandene Felder nicht beim Zusammenfuehren' {
    $f = Join-Path $TestDrive 'm.txt'
    [IO.File]::WriteAllText($f, "Foo.Bar | args:/S`r`nfoo.bar | args:/Q | url:https://example.com/x.exe", (New-Object Text.UTF8Encoding $false))
    $list = @(Read-ProgramList -Path $f)
    $list.Count | Should Be 1
    $list[0].Args | Should Be '/S'; $list[0].Url | Should Be 'https://example.com/x.exe'
  }
  It 'uebernimmt den echten Namen, wenn der erste Eintrag nur die ID als Namen hatte' {
    $f = Join-Path $TestDrive 'n.txt'
    [IO.File]::WriteAllText($f, "Foo.Bar`r`nFoo.Bar # Schoener Name", (New-Object Text.UTF8Encoding $false))
    @(Read-ProgramList -Path $f)[0].Name | Should Be 'Schoener Name'
  }
}
Describe 'Export-FailedList' {
  It 'schreibt wieder einlesbare Zeilen' {
    $f = Join-Path $TestDrive 'f.txt'
    Export-FailedList -Programs @(ConvertFrom-ProgramLine -Line 'Tool X | winget:Foo.Bar | args:/S') -Path $f
    $back = @(Read-ProgramList -Path $f)
    $back[0].WingetId | Should Be 'Foo.Bar'; $back[0].Args | Should Be '/S'
  }
  It 'bewahrt alle Felder und Umlaute im Round-Trip' {
    $f = Join-Path $TestDrive 'f2.txt'
    $p = ConvertFrom-ProgramLine -Line 'Tööl X | winget:Foo.Bar | choco:toolx | url:https://example.com/x.exe | args:/S /D=C:\x | needs:a,b | sha256:ABC'
    Export-FailedList -Programs @($p) -Path $f
    $b = @(Read-ProgramList -Path $f)
    $b.Count | Should Be 1
    $b[0].Name | Should Be 'Tööl X'; $b[0].ChocoId | Should Be 'toolx'
    $b[0].Url | Should Be 'https://example.com/x.exe'; $b[0].Args | Should Be '/S /D=C:\x'
    $b[0].Needs -join ',' | Should Be 'a,b'; $b[0].Sha256 | Should Be 'ABC'
  }
  It 'schreibt Kopfkommentar mit Datum und Name-only-Eintraege' {
    $f = Join-Path $TestDrive 'f3.txt'
    Export-FailedList -Programs @(ConvertFrom-ProgramLine -Line 'Google Chrome') -Path $f
    $lines = @(Get-Content -LiteralPath $f -Encoding UTF8)
    $lines[0] | Should Match '^#'
    $lines[0] | Should Match '\d{4}-\d{2}-\d{2}'
    @(Read-ProgramList -Path $f)[0].Name | Should Be 'Google Chrome'
  }
}

Describe 'Feste Programmliste (lib\Programme.ps1)' {
  # Abschrift der früheren programme.txt: Fehlt hier etwas in der Liste, ist es verloren gegangen.
  $expected = [ordered]@{
    'Browser & Kommunikation' = @(
      'Brave.Brave|Brave'
      'Discord.Discord|Discord'
      'Spotify.Spotify|Spotify'
    )
    'Gaming' = @(
      'Valve.Steam|Steam'
      'EpicGames.EpicGamesLauncher|Epic Games Launcher'
      'RiotGames.Valorant.EU|VALORANT (EU) – bringt Riot Client + Vanguard mit'
      'Roblox.Roblox|Roblox'
      'Moonsworth.LunarClient|Lunar Client (Minecraft)'
      'Modrinth.ModrinthApp|Modrinth App (Minecraft-Mods)'
    )
    'Hardware, Peripherie & Overlay' = @(
      'Logitech.GHUB|Logitech G HUB'
      'Elgato.StreamDeck|Elgato Stream Deck'
      'WhirlwindFX.SignalRgb|SignalRGB'
      'Guru3D.Afterburner|MSI Afterburner'
      'Guru3D.RTSS|RivaTuner Statistics Server'
      'ViGEm.ViGEmBus|ViGEm Bus Driver (Controller-Emulation)'
    )
    'Programmieren' = @(
      'Git.Git|Git'
      'GitHub.cli|GitHub CLI'
      'GitHub.Copilot|GitHub Copilot CLI'
      'Microsoft.VisualStudioCode|Visual Studio Code'
      'JetBrains.IntelliJIDEA|IntelliJ IDEA'
      'Microsoft.WindowsTerminal|Windows Terminal'
      'OpenJS.NodeJS.LTS|Node.js LTS'
      'Python.Python.3.12|Python 3.12'
      'Python.Launcher|Python Launcher'
      'Microsoft.DotNet.SDK.9|.NET SDK 9'
      'EclipseAdoptium.Temurin.21.JDK|Java 21 (Temurin JDK)'
      'EclipseAdoptium.Temurin.25.JDK|Java 25 (Temurin JDK)'
      'Oracle.JDK.25|Java 25 (Oracle JDK)'
      'Oracle.JavaRuntimeEnvironment|Java 8 (für alte Programme/Minecraft-Versionen)'
    )
    'Tools' = @(
      '7zip.7zip|7-Zip'
      'Gyan.FFmpeg|FFmpeg'
      'RevoUninstaller.RevoUninstaller|Revo Uninstaller'
      'Anthropic.Claude|Claude'
    )
    'Laufzeitumgebungen (brauchen Spiele/Programme im Hintergrund)' = @(
      'Microsoft.VCRedist.2015+.x64|Visual C++ 2015-2022'
      'Microsoft.VCRedist.2010.x64|Visual C++ 2010'
      'Microsoft.VCRedist.2008.x64|Visual C++ 2008 (64-bit)'
      'Microsoft.VCRedist.2008.x86|Visual C++ 2008 (32-bit)'
      'Microsoft.DotNet.DesktopRuntime.6|.NET Desktop Runtime 6'
      'Microsoft.DotNet.DesktopRuntime.8|.NET Desktop Runtime 8'
      'Microsoft.DotNet.DesktopRuntime.9|.NET Desktop Runtime 9'
      'Microsoft.XNARedist|XNA Framework (ältere Spiele)'
      'Microsoft.VSTOR|Visual Studio Tools for Office Runtime'
      'Nvidia.PhysX|NVIDIA PhysX'
      'CreativeTechnology.OpenAL|OpenAL (Spiele-Audio)'
      'EpicGames.EpicOnlineServices|Epic Online Services'
    )
  }
  $programs = @(Get-BuiltInPrograms)
  It 'enthält alle 45 Programme' { $programs.Count | Should Be 45 }
  foreach ($cat in $expected.Keys) {
    It "vollständig und in Reihenfolge: $cat" {
      $is = @($programs | Where-Object { $_.Category -eq $cat } | ForEach-Object { '{0}|{1}' -f $_.WingetId, $_.Name })
      ($is -join "`n") | Should Be ($expected[$cat] -join "`n")
    }
  }
  It 'jedes Programm hat Name, ID, Kategorie und einen eigenen Schlüssel' {
    @($programs | Where-Object { -not $_.Name -or -not $_.WingetId -or -not $_.Category }).Count | Should Be 0
    @($programs | ForEach-Object { $_.Key } | Select-Object -Unique).Count | Should Be 45
  }
  It 'nennt die Hinweise für alles, was winget nicht hat' {
    $Script:ProgrammHinweise.Count | Should Be 4
    foreach ($w in 'NVIDIA', 'AMD', 'Realtek', 'Steam-Spiele') { @($Script:ProgrammHinweise | Where-Object { $_ -match $w }).Count | Should Be 1 }
  }
}

Describe 'ConvertTo-ProgramList: Kategorien' {
  It 'eine Überschrift gilt bis zur nächsten, davor gibt es keine' {
    $p = @(ConvertTo-ProgramList -Lines @('A.Eins', '# === Spiele & Co ===', 'B.Zwei # Zwei', '', '# nur ein Kommentar', 'C.Drei', '# === Tools ===', 'D.Vier'))
    ($p | ForEach-Object { $_.Category }) -join '|' | Should Be '|Spiele & Co|Spiele & Co|Tools'
  }
  It 'eine reine Trennlinie ist keine Überschrift' {
    @(ConvertTo-ProgramList -Lines @('# === Tools ===', '# ==========', 'D.Vier'))[0].Category | Should Be 'Tools'
  }
}
