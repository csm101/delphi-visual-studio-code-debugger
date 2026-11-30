unit SamplingSupport;

// What the engine offers a sampler that runs on a thread of its own
// (docs/PROFILER_COVERAGE_PLAN.md, increment 13; docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Sampling profiler").
//
// IStackSampleTarget (SampleWalk.pas) is for the thread that pumps the debug
// events: its methods read the engine's tables. A sampler thread needs three
// more things, and they are here:
//
//   * to be told, from the pump thread, when the engine itself makes the
//     program stand still -- a reported stop, a step, a call the debugger makes
//     into the program, the threads it holds while one runs a breakpoint's
//     instruction -- because a sample taken then measures the debugger;
//   * to be told about every thread that starts and ends, with a handle it can
//     duplicate before the engine closes its own;
//   * to read the PROGRAM's bytes of code from its own thread: a page of code
//     that holds a breakpoint byte, read raw, would be walked as `int 3`.
//
// Nothing here is called while no sampling collection runs: the engine tests
// one interface reference for nil at each of its hooks.

interface

uses
  Winapi.Windows;

type
  /// <summary>What a sampler is told by the engine. Every method is called on
  /// the thread that pumps the debug events, and must return quickly.</summary>
  ISamplingListener = interface
    ['{5B7E2C41-9A3D-4F60-B1E8-7D24C6A90F13}']
    /// <summary>The engine starts (True) or stops (False) making the program
    /// stand still for its own purposes: a reported stop, a step in flight, a
    /// call the debugger makes into the program, threads held while another
    /// runs a breakpoint's instruction. Going busy must not return while a
    /// thread of the program is suspended by the sampler.</summary>
    /// <param name="Busy">The new state.</param>
    procedure EngineBusyChanged(Busy: Boolean);
    /// <summary>A thread of the program started (or was found at an attach,
    /// or was there when the listener was set). The handle is the engine's
    /// and is closed at the thread's end: duplicate it to keep it.</summary>
    /// <param name="ThreadId">The thread's id.</param>
    /// <param name="Handle">The engine's handle of it.</param>
    procedure ThreadStarted(ThreadId: Cardinal; Handle: THandle);
    /// <summary>A thread of the program ended.</summary>
    /// <param name="ThreadId">The thread's id.</param>
    procedure ThreadEnded(ThreadId: Cardinal);
  end;

  /// <summary>The engine's side for a sampler on a thread of its own.
  /// <c>TWinDebugger</c> implements it; callers reach it with Supports.</summary>
  ISamplingSupport = interface
    ['{E3A90D27-61C4-4B8F-9E52-0C7A18F4B6D9}']
    /// <summary>Sets the listener, or removes it (nil). On the pump thread.
    /// Setting it tells it, at once, every thread known now and whether the
    /// engine is busy now; from then on the engine keeps, beside every
    /// breakpoint byte it writes, the program's byte under it for
    /// <c>ReadProgramBytesAnyThread</c>.</summary>
    /// <param name="Listener">The listener; nil removes the one set.</param>
    procedure SetSamplingListener(const Listener: ISamplingListener);
    /// <summary>The program's bytes at an address, from any thread: what the
    /// code is without the breakpoint bytes and counting probes the debugger
    /// wrote over it. Valid while a listener is set.</summary>
    /// <param name="VA">Address.</param>
    /// <param name="Buf">Receives Size bytes.</param>
    /// <param name="Size">Bytes to read.</param>
    /// <returns>False unless every byte was read.</returns>
    function ReadProgramBytesAnyThread(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>Whether the engine makes the program stand still now (see
    /// <c>ISamplingListener.EngineBusyChanged</c>). On the pump thread.</summary>
    function SamplingEngineBusy: Boolean;
    /// <summary>The exported routine that starts at or below an address of a
    /// loaded module: how a frame in a library without debug information is
    /// named. On the pump thread.</summary>
    /// <param name="VA">The address.</param>
    /// <param name="Name">The export's name.</param>
    /// <param name="EntryVA">Where it starts.</param>
    /// <returns>False when no export of a loaded module lies at or below it.</returns>
    function ExportedRoutineAt(VA: UInt64; out Name: string; out EntryVA: UInt64): Boolean;
  end;

implementation

end.
