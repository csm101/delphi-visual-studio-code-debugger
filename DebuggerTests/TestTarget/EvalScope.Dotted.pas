unit EvalScope.Dotted;

// A unit whose name has a dot (EvalScopeSample.dpr).

interface

var
  /// <summary>Also in EvalScopeUnitA and EvalScopePkgUnit.</summary>
  GShared: Integer = 22;
  /// <summary>In this unit only.</summary>
  GOnlyInDotted: Integer = 2200;

implementation

end.
