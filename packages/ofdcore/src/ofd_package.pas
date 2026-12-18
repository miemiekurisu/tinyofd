unit ofd_package;
{$mode delphiunicode}{$H+}

{ OFD 包 (ZIP 文件) 处理单元
  Phase 1: Full extraction with budget checks and cleanup.
  TODO: Replace with streaming ZIP reads when TZipFile API is available. }

interface

uses
  Classes, SysUtils, Math, SyncObjs, Zipper, ofd_errors;

const
  cMaxZipEntries = 20000;
  cMaxSingleEntryBytes = 256 * 1024 * 1024; { 256 MiB }
  cMaxTotalUncompressedBytes = 2 * 1024 * 1024 * 1024; { 2 GiB }

type

  { OFD 包 }
  TOFDPackage = class
  private
    FFileName: String;
    FExtractDir: String;
    FEntries: TStringList;
    { Lazy case-insensitive index over FEntries for ASCII entry names, giving
      O(1) HasEntry/OpenStream lookups instead of the O(N) linear scan. Only
      ASCII names are indexed (OFD paths are ASCII in practice); non-ASCII
      searches fall back to the exact linear scan, preserving CompareText
      Unicode-fold semantics and first-match order. }
    FNameIndex: TStringList;
    FNameIndexValid: Boolean;
    { Serializes lazy extraction within one package: the main thread and the
      render worker may open the same package concurrently, and two
      TUnZipper runs writing the same output file corrupt it. }
    FExtractLock: TCriticalSection;
    procedure ReadCentralDirectory;
    function FindEntryIndex(const AName: String): Integer;
    procedure EnsureNameIndex;
    function IsAsciiName(const AName: String): Boolean;
    procedure CheckPathSecurity(const APath: String);
    procedure DeleteDir(const ADir: String);
    procedure DeleteDirUnlocked(const ADir: String);
    function EntryDiskPath(const AEntryName: String): String;
    function GetExtractRootDir: String;
    procedure CleanupStaleExtractDirs(const ARoot: String);
    function ParseExtractOwner(const ADirName: String): Integer;
    { Requires FExtractLock. Extracts one entry if needed and returns the path
      paszlib wrote it to, using the archive's own spelling. Empty when the
      package is closed. }
    function ExtractEntryLocked(const AInternalPath: String): String;
  public
    constructor Create;
    destructor Destroy; override;

    { 打开 OFD 文件，验证 ZIP 结构 }
    procedure Open(const AFileName: String);

    { Extract an entry lazily (on first read) so opening a large OFD does not
      decompress every image/font/XML up front. }
    procedure EnsureExtracted(const AInternalPath: String);

    { 关闭包 }
    procedure Close;

    { 是否已打开 }
    function IsOpen: Boolean;

    { 获取内部文件列表 }
    function GetEntries: TStringList;

    { 检查指定内部路径是否存在 }
    function HasEntry(const AInternalPath: String): Boolean;

    { 读取内部文件内容为 TBytes }
    function ReadAsBytes(const AInternalPath: String): TBytes;

    { 读取内部文件内容为 String (UTF-8) }
    function ReadAsString(const AInternalPath: String): String;

    { 读取内部文件内容为 TStream (调用者负责释放) }
    function OpenStream(const AInternalPath: String): TStream;

    { 验证是否为有效的 OFD 包 }
    class function IsValidOFD(const AFileName: String): Boolean;

    { 获取 OFD 外部文件路径 }
    property FileName: String read FFileName;

    { 当前（或最近一次）解包目录，含唯一化后缀；未打开时为空。
      公开用于测试同一进程内连续打开两个包时目录名互不冲突。 }
    property ExtractDir: String read FExtractDir;
  end;

implementation

{$IFDEF UNIX}
uses
  BaseUnix;
{$ENDIF}
{$IFDEF WINDOWS}
uses
  Windows;
{$ENDIF}

{ Process-wide sequence number making extract dir names unique even when two
  packages open within the same GetTickCount tick (GetTickCount resolution is
  ~1ms on some platforms, so PID+tick alone can collide). }
var
  ExtractDirSeq: Integer = 0;

{ Protects directory enumeration/deletion shared by cleanup and Close.
  FPC's FindFirst/FindNext on darwin share one readdir buffer, so two
  concurrent scans (or a scan nested inside another one) truncate each other. }
CleanupLock: TCriticalSection;

{ Is the process that owns an extract dir still running? Only a positive
  "gone" answer lets the cleaner delete the dir; access-denied or any unknown
  state is treated as alive so a live package's files are never removed by a
  concurrent instance. }
function ProcessIsAlive(APid: Integer): Boolean;
{$IFDEF WINDOWS}
var
  H: THandle;
  ExitCode: DWORD;
{$ENDIF}
begin
  if APid <= 0 then
    Exit(False);                      { legacy name without a PID: stale }
  if APid = Integer(GetProcessID) then
    Exit(True);
  Result := True;
{$IFDEF UNIX}
  { Signal 0 checks existence without delivering a signal. errno EPERM means
    the process exists but belongs to another user: keep its files. }
  if fpKill(APid, 0) <> 0 then
  begin
    if fpGetErrno = ESysESRCH then
      Result := False;
  end;
{$ELSE}
  {$IFDEF WINDOWS}
  H := OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, DWORD(APid));
  if H = 0 then
  begin
    if GetLastError = ERROR_INVALID_PARAMETER then
      Result := False;
    Exit;
  end;
  try
    if GetExitCodeProcess(H, ExitCode) then
      Result := ExitCode = STILL_ACTIVE;
  finally
    CloseHandle(H);
  end;
  {$ENDIF}
{$ENDIF}
end;

{ TOFDPackage }

{ paszlib's TUnZipper chmod()s every extracted file to the unix mode stored in
  the archive's external attributes. Archives that carry no unix mode (our own
  TZipper-authored fixtures, most Windows-made zips) store 0, so files land as
  mode 000 and the follow-up read dies with EACCES "Permission denied". Restore
  a usable mode on the extracted entry plus its parent directories instead of
  trusting the stored mode. No-op on Windows, which has no such model.

  Path-based on purpose, not a recursive walk: FPC's FindFirst/FindNext on
  darwin share a single readdir buffer across handles, so a FindFirst nested
  inside a suspended FindNext loop silently truncates the outer scan. }
procedure ForceExtractedPathUsable(const ARoot, AInternalPath: String);
{$IFDEF UNIX}
  const
    cDirMode  = LongWord($1C0);   { 0700 }
    cFileMode = LongWord($180);   { 0600 }

  procedure ChmodOne(const APath: String; AMode: LongWord);
  var
    U8: RawByteString;
  begin
    if APath = '' then Exit;
    U8 := UTF8Encode(APath);
    fpChmod(PAnsiChar(U8), AMode);
  end;

  var
    Rel, Cur: String;
    P, StartPos: Integer;
  begin
    ChmodOne(ARoot, cDirMode);
    Rel := StringReplace(AInternalPath, '\', '/', [rfReplaceAll]);
    while (Length(Rel) > 0) and ((Rel[1] = '/') or (Rel[1] = '\')) do
      Delete(Rel, 1, 1);
    if Rel = '' then Exit;

    { walk down the directory components, then chmod the file itself }
    Cur := ARoot;
    StartPos := 1;
    while StartPos <= Length(Rel) do
    begin
      P := StartPos;
      while (P <= Length(Rel)) and (Rel[P] <> '/') do
        Inc(P);
      if P > Length(Rel) then Break;   { tail = file name }
      Cur := IncludeTrailingPathDelimiter(Cur) + Copy(Rel, StartPos, P - StartPos);
      ChmodOne(Cur, cDirMode);
      StartPos := P + 1;
    end;
    ChmodOne(IncludeTrailingPathDelimiter(Cur) + Copy(Rel, StartPos, MaxInt),
      cFileMode);
  end;
{$ELSE}
begin
  { Windows: no unix permission model, nothing to repair. }
end;
{$ENDIF}

constructor TOFDPackage.Create;
begin
  inherited Create;
  FEntries := TStringList.Create;
  FNameIndex := TStringList.Create;
  FNameIndex.Sorted := True;
  FNameIndex.CaseSensitive := False;
  FNameIndex.Duplicates := dupIgnore;
  FNameIndexValid := False;
  FExtractLock := TCriticalSection.Create;
  FFileName := '';
  FExtractDir := '';
end;

destructor TOFDPackage.Destroy;
begin
  if IsOpen then
    Close;
  FExtractLock.Free;
  FNameIndex.Free;
  FEntries.Free;
  inherited Destroy;
end;

procedure TOFDPackage.DeleteDir(const ADir: String);
begin
  CleanupLock.Acquire;
  try
    DeleteDirUnlocked(ADir);
  finally
    CleanupLock.Release;
  end;
end;

procedure TOFDPackage.DeleteDirUnlocked(const ADir: String);
var
  SR: TSearchRec;
  DPath, S: String;
begin
  DPath := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(DPath + '*', faAnyFile, SR) = 0 then
  begin
    repeat
      if (SR.Attr and faDirectory) <> 0 then
      begin
        if (SR.Name <> '.') and (SR.Name <> '..') then
          DeleteDirUnlocked(DPath + SR.Name);
      end
      else
      begin
        S := DPath + SR.Name;
        try DeleteFile(S) except end;
      end;
    until FindNext(SR) <> 0;
    FindClose(SR);
  end;
  try RemoveDir(ADir) except end;
end;

procedure TOFDPackage.Close;
begin
  { Take the lock BEFORE clearing FFileName: an in-flight extraction reads
    FFileName while it runs, so invalidating the package from outside the lock
    could hand TUnZipper an empty file name mid-extraction. Holding the lock
    makes the invalidation + directory removal atomic with respect to readers. }
  FExtractLock.Acquire;
  try
    FFileName := '';
    if FExtractDir <> '' then
    begin
      DeleteDir(FExtractDir);
      FExtractDir := '';
    end;
    FEntries.Clear;
    FNameIndex.Clear;
    FNameIndexValid := False;
  finally
    FExtractLock.Release;
  end;
end;

function TOFDPackage.EntryDiskPath(const AEntryName: String): String;
var
  Rel: String;
begin
  Rel := AEntryName;
  while (Length(Rel) > 0) and ((Rel[1] = '/') or (Rel[1] = '\')) do
    Rel := Copy(Rel, 2, MaxInt);
  Result := IncludeTrailingPathDelimiter(FExtractDir) +
    StringReplace(Rel, '/', PathDelim, [rfReplaceAll]);
end;

function TOFDPackage.GetExtractRootDir: String;
begin
  { Prefer project-local _tmp/ (working directory), fall back to system temp.
    System temp leaks on crash and pollutes the system disk. }
  Result := IncludeTrailingPathDelimiter(GetCurrentDir) + '_tmp';
  try
    if not DirectoryExists(Result) then
      ForceDirectories(Result);
    if not DirectoryExists(Result) then
      Result := GetTempDir;
  except
    Result := GetTempDir;
  end;
end;

function TOFDPackage.ParseExtractOwner(const ADirName: String): Integer;
var
  Sub, OwnerStr: String;
  UnderscorePos: Integer;
begin
  Result := -1;  { Legacy format without PID }
  if Pos('ofd_extract_', ADirName) <> 1 then
    Exit;
  Sub := Copy(ADirName, Length('ofd_extract_') + 1, MaxInt);
  UnderscorePos := Pos('_', Sub);
  if UnderscorePos = 0 then
    Exit;
  OwnerStr := Copy(Sub, 1, UnderscorePos - 1);
  if not TryStrToInt(OwnerStr, Result) then
    Result := -1;
end;

procedure TOFDPackage.CleanupStaleExtractDirs(const ARoot: String);
var
  SR: TSearchRec;
  ToDelete: TStringList;
  I: Integer;
begin
  { Delete extraction dirs whose owner process is gone. Live instances (this
    process or another one) keep their dirs: deleting a concurrent instance's
    dir is what broke multi-instance use. Legacy names without a PID are
    treated as stale. }
  ToDelete := TStringList.Create;
  CleanupLock.Acquire;
  try
    if FindFirst(IncludeTrailingPathDelimiter(ARoot) + 'ofd_extract_*', faDirectory, SR) = 0 then
    begin
      try
        repeat
          if ((SR.Attr and faDirectory) <> 0) and
             (SR.Name <> '.') and (SR.Name <> '..') and
             (not ProcessIsAlive(ParseExtractOwner(SR.Name))) then
            ToDelete.Add(IncludeTrailingPathDelimiter(ARoot) + SR.Name);
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    end;
    { Delete after the enumeration is closed: DeleteDirUnlocked runs its own
      FindFirst/FindNext, and nesting scans corrupts the outer one on darwin. }
    for I := 0 to ToDelete.Count - 1 do
      DeleteDirUnlocked(ToDelete[I]);
  finally
    CleanupLock.Release;
    ToDelete.Free;
  end;
end;

procedure TOFDPackage.CheckPathSecurity(const APath: String);
var
  LPath: String;
begin
  if APath = '' then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 空路径 (路径: %s)', [APath]);

  { OFD 规范中 /Document.xml 表示包根路径，需要去掉前导分隔符 }
  LPath := APath;
  while (Length(LPath) > 0) and ((LPath[1] = '/') or (LPath[1] = '\')) do
    LPath := Copy(LPath, 2, MaxInt);

  if LPath = '' then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 空路径 (路径: %s)', [APath]);

  { URL decode to catch %2e%2e etc. }
  LPath := LowerCase(LPath);
  LPath := StringReplace(LPath, '%2e', '.', [rfReplaceAll]);
  LPath := StringReplace(LPath, '%5c', '\', [rfReplaceAll]);
  LPath := StringReplace(LPath, '%2f', '/', [rfReplaceAll]);

  if (Pos('../', LPath) > 0) or (Pos('..\', LPath) > 0) then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 路径穿越尝试 (路径: %s)', [APath]);

  if (LPath = '..') or (LPath = '..\') or (LPath = '../') then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 路径穿越尝试 (路径: %s)', [APath]);

  { Check for .. at the end of segments }
  if (Pos('/..', LPath) > 0) or (Pos('\..', LPath) > 0) then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 路径穿越尝试 (路径: %s)', [APath]);

  { Check for null bytes }
  if Pos(#0, APath) > 0 then
    raise EOFDPathSecurityError.CreateFmt(
      '安全错误: 路径包含空字节 (路径: %s)', [APath]);
end;

procedure TOFDPackage.ReadCentralDirectory;
var
  UnZipper: TUnZipper;
  I: Integer;
  EntryName: String;
  ExtractRoot: String;
  TotalUncompressed: Int64;
begin
  FEntries.Clear;
  FNameIndex.Clear;
  FNameIndexValid := False;

  if not FileExists(FFileName) then
  begin
    EnsureNameIndex;
    Exit;
  end;

  { Phase 1: Create temp extraction directory in project _tmp/, cleanup stale }
  ExtractRoot := GetExtractRootDir;
  CleanupStaleExtractDirs(ExtractRoot);
  FExtractDir := IncludeTrailingPathDelimiter(ExtractRoot) + 'ofd_extract_' +
    IntToStr(GetProcessID) + '_' + IntToStr(GetTickCount) + '_' +
    IntToStr(InterLockedIncrement(ExtractDirSeq));
  ForceDirectories(FExtractDir);

  UnZipper := TUnZipper.Create;
  try
    try
      UnZipper.FileName := FFileName;
      UnZipper.OutputPath := FExtractDir;
      { Read the central directory to populate Entries (no extraction). }
      UnZipper.Examine;

      { Validate all entry paths BEFORE extraction to prevent Zip Slip }
      for I := 0 to UnZipper.Entries.Count - 1 do
      begin
        EntryName := UnZipper.Entries[I].ArchiveFileName;
        try
          CheckPathSecurity(EntryName);
        except
          on E: EOFDPathSecurityError do
            raise EOFDPathSecurityError.CreateFmt(
              '安全错误: ZIP 条目路径穿越 (条目: %s)', [EntryName]);
        end;
      end;

      { Per-entry and total uncompressed budget checks (Zip Bomb protection)
        BEFORE any extraction, fail-closed. }
      TotalUncompressed := 0;
      for I := 0 to UnZipper.Entries.Count - 1 do
      begin
        if UnZipper.Entries[I].Size > cMaxSingleEntryBytes then
          raise EOFDPackageError.CreateFmt(
            'ZIP 单条目过大，可能存在 Zip Bomb 攻击 (条目: %s, 大小: %d 字节, 上限: %d 字节)',
            [UnZipper.Entries[I].ArchiveFileName,
             UnZipper.Entries[I].Size, cMaxSingleEntryBytes]);
        Inc(TotalUncompressed, UnZipper.Entries[I].Size);
      end;
      if TotalUncompressed > cMaxTotalUncompressedBytes then
        raise EOFDPackageError.CreateFmt(
          'ZIP 总解压体积过大，可能存在 Zip Bomb 攻击 (总计: %d 字节, 上限: %d 字节)',
          [TotalUncompressed, cMaxTotalUncompressedBytes]);

      { Phase 2: Do NOT extract every entry up front — that decompresses all
        images/fonts/XML on open and makes large OFD files (and the render
        worker's second copy) slow to open. Entries are extracted lazily in
        OpenStream (EnsureExtracted) only when actually read. }
      for I := 0 to UnZipper.Entries.Count - 1 do
      begin
        EntryName := UnZipper.Entries[I].ArchiveFileName;
        if (Length(EntryName) > 0) and (EntryName[Length(EntryName)] <> '/') then
          FEntries.Add(EntryName);
      end;
    except
      { Exception-safe: remove extract dir created above, then re-raise }
      DeleteDir(FExtractDir);
      FExtractDir := '';
      raise;
    end;
  finally
    UnZipper.Free;
  end;

  { Phase 1: Entry count budget check }
  if FEntries.Count > cMaxZipEntries then
    raise EOFDPackageError.CreateFmt(
      'ZIP 条目过多，可能存在 Zip Bomb 攻击 (条目数: %d, 上限: %d)',
      [FEntries.Count, cMaxZipEntries]);

  { Build the name index eagerly here (single-threaded open path). Lookups on a
    shared package can happen from the render worker thread concurrently with
    the main thread, so FindEntryIndex must stay read-only; lazy index building
    inside a lookup would be a data race. }
  EnsureNameIndex;
end;

{ Extract a single archive entry (and its parent directories) to the temp dir
  on first access. Keeps open fast: only the entries that are actually read are
  decompressed. Must be called with FExtractLock held. }
function TOFDPackage.ExtractEntryLocked(const AInternalPath: String): String;
var
  UnZipper: TUnZipper;
  FileList: TStringList;
  Idx: Integer;
  ExtractName, EntryPath: String;
begin
  Result := '';
  if not IsOpen then Exit;

  { Use the archive's own spelling for the output path. The caller's name is
    matched case-insensitively, but Linux filesystems are case-sensitive and
    paszlib writes the entry under its stored name. }
  Idx := FindEntryIndex(AInternalPath);
  if (Idx >= 0) and (Idx < FEntries.Count) then
    ExtractName := FEntries[Idx]
  else
    ExtractName := AInternalPath;
  EntryPath := EntryDiskPath(ExtractName);
  Result := EntryPath;
  if FileExists(EntryPath) then Exit;

  FileList := TStringList.Create;
  UnZipper := nil;
  try
    FileList.Add(ExtractName);
    UnZipper := TUnZipper.Create;
    UnZipper.FileName := FFileName;
    UnZipper.OutputPath := FExtractDir;
    try
      UnZipper.UnZipFiles(FileList);
    except
      on E: Exception do
      begin
        { Do not leave a partial file: the next caller would see FileExists
          and read truncated data instead of retrying the extraction. }
        try
          if FileExists(EntryPath) then DeleteFile(EntryPath);
        except
        end;
        raise EOFDPackageError.CreateFmt(
          '解压条目失败: %s (文件: %s, 错误: %s)', [AInternalPath, FFileName, E.Message]);
      end;
    end;
    ForceExtractedPathUsable(FExtractDir, ExtractName);
  finally
    FileList.Free;
    UnZipper.Free;
  end;
end;

procedure TOFDPackage.EnsureExtracted(const AInternalPath: String);
begin
  FExtractLock.Acquire;
  try
    ExtractEntryLocked(AInternalPath);
  finally
    FExtractLock.Release;
  end;
end;

procedure TOFDPackage.Open(const AFileName: String);
var
  LFileName: String;
begin
  LFileName := ExpandFileName(AFileName);

  if not FileExists(LFileName) then
    raise EOFDPackageError.CreateFmt(
      'OFD 文件不存在: %s', [LFileName]);

  { 关闭之前的包 }
  if IsOpen then
    Close;

  FFileName := LFileName;

  try
    { 读取 ZIP 中央目录 }
    ReadCentralDirectory;

    { 验证 OFD 基本结构 }
    if not HasEntry('OFD.xml') then
      raise EOFDPackageError.CreateFmt(
        '无效的 OFD 文件: 缺少 OFD.xml (文件路径: %s)', [FFileName]);
  except
    { Exception-safe: never leave extract dir behind on failed open }
    Close;
    raise;
  end;
end;

function TOFDPackage.IsOpen: Boolean;
begin
  Result := FFileName <> '';
end;

function TOFDPackage.GetEntries: TStringList;
begin
  Result := FEntries;
end;

function TOFDPackage.IsAsciiName(const AName: String): Boolean;
var
  I: Integer;
begin
  for I := 1 to Length(AName) do
    if Ord(AName[I]) > $7F then
      Exit(False);
  Result := True;
end;

{ Build (once) a case-insensitive sorted index of ASCII entry names. Entries
  are added in FEntries order with dupIgnore, so the stored object is the FIRST
  matching index, matching the original linear scan's first-match semantics. }
procedure TOFDPackage.EnsureNameIndex;
var
  I: Integer;
  EntryName: String;
begin
  if FNameIndexValid then
    Exit;
  FNameIndex.Clear;
  for I := 0 to FEntries.Count - 1 do
  begin
    EntryName := FEntries[I];
    if IsAsciiName(EntryName) then
      FNameIndex.AddObject(EntryName, TObject(PtrInt(I)));
  end;
  FNameIndexValid := True;
end;

function TOFDPackage.FindEntryIndex(const AName: String): Integer;
var
  I, P, Idx: Integer;
  EntryName, SearchName: String;
begin
  SearchName := AName;
  { Remove trailing slash if present }
  if (Length(SearchName) > 0) and (SearchName[Length(SearchName)] = '/') then
    SearchName := Copy(SearchName, 1, Length(SearchName) - 1);

  { Fast path for ASCII names (all OFD paths in practice): a miss is a true
    miss because an ASCII search can never CompareText-match a non-ASCII entry,
    and a hit is verified with CompareText before returning. The index is built
    in ReadCentralDirectory (Open); lookups never mutate it, so concurrent
    readers from the render worker are safe. }
  if FNameIndexValid and IsAsciiName(SearchName) then
  begin
    P := FNameIndex.IndexOf(SearchName);
    if P < 0 then
      Exit(-1);
    Idx := PtrInt(FNameIndex.Objects[P]);
    if (Idx >= 0) and (Idx < FEntries.Count) and
       (CompareText(FEntries[Idx], SearchName) = 0) then
      Exit(Idx);
    { Defensive: index disagreement cannot happen for ASCII, but fall through. }
  end;

  { Exact linear scan fallback: used for non-ASCII searches (Unicode case
    folding) and defensively. Preserves trailing-slash strip and CompareText. }
  for I := 0 to FEntries.Count - 1 do
  begin
    EntryName := FEntries[I];
    { Remove trailing slash from entry name }
    if (Length(EntryName) > 0) and (EntryName[Length(EntryName)] = '/') then
      EntryName := Copy(EntryName, 1, Length(EntryName) - 1);

    if CompareText(EntryName, SearchName) = 0 then
      Exit(I);
  end;
  Result := -1;
end;

function TOFDPackage.HasEntry(const AInternalPath: String): Boolean;
var
  Normalized: String;
begin
  if not IsOpen then
    raise EOFDPackageError.CreateFmt(
      '无法访问条目: 包未打开 (文件: %s)', [FFileName]);
  CheckPathSecurity(AInternalPath);
  { Strip leading separators for OFD root-relative paths }
  Normalized := AInternalPath;
  while (Length(Normalized) > 0) and ((Normalized[1] = '/') or (Normalized[1] = '\')) do
    Normalized := Copy(Normalized, 2, MaxInt);
  Result := FindEntryIndex(Normalized) >= 0;
end;

function TOFDPackage.OpenStream(const AInternalPath: String): TStream;
var
  EntryIdx: Integer;
  FilePath: String;
  Normalized: String;
  ResolvedFile, ResolvedRoot: String;
begin
  if not IsOpen then
    raise EOFDPackageError.CreateFmt(
      '无法访问条目: 包未打开 (文件: %s)', [FFileName]);
  CheckPathSecurity(AInternalPath);

  { Strip leading separators for OFD root-relative paths }
  Normalized := AInternalPath;
  while (Length(Normalized) > 0) and ((Normalized[1] = '/') or (Normalized[1] = '\')) do
    Normalized := Copy(Normalized, 2, MaxInt);

  { Hold the lock across extraction and opening the file: otherwise Close can
    remove the extract dir between EnsureExtracted returning and the stream
    being created. Entry lookup happens under the same lock because Close
    clears FEntries/FNameIndex while holding it. }
  FExtractLock.Acquire;
  try
    if not IsOpen then
      raise EOFDPackageError.CreateFmt(
        '无法访问条目: 包未打开 (文件: %s)', [FFileName]);

    EntryIdx := FindEntryIndex(Normalized);
    if EntryIdx < 0 then
      raise EOFDPackageError.CreateFmt(
        '内部文件不存在: %s (文件: %s)', [AInternalPath, FFileName]);

    { Resolve to the archive's spelling before touching the filesystem: Linux
      is case-sensitive and paszlib extracts under the stored name, not the
      name the caller passed (which may also carry a trailing slash). }
    Normalized := FEntries[EntryIdx];

    { Lazy extraction: decompress this entry (and its dirs) on first read. }
    FilePath := ExtractEntryLocked(Normalized);

    { 安全校验：确保解压后文件在临时目录内。使用 ExpandFileName 规范化路径，
      以捕获 '..' 段、符号链接等任何解析后逃逸出临时目录的情况。 }
    ResolvedFile := ExpandFileName(FilePath);
    ResolvedRoot := ExpandFileName(FExtractDir);
    if not ((Length(ResolvedFile) > Length(ResolvedRoot)) and
            (CompareText(Copy(ResolvedFile, 1, Length(ResolvedRoot)), ResolvedRoot) = 0)) then
      raise EOFDPathSecurityError.CreateFmt(
        '安全错误: 解压路径逃逸 (路径: %s, 临时目录: %s)',
        [FilePath, FExtractDir]);

    Result := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyWrite);
  finally
    FExtractLock.Release;
  end;
end;

function TOFDPackage.ReadAsBytes(const AInternalPath: String): TBytes;
var
  S: TStream;
begin
  Result := nil;
  S := OpenStream(AInternalPath);
  try
    SetLength(Result, S.Size);
    if S.Size > 0 then
      S.ReadBuffer(Result[0], S.Size);
  finally
    S.Free;
  end;
end;

function TOFDPackage.ReadAsString(const AInternalPath: String): String;
var
  Bytes: TBytes;
  Len, I: Integer;
  Encoding: TEncoding;
  HasHighBytes: Boolean;
  LooksLikeUTF8: Boolean;
  UTF8Data: UTF8String;
begin
  Bytes := ReadAsBytes(AInternalPath);
  Len := Length(Bytes);
  Result := '';
  if Len = 0 then Exit;

  { Strip UTF-8 BOM (EF BB BF) if present }
  if (Len >= 3) and (Bytes[0] = $EF) and (Bytes[1] = $BB) and (Bytes[2] = $BF) then
  begin
    if Len = 3 then Exit;
    System.Move(Bytes[3], Bytes[0], Len - 3);
    SetLength(Bytes, Len - 3);
    Len := Len - 3;
  end;

  { OFD spec requires UTF-8, but some files use GBK encoding.
    Detect: if bytes don't form valid UTF-8, fall back to GBK. }
  Encoding := TEncoding.UTF8;
  HasHighBytes := False;
  for I := 0 to Len - 1 do
  begin
    if Bytes[I] >= $80 then
    begin
      HasHighBytes := True;
      Break;
    end;
  end;

  if HasHighBytes then
  begin
    LooksLikeUTF8 := True;
    I := 0;
    while I < Len do
    begin
      if Bytes[I] < $80 then
      begin
        Inc(I);
        Continue;
      end;
      if (Bytes[I] and $E0) = $C0 then
      begin
        if (I + 1 >= Len) or ((Bytes[I + 1] and $C0) <> $80) then
        begin
          LooksLikeUTF8 := False;
          Break;
        end;
        Inc(I, 2);
      end
      else if (Bytes[I] and $F0) = $E0 then
      begin
        if (I + 2 >= Len) or ((Bytes[I + 1] and $C0) <> $80) or
           ((Bytes[I + 2] and $C0) <> $80) then
        begin
          LooksLikeUTF8 := False;
          Break;
        end;
        Inc(I, 3);
      end
      else if (Bytes[I] and $F8) = $F0 then
      begin
        if (I + 3 >= Len) or ((Bytes[I + 1] and $C0) <> $80) or
           ((Bytes[I + 2] and $C0) <> $80) or ((Bytes[I + 3] and $C0) <> $80) then
        begin
          LooksLikeUTF8 := False;
          Break;
        end;
        Inc(I, 4);
      end
      else
      begin
        LooksLikeUTF8 := False;
        Break;
      end;
    end;

   if not LooksLikeUTF8 then
    begin
      Encoding := TEncoding.GetEncoding(936); { GBK/GB2312 }
    end;
  end;

  { Decode to UnicodeString }
  if Encoding = TEncoding.UTF8 then
  begin
    SetLength(UTF8Data, Len);
    if Len > 0 then
      Move(Bytes[0], UTF8Data[1], Len);
    Result := UTF8Decode(UTF8Data);
  end
  else
  begin
    { GetEncoding(936) 每次创建新实例，GetString 抛异常时也要释放 }
    try
      Result := Encoding.GetString(Bytes, 0, Len);
    finally
      if (Encoding <> TEncoding.UTF8) and (Encoding <> TEncoding.ANSI) and
         (Encoding <> TEncoding.ASCII) and (Encoding <> TEncoding.BigEndianUnicode) and
         (Encoding <> TEncoding.Unicode) then
        Encoding.Free;
    end;
  end;
end;

class function TOFDPackage.IsValidOFD(const AFileName: String): Boolean;
var
  Pkg: TOFDPackage;
begin
  Result := False;
  if not FileExists(AFileName) then
    Exit;

  Pkg := TOFDPackage.Create;
  try
    try
      Pkg.Open(AFileName);
      Result := True;
    except
      Result := False;
    end;
  finally
    Pkg.Free;
  end;
end;

initialization
  CleanupLock := TCriticalSection.Create;

finalization
  CleanupLock.Free;

end.
