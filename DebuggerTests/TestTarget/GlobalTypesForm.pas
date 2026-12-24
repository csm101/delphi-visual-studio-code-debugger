unit GlobalTypesForm;

// The program of the report: a form whose variable has the type the unit
// declares, in a unit with few types (GlobalTypesTests.pas). The form is created
// and never shown.

interface

uses
  System.Classes, Vcl.Forms, Vcl.StdCtrls;

type
  TFrmTypes = class(TForm)
    procedure FormCreate(Sender: TObject);
  private
    FCount: Integer;
  public
    lblVersion: TLabel;
  end;

var
  FrmTypes: TFrmTypes;
  FrmNever: TFrmTypes;

implementation

procedure TFrmTypes.FormCreate(Sender: TObject);
begin
  FCount := 5;
  lblVersion := TLabel.Create(Self);
  lblVersion.Caption := 'v1.2';
  Tag := FCount;                            // {BP:IN_FORM}
end;

end.
