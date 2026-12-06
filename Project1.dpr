program Project1;

uses
  System.StartUpCopy,
  FMX.Forms,
  FMX.Skia,
  SkImageCache in 'SkImageCache.pas',
  SkZones in 'SkZones.pas',
  SkVirtualList.Core in 'SkVirtualList.Core.pas',
  SkUiDsl in 'SkUiDsl.pas',
  SkUiDsl.Json in 'SkUiDsl.Json.pas',
  SkCardRenderers.Biz in 'SkCardRenderers.Biz.pas',
  Biz.OrderModel in 'Biz.OrderModel.pas',
  Biz.OrderRenderer in 'Biz.OrderRenderer.pas',
  Unit1 in 'Unit1.pas' {Form1},
  SkAsync in 'SkAsync.pas';

{$R *.res}

begin
  GlobalUseSkia := True;
  Application.Initialize;
  Application.CreateForm(TForm1, Form1);
  Application.Run;
end.
