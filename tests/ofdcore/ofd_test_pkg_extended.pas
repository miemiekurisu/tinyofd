unit ofd_test_pkg_extended;
{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testutils, testregistry, Zipper,
  ofd_package, ofd_errors,
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  ofd_test_samples;

type
  TTestOFDPackageExtended = class(TTestCase)
  private
    function FixtureDir: String;
    procedure BuildPackage(const AOfdPath, AEntryName: String;
      const AEntryData: TBytes);
    procedure WriteMarker(const AFileName: String);
    procedure RemoveTree(const ADir: String);
  published
    procedure TestReadAsBytes_ValidFile;
    procedure TestReadAsString_ValidFile;
    procedure TestOpenStream_ValidFile;
    procedure TestIsValidOFD_Valid;
    procedure TestIsValidOFD_Invalid;
    procedure TestIsValidOFD_NonExistent;
    procedure TestClose_Idempotent;
    procedure TestGetEntries_Count;
    procedure TestGetEntries_ContainsOFDXml;
    procedure TestPathTraversal_DotDot;
    procedure TestPathTraversal_UrlEncoded;
    procedure TestPathTraversal_Empty;
    procedure TestPathTraversal_AbsoluteSlash;
    procedure TestPathTraversal_AbsoluteBackslash;
    procedure TestReopenAfterClose;
    procedure TestReadAsBytes_NonExistent;
    procedure TestReadAsString_NonExistent;
    procedure TestOpenStream_NonExistent;
    procedure TestOpen_NonExistent;
    procedure TestIsOpen_InitialState;
    procedure TestExtractDir_UniqueAcrossOpens;
    procedure TestExtractDir_CleanedAfterClose;
    procedure TestHasEntry_CaseInsensitive;
    procedure TestHasEntry_TrailingSlash;
    procedure TestHasEntry_Missing;
    procedure TestOpenStream_CaseInsensitive;
    procedure TestHasEntry_AllRealEntriesResolve;
    procedure TestOpenStream_UsesArchiveEntrySpelling;
    procedure TestExtractCleanup_KeepsLiveProcessDir;
    procedure TestExtractCleanup_RemovesStaleDirs;
  end;

implementation

const
  { Sample these tests parse. testfile/ is not versioned, so the
    sample-dependent tests skip when it is absent (ofd_test_samples). }
  cSampleName = 'atemp.ofd';

var
  { Resolved in initialization; keeps the existing TestFile uses valid. }
  TestFile: string;

function TTestOFDPackageExtended.FixtureDir: String;
begin
  { ParamStr(0) may be relative; the cleanup tests chdir, so make this
    absolute before it is used to build fixture paths. }
  Result := IncludeTrailingPathDelimiter(
    ExpandFileName(ExtractFilePath(ParamStr(0)))) + 'pkgx_tmp';
  ForceDirectories(Result);
end;

{ Minimal OFD package: TOFDPackage.Open only requires an OFD.xml entry, so the
  fixture does not depend on the unversioned testfile/ samples. }
procedure TTestOFDPackageExtended.BuildPackage(const AOfdPath,
  AEntryName: String; const AEntryData: TBytes);
const
  OFD_XML = '<?xml version="1.0" encoding="UTF-8"?>' +
    '<ofd:OFD xmlns:ofd="http://www.ofdspec.org/2016" DocType="OFD" Version="1.1"/>';
var
  Zip: TZipper;
  OfdStream, EntryStream: TMemoryStream;
  B: TBytes;
begin
  if FileExists(AOfdPath) then
    DeleteFile(AOfdPath);
  Zip := TZipper.Create;
  OfdStream := TMemoryStream.Create;
  EntryStream := TMemoryStream.Create;
  try
    B := TEncoding.UTF8.GetBytes(OFD_XML);
    OfdStream.WriteBuffer(B[0], Length(B));
    OfdStream.Position := 0;
    Zip.FileName := AOfdPath;
    Zip.Entries.AddFileEntry(OfdStream, 'OFD.xml');
    if (AEntryName <> '') and (Length(AEntryData) > 0) then
    begin
      EntryStream.WriteBuffer(AEntryData[0], Length(AEntryData));
      EntryStream.Position := 0;
      Zip.Entries.AddFileEntry(EntryStream, AEntryName);
    end;
    Zip.ZipAllFiles;
  finally
    Zip.Free;
    OfdStream.Free;
    EntryStream.Free;
  end;
end;

procedure TTestOFDPackageExtended.WriteMarker(const AFileName: String);
var
  FS: TFileStream;
  B: TBytes;
begin
  B := TEncoding.UTF8.GetBytes('marker');
  FS := TFileStream.Create(AFileName, fmCreate);
  try
    FS.WriteBuffer(B[0], Length(B));
  finally
    FS.Free;
  end;
end;

procedure TTestOFDPackageExtended.RemoveTree(const ADir: String);
var
  SR: TSearchRec;
  DPath, S: String;
begin
  if not DirectoryExists(ADir) then Exit;
  DPath := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(DPath + '*', faAnyFile, SR) = 0 then
  begin
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then Continue;
        S := DPath + SR.Name;
        if (SR.Attr and faDirectory) <> 0 then
          RemoveTree(S)
        else
          DeleteFile(S);
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  end;
  RemoveDir(ADir);
end;

procedure TTestOFDPackageExtended.TestReadAsBytes_ValidFile;
var
  Pkg: TOFDPackage;
  B: TBytes;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    B := Pkg.ReadAsBytes('OFD.xml');
    CheckTrue(Length(B) > 0, 'ReadAsBytes returns non-empty');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestReadAsString_ValidFile;
var
  Pkg: TOFDPackage;
  S: String;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    S := Pkg.ReadAsString('OFD.xml');
    CheckTrue(Length(S) > 0, 'ReadAsString returns non-empty');
    CheckTrue(Pos('<', S) > 0, 'contains XML tag');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestOpenStream_ValidFile;
var
  Pkg: TOFDPackage;
  Strm: TStream;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Strm := Pkg.OpenStream('OFD.xml');
    try
      CheckTrue(Strm.Size > 0, 'stream size > 0');
    finally
      Strm.Free;
    end;
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestIsValidOFD_Valid;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  CheckTrue(TOFDPackage.IsValidOFD(TestFile), 'valid OFD returns True');
end;

procedure TTestOFDPackageExtended.TestIsValidOFD_Invalid;
begin
  CheckFalse(TOFDPackage.IsValidOFD('script/test.sh'), 'non-OFD returns False');
end;

procedure TTestOFDPackageExtended.TestIsValidOFD_NonExistent;
begin
  CheckFalse(TOFDPackage.IsValidOFD('/nonexistent/ofd_file.ofd'), 'non-existent returns False');
end;

procedure TTestOFDPackageExtended.TestClose_Idempotent;
var
  Pkg: TOFDPackage;
begin
  Pkg := TOFDPackage.Create;
  try
    Pkg.Close;
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestGetEntries_Count;
var
  Pkg: TOFDPackage;
  L: TStringList;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    L := Pkg.GetEntries;
    CheckTrue(L.Count > 0, 'entries count > 0');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestGetEntries_ContainsOFDXml;
var
  Pkg: TOFDPackage;
  L: TStringList;
  I: Integer;
  Found: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    L := Pkg.GetEntries;
    Found := False;
    for I := 0 to L.Count - 1 do
    begin
      if SameText(L[I], 'OFD.xml') then
      begin
        Found := True;
        Break;
      end;
    end;
    CheckTrue(Found, 'entries contains OFD.xml');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestPathTraversal_DotDot;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.HasEntry('../OFD.xml');
    except
      on E: EOFDPathSecurityError do Raised := True;
    end;
    CheckTrue(Raised, '../ raises security error');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestPathTraversal_UrlEncoded;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.HasEntry('%2e%2e/OFD.xml');
    except
      on E: EOFDPathSecurityError do Raised := True;
    end;
    CheckTrue(Raised, '%2e%2e raises security error');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestPathTraversal_Empty;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.HasEntry('');
    except
      on E: EOFDPathSecurityError do Raised := True;
    end;
    CheckTrue(Raised, 'empty path raises security error');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestPathTraversal_AbsoluteSlash;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  { OFD spec: leading slash is valid root path, e.g. /Document.xml }
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    { Leading slash should be stripped, not raise an error }
    CheckTrue(Pkg.HasEntry('/OFD.xml'), 'leading slash is valid root path');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestPathTraversal_AbsoluteBackslash;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  { Backslash also stripped to root path per OFD spec }
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    { Should be stripped to 'OFD.xml', not raise }
    CheckTrue(Pkg.HasEntry('\OFD.xml'), 'leading backslash is valid root path');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestReopenAfterClose;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    CheckTrue(Pkg.IsOpen, 'open');
    Pkg.Close;
    CheckFalse(Pkg.IsOpen, 'closed');
    Pkg.Open(TestFile);
    CheckTrue(Pkg.IsOpen, 'reopened');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestReadAsBytes_NonExistent;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.ReadAsBytes('nonexistent_file.xml');
    except
      on E: EOFDPackageError do Raised := True;
    end;
    CheckTrue(Raised, 'non-existent entry raises');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestReadAsString_NonExistent;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.ReadAsString('nonexistent_file.xml');
    except
      on E: EOFDPackageError do Raised := True;
    end;
    CheckTrue(Raised, 'non-existent entry raises');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestOpenStream_NonExistent;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Raised := False;
    try
      Pkg.OpenStream('nonexistent_file.xml');
    except
      on E: EOFDPackageError do Raised := True;
    end;
    CheckTrue(Raised, 'non-existent entry raises');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestOpen_NonExistent;
var
  Pkg: TOFDPackage;
  Raised: Boolean;
begin
  Pkg := TOFDPackage.Create;
  try
    Raised := False;
    try
      Pkg.Open('/nonexistent/ofd_file.ofd');
    except
      on E: EOFDPackageError do Raised := True;
    end;
    CheckTrue(Raised, 'non-existent file raises');
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestIsOpen_InitialState;
var
  Pkg: TOFDPackage;
begin
  Pkg := TOFDPackage.Create;
  try
    CheckFalse(Pkg.IsOpen, 'initial state is closed');
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestExtractDir_UniqueAcrossOpens;
var
  Pkg1, Pkg2: TOFDPackage;
  Dir1, Dir2: String;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  { Regression: two packages opened within the same GetTickCount tick must
    not collide on the extract dir name (process-wide seq suffix). }
  Pkg1 := TOFDPackage.Create;
  Pkg2 := TOFDPackage.Create;
  try
    Pkg1.Open(TestFile);
    Dir1 := Pkg1.ExtractDir;
    CheckTrue(Dir1 <> '', 'extract dir set after open');
    CheckTrue(DirectoryExists(Dir1), 'extract dir exists after open');
    Pkg1.Close;

    Pkg2.Open(TestFile);
    Dir2 := Pkg2.ExtractDir;
    CheckTrue(Dir2 <> '', 'second extract dir set');
    Pkg2.Close;

    CheckTrue(Dir1 <> Dir2,
      Format('extract dirs differ: %s vs %s', [Dir1, Dir2]));
  finally
    Pkg1.Free;
    Pkg2.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestExtractDir_CleanedAfterClose;
var
  Pkg: TOFDPackage;
  Dir: String;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    Dir := Pkg.ExtractDir;
    CheckTrue(DirectoryExists(Dir), 'extract dir exists before close');
    Pkg.Close;
    CheckFalse(DirectoryExists(Dir), 'extract dir removed after close');
    CheckEquals('', Pkg.ExtractDir, 'extract dir name cleared after close');
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestHasEntry_CaseInsensitive;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;
  { Regression for the lazy ASCII lookup index: case-insensitive matching
    must be preserved for ASCII names (the fast path). }
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    CheckTrue(Pkg.HasEntry('OFD.xml'), 'exact case');
    CheckTrue(Pkg.HasEntry('ofd.xml'), 'lowercase');
    CheckTrue(Pkg.HasEntry('OFD.XML'), 'uppercase');
    CheckTrue(Pkg.HasEntry('OfD.XmL'), 'mixed case');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestHasEntry_TrailingSlash;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    CheckTrue(Pkg.HasEntry('OFD.xml/'), 'trailing slash stripped then matched');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestHasEntry_Missing;
var
  Pkg: TOFDPackage;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    CheckFalse(Pkg.HasEntry('definitely_absent_entry.xyz'), 'missing ascii name');
    CheckFalse(Pkg.HasEntry('OFD.xml2'), 'prefix but not equal');
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestOpenStream_CaseInsensitive;
var
  Pkg: TOFDPackage;
  S: TStream;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    S := Pkg.OpenStream('ofD.xMl');
    try
      CheckTrue(S.Size > 0, 'open stream via mixed-case lookup');
    finally
      S.Free;
    end;
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestHasEntry_AllRealEntriesResolve;
var
  Pkg: TOFDPackage;
  L: TStringList;
  I: Integer;
  E: String;
begin
  if OFDSkipMissingSample(cSampleName) then Exit;
  { Every real entry must resolve via HasEntry (ASCII fast path or fallback),
    and case-flipped names must resolve too, proving the lazy index reproduces
    the original linear scan for present entries. }
  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(TestFile);
    L := Pkg.GetEntries;
    CheckTrue(L.Count > 0, 'fixture has entries');
    for I := 0 to L.Count - 1 do
    begin
      E := L[I];
      CheckTrue(Pkg.HasEntry(E), 'exact entry resolves: ' + E);
      CheckTrue(Pkg.HasEntry(UpperCase(E)), 'upper-case entry resolves: ' + E);
      CheckTrue(Pkg.HasEntry(LowerCase(E)), 'lower-case entry resolves: ' + E);
    end;
    Pkg.Close;
  finally
    Pkg.Free;
  end;
end;

procedure TTestOFDPackageExtended.TestOpenStream_UsesArchiveEntrySpelling;
var
  Pkg: TOFDPackage;
  OfdPath, ActualPath: String;
  Data, Got: TBytes;
  S: TStream;
  I: Integer;
begin
  OfdPath := IncludeTrailingPathDelimiter(FixtureDir) + 'entry_case.ofd';
  SetLength(Data, 4096);
  for I := 0 to High(Data) do
    Data[I] := Byte((I * 37) and $FF);
  BuildPackage(OfdPath, 'Res/Image.PNG', Data);

  Pkg := TOFDPackage.Create;
  try
    Pkg.Open(OfdPath);
    ActualPath := IncludeTrailingPathDelimiter(Pkg.ExtractDir) +
      'Res' + PathDelim + 'Image.PNG';

    { The archive stores mixed-case directories. Linux is case-sensitive and
      paszlib writes the stored spelling, so a lookup by another case must
      resolve to that spelling before the path is built. }
    S := Pkg.OpenStream('res/image.png');
    try
      SetLength(Got, S.Size);
      if S.Size > 0 then
        S.ReadBuffer(Got[0], S.Size);
    finally
      S.Free;
    end;
    CheckEquals(Length(Data), Length(Got), 'stream size matches archive entry');
    for I := 0 to High(Data) do
      if Data[I] <> Got[I] then
      begin
        Fail(Format('payload mismatch at byte %d', [I]));
        Break;
      end;

    CheckTrue(FileExists(ActualPath),
      'entry extracted under the archive spelling: ' + ActualPath);

    { Leading/trailing separators and a third spelling of the same entry. }
    S := Pkg.OpenStream('/RES/IMAGE.PNG/');
    try
      CheckEquals(Length(Data), S.Size, 'leading/trailing slash lookup size');
    finally
      S.Free;
    end;

    Pkg.Close;
  finally
    Pkg.Free;
    if FileExists(OfdPath) then
      DeleteFile(OfdPath);
  end;
end;

{$IFDEF UNIX}
{ Fork a child that exits immediately and reap it, yielding a PID that is
  guaranteed dead (barring immediate reuse). Used to prove cleanup deletes
  only abandoned extract dirs. }
function SpawnExitedPid: Integer;
var
  Pid: TPid;
  Status: cInt;
begin
  Result := 0;
  Pid := fpFork;
  if Pid = 0 then
    fpExit(0);
  if Pid > 0 then
  begin
    fpWaitpid(Pid, @Status, 0);
    Result := Integer(Pid);
  end;
end;
{$ENDIF}

procedure TTestOFDPackageExtended.TestExtractCleanup_KeepsLiveProcessDir;
{$IFDEF UNIX}
var
  Pkg: TOFDPackage;
  Sandbox, OldDir, Root, LiveDir, Marker, OfdPath: String;
begin
  Sandbox := IncludeTrailingPathDelimiter(FixtureDir) + 'cleanup_live_' +
    IntToStr(GetTickCount);
  ForceDirectories(Sandbox);
  OfdPath := IncludeTrailingPathDelimiter(Sandbox) + 'pkg.ofd';
  BuildPackage(OfdPath, '', nil);

  OldDir := GetCurrentDir;
  Pkg := TOFDPackage.Create;
  try
    { Isolate the extract root: GetExtractRootDir uses <cwd>/_tmp. }
    SetCurrentDir(Sandbox);
    Root := IncludeTrailingPathDelimiter(
      IncludeTrailingPathDelimiter(Sandbox) + '_tmp');
    ForceDirectories(Root);
    LiveDir := Root + 'ofd_extract_' + IntToStr(fpGetppid) + '_' +
      IntToStr(GetTickCount) + '_live';
    ForceDirectories(LiveDir);
    Marker := IncludeTrailingPathDelimiter(LiveDir) + 'keep.txt';
    WriteMarker(Marker);

    Pkg.Open(OfdPath);
    CheckTrue(DirectoryExists(LiveDir),
      'extract dir of a live peer process must survive cleanup');
    CheckTrue(FileExists(Marker),
      'contents of a live peer process dir must survive cleanup');
    Pkg.Close;
  finally
    Pkg.Free;
    SetCurrentDir(OldDir);
    RemoveTree(Sandbox);
  end;
end;
{$ELSE}
begin
end;
{$ENDIF}

procedure TTestOFDPackageExtended.TestExtractCleanup_RemovesStaleDirs;
{$IFDEF UNIX}
var
  Pkg: TOFDPackage;
  Sandbox, OldDir, Root, DeadDir, LegacyDir, OfdPath: String;
  DeadPid: Integer;
begin
  Sandbox := IncludeTrailingPathDelimiter(FixtureDir) + 'cleanup_stale_' +
    IntToStr(GetTickCount);
  ForceDirectories(Sandbox);
  OfdPath := IncludeTrailingPathDelimiter(Sandbox) + 'pkg.ofd';
  BuildPackage(OfdPath, '', nil);
  DeadPid := SpawnExitedPid;
  CheckTrue(DeadPid > 0, 'obtained a reaped child pid');

  OldDir := GetCurrentDir;
  Pkg := TOFDPackage.Create;
  try
    SetCurrentDir(Sandbox);
    Root := IncludeTrailingPathDelimiter(
      IncludeTrailingPathDelimiter(Sandbox) + '_tmp');
    ForceDirectories(Root);

    DeadDir := Root + 'ofd_extract_' + IntToStr(DeadPid) + '_' +
      IntToStr(GetTickCount) + '_dead';
    ForceDirectories(IncludeTrailingPathDelimiter(DeadDir) + 'nested');
    WriteMarker(IncludeTrailingPathDelimiter(DeadDir) + 'nested' +
      PathDelim + 'partial.bin');

    { Legacy names carry no PID; they cannot be proven live, so they are
      treated as abandoned. }
    LegacyDir := Root + 'ofd_extract_legacy_' + IntToStr(GetTickCount);
    ForceDirectories(LegacyDir);
    WriteMarker(IncludeTrailingPathDelimiter(LegacyDir) + 'partial.bin');

    Pkg.Open(OfdPath);
    CheckFalse(DirectoryExists(DeadDir),
      'extract dir of a dead process is removed recursively');
    CheckFalse(DirectoryExists(LegacyDir),
      'legacy PID-less extract dir is removed');
    Pkg.Close;
  finally
    Pkg.Free;
    SetCurrentDir(OldDir);
    RemoveTree(Sandbox);
  end;
end;
{$ELSE}
begin
end;
{$ENDIF}

initialization
  TestFile := OFDSamplePath(cSampleName);
  RegisterTest(TTestOFDPackageExtended);

end.
