#ifndef AppName
  #define AppName "Termiable Dev"
#endif
#ifndef AppVersion
  #define AppVersion "0.9.0-dev"
#endif
#ifndef SourceDir
  #define SourceDir "..\dist\windows\win-x64"
#endif
#ifndef OutputDir
  #define OutputDir "..\dist\windows\installer"
#endif
#ifndef OutputBaseName
  #define OutputBaseName "Termiable-Setup-win-x64"
#endif

[Setup]
AppId={{7B6F1F4E-3B61-4C5E-A28D-8D51C4A7E290}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=AgentDouble
AppPublisherURL=https://github.com/agentdouble/termia
DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
Compression=lzma2/normal
SolidCompression=yes
WizardStyle=modern
SetupIconFile=Mimpli.Windows\Artwork\Mimpli.ico
UninstallDisplayIcon={app}\Mimpli.exe
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseName}

[Languages]
Name: "french"; MessagesFile: "compiler:Languages\French.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Créer un raccourci sur le Bureau"; GroupDescription: "Raccourcis :"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "\models"; Flags: ignoreversion recursesubdirs createallsubdirs
; Weights do not compress.
Source: "{#SourceDir}\models\*"; DestDir: "{app}\models"; Flags: ignoreversion nocompression

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\Mimpli.exe"; WorkingDir: "{app}"; IconFilename: "{app}\Artwork\Mimpli.ico"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\Mimpli.exe"; WorkingDir: "{app}"; IconFilename: "{app}\Artwork\Mimpli.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\Mimpli.Voice.exe"; Parameters: "warm"; StatusMsg: "Préparation de la dictée…"; Flags: runhidden
Filename: "{app}\Mimpli.exe"; Description: "Lancer {#AppName}"; Flags: nowait postinstall skipifsilent
