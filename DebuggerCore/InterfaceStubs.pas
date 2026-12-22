unit InterfaceStubs;

// The adjustor stubs of an interface method table, recognised by their code. An
// interface reference points into the object, not at it: what the table holds for
// a method is a stub that moves Self back to the start of the object and goes on
// to the method. The stubs were measured on dcc64 and dcc32
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "A step into a call through an
// interface"): directly to a method known at compile time, through the VMT for a
// virtual one, by a lookup in the RTL for a dynamic one.
//
// The code alone does not prove a stub: any routine may begin with an addition.
// The caller also checks that the table the reference points at holds it.

interface

uses
  System.SysUtils;

const
  /// <summary>The bytes the longest stub takes, and so what a caller reads.</summary>
  MAX_INTERFACE_STUB_BYTES = 80;

type
  /// <summary>Where the stub finds the interface reference it adjusts.</summary>
  TStubSelf = (ssNone, ssRcx, ssEax, ssFirstStackArgument);

/// <summary>Whether code is an adjustor stub, from its first byte to its jump.</summary>
/// <param name="Code">The bytes at the address, the program's own.</param>
/// <param name="Is64">Whether the program is a 64-bit one.</param>
/// <param name="Length">How many bytes the stub takes.</param>
/// <returns>Where Self is before the adjustment; ssNone when it is not a stub.</returns>
function DecodeInterfaceStub(const Code: TBytes; Is64: Boolean; out Length: Integer): TStubSelf;

implementation

const
  // Two hexadecimal digits a byte, `??` for any. A stub is an adjustment and
  // what follows it.
  X64_ADJUSTMENTS: array[0..3] of string = (
    '4883C1??',                   // add rcx, imm8
    '4881C1????????',             // add rcx, imm32
    '488D49??',                   // lea rcx, [rcx+disp8]
    '488D89????????');            // lea rcx, [rcx+disp32]
  X86_EAX_ADJUSTMENTS: array[0..2] of string = (
    '83C0??',                     // add eax, imm8
    '05????????',                 // add eax, imm32
    '81C0????????');              // the same, the long form
  X86_STACK_ADJUSTMENTS: array[0..1] of string = (
    '83442404??',                 // add dword ptr [esp+4], imm8
    '81442404????????');          // add dword ptr [esp+4], imm32

  X64_ENDINGS: array[0..4] of string = (
    'E9????????', 'EB??',         // jmp method
    '488B01FF20',                 // mov rax, [rcx]; jmp [rax]
    '488B01FF60??',               // jmp [rax+disp8]
    '488B01FFA0????????');        // jmp [rax+disp32]
  X86_EAX_ENDINGS: array[0..5] of string = (
    'E9????????', 'EB??',
    '508B008B00870424C3',         // push eax; mov eax, [eax]; mov eax, [eax]; xchg [esp], eax; ret
    '508B008B40??870424C3',
    '508B008B80????????870424C3',
    '50525166BA????E8????????595A870424C3');   // push eax/edx/ecx; mov dx, index; call the lookup; ...; ret
  X86_STACK_ENDINGS: array[0..5] of string = (
    'E9????????', 'EB??',
    '8B4424048B00FF20',           // mov eax, [esp+4]; mov eax, [eax]; jmp [eax]
    '8B4424048B00FF60??',
    '8B4424048B00FFA0????????',
    '8B44240466BA????E8????????FFE0');         // mov eax, [esp+4]; mov dx, index; call the lookup; jmp eax

  // The dynamic stub of dcc64 saves the argument registers before it adjusts.
  X64_LOOKUP_START  = '48895424104C894424184C894C24204883EC28';
  X64_LOOKUP_ENDING = '48894C243066BA????E8????????488B4C24304883C428488B5424104C8B4424184C8B4C2420FFE0';

function MatchesAt(const Code: TBytes; const Pattern: string; var At: Integer): Boolean;
begin
  var Count := Pattern.Length div 2;
  if At + Count > System.Length(Code) then
    Exit(False);
  for var I := 0 to Count - 1 do begin
    var Digits := Pattern.Substring(2 * I, 2);
    if (Digits <> '??') and (Code[At + I] <> StrToInt('$' + Digits)) then
      Exit(False);
  end;
  Inc(At, Count);
  Result := True;
end;

function MatchesOneOf(const Code: TBytes; const Patterns: array of string; var At: Integer): Boolean;
begin
  for var Pattern in Patterns do
    if MatchesAt(Code, Pattern, At) then
      Exit(True);
  Result := False;
end;

function DecodeInterfaceStub(const Code: TBytes; Is64: Boolean; out Length: Integer): TStubSelf;

  function Follows(const Adjustments, Endings: array of string): Boolean;
  begin
    Length := 0;
    Result := MatchesOneOf(Code, Adjustments, Length) and MatchesOneOf(Code, Endings, Length);
  end;

  function IsX64Lookup: Boolean;
  begin
    Length := 0;
    Result := MatchesAt(Code, X64_LOOKUP_START, Length) and MatchesOneOf(Code, X64_ADJUSTMENTS, Length) and
      MatchesAt(Code, X64_LOOKUP_ENDING, Length);
  end;

begin
  if Is64 then begin
    if Follows(X64_ADJUSTMENTS, X64_ENDINGS) or IsX64Lookup then
      Exit(ssRcx);
  end else begin
    if Follows(X86_EAX_ADJUSTMENTS, X86_EAX_ENDINGS) then
      Exit(ssEax);
    if Follows(X86_STACK_ADJUSTMENTS, X86_STACK_ENDINGS) then
      Exit(ssFirstStackArgument);
  end;
  Length := 0;
  Result := ssNone;
end;

end.
