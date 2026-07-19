#define AppName "Bulk Image Downloader"
#define AppVersion "1.0.0"
#define AppPublisher "Bulk Image Downloader"

[Setup]
AppId={{8A3B95D5-CB37-4F14-9E0B-C3C3BB18737B}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputDir=installer
OutputBaseFilename=BulkImageDownloader-Setup
SetupIconFile=meme.ico
UninstallDisplayIcon={app}\meme.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

[Files]
Source: "BulkImageDownloader.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "Launch-BulkImageDownloader.cmd"; DestDir: "{app}"; Flags: ignoreversion
Source: "README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "meme.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\Launch-BulkImageDownloader.cmd"; WorkingDir: "{app}"; IconFilename: "{app}\meme.ico"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\Launch-BulkImageDownloader.cmd"; WorkingDir: "{app}"; IconFilename: "{app}\meme.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\Launch-BulkImageDownloader.cmd"; Description: "Launch {#AppName}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent
