unit CountingPatchTableTests;

// TCountingPatchTable without a process (DebuggerCore\CountingPatches.pas;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting probes"): a fake address space
// holds a module of hand-written code and the pools the table allocates, so
// that what the table decides can be pinned byte by byte.
//
//   1. A WITHDRAW moves a thread out of the bytes a patch wrote only when the
//      span is still the patch's (review of increment 10).
//   2. THE ADDRESS MAP says where the program's flags are: on the stack
//      between a payload's pushf and its popf, on both bitnesses.
//   3. THE OVERLAY takes the table's lock: a reader off the pump thread must
//      not race an install or an unload.
//   4. THE RANGE SCANS go through the index of the sites, and find what a scan
//      of every site finds.
//   5. THE $CC-ENTERED FORM: one byte written, a copy of the instruction when
//      the relocator takes it, nothing when it does not (stepped in place),
//      counts kept in the debugger, the byte away and back.

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections, System.SyncObjs;

type
  [TestFixture]
  TCountingPatchTableTests = class
  public
    [Setup] procedure Setup;
    [Test] procedure Withdraw_MovesAThreadOnlyOutOfASpanThatIsStillOurs;
    [Test] procedure MapAddress_InsideAPayload_SaysTheProgramsFlagsAreOnTheStack;
    [Test] procedure Overlay_TakesTheTablesLock;
    [Test] procedure SitesTouching_GoesThroughTheIndex_AndFindsWhatAFullScanFinds;
    [Test] procedure Entered_WritesOneByte_CopiesTheInstruction_AndCountsInTheDebugger;
    [Test] procedure Entered_ACallIsNotCopied_TheByteGoesAwayAndComesBack;
    [Test] procedure CountsHonourAPauseAndAClear;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils,
  CodePatchMap, CountingProbeForms, CountingPatches, ZydisApi, ZydisDisassembler;

type
  TFakeBlock = class
    Base: UInt64;
    Data: TBytes;
  end;

  // A sparse address space: the module and every pool the table allocates.
  TFakeSpace = class
  private
    FBlocks: TObjectList<TFakeBlock>;
    FNextPool: UInt64;
    function Find(VA: UInt64; Size: NativeUInt; out Block: TFakeBlock): Boolean;
  public
    Writes: Integer;
    constructor Create(PoolBase: UInt64);
    destructor Destroy; override;
    function AddBlock(Base: UInt64; Size: Integer): TFakeBlock;
    function Read(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    function Write(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    function Memory: TCountingMemory;
    procedure Put(VA: UInt64; const Bytes: array of Byte);
    function ByteAt(VA: UInt64): Byte;
  end;

  // The live state a test hands the table: no breakpoint, the threads it is
  // given, and the program counters it was asked to set.
  TFakeLive = class
    Pcs: TArray<UInt64>;
    Moved: TList<UInt64>;
    constructor Create;
    destructor Destroy; override;
    function State(Table: TCountingPatchTable; Space: TFakeSpace): TCountingLiveState;
  end;

const
  MODULE64 = UInt64($140000000);
  MODULE32 = UInt64($00400000);
  MODULE_SIZE = $20000;
  KEY = 'fake.exe';

{ TFakeSpace }

constructor TFakeSpace.Create(PoolBase: UInt64);
begin
  inherited Create;
  FBlocks := TObjectList<TFakeBlock>.Create(True);
  FNextPool := PoolBase;
end;

destructor TFakeSpace.Destroy;
begin
  FBlocks.Free;
  inherited;
end;

function TFakeSpace.AddBlock(Base: UInt64; Size: Integer): TFakeBlock;
begin
  Result := TFakeBlock.Create;
  Result.Base := Base;
  SetLength(Result.Data, Size);
  FBlocks.Add(Result);
end;

function TFakeSpace.Find(VA: UInt64; Size: NativeUInt; out Block: TFakeBlock): Boolean;
begin
  for var Candidate in FBlocks do
    if (VA >= Candidate.Base) and (VA + Size <= Candidate.Base + UInt64(Length(Candidate.Data))) then begin
      Block := Candidate;
      Exit(True);
    end;
  Block := nil;
  Result := False;
end;

function TFakeSpace.Read(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
begin
  var Block: TFakeBlock;
  Result := Find(VA, Size, Block);
  if Result and (Size > 0) then
    Move(Block.Data[VA - Block.Base], Buf^, Size);
end;

function TFakeSpace.Write(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
begin
  var Block: TFakeBlock;
  Result := Find(VA, Size, Block);
  if Result and (Size > 0) then begin
    Move(Buf^, Block.Data[VA - Block.Base], Size);
    Inc(Writes);
  end;
end;

procedure TFakeSpace.Put(VA: UInt64; const Bytes: array of Byte);
begin
  var Block: TFakeBlock;
  Assert.IsTrue(Find(VA, Length(Bytes), Block), Format('no fake memory at $%x', [VA]));
  for var I := 0 to High(Bytes) do
    Block.Data[VA - Block.Base + UInt64(I)] := Bytes[I];
end;

function TFakeSpace.ByteAt(VA: UInt64): Byte;
begin
  Result := 0;
  Read(VA, @Result, 1);
end;

function TFakeSpace.Memory: TCountingMemory;
begin
  Result := Default(TCountingMemory);
  Result.Code.Read :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := Read(VA, Buf, Size);
    end;
  Result.Code.Write :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := Write(VA, Buf, Size);
    end;
  Result.Code.Query :=
    function(VA: UInt64; out Region: TCodePatchRegion): Boolean
    begin
      Region := Default(TCodePatchRegion);
      var Block: TFakeBlock;
      Result := Find(VA, 1, Block);
      if not Result then
        Exit;
      Region.Base := Block.Base;
      Region.Size := Length(Block.Data);
      Region.Accessible := True;
    end;
  Result.Alloc :=
    function(Pivot, Lo, Hi: UInt64; Size: NativeUInt; out Base: UInt64): Boolean
    begin
      Base := FNextPool;
      Result := (Base >= Lo) and (Base + Size <= Hi);
      if not Result then
        Exit;
      AddBlock(Base, Size);
      Inc(FNextPool, (UInt64(Size) + $FFFF) and not UInt64($FFFF));
    end;
  Result.Protect :=
    function(VA: UInt64; Size: NativeUInt; Executable: Boolean): Boolean
    begin
      Result := True;
    end;
end;

{ TFakeLive }

constructor TFakeLive.Create;
begin
  inherited Create;
  Moved := TList<UInt64>.Create;
end;

destructor TFakeLive.Destroy;
begin
  Moved.Free;
  inherited;
end;

function TFakeLive.State(Table: TCountingPatchTable; Space: TFakeSpace): TCountingLiveState;
begin
  Result := Default(TCountingLiveState);
  Result.ProgramRead :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := Space.Read(VA, Buf, Size);
      if Result then
        Table.Overlay(VA, Buf, Size);
    end;
  for var I := 0 to High(Pcs) do begin
    Result.ThreadIds := Result.ThreadIds + [Cardinal(100 + I)];
    Result.ThreadPcs := Result.ThreadPcs + [Pcs[I]];
  end;
  Result.HeldAByte :=
    function(VA: UInt64): Boolean
    begin
      Result := False;
    end;
  Result.SetBreakpointByte :=
    procedure(VA: UInt64; NewByte: Byte)
    begin
    end;
  Result.SetThreadPc :=
    procedure(ThreadId: Cardinal; Pc: UInt64)
    begin
      Moved.Add(Pc);
    end;
  Result.AllowCallForm := True;
end;

{ helpers }

function Plan(Form: TCountingForm; Rva: Cardinal; Span: Integer): TCountingFormChoice;
begin
  Result := Default(TCountingFormChoice);
  Result.LineRva    := Rva;
  Result.SiteRva    := Rva;
  Result.Form       := Form;
  Result.SpanLength := Span;
  Result.Reason     := cfrChosen;
end;

// A span a jump may displace: mov rax,[rbx+8] (or mov eax,[ebx+8]); mov ecx,edx.
procedure PutJumpable(Space: TFakeSpace; VA: UInt64; Is64: Boolean; out Span: Integer);
begin
  if Is64 then begin
    Space.Put(VA, [$48, $8B, $43, $08, $89, $D1]);
    Span := 6;
  end else begin
    Space.Put(VA, [$8B, $43, $08, $89, $D1]);
    Span := 5;
  end;
end;

function SiteInfo(Table: TCountingPatchTable; Base: UInt64; Rva: Cardinal): TCountingSiteInfo;
begin
  Result := Default(TCountingSiteInfo);
  for var Site in Table.Sites(Base) do
    if Site.SiteRva = Rva then
      Exit(Site);
end;

function CountOf(const Counts: TArray<TCountingProbeCount>; Rva: Cardinal): UInt64;
begin
  Result := 0;
  for var Count in Counts do
    if Count.Rva = Rva then
      Exit(Count.Count);
end;

{ TCountingPatchTableTests }

procedure TCountingPatchTableTests.Setup;
begin
  Assert.IsTrue(ZydisTryLoad(ResolveZydisDllPathForThisExe), 'Zydis is not available: ' + ZydisStatusText);
end;

procedure TCountingPatchTableTests.Withdraw_MovesAThreadOnlyOutOfASpanThatIsStillOurs;
// Two retargeted calls through memory (FF 15 d32, written as 90 E8 rel32),
// each with a thread standing after its nop. The program then writes over the
// second one. The withdraw gives the first span back and moves its thread to
// the site; the second span is not the patch's any more: it is lost, left as
// the program wrote it, and its thread stays where the program put it.
begin
  var Space := TFakeSpace.Create(MODULE64 + MODULE_SIZE + $10000);
  var Live := TFakeLive.Create;
  try
    Space.AddBlock(MODULE64, MODULE_SIZE);
    var A := MODULE64 + $100;
    var B := MODULE64 + $200;
    Space.Put(A, [$FF, $15, $00, $10, $00, $00]);
    Space.Put(B, [$FF, $15, $00, $10, $00, $00]);
    var Table := TCountingPatchTable.Create(Space.Memory);
    try
      var Outcome: TCountingArmOutcome;
      Assert.IsTrue(Table.Install(KEY, MODULE64, MODULE_SIZE, True,
        [Plan(cfRetargetedCall, $100, 6), Plan(cfRetargetedCall, $200, 6)], Live.State(Table, Space), Outcome));
      Assert.AreEqual(2, Outcome.Installed[cfRetargetedCall], 'both sites installed');
      Assert.AreEqual($90, Integer(Space.ByteAt(A)), 'the nop in front of the call');
      Assert.AreEqual($E8, Integer(Space.ByteAt(A + 1)), 'the five-byte call');
      Space.Put(B, [$EB, $04, $90, $90, $90, $90]);
      Live.Pcs := [A + 1, B + 1];
      var Back := Table.Withdraw(0, Live.State(Table, Space));
      Assert.AreEqual(1, Back.Restored, 'the span that is still ours goes back');
      Assert.AreEqual(1, Back.Lost, 'the span the program wrote over is lost');
      Assert.AreEqual(1, Integer(Live.Moved.Count), 'threads moved: only the one inside our span');
      Assert.AreEqual(A, Live.Moved[0], 'moved to its site');
      Assert.AreEqual(1, Back.ThreadsMoved);
      Assert.AreEqual($FF, Integer(Space.ByteAt(A)), 'the program''s bytes are back at the first site');
      Assert.AreEqual($EB, Integer(Space.ByteAt(B)), 'the program''s own bytes stay at the second');
      Assert.AreEqual(Ord(cssLost), Ord(SiteInfo(Table, MODULE64, $200).State));
    finally
      Table.Free;
    end;
  finally
    Live.Free;
    Space.Free;
  end;
end;

procedure TCountingPatchTableTests.MapAddress_InsideAPayload_SaysTheProgramsFlagsAreOnTheStack;
// x64 payload: pushfq | lock inc qword [rip+c] | popfq; x86: pushfd | lock add
// [c],1 | lock adc [c+4],0 | popfd. From the instruction after the pushf up to
// and including the popf, the program's flags are at the stack pointer; at the
// pushf itself and in the copy they are in the flags register.
begin
  for var Is64 in [False, True] do begin
    var Base := MODULE32;
    if Is64 then
      Base := MODULE64;
    var Space := TFakeSpace.Create(Base + MODULE_SIZE + $10000);
    var Live := TFakeLive.Create;
    try
      Space.AddBlock(Base, MODULE_SIZE);
      var Span: Integer;
      PutJumpable(Space, Base + $100, Is64, Span);
      var Table := TCountingPatchTable.Create(Space.Memory);
      try
        var Outcome: TCountingArmOutcome;
        Assert.IsTrue(Table.Install(KEY, Base, MODULE_SIZE, Is64, [Plan(cfJump, $100, Span)], Live.State(Table, Space),
          Outcome));
        Assert.AreEqual(1, Outcome.Installed[cfJump], 'the jump is installed');
        var Info := SiteInfo(Table, Base, $100);
        var Locked: TArray<Integer> := [1, 9, 17];
        var PopAt := 17;
        if Is64 then begin
          Locked := [1, 9];
          PopAt := 9;
        end;
        var Mapping: TCountingMapping;
        Assert.IsTrue(Table.MapAddressFully(Info.Trampoline, Mapping), 'the pushf maps');
        Assert.IsFalse(Mapping.FlagsOnStack, 'at the pushf the flags are still in the register');
        for var Offset in Locked do begin
          Assert.IsTrue(Table.MapAddressFully(Info.Trampoline + UInt64(Offset), Mapping), 'a payload position maps');
          Assert.IsTrue(Mapping.FlagsOnStack, Format('%s-bit, payload +%d: the flags are on the stack',
            [IfThen(Is64, '64', '32'), Offset]));
          Assert.AreEqual(Base + $100, Mapping.OriginalVA, 'a payload position stands for the site');
        end;
        Assert.IsTrue(PopAt < Info.CopyOffset, 'the popf is part of the payload');
        Assert.IsTrue(Table.MapAddressFully(Info.Trampoline + UInt64(Info.CopyOffset), Mapping), 'the copy maps');
        Assert.IsFalse(Mapping.FlagsOnStack, 'in the copy the flags are the program''s, in the register');
        Assert.IsTrue(Mapping.AtInstructionStart, 'the first byte of the copy is an instruction of the program');
      finally
        Table.Free;
      end;
    finally
      Live.Free;
      Space.Free;
    end;
  end;
end;

type
  TOverlayReader = class(TThread)
  private
    FTable: TCountingPatchTable;
    FBytes: TBytes;
    FVA: UInt64;
    FDone: TEvent;
  protected
    procedure Execute; override;
  public
    constructor Create(Table: TCountingPatchTable; VA: UInt64; const Bytes: TBytes; Done: TEvent);
  end;

constructor TOverlayReader.Create(Table: TCountingPatchTable; VA: UInt64; const Bytes: TBytes; Done: TEvent);
begin
  FTable := Table;
  FVA := VA;
  FBytes := Copy(Bytes);
  FDone := Done;
  inherited Create(False);
end;

// The bytes as the target holds them: the patch is there, so nothing is lost
// and the overlay itself is all that can take the lock.
procedure TOverlayReader.Execute;
begin
  FTable.Overlay(FVA, @FBytes[0], Length(FBytes));
  FDone.SetEvent;
end;

procedure TCountingPatchTableTests.Overlay_TakesTheTablesLock;
// A reader of code can be any thread (a front end's disassembly, a stack walk
// on another thread). The overlay walks the modules and changes a site's
// state when the program wrote over it, so it holds the same lock as an
// install, an unload and the address map: while the lock is held elsewhere
// the reader waits.
begin
  var Space := TFakeSpace.Create(MODULE64 + MODULE_SIZE + $10000);
  var Live := TFakeLive.Create;
  var Done := TEvent.Create(nil, True, False, '');
  try
    Space.AddBlock(MODULE64, MODULE_SIZE);
    var Span: Integer;
    PutJumpable(Space, MODULE64 + $100, True, Span);
    var Table := TCountingPatchTable.Create(Space.Memory);
    try
      var Outcome: TCountingArmOutcome;
      Assert.IsTrue(Table.Install(KEY, MODULE64, MODULE_SIZE, True, [Plan(cfJump, $100, Span)],
        Live.State(Table, Space), Outcome));
      var AsHeld: TBytes;
      SetLength(AsHeld, 16);
      Assert.IsTrue(Space.Read(MODULE64 + $100, @AsHeld[0], 16), 'the site could not be read');
      Assert.AreEqual($E9, Integer(AsHeld[0]), 'the jump is in');
      Table.Lock.Enter;
      var Reader: TOverlayReader := nil;
      try
        Reader := TOverlayReader.Create(Table, MODULE64 + $100, AsHeld, Done);
        Assert.AreEqual(Ord(wrTimeout), Ord(Done.WaitFor(300)),
          'the overlay ran while another thread held the table''s lock');
      finally
        Table.Lock.Leave;
      end;
      try
        Assert.AreEqual(Ord(wrSignaled), Ord(Done.WaitFor(5000)), 'the overlay never ran once the lock was free');
      finally
        Reader.WaitFor;
        Reader.Free;
      end;
    finally
      Table.Free;
    end;
  finally
    Done.Free;
    Live.Free;
    Space.Free;
  end;
end;

procedure TCountingPatchTableTests.SitesTouching_GoesThroughTheIndex_AndFindsWhatAFullScanFinds;
// Two hundred jump sites. A write of one byte into one of them looks at a
// handful of sites, not at every site of the module (the check runs before
// every memory write a front end makes); and over windows of every size and
// position the answer is what a scan of every site gives.
const
  SITES = 200;
  STRIDE = $20;
begin
  var Space := TFakeSpace.Create(MODULE64 + MODULE_SIZE + $10000);
  var Live := TFakeLive.Create;
  try
    Space.AddBlock(MODULE64, MODULE_SIZE);
    var Plans: TArray<TCountingFormChoice> := nil;
    for var I := 0 to SITES - 1 do begin
      var Span: Integer;
      PutJumpable(Space, MODULE64 + $100 + UInt64(I * STRIDE), True, Span);
      Plans := Plans + [Plan(cfJump, Cardinal($100 + I * STRIDE), Span)];
    end;
    var Table := TCountingPatchTable.Create(Space.Memory);
    try
      var Outcome: TCountingArmOutcome;
      Assert.IsTrue(Table.Install(KEY, MODULE64, MODULE_SIZE, True, Plans, Live.State(Table, Space), Outcome));
      Assert.AreEqual(SITES, Outcome.Installed[cfJump], 'every site installed');
      var Target := MODULE64 + $100 + UInt64(100 * STRIDE);
      var Before := Table.Stats.SitesExamined;
      var Found := Table.SitesTouching(Target + 2, 1);
      var Examined := Table.Stats.SitesExamined - Before;
      Assert.AreEqual(1, Integer(Length(Found)), 'one site touched');
      Assert.AreEqual(Target, Found[0], 'the site the byte belongs to');
      Assert.IsTrue(Examined <= 4, Format('%d sites looked at for a write of one byte into one of %d', [Examined, SITES]));
      var Infos := Table.Sites(MODULE64);
      for var Size in [1, 3, 7, 40, 200] do begin
        var VA := MODULE64 + $F0;
        while VA < MODULE64 + $100 + UInt64(SITES * STRIDE) + $40 do begin
          var Expected := 0;
          for var Info in Infos do begin
            var S := MODULE64 + Info.SiteRva;
            if (S < VA + UInt64(Size)) and (S + UInt64(Info.SpanLength) > VA) then
              Inc(Expected);
          end;
          Assert.AreEqual(Expected, Integer(Length(Table.SitesTouching(VA, Size))), Format('window $%x, %d byte(s)', [VA, Size]));
          Inc(VA, 7);
        end;
      end;
    finally
      Table.Free;
    end;
  finally
    Live.Free;
    Space.Free;
  end;
end;

procedure TCountingPatchTableTests.Entered_WritesOneByte_CopiesTheInstruction_AndCountsInTheDebugger;
// The $CC-entered form on a plain instruction: one $CC written, the rest of
// the instruction the program's; a copy of it in a pool, followed by a jump
// back to the next instruction; the copy maps back to the site; readers see
// the program; passes are counted by the debugger. Withdrawn with the
// collection, the site comes back with the next request, its count going on.
begin
  for var Is64 in [False, True] do begin
    var Base := MODULE32;
    var Insn: TBytes := [$8B, $43, $08];
    if Is64 then begin
      Base := MODULE64;
      Insn := [$48, $8B, $43, $08];
    end;
    var Space := TFakeSpace.Create(Base + MODULE_SIZE + $10000);
    var Live := TFakeLive.Create;
    try
      Space.AddBlock(Base, MODULE_SIZE);
      var S := Base + $100;
      Space.Put(S, Insn);
      Space.Put(S + UInt64(Length(Insn)), [$89, $D1, $C3]);
      var Table := TCountingPatchTable.Create(Space.Memory);
      try
        var Outcome: TCountingArmOutcome;
        Assert.IsTrue(Table.Install(KEY, Base, MODULE_SIZE, Is64, [Plan(cfEntered, $100, Length(Insn))],
          Live.State(Table, Space), Outcome));
        Assert.AreEqual(1, Outcome.Installed[cfEntered], 'installed');
        Assert.IsTrue(Table.HasEntered, 'the table knows it has a $CC-entered site');
        Assert.AreEqual($CC, Integer(Space.ByteAt(S)), 'one $CC on the site');
        Assert.AreEqual(Integer(Insn[1]), Integer(Space.ByteAt(S + 1)), 'the rest of the instruction is the program''s');
        var Info := SiteInfo(Table, Base, $100);
        Assert.IsFalse(Info.InPlace, 'a plain instruction is copied');
        Assert.AreEqual(UInt64(0), Info.Counter, 'the counter is the debugger''s');
        for var K := 0 to High(Insn) do
          Assert.AreEqual(Integer(Insn[K]), Integer(Space.ByteAt(Info.Trampoline + UInt64(K))), 'the copy');
        Assert.AreEqual($E9, Integer(Space.ByteAt(Info.Trampoline + UInt64(Length(Insn)))), 'the jump back');
        var Rel: Integer := 0;
        Space.Read(Info.Trampoline + UInt64(Length(Insn)) + 1, @Rel, 4);
        {$IFOPT Q+}{$DEFINE CPTT_RESTORE_Q}{$Q-}{$ENDIF}
        var Continuation := Info.Trampoline + UInt64(Length(Insn)) + 5 + UInt64(Int64(Rel));
        if not Is64 then
          Continuation := Continuation and $FFFFFFFF;
        {$IFDEF CPTT_RESTORE_Q}{$Q+}{$UNDEF CPTT_RESTORE_Q}{$ENDIF}
        Assert.AreEqual(S + UInt64(Length(Insn)), Continuation, 'the jump back goes to the next instruction');
        var Copy: UInt64;
        var Away: Boolean;
        Assert.IsTrue(Table.EnteredSiteAt(S, Copy, Away) and (Copy = Info.Trampoline) and not Away, 'the trap finds it');
        var Mapping: TCountingMapping;
        Assert.IsTrue(Table.MapAddressFully(Copy, Mapping) and (Mapping.OriginalVA = S) and Mapping.AtInstructionStart,
          'the copy stands for the site');
        var Shown: array[0..3] of Byte;
        Live.State(Table, Space).ProgramRead(S, @Shown[0], Length(Insn));
        Assert.AreEqual(Integer(Insn[0]), Integer(Shown[0]), 'readers see the program''s byte');
        for var Pass := 1 to 3 do
          Table.CountEntered(S);
        var Counts := Table.Counts(KEY);
        Assert.AreEqual(UInt64(3), CountOf(Counts, $100), 'three passes');
        Assert.IsTrue(Counts[0].Exact, 'counted exactly');
        var Back := Table.Withdraw(0, Live.State(Table, Space));
        Assert.AreEqual(1, Back.Restored, 'withdrawn');
        Assert.AreEqual(Integer(Insn[0]), Integer(Space.ByteAt(S)), 'the program''s byte is back');
        Counts := Table.Counts(KEY);
        Assert.IsTrue((CountOf(Counts, $100) = 3) and Counts[0].Exact, 'withdrawn with the collection: still exact');
        Assert.IsTrue(Table.Install(KEY, Base, MODULE_SIZE, Is64, [Plan(cfEntered, $100, Length(Insn))],
          Live.State(Table, Space), Outcome));
        Assert.AreEqual(1, Outcome.Installed[cfEntered], 'installed again by the next request');
        Assert.AreEqual($CC, Integer(Space.ByteAt(S)), 'its $CC back');
        Table.CountEntered(S);
        Assert.AreEqual(UInt64(4), CountOf(Table.Counts(KEY), $100), 'the count goes on');
      finally
        Table.Free;
      end;
    finally
      Live.Free;
      Space.Free;
    end;
  end;
end;

procedure TCountingPatchTableTests.Entered_ACallIsNotCopied_TheByteGoesAwayAndComesBack;
// A call through a register is never copied: the site has no trampoline and
// is stepped in place. Its byte goes away for a pass (the program's byte in
// the target, readers satisfied, nothing lost) and comes back; a program that
// writes over the site while its byte is ours takes the site over.
begin
  for var Is64 in [False, True] do begin
    var Base := MODULE32;
    if Is64 then
      Base := MODULE64;
    var Space := TFakeSpace.Create(Base + MODULE_SIZE + $10000);
    var Live := TFakeLive.Create;
    try
      Space.AddBlock(Base, MODULE_SIZE);
      var S := Base + $100;
      Space.Put(S, [$FF, $D0, $C3]);
      var Table := TCountingPatchTable.Create(Space.Memory);
      try
        var Outcome: TCountingArmOutcome;
        Assert.IsTrue(Table.Install(KEY, Base, MODULE_SIZE, Is64, [Plan(cfEntered, $100, 2)], Live.State(Table, Space),
          Outcome));
        Assert.AreEqual(1, Outcome.Installed[cfEntered], 'installed');
        var Info := SiteInfo(Table, Base, $100);
        Assert.IsTrue(Info.InPlace and (Info.Trampoline = 0), 'a call is not copied');
        Assert.AreEqual(1, Table.Stats.EnteredInPlace);
        var Copy: UInt64;
        var Away: Boolean;
        Assert.IsTrue(Table.EnteredSiteAt(S, Copy, Away) and (Copy = 0), 'no copy to send the thread to');
        Assert.IsTrue(Table.TakeEnteredByteAway(S), 'the byte goes away');
        Assert.AreEqual($FF, Integer(Space.ByteAt(S)), 'the program''s byte for the pass');
        Assert.IsTrue(Table.EnteredSiteAt(S, Copy, Away) and Away, 'away');
        var Shown: Byte := 0;
        Live.State(Table, Space).ProgramRead(S, @Shown, 1);
        Assert.AreEqual($FF, Integer(Shown), 'readers see the program''s byte');
        Assert.AreEqual(Ord(cssInstalled), Ord(SiteInfo(Table, Base, $100).State), 'a byte away is not a lost site');
        Table.PutEnteredByteBack(S);
        Assert.AreEqual($CC, Integer(Space.ByteAt(S)), 'the $CC back');
        Space.Put(S, [$90]);
        Live.State(Table, Space).ProgramRead(S, @Shown, 1);
        Assert.AreEqual($90, Integer(Shown), 'the program''s own byte is shown');
        Assert.AreEqual(Ord(cssLost), Ord(SiteInfo(Table, Base, $100).State), 'and the site is given up');
      finally
        Table.Free;
      end;
    finally
      Live.Free;
      Space.Free;
    end;
  end;
end;

procedure TCountingPatchTableTests.CountsHonourAPauseAndAClear;
// What a collection reads: a pause holds the counts still (a counter's
// increase over the paused interval is left out), a clear takes the current
// values as zero. For a counter in the target (a jump's payload, written here
// by hand) and for the debugger's own count of a $CC-entered site alike.
begin
  var Space := TFakeSpace.Create(MODULE64 + MODULE_SIZE + $10000);
  var Live := TFakeLive.Create;
  try
    Space.AddBlock(MODULE64, MODULE_SIZE);
    var Span: Integer;
    PutJumpable(Space, MODULE64 + $100, True, Span);
    Space.Put(MODULE64 + $200, [$48, $8B, $43, $08]);
    var Table := TCountingPatchTable.Create(Space.Memory);
    try
      var Outcome: TCountingArmOutcome;
      Assert.IsTrue(Table.Install(KEY, MODULE64, MODULE_SIZE, True, [Plan(cfJump, $100, Span), Plan(cfEntered, $200, 4)],
        Live.State(Table, Space), Outcome));
      Assert.AreEqual(2, Outcome.InstalledTotal, 'both installed');
      var Counter := SiteInfo(Table, MODULE64, $100).Counter;
      var SetCounter: TProc<UInt64> :=
        procedure(Value: UInt64)
        begin
          Space.Write(Counter, @Value, 8);
        end;
      var Both: TFunc<string> :=
        function: string
        begin
          var Counts := Table.Counts(KEY);
          Result := Format('%d/%d', [CountOf(Counts, $100), CountOf(Counts, $200)]);
        end;
      SetCounter(10);
      Table.CountEntered(MODULE64 + $200);
      Table.CountEntered(MODULE64 + $200);
      Assert.AreEqual('10/2', Both(), 'counted');
      Table.PauseCounts;
      SetCounter(15);
      Table.CountEntered(MODULE64 + $200);
      Assert.AreEqual('10/2', Both(), 'while paused the counts stand still');
      Table.ResumeCounts;
      Assert.AreEqual('10/2', Both(), 'what the pause gained is left out');
      SetCounter(17);
      Table.CountEntered(MODULE64 + $200);
      Assert.AreEqual('12/3', Both(), 'counting again');
      Table.ClearCounts;
      Assert.AreEqual('0/0', Both(), 'a clear takes the current values as zero');
      SetCounter(20);
      Table.CountEntered(MODULE64 + $200);
      Assert.AreEqual('3/1', Both(), 'counting from the clear');
    finally
      Table.Free;
    end;
  finally
    Live.Free;
    Space.Free;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TCountingPatchTableTests);

end.
