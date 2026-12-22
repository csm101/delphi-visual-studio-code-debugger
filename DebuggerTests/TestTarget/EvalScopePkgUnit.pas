unit EvalScopePkgUnit;

// The unit of a runtime package EvalScopeSample.exe loads.

interface

var
  /// <summary>Also in EvalScopeUnitA and EvalScope.Dotted.</summary>
  GShared: Integer = 33;
  /// <summary>In this package only.</summary>
  GOnlyInPackage: Integer = 3300;

implementation

end.
