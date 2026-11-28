program FramelessStackSample;

// Fixture for the stop-time call stack of a 32-bit target
// (DebuggerCore\WinDebuggerX86.pas, WalkRawFrames;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "x86 stack walking").
//
// dcc32 gives a routine a frame only when it has something to address through
// EBP -- locals, stack parameters -- with optimization off as well. A routine
// without one leaves no saved-EBP link, so the return address into ITS caller
// is in no link, and a walk of the links alone loses that caller. The call
// chain of this program alternates routines WITH a frame and routines WITHOUT
// one, so that a lost caller is a named routine the tests ask for:
//
//   Leaf        asm, no frame
//   KeeperOne   frame: Seed, Token = 1101
//   HopOne      no frame
//   KeeperTwo   frame: Depth, Token = 2202, Name
//   HopThree    no frame
//   HopTwo      no frame            (two without a frame in a row)
//   KeeperThree frame: Seed, Token = 3303, Ratio
//   main block
//
// and, called from the main block afterwards, SystemHop (no frame) and
// SystemKeeper (frame), each of which calls into the operating system.
//
// The three Keepers hold a local of the same NAME with different values: a
// frame that reads another routine's locals shows the wrong number rather than
// nothing. Wide takes two of its five parameters on the stack and removes them
// when it returns (`ret 8` on x86): its caller's stack pointer is that much
// further up.
//
// On x64 every routine has unwind data and the same chain comes out of
// StackWalk64: the 64-bit build is what the 32-bit stack is compared with,
// stop for stop.
//
// Separate target on purpose: adding scenarios to TestTarget shifts RSM
// per-unit import indices and perturbs first-hit marker ordering, which has
// broken unrelated tests before (docs/TRAPS.md, "Fixture design").
//
// GUI subsystem and deliberately silent: it is launched by the test runner.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

var
  GSink: Integer = 1;

// No frame, and nothing pushed: the return address is on top of the stack.
// The marker is not on the first instruction: a breakpoint there is moved,
// differently on each bitness (docs/TRAPS.md, "Fixture design").
function Leaf(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        MOV     RAX, RCX
        ADD     RAX, 7                       // {BP:FS_LEAF_64}
        RET
end;
{$ELSE}
asm
        MOV     EDX, EAX
        ADD     EAX, 7                       // {BP:FS_LEAF_32}
        RET
end;
{$ENDIF}

// D and E travel on the stack on x86, and the routine removes them.
function Wide(A, B, C, D, E: Integer): Integer;
begin
  Result := A + B + C + D + E;
  Result := Result + GSink;                  // {BP:FS_WIDE}
end;

function KeeperOne(Seed: Integer): Integer;
var
  Token: Integer;
begin
  Token := 1101;
  Result := Integer(Leaf(Seed + Token));     // {BP:FS_KEEPER_ONE_CALL}
  Result := Result + Wide(Token, 2, 3, 4, 5);
  Result := Result + Token + Seed;           // {BP:FS_KEEPER_ONE}
end;

procedure HopOne;
begin
  GSink := GSink + KeeperOne(GSink and 7);
  Inc(GSink);                                // {BP:FS_HOP_ONE}
end;

function KeeperTwo(Depth: Integer): Integer;
var
  Token: Integer;
  Name: string;
begin
  Token := 2202;
  Name := 'two/' + IntToStr(Depth);
  HopOne;
  Result := Token + Length(Name) + Depth;    // {BP:FS_KEEPER_TWO}
end;

procedure HopThree;
begin
  GSink := GSink + KeeperTwo(9);
  Inc(GSink);                                // {BP:FS_HOP_THREE}
end;

procedure HopTwo;
begin
  HopThree;
  Inc(GSink);                                // {BP:FS_HOP_TWO}
end;

function KeeperThree(Seed: Integer): Integer;
var
  Token: Integer;
  Ratio: Double;
begin
  Token := 3303;
  Ratio := 2.5;
  HopTwo;
  Result := Token + Seed + Trunc(Ratio);     // {BP:FS_KEEPER_THREE}
end;

// A call into the system from a routine without a frame and from one with a
// frame: a step INTO the marked line finds no source in the callee and runs to
// the return address instead, which has to be the one of that call. The
// marker is not on the first statement (docs/TRAPS.md, "Fixture design").
procedure SystemHop;
begin
  Inc(GSink);
  GSink := GSink + Integer(GetTickCount and 1);     // {BP:FS_SYSTEM_HOP}
  Inc(GSink);
end;

function SystemKeeper(Seed: Integer): Integer;
var
  Token: Integer;
begin
  Token := 4404 + Seed;
  Token := Token + Integer(GetTickCount and 1);     // {BP:FS_SYSTEM_KEEPER}
  Result := Token;
end;

begin
  GSink := GSink + 1;                        // {BP:FS_MAIN_FIRST}
  GSink := GSink + KeeperThree(40);
  SystemHop;
  GSink := GSink + SystemKeeper(1);
  GSink := GSink + 1;                        // {BP:FS_MAIN_LAST}
end.
