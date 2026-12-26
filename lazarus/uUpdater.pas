unit uUpdater;

{$mode objfpc}{$H+}
{$WARN 5024 OFF}

interface

uses
  Classes, SysUtils, Forms, Controls, Graphics, Dialogs, StdCtrls, ComCtrls,
  ExtCtrls, LCLIntf, IniFiles, fpjson, jsonparser, DateUtils, Windows, Process;

const
  APP_UPDATE_VERSION        = '1.0.0';
  GITHUB_RELEASE_API_URL    = 'https://api.github.com/repos/thaidelphi/transmission-mod/releases/latest';
  GITHUB_RELEASE_ASSET_NAME = 'transmission_laz.exe';
  GITHUB_RELEASES_PAGE_URL  = 'https://github.com/thaidelphi/transmission-mod/releases/latest';
  UPDATE_USER_AGENT         = 'transmission-laz-updater/1.0';
  AUTO_CHECK_INTERVAL_SECS  = 86400; // 24 hours

type
  TUpdateReleaseInfo = record
    TagName: string;
    Title: string;
    Notes: string;
    PublishedAt: string;
    HtmlUrl: string;
    AssetName: string;
    AssetUrl: string;
    AssetSize: Int64;
    FoundAsset: Boolean;
  end;
  PUpdateReleaseInfo = ^TUpdateReleaseInfo;

  TUpdateProgressEvent = procedure(BytesDone, BytesTotal: Int64) of object;
  TUpdateFoundEvent = procedure(const Info: TUpdateReleaseInfo) of object;

procedure CleanupOldUpdateFiles;
function GetInstalledVersion(const IniPath: string): string;
procedure SaveInstalledVersion(const IniPath, VersionTag: string);
function GetAutoCheckUpdates(const IniPath: string): Boolean;
procedure SetAutoCheckUpdates(const IniPath: string; Enabled: Boolean);
function ShouldRunAutoUpdateCheck(const IniPath: string): Boolean;
procedure MarkAutoUpdateChecked(const IniPath: string);
function CompareVersionTags(const VerA, VerB: string): Integer;
function CheckLatestRelease(out Info: TUpdateReleaseInfo; out ErrMsg: string): Boolean;
function DownloadUpdateFile(const Url, DestPath: string; ExpectedSize: Int64;
  OnProgress: TUpdateProgressEvent; out ErrMsg: string): Boolean;
function LaunchSelfUpdateAndExit(const NewExePath, NewVersionTag, IniPath: string;
  out ErrMsg: string): Boolean;

function ShowUpdateDialog(Owner: TComponent; const IniPath: string;
  PreloadedInfo: PUpdateReleaseInfo; OnBeforeRestart: TNotifyEvent): Boolean;

procedure StartBackgroundUpdateCheck(const IniPath: string; OnFound: TUpdateFoundEvent);

implementation

const
  INTERNET_OPEN_TYPE_PRECONFIG = 0;
  INTERNET_FLAG_RELOAD         = DWORD($80000000);
  INTERNET_FLAG_NO_CACHE_WRITE = DWORD($04000000);
  INTERNET_FLAG_SECURE         = DWORD($00800000);
  HTTP_QUERY_STATUS_CODE       = 19;
  HTTP_QUERY_CONTENT_LENGTH    = 5;
  HTTP_QUERY_FLAG_NUMBER       = DWORD($20000000);

type
  HINTERNET = Pointer;

function InternetOpenW(lpszAgent: PWideChar; dwAccessType: DWORD;
  lpszProxy, lpszProxyBypass: PWideChar; dwFlags: DWORD): HINTERNET;
  stdcall; external 'wininet.dll';

function InternetOpenUrlW(hInternet: HINTERNET; lpszUrl, lpszHeaders: PWideChar;
  dwHeadersLength: DWORD; dwFlags: DWORD; dwContext: DWORD_PTR): HINTERNET;
  stdcall; external 'wininet.dll';

function HttpQueryInfoW(hRequest: HINTERNET; dwInfoLevel: DWORD;
  lpvBuffer: Pointer; var lpdwBufferLength: DWORD; var lpdwIndex: DWORD): BOOL;
  stdcall; external 'wininet.dll';

function InternetReadFile(hFile: HINTERNET; lpBuffer: Pointer;
  dwNumberOfBytesToRead: DWORD; var lpdwNumberOfBytesRead: DWORD): BOOL;
  stdcall; external 'wininet.dll';

function InternetCloseHandle(hInternet: HINTERNET): BOOL;
  stdcall; external 'wininet.dll';

function WinInetGetLastStatus(hUrl: HINTERNET): DWORD;
var
  Code, Len, Idx: DWORD;
begin
  Result := 0;
  Code := 0;
  Len := SizeOf(Code);
  Idx := 0;
  if HttpQueryInfoW(hUrl, HTTP_QUERY_STATUS_CODE or HTTP_QUERY_FLAG_NUMBER, @Code, Len, Idx) then
    Result := Code;
end;

function WinInetGetContentLength(hUrl: HINTERNET): Int64;
var
  Buf: array[0..63] of WideChar;
  Len, Idx: DWORD;
  S: string;
begin
  Result := 0;
  Len := SizeOf(Buf);
  Idx := 0;
  FillChar(Buf, SizeOf(Buf), 0);
  if HttpQueryInfoW(hUrl, HTTP_QUERY_CONTENT_LENGTH, @Buf[0], Len, Idx) then
  begin
    S := UTF8Encode(WideString(PWideChar(@Buf[0])));
    Result := StrToInt64Def(Trim(S), 0);
  end;
end;

function HttpGetStringWinInet(const Url, ExtraHeaders: string; out Body, ErrMsg: string): Boolean;
var
  hNet, hUrl: HINTERNET;
  WUrl, WHeaders, WAgent: WideString;
  Flags, StatusCode, BytesRead: DWORD;
  Buf: array[0..8191] of Byte;
  MS: TMemoryStream;
  HeaderLen: DWORD;
  HeaderPtr: PWideChar;
begin
  Result := False;
  Body := '';
  ErrMsg := '';
  WAgent := UTF8Decode(UPDATE_USER_AGENT);
  WUrl := UTF8Decode(Url);
  hNet := InternetOpenW(PWideChar(WAgent), INTERNET_OPEN_TYPE_PRECONFIG, nil, nil, 0);
  if hNet = nil then
  begin
    ErrMsg := Format('InternetOpen failed (error %d)', [GetLastError]);
    Exit;
  end;
  try
    Flags := INTERNET_FLAG_RELOAD or INTERNET_FLAG_NO_CACHE_WRITE;
    if Pos('https://', LowerCase(Url)) = 1 then
      Flags := Flags or INTERNET_FLAG_SECURE;

    if ExtraHeaders <> '' then
    begin
      WHeaders := UTF8Decode(ExtraHeaders);
      HeaderPtr := PWideChar(WHeaders);
      HeaderLen := Length(WHeaders);
    end
    else
    begin
      HeaderPtr := nil;
      HeaderLen := 0;
    end;

    hUrl := InternetOpenUrlW(hNet, PWideChar(WUrl), HeaderPtr, HeaderLen, Flags, 0);
    if hUrl = nil then
    begin
      ErrMsg := Format('Failed to connect to GitHub (error %d)', [GetLastError]);
      Exit;
    end;
    try
      StatusCode := WinInetGetLastStatus(hUrl);
      if StatusCode = 404 then
      begin
        ErrMsg := 'No published releases found on GitHub yet (HTTP 404).';
        Exit;
      end;
      if (StatusCode <> 0) and ((StatusCode < 200) or (StatusCode >= 300)) then
      begin
        ErrMsg := Format('GitHub returned HTTP %d.', [StatusCode]);
        Exit;
      end;

      MS := TMemoryStream.Create;
      try
        repeat
          BytesRead := 0;
          if not InternetReadFile(hUrl, @Buf[0], SizeOf(Buf), BytesRead) then
          begin
            ErrMsg := Format('Read failed (error %d)', [GetLastError]);
            Exit;
          end;
          if BytesRead > 0 then
            MS.WriteBuffer(Buf[0], BytesRead);
        until BytesRead = 0;

        SetLength(Body, MS.Size);
        if MS.Size > 0 then
        begin
          MS.Position := 0;
          MS.ReadBuffer(Body[1], MS.Size);
        end;
        Result := True;
      finally
        MS.Free;
      end;
    finally
      InternetCloseHandle(hUrl);
    end;
  finally
    InternetCloseHandle(hNet);
  end;
end;

function DownloadUpdateFile(const Url, DestPath: string; ExpectedSize: Int64;
  OnProgress: TUpdateProgressEvent; out ErrMsg: string): Boolean;
var
  hNet, hUrl: HINTERNET;
  WUrl, WAgent: WideString;
  Flags, StatusCode, BytesRead: DWORD;
  Buf: array[0..32767] of Byte;
  FS: TFileStream;
  TotalSize, DoneBytes: Int64;
begin
  Result := False;
  ErrMsg := '';
  WAgent := UTF8Decode(UPDATE_USER_AGENT);
  WUrl := UTF8Decode(Url);
  hNet := InternetOpenW(PWideChar(WAgent), INTERNET_OPEN_TYPE_PRECONFIG, nil, nil, 0);
  if hNet = nil then
  begin
    ErrMsg := Format('InternetOpen failed (error %d)', [GetLastError]);
    Exit;
  end;
  try
    Flags := INTERNET_FLAG_RELOAD or INTERNET_FLAG_NO_CACHE_WRITE;
    if Pos('https://', LowerCase(Url)) = 1 then
      Flags := Flags or INTERNET_FLAG_SECURE;

    hUrl := InternetOpenUrlW(hNet, PWideChar(WUrl), nil, 0, Flags, 0);
    if hUrl = nil then
    begin
      ErrMsg := Format('Failed to start download (error %d)', [GetLastError]);
      Exit;
    end;
    try
      StatusCode := WinInetGetLastStatus(hUrl);
      if (StatusCode <> 0) and ((StatusCode < 200) or (StatusCode >= 300)) then
      begin
        ErrMsg := Format('Download server returned HTTP %d.', [StatusCode]);
        Exit;
      end;

      TotalSize := WinInetGetContentLength(hUrl);
      if TotalSize <= 0 then
        TotalSize := ExpectedSize;

      FS := TFileStream.Create(DestPath, fmCreate);
      try
        DoneBytes := 0;
        repeat
          BytesRead := 0;
          if not InternetReadFile(hUrl, @Buf[0], SizeOf(Buf), BytesRead) then
          begin
            ErrMsg := Format('Download failed (error %d)', [GetLastError]);
            Exit;
          end;
          if BytesRead > 0 then
          begin
            FS.WriteBuffer(Buf[0], BytesRead);
            Inc(DoneBytes, BytesRead);
            if Assigned(OnProgress) then
              OnProgress(DoneBytes, TotalSize);
          end;
        until BytesRead = 0;
      finally
        FS.Free;
      end;

      if (ExpectedSize > 0) and (DoneBytes <> ExpectedSize) then
      begin
        SysUtils.DeleteFile(DestPath);
        ErrMsg := Format('Downloaded size mismatch (%d of %d bytes).', [DoneBytes, ExpectedSize]);
        Exit;
      end;

      Result := True;
    finally
      InternetCloseHandle(hUrl);
    end;
  finally
    InternetCloseHandle(hNet);
  end;
end;

procedure CleanupOldUpdateFiles;
var
  Dir: string;
begin
  Dir := ExtractFilePath(ParamStr(0));
  if FileExists(Dir + 'transmission_laz.exe.old') then
    SysUtils.DeleteFile(Dir + 'transmission_laz.exe.old');
  if FileExists(Dir + 'transmission_laz.exe.new') then
    SysUtils.DeleteFile(Dir + 'transmission_laz.exe.new');
end;

function GetInstalledVersion(const IniPath: string): string;
var
  Ini: TIniFile;
  IniVer: string;
begin
  Result := APP_UPDATE_VERSION;
  if not FileExists(IniPath) then Exit;
  Ini := TIniFile.Create(IniPath);
  try
    IniVer := Trim(Ini.ReadString('Update', 'CurrentVersion', ''));
    if (IniVer <> '') and (CompareVersionTags(IniVer, APP_UPDATE_VERSION) > 0) then
      Result := IniVer
    else
      Result := APP_UPDATE_VERSION;
  finally
    Ini.Free;
  end;
end;

procedure SaveInstalledVersion(const IniPath, VersionTag: string);
var
  Ini: TIniFile;
begin
  try
    Ini := TIniFile.Create(IniPath);
    try
      Ini.WriteString('Update', 'CurrentVersion', Trim(VersionTag));
    finally
      Ini.Free;
    end;
  except
  end;
end;

function GetAutoCheckUpdates(const IniPath: string): Boolean;
var
  Ini: TIniFile;
begin
  Result := True;
  if not FileExists(IniPath) then Exit;
  Ini := TIniFile.Create(IniPath);
  try
    Result := Ini.ReadBool('Update', 'AutoCheck', True);
  finally
    Ini.Free;
  end;
end;

procedure SetAutoCheckUpdates(const IniPath: string; Enabled: Boolean);
var
  Ini: TIniFile;
begin
  try
    Ini := TIniFile.Create(IniPath);
    try
      Ini.WriteBool('Update', 'AutoCheck', Enabled);
    finally
      Ini.Free;
    end;
  except
  end;
end;

function ShouldRunAutoUpdateCheck(const IniPath: string): Boolean;
var
  Ini: TIniFile;
  LastUnix, NowUnix: Int64;
begin
  Result := False;
  if not GetAutoCheckUpdates(IniPath) then Exit;
  NowUnix := DateTimeToUnix(Now, False);
  LastUnix := 0;
  if FileExists(IniPath) then
  begin
    Ini := TIniFile.Create(IniPath);
    try
      LastUnix := Ini.ReadInt64('Update', 'LastCheckUnix', 0);
    finally
      Ini.Free;
    end;
  end;
  Result := (NowUnix - LastUnix) >= AUTO_CHECK_INTERVAL_SECS;
end;

procedure MarkAutoUpdateChecked(const IniPath: string);
var
  Ini: TIniFile;
begin
  try
    Ini := TIniFile.Create(IniPath);
    try
      Ini.WriteInt64('Update', 'LastCheckUnix', DateTimeToUnix(Now, False));
    finally
      Ini.Free;
    end;
  except
  end;
end;

function NormalizeVerPart(const S: string; out Parts: array of Integer; out Count: Integer): Boolean;
var
  Clean, Tok: string;
  P, I: Integer;
begin
  Result := False;
  Count := 0;
  for I := Low(Parts) to High(Parts) do
    Parts[I] := 0;
  Clean := Trim(S);
  if (Clean <> '') and ((Clean[1] = 'v') or (Clean[1] = 'V')) then
    Delete(Clean, 1, 1);
  // strip pre-release / build metadata
  P := Pos('-', Clean);
  if P > 0 then Clean := Copy(Clean, 1, P - 1);
  P := Pos('+', Clean);
  if P > 0 then Clean := Copy(Clean, 1, P - 1);
  if Clean = '' then Exit;

  while (Clean <> '') and (Count < Length(Parts)) do
  begin
    P := Pos('.', Clean);
    if P > 0 then
    begin
      Tok := Copy(Clean, 1, P - 1);
      Delete(Clean, 1, P);
    end
    else
    begin
      Tok := Clean;
      Clean := '';
    end;
    if not TryStrToInt(Tok, Parts[Count]) then
      Exit(False);
    Inc(Count);
  end;
  Result := Count > 0;
end;

function CompareVersionTags(const VerA, VerB: string): Integer;
var
  PartsA, PartsB: array[0..3] of Integer;
  CntA, CntB, I: Integer;
begin
  if NormalizeVerPart(VerA, PartsA, CntA) and NormalizeVerPart(VerB, PartsB, CntB) then
  begin
    for I := 0 to 3 do
    begin
      if PartsA[I] < PartsB[I] then Exit(-1);
      if PartsA[I] > PartsB[I] then Exit(1);
    end;
    Exit(0);
  end;
  Result := CompareText(Trim(VerA), Trim(VerB));
end;

function JsonStrField(Obj: TJSONObject; const Key: string): string;
var
  D: TJSONData;
begin
  Result := '';
  if Obj = nil then Exit;
  D := Obj.Find(Key);
  if (D <> nil) and (D.JSONType = jtString) then
    Result := D.AsString;
end;

function CheckLatestRelease(out Info: TUpdateReleaseInfo; out ErrMsg: string): Boolean;
var
  RawJson: string;
  Parsed: TJSONData;
  Root, AssetObj: TJSONObject;
  Assets: TJSONArray;
  I: Integer;
  NameStr, DlUrl: string;
  SizeData: TJSONData;
begin
  Result := False;
  ErrMsg := '';
  FillChar(Info, SizeOf(Info), 0);
  Info.HtmlUrl := GITHUB_RELEASES_PAGE_URL;

  if not HttpGetStringWinInet(GITHUB_RELEASE_API_URL,
       'Accept: application/vnd.github+json'#13#10, RawJson, ErrMsg) then
    Exit;

  Parsed := nil;
  try
    Parsed := GetJSON(RawJson);
  except
    on E: Exception do
    begin
      ErrMsg := 'Invalid release JSON: ' + E.Message;
      Exit;
    end;
  end;

  try
    if (Parsed = nil) or (Parsed.JSONType <> jtObject) then
    begin
      ErrMsg := 'Unexpected GitHub API response format.';
      Exit;
    end;

    Root := TJSONObject(Parsed);
    Info.TagName := JsonStrField(Root, 'tag_name');
    Info.Title := JsonStrField(Root, 'name');
    Info.Notes := JsonStrField(Root, 'body');
    Info.PublishedAt := JsonStrField(Root, 'published_at');
    if JsonStrField(Root, 'html_url') <> '' then
      Info.HtmlUrl := JsonStrField(Root, 'html_url');

    if Info.TagName = '' then
    begin
      ErrMsg := 'Latest release has no tag_name.';
      Exit;
    end;

    Assets := Root.Find('assets') as TJSONArray;
    if Assets <> nil then
    begin
      for I := 0 to Assets.Count - 1 do
      begin
        if Assets.Items[I].JSONType <> jtObject then Continue;
        AssetObj := TJSONObject(Assets.Items[I]);
        NameStr := JsonStrField(AssetObj, 'name');
        DlUrl := JsonStrField(AssetObj, 'browser_download_url');
        if SameText(NameStr, GITHUB_RELEASE_ASSET_NAME) and (DlUrl <> '') then
        begin
          Info.AssetName := NameStr;
          Info.AssetUrl := DlUrl;
          SizeData := AssetObj.Find('size');
          if (SizeData <> nil) and (SizeData.JSONType in [jtNumber]) then
            Info.AssetSize := SizeData.AsInt64;
          Info.FoundAsset := True;
          Break;
        end;
      end;
    end;

    Result := True;
  finally
    Parsed.Free;
  end;
end;

function IsValidPeExecutable(const FilePath: string): Boolean;
var
  FS: TFileStream;
  Sig: array[0..1] of AnsiChar;
begin
  Result := False;
  if not FileExists(FilePath) then Exit;
  try
    FS := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
    try
      if FS.Size < 65536 then Exit;
      Sig[0] := #0; Sig[1] := #0;
      FS.ReadBuffer(Sig[0], 2);
      Result := (Sig[0] = 'M') and (Sig[1] = 'Z');
    finally
      FS.Free;
    end;
  except
    Result := False;
  end;
end;

function LaunchSelfUpdateAndExit(const NewExePath, NewVersionTag, IniPath: string;
  out ErrMsg: string): Boolean;
var
  TargetExe, BackupExe, ScriptPath: string;
  SL: TStringList;
  Proc: TProcess;
begin
  Result := False;
  ErrMsg := '';
  if not IsValidPeExecutable(NewExePath) then
  begin
    ErrMsg := 'Downloaded file is not a valid Windows executable.';
    Exit;
  end;

  TargetExe := ParamStr(0);
  BackupExe := TargetExe + '.old';
  ScriptPath := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'transmission_laz_update.cmd';

  SL := TStringList.Create;
  try
    SL.Add('@echo off');
    SL.Add('setlocal');
    SL.Add(Format('set "PID=%d"', [GetCurrentProcessId]));
    SL.Add(Format('set "SRC=%s"', [NewExePath]));
    SL.Add(Format('set "DST=%s"', [TargetExe]));
    SL.Add(Format('set "BAK=%s"', [BackupExe]));
    SL.Add('set /a TRIES=0');
    SL.Add(':wait');
    SL.Add('set /a TRIES+=1');
    SL.Add('if %TRIES% gtr 60 goto replace');
    SL.Add('tasklist /FI "PID eq %PID%" 2>NUL | find /I "%PID%" >NUL');
    SL.Add('if not errorlevel 1 (');
    SL.Add('  timeout /t 1 /nobreak >NUL');
    SL.Add('  goto wait');
    SL.Add(')');
    SL.Add(':replace');
    SL.Add('if exist "%BAK%" del /f /q "%BAK%" >NUL 2>&1');
    SL.Add('if exist "%DST%" move /y "%DST%" "%BAK%" >NUL 2>&1');
    SL.Add('move /y "%SRC%" "%DST%" >NUL 2>&1');
    SL.Add('if errorlevel 1 (');
    SL.Add('  if exist "%BAK%" move /y "%BAK%" "%DST%" >NUL 2>&1');
    SL.Add('  exit /b 1');
    SL.Add(')');
    SL.Add('start "" "%DST%"');
    SL.Add('del /f /q "%~f0" >NUL 2>&1');
    try
      SL.SaveToFile(ScriptPath);
    except
      on E: Exception do
      begin
        ErrMsg := 'Cannot write updater script: ' + E.Message;
        Exit;
      end;
    end;
  finally
    SL.Free;
  end;

  if Trim(NewVersionTag) <> '' then
    SaveInstalledVersion(IniPath, NewVersionTag);

  Proc := TProcess.Create(nil);
  try
    Proc.Executable := 'cmd.exe';
    Proc.Parameters.Add('/c');
    Proc.Parameters.Add(ScriptPath);
    Proc.Options := [poNoConsole];
    Proc.ShowWindow := swoHide;
    try
      Proc.Execute;
      Result := True;
    except
      on E: Exception do
        ErrMsg := 'Failed to launch updater script: ' + E.Message;
    end;
  finally
    Proc.Free;
  end;
end;

{ Update Dialog UI }

type
  TUpdateDialogForm = class(TForm)
  public
    IniPath: string;
    Info: TUpdateReleaseInfo;
    HasInfo: Boolean;
    InstalledVer: string;
    RestartRequested: Boolean;
    OnBeforeRestart: TNotifyEvent;

    LblStatus: TLabel;
    LblVersions: TLabel;
    MemNotes: TMemo;
    ProgressBar: TProgressBar;
    ChkAutoCheck: TCheckBox;
    BtnCheck: TButton;
    BtnUpdate: TButton;
    BtnOpenWeb: TButton;
    BtnClose: TButton;

    procedure ApplyInfoUI;
    procedure DoCheckClick(Sender: TObject);
    procedure DoDownloadProgress(BytesDone, BytesTotal: Int64);
    procedure DoUpdateClick(Sender: TObject);
    procedure DoOpenWebClick(Sender: TObject);
    procedure DoAutoCheckChange(Sender: TObject);
  end;

procedure TUpdateDialogForm.ApplyInfoUI;
var
  Cmp: Integer;
begin
  if not HasInfo then
  begin
    LblVersions.Caption := Format('Current version: %s', [InstalledVer]);
    BtnUpdate.Enabled := False;
    Exit;
  end;

  LblVersions.Caption := Format('Current: %s   |   Latest: %s', [InstalledVer, Info.TagName]);
  if Trim(Info.Notes) <> '' then
    MemNotes.Text := StringReplace(Info.Notes, #10, LineEnding, [rfReplaceAll])
  else
    MemNotes.Text := '(No release notes provided.)';

  Cmp := CompareVersionTags(Info.TagName, InstalledVer);
  if Cmp > 0 then
  begin
    if Info.FoundAsset then
    begin
      LblStatus.Caption := Format('New version available: %s (%s)', [Info.TagName, Info.Title]);
      BtnUpdate.Enabled := True;
    end
    else
    begin
      LblStatus.Caption := Format('New version %s found, but %s is not attached.',
        [Info.TagName, GITHUB_RELEASE_ASSET_NAME]);
      BtnUpdate.Enabled := False;
    end;
  end
  else
  begin
    LblStatus.Caption := 'You are already running the latest version.';
    BtnUpdate.Enabled := False;
  end;
end;

procedure TUpdateDialogForm.DoCheckClick(Sender: TObject);
var
  ErrMsg: string;
begin
  BtnCheck.Enabled := False;
  BtnUpdate.Enabled := False;
  LblStatus.Caption := 'Checking GitHub Releases...';
  Application.ProcessMessages;
  try
    if CheckLatestRelease(Info, ErrMsg) then
    begin
      HasInfo := True;
      MarkAutoUpdateChecked(IniPath);
      ApplyInfoUI;
    end
    else
    begin
      LblStatus.Caption := 'Update check failed: ' + ErrMsg;
    end;
  finally
    BtnCheck.Enabled := True;
  end;
end;

procedure TUpdateDialogForm.DoDownloadProgress(BytesDone, BytesTotal: Int64);
begin
  if BytesTotal > 0 then
  begin
    ProgressBar.Style := pbstNormal;
    ProgressBar.Max := 100;
    ProgressBar.Position := Round((BytesDone / BytesTotal) * 100);
    LblStatus.Caption := Format('Downloading update... %.1f / %.1f MB (%d%%)',
      [BytesDone / (1024 * 1024), BytesTotal / (1024 * 1024), ProgressBar.Position]);
  end
  else
  begin
    ProgressBar.Style := pbstMarquee;
    LblStatus.Caption := Format('Downloading update... %.1f MB', [BytesDone / (1024 * 1024)]);
  end;
  Application.ProcessMessages;
end;

procedure TUpdateDialogForm.DoUpdateClick(Sender: TObject);
var
  NewExePath, ErrMsg: string;
begin
  if (not HasInfo) or (not Info.FoundAsset) then Exit;

  if MessageDlg('Update Transmission',
       Format('Download and install version %s now?' + LineEnding +
              'The app will restart automatically when ready.', [Info.TagName]),
       mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
    Exit;

  BtnCheck.Enabled := False;
  BtnUpdate.Enabled := False;
  BtnClose.Enabled := False;
  ProgressBar.Visible := True;
  ProgressBar.Position := 0;
  NewExePath := ExtractFilePath(ParamStr(0)) + 'transmission_laz.exe.new';

  try
    if not DownloadUpdateFile(Info.AssetUrl, NewExePath, Info.AssetSize, @DoDownloadProgress, ErrMsg) then
    begin
      LblStatus.Caption := 'Download failed: ' + ErrMsg;
      MessageDlg('Update Failed', ErrMsg, mtError, [mbOK], 0);
      BtnCheck.Enabled := True;
      BtnUpdate.Enabled := True;
      BtnClose.Enabled := True;
      Exit;
    end;

    LblStatus.Caption := 'Preparing to restart and apply update...';
    Application.ProcessMessages;

    if Assigned(OnBeforeRestart) then
      OnBeforeRestart(Self);

    if not LaunchSelfUpdateAndExit(NewExePath, Info.TagName, IniPath, ErrMsg) then
    begin
      LblStatus.Caption := 'Failed to apply update: ' + ErrMsg;
      MessageDlg('Update Failed', ErrMsg, mtError, [mbOK], 0);
      BtnCheck.Enabled := True;
      BtnUpdate.Enabled := True;
      BtnClose.Enabled := True;
      Exit;
    end;

    RestartRequested := True;
    ModalResult := mrOk;
  except
    on E: Exception do
    begin
      LblStatus.Caption := 'Update error: ' + E.Message;
      BtnCheck.Enabled := True;
      BtnUpdate.Enabled := True;
      BtnClose.Enabled := True;
    end;
  end;
end;

procedure TUpdateDialogForm.DoOpenWebClick(Sender: TObject);
begin
  if HasInfo and (Info.HtmlUrl <> '') then
    OpenURL(Info.HtmlUrl)
  else
    OpenURL(GITHUB_RELEASES_PAGE_URL);
end;

procedure TUpdateDialogForm.DoAutoCheckChange(Sender: TObject);
begin
  SetAutoCheckUpdates(IniPath, ChkAutoCheck.Checked);
end;

function ShowUpdateDialog(Owner: TComponent; const IniPath: string;
  PreloadedInfo: PUpdateReleaseInfo; OnBeforeRestart: TNotifyEvent): Boolean;
var
  F: TUpdateDialogForm;
begin
  Result := False;
  F := TUpdateDialogForm.CreateNew(Owner);
  try
    F.Caption := 'Check for Updates';
    F.Position := poMainFormCenter;
    F.BorderStyle := bsDialog;
    F.ClientWidth := 500;
    F.ClientHeight := 340;
    F.IniPath := IniPath;
    F.InstalledVer := GetInstalledVersion(IniPath);
    F.OnBeforeRestart := OnBeforeRestart;
    F.RestartRequested := False;

    F.LblStatus := TLabel.Create(F);
    F.LblStatus.Parent := F;
    F.LblStatus.Left := 16; F.LblStatus.Top := 14; F.LblStatus.Width := 468;
    F.LblStatus.AutoSize := False;
    F.LblStatus.Font.Style := [fsBold];
    F.LblStatus.Caption := 'Click "Check Now" to look for updates on GitHub Releases.';

    F.LblVersions := TLabel.Create(F);
    F.LblVersions.Parent := F;
    F.LblVersions.Left := 16; F.LblVersions.Top := 38; F.LblVersions.Width := 468;
    F.LblVersions.Caption := Format('Current version: %s', [F.InstalledVer]);

    F.MemNotes := TMemo.Create(F);
    F.MemNotes.Parent := F;
    F.MemNotes.Left := 16; F.MemNotes.Top := 64;
    F.MemNotes.Width := 468; F.MemNotes.Height := 168;
    F.MemNotes.ReadOnly := True;
    F.MemNotes.ScrollBars := ssVertical;
    F.MemNotes.Text := 'Release notes will appear here after checking.';

    F.ProgressBar := TProgressBar.Create(F);
    F.ProgressBar.Parent := F;
    F.ProgressBar.Left := 16; F.ProgressBar.Top := 242;
    F.ProgressBar.Width := 468; F.ProgressBar.Height := 18;
    F.ProgressBar.Visible := False;

    F.ChkAutoCheck := TCheckBox.Create(F);
    F.ChkAutoCheck.Parent := F;
    F.ChkAutoCheck.Left := 16; F.ChkAutoCheck.Top := 268;
    F.ChkAutoCheck.Caption := 'Check for updates automatically on startup';
    F.ChkAutoCheck.Checked := GetAutoCheckUpdates(IniPath);
    F.ChkAutoCheck.OnChange := @F.DoAutoCheckChange;

    F.BtnCheck := TButton.Create(F);
    F.BtnCheck.Parent := F;
    F.BtnCheck.Left := 16; F.BtnCheck.Top := 298; F.BtnCheck.Width := 100; F.BtnCheck.Height := 28;
    F.BtnCheck.Caption := 'Check Now';
    F.BtnCheck.OnClick := @F.DoCheckClick;

    F.BtnOpenWeb := TButton.Create(F);
    F.BtnOpenWeb.Parent := F;
    F.BtnOpenWeb.Left := 124; F.BtnOpenWeb.Top := 298; F.BtnOpenWeb.Width := 108; F.BtnOpenWeb.Height := 28;
    F.BtnOpenWeb.Caption := 'Releases Page';
    F.BtnOpenWeb.OnClick := @F.DoOpenWebClick;

    F.BtnUpdate := TButton.Create(F);
    F.BtnUpdate.Parent := F;
    F.BtnUpdate.Left := 260; F.BtnUpdate.Top := 298; F.BtnUpdate.Width := 130; F.BtnUpdate.Height := 28;
    F.BtnUpdate.Caption := 'Update && Restart';
    F.BtnUpdate.Enabled := False;
    F.BtnUpdate.OnClick := @F.DoUpdateClick;

    F.BtnClose := TButton.Create(F);
    F.BtnClose.Parent := F;
    F.BtnClose.Left := 398; F.BtnClose.Top := 298; F.BtnClose.Width := 86; F.BtnClose.Height := 28;
    F.BtnClose.Caption := 'Close';
    F.BtnClose.Cancel := True;
    F.BtnClose.ModalResult := mrCancel;

    if PreloadedInfo <> nil then
    begin
      F.Info := PreloadedInfo^;
      F.HasInfo := True;
      F.ApplyInfoUI;
    end
    else
    begin
      F.Show;
      Application.ProcessMessages;
      F.DoCheckClick(nil);
      F.Hide;
    end;

    F.ShowModal;
    Result := F.RestartRequested;
  finally
    F.Free;
  end;
end;

{ Background Auto-Check Thread }

type
  TAutoUpdateCheckThread = class(TThread)
  private
    FIniPath: string;
    FOnFound: TUpdateFoundEvent;
    FInfo: TUpdateReleaseInfo;
    procedure NotifyFound;
  protected
    procedure Execute; override;
  public
    constructor Create(const AIniPath: string; AOnFound: TUpdateFoundEvent);
  end;

constructor TAutoUpdateCheckThread.Create(const AIniPath: string; AOnFound: TUpdateFoundEvent);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FIniPath := AIniPath;
  FOnFound := AOnFound;
  Start;
end;

procedure TAutoUpdateCheckThread.NotifyFound;
begin
  if Assigned(FOnFound) then
    FOnFound(FInfo);
end;

procedure TAutoUpdateCheckThread.Execute;
var
  ErrMsg, CurVer: string;
begin
  if CheckLatestRelease(FInfo, ErrMsg) then
  begin
    MarkAutoUpdateChecked(FIniPath);
    CurVer := GetInstalledVersion(FIniPath);
    if (CompareVersionTags(FInfo.TagName, CurVer) > 0) and FInfo.FoundAsset then
      Synchronize(@NotifyFound);
  end;
end;

procedure StartBackgroundUpdateCheck(const IniPath: string; OnFound: TUpdateFoundEvent);
begin
  if ShouldRunAutoUpdateCheck(IniPath) then
    TAutoUpdateCheckThread.Create(IniPath, OnFound);
end;

end.
