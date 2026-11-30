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
// Three stubs: the entry, the exit and (increment 15) the line event.
//
// x64: the program's registers are saved at fixed places below the site's
// stack pointer S (the one the runtime records in the thread's slot while it
// is inside): rbp at S - 24, then the flags, rax, rcx, rdx, r8, r9, r10, r11
// and rbx at S - 32 down to S - 96. The debugger reads them there to show a
// thread it stopped inside the runtime as the program at the site
// (TWinDebugger.MapOutOfTimingRuntime): the runtime's own frames have no
// unwind data a walker could cross.
//
// x86: the same idea, below the site's stack pointer S: ebp at S - 12, then
// the flags, eax, ecx, edx, ebx, esi and edi at S - 16 down to S - 40 (S - 4 is
// the id, S - 8 the return address into the trampoline).
//
// x86 only: ProfRtReturnThunk is where a routine whose return address was
// replaced returns to. It asks the logic for the original address, writes it
// into a slot it reserved on the stack, restores everything and returns there.
// Below the stack pointer T the routine's `ret` left: the slot at T - 4, then
// ebp at T - 8 and the flags, eax, ecx, edx, ebx, esi and edi down to T - 36;
// the logic records T and the original address in the thread's slot while it
// closes the frame (TIMING_IN_THUNK).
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

/// <summary>The line stub. Reached by a trampoline only.</summary>
procedure ProfRtLineStub;

{$IFDEF CPUX86}
/// <summary>The thunk a replaced return address leads to.</summary>
procedure ProfRtReturnThunk;
{$ENDIF}

implementation

uses
  TimingArena, ProfRtCore;

const
  /// <summary>Written into the header at attach.</summary>
  PROFRT_RUNTIME_VERSION = 3;

{$IFDEF CPUX64}

// The three stubs are the same but for the routine they call. The layout of
// the saved registers is the debugger's to read (see the unit's header); keep
// the order of the pushes.

procedure ProfRtEnterStub;
asm
  .NOFRAME
  push rbp
  pushfq
  push rax
  push rcx
  push rdx
  push r8
  push r9
  push r10
  push r11
  // [rsp + 72] return into the trampoline, [rsp + 80] the id, rsp + 88 the site.
  mov ecx, dword ptr [rsp + 80]
  lea rdx, [rsp + 88]
  mov r8, qword ptr [rsp + 72]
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
  pop rbp
  ret 8
end;

procedure ProfRtLeaveStub;
asm
  .NOFRAME
  push rbp
  pushfq
  push rax
  push rcx
  push rdx
  push r8
  push r9
  push r10
  push r11
  mov ecx, dword ptr [rsp + 80]
  lea rdx, [rsp + 88]
  mov r8, qword ptr [rsp + 72]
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
  pop rbp
  ret 8
end;

procedure ProfRtLineStub;
asm
  .NOFRAME
  push rbp
  pushfq
  push rax
  push rcx
  push rdx
  push r8
  push r9
  push r10
  push r11
  mov ecx, dword ptr [rsp + 80]
  lea rdx, [rsp + 88]
  mov r8, qword ptr [rsp + 72]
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
  call RtLine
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
  pop rbp
  ret 8
end;

{$ELSE}

// The three stubs are the same but for the routine they call. The layout of
// the saved registers is the debugger's to read (see the unit's header); keep
// the order of the pushes. ebx, esi, edi and ebp are the logic's to preserve;
// they are saved here all the same, so that every register of the program has
// its fixed place.

procedure ProfRtEnterStub;
asm
  push ebp
  pushfd
  push eax
  push ecx
  push edx
  push ebx
  push esi
  push edi
  // [esp + 32] return into the trampoline, [esp + 36] the id, esp + 40 the site.
  mov eax, dword ptr [esp + 36]
  lea edx, [esp + 40]
  mov ecx, dword ptr [esp + 32]
  call RtEnter
  pop edi
  pop esi
  pop ebx
  pop edx
  pop ecx
  pop eax
  popfd
  pop ebp
  ret 4
end;

procedure ProfRtLeaveStub;
asm
  push ebp
  pushfd
  push eax
  push ecx
  push edx
  push ebx
  push esi
  push edi
  mov eax, dword ptr [esp + 36]
  lea edx, [esp + 40]
  mov ecx, dword ptr [esp + 32]
  call RtLeave
  pop edi
  pop esi
  pop ebx
  pop edx
  pop ecx
  pop eax
  popfd
  pop ebp
  ret 4
end;

procedure ProfRtLineStub;
asm
  push ebp
  pushfd
  push eax
  push ecx
  push edx
  push ebx
  push esi
  push edi
  mov eax, dword ptr [esp + 36]
  lea edx, [esp + 40]
  mov ecx, dword ptr [esp + 32]
  call RtLine
  pop edi
  pop esi
  pop ebx
  pop edx
  pop ecx
  pop eax
  popfd
  pop ebp
  ret 4
end;

procedure ProfRtReturnThunk;
asm
  // A slot for the address to return to, then the program's registers.
  push eax
  push ebp
  pushfd
  push eax
  push ecx
  push edx
  push ebx
  push esi
  push edi
  // The stack pointer the routine's `ret` left: above the nine pushes.
  lea eax, [esp + 36]
  call RtReturnThunk
  mov dword ptr [esp + 32], eax
  pop edi
  pop esi
  pop ebx
  pop edx
  pop ecx
  pop eax
  popfd
  pop ebp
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
  H.LineHandler := UInt64(NativeUInt(@ProfRtLineStub));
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
  ProfRtLineStub,
  ProfRtLeaveStub;

end.
