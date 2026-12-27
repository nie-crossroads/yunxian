; ISCC 6.7.4. PayloadList is generated from release.json in a fresh directory.
[Setup]
AppId=Yunxian.Windows.x64
AppName=云弦
AppVersion={#AppVersion}
AppVerName=云弦 {#AppVersion}
VersionInfoVersion={#AppVersion}.0
VersionInfoProductVersion={#ProductVersion}
VersionInfoProductTextVersion={#AppVersion}
VersionInfoTextVersion={#AppVersion}
VersionInfoDescription=云弦个人网络客户端安装程序
DefaultDirName={localappdata}\Programs\Yunxian
DefaultGroupName=云弦
; Let first-time users choose a folder. Reuse the registered location on
; upgrade and rollback so the installed files and startup entry stay together.
DisableDirPage=auto
UsePreviousAppDir=yes
DirExistsWarning=no
DisableProgramGroupPage=yes
AllowNoIcons=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
MinVersion=10.0.17763
SetupIconFile=..\..\client\assets\sail.ico
UninstallDisplayIcon={app}\yunxian.exe
CloseApplications=no
RestartApplications=no
RestartIfNeededByRun=no
ChangesAssociations=no
Compression=lzma2/fast
SolidCompression=yes
WizardStyle=modern
DisableWelcomePage=no
OutputDir={#BuildDir}
OutputBaseFilename={#OutputName}

[Languages]
Name: "zhCN"; MessagesFile: "compiler:Default.isl,Chinese.isl"

[Files]
#include PayloadList

[Icons]
Name: "{group}\云弦"; Filename: "{app}\yunxian.exe"; WorkingDir: "{app}"
Name: "{group}\云弦备份与恢复"; Filename: "{app}\YunxianBackup.exe"; WorkingDir: "{app}"
Name: "{group}\云弦使用手册"; Filename: "{app}\Manual.txt"

[Code]
const
  ClientMutex = 'Local\YunxianClient.SingleInstance.v1';
  InstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Yunxian.Windows.x64_is1';
#ifdef TestRunKey
  RunKey = '{#TestRunKey}';
#else
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';
#endif

// Keep the handle for the lifetime of Setup or Uninstall. The native client
// and the backup utility use this same mutex before touching any user data.
function CreateMutexEx(Security: Integer; Name: String; Flags, Access: Cardinal): THandle;
  external 'CreateMutexExW@kernel32.dll stdcall';

function OpenLockFile(Name: String; Access, Sharing: Cardinal; Security: Integer;
  Disposition, Flags: Cardinal; TemplateFile: THandle): THandle;
  external 'CreateFileW@kernel32.dll stdcall';
function ReadAttributes(Name: String): Cardinal;
  external 'GetFileAttributesW@kernel32.dll stdcall';

function DataRoot: String;
begin
  Result := GetEnv('YUNXIAN_APP_DATA');
  if Result = '' then
    Result := ExpandConstant('{localappdata}\Yunxian');
  Result := AddBackslash(Result);
end;

function Missing(ErrorCode: Integer): Boolean;
begin
  Result := (ErrorCode = 2) or (ErrorCode = 3);
end;

// Local\ mutexes are session-scoped. The client's data lock also protects
// a second logon session of the same user. Never create a profile on setup.
function ReserveProfile: Boolean;
var
  Handle: THandle;
  LastError: Integer;
begin
  Handle := OpenLockFile(DataRoot + 'instance.lock', $80000000, 0, 0, 3, 0, 0);
  LastError := DLLGetLastError;
  Result := (Handle <> THandle(-1)) or Missing(LastError);
  if not Result then begin
    Log('Yunxian blocked: profile');
    SuppressibleMsgBox('无法独占云弦的数据目录。请退出其他登录会话中的云弦和备份工具并检查目录权限。', mbError, MB_OK, IDOK);
  end;
end;

function ReserveClient: Boolean;
var
  Handle: THandle;
  LastError: Integer;
begin
  Handle := CreateMutexEx(0, ClientMutex, 0, $00100000);
  LastError := DLLGetLastError;
  Result := (Handle <> 0) and (LastError <> 183);
  if not Result then begin
    Log('Yunxian blocked: client');
    SuppressibleMsgBox('云弦或维护工具正在运行。请先断开连接，从托盘退出云弦并关闭备份工具，再重试。', mbError, MB_OK, IDOK);
  end else
    Result := ReserveProfile;
end;

// A directory or an access error at either journal path is not a clean exit.
function JournalAbsent(Name: String): Boolean;
var
  Attributes: Cardinal;
  LastError: Integer;
begin
  Attributes := ReadAttributes(Name);
  LastError := DLLGetLastError;
  Result := (Attributes = $FFFFFFFF) and Missing(LastError);
end;

function RecoveryPending: Boolean;
var
  Journal: String;
begin
  Journal := DataRoot + 'system-recovery.json';
  Result := not (JournalAbsent(Journal) and JournalAbsent(Journal + '.bak'));
  if Result then Log('Yunxian blocked: recovery');
end;

function HasContents(Dir: String): Boolean;
var
  Entry: TFindRec;
begin
  Result := False;
  if FindFirst(AddBackslash(Dir) + '*', Entry) then begin
    try
      repeat
        if (Entry.Name <> '.') and (Entry.Name <> '..') then begin
          Result := True;
          Exit;
        end;
      until not FindNext(Entry);
    finally
      FindClose(Entry);
    end;
  end;
end;

function InitializeSetup: Boolean;
begin
  Result := ReserveClient;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  // Keep the user on the folder page instead of failing after confirmation.
  // PrepareToInstall repeats the check for silent installs and late changes.
  if (CurPageID = wpSelectDir) and not WizardSilent then begin
    if not RegValueExists(HKCU, InstallKey, 'InstallLocation') and
       HasContents(WizardDirValue) then begin
      MsgBox('所选目录已有文件。请选择空文件夹，或输入新的文件夹名称。', mbError, MB_OK);
      Result := False;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Target, Previous: String;
begin
  Result := '';
  Target := ExpandConstant('{app}');
  if RegQueryStringValue(HKCU, InstallKey, 'InstallLocation', Previous) then begin
    if CompareText(AddBackslash(Target), AddBackslash(Previous)) <> 0 then begin
      Log('Yunxian blocked: relocation');
      Result := '请在原目录升级云弦。如需移动安装位置，请先备份配置并卸载原版本。';
      Exit;
    end;
  end else if HasContents(Target) then begin
    Log('Yunxian blocked: occupied');
    Result := '安装目录已有文件。请返回上一步，选择空文件夹或输入新目录。' + #13#10 + Target;
    Exit;
  end;
  if FileExists(AddBackslash(Target) + 'yunxian.exe') and RecoveryPending then
    Result := '检测到上次会话的恢复记录。请先打开云弦，在设置中完成系统设置恢复，从托盘退出后再安装。';
end;

function InitializeUninstall: Boolean;
begin
  Result := ReserveClient;
  if Result and RecoveryPending then begin
    Result := False;
    SuppressibleMsgBox('仍有系统设置待恢复。请先启动云弦，在设置中完成恢复，再从托盘退出并重新卸载。', mbError, MB_OK, IDOK);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Value, Owned: String;
begin
  if CurUninstallStep <> usUninstall then Exit;
  Owned := ExpandConstant('"{app}\yunxian.exe" --autostart');
  if RegQueryStringValue(HKCU, RunKey, 'Yunxian', Value) and
     (CompareText(Trim(Value), Owned) = 0) then begin
    if not RegDeleteValue(HKCU, RunKey, 'Yunxian') then
      RaiseException('无法移除云弦的开机启动项。请检查当前用户的注册表权限。');
  end;
end;
