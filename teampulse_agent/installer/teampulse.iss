; Inno Setup 6 script for the TeamPulse Windows agent.
;
; Build the app first (the server address is baked in at build time):
;   flutter build windows --release --dart-define=TEAMPULSE_SERVER=https://teampulse.kreativdev.com
; then compile this script (installer\build_installer.ps1 does both).

#define AppName "TeamPulse"
#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#define AppExe "teampulse_agent.exe"
#define BuildDir "..\build\windows\x64\runner\Release"

[Setup]
; Same AppId as the original TeamPulse installer, so this upgrades an existing install
; instead of adding a second "TeamPulse" under Settings > Apps.
AppId={{7B0C2E4D-5D7A-4C35-9E7F-2A1F6B4C9D11}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=KreativDev
AppCopyright=Copyright (C) 2026 KreativDev
VersionInfoCompany=KreativDev
VersionInfoDescription=TeamPulse Setup
VersionInfoProductName=TeamPulse
VersionInfoVersion={#AppVersion}
AppPublisherURL=https://teampulse.kreativdev.com
DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
; Per-user install: no administrator rights needed.
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist
OutputBaseFilename={#AppName}-{#AppVersion}-windows-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\TeamPulse.ico
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Close a running agent (it hides in the tray) before replacing its files.
CloseApplications=force
RestartApplications=no
; Makes Explorer refresh its icon cache, so shortcuts and the taskbar show the current icon.
ChangesAssociations=yes

[Tasks]
Name: "autostart"; Description: "Start {#AppName} when I sign in to Windows"; GroupDescription: "Startup:"
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts:"; Flags: unchecked

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; App-local Visual C++ runtime, so the agent runs on PCs without the redistributable.
Source: "vcruntime\*.dll"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
; Separate icon file for the shortcuts (and so the taskbar, which follows the shortcut).
Source: "..\windows\runner\resources\app_icon.ico"; DestDir: "{app}"; DestName: "TeamPulse.ico"; Flags: ignoreversion

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExe}"; AppUserModelID: "KreativDev.TeamPulse"; IconFilename: "{app}\TeamPulse.ico"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{userdesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; AppUserModelID: "KreativDev.TeamPulse"; IconFilename: "{app}\TeamPulse.ico"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "{#AppName}"; ValueData: """{app}\{#AppExe}"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\{#AppExe}"; Description: "Launch {#AppName}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM {#AppExe}"; Flags: runhidden; RunOnceId: "StopAgent"
