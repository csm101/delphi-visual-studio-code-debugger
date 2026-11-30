unit ProfRtStubs;

// The entry points of the timing runtime DLL (docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Routine timing"). A trampoline reaches a stub with
//
//   push <id>            the routine, as a 32-bit immediate
//   call [slot]          the slot holds the stub's address
//
// so that at the stub's first instruction the return address into the
// trampoline is at [SP] and the id at [SP + pointer size]; the program's stack
// pointer at the site is SP + two pointers. A stub saves every register the
// calling convention lets a callee change -- and the flags, and on x64 the
// volatile XMM registers -- calls the Pascal logic (ProfRtCore.pas), puts them
// back and returns with the id popped. The program's registers, arguments in
// flight at an entry and results at an exit included, are untouched.
//
// x86 only: ProfRtReturnThunk is where a routine whose return address was
// replaced returns to. It asks the logic for the original address, writes it
// into a slot it reserved on the stack, restores everything and returns there.
//
// ProfRtAttach is called once by the debugger, through a call it makes in the
// target, with the arena it allocated: it records the arena and writes the
// stubs' addresses into its header.

interface

/// <summary>Records the arena and writes the stubs' addresses into its header.</summary>
/// <param name="Arena">The arena, its header filled.</param>
/// <returns>1 when attached, 0 when the header is not one this runtime knows.</returns>
function ProfRtAttach(Arena: Pointer): Integer;

/// <summary>The entry stub. Reached by a trampoline only.</summary>
procedure ProfRtEnterStub;

/// <summary>The exit stub. Reached by a trampoline only.</summary>
procedure ProfRtLeaveStub;

{$IFDEF CPUX86}
/// <summary>The thunk a replaced return address leads to.</summary>
procedure ProfRtReturnThunk;
{$ENDIF}

implementation

uses
  TimingArena, ProfRtCore;

const
  /// <summary>Written into the header at attach.</summary>
  PROFRT_RUNTIME_VERSION = 1;

{$IFDEF CPUX64}

procedure ProfRtEnterStub;
asm
  .NOFRAME
  pushfq
  push rax
  push rcx
  push rdx
  push r8
  push r9
  push r10
  push r11
  // [rsp + 64] return into the trampoline, [rsp + 72] the id, rsp + 80 the site.
  mov ecx, dword ptr [rsp + 72]
  lea rdx, [rsp + 80]
  mov r8, qword ptr [rsp + 64]
  push rbx
  mov rbx, rsp
  and rsp, -16
  sub rsp, 128
  movdqu [rsp + 32], xmm0
  movdqu [rsp + 48], xmm1
  movdqu [rsp + 64], xmm2
  movdqu [rsp + 80], xmm3
  movdqu [rsp + 96], xmm4
  movdqu [rsp + 112], xmm5
  call RtEnter
  movdqu xmm0, [rsp + 32]
  movdqu xmm1, [rsp + 48]
  movdqu xmm2, [rsp + 64]
  movdqu xmm3, [rsp + 80]
  movdqu xmm4, [rsp + 96]
  movdqu xmm5, [rsp + 112]
  mov rsp, rbx
  pop rbx
  pop r11
  pop r10
  pop r9
  pop r8
  pop rdx
  pop rcx
  pop rax
  popfq
  ret 8
end;

procedure ProfRtLeaveStub;
asm
  .NOFRAME
  pushfq
  push rax
  push rcx
  push rdx
  push r8
  push r9
  push r10
  push r11
  mov ecx, dword ptr [rsp + 72]
  lea rdx, [rsp + 80]
  mov r8, qword ptr [rsp + 64]
  push rbx
  mov rbx, rsp
  and rsp, -16
  sub rsp, 128
  movdqu [rsp + 32], xmm0
  movdqu [rsp + 48], xmm1
  movdqu [rsp + 64], xmm2
  movdqu [rsp + 80], xmm3
  movdqu [rsp + 96], xmm4
  movdqu [rsp + 112], xmm5
  call RtLeave
  movdqu xmm0, [rsp + 32]
  movdqu xmm1, [rsp + 48]
  movdqu xmm2, [rsp + 64]
  movdqu xmm3, [rsp + 80]
  movdqu xmm4, [rsp + 96]
  movdqu xmm5, [rsp + 112]
  mov rsp, rbx
  pop rbx
  pop r11
  pop r10
  pop r9
  pop r8
  pop rdx
  pop rcx
  pop rax
  popfq
  ret 8
end;

{$ELSE}

procedure ProfRtEnterStub;
asm
  pushfd
  push eax
  push ecx
  push edx
  // [esp + 16] return into the trampoline, [esp + 20] the id, esp + 24 the site.
  mov eax, dword ptr [esp + 20]
  lea edx, [esp + 24]
  mov ecx, dword ptr [esp + 16]
  call RtEnter
  pop edx
  pop ecx
  pop eax
  popfd
  ret 4
end;

procedure ProfRtLeaveStub;
asm
  pushfd
  push eax
  push ecx
  push edx
  mov eax, dword ptr [esp + 20]
  lea edx, [esp + 24]
  mov ecx, dword ptr [esp + 16]
  call RtLeave
  pop edx
  pop ecx
  pop eax
  popfd
  ret 4
end;

procedure ProfRtReturnThunk;
asm
  // A slot for the address to return to, then what the logic may change.
  push eax
  pushfd
  push eax
  push ecx
  push edx
  // The stack pointer the routine's `ret` left: above the five pushes.
  lea eax, [esp + 20]
  call RtReturnThunk
  mov dword ptr [esp + 16], eax
  pop edx
  pop ecx
  pop eax
  popfd
  ret
end;

{$ENDIF}

function ProfRtAttach(Arena: Pointer): Integer;
begin
  Result := 0;
  var H := PTimingArenaHeader(Arena);
  if not RtAttach(H) then
    Exit;
  H.EnterHandler := UInt64(NativeUInt(@ProfRtEnterStub));
  H.LeaveHandler := UInt64(NativeUInt(@ProfRtLeaveStub));
{$IFDEF CPUX86}
  H.ReturnThunk := UInt64(NativeUInt(@ProfRtReturnThunk));
{$ELSE}
  H.ReturnThunk := 0;
{$ENDIF}
  H.RuntimeVersion := PROFRT_RUNTIME_VERSION;
  H.Attached := 1;
  Result := 1;
end;

exports
  ProfRtAttach,
  RtTicks name 'ProfRtTicks',
  ProfRtEnterStub,
{$IFDEF CPUX86}
  ProfRtReturnThunk,
{$ENDIF}
  ProfRtLeaveStub;

end.
