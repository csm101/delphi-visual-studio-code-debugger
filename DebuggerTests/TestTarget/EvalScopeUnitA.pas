unit EvalScopeUnitA;

// One of three units with a global of the same name (EvalScopeSample.dpr).

interface

type
  /// <summary>Only for its field of the name of a unit.</summary>
  TNamesake = record
    GShared: Integer;
  end;

var
  /// <summary>Also in EvalScope.Dotted and EvalScopePkgUnit.</summary>
  GShared: Integer = 11;
  /// <summary>In this unit only.</summary>
  GOnlyInA: string;

/// <summary>A local of the name of this unit hides the unit.</summary>
/// <param name="Added">What the global grows by.</param>
procedure StopWithALocalNamedLikeAUnit(Added: Integer);

implementation

procedure StopWithALocalNamedLikeAUnit(Added: Integer);
begin
  var EvalScopeUnitA := Default(TNamesake);
  EvalScopeUnitA.GShared := 77;
  GOnlyInA := 'only A';
  Inc(GShared, EvalScopeUnitA.GShared - 77 + Added);  // {BP:LOCAL_NAMED_LIKE_UNIT}
end;

initialization
  GOnlyInA := 'only A';

end.
