unit GlobalTypesTiny;

// A unit that imports no type at all: its own first type is number 1
// (GlobalTypesTests.pas). Any use of a type of another unit removes the case.

interface

type
  TLamp = (laOff, laOn, laBroken);

var
  GLamp: TLamp = laBroken;

implementation

end.
