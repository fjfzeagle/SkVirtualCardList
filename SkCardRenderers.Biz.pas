unit SkCardRenderers.Biz;

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes, System.Math,
  System.Generics.Collections, System.Skia, SkVirtualList.Core, SkUiDsl, SkZones;

const
  // 通用 SVG 矢量图标路径常量（消除跨平台 Emoji 渲染不一致）
  SVG_CART = 'M7 18c-1.1 0-1.99.9-1.99 2S5.9 22 7 22s2-.9 2-2-.9-2-2-2zM1 2v2h2l3.6 7.59-1.35 2.45c-.16.28-.25.61-.25.96 0 1.1.9 2 2 2h12v-2H7.42c-.14 0-.25-.11-.25-.25l.03-.12.9-1.63h7.45c.75 0 1.41-.41 1.75-1.03l3.58-6.49c.08-.14.12-.31.12-.48 0-.55-.45-1-1-1H5.21l-.94-2H1zm16 16c-1.1 0-1.99.9-1.99 2s.89 2 1.99 2 2-.9 2-2-.9-2-2-2z';
  SVG_CLOCK = 'M11.99 2C6.47 2 2 6.48 2 12s4.47 10 9.99 10C17.52 22 22 17.52 22 12S17.52 2 11.99 2zM12 20c-4.42 0-8-3.58-8-8s3.58-8 8-8 8 3.58 8 8-3.58 8-8 8zm.5-13H11v6l5.25 3.15.75-1.23-4.5-2.67z';
  SVG_PIN = 'M12 2C8.13 2 5 5.13 5 9c0 5.25 7 13 7 13s7-7.75 7-13c0-3.87-3.13-7-7-7zm0 9.5c-1.38 0-2.5-1.12-2.5-2.5s1.12-2.5 2.5-2.5 2.5 1.12 2.5 2.5-1.12 2.5-2.5 2.5z';
  SVG_STAR = 'M12 17.27L18.18 21l-1.64-7.03L22 9.24l-7.19-.61L12 2 9.19 8.63 2 9.24l5.46 4.73L5.82 21z';

  // 卡片布局尺寸 Tokens
  PRODUCT_COVER_WIDTH       = 96.0;
  PRODUCT_COVER_HEIGHT      = 114.0;
  PRODUCT_BASE_CARD_HEIGHT  = 142.0;
  MERCHANT_COVER_HEIGHT     = 115.0;
  MERCHANT_BASE_CARD_HEIGHT = 202.0;
  MERCHANT_GOLD_CARD_HEIGHT = 226.0;

type
  // 纯业务商品数据实体（完全剥离 UI 坐标，保证无状态）
  TProductItem = class
  public
    ID: string;
    Title: string;
    Subtitle: string;
    Road: string;
    ShelfLife: string;
    Address: string;
    TagTop: string;       // 左上角角标（如：官方补贴、热卖、新鲜直达）
    BottomTag: string;    // 底部全宽保障横条（如：假一赔十、破损包赔、冷链配送）
    ShopTag: string;      // 标题后特色标签（如：小店好货）
    PriceTag: string;     // 现价后价格标签（如：补贴价、新客价）
    ImageUrl: string;     // 主图 URL
    Images: TArray<string>; // 多张商品轮播图
    ActiveImageIndex: Integer; // 当前展示第几张 (0, 1, 2...)
    ImageScrollOffset: Single; // 横向拖拽位移 (0 为居中)
    AutoCruise: Boolean;  // 该商品轮播图是否开启智能巡航 (默认 False)
    MultiLineAddress: Boolean; // 地址超长时是否允许折行自适应高 (默认 False)
    Price: Currency;
    OriginalPrice: Currency;
    constructor Create;
  end;

  // 纯业务商家数据实体
  TMerchantItem = class
  public
    ID: string;
    Title: string;
    Road: string;
    Address: string;
    SalesVolume: string;
    Rating: Single;
    ImageUrl: string;
  end;

  // 单列商品卡片渲染器 (基于 SkUiDsl 声明式流式排版)
  TSingleProductCardRenderer = class(TDeclarativeCardRenderer)
  protected
    FMultiLineAddress: Boolean;
    FImageNodes: TDictionary<TObject, IUiNode>; // 保留轮播节点，动画只更新其状态
  public
    constructor Create;
    destructor Destroy; override;
    procedure ClearCache; override;
    procedure ClearItemCache(AItem: TObject); override;
    function GetItemHeight(AContext: TSkRenderContext; AColWidth: Single; AItem: TObject = nil): Single; override;
    function BuildLayout(AItem: TObject): IUiNode; override;
    function CanSwipeImage(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean; override;
    function CanAutoCruise(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean; override;
    procedure OnImageSwipe(AItem: TObject; const ADeltaX: Single); override;
    procedure OnImageSwipeEnd(AItem: TObject; const ADeltaX, AImgWidth: Single); override;
    function ResolveSwipeTarget(AItem: TObject; const ADeltaX, AImgWidth: Single;
      out ATargetOffset: Single; out AIndexDelta: Integer): Boolean; override;
    procedure OnImageSwipeFinished(AItem: TObject; const AIndexDelta: Integer); override;

    property MultiLineAddress: Boolean read FMultiLineAddress write FMultiLineAddress;
  end;

  // 双列商家网格卡片渲染器
  TDoubleMerchantCardRenderer = class(TDeclarativeCardRenderer)
  public
    constructor Create;
    function GetItemHeight(AContext: TSkRenderContext; AColWidth: Single; AItem: TObject = nil): Single; override;
    function BuildLayout(AItem: TObject): IUiNode; override;
  end;

implementation

{ TProductItem }

constructor TProductItem.Create;
begin
  inherited Create;
  AutoCruise := False;
  MultiLineAddress := False;
end;

{ TSingleProductCardRenderer }

constructor TSingleProductCardRenderer.Create;
begin
  inherited Create(1, PRODUCT_BASE_CARD_HEIGHT);
  FMultiLineAddress := False;
  FImageNodes := TDictionary<TObject, IUiNode>.Create;
end;

destructor TSingleProductCardRenderer.Destroy;
begin
  FImageNodes.Free;
  inherited Destroy;
end;

procedure TSingleProductCardRenderer.ClearCache;
begin
  FImageNodes.Clear;
  inherited ClearCache;
end;

procedure TSingleProductCardRenderer.ClearItemCache(AItem: TObject);
begin
  FImageNodes.Remove(AItem);
  inherited ClearItemCache(AItem);
end;

function TSingleProductCardRenderer.GetItemHeight(AContext: TSkRenderContext; AColWidth: Single; AItem: TObject): Single;
var
  P: TProductItem;
  LayoutCache: TCachedLayout;
  Desired: TSizeF;
  CalcH: Single;
begin
  Result := PRODUCT_BASE_CARD_HEIGHT;
  if (AItem <> nil) and (AItem is TProductItem) then
  begin
    P := TProductItem(AItem);
    if (P.MultiLineAddress or FMultiLineAddress) and (not P.Address.IsEmpty) and (AContext <> nil) then
    begin
      if not FCache.TryGetValue(AItem, LayoutCache) or (LayoutCache.Node = nil) or
         (Abs(LayoutCache.Width - AColWidth) > 0.5) or (LayoutCache.Height <= 0) then
      begin
        LayoutCache.Node := BuildLayout(AItem);
        if LayoutCache.Node <> nil then
        begin
          Desired := LayoutCache.Node.Measure(AContext, AColWidth, 10000);
          CalcH := Max(PRODUCT_BASE_CARD_HEIGHT, Ceil(Desired.cy + 8));
          // 直接完成排版并缓存最终高度，防止首帧 DrawCard 重复 BuildLayout
          LayoutCache.Node.Layout(RectF(0, 0, AColWidth, CalcH));
          LayoutCache.Width := AColWidth;
          LayoutCache.Height := CalcH;
          FCache.AddOrSetValue(AItem, LayoutCache);
        end;
      end;

      if LayoutCache.Node <> nil then
        Result := LayoutCache.Height;
    end;
  end;
end;

function TSingleProductCardRenderer.CanSwipeImage(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean;
var
  P: TProductItem;
begin
  AWidth := PRODUCT_COVER_WIDTH;
  Result := False;
  if (AItem is TProductItem) and (AZoneID = ZONE_IMAGE_CAROUSEL) then
  begin
    P := TProductItem(AItem);
    Result := Length(P.Images) > 1;
  end;
end;

function TSingleProductCardRenderer.CanAutoCruise(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean;
var
  P: TProductItem;
begin
  Result := False;
  if CanSwipeImage(AItem, AZoneID, AWidth) then
  begin
    P := TProductItem(AItem);
    Result := P.AutoCruise;
  end;
end;

procedure TSingleProductCardRenderer.OnImageSwipe(AItem: TObject; const ADeltaX: Single);
var
  P: TProductItem;
  ImageNode: IUiNode;
begin
  if AItem is TProductItem then
  begin
    P := TProductItem(AItem);
    P.ImageScrollOffset := ADeltaX;
    if FImageNodes.TryGetValue(AItem, ImageNode) then
      (ImageNode as TCarouselNode).ScrollOffset(ADeltaX);
  end;
end;

procedure TSingleProductCardRenderer.OnImageSwipeEnd(AItem: TObject; const ADeltaX, AImgWidth: Single);
var
  P: TProductItem;
  EffectiveW: Single;
  ImageNode: IUiNode;
begin
  if AItem is TProductItem then
  begin
    P := TProductItem(AItem);
    EffectiveW := Max(10, AImgWidth);

    if ADeltaX < -EffectiveW * 0.2 then
    begin
      if P.ActiveImageIndex < High(P.Images) then
        Inc(P.ActiveImageIndex);
    end
    else if ADeltaX > EffectiveW * 0.2 then
    begin
      if P.ActiveImageIndex > 0 then
        Dec(P.ActiveImageIndex);
    end;

    P.ImageScrollOffset := 0;
    if FImageNodes.TryGetValue(AItem, ImageNode) then
      (ImageNode as TCarouselNode).ActiveIndex(P.ActiveImageIndex).ScrollOffset(0);
  end;
end;

function TSingleProductCardRenderer.ResolveSwipeTarget(AItem: TObject; const ADeltaX, AImgWidth: Single;
  out ATargetOffset: Single; out AIndexDelta: Integer): Boolean;
var
  P: TProductItem;
  EffectiveW: Single;
begin
  Result := False;
  ATargetOffset := 0;
  AIndexDelta := 0;
  if not (AItem is TProductItem) then Exit;
  P := TProductItem(AItem);
  EffectiveW := Max(10, AImgWidth);

  if (ADeltaX < -EffectiveW * 0.2) and (Length(P.Images) > 1) then
  begin
    ATargetOffset := -EffectiveW;
    if P.ActiveImageIndex < High(P.Images) then
      AIndexDelta := +1
    else
      AIndexDelta := -P.ActiveImageIndex;
    Result := True;
  end
  else if (ADeltaX > EffectiveW * 0.2) and (Length(P.Images) > 1) then
  begin
    ATargetOffset := EffectiveW;
    if P.ActiveImageIndex > 0 then
      AIndexDelta := -1
    else
      AIndexDelta := High(P.Images);
    Result := True;
  end
  else
  begin
    ATargetOffset := 0;
    AIndexDelta := 0;
    Result := True;
  end;
end;

procedure TSingleProductCardRenderer.OnImageSwipeFinished(AItem: TObject; const AIndexDelta: Integer);
var
  P: TProductItem;
  ImageNode: IUiNode;
begin
  if AItem is TProductItem then
  begin
    P := TProductItem(AItem);
    if (AIndexDelta <> 0) and (Length(P.Images) > 0) then
    begin
      P.ActiveImageIndex := P.ActiveImageIndex + AIndexDelta;
      if P.ActiveImageIndex > High(P.Images) then
        P.ActiveImageIndex := 0
      else if P.ActiveImageIndex < 0 then
        P.ActiveImageIndex := High(P.Images);
    end;
    P.ImageScrollOffset := 0;
    if FImageNodes.TryGetValue(AItem, ImageNode) then
      (ImageNode as TCarouselNode).ActiveIndex(P.ActiveImageIndex).ScrollOffset(0);
  end;
end;

function TSingleProductCardRenderer.BuildLayout(AItem: TObject): IUiNode;
var
  P: TProductItem;
  PriceStr, OldPriceStr: string;
  TitleRowChildren: TArray<IUiNode>;
  PriceRowChildren: TArray<IUiNode>;
  RoadRowChildren: TArray<IUiNode>;
  ImageNode: IUiNode;
  CarouselNode: TCarouselNode;
begin
  P := TProductItem(AItem);
  PriceStr := Format('¥%.1f', [P.Price]);
  OldPriceStr := Format('¥%.1f', [P.OriginalPrice]);

  if not P.ShopTag.IsEmpty then
    TitleRowChildren := [
      SkText(P.Title).Bold.Size(FONT_SIZE_TITLE).Color($FF1A1A1A),
      Box.Stroke($FFF87D56, 0.8).Fill($0DF87D56).Radius(2).Padding(4, 1.5).Child(
        SkText(P.ShopTag).Size(FONT_SIZE_BADGE).Color($FFE65B32)
      )
    ]
  else
    TitleRowChildren := [SkText(P.Title).Bold.Size(FONT_SIZE_TITLE).Color($FF1A1A1A)];

  if not P.PriceTag.IsEmpty then
    PriceRowChildren := [
      SkText(PriceStr).Bold.Size(FONT_SIZE_PRICE).Color($FFE6432E),
      Box.Fill($1AE6432E).Radius(2).Padding(4, 1.5).Child(
        SkText(P.PriceTag).Size(FONT_SIZE_BADGE).Color($FFE6432E)
      ),
      SkText(OldPriceStr).Size(FONT_SIZE_CAPTION).Color($FF999999).Strikethrough(True)
    ]
  else
    PriceRowChildren := [
      SkText(PriceStr).Bold.Size(FONT_SIZE_PRICE).Color($FFE6432E),
      SkText(OldPriceStr).Size(FONT_SIZE_CAPTION).Color($FF999999).Strikethrough(True)
    ];

  RoadRowChildren := [];
  if not P.ShelfLife.IsEmpty then
  begin
    SetLength(RoadRowChildren, Length(RoadRowChildren) + 1);
    RoadRowChildren[High(RoadRowChildren)] := HStack.Spacing(3).AlignCenter.Children([
      SkSvg(SVG_CLOCK).Size(11, 11).Color($FFE6432E),
      SkText(P.ShelfLife).Size(FONT_SIZE_CAPTION).Color($FFE6432E)
    ]);
  end;

  if not P.Road.IsEmpty then
  begin
    SetLength(RoadRowChildren, Length(RoadRowChildren) + 1);
    RoadRowChildren[High(RoadRowChildren)] := HStack.Spacing(3).AlignCenter.Children([
      SkSvg(SVG_PIN).Size(11, 11).Color($FFE6432E),
      SkText(P.Road).Size(FONT_SIZE_CAPTION).Color($FFE6432E)
    ]);
  end;

  if Length(P.Images) > 0 then
  begin
    CarouselNode := Carousel(P.Images);
    FImageNodes.AddOrSetValue(AItem, CarouselNode);
    ImageNode := CarouselNode
      .Size(PRODUCT_COVER_WIDTH, PRODUCT_COVER_HEIGHT).Radius(6)
      .AutoCruise(P.AutoCruise)
      .ActiveIndex(P.ActiveImageIndex)
      .ScrollOffset(P.ImageScrollOffset)
      .Badge(P.TagTop)
      .BottomBar(P.BottomTag)
      .OnClick(ZONE_IMAGE_CAROUSEL);
  end
  else
    ImageNode := AsyncImage(P.ImageUrl)
      .Size(PRODUCT_COVER_WIDTH, PRODUCT_COVER_HEIGHT).Radius(6)
      .Badge(P.TagTop)
      .BottomBar(P.BottomTag)
      .OnClick(ZONE_IMAGE_CAROUSEL);

  Result := Box.Fill(TAlphaColors.White).Radius(8).Shadow(True).Padding(8).Child(
    HStack.Flex(1).Spacing(10).AlignStart.Children([
      ImageNode,

      VStack.Flex(1).Spacing(4).Children([
        HStack.Spacing(6).AlignCenter.Children(TitleRowChildren),
        SkText(P.Subtitle).Size(FONT_SIZE_CAPTION).Color($FF6A6A6E),
        HStack.Spacing(10).AlignCenter.Children(RoadRowChildren),
        SkText(P.Address).Size(FONT_SIZE_CAPTION).Color($FF9A9A9E).Wrap(P.MultiLineAddress or FMultiLineAddress),
        Spacer.Flex(1),
        HStack.Between.AlignCenter.Children([
          HStack.Spacing(5).AlignCenter.Children(PriceRowChildren),
          Box.Fill($FFE6432E).Radius(4).Padding(8, 4.5)
             .OnClick(ZONE_ACTION_BUY)
             .Child(
               SkText('加入购物车').Bold.Size(FONT_SIZE_SUB).Color(TAlphaColors.White)
             )
        ])
      ])
    ])
  );
end;

{ TDoubleMerchantCardRenderer }

constructor TDoubleMerchantCardRenderer.Create;
begin
  inherited Create(2, MERCHANT_BASE_CARD_HEIGHT);
end;

function TDoubleMerchantCardRenderer.GetItemHeight(AContext: TSkRenderContext; AColWidth: Single; AItem: TObject = nil): Single;
begin
  if (AItem is TMerchantItem) and (TMerchantItem(AItem).Rating >= 4.7) then
    Result := MERCHANT_GOLD_CARD_HEIGHT
  else
    Result := MERCHANT_BASE_CARD_HEIGHT;
end;

function TDoubleMerchantCardRenderer.BuildLayout(AItem: TObject): IUiNode;
var
  M: TMerchantItem;
  ScoreStr: string;
  VNodes: TArray<IUiNode>;
  Idx: Integer;
begin
  M := TMerchantItem(AItem);
  ScoreStr := Format('%.1f', [M.Rating]);

  if M.Rating >= 4.7 then
    SetLength(VNodes, 5)
  else
    SetLength(VNodes, 4);

  Idx := 0;
  VNodes[Idx] := SkText(M.Title).Bold.Size(FONT_SIZE_BODY).Color($FF1A1A1A);
  Inc(Idx);

  if M.Rating >= 4.7 then
  begin
    VNodes[Idx] := Box.Fill($12FFB020).Radius(3).Padding(4, 2).Child(
      HStack.Spacing(3).AlignCenter.Children([
        SkSvg(SVG_STAR).Size(9, 9).Color($FFD48806),
        SkText('金牌老店 · 平台甄选极速达').Size(FONT_SIZE_TINY).Color($FFD48806)
      ])
    );
    Inc(Idx);
  end;

  VNodes[Idx] := SkText('路段：' + M.Road).Size(FONT_SIZE_BADGE).Color($FFE6432E);
  Inc(Idx);

  VNodes[Idx] := SkText('地址：' + M.Address).Size(FONT_SIZE_BADGE).Color($FF999999).MaxLines(1);
  Inc(Idx);

  VNodes[Idx] := HStack.Between.AlignCenter.Children([
    SkText(M.SalesVolume).Size(FONT_SIZE_BADGE).Color($FF999999),
    HStack.Spacing(2).AlignCenter.Children([
      SkSvg(SVG_STAR).Size(11, 11).Color($FFE6432E),
      SkText(ScoreStr).Bold.Size(FONT_SIZE_SUB).Color($FFE6432E)
    ])
  ]);

  Result := Box.Fill(TAlphaColors.White).Radius(8).Shadow(True).Children([
    VStack.Spacing(0).Children([
      AsyncImage(M.ImageUrl).Height(MERCHANT_COVER_HEIGHT).RadiusTop(8).FillWidth(True).OnClick(ZONE_IMAGE_CAROUSEL),
      VStack.Padding(8, 6, 8, 8).Spacing(4).Children(VNodes)
    ])
  ]);
end;

end.
