unit SkUiDsl.Json;

(*==============================================================================
  SkUiDsl.Json - SkUiDsl JSON 动态模板解析与热更新引擎

  核心能力：
    1. 与 SkUiDsl 1:1 同构的 JSON Schema，支持全部容器与原子组件；
    2. 零第三方依赖：基于原生 System.JSON 与 System.Rtti；
    3. 动态数据绑定：支持 {{Field}}、{{Price|0.0}} 格式化、数组/布尔绑定、点号路径、
       TJSONObject 数据源及自定义 OnResolveField 回调；
    4. 条件渲染与明细循环：支持 visibleIf（如 "ShopTag"、"Rating>=4.7"）与
       repeat（如订单明细 "Details"，支持 $index 与热区偏移表达）；
    5. 语义常量映射：自动识别 #RRGGBB / #AARRGGBB / $AARRGGBB、FONT_SIZE_*、
       SkZones 常量名及内置 SVG_STAR / SVG_CLOCK / SVG_PIN / SVG_CART。
==============================================================================*)

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes, System.Math,
  System.JSON, System.Rtti, System.TypInfo, System.Generics.Collections,
  System.Skia, SkVirtualList.Core, SkUiDsl, SkZones;

const
  SVG_CART_PATH  = 'M7 18c-1.1 0-1.99.9-1.99 2S5.9 22 7 22s2-.9 2-2-.9-2-2-2zM1 2v2h2l3.6 7.59-1.35 2.45c-.16.28-.25.61-.25.96 0 1.1.9 2 2 2h12v-2H7.42c-.14 0-.25-.11-.25-.25l.03-.12.9-1.63h7.45c.75 0 1.41-.41 1.75-1.03l3.58-6.49c.08-.14.12-.31.12-.48 0-.55-.45-1-1-1H5.21l-.94-2H1zm16 16c-1.1 0-1.99.9-1.99 2s.89 2 1.99 2 2-.9 2-2-.9-2-2-2z';
  SVG_CLOCK_PATH = 'M11.99 2C6.47 2 2 6.48 2 12s4.47 10 9.99 10C17.52 22 22 17.52 22 12S17.52 2 11.99 2zM12 20c-4.42 0-8-3.58-8-8s3.58-8 8-8 8 3.58 8 8-3.58 8-8 8zm.5-13H11v6l5.25 3.15.75-1.23-4.5-2.67z';
  SVG_PIN_PATH   = 'M12 2C8.13 2 5 5.13 5 9c0 5.25 7 13 7 13s7-7.75 7-13c0-3.87-3.13-7-7-7zm0 9.5c-1.38 0-2.5-1.12-2.5-2.5s1.12-2.5 2.5-2.5 2.5 1.12 2.5 2.5-1.12 2.5-2.5 2.5z';
  SVG_STAR_PATH  = 'M12 17.27L18.18 21l-1.64-7.03L22 9.24l-7.19-.61L12 2 9.19 8.63 2 9.24l5.46 4.73L5.82 21z';
  SVG_HEART_PATH = 'M12 21.35l-1.45-1.32C5.4 15.36 2 12.28 2 8.5 2 5.42 4.42 3 7.5 3c1.74 0 3.41.81 4.5 2.09C13.09 3.81 14.76 3 16.5 3 19.58 3 22 5.42 22 8.5c0 3.78-3.4 6.86-8.55 11.54L12 21.35z';

type
  TJsonFieldResolver = reference to function(AItem: TObject; const AFieldPath: string): TValue;

  TSkDslJsonBuilder = class
  private
    class var FRttiCtx: TRttiContext;
    class constructor Create;
    class destructor Destroy;

    class function ResolveOnObject(const AObj: TObject; const APath: string; out AValue: TValue): Boolean;
    class function ResolveField(const AItem, AScope: TObject; const AIndex: Integer;
      const AFieldPath: string; const ACustomResolver: TJsonFieldResolver): TValue;
    class function FormatValue(const AValue: TValue; const AFmt: string): string;
    class function InterpolateText(const ATpl: string; const AItem, AScope: TObject;
      const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): string;
    class function ResolveBoolProp(const AObj: TJSONObject; const AKey: string; const ADefault: Boolean;
      const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Boolean;
    class function ResolveIntProp(const AObj: TJSONObject; const AKey: string; const ADefault: Integer;
      const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Integer;
    class function ResolveStringArray(const AObj: TJSONObject; const AKey: string;
      const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): TArray<string>;

    class function ParseColor(const AStr: string; const ADefault: TAlphaColor): TAlphaColor;
    class function ParseFontSize(const AVal: TJSONValue; const ADefault: Single): Single;
    class function ParseZoneID(const AVal: TJSONValue; const AIndex: Integer): Integer;
    class function ParseSvgPath(const AStr: string): string;
    class procedure ParsePadding(const AVal: TJSONValue; out L, T, R, B: Single);
    class function EvaluateCondition(const ACond: string; const AItem, AScope: TObject;
      const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Boolean;

    class procedure BuildChildren(const AArray: TJSONArray; const ADest: TList<IUiNode>;
      const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver);
    class function BuildNodeInternal(const AJsonNode: TJSONObject; const AItem, AScope: TObject;
      const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): IUiNode;
  public
    class function BuildNode(const AJsonNode: TJSONObject; AItem: TObject = nil;
      const ACustomResolver: TJsonFieldResolver = nil): IUiNode;
    class function BuildFromJsonString(const AJsonStr: string; AItem: TObject = nil;
      const ACustomResolver: TJsonFieldResolver = nil): IUiNode;
  end;

  // 支持热更新的 JSON 声明式卡片渲染器
  TJsonCardRenderer = class(TDeclarativeCardRenderer)
  private
    FRootJson: TJSONObject;
    FTemplateNode: TJSONObject;
    FOnResolveField: TJsonFieldResolver;
    procedure FreeParsedJson;
    procedure ApplyRootMetadata;
  public
    constructor Create(const AJsonStr: string = ''); reintroduce;
    destructor Destroy; override;

    procedure LoadFromJson(const AJsonStr: string);
    procedure ReloadFromJson(const AJsonStr: string);
    function BuildLayout(AItem: TObject): IUiNode; override;

    property OnResolveField: TJsonFieldResolver read FOnResolveField write FOnResolveField;
  end;

implementation

{ TSkDslJsonBuilder }

class constructor TSkDslJsonBuilder.Create;
begin
  FRttiCtx := TRttiContext.Create;
end;

class destructor TSkDslJsonBuilder.Destroy;
begin
  FRttiCtx.Free;
end;

class function TSkDslJsonBuilder.ResolveOnObject(const AObj: TObject; const APath: string; out AValue: TValue): Boolean;
var
  Parts: TArray<string>;
  CurObj: TObject;
  JsonObj: TJSONObject;
  JsonVal: TJSONValue;
  RType: TRttiType;
  RField: TRttiField;
  RProp: TRttiProperty;
  I: Integer;
begin
  Result := False;
  AValue := TValue.Empty;
  if (AObj = nil) or APath.Trim.IsEmpty then Exit;

  Parts := APath.Trim.Split(['.']);
  CurObj := AObj;

  for I := 0 to High(Parts) do
  begin
    if CurObj = nil then Exit(False);

    if CurObj is TJSONObject then
    begin
      JsonObj := TJSONObject(CurObj);
      JsonVal := JsonObj.GetValue(Parts[I]);
      if JsonVal = nil then Exit(False);
      if I = High(Parts) then
      begin
        if JsonVal is TJSONString then
          AValue := TJSONString(JsonVal).Value
        else if JsonVal is TJSONNumber then
          AValue := TJSONNumber(JsonVal).AsDouble
        else if JsonVal is TJSONBool then
          AValue := TJSONBool(JsonVal).AsBoolean
        else
          AValue := TValue.From<TJSONValue>(JsonVal);
        Exit(True);
      end
      else if JsonVal is TJSONObject then
      begin
        CurObj := JsonVal;
        Continue;
      end
      else
        Exit(False);
    end;

    RType := FRttiCtx.GetType(CurObj.ClassType);
    if RType = nil then Exit(False);

    RField := RType.GetField(Parts[I]);
    if RField <> nil then
      AValue := RField.GetValue(CurObj)
    else
    begin
      RProp := RType.GetProperty(Parts[I]);
      if (RProp <> nil) and RProp.IsReadable then
        AValue := RProp.GetValue(CurObj)
      else
        Exit(False);
    end;

    if I < High(Parts) then
    begin
      if AValue.IsObject then
        CurObj := AValue.AsObject
      else
        Exit(False);
    end;
  end;

  Result := True;
end;

class function TSkDslJsonBuilder.ResolveField(const AItem, AScope: TObject; const AIndex: Integer;
  const AFieldPath: string; const ACustomResolver: TJsonFieldResolver): TValue;
var
  Path: string;
begin
  Result := TValue.Empty;
  Path := AFieldPath.Trim;
  if Path.IsEmpty then Exit;

  if SameText(Path, '$index') then
    Exit(TValue.From<Integer>(AIndex));

  if Assigned(ACustomResolver) then
  begin
    if AScope <> nil then
    begin
      Result := ACustomResolver(AScope, Path);
      if not Result.IsEmpty then Exit;
    end;
    if (AItem <> nil) and (AItem <> AScope) then
    begin
      Result := ACustomResolver(AItem, Path);
      if not Result.IsEmpty then Exit;
    end;
  end;

  if (AScope <> nil) and ResolveOnObject(AScope, Path, Result) then
    Exit;
  if (AItem <> nil) and (AItem <> AScope) and ResolveOnObject(AItem, Path, Result) then
    Exit;

  Result := TValue.Empty;
end;

class function TSkDslJsonBuilder.FormatValue(const AValue: TValue; const AFmt: string): string;
var
  Fmt: string;
  NumVal: Extended;
begin
  if AValue.IsEmpty then Exit('');

  Fmt := AFmt.Trim;
  case AValue.Kind of
    tkFloat:
      begin
        NumVal := AValue.AsExtended;
        if Fmt.IsEmpty then
          Result := FloatToStr(NumVal)
        else
          Result := FormatFloat(Fmt, NumVal);
      end;
    tkInteger, tkInt64:
      Result := IntToStr(AValue.AsInt64);
    tkEnumeration:
      if AValue.TypeInfo = TypeInfo(Boolean) then
        Result := BoolToStr(AValue.AsBoolean, True)
      else
        Result := AValue.ToString;
  else
    Result := AValue.ToString;
  end;
end;

class function TSkDslJsonBuilder.InterpolateText(const ATpl: string; const AItem, AScope: TObject;
  const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): string;
var
  PosStart, PosEnd, PipePos, CurPos: Integer;
  Expr, FieldName, FmtStr: string;
  Val: TValue;
  SB: TStringBuilder;
begin
  if Pos('{{', ATpl) = 0 then
    Exit(ATpl);

  SB := TStringBuilder.Create;
  try
    CurPos := 1;
    while CurPos <= Length(ATpl) do
    begin
      PosStart := Pos('{{', ATpl, CurPos);
      if PosStart = 0 then
      begin
        SB.Append(Copy(ATpl, CurPos, Length(ATpl) - CurPos + 1));
        Break;
      end;

      if PosStart > CurPos then
        SB.Append(Copy(ATpl, CurPos, PosStart - CurPos));

      PosEnd := Pos('}}', ATpl, PosStart + 2);
      if PosEnd = 0 then
      begin
        SB.Append(Copy(ATpl, PosStart, Length(ATpl) - PosStart + 1));
        Break;
      end;

      Expr := Copy(ATpl, PosStart + 2, PosEnd - (PosStart + 2));
      PipePos := Pos('|', Expr);
      if PipePos > 0 then
      begin
        FieldName := Trim(Copy(Expr, 1, PipePos - 1));
        FmtStr := Trim(Copy(Expr, PipePos + 1, Length(Expr) - PipePos));
      end
      else
      begin
        FieldName := Trim(Expr);
        FmtStr := '';
      end;

      Val := ResolveField(AItem, AScope, AIndex, FieldName, ACustomResolver);
      SB.Append(FormatValue(Val, FmtStr));
      CurPos := PosEnd + 2;
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

class function TSkDslJsonBuilder.ResolveBoolProp(const AObj: TJSONObject; const AKey: string; const ADefault: Boolean;
  const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Boolean;
var
  JVal: TJSONValue;
  S, FieldName: string;
  Val: TValue;
begin
  Result := ADefault;
  JVal := AObj.GetValue(AKey);
  if JVal = nil then Exit;

  if JVal is TJSONBool then
    Exit(TJSONBool(JVal).AsBoolean);
  if JVal is TJSONString then
  begin
    S := Trim(TJSONString(JVal).Value);
    if S.StartsWith('{{') and S.EndsWith('}}') then
    begin
      FieldName := Trim(Copy(S, 3, Length(S) - 4));
      Val := ResolveField(AItem, AScope, AIndex, FieldName, ACustomResolver);
      if not Val.IsEmpty then
      begin
        if Val.TypeInfo = TypeInfo(Boolean) then
          Exit(Val.AsBoolean);
        Exit(StrToBoolDef(Val.ToString, ADefault));
      end;
      Exit(ADefault);
    end;
    Exit(StrToBoolDef(S, ADefault));
  end;
end;

class function TSkDslJsonBuilder.ResolveIntProp(const AObj: TJSONObject; const AKey: string; const ADefault: Integer;
  const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Integer;
var
  JVal: TJSONValue;
  S, FieldName: string;
  Val: TValue;
begin
  Result := ADefault;
  JVal := AObj.GetValue(AKey);
  if JVal = nil then Exit;

  if JVal is TJSONNumber then
    Exit(TJSONNumber(JVal).AsInt);
  if JVal is TJSONString then
  begin
    S := Trim(TJSONString(JVal).Value);
    if S.StartsWith('{{') and S.EndsWith('}}') then
    begin
      FieldName := Trim(Copy(S, 3, Length(S) - 4));
      Val := ResolveField(AItem, AScope, AIndex, FieldName, ACustomResolver);
      if not Val.IsEmpty then
        Exit(StrToIntDef(Val.ToString, ADefault));
      Exit(ADefault);
    end;
    Exit(StrToIntDef(S, ADefault));
  end;
end;

class function TSkDslJsonBuilder.ResolveStringArray(const AObj: TJSONObject; const AKey: string;
  const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): TArray<string>;
var
  JVal: TJSONValue;
  JArr: TJSONArray;
  S, FieldName: string;
  Val: TValue;
  I: Integer;
begin
  Result := nil;
  JVal := AObj.GetValue(AKey);
  if JVal = nil then Exit;

  if JVal is TJSONArray then
  begin
    JArr := TJSONArray(JVal);
    SetLength(Result, JArr.Count);
    for I := 0 to JArr.Count - 1 do
      Result[I] := InterpolateText(JArr.Items[I].Value, AItem, AScope, AIndex, ACustomResolver);
    Exit;
  end;

  if JVal is TJSONString then
  begin
    S := Trim(TJSONString(JVal).Value);
    if S.StartsWith('{{') and S.EndsWith('}}') then
    begin
      FieldName := Trim(Copy(S, 3, Length(S) - 4));
      Val := ResolveField(AItem, AScope, AIndex, FieldName, ACustomResolver);
      if Val.IsEmpty then Exit;
      if Val.IsArray then
      begin
        SetLength(Result, Val.GetArrayLength);
        for I := 0 to Val.GetArrayLength - 1 do
          Result[I] := Val.GetArrayElement(I).ToString;
        Exit;
      end;
      if Val.IsObject and (Val.AsObject is TJSONArray) then
      begin
        JArr := TJSONArray(Val.AsObject);
        SetLength(Result, JArr.Count);
        for I := 0 to JArr.Count - 1 do
          Result[I] := JArr.Items[I].Value;
      end;
    end;
  end;
end;

class function TSkDslJsonBuilder.ParseColor(const AStr: string; const ADefault: TAlphaColor): TAlphaColor;
var
  Hex: string;
  Code: Cardinal;
begin
  Result := ADefault;
  Hex := Trim(AStr);
  if Hex.IsEmpty then Exit;

  if Hex.StartsWith('#') then
    Hex := Copy(Hex, 2, Length(Hex) - 1)
  else if Hex.StartsWith('$') then
    Hex := Copy(Hex, 2, Length(Hex) - 1)
  else if Hex.StartsWith('0x', True) then
    Hex := Copy(Hex, 3, Length(Hex) - 2);

  if Length(Hex) = 6 then
    Hex := 'FF' + Hex;

  if TryStrToUInt('$' + Hex, Code) then
    Result := TAlphaColor(Code);
end;

class function TSkDslJsonBuilder.ParseFontSize(const AVal: TJSONValue; const ADefault: Single): Single;
var
  S: string;
begin
  Result := ADefault;
  if AVal = nil then Exit;
  if AVal is TJSONNumber then
    Exit(TJSONNumber(AVal).AsDouble);

  S := UpperCase(Trim(AVal.Value));
  if S = 'FONT_SIZE_HERO_PRICE' then Exit(FONT_SIZE_HERO_PRICE);
  if S = 'FONT_SIZE_PRICE' then Exit(FONT_SIZE_PRICE);
  if S = 'FONT_SIZE_TITLE_LG' then Exit(FONT_SIZE_TITLE_LG);
  if S = 'FONT_SIZE_TITLE' then Exit(FONT_SIZE_TITLE);
  if S = 'FONT_SIZE_BODY' then Exit(FONT_SIZE_BODY);
  if S = 'FONT_SIZE_SUB' then Exit(FONT_SIZE_SUB);
  if S = 'FONT_SIZE_CAPTION' then Exit(FONT_SIZE_CAPTION);
  if S = 'FONT_SIZE_BADGE' then Exit(FONT_SIZE_BADGE);
  if S = 'FONT_SIZE_TINY' then Exit(FONT_SIZE_TINY);

  Result := StrToFloatDef(S, ADefault);
end;

class function TSkDslJsonBuilder.ParseZoneID(const AVal: TJSONValue; const AIndex: Integer): Integer;
  function ResolveSingleToken(const ATok: string): Integer;
  var
    U: string;
  begin
    U := UpperCase(Trim(ATok));
    if U = 'ZONE_NONE' then Exit(ZONE_NONE);
    if U = 'ZONE_CARD_MAIN' then Exit(ZONE_CARD_MAIN);
    if U = 'ZONE_IMAGE_CAROUSEL' then Exit(ZONE_IMAGE_CAROUSEL);
    if U = 'ZONE_FAVORITE_HEART' then Exit(ZONE_FAVORITE_HEART);
    if U = 'ZONE_ACTION_BUY' then Exit(ZONE_ACTION_BUY);
    if U = 'ZONE_BTN_CANCEL' then Exit(ZONE_BTN_CANCEL);
    if U = 'ZONE_BTN_LOGISTICS' then Exit(ZONE_BTN_LOGISTICS);
    if U = 'ZONE_BTN_PAY' then Exit(ZONE_BTN_PAY);
    if U = 'ZONE_ORDER_IMAGE_BASE' then Exit(ZONE_ORDER_IMAGE_BASE);
    if U = '$INDEX' then Exit(AIndex);
    Result := StrToIntDef(U, ZONE_NONE);
  end;
var
  S: string;
  Parts: TArray<string>;
  Part: string;
begin
  Result := ZONE_NONE;
  if AVal = nil then Exit;
  if AVal is TJSONNumber then
    Exit(TJSONNumber(AVal).AsInt);

  S := Trim(AVal.Value);
  if S.IsEmpty then Exit;

  if Pos('+', S) > 0 then
  begin
    Parts := S.Split(['+']);
    Result := 0;
    for Part in Parts do
      Inc(Result, ResolveSingleToken(Part));
  end
  else
    Result := ResolveSingleToken(S);
end;

class function TSkDslJsonBuilder.ParseSvgPath(const AStr: string): string;
var
  U: string;
begin
  U := UpperCase(Trim(AStr));
  if U = 'SVG_CART' then Exit(SVG_CART_PATH);
  if U = 'SVG_CLOCK' then Exit(SVG_CLOCK_PATH);
  if U = 'SVG_PIN' then Exit(SVG_PIN_PATH);
  if U = 'SVG_STAR' then Exit(SVG_STAR_PATH);
  if U = 'SVG_HEART' then Exit(SVG_HEART_PATH);
  if U = 'SVG_EMPTY_BOX' then Exit(SVG_EMPTY_BOX);
  Result := AStr;
end;

class procedure TSkDslJsonBuilder.ParsePadding(const AVal: TJSONValue; out L, T, R, B: Single);
var
  Arr: TJSONArray;
  V: Single;
begin
  L := 0; T := 0; R := 0; B := 0;
  if AVal = nil then Exit;

  if AVal is TJSONNumber then
  begin
    V := TJSONNumber(AVal).AsDouble;
    L := V; T := V; R := V; B := V;
  end
  else if AVal is TJSONArray then
  begin
    Arr := TJSONArray(AVal);
    if Arr.Count = 1 then
    begin
      V := (Arr.Items[0] as TJSONNumber).AsDouble;
      L := V; T := V; R := V; B := V;
    end
    else if Arr.Count = 2 then
    begin
      L := (Arr.Items[0] as TJSONNumber).AsDouble;
      R := L;
      T := (Arr.Items[1] as TJSONNumber).AsDouble;
      B := T;
    end
    else if Arr.Count >= 4 then
    begin
      L := (Arr.Items[0] as TJSONNumber).AsDouble;
      T := (Arr.Items[1] as TJSONNumber).AsDouble;
      R := (Arr.Items[2] as TJSONNumber).AsDouble;
      B := (Arr.Items[3] as TJSONNumber).AsDouble;
    end;
  end;
end;

class function TSkDslJsonBuilder.EvaluateCondition(const ACond: string; const AItem, AScope: TObject;
  const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): Boolean;
  function TryAsNumber(const AVal: TValue; out ANum: Double): Boolean;
  begin
    if AVal.Kind in [tkInteger, tkInt64, tkFloat] then
    begin
      ANum := AVal.AsExtended;
      Exit(True);
    end;
    Result := TryStrToFloat(AVal.ToString, ANum);
  end;
const
  Ops: array[0..5] of string = ('>=', '<=', '!=', '=', '>', '<');
var
  Cond, Op, LeftField, RightStr, LeftStr: string;
  OpPos, I: Integer;
  Val: TValue;
  LeftNum, RightNum: Double;
  Negate: Boolean;
begin
  Cond := Trim(ACond);
  if Cond.IsEmpty then Exit(True);

  for I := 0 to High(Ops) do
  begin
    Op := Ops[I];
    OpPos := Pos(Op, Cond);
    if OpPos > 0 then
    begin
      LeftField := Trim(Copy(Cond, 1, OpPos - 1));
      RightStr := Trim(Copy(Cond, OpPos + Length(Op), Length(Cond)));
      Val := ResolveField(AItem, AScope, AIndex, LeftField, ACustomResolver);
      if Val.IsEmpty then Exit(Op = '!=');

      if TryAsNumber(Val, LeftNum) and TryStrToFloat(RightStr, RightNum) then
      begin
        if Op = '>=' then Exit(LeftNum >= RightNum);
        if Op = '<=' then Exit(LeftNum <= RightNum);
        if Op = '>'  then Exit(LeftNum > RightNum);
        if Op = '<'  then Exit(LeftNum < RightNum);
        if Op = '='  then Exit(SameValue(LeftNum, RightNum, 0.0001));
        if Op = '!=' then Exit(not SameValue(LeftNum, RightNum, 0.0001));
      end
      else
      begin
        LeftStr := Val.ToString;
        if Op = '='  then Exit(SameText(LeftStr, RightStr));
        if Op = '!=' then Exit(not SameText(LeftStr, RightStr));
      end;
      Exit(False);
    end;
  end;

  Negate := Cond.StartsWith('!');
  if Negate then
    Cond := Trim(Copy(Cond, 2, Length(Cond)));

  Val := ResolveField(AItem, AScope, AIndex, Cond, ACustomResolver);
  Result := False;
  if not Val.IsEmpty then
  begin
    if Val.TypeInfo = TypeInfo(Boolean) then
      Result := Val.AsBoolean
    else if Val.IsArray then
      Result := Val.GetArrayLength > 0
    else if Val.Kind in [tkInteger, tkInt64] then
      Result := Val.AsInt64 <> 0
    else if Val.Kind = tkFloat then
      Result := not IsZero(Val.AsExtended)
    else if Val.IsObject then
      Result := Val.AsObject <> nil
    else
      Result := not Val.ToString.Trim.IsEmpty;
  end;

  if Negate then
    Result := not Result;
end;

class procedure TSkDslJsonBuilder.BuildChildren(const AArray: TJSONArray; const ADest: TList<IUiNode>;
  const AItem, AScope: TObject; const AIndex: Integer; const ACustomResolver: TJsonFieldResolver);
var
  I, J, Count: Integer;
  ChildObj: TJSONObject;
  RepeatExpr: string;
  RepeatVal: TValue;
  ListObj: TObject;
  RType: TRttiType;
  CountProp: TRttiProperty;
  ItemsProp: TRttiIndexedProperty;
  ElemObj: TObject;
  JsonArr: TJSONArray;
  Node: IUiNode;
begin
  if AArray = nil then Exit;

  for I := 0 to AArray.Count - 1 do
  begin
    if not (AArray.Items[I] is TJSONObject) then Continue;
    ChildObj := TJSONObject(AArray.Items[I]);

    if ChildObj.TryGetValue<string>('repeat', RepeatExpr) and (not RepeatExpr.Trim.IsEmpty) then
    begin
      RepeatVal := ResolveField(AItem, AScope, AIndex, RepeatExpr, ACustomResolver);
      if RepeatVal.IsEmpty then Continue;

      if RepeatVal.IsArray then
      begin
        Count := RepeatVal.GetArrayLength;
        for J := 0 to Count - 1 do
        begin
          ElemObj := nil;
          if RepeatVal.GetArrayElement(J).IsObject then
            ElemObj := RepeatVal.GetArrayElement(J).AsObject;
          Node := BuildNodeInternal(ChildObj, AItem, ElemObj, J, ACustomResolver);
          if Node <> nil then ADest.Add(Node);
        end;
      end
      else if RepeatVal.IsObject then
      begin
        ListObj := RepeatVal.AsObject;
        if ListObj is TJSONArray then
        begin
          JsonArr := TJSONArray(ListObj);
          for J := 0 to JsonArr.Count - 1 do
          begin
            if JsonArr.Items[J] is TJSONObject then
              Node := BuildNodeInternal(ChildObj, AItem, JsonArr.Items[J], J, ACustomResolver)
            else
              Node := BuildNodeInternal(ChildObj, AItem, AScope, J, ACustomResolver);
            if Node <> nil then ADest.Add(Node);
          end;
        end
        else if ListObj <> nil then
        begin
          RType := FRttiCtx.GetType(ListObj.ClassType);
          CountProp := RType.GetProperty('Count');
          ItemsProp := RType.GetIndexedProperty('Items');
          if (CountProp <> nil) and (ItemsProp <> nil) then
          begin
            Count := CountProp.GetValue(ListObj).AsInteger;
            for J := 0 to Count - 1 do
            begin
              ElemObj := ItemsProp.GetValue(ListObj, [J]).AsObject;
              Node := BuildNodeInternal(ChildObj, AItem, ElemObj, J, ACustomResolver);
              if Node <> nil then ADest.Add(Node);
            end;
          end;
        end;
      end;
    end
    else
    begin
      Node := BuildNodeInternal(ChildObj, AItem, AScope, AIndex, ACustomResolver);
      if Node <> nil then
        ADest.Add(Node);
    end;
  end;
end;

class function TSkDslJsonBuilder.BuildNodeInternal(const AJsonNode: TJSONObject; const AItem, AScope: TObject;
  const AIndex: Integer; const ACustomResolver: TJsonFieldResolver): IUiNode;
  function GetFloatProp(const AKey: string; const ADefault: Single): Single;
  var
    V: TJSONValue;
  begin
    Result := ADefault;
    V := AJsonNode.GetValue(AKey);
    if V is TJSONNumber then
      Result := TJSONNumber(V).AsDouble;
  end;
  function GetStrProp(const AKey: string; const ADefault: string = ''): string;
  var
    V: TJSONValue;
  begin
    Result := ADefault;
    V := AJsonNode.GetValue(AKey);
    if V <> nil then
      Result := InterpolateText(V.Value, AItem, AScope, AIndex, ACustomResolver);
  end;
var
  NodeType, CondStr, S: string;
  ChildList: TList<IUiNode>;
  PadL, PadT, PadR, PadB: Single;
  BoxNode: TBoxNode;
  HNode: THStack;
  VNode: TVStack;
  SpNode: TSpacerNode;
  TxtNode: TTextNode;
  ImgNode: TImageNode;
  CarNode: TCarouselNode;
  BadgeNode: TBadgeNode;
  SvgNode: TSvgNode;
  CirNode: TCircleNode;
  ChildJson: TJSONValue;
  ZoneID: Integer;
  FlexVal: Single;
  ImagesArr: TArray<string>;
begin
  Result := nil;
  if AJsonNode = nil then Exit;

  if AJsonNode.TryGetValue<string>('visibleIf', CondStr) and
     (not EvaluateCondition(CondStr, AItem, AScope, AIndex, ACustomResolver)) then
    Exit(nil);

  NodeType := LowerCase(Trim(AJsonNode.GetValue<string>('type', '')));
  FlexVal := GetFloatProp('flex', 0);
  ZoneID := ParseZoneID(AJsonNode.GetValue('onClick'), AIndex);

  if NodeType = 'box' then
  begin
    BoxNode := Box;
    if AJsonNode.GetValue('fill') <> nil then
      BoxNode.Fill(ParseColor(GetStrProp('fill'), TAlphaColors.White));
    if (AJsonNode.GetValue('strokeColor') <> nil) and (GetFloatProp('strokeWidth', 0) > 0) then
      BoxNode.Stroke(ParseColor(GetStrProp('strokeColor'), 0), GetFloatProp('strokeWidth', 1));
    if AJsonNode.GetValue('radius') <> nil then
      BoxNode.Radius(GetFloatProp('radius', 0));
    if AJsonNode.GetValue('shadow') <> nil then
      BoxNode.Shadow(ResolveBoolProp(AJsonNode, 'shadow', False, AItem, AScope, AIndex, ACustomResolver));
    if AJsonNode.GetValue('padding') <> nil then
    begin
      ParsePadding(AJsonNode.GetValue('padding'), PadL, PadT, PadR, PadB);
      BoxNode.Padding(PadL, PadT, PadR, PadB);
    end;
    if GetFloatProp('width', 0) > 0 then
      BoxNode.Width(GetFloatProp('width', 0));
    if GetFloatProp('height', 0) > 0 then
      BoxNode.Height(GetFloatProp('height', 0));

    ChildJson := AJsonNode.GetValue('child');
    if ChildJson is TJSONObject then
      BoxNode.Child(BuildNodeInternal(TJSONObject(ChildJson), AItem, AScope, AIndex, ACustomResolver))
    else if AJsonNode.GetValue('children') is TJSONArray then
    begin
      ChildList := TList<IUiNode>.Create;
      try
        BuildChildren(TJSONArray(AJsonNode.GetValue('children')), ChildList, AItem, AScope, AIndex, ACustomResolver);
        if ChildList.Count > 0 then
          BoxNode.Children(ChildList.ToArray);
      finally
        ChildList.Free;
      end;
    end;

    if FlexVal > 0 then BoxNode.Flex(FlexVal);
    if ZoneID <> ZONE_NONE then BoxNode.OnClick(ZoneID);
    Result := BoxNode;
  end
  else if (NodeType = 'hstack') or (NodeType = 'vstack') then
  begin
    ChildList := TList<IUiNode>.Create;
    try
      if AJsonNode.GetValue('children') is TJSONArray then
        BuildChildren(TJSONArray(AJsonNode.GetValue('children')), ChildList, AItem, AScope, AIndex, ACustomResolver);

      ParsePadding(AJsonNode.GetValue('padding'), PadL, PadT, PadR, PadB);
      S := LowerCase(GetStrProp('align', ''));

      if NodeType = 'hstack' then
      begin
        HNode := HStack.Spacing(GetFloatProp('spacing', 0)).Padding(PadL, PadT, PadR, PadB);
        if S = 'start' then HNode.AlignStart
        else if S = 'end' then HNode.AlignEnd
        else if S = 'stretch' then HNode.AlignStretch
        else HNode.AlignCenter;
        if SameText(GetStrProp('justify', ''), 'between') then
          HNode.Between;
        HNode.Children(ChildList.ToArray);
        if FlexVal > 0 then HNode.Flex(FlexVal);
        if ZoneID <> ZONE_NONE then HNode.OnClick(ZoneID);
        Result := HNode;
      end
      else
      begin
        VNode := VStack.Spacing(GetFloatProp('spacing', 0)).Padding(PadL, PadT, PadR, PadB);
        if S = 'center' then VNode.AlignCenter
        else if S = 'end' then VNode.AlignEnd
        else if S = 'stretch' then VNode.AlignStretch
        else VNode.AlignStart;
        VNode.Children(ChildList.ToArray);
        if FlexVal > 0 then VNode.Flex(FlexVal);
        if ZoneID <> ZONE_NONE then VNode.OnClick(ZoneID);
        Result := VNode;
      end;
    finally
      ChildList.Free;
    end;
  end
  else if NodeType = 'spacer' then
  begin
    SpNode := Spacer(GetFloatProp('width', 0), GetFloatProp('height', 0));
    if FlexVal > 0 then SpNode.Flex(FlexVal);
    Result := SpNode;
  end
  else if (NodeType = 'sktext') or (NodeType = 'text') then
  begin
    TxtNode := SkText(GetStrProp('text', ''));
    if AJsonNode.GetValue('size') <> nil then
      TxtNode.Size(ParseFontSize(AJsonNode.GetValue('size'), FONT_SIZE_BODY));
    if AJsonNode.GetValue('color') <> nil then
      TxtNode.Color(ParseColor(GetStrProp('color'), $FF333333));
    if ResolveBoolProp(AJsonNode, 'bold', False, AItem, AScope, AIndex, ACustomResolver) then
      TxtNode.Bold(True);
    if ResolveBoolProp(AJsonNode, 'strikethrough', False, AItem, AScope, AIndex, ACustomResolver) then
      TxtNode.Strikethrough(True);
    if AJsonNode.GetValue('maxLines') <> nil then
      TxtNode.MaxLines(ResolveIntProp(AJsonNode, 'maxLines', 0, AItem, AScope, AIndex, ACustomResolver));
    if AJsonNode.GetValue('wrap') <> nil then
      TxtNode.Wrap(ResolveBoolProp(AJsonNode, 'wrap', False, AItem, AScope, AIndex, ACustomResolver));
    if ResolveBoolProp(AJsonNode, 'center', False, AItem, AScope, AIndex, ACustomResolver) then
      TxtNode.Center(True);
    if FlexVal > 0 then TxtNode.Flex(FlexVal);
    if ZoneID <> ZONE_NONE then TxtNode.OnClick(ZoneID);
    Result := TxtNode;
  end
  else if (NodeType = 'asyncimage') or (NodeType = 'image') then
  begin
    ImgNode := AsyncImage(GetStrProp('url', ''));
    if GetFloatProp('width', 0) > 0 then
      ImgNode.Width(GetFloatProp('width', 0));
    if GetFloatProp('height', 0) > 0 then
      ImgNode.Height(GetFloatProp('height', 100));
    if AJsonNode.GetValue('fillWidth') <> nil then
      ImgNode.FillWidth(ResolveBoolProp(AJsonNode, 'fillWidth', False, AItem, AScope, AIndex, ACustomResolver));
    if AJsonNode.GetValue('radius') <> nil then
      ImgNode.Radius(GetFloatProp('radius', 0))
    else if AJsonNode.GetValue('radiusTop') <> nil then
      ImgNode.RadiusTop(GetFloatProp('radiusTop', 0));
    if AJsonNode.GetValue('placeholder') <> nil then
      ImgNode.Placeholder(ParseColor(GetStrProp('placeholder'), $FFF0F0F2));
    S := GetStrProp('badge', '');
    if not S.IsEmpty then
      ImgNode.Badge(S, ParseColor(GetStrProp('badgeBgColor', ''), $EBE6432E));
    S := GetStrProp('bottomBar', '');
    if not S.IsEmpty then
      ImgNode.BottomBar(S, ParseColor(GetStrProp('bottomBarBgColor', ''), $B0202022));
    if ResolveBoolProp(AJsonNode, 'favoriteHeart', False, AItem, AScope, AIndex, ACustomResolver) then
      ImgNode.FavoriteHeart(True);
    if ResolveBoolProp(AJsonNode, 'originalSize', False, AItem, AScope, AIndex, ACustomResolver) then
      ImgNode.OriginalSize(True);
    if (GetFloatProp('clipWidth', 0) > 0) and (GetFloatProp('clipHeight', 0) > 0) then
      ImgNode.Clip(Round(GetFloatProp('clipWidth', 0)), Round(GetFloatProp('clipHeight', 0)));
    if FlexVal > 0 then ImgNode.Flex(FlexVal);
    if ZoneID <> ZONE_NONE then ImgNode.OnClick(ZoneID);
    Result := ImgNode;
  end
  else if NodeType = 'carousel' then
  begin
    ImagesArr := ResolveStringArray(AJsonNode, 'images', AItem, AScope, AIndex, ACustomResolver);
    CarNode := Carousel(ImagesArr);
    if GetFloatProp('width', 0) > 0 then
      CarNode.Width(GetFloatProp('width', 0));
    if GetFloatProp('height', 0) > 0 then
      CarNode.Height(GetFloatProp('height', 100));
    if AJsonNode.GetValue('fillWidth') <> nil then
      CarNode.FillWidth(ResolveBoolProp(AJsonNode, 'fillWidth', False, AItem, AScope, AIndex, ACustomResolver));
    if AJsonNode.GetValue('radius') <> nil then
      CarNode.Radius(GetFloatProp('radius', 0));
    CarNode.ActiveIndex(ResolveIntProp(AJsonNode, 'activeIndex', 0, AItem, AScope, AIndex, ACustomResolver));
    CarNode.AutoCruise(ResolveBoolProp(AJsonNode, 'autoCruise', False, AItem, AScope, AIndex, ACustomResolver));
    if AJsonNode.GetValue('showIndicator') <> nil then
      CarNode.ShowIndicator(ResolveBoolProp(AJsonNode, 'showIndicator', True, AItem, AScope, AIndex, ACustomResolver));
    S := GetStrProp('badge', '');
    if not S.IsEmpty then
      CarNode.Badge(S, ParseColor(GetStrProp('badgeBgColor', ''), $EBE6432E));
    S := GetStrProp('bottomBar', '');
    if not S.IsEmpty then
      CarNode.BottomBar(S, ParseColor(GetStrProp('bottomBarBgColor', ''), $B0202022));
    if FlexVal > 0 then CarNode.Flex(FlexVal);
    if ZoneID <> ZONE_NONE then CarNode.OnClick(ZoneID);
    Result := CarNode;
  end
  else if (NodeType = 'skbadge') or (NodeType = 'badge') then
  begin
    BadgeNode := SkBadge(GetStrProp('text', ''));
    if AJsonNode.GetValue('fontSize') <> nil then
      BadgeNode.FontSize(ParseFontSize(AJsonNode.GetValue('fontSize'), FONT_SIZE_BADGE));
    if AJsonNode.GetValue('textColor') <> nil then
      BadgeNode.TextColor(ParseColor(GetStrProp('textColor'), $FFE6432E));
    if AJsonNode.GetValue('fill') <> nil then
      BadgeNode.Fill(ParseColor(GetStrProp('fill'), 0));
    if (AJsonNode.GetValue('strokeColor') <> nil) or (AJsonNode.GetValue('strokeWidth') <> nil) then
      BadgeNode.Stroke(ParseColor(GetStrProp('strokeColor'), $FFF3B8AE), GetFloatProp('strokeWidth', 1));
    if AJsonNode.GetValue('radius') <> nil then
      BadgeNode.Radius(GetFloatProp('radius', 2));
    if AJsonNode.GetValue('padding') <> nil then
    begin
      ParsePadding(AJsonNode.GetValue('padding'), PadL, PadT, PadR, PadB);
      BadgeNode.Padding(PadL, PadT);
    end;
    if ZoneID <> ZONE_NONE then BadgeNode.OnClick(ZoneID);
    Result := BadgeNode;
  end
  else if (NodeType = 'sksvg') or (NodeType = 'svg') then
  begin
    SvgNode := SkSvg(ParseSvgPath(GetStrProp('path', '')));
    SvgNode.Size(GetFloatProp('width', 16), GetFloatProp('height', 16));
    if AJsonNode.GetValue('color') <> nil then
      SvgNode.Color(ParseColor(GetStrProp('color'), $FF333333));
    if FlexVal > 0 then SvgNode.Flex(FlexVal);
    if ZoneID <> ZONE_NONE then SvgNode.OnClick(ZoneID);
    Result := SvgNode;
  end
  else if (NodeType = 'skcircle') or (NodeType = 'circle') then
  begin
    CirNode := SkCircle(GetFloatProp('radius', 8));
    if AJsonNode.GetValue('fill') <> nil then
      CirNode.Fill(ParseColor(GetStrProp('fill'), 0));
    if (AJsonNode.GetValue('strokeColor') <> nil) and (GetFloatProp('strokeWidth', 0) > 0) then
      CirNode.Stroke(ParseColor(GetStrProp('strokeColor'), 0), GetFloatProp('strokeWidth', 1));
    if ZoneID <> ZONE_NONE then CirNode.OnClick(ZoneID);
    Result := CirNode;
  end;
end;

class function TSkDslJsonBuilder.BuildNode(const AJsonNode: TJSONObject; AItem: TObject;
  const ACustomResolver: TJsonFieldResolver): IUiNode;
begin
  Result := BuildNodeInternal(AJsonNode, AItem, AItem, 0, ACustomResolver);
end;

class function TSkDslJsonBuilder.BuildFromJsonString(const AJsonStr: string; AItem: TObject;
  const ACustomResolver: TJsonFieldResolver): IUiNode;
var
  Parsed: TJSONValue;
  RootObj, NodeObj: TJSONObject;
begin
  Result := nil;
  if AJsonStr.Trim.IsEmpty then Exit;

  Parsed := TJSONObject.ParseJSONValue(AJsonStr);
  if Parsed = nil then Exit;
  try
    if not (Parsed is TJSONObject) then Exit;
    RootObj := TJSONObject(Parsed);
    if RootObj.GetValue('root') is TJSONObject then
      NodeObj := TJSONObject(RootObj.GetValue('root'))
    else
      NodeObj := RootObj;
    Result := BuildNode(NodeObj, AItem, ACustomResolver);
  finally
    Parsed.Free;
  end;
end;

{ TJsonCardRenderer }

constructor TJsonCardRenderer.Create(const AJsonStr: string);
begin
  inherited Create(1, 142, False);
  FRootJson := nil;
  FTemplateNode := nil;
  if not AJsonStr.Trim.IsEmpty then
    LoadFromJson(AJsonStr);
end;

destructor TJsonCardRenderer.Destroy;
begin
  FreeParsedJson;
  inherited Destroy;
end;

procedure TJsonCardRenderer.FreeParsedJson;
begin
  FTemplateNode := nil;
  if FRootJson <> nil then
  begin
    FRootJson.Free;
    FRootJson := nil;
  end;
end;

procedure TJsonCardRenderer.ApplyRootMetadata;
var
  V: TJSONValue;
begin
  if FRootJson = nil then Exit;

  V := FRootJson.GetValue('spanCount');
  if V is TJSONNumber then
    FSpanCount := Max(1, TJSONNumber(V).AsInt)
  else
    FSpanCount := 1;

  V := FRootJson.GetValue('itemHeight');
  if V is TJSONNumber then
    FItemHeight := Max(20, TJSONNumber(V).AsDouble)
  else
    FItemHeight := 142;

  V := FRootJson.GetValue('autoFitHeight');
  if V is TJSONBool then
    FAutoFitHeight := TJSONBool(V).AsBoolean;

  V := FRootJson.GetValue('extraPaddingBottom');
  if V is TJSONNumber then
    FExtraPaddingBottom := TJSONNumber(V).AsDouble;

  if FRootJson.GetValue('root') is TJSONObject then
    FTemplateNode := TJSONObject(FRootJson.GetValue('root'))
  else
    FTemplateNode := FRootJson;
end;

procedure TJsonCardRenderer.LoadFromJson(const AJsonStr: string);
var
  Parsed: TJSONValue;
begin
  ClearCache;
  FreeParsedJson;

  if AJsonStr.Trim.IsEmpty then Exit;
  Parsed := TJSONObject.ParseJSONValue(AJsonStr);
  if Parsed = nil then
    raise Exception.Create('SkUiDsl JSON 模板格式无效');
  if not (Parsed is TJSONObject) then
  begin
    Parsed.Free;
    raise Exception.Create('SkUiDsl JSON 模板根节点必须为对象');
  end;

  FRootJson := TJSONObject(Parsed);
  ApplyRootMetadata;
end;

procedure TJsonCardRenderer.ReloadFromJson(const AJsonStr: string);
begin
  LoadFromJson(AJsonStr);
end;

function TJsonCardRenderer.BuildLayout(AItem: TObject): IUiNode;
begin
  if FTemplateNode = nil then Exit(nil);
  Result := TSkDslJsonBuilder.BuildNode(FTemplateNode, AItem, FOnResolveField);
end;

end.
