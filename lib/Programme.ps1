# Programme.ps1 - die feste Programmliste. Nur hier ändern, alles andere liest von hier.
#
# So funktioniert die Liste:
# - Eine Zeile = ein Programm. Links steht die winget-ID, rechts nach dem # der Name (so steht er im Auswahlfenster).
# - Programm nie mehr gewollt? Zeile löschen. Nur dieses Mal nicht? Im Fenster abwählen.
# - Neues Programm? ID suchen mit:  winget search <Name>   und unter der passenden Überschrift eintragen.
# - "# === Name ===" ist eine Überschrift (Kategorie im Fenster). Andere Zeilen, die mit # anfangen, werden ignoriert.
# - Die Zeilen mit @' und '@ nicht verändern.
# Erweitert:  Name | winget:ID | choco:Paket | url:https://... | args:/S | needs:vcredist | sha256:...

$Script:ProgrammListe = @'
# === Browser & Kommunikation ===
Brave.Brave                         # Brave
Discord.Discord                     # Discord
Spotify.Spotify                     # Spotify

# === Gaming ===
Valve.Steam                         # Steam
EpicGames.EpicGamesLauncher         # Epic Games Launcher
RiotGames.Valorant.EU               # VALORANT (EU) – bringt Riot Client + Vanguard mit
Roblox.Roblox                       # Roblox
Moonsworth.LunarClient              # Lunar Client (Minecraft)
Modrinth.ModrinthApp                # Modrinth App (Minecraft-Mods)

# === Hardware, Peripherie & Overlay ===
Logitech.GHUB                       # Logitech G HUB
Elgato.StreamDeck                   # Elgato Stream Deck
WhirlwindFX.SignalRgb               # SignalRGB
Guru3D.Afterburner                  # MSI Afterburner
Guru3D.RTSS                         # RivaTuner Statistics Server
ViGEm.ViGEmBus                      # ViGEm Bus Driver (Controller-Emulation)

# === Programmieren ===
Git.Git                             # Git
GitHub.cli                          # GitHub CLI
GitHub.Copilot                      # GitHub Copilot CLI
Microsoft.VisualStudioCode          # Visual Studio Code
JetBrains.IntelliJIDEA              # IntelliJ IDEA
Microsoft.WindowsTerminal           # Windows Terminal
OpenJS.NodeJS.LTS                   # Node.js LTS
Python.Python.3.12                  # Python 3.12
Python.Launcher                     # Python Launcher
Microsoft.DotNet.SDK.9              # .NET SDK 9
EclipseAdoptium.Temurin.21.JDK      # Java 21 (Temurin JDK)
EclipseAdoptium.Temurin.25.JDK      # Java 25 (Temurin JDK)
Oracle.JDK.25                       # Java 25 (Oracle JDK)
Oracle.JavaRuntimeEnvironment       # Java 8 (für alte Programme/Minecraft-Versionen)

# === Tools ===
7zip.7zip                           # 7-Zip
Gyan.FFmpeg                         # FFmpeg
RevoUninstaller.RevoUninstaller     # Revo Uninstaller
Anthropic.Claude                    # Claude

# === Laufzeitumgebungen (brauchen Spiele/Programme im Hintergrund) ===
Microsoft.VCRedist.2015+.x64        # Visual C++ 2015-2022
Microsoft.VCRedist.2010.x64         # Visual C++ 2010
Microsoft.VCRedist.2008.x64         # Visual C++ 2008 (64-bit)
Microsoft.VCRedist.2008.x86         # Visual C++ 2008 (32-bit)
Microsoft.DotNet.DesktopRuntime.6   # .NET Desktop Runtime 6
Microsoft.DotNet.DesktopRuntime.8   # .NET Desktop Runtime 8
Microsoft.DotNet.DesktopRuntime.9   # .NET Desktop Runtime 9
Microsoft.XNARedist                 # XNA Framework (ältere Spiele)
Microsoft.VSTOR                     # Visual Studio Tools for Office Runtime
Nvidia.PhysX                        # NVIDIA PhysX
CreativeTechnology.OpenAL           # OpenAL (Spiele-Audio)
EpicGames.EpicOnlineServices        # Epic Online Services
'@

# Gibt es nicht über winget: Diese Hinweise stehen am Ende der Zusammenfassung.
$Script:ProgrammHinweise = @(
  'NVIDIA App + Grafiktreiber -> nvidia.com/de-de/software/nvidia-app/'
  'AMD Chipset-Treiber -> amd.com (Support > Chipsets > dein Mainboard-Chipsatz)'
  'Realtek Audio- und LAN-Treiber -> Support-Seite deines Mainboard-Herstellers'
  'Steam-Spiele (Bloons TD 6, Rust, Wallpaper Engine) -> in Steam neu installieren'
)
