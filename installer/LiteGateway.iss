#ifndef MyAppVersion
  #define MyAppVersion "2.14"
#endif
#ifndef MyNumericVersion
  #define MyNumericVersion "2.14.0.0"
#endif
#ifndef StageDir
  #error "StageDir must be supplied via /DStageDir=..."
#endif
#ifndef UseChineseSimplified
  #define UseChineseSimplified "0"
#endif

[Setup]
AppId={{A7D3B9E4-8F1C-4B2E-9D61-5C4E2A7F8B10}
AppName=Lite Gateway for AI Agent
AppVersion={#MyAppVersion}
VersionInfoVersion={#MyNumericVersion}
VersionInfoProductVersion={#MyNumericVersion}
VersionInfoProductTextVersion={#MyAppVersion}
AppPublisher=Lite Gateway for AI Agent
DefaultDirName={localappdata}\Programs\Lite Gateway for AI Agent
DefaultGroupName=Lite Gateway for AI Agent
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19041
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\src\tray\app.ico
UninstallDisplayIcon={app}\src\tray\app.ico
AppMutex=Local\LiteGatewayForAIAgent
DisableProgramGroupPage=yes
OutputDir=..\dist
OutputBaseFilename=LiteGateway-Setup-v{#MyAppVersion}-x64

[Languages]
#if UseChineseSimplified == "1"
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#else
Name: "english"; MessagesFile: "compiler:Default.isl"
#endif

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式:"; Flags: unchecked
Name: "autostart"; Description: "开机自启动"; GroupDescription: "快捷方式:"

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\Lite Gateway for AI Agent"; Filename: "{app}\LiteGateway.exe"; IconFilename: "{app}\src\tray\app.ico"; WorkingDir: "{app}"
Name: "{userdesktop}\Lite Gateway for AI Agent"; Filename: "{app}\LiteGateway.exe"; IconFilename: "{app}\src\tray\app.ico"; WorkingDir: "{app}"; Tasks: desktopicon
Name: "{userstartup}\Lite Gateway for AI Agent"; Filename: "{app}\LiteGateway.exe"; IconFilename: "{app}\src\tray\app.ico"; WorkingDir: "{app}"; Tasks: autostart

[Run]
Filename: "{app}\LiteGateway.exe"; Description: "启动 Lite Gateway for AI Agent"; Flags: nowait postinstall skipifsilent
